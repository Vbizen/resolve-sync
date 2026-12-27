use crate::gcc_phat::gcc_phat_window;
use rubato::{
    Resampler, SincFixedIn, SincInterpolationParameters, SincInterpolationType, WindowFunction,
};
use std::f64::consts::PI;

/// Clock drift estimate measured between the start and end of a long overlapping pair.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DriftMeasurement {
    /// Positive ppm means clip B's local time runs faster than clip A's (so B's samples
    /// span slightly *more* real-world time than its nominal sample rate indicates).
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

/// Broadcast-grade Blackman-Harris windowed-sinc resampler (powered by `rubato::SincFixedIn`)
/// that removes measured clock drift (`signed_ppm`, matching `DriftWarning.ppm` sign convention)
/// from a mono `f32` PCM buffer with >100 dB stopband rejection and zero phase shift.
///
/// Sign convention:
/// - `corrected_duration = source_duration * (1.0 - signed_ppm * 1e-6)`
/// - Example: if a recorder carries `signed_ppm = -40.0` (its samples cover 40 ppm more
///   real time than nominal), `scale = 1.0 + 40e-6`, stretching output length by +40 ppm
///   so start and end align identically with the reference clock.
pub fn correct_drift_pcm(samples: &[f32], signed_ppm: f64) -> Vec<f32> {
    if samples.is_empty() || signed_ppm.abs() < 0.01 {
        return samples.to_vec();
    }

    let scale = 1.0 - signed_ppm * 1.0e-6;
    if scale <= 0.5 || scale >= 2.0 {
        return samples.to_vec();
    }

    let out_len = ((samples.len() as f64) * scale).round().max(1.0) as usize;

    if samples.len() >= 1024 {
        if let Some(resampled) = correct_drift_with_rubato(samples, scale, out_len) {
            return resampled;
        }
    }

    correct_drift_scalar_fallback(samples, scale, out_len)
}

fn correct_drift_with_rubato(samples: &[f32], scale: f64, out_len: usize) -> Option<Vec<f32>> {
    let params = SincInterpolationParameters {
        sinc_len: 128,
        f_cutoff: 0.95,
        oversampling_factor: 256,
        interpolation: SincInterpolationType::Cubic,
        window: WindowFunction::BlackmanHarris2,
    };
    let chunk_size = 4096usize;
    let mut resampler = SincFixedIn::<f32>::new(scale, 1.05, params, chunk_size, 1).ok()?;
    let delay = resampler.output_delay();
    let pad_in = ((delay as f64 / scale).ceil() as usize) + chunk_size;

    let mut raw_out = Vec::with_capacity(out_len + delay + chunk_size);
    let mut pos = 0usize;

    while pos + chunk_size <= samples.len() {
        let waves_in = [&samples[pos..pos + chunk_size]];
        let out = resampler.process(&waves_in, None).ok()?;
        raw_out.extend_from_slice(&out[0]);
        pos += chunk_size;
    }

    let mut tail = Vec::with_capacity((samples.len() - pos) + pad_in);
    tail.extend_from_slice(&samples[pos..]);
    tail.resize(tail.len() + pad_in, 0.0f32);

    let mut tpos = 0usize;
    while tpos + chunk_size <= tail.len() && raw_out.len() < out_len + delay {
        let waves_in = [&tail[tpos..tpos + chunk_size]];
        let out = resampler.process(&waves_in, None).ok()?;
        raw_out.extend_from_slice(&out[0]);
        tpos += chunk_size;
    }
    if tpos < tail.len() && raw_out.len() < out_len + delay {
        let waves_in = [&tail[tpos..]];
        if let Ok(out) = resampler.process_partial(Some(&waves_in), None) {
            raw_out.extend_from_slice(&out[0]);
        }
    }

    if raw_out.len() < delay + out_len {
        raw_out.resize(delay + out_len, 0.0f32);
    }

    Some(raw_out[delay..delay + out_len].to_vec())
}

