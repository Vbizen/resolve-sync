use serde::{Deserialize, Serialize};
use std::fmt;

/// Exact rational timestamp in seconds (`num / den`), suitable for lossless FCPXML
/// and frame/sample timing without floating-point drift.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RationalTime {
    pub num: i64,
    pub den: i64,
}

impl RationalTime {
    pub const ZERO: Self = Self { num: 0, den: 1 };

    pub fn new(num: i64, den: i64) -> Self {
        Self::checked_new(num, den).expect("RationalTime denominator cannot be zero or overflow")
    }

    pub fn checked_new(num: i64, den: i64) -> Option<Self> {
        if den == 0 {
            return None;
        }
        let (num, den): (i128, i128) = if den < 0 {
            (-(num as i128), -(den as i128))
        } else {
            (num as i128, den as i128)
        };
        if num == 0 {
            return Some(Self::ZERO);
        }
        let g = gcd_u128(num.unsigned_abs(), den.unsigned_abs()) as i128;
        let rn = i64::try_from(num / g).ok()?;
        let rd = i64::try_from(den / g).ok()?;
        Some(Self { num: rn, den: rd })
    }

    pub fn from_i128_reduced(num: i128, den: i128) -> Option<Self> {
        if den == 0 {
            return None;
        }
        let (num, den) = if den < 0 { (-num, -den) } else { (num, den) };
        if num == 0 {
            return Some(Self::ZERO);
        }
        let g = gcd_u128(num.unsigned_abs(), den.unsigned_abs()) as i128;
        let rn = i64::try_from(num / g).ok()?;
        let rd = i64::try_from(den / g).ok()?;
        Some(Self { num: rn, den: rd })
    }

    pub fn checked_add(self, rhs: Self) -> Option<Self> {
        let num = (self.num as i128)
            .checked_mul(rhs.den as i128)?
            .checked_add((rhs.num as i128).checked_mul(self.den as i128)?)?;
        let den = (self.den as i128).checked_mul(rhs.den as i128)?;
        Self::from_i128_reduced(num, den)
    }

    pub fn checked_sub(self, rhs: Self) -> Option<Self> {
        let num = (self.num as i128)
            .checked_mul(rhs.den as i128)?
            .checked_sub((rhs.num as i128).checked_mul(self.den as i128)?)?;
        let den = (self.den as i128).checked_mul(rhs.den as i128)?;
        Self::from_i128_reduced(num, den)
    }

    pub fn from_samples(samples: i64, sample_rate: u32) -> Self {
        Self::new(samples, sample_rate.max(1) as i64)
    }

    pub fn from_frame_index(frame: i64, fps: FrameRate) -> Self {
        let fd = fps.frame_duration();
        let num = (frame as i128) * (fd.num as i128);
        Self::from_i128_reduced(num, fd.den as i128).unwrap_or(Self::ZERO)
    }

    /// Deterministically convert this exact rational time to the nearest integer frame index
    /// at `fps` (round-half-away-from-zero using `i128` arithmetic, zero float drift).
    pub fn to_frame_index_nearest(self, fps: FrameRate) -> i64 {
        let (rate_num, rate_den) = fps.as_rational();
        let num = (self.num as i128) * (rate_num as i128);
        let den = (self.den as i128) * (rate_den as i128);
        if den == 0 {
            return 0;
        }
        round_div_i128(num, den) as i64
    }

    /// Deterministically convert this exact rational time to the nearest integer sample index
    /// at `sample_rate` (round-half-away-from-zero using `i128` arithmetic).
    pub fn to_sample_index_nearest(self, sample_rate: u32) -> i64 {
        let sr = sample_rate.max(1) as i128;
        let num = (self.num as i128) * sr;
        let den = self.den as i128;
        round_div_i128(num, den) as i64
    }

    pub fn from_seconds_quantized(seconds: f64, timescale: i64) -> Self {
        if !seconds.is_finite() || timescale <= 0 {
            return Self::ZERO;
        }
        let ticks = (seconds * timescale as f64).round();
        if !ticks.is_finite() {
            return Self::ZERO;
        }
        Self::from_i128_reduced(ticks as i128, timescale as i128).unwrap_or(Self::ZERO)
    }

    pub fn to_seconds(self) -> f64 {
        self.num as f64 / self.den as f64
    }

    /// Snap a floating-point offset in seconds to the nearest video frame boundary
    /// using `i128` rational reduction so long (24h+) timelines never overflow or drift.
    pub fn snap_to_frame(seconds: f64, fps: FrameRate) -> Self {
        if !seconds.is_finite() {
            return Self::ZERO;
        }
        let frame_dur = fps.frame_duration();
        let frames_f = (seconds * (frame_dur.den as f64) / (frame_dur.num as f64)).round();
        if !frames_f.is_finite() {
            return Self::ZERO;
        }
        let frames = frames_f as i64;
        Self::from_i128_reduced((frames as i128) * (frame_dur.num as i128), frame_dur.den as i128)
            .unwrap_or(Self::ZERO)
    }

