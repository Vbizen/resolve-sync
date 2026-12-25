import Foundation

/// Generates a realistic self-contained multi-camera wedding mini-shoot (48 kHz 16-bit WAVs)
/// on disk so users can test full audio sync, Metal waveforms, Mute/Solo playback,
/// duplicate card filenames (`C0001.wav`), unmatched B-roll, and Resolve FCPXML export
/// immediately on first launch.
public enum SampleShootGenerator {
    public struct GeneratedTrack: Sendable {
        public let name: String
        public let kind: FfiTrackKind
        public let files: [URL]
    }

    public static func generate(in rootDir: URL) throws -> [GeneratedTrack] {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootDir.path) {
            try? fm.removeItem(at: rootDir)
        }
        let zoomDir = rootDir.appendingPathComponent("Zoom_Master", isDirectory: true)
        let camADir = rootDir.appendingPathComponent("Cam_A", isDirectory: true)
        let camBDir = rootDir.appendingPathComponent("Cam_B", isDirectory: true)
        try fm.createDirectory(at: zoomDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: camADir, withIntermediateDirectories: true)
        try fm.createDirectory(at: camBDir, withIntermediateDirectories: true)

        let sr = 48_000
        let master = synthesizeSpeechAndClaps(sampleRate: sr, durationSeconds: 24.0, seed: 2026)

        // 1. Master external audio recorder (0.0s .. 22.0s)
        let zoomURL = zoomDir.appendingPathComponent("Ceremony_Zoom.wav")
        try writeMonoWav16(Array(master[0..<(22 * sr)]), sampleRate: sr, to: zoomURL)

        // 2. Cam A clip starting at +2.500s with simulated room echo + scratch mic noise
        let camAURL = camADir.appendingPathComponent("C0001.wav")
        let camASlice = renderNoisyMic(
            master: master,
            sampleRate: sr,
            startSec: 2.500,
            durSec: 14.0,
            noiseLevel: 0.08,
            seed: 111
        )
        try writeMonoWav16(camASlice, sampleRate: sr, to: camAURL)

        // 3. Cam B clip with the EXACT same filename `C0001.wav` starting at +5.125s
        let camBURL = camBDir.appendingPathComponent("C0001.wav")
        let camBSlice = renderNoisyMic(
            master: master,
            sampleRate: sr,
            startSec: 5.125,
            durSec: 13.0,
            noiseLevel: 0.10,
            seed: 222
        )
        try writeMonoWav16(camBSlice, sampleRate: sr, to: camBURL)

        // 4. Independent unmatched B-roll clip on Cam A (demonstrates Unmatched Drawer)
        let brollURL = camADir.appendingPathComponent("BROLL_Unmatched.wav")
        let broll = synthesizeSpeechAndClaps(sampleRate: sr, durationSeconds: 8.0, seed: 9999)
        try writeMonoWav16(broll, sampleRate: sr, to: brollURL)

        return [
            GeneratedTrack(name: "Cam A", kind: .camera, files: [camAURL, brollURL]),
            GeneratedTrack(name: "Cam B", kind: .camera, files: [camBURL]),
            GeneratedTrack(name: "Zoom Master", kind: .externalAudio, files: [zoomURL]),
        ]
    }

    private static func synthesizeSpeechAndClaps(
        sampleRate: Int,
        durationSeconds: Double,
        seed: UInt64
    ) -> [Float] {
        let n = Int(Double(sampleRate) * durationSeconds)
        var out = [Float](repeating: 0, count: n)
        var s = seed
        func nextUnit() -> Float {
            s = s &* 6364136223846793005 &+ 1
            return (Float(s >> 33) / Float(UInt32.max)) * 2.0 - 1.0
        }

        var phase1: Float = 0
        var phase2: Float = 0
        var segLeft = 0
        var f1: Float = 520
        var f2: Float = 1480
        var amp: Float = 0.5
        let twoPi = Float.pi * 2.0
        let invSr = 1.0 / Float(sampleRate)

        for i in 0..<n {
            if segLeft <= 0 {
                segLeft = Int((nextUnit() * 0.5 + 0.5) * Float(sampleRate) * 0.75) + sampleRate / 4
                f1 = 360 + (nextUnit() * 0.5 + 0.5) * 620
                f2 = 1100 + (nextUnit() * 0.5 + 0.5) * 1450
                amp = 0.30 + (nextUnit() * 0.5 + 0.5) * 0.45
            }
            segLeft -= 1
            phase1 += twoPi * f1 * invSr
            phase2 += twoPi * f2 * invSr
            let sample = amp * (0.45 * sin(phase1) + 0.35 * sin(phase2) + 0.28 * nextUnit())
            out[i] = max(-0.95, min(0.95, sample))
        }
        return out
    }

    private static func renderNoisyMic(
        master: [Float],
        sampleRate: Int,
        startSec: Double,
        durSec: Double,
        noiseLevel: Float,
        seed: UInt64
    ) -> [Float] {
        let startIdx = Int(startSec * Double(sampleRate))
        let count = Int(durSec * Double(sampleRate))
        let echoDelay = Int(0.024 * Double(sampleRate))
        var s = seed
        func nextUnit() -> Float {
            s = s &* 6364136223846793005 &+ 1
            return (Float(s >> 33) / Float(UInt32.max)) * 2.0 - 1.0
        }

        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let idx = min(master.count - 1, startIdx + i)
            var v = master[idx] * 0.75
            if i >= echoDelay {
                v += master[min(master.count - 1, startIdx + i - echoDelay)] * 0.22
            }
            v += noiseLevel * nextUnit()
            out[i] = max(-0.98, min(0.98, v))
        }
        return out
    }

    private static func writeMonoWav16(_ samples: [Float], sampleRate: Int, to url: URL) throws {
        let dataBytes = UInt32(samples.count * 2)
        var data = Data(capacity: 44 + Int(dataBytes))

        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendU32(36 + dataBytes)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendU32(16)                      // PCM chunk size
        appendU16(1)                       // PCM format
        appendU16(1)                       // Mono
        appendU32(UInt32(sampleRate))
        appendU32(UInt32(sampleRate * 2))  // Byte rate
        appendU16(2)                       // Block align
        appendU16(16)                      // Bits per sample
        data.append(contentsOf: "data".utf8)
        appendU32(dataBytes)

        for s in samples {
            var sample16 = Int16(max(-1.0, min(1.0, s)) * 32767.0).littleEndian
            withUnsafeBytes(of: &sample16) { data.append(contentsOf: $0) }
        }
        try data.write(to: url, options: .atomic)
    }
}
