use crate::gcc_phat::gcc_phat_window;

/// Clock drift estimate measured between the start and end of a long overlapping pair.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DriftMeasurement {
    /// Positive ppm means clip B's clock runs slower (or B drifts later relative to A over time).
    pub ppm: f64,
    /// Span between start and end measurement windows in seconds.
    pub span_seconds: f64,
    pub start_z_score: f32,
    pub end_z_score: f32,
}

/// Detect clock drift on long overlapping clip pairs by comparing GCC-PHAT offsets near the
/// beginning and near the end of their overlap.
pub fn measure_clock_drift(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    mid_offset_seconds: f64,
    min_overlap_seconds: f64,
    min_z_score: f32,
) -> Option<DriftMeasurement> {
    let sr = sample_rate as f64;
    let dur_a = pcm_a.len() as f64 / sr;
    let dur_b = pcm_b.len() as f64 / sr;

    let overlap_start_a = mid_offset_seconds.max(0.0);
    let overlap_end_a = dur_a.min(mid_offset_seconds + dur_b);
    let overlap_len = overlap_end_a - overlap_start_a;

    if overlap_len < min_overlap_seconds {
        return None;
    }

    let win_sec = 8.0f64.min(overlap_len * 0.2);
    let margin = win_sec * 0.6;
    let start_center = overlap_start_a + margin;
    let end_center = overlap_end_a - margin;
    if end_center - start_center < min_overlap_seconds * 0.5 {
        return None;
    }

    // Search ±0.5 s around mid_offset (covers up to ±500 ppm over 1000s span)
    let start_res = gcc_phat_window(
        pcm_a,
        pcm_b,
        sample_rate,
        start_center,
        mid_offset_seconds,
        win_sec,
        0.5,
    )?;
    let end_res = gcc_phat_window(
        pcm_a,
        pcm_b,
        sample_rate,
        end_center,
        mid_offset_seconds,
        win_sec,
        0.5,
    )?;

    if start_res.z_score < min_z_score || end_res.z_score < min_z_score {
        return None;
    }
    if start_res.psr < 1.6 || end_res.psr < 1.6 {
        return None;
    }

    let dt = end_res.window_center_a_seconds - start_res.window_center_a_seconds;
    if dt <= 10.0 {
        return None;
    }

    let delta_offset = end_res.offset_seconds - start_res.offset_seconds;
    let ppm = (delta_offset / dt) * 1_000_000.0;

    Some(DriftMeasurement {
        ppm,
        span_seconds: dt,
        start_z_score: start_res.z_score,
        end_z_score: end_res.z_score,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_40_ppm_clock_drift_over_300_seconds() {
        let sr = 8_000u32;
        let dur_sec = 300;
        let n = sr as usize * dur_sec;

        // Deterministic broadband audio
        let mut s = 12345u64;
        let mut a = Vec::with_capacity(n);
        for _ in 0..n {
            s = s.wrapping_mul(6364136223846793005).wrapping_add(1);
            a.push(((s >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0);
        }

        // Synthesize clip B drifted by +40 ppm (recorder runs slightly fast => reads ahead by 40 ppm)
        let drift_rate = 1.0 + 40.0e-6;
        let b_len = n - 200;
        let mut b = Vec::with_capacity(b_len);
        for i in 0..b_len {
            let pos = i as f64 * drift_rate;
            let idx = (pos.floor() as usize).min(n - 2);
            let frac = (pos - idx as f64) as f32;
            b.push(a[idx] * (1.0 - frac) + a[idx + 1] * frac);
        }

        let m = measure_clock_drift(&a, &b, sr, 0.0, 120.0, 10.0).unwrap();
        assert!(
            (m.ppm.abs() - 40.0).abs() < 3.0,
            "expected ~40 ppm drift, got {:.2} ppm",
            m.ppm
        );
    }
}
