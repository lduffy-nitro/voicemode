import AVFoundation
import Foundation
import SwiftUI

struct LaunchConfig {
    var session: String
    var transcript: String
    var cwd: String
    var node: String
    var brainScript: String
    var claude: String?
    var path: String?
    var vmPython: String
    var fresh: Bool          // start a new panel conversation instead of resuming the last one

    static func fromArguments() -> LaunchConfig? {
        var a: [String: String] = [:]
        let argv = CommandLine.arguments
        var i = 1
        while i + 1 < argv.count {
            if argv[i].hasPrefix("--") { a[String(argv[i].dropFirst(2))] = argv[i + 1]; i += 2 } else { i += 1 }
        }
        guard let s = a["session"], let t = a["transcript"], let n = a["node"], let b = a["brain"],
              let py = a["voicemode-python"] else { return nil }
        return LaunchConfig(session: s, transcript: t, cwd: a["cwd"] ?? NSHomeDirectory(),
                            node: n, brainScript: b, claude: a["claude"], path: a["path"], vmPython: py,
                            fresh: a["fresh"] == "1")
    }
}

struct Entry: Identifiable {
    enum Role { case you, claude, tool, permission, system }
    let id = UUID()
    let role: Role
    let text: String
}

enum PermissionMode: String, CaseIterable, Identifiable {
    case ask = "default", edits = "acceptEdits", auto = "auto", bypass = "bypassPermissions"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ask: return "Ask"
        case .edits: return "Accept edits"
        case .auto: return "Auto"
        case .bypass: return "Bypass (dangerous)"
        }
    }
    var short: String {
        switch self {
        case .ask: return "Ask"
        case .edits: return "Edits"
        case .auto: return "Auto"
        case .bypass: return "Bypass"
        }
    }
    var detail: String {
        switch self {
        case .ask: return "Ask before anything your settings don't already allow"
        case .edits: return "Auto-approve file edits; ask for commands"
        case .auto: return "A safety classifier approves routine actions; risky ones still ask"
        case .bypass: return "Approve everything without asking"
        }
    }
}

/// Reading speed choices, YouTube-style.
enum SpeechSpeed {
    static let choices: [Double] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
    static func label(_ v: Double) -> String {
        v == 1.0 ? "Normal" : String(format: "%g×", v)
    }
    static func short(_ v: Double) -> String { String(format: "%g×", v) }
}

/// A subagent the panel's Claude has started and that hasn't finished yet.
struct RunningAgent: Identifiable, Equatable {
    let id: String
    let name: String          // agent type, e.g. "Explore"
    let description: String   // the short task description it was given
}

/// Volume of the panel's own voice, as a share of the Mac's volume.
enum SpeechVolume {
    static let choices: [Double] = [1.0, 0.75, 0.5, 0.35, 0.2, 0.1]
    static func label(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    /// Loudness is heard roughly on a square law, so 50% plays at a quarter of the amplitude.
    static func gain(_ v: Double) -> Double { v >= 1 ? 1 : v * v }
    static func icon(_ v: Double) -> String {
        v >= 0.75 ? "speaker.wave.3.fill" : v >= 0.35 ? "speaker.wave.2.fill" : "speaker.wave.1.fill"
    }
}

struct PermissionAsk {
    let id: String
    let tool: String
    let summary: String
}

final class PanelModel: ObservableObject {
    @Published var entries: [Entry] = []
    @Published var micOn = false
    @Published var hearing = false
    @Published var speaking = false
    @Published var thinking = false { didSet { if !thinking { chimeIfYourTurn() } } }
    @Published var heardSoFar = ""   // live partial transcript of what you're saying
    @Published var autoScreen = false
    @Published var pending: PermissionAsk?
    @Published var agents: [RunningAgent] = []   // subagents running right now
    @Published var ready = false
    @Published var draft = ""
    @Published var compact = false          // minimised to the header bar
    @Published var compactHeight: CGFloat = 0  // measured height of the minimised content
    @Published var merging = false          // writing a hand-off note for the main session
    @Published private(set) var hasConversation = false  // the brain has a session worth merging
    private var mergeDone: ((Bool) -> Void)?
    /// Claude owes you a reply (or asked you something); chime once it's done talking.
    private var chimeDue = false
    /// Nothing has been said to Claude since the last successful merge, so closing has nothing to hand off.
    private(set) var mergedUpToDate = false
    private var saidDuringMerge = false   // sent while a merge was running: it runs after the note, so isn't in it
    @Published var permissionMode: PermissionMode {
        didSet {
            guard permissionMode != oldValue else { return }
            UserDefaults.standard.set(permissionMode.rawValue, forKey: "permissionMode")
            brain.send(["type": "mode", "mode": permissionMode.rawValue])
        }
    }

    @Published var speed: Double = 1.0 {
        didSet {
            guard speed != oldValue else { return }
            UserDefaults.standard.set(speed, forKey: "speechSpeed")
            voice.speed = speed
        }
    }

