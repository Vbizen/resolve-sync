import Foundation

/// Optional `ffmpeg` / `ffprobe` fallback helpers for containers not natively demuxed
/// by AVFoundation or pure-Rust Symphonia/MXF (`BRAW`, `CRM`, `NEV`, `R3D`, `MTS`, `MKV`, exotic codecs).
///
/// Uses `SubprocessRunner` so stdout/stderr pipes are drained concurrently without deadlocking.
public enum FFmpegFallback {
    public static func locateExecutable(named name: String) -> String? {
        var candidates: [String] = []
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.appendingPathComponent(name).path)
        }
        if let resDir = Bundle.main.resourceURL {
            candidates.append(resDir.appendingPathComponent(name).path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ])
        let fm = FileManager.default
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    public static func decodeMonoPcm(
        ffmpegPath: String,
        mediaPath: String,
        targetSampleRate: UInt32
    ) -> [Float]? {
        guard let result = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: ffmpegPath),
            arguments: [
                "-v", "error",
                "-nostdin",
                "-vn", "-sn", "-dn",
                "-i", mediaPath,
                "-map", "0:a:0",
                "-ac", "1",
                "-ar", String(targetSampleRate),
                "-f", "f32le",
                "pipe:1",
            ],
            captureStderr: false
        ),
            result.terminationStatus == 0,
            result.stdout.count >= MemoryLayout<Float>.size
        else {
            return nil
        }

        let raw = result.stdout
        let count = raw.count / MemoryLayout<Float>.size
        var samples = [Float](repeating: 0, count: count)
        _ = samples.withUnsafeMutableBytes { dst in
            raw.copyBytes(to: dst, count: count * MemoryLayout<Float>.size)
        }
        return samples
    }

    public static func probe(
        ffprobePath: String,
        path: String,
        fileSize: UInt64,
        creationUnix: Int64?
    ) -> FfiMediaMetadata? {
        guard let result = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: ffprobePath),
            arguments: [
                "-v", "error",
                "-print_format", "json",
                "-show_format",
                "-show_streams",
                path,
            ],
            captureStderr: false
        ),
            result.terminationStatus == 0,
            let json = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: Any]
        else {
            return nil
        }

        var durationSec: Double = 0
        var timecodeTag: String? = nil
        var cameraDeviceId: String? = nil
        if let fmt = json["format"] as? [String: Any] {
            if let durStr = fmt["duration"] as? String,
               let d = Double(durStr), d.isFinite, d > 0
            {
                durationSec = d
            }
            if let tags = fmt["tags"] as? [String: Any] {
                timecodeTag = TimecodeParsers.extractTimecodeTag(from: tags)
                for key in ["com.apple.quicktime.model", "model", "originator", "encoder"] {
                    if let val = tags[key] as? String {
                        let t = val.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty && !t.lowercased().hasPrefix("lavf") {
                            cameraDeviceId = t
                            break
                        }
                    }
                }
            }
        }

        var detectedFps: FfiFrameRate? = nil
        var isVfr = false
        var videoWidth: UInt32? = nil
        var videoHeight: UInt32? = nil
        var sampleRate: UInt32 = 48_000
        var totalChannels: Int = 0
        var sawAudioStream = false

        func parseRationalRate(_ raw: String?) -> Double? {
            guard let raw else { return nil }
            let parts = raw.split(separator: "/")
            guard parts.count == 2,
                  let num = Double(parts[0]),
                  let den = Double(parts[1]),
                  den > 0, num > 0
            else {
                return nil
            }
            return num / den
        }

        if let streams = json["streams"] as? [[String: Any]] {
            for stream in streams {
                if timecodeTag == nil, let tags = stream["tags"] as? [String: Any] {
                    timecodeTag = TimecodeParsers.extractTimecodeTag(from: tags)
                }
                let codecType = stream["codec_type"] as? String
                if codecType == "video", detectedFps == nil {
                    let avgRate = parseRationalRate(stream["avg_frame_rate"] as? String)
                    let realRate = parseRationalRate(stream["r_frame_rate"] as? String)
                    if let fpsVal = avgRate ?? realRate {
                        detectedFps = FrameRateFormatting.match(fps: fpsVal)
                    }
                    if let a = avgRate, let r = realRate, max(a, r) > 0 {
                        if abs(a - r) / max(a, r) > 0.015 {
                            isVfr = true
                        }
                    }
                    if var w = stream["width"] as? Int, var h = stream["height"] as? Int, w > 0, h > 0 {
                        if let tags = stream["tags"] as? [String: Any],
                           let rotStr = tags["rotate"] as? String,
                           let rot = Int(rotStr),
                           abs(rot) % 180 == 90
                        {
                            swap(&w, &h)
                        }
                        videoWidth = UInt32(w)
                        videoHeight = UInt32(h)
                    }
                } else if codecType == "audio" {
                    sawAudioStream = true
                    if let srStr = stream["sample_rate"] as? String, let sr = UInt32(srStr), sr > 0 {
                        sampleRate = sr
                    }
                    if let ch = stream["channels"] as? Int, ch > 0 {
                        totalChannels += ch
                    }
                    if durationSec <= 0,
                       let durStr = stream["duration"] as? String,
                       let d = Double(durStr), d.isFinite, d > 0
                    {
                        durationSec = d
                    }
                }
            }
        }
        let channels: UInt16 = sawAudioStream ? UInt16(min(Int(UInt16.max), max(1, totalChannels))) : 0

        guard durationSec > 0 else { return nil }
        let startTcSeconds = timecodeTag.flatMap { TimecodeParsers.parseSmpteTimecode($0, fps: detectedFps) }

        return FfiMediaMetadata(
            path: path,
            fileSize: fileSize,
            sampleRate: sampleRate,
            channels: channels,
            durationSeconds: durationSec,
            frameRate: detectedFps,
            startTimecodeSeconds: startTcSeconds,
            creationTimestampUnix: creationUnix,
            audioLtcSeconds: nil,
            isVfr: isVfr,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            cameraDeviceId: cameraDeviceId
        )
    }

    public static func readTimecodeSeconds(
        ffprobePath: String,
        path: String,
        fallbackFps: FfiFrameRate?
    ) -> Double? {
        guard let result = try? SubprocessRunner.run(
            executableURL: URL(fileURLWithPath: ffprobePath),
            arguments: [
                "-v", "error",
                "-show_entries", "format_tags=timecode:stream_tags=timecode",
                "-of", "default=noprint_wrappers=1:nokey=1",
                path,
            ],
            captureStderr: false
        ),
            result.terminationStatus == 0
        else {
            return nil
        }

        for line in result.stdoutString.split(whereSeparator: \.isNewline) {
            if let tc = TimecodeParsers.parseSmpteTimecode(String(line), fps: fallbackFps) {
                return tc
            }
        }
        return nil
    }
}
