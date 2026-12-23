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
        assert!(den != 0, "RationalTime denominator cannot be zero");
        let (num, den) = if den < 0 { (-num, -den) } else { (num, den) };
        if num == 0 {
            return Self::ZERO;
        }
        let g = gcd(num.unsigned_abs(), den.unsigned_abs()) as i64;
        Self {
            num: num / g,
            den: den / g,
        }
    }

    pub fn from_samples(samples: i64, sample_rate: u32) -> Self {
        Self::new(samples, sample_rate as i64)
    }

    pub fn from_seconds_quantized(seconds: f64, timescale: i64) -> Self {
        let ticks = (seconds * timescale as f64).round() as i64;
        Self::new(ticks, timescale)
    }

    pub fn to_seconds(self) -> f64 {
        self.num as f64 / self.den as f64
    }

    /// Snap a floating-point offset in seconds to the nearest video frame boundary.
    pub fn snap_to_frame(seconds: f64, fps: FrameRate) -> Self {
        let frame_dur = fps.frame_duration();
        let frames = (seconds / frame_dur.to_seconds()).round() as i64;
        Self::new(frames * frame_dur.num, frame_dur.den)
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

/// Standard broadcast and cinema frame rates supported by DaVinci Resolve timelines.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum FrameRate {
    Fps23_976,
    Fps24,
    Fps25,
    Fps29_97,
    Fps30,
    Fps50,
    Fps59_94,
    Fps60,
}

impl FrameRate {
    /// Exact frame duration in rational seconds.
    pub fn frame_duration(self) -> RationalTime {
        match self {
            FrameRate::Fps23_976 => RationalTime::new(1001, 24_000),
            FrameRate::Fps24 => RationalTime::new(1, 24),
            FrameRate::Fps25 => RationalTime::new(1, 25),
            FrameRate::Fps29_97 => RationalTime::new(1001, 30_000),
            FrameRate::Fps30 => RationalTime::new(1, 30),
            FrameRate::Fps50 => RationalTime::new(1, 50),
            FrameRate::Fps59_94 => RationalTime::new(1001, 60_000),
            FrameRate::Fps60 => RationalTime::new(1, 60),
        }
    }

    pub fn as_f64(self) -> f64 {
        1.0 / self.frame_duration().to_seconds()
    }

    pub fn from_approx_fps(fps: f64) -> Option<Self> {
        let candidates = [
            FrameRate::Fps23_976,
            FrameRate::Fps24,
            FrameRate::Fps25,
            FrameRate::Fps29_97,
            FrameRate::Fps30,
            FrameRate::Fps50,
            FrameRate::Fps59_94,
            FrameRate::Fps60,
        ];
        candidates
            .into_iter()
            .min_by(|a, b| {
                (a.as_f64() - fps)
                    .abs()
                    .total_cmp(&(b.as_f64() - fps).abs())
            })
            .filter(|best| (best.as_f64() - fps).abs() < 0.05)
    }
}

fn gcd(mut a: u64, mut b: u64) -> u64 {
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
    }

    #[test]
    fn frame_snapping_works_for_ntsc() {
        let snapped = RationalTime::snap_to_frame(0.0835, FrameRate::Fps23_976);
        assert_eq!(snapped, RationalTime::new(2002, 24_000));
    }
}