    /// How loud replies are read, 0.1 … 1 of the Mac's volume. Only the panel's voice changes.
    @Published var volume: Double = 1.0 {
        didSet {
            guard volume != oldValue else { return }
            UserDefaults.standard.set(volume, forKey: "speechVolume")
            voice.gain = SpeechVolume.gain(volume)
        }
    }

    let config: LaunchConfig
    let title: String
    private let brain: Brain
    private let voice: VoiceMode

    init(config: LaunchConfig) {
        self.config = config
        self.title = URL(fileURLWithPath: config.cwd).lastPathComponent
        let saved = UserDefaults.standard.string(forKey: "permissionMode").flatMap(PermissionMode.init) ?? .auto
        self.permissionMode = saved
        self.brain = Brain(config: config, mode: saved.rawValue)
        self.voice = VoiceMode(python: config.vmPython, session: config.session, path: config.path)

        let savedSpeed = UserDefaults.standard.object(forKey: "speechSpeed") as? Double
        let startSpeed = min(max(savedSpeed ?? voice.defaultSpeed ?? 1.0, 0.5), 2.5)
        self.speed = startSpeed
        voice.speed = startSpeed
        let savedVolume = UserDefaults.standard.object(forKey: "speechVolume") as? Double
        let startVolume = min(max(savedVolume ?? 1.0, 0.1), 1.0)
        self.volume = startVolume
        voice.gain = SpeechVolume.gain(startVolume)

        brain.onEvent = { [weak self] e in self?.handle(e) }
        brain.onExit = { [weak self] code in
            self?.ready = false
            self?.merging = false
            self?.agents = []
            self?.mergeDone?(false)
            self?.mergeDone = nil
            self?.add(.system, "Brain exited (\(code)). Close and reopen with /voice.")
        }
        voice.onPartial = { [weak self] text in
            guard let self else { return }
            self.heardSoFar = text.isEmpty ? "" : (self.heardSoFar.isEmpty ? text : self.heardSoFar + " " + text)
            self.hearing = !self.heardSoFar.isEmpty
        }
        voice.onTurn = { [weak self] text in
            self?.heardSoFar = ""
            self?.hearing = false
            self?.submit(text)
        }
        voice.onSpeakingChanged = { [weak self] on in self?.speaking = on }
        voice.onOwnSpeechDone = { [weak self] in self?.chimeIfYourTurn() }
        voice.onEarsStopped = { [weak self] why in
            self?.micOn = false
            self?.add(.system, "Mic stopped: \(why)")
        }
        voice.onLog = { [weak self] t in self?.add(.system, t) }
    }

    func start() {
        add(.system, "Forking session \(config.session.prefix(8))… VoiceMode voice: \(voice.voice)")
        do { try brain.start() } catch { add(.system, "Couldn't start brain: \(error.localizedDescription)") }
        setMic(true)
    }

    func shutdown() {
        voice.stopAll()
        brain.stop()
    }

    // MARK: - brain events

    private func handle(_ e: [String: Any]) {
        switch e["type"] as? String {
        case "ready":
            ready = true
            add(.system, "Ready. Talk, or type below. (The fork is made on your first message.)")
        case "forked":
            hasConversation = true
            let id = (e["sessionId"] as? String ?? "").prefix(8)
            add(.system, (e["resumed"] as? Bool ?? false)
                ? "Resumed this panel's earlier conversation (\(id)). Open with /voice fresh to start over."
                : "Forked as session \(id).")
        case "merged":
            merging = false
            let ok = e["ok"] as? Bool ?? false
            if ok {
                mergedUpToDate = !saidDuringMerge
                add(.system, (e["busy"] as? Bool ?? false)
                    ? "Merged. The main session will see it at its next step."
                    : "Merged. The main session will see it with your next prompt there.")
            } else {
                add(.system, "Merge failed: \(e["error"] as? String ?? "unknown error")")
            }
            let done = mergeDone
            mergeDone = nil
            done?(ok)
        case "say":
            guard let text = e["text"] as? String else { return }
            add(.claude, text)
            speak(text)
        case "tool":
            add(.tool, "\(e["name"] as? String ?? "tool"): \(e["summary"] as? String ?? "")")
        case "agents":
            let now = (e["agents"] as? [[String: Any]] ?? []).compactMap { a -> RunningAgent? in
                guard let id = a["id"] as? String else { return nil }
                return RunningAgent(id: id, name: a["name"] as? String ?? "agent", description: a["description"] as? String ?? "")
            }
            for a in now where !agents.contains(where: { $0.id == a.id }) { PanelLog.write("[agent started] \(a.name): \(a.description)") }
            for a in agents where !now.contains(where: { $0.id == a.id }) { PanelLog.write("[agent finished] \(a.name): \(a.description)") }
            agents = now
        case "permission_request":
            let ask = PermissionAsk(id: e["id"] as? String ?? "", tool: e["tool"] as? String ?? "tool",
                                    summary: e["summary"] as? String ?? "")
            pending = ask
            chimeDue = true
            speak("Okay to run \(ask.tool.replacingOccurrences(of: "mcp__panel__", with: ""))? Say yes or no.")
        case "mode":
            add(.system, "Permissions: \(PermissionMode(rawValue: e["mode"] as? String ?? "")?.label ?? "?")")
        case "turn_end":
            thinking = false
        case "error":
            add(.system, "Error: \(e["message"] as? String ?? "?")")
            thinking = false
        case "log":
            PanelLog.write("[brain] \(e["text"] as? String ?? "")")
        default:
            PanelLog.write("[brain event] \(e)")
        }
    }

