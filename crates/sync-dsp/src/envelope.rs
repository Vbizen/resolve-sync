use rustfft::{num_complex::Complex, Fft, FftPlanner};
use std::cell::RefCell;
use std::sync::Arc;

thread_local! {
    static ENV_PLANNER: RefCell<FftPlanner<f32>> = RefCell::new(FftPlanner::new());
}

fn plan_fft_pair(fft_len: usize) -> (Arc<dyn Fft<f32>>, Arc<dyn Fft<f32>>) {
    ENV_PLANNER.with(|cell| {
        let mut planner = cell.borrow_mut();
        (
            planner.plan_fft_forward(fft_len),
            planner.plan_fft_inverse(fft_len),
        )
    })
}

/// Coarse offset candidate discovered via full-length spectral-flux onset-envelope FFT correlation.
/// Sign convention: `coarse_offset_seconds = T_query - T_ref = t_ref - t_query`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct EnvelopeMatch {
    pub coarse_offset_seconds: f64,
    pub z_score: f32,
}

/// Cross-correlate a reference clip's onset envelope against a query clip's onset envelope
/// across ALL valid overlap lags in O(N log N) time (~1-3 ms even for a 1-hour master track).
/// Returns up to `top_k` well-separated coarse offset candidates.
pub fn find_envelope_offsets(
    env_ref: &[f32],
    env_query: &[f32],
    frame_rate_hz: f64,
    top_k: usize,
) -> Vec<EnvelopeMatch> {
    let n_ref = env_ref.len();
    let n_q = env_query.len();
    let min_overlap_frames = (2.0 * frame_rate_hz).round() as usize;
    if n_ref < min_overlap_frames || n_q < min_overlap_frames || top_k == 0 {
        return Vec::new();
    }

    let fft_len = (n_ref + n_q).next_power_of_two();
    let mut buf_r = vec![Complex::new(0.0f32, 0.0f32); fft_len];
    let mut buf_q = vec![Complex::new(0.0f32, 0.0f32); fft_len];

    if !fill_normalized(env_ref, &mut buf_r) || !fill_normalized(env_query, &mut buf_q) {
        return Vec::new();
    }

    let (fft_fwd, fft_inv) = plan_fft_pair(fft_len);
    let mut scratch = vec![
        Complex::new(0.0f32, 0.0f32);
        fft_fwd
            .get_inplace_scratch_len()
            .max(fft_inv.get_inplace_scratch_len())
    ];

    fft_fwd.process_with_scratch(&mut buf_r, &mut scratch);
    fft_fwd.process_with_scratch(&mut buf_q, &mut scratch);

    for k in 0..fft_len {
        buf_r[k] = buf_r[k] * buf_q[k].conj();
    }
    fft_inv.process_with_scratch(&mut buf_r, &mut scratch);

    // Valid lags where overlap >= min_overlap_frames:
    // lag = t_ref - t_query in [-(n_q - min_overlap) ..= (n_ref - min_overlap)]
    let min_lag = -((n_q - min_overlap_frames) as isize);
    let max_lag = (n_ref - min_overlap_frames) as isize;
    if min_lag > max_lag {
        return Vec::new();
    }

    let inv_scale = 1.0 / fft_len as f32;
    let total_lags = (max_lag - min_lag + 1) as usize;
    let mut scores = Vec::with_capacity(total_lags);
    let mut sum = 0.0f64;
    let mut sum_sq = 0.0f64;

    for lag in min_lag..=max_lag {
        let idx = if lag >= 0 {
            lag as usize
        } else {
            (fft_len as isize + lag) as usize
        };
        // Normalize by sqrt(overlap_len) so edge lags and full-overlap lags are directly comparable
        let ov_start = lag.max(0);
        let ov_end = (n_ref as isize).min(lag + n_q as isize);
        let ov_len = (ov_end - ov_start).max(1) as f32;
        let val = (buf_r[idx].re * inv_scale) / ov_len.sqrt();
        scores.push((lag, val));
        sum += val as f64;
        sum_sq += (val as f64) * (val as f64);
    }

    let mean = sum / total_lags as f64;
    let var = (sum_sq / total_lags as f64 - mean * mean).max(1e-12);
    let std_dev = var.sqrt() as f32;

    scores.sort_unstable_by(|a, b| b.1.total_cmp(&a.1));

    let min_sep_frames = (2.0 * frame_rate_hz).round() as isize;
    let mut out = Vec::with_capacity(top_k);
    for (lag, val) in scores {
        let z = (val - mean as f32) / std_dev;
        if z < 4.5 {
            break;
        }
        if out
            .iter()
            .all(|&(prev_lag, _): &(isize, EnvelopeMatch)| (lag - prev_lag).abs() >= min_sep_frames)
        {
            out.push((
                lag,
                EnvelopeMatch {
                    coarse_offset_seconds: lag as f64 / frame_rate_hz,
                    z_score: z,
                },
            ));
            if out.len() >= top_k {
                break;
            }
        }
    }

    out.into_iter().map(|(_, m)| m).collect()
}

fn fill_normalized(src: &[f32], dst: &mut [Complex<f32>]) -> bool {
    let n = src.len();
    if n == 0 {
        return false;
    }
    let mean = src.iter().map(|&x| x as f64).sum::<f64>() / n as f64;
    let mut energy = 0.0f64;
    for &x in src {
        let d = x as f64 - mean;
        energy += d * d;
    }
    if energy < 1e-10 {
        return false;
    }
    let inv_std = 1.0 / (energy / n as f64).sqrt() as f32;
    for (i, &x) in src.iter().enumerate() {
        dst[i] = Complex::new((x - mean as f32) * inv_std, 0.0);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn envelope_fft_finds_offset_in_long_reference() {
        let fr = 31.25;
        let mut s = 98765u64;
        let ref_env: Vec<f32> = (0..10_000)
            .map(|_| {
                s = s.wrapping_mul(6364136223846793005).wrapping_add(1);
                ((s >> 33) as f32 / (u32::MAX as f32)).powi(3)
            })
            .collect();

        // Query starts at frame 4200 (~134.4 s), duration 400 frames (~12.8 s) + noise
        let mut q_env = Vec::with_capacity(400);
        for i in 0..400 {
            s = s.wrapping_mul(6364136223846793005).wrapping_add(1);
            let noise = ((s >> 33) as f32 / (u32::MAX as f32)) * 0.25;
            q_env.push(ref_env[4200 + i] + noise);
        }

        let matches = find_envelope_offsets(&ref_env, &q_env, fr, 2);
        assert!(!matches.is_empty());
        let expected_sec = 4200.0 / fr;
        assert!(
            (matches[0].coarse_offset_seconds - expected_sec).abs() < 0.05,
            "got {:.3}s expected {:.3}s",
            matches[0].coarse_offset_seconds,
            expected_sec
        );
    }
}