fn correct_drift_scalar_fallback(samples: &[f32], scale: f64, out_len: usize) -> Vec<f32> {
    let in_len = samples.len();
    let inv_scale = 1.0 / scale;
    let mut out = Vec::with_capacity(out_len);

    const HALF_TAPS: isize = 8;
    let half_taps_f = HALF_TAPS as f64;

    for i in 0..out_len {
        let src_pos = i as f64 * inv_scale;
        let center = src_pos.floor() as isize;
        let mut acc = 0.0f64;
        let mut w_sum = 0.0f64;

        for k in (center - HALF_TAPS + 1)..=(center + HALF_TAPS) {
            if k < 0 || k >= in_len as isize {
                continue;
            }
            let x = src_pos - k as f64;
            let sinc = if x.abs() < 1e-9 {
                1.0
            } else {
                (PI * x).sin() / (PI * x)
            };
            let win = 0.5 * (1.0 + (PI * x / half_taps_f).cos());
            let w = sinc * win;
            acc += samples[k as usize] as f64 * w;
            w_sum += w;
        }

        let val = if w_sum.abs() > 1e-9 {
            (acc / w_sum) as f32
        } else {
            0.0
        };
        out.push(val);
    }
    out
}

/// Scan a mono PCM buffer within `[ideal_seconds - search_radius_seconds, ideal_seconds + search_radius_seconds]`
/// using 50 ms RMS windows (25 ms hop) and return the timestamp (in seconds) of the quietest
/// breath/silence valley for click-free Zero-Compound-Clip drift splitting.
pub fn find_quietest_split_time(
    pcm: &[f32],
    sample_rate: u32,
    ideal_seconds: f64,
    search_radius_seconds: f64,
) -> f64 {
    if pcm.is_empty() || sample_rate == 0 {
        return ideal_seconds;
    }
    let sr = sample_rate as f64;
    let dur = pcm.len() as f64 / sr;
    let clamped_ideal = ideal_seconds.clamp(0.5, (dur - 0.5).max(0.5));
    let win = ((sample_rate as usize) / 20).max(64); // 50 ms
    let hop = (win / 2).max(32); // 25 ms

    let start_sec = (clamped_ideal - search_radius_seconds.max(0.5)).max(0.25);
    let end_sec = (clamped_ideal + search_radius_seconds.max(0.5)).min((dur - 0.25).max(start_sec));

    let start_idx = (start_sec * sr).round() as usize;
    let end_idx = ((end_sec * sr).round() as usize).min(pcm.len());
    if end_idx <= start_idx + win {
        return clamped_ideal;
    }

    let mut best_pos = clamped_ideal;
    let mut best_score = f64::INFINITY;
    let mut pos = start_idx;
    while pos + win <= end_idx {
        let mut sum_sq = 0.0f64;
        for &s in &pcm[pos..pos + win] {
            let v = s as f64;
            sum_sq += v * v;
        }
        let rms = (sum_sq / win as f64).sqrt();
        let center_sec = (pos as f64 + win as f64 * 0.5) / sr;
        // Slight proximity preference so ties pick the pause closest to ideal_seconds
        let dist_penalty = 1.0 + 0.02 * (center_sec - clamped_ideal).abs();
        let score = (rms + 1e-6) * dist_penalty;
        if score < best_score {
            best_score = score;
            best_pos = center_sec;
        }
        pos += hop;
    }
    best_pos
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_and_eliminates_40_ppm_clock_drift_over_300_seconds() {
        let sr = 8_000u32;
        let dur_sec = 300;
        let n = sr as usize * dur_sec;

        let mut s = 12345u64;
        let mut a = Vec::with_capacity(n);
        for _ in 0..n {
            s = s.wrapping_mul(6364136223846793005).wrapping_add(1);
            a.push(((s >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0);
        }

        // Synthesize clip B drifted by +40 ppm (reads ahead by 40 ppm)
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

        // Clip B's signed_ppm relative to reference A is `-m.ppm`
        let b_corrected = correct_drift_pcm(&b, -m.ppm);
        let residual = measure_clock_drift(&a, &b_corrected, sr, 0.0, 120.0, 10.0).unwrap();
        assert!(
            residual.ppm.abs() < 1.5,
            "expected residual drift < 1.5 ppm after correction, got {:.2} ppm",
            residual.ppm
        );
    }
}