    // MARK: - user input

    func setMic(_ on: Bool) {
        if on {
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    guard granted else {
                        self.add(.system, "Microphone access denied. Enable VoicePanel in System Settings › Privacy & Security › Microphone.")
                        self.micOn = false
                        return
                    }
                    do {
                        let wasOn = self.voice.earsOn
                        try self.voice.startEars()
                        self.micOn = true
                        if !wasOn { self.voice.chimeListening() }
                    } catch {
                        self.add(.system, "Mic error: \(error.localizedDescription)")
                        self.micOn = false
                    }
                }
            }
        } else {
            voice.stopEars()
            micOn = false
            hearing = false
            heardSoFar = ""
        }
    }

    func toggleMic() { setMic(!micOn) }

    func submitDraft() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        if !t.isEmpty { submit(t) }
    }

    func submit(_ text: String) {
        if let ask = pending {
            let t = text.lowercased()
            if t.range(of: #"\b(yes|yeah|yep|sure|ok|okay|go ahead|do it|allow|approve)\b"#, options: .regularExpression) != nil {
                answer(ask, allow: true); add(.you, text); return
            }
            if t.range(of: #"\b(no|nope|don'?t|deny|stop|cancel)\b"#, options: .regularExpression) != nil {
                answer(ask, allow: false); add(.you, text); return
            }
            // Anything else: decline the pending action and treat this as new direction.
            answer(ask, allow: false)
        }
        add(.you, text)
        chimeDue = false   // you've spoken; don't chime for cutting Claude off
        stopReading()
        let wantsScreen = autoScreen || text.range(
            of: #"\b(screen|look at (this|that)|see (this|that)|what'?s this|on my display)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        thinking = true
        chimeDue = true
        mergedUpToDate = false
        if merging { saidDuringMerge = true }
        brain.send(["type": "user", "text": text, "screenshot": wantsScreen])
    }

    func answer(_ ask: PermissionAsk, allow: Bool) {
        brain.send(["type": "permission", "id": ask.id, "allow": allow])
        if pending?.id == ask.id { pending = nil }
        add(.permission, "\(allow ? "Allowed" : "Denied") \(ask.tool)")
    }

    /// Stop reading aloud (current sentence and anything queued) but let the work carry on.
    func stopReading() {
        voice.stopSpeaking()
    }

    /// Step to the next faster/slower preset (hotkeys).
    func nudgeSpeed(faster: Bool) {
        let c = SpeechSpeed.choices
        let next = faster ? c.first { $0 > speed + 0.001 } : c.last { $0 < speed - 0.001 }
        if let next { speed = next }
        add(.system, "Reading speed: \(SpeechSpeed.label(speed))")
    }

    /// Have the brain write a hand-off note and queue it for the main session.
    /// `done` gets true once it's queued. Waits for a running task to finish first.
    func mergeBack(_ done: ((Bool) -> Void)? = nil) {
        guard !merging else { return }
        guard hasConversation else {
            add(.system, "Nothing to merge yet.")
            done?(false)
            return
        }
        merging = true
        saidDuringMerge = false
        mergeDone = done
        stopReading()
        add(.system, thinking ? "Merging back once the current task finishes…" : "Merging back into the main session…")
        brain.send(["type": "merge"])
    }

    func hush() {
        stopReading()
        if thinking { brain.send(["type": "interrupt"]) }
    }

    // MARK: - output

    /// The listening chime `converse` plays before each mic open, played here when Claude has
    /// finished its turn (or is waiting on a permission answer) and said everything aloud.
    private func chimeIfYourTurn() {
        guard chimeDue, micOn, !voice.ownSpeechPending, !thinking || pending != nil else { return }
        chimeDue = false
        voice.chimeListening()
    }

    private func speak(_ text: String) {
        let spoken = VoiceMode.speakable(text)
        if !spoken.isEmpty { voice.say(spoken) }
    }

    func add(_ role: Entry.Role, _ text: String) {
        PanelLog.write("[\(role)] \(text)")
        entries.append(Entry(role: role, text: text))
        if entries.count > 300 { entries.removeFirst(entries.count - 300) }
    }
}
