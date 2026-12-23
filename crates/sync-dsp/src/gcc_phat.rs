use rustfft::{num_complex::Complex, Fft, FftPlanner};
use std::cell::RefCell;
use std::f32::consts::PI;
use std::sync::Arc;

const PASSBAND_LOW_HZ: f32 = 250.0;
const PASSBAND_HIGH_HZ: f32 = 3600.0;
const PHAT_BETA: f32 = 0.08;
const PEAK_EXCLUSION_SEC: f64 = 0.05; // ±50 ms exclusion around peak to ignore room reverb sidelobes

thread_local! {
    static TLS_PLANNER: RefCell<FftPlanner<f32>> = RefCell::new(FftPlanner::new());
}

fn plan_fft_pair(fft_len: usize) -> (Arc<dyn Fft<f32>>, Arc<dyn Fft<f32>>) {
    TLS_PLANNER.with(|cell| {
        let mut planner = cell.borrow_mut();
        (
            planner.plan_fft_forward(fft_len),
            planner.plan_fft_inverse(fft_len),
        )
    })
}

/// Result of a single GCC-PHAT window evaluation.
/// Sign convention: `offset_seconds = T_b - T_a = t_a - t_b`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GccPhatResult {
    pub offset_seconds: f64,
    pub z_score: f32,
    pub psr: f32,
    pub peak_value: f32,
    pub window_center_a_seconds: f64,
}

/// Evaluate band-limited regularized GCC-PHAT across up to 3 compact windows (4s -> 65,536 FFT)
/// spanning the predicted overlap, with early exit once a strong lock is achieved.
pub fn fine_align_pair(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    coarse_offset_seconds: f64,
    search_radius_seconds: f64,
) -> Option<GccPhatResult> {
    let sr = sample_rate as f64;
    let dur_a = pcm_a.len() as f64 / sr;
    let dur_b = pcm_b.len() as f64 / sr;

    let overlap_start_a = coarse_offset_seconds.max(0.0);
    let overlap_end_a = dur_a.min(coarse_offset_seconds + dur_b);
    let overlap_len = overlap_end_a - overlap_start_a;
    if overlap_len < 1.0 {
        return None;
    }

    // 4.0 s window at 8 kHz = 32,000 samples => 65,536-point FFT (~1.5 ms per window)
    let win_sec = overlap_len.min(4.0);
    let centers: Vec<f64> = if overlap_len <= 8.0 {
        vec![overlap_start_a + overlap_len * 0.5]
    } else {
        let margin = win_sec * 0.6;
        let span = (overlap_end_a - margin) - (overlap_start_a + margin);
        vec![
            overlap_start_a + margin + span * 0.50, // check middle first for fast early-exit
            overlap_start_a + margin + span * 0.20,
            overlap_start_a + margin + span * 0.80,
        ]
    };

    let mut best: Option<GccPhatResult> = None;
    for center_a in centers {
        if let Some(res) = gcc_phat_window(
            pcm_a,
            pcm_b,
            sample_rate,
            center_a,
            coarse_offset_seconds,
            win_sec,
            search_radius_seconds,
        ) {
            let replace = match best {
                None => true,
                Some(prev) => res.z_score > prev.z_score,
            };
            if replace {
                best = Some(res);
            }
            // Early exit on unambiguous lock
            if res.z_score >= 16.0 && res.psr >= 2.2 {
                break;
            }
        }
    }
    best
}

