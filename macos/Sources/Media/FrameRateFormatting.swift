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
        case .fps50: return "50"
        case .fps5994: return "59.94"
        case .fps60: return "60"
        }
    }

    public static func nominalFps(for fps: FfiFrameRate) -> Double {
        switch fps {
        case .fps23976: return 24_000.0 / 1001.0
        case .fps24: return 24.0
        case .fps25: return 25.0
        case .fps2997: return 30_000.0 / 1001.0
        case .fps30: return 30.0
        case .fps50: return 50.0
        case .fps5994: return 60_000.0 / 1001.0
        case .fps60: return 60.0
        }
    }

    public static func nominalInt(for fps: FfiFrameRate) -> Int {
        switch fps {
        case .fps23976, .fps24: return 24
        case .fps25: return 25
        case .fps2997, .fps30: return 30
        case .fps50: return 50
        case .fps5994, .fps60: return 60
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
        let candidates: [(FfiFrameRate, Double)] = [
            (.fps23976, 24_000.0 / 1001.0),
            (.fps24, 24.0),
            (.fps25, 25.0),
            (.fps2997, 30_000.0 / 1001.0),
            (.fps30, 30.0),
            (.fps50, 50.0),
            (.fps5994, 60_000.0 / 1001.0),
            (.fps60, 60.0),
        ]
        guard let best = candidates.min(by: { abs($0.1 - fps) < abs($1.1 - fps) }),
              abs(best.1 - fps) < 0.08
        else {
            return nil
        }
        return best.0
    }

    public static func formatTimecode(seconds: Double, fps: FfiFrameRate) -> String {
        let safe = max(0.0, seconds)
        let exact = nominalFps(for: fps)
        let intRate = nominalInt(for: fps)
        let totalFrames = Int((safe * exact).rounded())
        let ff = totalFrames % intRate
        let totalSeconds = totalFrames / intRate
        let ss = totalSeconds % 60
        let mm = (totalSeconds / 60) % 60
        let hh = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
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
