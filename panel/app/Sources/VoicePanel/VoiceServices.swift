import Foundation

/// The panel's ears and mouth, both provided by VoiceMode itself:
///
/// - ears:  `python -m voice_mode.listen capture --source mic` (long-lived; writes
///          partial / turn lines to the heard log)
/// - mouth: `python -m voice_mode.mouth say|retract` (VoiceMode's shared speech queue;
///          writes saying / said lines to the heard log)
/// - heard: `~/.voicemode/logs/conversations/heard_YYYY-MM-DD.jsonl`, followed here.
///
/// Our own speech is heard back by an open mic, so anything heard while VoiceMode is
/// speaking (or just after) is dropped.
final class VoiceMode {
    var onPartial: ((String) -> Void)?
    var onTurn: ((String) -> Void)?
    var onSpeakingChanged: ((Bool) -> Void)?
    var onEarsStopped: ((String) -> Void)?
    var onLog: ((String) -> Void)?
    /// Everything we asked to say has been said (or cut, or failed).
    var onOwnSpeechDone: (() -> Void)?

    let python: String
    let session: String
    let voice: String
    /// Playback speed for our speech (Kokoro's `speed`; 1 = normal). Applies to lines queued from now on.
    var speed: Double = 1.0
    /// Gain for our speech only (0 … 1; 1 = as synthesised). The Mac's own volume is untouched.
    /// Applies to lines queued from now on.
    var gain: Double = 1.0
    private let env: [String: String]

    private var ears: Process?
    private var earsErr = Pipe()
    private let mouthQueue = DispatchQueue(label: "voicepanel.mouth")
    private var ourUtts = Set<String>()        // queued by us and not yet said
    private var speakingUtts = Set<String>()   // anyone's, between saying and said
    /// When our last sound (speech or chime) ended, plus a little for the speaker/room tail.
    /// Mic audio before this is our own voice coming back.
    private var echoUntil = Date.distantPast
    /// Partials of the turn in progress, kept so a turn that runs on from our speech into
    /// yours can be cut where we stopped instead of being dropped whole.
    private var turnPartials: [(t0: Double, t1: Double, text: String, echo: Bool)] = []
    /// Wall clock minus listen's stream clock (its t0/t1), estimated as the smallest gap seen
    /// between a line's timestamp and its t1. Reset when the ears restart.
    private var streamOffset: Double?
    private var saysInFlight = 0               // `mouth say` calls not yet back with an utt id

    private var followTimer: Timer?
    private var logPath = ""
    private var logOffset: UInt64 = 0
    private var partialBuffer = Data()

    init(python: String, session: String, path: String?) {
        self.python = python
        self.session = session
        let file = VoiceMode.readEnvFile()
        self.voice = file["VOICEMODE_VOICES"]?.split(separator: ",").first.map(String.init) ?? "af_sky"
        self.defaultSpeed = file["VOICEMODE_TTS_SPEED"].flatMap(Double.init)
            ?? ProcessInfo.processInfo.environment["VOICEMODE_TTS_SPEED"].flatMap(Double.init)

        var e = ProcessInfo.processInfo.environment
        if let path { e["PATH"] = path }
        // Tag heard lines with the session the panel belongs to.
        e["CLAUDE_SESSION_ID"] = session
        e.removeValue(forKey: "CLAUDE_CODE_SESSION_ID")
        // mouth defaults to an mlx-audio Kokoro on :8890; VoiceMode's own Kokoro service is :8880.
        // voicemode.env wins if it sets these.
        e["VOICEMODE_MOUTH_KOKORO_URL"] = file["VOICEMODE_MOUTH_KOKORO_URL"] ?? e["VOICEMODE_MOUTH_KOKORO_URL"] ?? "http://127.0.0.1:8880/v1"
        e["VOICEMODE_MOUTH_KOKORO_MODEL"] = file["VOICEMODE_MOUTH_KOKORO_MODEL"] ?? e["VOICEMODE_MOUTH_KOKORO_MODEL"] ?? "kokoro"
        // mouth refuses to play without a device; follow the system output (AirPods, speakers…).
        e["VOICEMODE_MOUTH_DEVICE"] = file["VOICEMODE_MOUTH_DEVICE"] ?? e["VOICEMODE_MOUTH_DEVICE"] ?? "default"
        for (k, v) in file where k.hasPrefix("VOICEMODE_") && e[k] == nil { e[k] = v }
        self.env = e
    }

    /// VOICEMODE_TTS_SPEED, if set — the starting speed before the user picks one in the panel.
    let defaultSpeed: Double?

    var speaking: Bool { !speakingUtts.isEmpty }

