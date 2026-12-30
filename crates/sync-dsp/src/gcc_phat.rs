use rustfft::{num_complex::Complex, Fft, FftPlanner};
use std::cell::RefCell;
use std::f32::consts::PI;
use std::sync::Arc;

const PASSBAND_LOW_HZ: f32 = 250.0;
const PASSBAND_HIGH_HZ: f32 = 3600.0;
const PHAT_BETA: f32 = 0.08;
const PEAK_EXCLUSION_SEC: f64 = 0.05; // ±50 ms exclusion around peak to ignore room reverb sidelobes

#[derive(Default)]
struct GccWorkspace {
    buf_a: Vec<Complex<f32>>,
    buf_b: Vec<Complex<f32>>,
    scratch: Vec<Complex<f32>>,
    mags: Vec<f32>,
}

thread_local! {
    static TLS_PLANNER: RefCell<FftPlanner<f32>> = RefCell::new(FftPlanner::new());
    static TLS_WORKSPACE: RefCell<GccWorkspace> = RefCell::new(GccWorkspace::default());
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

/// Evaluate band-limited regularized GCC-PHAT across speech-active windows spanning the
/// predicted overlap, with early exit once a strong lock is achieved.
pub fn fine_align_pair(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    coarse_offset_seconds: f64,
    search_radius_seconds: f64,
) -> Option<GccPhatResult> {
    fine_align_pair_with_options(
        pcm_a,
        pcm_b,
        sample_rate,
        coarse_offset_seconds,
        search_radius_seconds,
        3,
        false,
    )
}

/// Extended GCC-PHAT alignment with configurable speech-active window budget and optional
/// per-block soft-AGC + `tanh` leveling for bad audio (wind gusts, quiet vows, clipped DJ feeds).
pub fn fine_align_pair_with_options(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    coarse_offset_seconds: f64,
    search_radius_seconds: f64,
    max_windows: usize,
    use_agc_fallback: bool,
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
    let centers = select_active_window_centers(
        pcm_a,
        pcm_b,
        sample_rate,
        overlap_start_a,
        overlap_end_a,
        coarse_offset_seconds,
        win_sec,
        max_windows.max(1),
    );

    let mut best: Option<GccPhatResult> = None;
    for &center_a in &centers {
        if let Some(res) = gcc_phat_window_internal(
            pcm_a,
            pcm_b,
            sample_rate,
            center_a,
            coarse_offset_seconds,
            win_sec,
            search_radius_seconds,
            false,
        ) {
            let replace = match best {
                None => true,
                Some(prev) => res.z_score > prev.z_score,
            };
            if replace {
                best = Some(res);
            }
            if res.z_score >= 16.0 && res.psr >= 2.2 {
                return best;
            }
        }
    }

    // If standard GCC-PHAT didn't achieve a confident lock and AGC leveling is enabled,
    // re-evaluate the top speech-active windows with block AGC + soft clipping to equalize
    // whisper-quiet scratch mics and heavily clipped wedding DJ speakers.
    let needs_agc = use_agc_fallback
        && best
            .map(|r| r.z_score < 11.0 || r.psr < 1.7)
            .unwrap_or(true);
    if needs_agc {
        for &center_a in centers.iter().take(3) {
            if let Some(res) = gcc_phat_window_internal(
                pcm_a,
                pcm_b,
                sample_rate,
                center_a,
                coarse_offset_seconds,
                win_sec,
                search_radius_seconds,
                true,
            ) {
                let replace = match best {
                    None => true,
                    Some(prev) => res.z_score > prev.z_score,
                };
                if replace {
                    best = Some(res);
                }
                if res.z_score >= 15.0 && res.psr >= 2.0 {
                    break;
                }
            }
        }
    }

    best
}

/// Scan the overlap in 0.5 s blocks and pick up to `max_windows` well-separated centers
/// with the highest combined high-pass speech/transient modulation activity (rejecting
/// steady wind rumble and silent pauses).
#[allow(clippy::too_many_arguments)]
fn select_active_window_centers(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    overlap_start_a: f64,
    overlap_end_a: f64,
    coarse_offset_seconds: f64,
    win_sec: f64,
    max_windows: usize,
) -> Vec<f64> {
    let overlap_len = overlap_end_a - overlap_start_a;
    if overlap_len <= win_sec * 1.5 || max_windows <= 1 {
        return vec![overlap_start_a + overlap_len * 0.5];
    }

    let margin = win_sec * 0.52;
    let lo = overlap_start_a + margin;
    let hi = overlap_end_a - margin;
    if hi <= lo {
        return vec![overlap_start_a + overlap_len * 0.5];
    }

    let sr = sample_rate as f64;
    // Sample up to ~120 evenly spaced candidate centers across long clips so scanning stays < 0.2 ms
    let step = ((hi - lo) / 120.0).max(0.5);
    let block_half = ((0.5 * sr).round() as usize).max(64);
    let mut scored: Vec<(f64, f32)> = Vec::new();

    let mut t = lo;
    while t <= hi + 1e-6 {
        let ca = (t * sr).round() as isize;
        let cb = ((t - coarse_offset_seconds) * sr).round() as isize;
        let score_a = highpass_modulation_score(pcm_a, ca, block_half);
        let score_b = highpass_modulation_score(pcm_b, cb, block_half);
        // Geometric mean requires BOTH clips to have speech/transient activity in this window
        let combined = (score_a * score_b).sqrt();
        scored.push((t, combined));
        t += step;
    }

    scored.sort_by(|a, b| b.1.total_cmp(&a.1));

    let min_sep = (win_sec * 0.75).max(2.0);
    let mut selected: Vec<f64> = Vec::with_capacity(max_windows);
    for (center, score) in &scored {
        if *score <= 1e-6 {
            break;
        }
        if selected.iter().all(|&prev| (prev - *center).abs() >= min_sep) {
            selected.push(*center);
            if selected.len() >= max_windows {
                break;
            }
        }
    }

    // Fallback to midpoint / 20% / 80% if signal was uniformly quiet
    if selected.is_empty() {
        let span = hi - lo;
        for frac in [0.50, 0.20, 0.80] {
            selected.push(lo + span * frac);
            if selected.len() >= max_windows {
                break;
            }
        }
    }
    selected
}

/// Fast high-pass transient activity proxy: RMS of first-order difference `x[i] - x[i-1]`,
/// which suppresses low-frequency wind/rumble while peaking sharply on speech & music attacks.
fn highpass_modulation_score(pcm: &[f32], center: isize, half_len: usize) -> f32 {
    if pcm.len() < 4 || center < 0 {
        return 0.0;
    }
    let start = (center - half_len as isize).max(1) as usize;
    let end = ((center + half_len as isize) as usize).min(pcm.len());
    if end <= start + 8 {
        return 0.0;
    }
    // Stride by 2 samples for speed while preserving speech consonant band energy
    let mut sum_sq = 0.0f32;
    let mut count = 0u32;
    let mut i = start;
    while i < end {
        let d = pcm[i] - pcm[i - 1];
        sum_sq += d * d;
        count += 1;
        i += 2;
    }
    if count == 0 {
        0.0
    } else {
        (sum_sq / count as f32).sqrt()
    }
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
    gcc_phat_window_internal(
        pcm_a,
        pcm_b,
        sample_rate,
        center_a_seconds,
        coarse_offset_seconds,
        window_seconds,
        search_radius_seconds,
        false,
    )
}

#[allow(clippy::too_many_arguments)]
fn gcc_phat_window_internal(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    center_a_seconds: f64,
    coarse_offset_seconds: f64,
    window_seconds: f64,
    search_radius_seconds: f64,
    apply_agc: bool,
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
    let (fft_fwd, fft_inv) = plan_fft_pair(fft_len);
    let scratch_len = fft_fwd
        .get_inplace_scratch_len()
        .max(fft_inv.get_inplace_scratch_len());

    TLS_WORKSPACE.with(|cell| {
        let mut ws = cell.borrow_mut();
        let zero = Complex::new(0.0f32, 0.0f32);
        if ws.buf_a.len() < fft_len {
            ws.buf_a.resize(fft_len, zero);
        }
        if ws.buf_b.len() < fft_len {
            ws.buf_b.resize(fft_len, zero);
        }
        if ws.scratch.len() < scratch_len {
            ws.scratch.resize(scratch_len, zero);
        }

        let GccWorkspace {
            buf_a: ref mut full_a,
            buf_b: ref mut full_b,
            scratch: ref mut full_scratch,
            mags: ref mut full_mags,
        } = *ws;

        let buf_a = &mut full_a[..fft_len];
        let buf_b = &mut full_b[..fft_len];
        let scratch = &mut full_scratch[..scratch_len];

        if apply_agc {
            let block_len = ((sample_rate as usize) / 5).max(128); // 200 ms AGC blocks
            fill_agc_tapered_zero_mean(seg_a, block_len, buf_a);
            fill_agc_tapered_zero_mean(seg_b, block_len, buf_b);
        } else {
            fill_tapered_zero_mean(seg_a, buf_a);
            fill_tapered_zero_mean(seg_b, buf_b);
        }
        buf_a[min_len..fft_len].fill(zero);
        buf_b[min_len..fft_len].fill(zero);

        fft_fwd.process_with_scratch(buf_a, scratch);
        fft_fwd.process_with_scratch(buf_b, scratch);

        let nyquist_bin = fft_len / 2;
        let bin_hz = sample_rate as f32 / fft_len as f32;
        let lo_bin = ((PASSBAND_LOW_HZ / bin_hz).floor() as usize).clamp(1, nyquist_bin);
        let hi_bin = ((PASSBAND_HIGH_HZ / bin_hz).ceil() as usize).clamp(lo_bin, nyquist_bin);

        full_mags.clear();
        full_mags.reserve((hi_bin - lo_bin + 1).saturating_sub(full_mags.capacity()));
        for k in lo_bin..=hi_bin {
            let cross = buf_a[k] * buf_b[k].conj();
            buf_a[k] = cross;
            full_mags.push(cross.norm());
        }
        if full_mags.is_empty() {
            return None;
        }
        let mid = full_mags.len() / 2;
        let (_, median_mag, _) = full_mags.select_nth_unstable_by(mid, |a, b| a.total_cmp(b));
        let reg_floor = PHAT_BETA * (*median_mag) + 1e-12;

        buf_a[..lo_bin].fill(zero);
        buf_a[(hi_bin + 1)..=nyquist_bin].fill(zero);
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
            buf_a[fft_len - k] = zero;
        }
        for k in (hi_bin + 1)..nyquist_bin {
            buf_a[fft_len - k] = zero;
        }

        fft_inv.process_with_scratch(buf_a, scratch);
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

        // Bound long-lived per-thread capacity (~2 MB/buffer) to keep peak memory tight.
        const MAX_RETAINED_LEN: usize = 262_144;
        if ws.buf_a.capacity() > MAX_RETAINED_LEN {
            ws.buf_a = Vec::new();
            ws.buf_b = Vec::new();
            ws.scratch = Vec::new();
            ws.mags = Vec::new();
        }

        Some(GccPhatResult {
            offset_seconds: refined_offset_seconds,
            z_score,
            psr,
            peak_value: best_val,
            window_center_a_seconds: (start_a as f64 + min_len as f64 * 0.5) / sr,
        })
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

/// First-order high-pass + per-block RMS AGC + `tanh` soft-limiter for bad/windy/clipped audio.
fn fill_agc_tapered_zero_mean(src: &[f32], block_len: usize, dst: &mut [Complex<f32>]) {
    let n = src.len();
    if n < 2 {
        return;
    }
    // High-pass pre-emphasis (y[i] = x[i] - 0.92 * x[i-1]) strips low-end wind & DJ sub-bass
    let mut hp = Vec::with_capacity(n);
    hp.push(0.0f32);
    for i in 1..n {
        hp.push(src[i] - 0.92 * src[i - 1]);
    }

    let taper = (n / 20).max(1);
    for block_start in (0..n).step_by(block_len) {
        let block_end = (block_start + block_len).min(n);
        let blk = &hp[block_start..block_end];
        let rms = (blk.iter().map(|&x| x * x).sum::<f32>() / blk.len() as f32).sqrt();
        // Clamp gain so pure silence isn't amplified into loud noise
        let gain = if rms > 1e-4 {
            (0.25 / rms).clamp(0.1, 25.0)
        } else {
            0.0
        };
        for i in block_start..block_end {
            let leveled = (hp[i] * gain).tanh();
            let mut w = 1.0f32;
            if i < taper {
                w = 0.5 * (1.0 - (PI * i as f32 / taper as f32).cos());
            } else if i >= n - taper {
                let k = n - 1 - i;
                w = 0.5 * (1.0 - (PI * k as f32 / taper as f32).cos());
            }
            dst[i] = Complex::new(leveled * w, 0.0);
        }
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

    #[test]
    fn speech_active_window_picking_rescues_clip_buried_in_wind_and_silence() {
        let sr = 8_000u32;
        let dur_sec = 40usize;
        let n = sr as usize * dur_sec;

        // 85% silent / low-frequency wind rumble; clean speech burst ONLY at 13s..17s (~35% mark,
        // avoiding fixed 20% = 8s, 50% = 20s, 80% = 32s windows!).
        let speech = prng_audio(sr as usize * 4, 777);
        let mut clip_a = vec![0.0f32; n];
        let mut clip_b = vec![0.0f32; n];

        // Add strong 40 Hz wind rumble everywhere in clip B
        for (i, sample) in clip_b.iter_mut().enumerate() {
            *sample = 0.6 * (2.0 * PI * 40.0 * i as f32 / sr as f32).sin();
        }

        let speech_start_a = 13 * sr as usize;
        let offset_samples = (1.234 * sr as f64).round() as usize;
        for (k, &s) in speech.iter().enumerate() {
            clip_a[speech_start_a + k] += s * 0.8;
            clip_b[speech_start_a - offset_samples + k] += s * 0.15; // quiet scratch mic
        }

        let res = fine_align_pair_with_options(&clip_a, &clip_b, sr, 1.30, 0.75, 3, true).unwrap();
        let err_ms = (res.offset_seconds - 1.234).abs() * 1000.0;
        assert!(
            err_ms < 1.0,
            "expected < 1.0 ms error on windy quiet clip, got {err_ms:.3} ms"
        );
        assert!(res.z_score > 12.0, "low z_score {}", res.z_score);
    }
}