/// Core regularized band-limited GCC-PHAT on a specific window centered at `center_a_seconds`
/// in clip A and `center_a_seconds - coarse_offset_seconds` in clip B.
pub fn gcc_phat_window(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    center_a_seconds: f64,
    coarse_offset_seconds: f64,
    window_seconds: f64,
    search_radius_seconds: f64,
) -> Option<GccPhatResult> {
    let sr = sample_rate as f64;
    let half_win = ((window_seconds * 0.5) * sr).round() as isize;
    if half_win < 256 {
        return None;
    }

    let center_a = (center_a_seconds * sr).round() as isize;
    let center_b = ((center_a_seconds - coarse_offset_seconds) * sr).round() as isize;

    let start_a = (center_a - half_win).max(0) as usize;
    let end_a = ((center_a + half_win) as usize).min(pcm_a.len());
    let start_b = (center_b - half_win).max(0) as usize;
    let end_b = ((center_b + half_win) as usize).min(pcm_b.len());

    let len_a = end_a.saturating_sub(start_a);
    let len_b = end_b.saturating_sub(start_b);
    let min_len = len_a.min(len_b);
    if min_len < (sample_rate as usize / 2) {
        return None;
    }

    let clamped_offset_sec = (start_a as f64 - start_b as f64) / sr;
    let seg_a = &pcm_a[start_a..start_a + min_len];
    let seg_b = &pcm_b[start_b..start_b + min_len];

    let energy_a: f32 = seg_a.iter().map(|&x| x * x).sum();
    let energy_b: f32 = seg_b.iter().map(|&x| x * x).sum();
    if energy_a < 1e-8 || energy_b < 1e-8 {
        return None;
    }

    let fft_len = (min_len * 2).next_power_of_two();
    let mut buf_a = vec![Complex::new(0.0f32, 0.0f32); fft_len];
    let mut buf_b = vec![Complex::new(0.0f32, 0.0f32); fft_len];

    fill_tapered_zero_mean(seg_a, &mut buf_a);
    fill_tapered_zero_mean(seg_b, &mut buf_b);

    let (fft_fwd, fft_inv) = plan_fft_pair(fft_len);
    let mut scratch = vec![
        Complex::new(0.0f32, 0.0f32);
        fft_fwd
            .get_inplace_scratch_len()
            .max(fft_inv.get_inplace_scratch_len())
    ];

    fft_fwd.process_with_scratch(&mut buf_a, &mut scratch);
    fft_fwd.process_with_scratch(&mut buf_b, &mut scratch);

    let nyquist_bin = fft_len / 2;
    let bin_hz = sample_rate as f32 / fft_len as f32;
    let lo_bin = ((PASSBAND_LOW_HZ / bin_hz).floor() as usize).clamp(1, nyquist_bin);
    let hi_bin = ((PASSBAND_HIGH_HZ / bin_hz).ceil() as usize).clamp(lo_bin, nyquist_bin);

    let mut mags = Vec::with_capacity(hi_bin - lo_bin + 1);
    for k in lo_bin..=hi_bin {
        let cross = buf_a[k] * buf_b[k].conj();
        buf_a[k] = cross;
        mags.push(cross.norm());
    }
    if mags.is_empty() {
        return None;
    }
    let mid = mags.len() / 2;
    let (_, median_mag, _) = mags.select_nth_unstable_by(mid, |a, b| a.total_cmp(b));
    let reg_floor = PHAT_BETA * (*median_mag) + 1e-12;

    for k in 0..lo_bin {
        buf_a[k] = Complex::new(0.0, 0.0);
    }
    for k in (hi_bin + 1)..=nyquist_bin {
        buf_a[k] = Complex::new(0.0, 0.0);
    }
    for k in lo_bin..=hi_bin {
        let c = buf_a[k];
        let w = c.norm() + reg_floor;
        let norm_c = c / w;
        buf_a[k] = norm_c;
        if k > 0 && k < nyquist_bin {
            buf_a[fft_len - k] = norm_c.conj();
        }
    }
    for k in 1..lo_bin {
        buf_a[fft_len - k] = Complex::new(0.0, 0.0);
    }
    for k in (hi_bin + 1)..nyquist_bin {
        buf_a[fft_len - k] = Complex::new(0.0, 0.0);
    }

    fft_inv.process_with_scratch(&mut buf_a, &mut scratch);
    let inv_scale = 1.0 / fft_len as f32;

    let max_lag = ((search_radius_seconds * sr).ceil() as isize).min((min_len as isize) / 2);
    if max_lag < 4 {
        return None;
    }

    let corr_at = |lag: isize| -> f32 {
        let idx = if lag >= 0 {
            lag as usize
        } else {
            (fft_len as isize + lag) as usize
        };
        buf_a[idx].re * inv_scale
    };

    let mut best_lag = 0isize;
    let mut best_val = f32::NEG_INFINITY;
    for lag in -max_lag..=max_lag {
        let v = corr_at(lag);
        if v > best_val {
            best_val = v;
            best_lag = lag;
        }
    }

    let frac_delta = if best_lag > -max_lag && best_lag < max_lag {
        let y_l = corr_at(best_lag - 1) as f64;
        let y_c = best_val as f64;
        let y_r = corr_at(best_lag + 1) as f64;
        let denom = y_l - 2.0 * y_c + y_r;
        if denom.abs() > 1e-12 {
            (0.5 * (y_l - y_r) / denom).clamp(-0.5, 0.5)
        } else {
            0.0
        }
    } else {
        0.0
    };

    let excl = (PEAK_EXCLUSION_SEC * sr).round() as isize;
    let mut sum = 0.0f64;
    let mut sum_sq = 0.0f64;
    let mut count = 0usize;
    let mut second_peak = 1e-9f32;

    for lag in -max_lag..=max_lag {
        if (lag - best_lag).abs() <= excl {
            continue;
        }
        let v = corr_at(lag);
        sum += v as f64;
        sum_sq += (v as f64) * (v as f64);
        count += 1;
        if v > second_peak {
            second_peak = v;
        }
    }
    if count < 16 {
        return None;
    }

    let mean = sum / count as f64;
    let var = (sum_sq / count as f64 - mean * mean).max(1e-18);
    let std_dev = var.sqrt() as f32;
    let z_score = (best_val - mean as f32) / std_dev;
    let psr = best_val / second_peak.max(1e-9);

    let refined_offset_seconds = clamped_offset_sec + (best_lag as f64 + frac_delta) / sr;

    Some(GccPhatResult {
        offset_seconds: refined_offset_seconds,
        z_score,
        psr,
        peak_value: best_val,
        window_center_a_seconds: (start_a as f64 + min_len as f64 * 0.5) / sr,
    })
}