    /// Speech of ours that is queued, being synthesised or playing.
    var ownSpeechPending: Bool { saysInFlight > 0 || !ourUtts.isEmpty }

    private func checkOwnSpeechDone() {
        if !ownSpeechPending { onOwnSpeechDone?() }
    }

    // MARK: chime

    /// Play VoiceMode's listening chime (as `converse` does before opening the mic), unless
    /// VOICEMODE_AUDIO_FEEDBACK is off. The open mic hears it, so drop what's heard meanwhile.
    func chimeListening() {
        let feedback = (env["VOICEMODE_AUDIO_FEEDBACK"] ?? "true").lowercased()
        guard ["true", "1", "yes", "on"].contains(feedback) else { return }
        let lead = env["VOICEMODE_CHIME_LEADING_SILENCE"].flatMap(Double.init) ?? 0.1
        let trail = env["VOICEMODE_CHIME_TRAILING_SILENCE"].flatMap(Double.init) ?? 0.2
        guard let length = Chime.playListening(leadingSilence: lead, trailingSilence: trail) else { return }
        echoUntil = max(echoUntil, Date().addingTimeInterval(length))
    }

    // MARK: ears

    var earsOn: Bool { ears?.isRunning == true }

    func startEars() throws {
        guard !earsOn else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-m", "voice_mode.listen", "capture", "--source", "mic",
                       "--heartbeat", "0", "--turn-text", "redecode"]
        p.environment = env
        p.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        earsErr = Pipe()
        p.standardError = earsErr
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            let err = String(data: self.earsErr.fileHandleForReading.availableData, encoding: .utf8) ?? ""
            let tail = err.split(separator: "\n").suffix(2).joined(separator: " ")
            DispatchQueue.main.async {
                if proc.terminationReason == .uncaughtSignal || proc.terminationStatus == 0 { return }
                self.onEarsStopped?("listen exited (\(proc.terminationStatus)) \(tail)")
            }
        }
        try p.run()
        ears = p
        streamOffset = nil
        turnPartials.removeAll()
        startFollowing()
    }

    func stopEars() {
        if let p = ears, p.isRunning { p.terminate() }
        ears = nil
    }

    // MARK: mouth

    func say(_ text: String) {
        let env = self.env, python = self.python, voice = self.voice, speed = self.speed, gain = self.gain
        saysInFlight += 1
        mouthQueue.async { [weak self] in
            var args = ["-m", "voice_mode.mouth", "say", "--voice", voice]
            if speed != 1.0 { args += ["--speed", String(format: "%.2f", speed)] }
            if gain < 1.0 { args += ["--volume", String(format: "%.3f", max(gain, 0))] }
            let (ok, out, err) = VoiceMode.exec(python, args + [text], env: env)
            guard ok else {
                let why = err.split(separator: "\n").last.map(String.init) ?? "unknown error"
                DispatchQueue.main.async {
                    self?.saysInFlight -= 1
                    self?.onLog?("mouth say failed: \(why)")
                    self?.checkOwnSpeechDone()
                }
                return
            }
            let utt = out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                self.saysInFlight -= 1
                if !utt.isEmpty { self.ourUtts.insert(utt) }
                self.checkOwnSpeechDone()
            }
        }
    }

    /// Cut our speech (playing and queued) without touching other agents' lines.
    func stopSpeaking() {
        let utts = ourUtts
        ourUtts.removeAll()
        checkOwnSpeechDone()
        let env = self.env, python = self.python
        mouthQueue.async {
            for u in utts { _ = VoiceMode.run(python, ["-m", "voice_mode.mouth", "retract", u], env: env) }
        }
    }

    // MARK: heard log

    private func currentLogPath() -> String {
        let base = env["VOICEMODE_BASE_DIR"] ?? (NSHomeDirectory() + "/.voicemode")
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return "\(base)/logs/conversations/heard_\(f.string(from: Date())).jsonl"
    }

    func startFollowing() {
        guard followTimer == nil else { return }
        logPath = currentLogPath()
        logOffset = (try? FileManager.default.attributesOfItem(atPath: logPath)[.size] as? UInt64) ?? 0
        followTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.poll() }
    }

    func stopAll() {
        stopEars()
        stopSpeaking()
        followTimer?.invalidate()
        followTimer = nil
    }

    private func poll() {
        let path = currentLogPath()
        if path != logPath { logPath = path; logOffset = 0; partialBuffer.removeAll() }   // new day
        guard let h = FileHandle(forReadingAtPath: logPath) else { return }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < logOffset { logOffset = 0 }
        guard size > logOffset else { return }
        try? h.seek(toOffset: logOffset)
        let data = h.readData(ofLength: Int(size - logOffset))
        logOffset = size
        partialBuffer.append(data)
        while let nl = partialBuffer.firstIndex(of: 0x0A) {
            let line = partialBuffer.subdata(in: partialBuffer.startIndex..<nl)
            partialBuffer.removeSubrange(partialBuffer.startIndex...nl)
            if let rec = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { handle(rec) }
        }
    }

    private func handle(_ rec: [String: Any]) {
        let kind = rec["kind"] as? String ?? ""
        switch kind {
        case "saying":
            if let u = rec["utt"] as? String { speakingUtts.insert(u) }
            if speakingUtts.count == 1 { onSpeakingChanged?(true) }
        case "said":
            if let u = rec["utt"] as? String { speakingUtts.remove(u); ourUtts.remove(u) }
            echoUntil = max(echoUntil, VoiceMode.wallTime(rec) ?? Date())
            if speakingUtts.isEmpty { onSpeakingChanged?(false) }
            checkOwnSpeechDone()
        case "partial", "turn":
            // Only what our own ears heard (mic, this session).
            guard rec["source"] as? String == "mic", rec["session"] as? String == session else { return }
            let text = (rec["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let t0 = rec["t0"] as? Double, t1 = rec["t1"] as? Double
            if let t1, let wall = VoiceMode.wallTime(rec) {
                let gap = wall.timeIntervalSince1970 - t1
                streamOffset = min(streamOffset ?? gap, gap)
            }
            if kind == "partial" {
                let echo = speaking || t0 == nil || t1 == nil || isEcho(t0: t0!, t1: t1!)
                turnPartials.append((t0 ?? 0, t1 ?? 0, text, echo))
                if !echo, !text.isEmpty, !VoiceMode.isNoise(text) { onPartial?(text) }
            } else {
                let parts = turnPartials
                turnPartials.removeAll()
                // Judge again now: `said` may have landed after a partial arrived.
                let kept = speaking ? [] : parts.filter { !$0.echo || !isEcho(t0: $0.t0, t1: $0.t1) }
                if kept.count == parts.count, !speaking {
                    if !VoiceMode.isNoise(text) { onTurn?(text) } else { onPartial?("") }
                    return
                }
                let yours = kept.map(\.text).filter { !VoiceMode.isNoise($0) }.joined(separator: " ")
                if yours.isEmpty { onLog?("(ignored speech heard while talking)"); onPartial?(""); return }
                onLog?("(cut our own voice from the start of what was heard)")
                onTurn?(yours)
            }
        default:
            break
        }
    }

    /// Whether mic audio from stream time t0…t1 is mostly our own voice: it started before
    /// our last sound ended, unless it runs well past that end (you started talking with no gap).
    private func isEcho(t0: Double, t1: Double) -> Bool {
        guard let off = streamOffset else { return Date() < echoUntil }
        let end = echoUntil.timeIntervalSince1970 - off   // our last sound's end, in stream time
        return t0 < end - 0.1 && t1 < end + 1.5
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func wallTime(_ rec: [String: Any]) -> Date? {
        (rec["ts"] as? String).flatMap { isoFormatter.date(from: $0) }
    }

    // MARK: helpers

    @discardableResult
    static func run(_ exe: String, _ args: [String], env: [String: String]) -> String? {
        let (ok, out, _) = exec(exe, args, env: env)
        return ok ? out : nil
    }

    static func exec(_ exe: String, _ args: [String], env: [String: String]) -> (Bool, String, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { return (false, "", error.localizedDescription) }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus == 0, String(data: o, encoding: .utf8) ?? "", String(data: e, encoding: .utf8) ?? "")
    }

    static func readEnvFile() -> [String: String] {
        let path = NSHomeDirectory() + "/.voicemode/voicemode.env"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let k = String(line[..<eq]).replacingOccurrences(of: "export ", with: "")
            let v = String(line[line.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            guard k.range(of: #"^[A-Z_][A-Z0-9_]*$"#, options: .regularExpression) != nil, !v.isEmpty else { continue }
            out[k] = v
        }
        return out
    }

    /// Make assistant text pleasant to hear: drop code, markdown and long paths.
    static func speakable(_ text: String) -> String {
        var t = text
        t = t.replacingOccurrences(of: "```[\\s\\S]*?```", with: " (code shown in the panel) ", options: .regularExpression)
        t = t.replacingOccurrences(of: "`([^`]*)`", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]+\\)", with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: "[*_#>|]", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "(/[\\w.\\-]+){3,}", with: " that file ", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whisper emits these for silence / noise.
    static func isNoise(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if t.isEmpty { return true }
        if t.hasPrefix("[") || t.hasPrefix("(") { return true }
        return ["you", "thank you", "thanks for watching", "bye"].contains(t)
    }
}