    /// Format in FCPXML rational seconds notation (e.g. `"1001/24000s"` or `"0s"`).
    pub fn to_fcpxml_string(self) -> String {
        if self.num == 0 {
            "0s".to_string()
        } else if self.den == 1 {
            format!("{}s", self.num)
        } else {
            format!("{}/{}s", self.num, self.den)
        }
    }
}

impl fmt::Display for RationalTime {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.to_fcpxml_string())
    }
}

/// Standard broadcast, cinema, and high-frame-rate timebases.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum FrameRate {
    Fps23_976,
    Fps24,
    Fps25,
    Fps29_97,
    Fps30,
    Fps47_952,
    Fps48,
    Fps50,
    Fps59_94,
    Fps60,
    Fps100,
    Fps119_88,
    Fps120,
}

impl FrameRate {
    pub const ALL: [FrameRate; 13] = [
        FrameRate::Fps23_976,
        FrameRate::Fps24,
        FrameRate::Fps25,
        FrameRate::Fps29_97,
        FrameRate::Fps30,
        FrameRate::Fps47_952,
        FrameRate::Fps48,
        FrameRate::Fps50,
        FrameRate::Fps59_94,
        FrameRate::Fps60,
        FrameRate::Fps100,
        FrameRate::Fps119_88,
        FrameRate::Fps120,
    ];

    /// Exact frame duration in rational seconds (`num / den`).
    pub fn frame_duration(self) -> RationalTime {
        match self {
            FrameRate::Fps23_976 => RationalTime { num: 1001, den: 24_000 },
            FrameRate::Fps24 => RationalTime { num: 1, den: 24 },
            FrameRate::Fps25 => RationalTime { num: 1, den: 25 },
            FrameRate::Fps29_97 => RationalTime { num: 1001, den: 30_000 },
            FrameRate::Fps30 => RationalTime { num: 1, den: 30 },
            FrameRate::Fps47_952 => RationalTime { num: 1001, den: 48_000 },
            FrameRate::Fps48 => RationalTime { num: 1, den: 48 },
            FrameRate::Fps50 => RationalTime { num: 1, den: 50 },
            FrameRate::Fps59_94 => RationalTime { num: 1001, den: 60_000 },
            FrameRate::Fps60 => RationalTime { num: 1, den: 60 },
            FrameRate::Fps100 => RationalTime { num: 1, den: 100 },
            FrameRate::Fps119_88 => RationalTime { num: 1001, den: 120_000 },
            FrameRate::Fps120 => RationalTime { num: 1, den: 120 },
        }
    }

    /// Exact frames-per-second rational (`num / den`, e.g. `(24000, 1001)`).
    pub fn as_rational(self) -> (i64, i64) {
        let fd = self.frame_duration();
        (fd.den, fd.num)
    }

    /// Nominal integer timebase used in SMPTE timecode / XMEML `<timebase>`.
    pub fn nominal_int(self) -> u32 {
        match self {
            FrameRate::Fps23_976 | FrameRate::Fps24 => 24,
            FrameRate::Fps25 => 25,
            FrameRate::Fps29_97 | FrameRate::Fps30 => 30,
            FrameRate::Fps47_952 | FrameRate::Fps48 => 48,
            FrameRate::Fps50 => 50,
            FrameRate::Fps59_94 | FrameRate::Fps60 => 60,
            FrameRate::Fps100 => 100,
            FrameRate::Fps119_88 | FrameRate::Fps120 => 120,
        }
    }

    /// True for NTSC fractional (1000/1001) frame rates.
    pub fn is_ntsc(self) -> bool {
        self.frame_duration().num == 1001
    }

    /// True only for SMPTE drop-frame capable rates (29.97 and 59.94 fps; 119.88 is NDF by convention).
    pub fn is_drop_frame_capable(self) -> bool {
        matches!(self, FrameRate::Fps29_97 | FrameRate::Fps59_94)
    }

    pub fn as_f64(self) -> f64 {
        let (num, den) = self.as_rational();
        num as f64 / den as f64
    }

    /// Match an exact rational frames-per-second (`num / den`) first, distinguishing
    /// 23.976 vs 24, 29.97 vs 30, 47.952 vs 48, 59.94 vs 60, and 119.88 vs 120 strictly.
    pub fn from_rational(num: i64, den: i64) -> Option<Self> {
        if num <= 0 || den <= 0 {
            return None;
        }
        let g = gcd_u128(num.unsigned_abs() as u128, den.unsigned_abs() as u128) as i64;
        let rn = num / g;
        let rd = den / g;
        for candidate in Self::ALL {
            let (cn, cd) = candidate.as_rational();
            if rn == cn && rd == cd {
                return Some(candidate);
            }
        }
        // Fallback only for tightly equivalent container encodings (e.g., 23976/1000)
        Self::from_approx_fps(num as f64 / den as f64)
    }

