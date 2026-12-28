import Foundation

/// Single source of truth for `FfiFrameRate` display strings, exact frame durations,
/// drop-frame eligibility, and SMPTE timecode/duration formatting across ResolveSync.
public enum FrameRateFormatting {
    public static func label(for fps: FfiFrameRate) -> String {
        switch fps {
        case .fps23976: return "23.976"
        case .fps24: return "24"
        case .fps25: return "25"
        case .fps2997: return "29.97"
        case .fps30: return "30"
        case .fps47952: return "47.952"
        case .fps48: return "48"
        case .fps50: return "50"
        case .fps5994: return "59.94"
        case .fps60: return "60"
        case .fps100: return "100"
        case .fps11988: return "119.88"
        case .fps120: return "120"
        }
    }

    public static func nominalFps(for fps: FfiFrameRate) -> Double {
        switch fps {
        case .fps23976: return 24_000.0 / 1001.0
        case .fps24: return 24.0
        case .fps25: return 25.0
        case .fps2997: return 30_000.0 / 1001.0
        case .fps30: return 30.0
        case .fps47952: return 48_000.0 / 1001.0
        case .fps48: return 48.0
        case .fps50: return 50.0
        case .fps5994: return 60_000.0 / 1001.0
        case .fps60: return 60.0
        case .fps100: return 100.0
        case .fps11988: return 120_000.0 / 1001.0
        case .fps120: return 120.0
        }
    }

    public static func nominalInt(for fps: FfiFrameRate) -> Int {
        switch fps {
        case .fps23976, .fps24: return 24
        case .fps25: return 25
        case .fps2997, .fps30: return 30
        case .fps47952, .fps48: return 48
        case .fps50: return 50
        case .fps5994, .fps60: return 60
        case .fps100: return 100
        case .fps11988, .fps120: return 120
        }
    }

    public static func frameDurationSeconds(for fps: FfiFrameRate?) -> Double? {
        guard let fps else { return nil }
        return 1.0 / nominalFps(for: fps)
    }

    public static func isDropFrameCapable(_ fps: FfiFrameRate) -> Bool {
        fps == .fps2997 || fps == .fps5994
    }

    public static func match(fps: Double) -> FfiFrameRate? {
        guard fps.isFinite, fps > 0 else { return nil }
        let candidates: [(FfiFrameRate, Double)] = [
            (.fps23976, 24_000.0 / 1001.0),
            (.fps24, 24.0),
            (.fps25, 25.0),
            (.fps2997, 30_000.0 / 1001.0),
            (.fps30, 30.0),
            (.fps47952, 48_000.0 / 1001.0),
            (.fps48, 48.0),
            (.fps50, 50.0),
            (.fps5994, 60_000.0 / 1001.0),
            (.fps60, 60.0),
            (.fps100, 100.0),
            (.fps11988, 120_000.0 / 1001.0),
            (.fps120, 120.0),
        ]
        guard let best = candidates.min(by: { abs($0.1 - fps) < abs($1.1 - fps) }),
              abs(best.1 - fps) <= 0.01
        else {
            return nil
        }
        return best.0
    }

    public static func formatTimecode(
        seconds: Double,
        fps: FfiFrameRate,
        dropFrame: Bool = false
    ) -> String {
        let safe = max(0.0, seconds)
        let exact = nominalFps(for: fps)
        let intRate = nominalInt(for: fps)
        let totalFrames = Int((safe * exact).rounded())
        let useDF = dropFrame && isDropFrameCapable(fps)
        let sep = useDF ? ";" : ":"

        let frameNumber: Int
        if useDF {
            let dropFrames = (fps == .fps2997) ? 2 : 4
            let framesPer10Min = intRate * 60 * 10 - dropFrames * 9
            let framesPerMin = intRate * 60 - dropFrames
            let d = totalFrames / framesPer10Min
            let m = totalFrames % framesPer10Min
            if m < dropFrames {
                frameNumber = totalFrames + dropFrames * 9 * d
            } else {
                frameNumber = totalFrames + dropFrames * 9 * d + dropFrames * ((m - dropFrames) / framesPerMin)
            }
        } else {
            frameNumber = totalFrames
        }

        let ff = frameNumber % intRate
        let totalSeconds = frameNumber / intRate
        let ss = totalSeconds % 60
        let mm = (totalSeconds / 60) % 60
        let hh = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d%@%02d", hh, mm, ss, sep, ff)
    }

    public static func formatShortDuration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let h = s / 3600
        let m = (s % 3600) / 60
        let rem = s % 60
        if h > 0 {
            return String(format: "%dh %02dm", h, m)
        }
        return String(format: "%d:%02d", m, rem)
    }
}