fn fill_tapered_zero_mean(src: &[f32], dst: &mut [Complex<f32>]) {
    let n = src.len();
    let mean = src.iter().map(|&x| x as f64).sum::<f64>() / n as f64;
    let taper = (n / 20).max(1);
    for (i, &s) in src.iter().enumerate() {
        let mut w = 1.0f32;
        if i < taper {
            w = 0.5 * (1.0 - (PI * i as f32 / taper as f32).cos());
        } else if i >= n - taper {
            let k = n - 1 - i;
            w = 0.5 * (1.0 - (PI * k as f32 / taper as f32).cos());
        }
        dst[i] = Complex::new((s - mean as f32) * w, 0.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn prng_audio(len: usize, seed: u64) -> Vec<f32> {
        let mut s = seed;
        let mut out = Vec::with_capacity(len);
        for _ in 0..len {
            s = s.wrapping_mul(6364136223846793005).wrapping_add(1);
            let u = ((s >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0;
            out.push(u);
        }
        out
    }

    #[test]
    fn gcc_phat_recovers_submillisecond_offset_in_noise() {
        let sr = 8_000u32;
        let master = prng_audio(sr as usize * 30, 42);
        let noise = prng_audio(sr as usize * 30, 99);

        let true_offset_samples = (3.4125 * sr as f64).round() as usize;
        let clip_a: Vec<f32> = master[0..sr as usize * 20]
            .iter()
            .enumerate()
            .map(|(i, &x)| x + 0.6 * noise[i])
            .collect();
        let clip_b: Vec<f32> = master[true_offset_samples..true_offset_samples + sr as usize * 15]
            .iter()
            .enumerate()
            .map(|(i, &x)| 0.5 * x + 0.5 * noise[i + 5000])
            .collect();

        let res = fine_align_pair(&clip_a, &clip_b, sr, 3.457, 0.75).unwrap();
        let err_ms = (res.offset_seconds - 3.4125).abs() * 1000.0;
        assert!(err_ms < 0.5, "expected < 0.5 ms error, got {err_ms:.3} ms");
        assert!(res.z_score > 15.0, "low z_score {}", res.z_score);
        assert!(res.psr > 2.0, "low psr {}", res.psr);
    }
}
