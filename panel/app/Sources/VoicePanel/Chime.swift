import AVFoundation
import CoreAudio
import Foundation

/// VoiceMode's "listening" chime: the two rising tones `converse` plays each time it opens
/// the mic (`voice_mode.core.play_chime_start`: 800 → 1000 Hz, 0.1 s each, 10 ms fades,
/// louder on Bluetooth). The panel's mic is always open, so it plays this when it's your
/// turn to talk instead.
enum Chime {
    private static let sampleRate = 24_000.0
    private static var player: AVAudioPlayer?

    /// Plays the chime and returns how long it lasts (seconds), or nil if it didn't play.
    @discardableResult
    static func playListening(leadingSilence: Double = 0.1, trailingSilence: Double = 0.2) -> Double? {
        let tone = 0.1, fade = 0.01
        let amplitude = outputIsBluetooth() ? 0.15 : 0.075
        var samples = [Int16](repeating: 0, count: Int(sampleRate * leadingSilence))
        let n = Int(sampleRate * tone), f = Int(sampleRate * fade)
        for freq in [800.0, 1000.0] {
            for i in 0..<n {
                var s = amplitude * sin(2 * .pi * freq * Double(i) / sampleRate)
                if i < f { s *= Double(i) / Double(f) }
                if i >= n - f { s *= Double(n - 1 - i) / Double(f) }
                samples.append(Int16(s * 32767))
            }
        }
        samples += [Int16](repeating: 0, count: Int(sampleRate * trailingSilence))
        guard let p = try? AVAudioPlayer(data: wav(samples)) else { return nil }
        player = p   // keep it alive until it finishes
        p.play()
        return Double(samples.count) / sampleRate
    }

    private static func wav(_ samples: [Int16]) -> Data {
        var d = Data()
        func put<T>(_ v: T) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + bytes).littleEndian)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16).littleEndian)
        put(UInt16(1).littleEndian); put(UInt16(1).littleEndian)                 // PCM, mono
        put(UInt32(sampleRate).littleEndian); put(UInt32(sampleRate * 2).littleEndian)
        put(UInt16(2).littleEndian); put(UInt16(16).littleEndian)
        d.append(contentsOf: Array("data".utf8)); put(bytes.littleEndian)
        samples.forEach { put($0.littleEndian) }
        return d
    }

    private static func outputIsBluetooth() -> Bool {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr
        else { return false }
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}