    /// Match a floating-point FPS within a tight tolerance (`0.01` fps) so fractional NTSC
    /// rates (`23.976`, `29.97`, `47.952`, `59.94`, `119.88`) never collide with integer rates
    /// and ambiguous/unsupported rates return `None` instead of guessing silently.
    pub fn from_approx_fps(fps: f64) -> Option<Self> {
        if !fps.is_finite() || fps <= 0.0 {
            return None;
        }
        Self::ALL
            .into_iter()
            .min_by(|a, b| {
                (a.as_f64() - fps)
                    .abs()
                    .total_cmp(&(b.as_f64() - fps).abs())
            })
            .filter(|best| (best.as_f64() - fps).abs() <= 0.01)
    }
}

fn round_div_i128(num: i128, den: i128) -> i128 {
    debug_assert!(den > 0);
    if num >= 0 {
        (num + den / 2) / den
    } else {
        (num - den / 2) / den
    }
}

fn gcd_u128(mut a: u128, mut b: u128) -> u128 {
    while b != 0 {
        let r = a % b;
        a = b;
        b = r;
    }
    a
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rational_time_reduces_and_formats() {
        assert_eq!(RationalTime::new(24000, 48000), RationalTime::new(1, 2));
        assert_eq!(RationalTime::new(0, 48000).to_fcpxml_string(), "0s");
        assert_eq!(
            FrameRate::Fps23_976.frame_duration().to_fcpxml_string(),
            "1001/24000s"
        );
        assert_eq!(
            FrameRate::Fps119_88.frame_duration().to_fcpxml_string(),
            "1001/120000s"
        );
    }

    #[test]
    fn frame_snapping_works_for_ntsc() {
        let snapped = RationalTime::snap_to_frame(0.0835, FrameRate::Fps23_976);
        assert_eq!(snapped, RationalTime::new(2002, 24_000));
    }

    #[test]
    fn exact_rational_and_tight_tolerance_separate_ntsc_and_integer_rates() {
        assert_eq!(FrameRate::from_rational(24000, 1001), Some(FrameRate::Fps23_976));
        assert_eq!(FrameRate::from_rational(24, 1), Some(FrameRate::Fps24));
        assert_eq!(FrameRate::from_rational(30000, 1001), Some(FrameRate::Fps29_97));
        assert_eq!(FrameRate::from_rational(30, 1), Some(FrameRate::Fps30));
        assert_eq!(FrameRate::from_rational(48000, 1001), Some(FrameRate::Fps47_952));
        assert_eq!(FrameRate::from_rational(48, 1), Some(FrameRate::Fps48));
        assert_eq!(FrameRate::from_rational(60000, 1001), Some(FrameRate::Fps59_94));
        assert_eq!(FrameRate::from_rational(60, 1), Some(FrameRate::Fps60));
        assert_eq!(FrameRate::from_rational(100, 1), Some(FrameRate::Fps100));
        assert_eq!(FrameRate::from_rational(120000, 1001), Some(FrameRate::Fps119_88));
        assert_eq!(FrameRate::from_rational(120, 1), Some(FrameRate::Fps120));
        assert_eq!(FrameRate::from_rational(48000, 2002), Some(FrameRate::Fps23_976));

        // Common camera metadata approximations
        assert_eq!(FrameRate::from_approx_fps(23.976), Some(FrameRate::Fps23_976));
        assert_eq!(FrameRate::from_approx_fps(23.98), Some(FrameRate::Fps23_976));
        assert_eq!(FrameRate::from_approx_fps(24.0), Some(FrameRate::Fps24));
        assert_eq!(FrameRate::from_approx_fps(59.94), Some(FrameRate::Fps59_94));
        assert_eq!(FrameRate::from_approx_fps(119.88), Some(FrameRate::Fps119_88));

        // Ambiguous or unsupported rates must NOT be guessed silently
        assert_eq!(FrameRate::from_approx_fps(23.988), None);
        assert_eq!(FrameRate::from_approx_fps(24.04), None);
        assert_eq!(FrameRate::from_approx_fps(15.0), None);
        assert_eq!(FrameRate::from_approx_fps(f64::NAN), None);
    }

    #[test]
    fn long_duration_rational_roundtrip_has_zero_drift_up_to_24_hours() {
        let durations_sec = [60.0, 600.0, 3600.0, 7200.0, 14400.0, 21600.0, 43200.0, 86400.0];
        for fps in FrameRate::ALL {
            for dur in durations_sec {
                let frame_idx = (dur * fps.as_f64()).round() as i64;
                let rt = RationalTime::from_frame_index(frame_idx, fps);
                let back = rt.to_frame_index_nearest(fps);
                assert_eq!(back, frame_idx, "drift at {fps:?} for {dur}s");
            }
        }
        // Check 24h at 192 kHz sample accuracy
        let samples_24h = 86_400i64 * 192_000i64;
        let rt_audio = RationalTime::from_samples(samples_24h, 192_000);
        assert_eq!(rt_audio, RationalTime::new(86_400, 1));
        assert_eq!(rt_audio.to_sample_index_nearest(192_000), samples_24h);
    }
}
