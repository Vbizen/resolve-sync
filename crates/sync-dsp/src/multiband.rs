use rustfft::{num_complex::Complex, Fft, FftPlanner};
use std::cell::RefCell;
use std::f32::consts::PI;
use std::sync::Arc;

const MB_FFT_SIZE: usize = 256;
const MB_HOP_SIZE: usize = 64; // 8 ms frames at 8 kHz (125 Hz envelope rate -> ~2–4 ms interpolated precision)
const PEAK_EXCLUSION_SEC: f64 = 0.15; // ±150 ms exclusion around peak

/// 4 voice/music frequency bands in Hz (rejects <300 Hz wind/bass boom and >3800 Hz hiss).
const BAND_EDGES_HZ: [(f32, f32); 4] = [
    (300.0, 600.0),
    (600.0, 1200.0),
    (1200.0, 2400.0),
    (2400.0, 3800.0),
];

thread_local! {
    static MB_PLANNER: RefCell<FftPlanner<f32>> = RefCell::new(FftPlanner::new());
}

fn plan_fft_pair(fft_len: usize) -> (Arc<dyn Fft<f32>>, Arc<dyn Fft<f32>>) {
    MB_PLANNER.with(|cell| {
        let mut planner = cell.borrow_mut();
        (
            planner.plan_fft_forward(fft_len),
            planner.plan_fft_inverse(fft_len),
        )
    })
}

/// Zero-phase multi-band energy envelope alignment result.
/// Sign convention: `offset_seconds = T_b - T_a = t_a - t_b`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MultiBandResult {
    pub offset_seconds: f64,
    pub z_score: f32,
    pub psr: f32,
}

/// Align two clips using 4-band log-energy onset envelopes (zero-phase correlation).
///
/// Designed as a fallback when severe room reverb, distant 20m camera scratch mics,
/// heavy wireless compression, or hard clipping scramble waveform phase and cause
/// phase-based GCC-PHAT to miss. Achieves ~4–15 ms (sub-half-frame) alignment while
/// preserving strong false-positive rejection via Z-score and PSR.
pub fn align_multiband_envelope(
    pcm_a: &[f32],
    pcm_b: &[f32],
    sample_rate: u32,
    coarse_offset_seconds: f64,
    search_radius_seconds: f64,
) -> Option<MultiBandResult> {
    let sr = sample_rate as f64;
    let dur_a = pcm_a.len() as f64 / sr;
    let dur_b = pcm_b.len() as f64 / sr;

    let overlap_start_a = coarse_offset_seconds.max(0.0);
    let overlap_end_a = dur_a.min(coarse_offset_seconds + dur_b);
    let overlap_len = overlap_end_a - overlap_start_a;
    if overlap_len < 2.5 {
        return None;
    }

    // Use up to 45 s window centered in the overlap (longer integration overcomes heavy reverb/noise)
    let win_sec = overlap_len.min(45.0);
    let center_a = overlap_start_a + overlap_len * 0.5;
    let half_win = ((win_sec * 0.5) * sr).round() as isize;
    let ca = (center_a * sr).round() as isize;
    let cb = ((center_a - coarse_offset_seconds) * sr).round() as isize;

    let start_a = (ca - half_win).max(0) as usize;
    let end_a = ((ca + half_win) as usize).min(pcm_a.len());
    let start_b = (cb - half_win).max(0) as usize;
    let end_b = ((cb + half_win) as usize).min(pcm_b.len());

    let min_len = end_a.saturating_sub(start_a).min(end_b.saturating_sub(start_b));
    if min_len < (sample_rate as usize * 2) {
        return None;
    }

    let clamped_offset_sec = (start_a as f64 - start_b as f64) / sr;
    let seg_a = &pcm_a[start_a..start_a + min_len];
    let seg_b = &pcm_b[start_b..start_b + min_len];

    let bands_a = extract_4band_envelopes(seg_a, sample_rate);
    let bands_b = extract_4band_envelopes(seg_b, sample_rate);
    let n_frames = bands_a[0].len().min(bands_b[0].len());
    if n_frames < 64 {
        return None;
    }

    let env_rate = sr / MB_HOP_SIZE as f64; // 125 Hz at 8 kHz
    let fft_len = (n_frames * 2).next_power_of_two();
    let (fft_fwd, fft_inv) = plan_fft_pair(fft_len);
    let mut scratch = vec![
        Complex::new(0.0f32, 0.0f32);
        fft_fwd
            .get_inplace_scratch_len()
            .max(fft_inv.get_inplace_scratch_len())
    ];

    let mut corr_sum = vec![0.0f32; fft_len];
    let mut valid_bands = 0usize;

    for b in 0..4 {
        let mut fa = vec![Complex::new(0.0f32, 0.0f32); fft_len];
        let mut fb = vec![Complex::new(0.0f32, 0.0f32); fft_len];
        if !fill_normalized_envelope(&bands_a[b][..n_frames], &mut fa)
            || !fill_normalized_envelope(&bands_b[b][..n_frames], &mut fb)
        {
            continue;
        }
        fft_fwd.process_with_scratch(&mut fa, &mut scratch);
        fft_fwd.process_with_scratch(&mut fb, &mut scratch);
        for k in 0..fft_len {
            fa[k] = fa[k] * fb[k].conj();
        }
        fft_inv.process_with_scratch(&mut fa, &mut scratch);
        let scale = 1.0 / (fft_len as f32 * n_frames as f32);
        for k in 0..fft_len {
            corr_sum[k] += fa[k].re * scale;
        }
        valid_bands += 1;
    }

    if valid_bands == 0 {
        return None;
    }

    let max_lag = ((search_radius_seconds * env_rate).ceil() as isize).min((n_frames as isize) / 3);
    if max_lag < 4 {
        return None;
    }

    let corr_at = |lag: isize| -> f32 {
        let idx = if lag >= 0 {
            lag as usize
        } else {
            (fft_len as isize + lag) as usize
        };
        corr_sum[idx] / valid_bands as f32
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

    let excl = (PEAK_EXCLUSION_SEC * env_rate).round() as isize;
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
    if count < 12 {
        return None;
    }

    let mean = sum / count as f64;
    let var = (sum_sq / count as f64 - mean * mean).max(1e-18);
    let std_dev = var.sqrt() as f32;
    let z_score = (best_val - mean as f32) / std_dev;
    let psr = best_val / second_peak.max(1e-9);

    let refined_offset_seconds = clamped_offset_sec + (best_lag as f64 + frac_delta) / env_rate;
    Some(MultiBandResult {
        offset_seconds: refined_offset_seconds,
        z_score,
        psr,
    })
}

fn extract_4band_envelopes(pcm: &[f32], sample_rate: u32) -> [Vec<f32>; 4] {
    if pcm.len() < MB_FFT_SIZE {
        return [Vec::new(), Vec::new(), Vec::new(), Vec::new()];
    }
    let n_frames = (pcm.len() - MB_FFT_SIZE) / MB_HOP_SIZE + 1;
    let mut bands = [
        Vec::with_capacity(n_frames),
        Vec::with_capacity(n_frames),
        Vec::with_capacity(n_frames),
        Vec::with_capacity(n_frames),
    ];

    let hann: Vec<f32> = (0..MB_FFT_SIZE)
        .map(|i| 0.5 * (1.0 - (2.0 * PI * i as f32 / (MB_FFT_SIZE - 1) as f32).cos()))
        .collect();

    let (fft_fwd, _) = plan_fft_pair(MB_FFT_SIZE);
    let mut scratch = vec![Complex::new(0.0f32, 0.0f32); fft_fwd.get_inplace_scratch_len()];
    let mut frame_buf = vec![Complex::new(0.0f32, 0.0f32); MB_FFT_SIZE];

    let nyquist_bin = MB_FFT_SIZE / 2;
    let bin_hz = sample_rate as f32 / MB_FFT_SIZE as f32;
    let bin_ranges: [(usize, usize); 4] = BAND_EDGES_HZ.map(|(lo, hi)| {
        let b0 = ((lo / bin_hz).floor() as usize).clamp(1, nyquist_bin);
        let b1 = ((hi / bin_hz).ceil() as usize).clamp(b0, nyquist_bin);
        (b0, b1)
    });

    let mut prev_log = [0.0f32; 4];
    for frame_idx in 0..n_frames {
        let start = frame_idx * MB_HOP_SIZE;
        for i in 0..MB_FFT_SIZE {
            frame_buf[i] = Complex::new(pcm[start + i] * hann[i], 0.0);
        }
        fft_fwd.process_with_scratch(&mut frame_buf, &mut scratch);

        for b in 0..4 {
            let (b0, b1) = bin_ranges[b];
            let mut energy = 0.0f32;
            for bin in &frame_buf[b0..=b1] {
                energy += bin.norm_sqr();
            }
            let log_e = (1.0 + 25.0 * (energy / ((b1 - b0 + 1) as f32)).sqrt()).ln();
            // Combine onset flux (strips steady room reverb tail) + compressed modulation envelope
            let flux = (log_e - prev_log[b]).max(0.0);
            prev_log[b] = log_e;
            bands[b].push(flux + 0.35 * log_e);
        }
    }

    bands
}

fn fill_normalized_envelope(env: &[f32], dst: &mut [Complex<f32>]) -> bool {
    let n = env.len();
    if n < 8 {
        return false;
    }
    let mean = env.iter().map(|&x| x as f64).sum::<f64>() / n as f64;
    let mut energy = 0.0f64;
    for &x in env {
        let d = x as f64 - mean;
        energy += d * d;
    }
    if energy < 1e-9 {
        return false;
    }
    let inv_std = 1.0 / (energy / n as f64).sqrt();
    for (i, &x) in env.iter().enumerate() {
        dst[i] = Complex::new(((x as f64 - mean) * inv_std) as f32, 0.0);
    }
    true
}

/// Compact 4-band log-energy onset envelope (~31.25 Hz @ 8 kHz = 32 ms hop) for fast
/// full-length `O(N log N)` phase-invariant FFT cross-correlation across hours of audio.
#[derive(Debug, Clone)]
pub struct CoarseMultiBandEnvelope {
    pub bands: [Vec<f32>; 4],
    pub frame_rate_hz: f64,
}

impl CoarseMultiBandEnvelope {
    pub fn len(&self) -> usize {
        self.bands[0].len()
    }

    pub fn is_empty(&self) -> bool {
        self.bands[0].is_empty()
    }
}

/// Extract a 4x decimated (32 ms hop @ 8 kHz) 4-band log-energy onset envelope for global rescue.
pub fn extract_coarse_multiband_envelope(
    pcm: &[f32],
    sample_rate: u32,
) -> CoarseMultiBandEnvelope {
    let fine = extract_4band_envelopes(pcm, sample_rate);
    let decim = 4usize;
    let frame_rate_hz = (sample_rate as f64 / MB_HOP_SIZE as f64) / decim as f64;
    let mut coarse: [Vec<f32>; 4] = Default::default();
    for b in 0..4 {
        let mut v = Vec::with_capacity(fine[b].len() / decim + 1);
        for chunk in fine[b].chunks(decim) {
            let sum: f32 = chunk.iter().copied().sum();
            v.push(sum / chunk.len() as f32);
        }
        coarse[b] = v;
    }
    CoarseMultiBandEnvelope {
        bands: coarse,
        frame_rate_hz,
    }
}

/// Global full-length 4-band phase-invariant FFT cross-correlation (`O(N log N)`).
/// Returns up to `top_k` candidate `EnvelopeMatch` offsets (`coarse_offset_seconds = T_q - T_ref`).
pub fn find_multiband_offsets(
    env_ref: &CoarseMultiBandEnvelope,
    env_q: &CoarseMultiBandEnvelope,
    top_k: usize,
) -> Vec<crate::envelope::EnvelopeMatch> {
    let n_ref = env_ref.len();
    let n_q = env_q.len();
    if n_ref < 16 || n_q < 16 || top_k == 0 {
        return Vec::new();
    }

    let fft_len = (n_ref + n_q).next_power_of_two();
    let (fft_fwd, fft_inv) = plan_fft_pair(fft_len);
    let mut scratch = vec![
        Complex::new(0.0f32, 0.0f32);
        fft_fwd
            .get_inplace_scratch_len()
            .max(fft_inv.get_inplace_scratch_len())
    ];

    let mut corr_sum = vec![0.0f32; fft_len];
    let mut valid_bands = 0usize;

    for b in 0..4 {
        let mut fa = vec![Complex::new(0.0f32, 0.0f32); fft_len];
        let mut fb = vec![Complex::new(0.0f32, 0.0f32); fft_len];
        if !fill_normalized_envelope(&env_ref.bands[b], &mut fa)
            || !fill_normalized_envelope(&env_q.bands[b], &mut fb)
        {
            continue;
        }
        fft_fwd.process_with_scratch(&mut fa, &mut scratch);
        fft_fwd.process_with_scratch(&mut fb, &mut scratch);
        for k in 0..fft_len {
            fa[k] = fa[k] * fb[k].conj();
        }
        fft_inv.process_with_scratch(&mut fa, &mut scratch);
        let scale = 1.0 / fft_len as f32;
        for k in 0..fft_len {
            corr_sum[k] += fa[k].re * scale;
        }
        valid_bands += 1;
    }

    if valid_bands == 0 {
        return Vec::new();
    }

    let min_overlap = (env_ref.frame_rate_hz * 2.0).round() as isize;
    let min_lag = -(n_q as isize) + min_overlap;
    let max_lag = (n_ref as isize) - min_overlap;
    if min_lag > max_lag {
        return Vec::new();
    }

    let mut scored: Vec<(isize, f32)> = Vec::with_capacity((max_lag - min_lag + 1) as usize);
    let mut sum_v = 0.0f64;
    let mut sum_sq = 0.0f64;

    for lag in min_lag..=max_lag {
        let idx = if lag >= 0 {
            lag as usize
        } else {
            (fft_len as isize + lag) as usize
        };
        let overlap = ((n_ref as isize).min(lag + n_q as isize) - lag.max(0)).max(1) as f32;
        let val = corr_sum[idx] / overlap.sqrt();
        scored.push((lag, val));
        sum_v += val as f64;
        sum_sq += (val as f64) * (val as f64);
    }

    let count = scored.len() as f64;
    if count < 8.0 {
        return Vec::new();
    }
    let mean = sum_v / count;
    let std_dev = ((sum_sq / count) - mean * mean).max(1e-9).sqrt();

    scored.sort_by(|a, b| b.1.total_cmp(&a.1));

    let min_sep_frames = (env_ref.frame_rate_hz * 1.5).round().max(4.0) as isize;
    let mut picked: Vec<crate::envelope::EnvelopeMatch> = Vec::with_capacity(top_k);
    for (lag, val) in scored {
        let z = ((val as f64 - mean) / std_dev) as f32;
        if z < 3.5 {
            break;
        }
        let sec = lag as f64 / env_ref.frame_rate_hz;
        let too_close = picked.iter().any(|p| {
            ((p.coarse_offset_seconds * env_ref.frame_rate_hz).round() as isize - lag).abs()
                < min_sep_frames
        });
        if !too_close {
            picked.push(crate::envelope::EnvelopeMatch {
                coarse_offset_seconds: sec,
                z_score: z,
            });
            if picked.len() >= top_k {
                break;
            }
        }
    }
    picked
}

#[cfg(test)]
mod tests {
    use super::*;

    fn prng(seed: &mut u64) -> f32 {
        *seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        ((*seed >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0
    }

    #[test]
    fn multiband_zero_phase_aligns_heavy_reverb_and_rejects_unrelated_audio() {
        let sr = 8_000usize;
        let dur = 25usize;
        let n = sr * dur;
        let mut seed = 1337u64;

        // Synthesize realistic speech-like syllable bursts (irregular cadence & formant bursts)
        let mut master = vec![0.0f32; n];
        let mut pos = sr;
        while pos + 2400 < n {
            let burst_len = 400 + ((seed >> 24) as usize % 900);
            let f1 = 420.0 + ((seed >> 16) as f32 % 1400.0);
            for k in 0..burst_len.min(n - pos) {
                let env = (PI * k as f32 / burst_len as f32).sin();
                let carrier = (2.0 * PI * f1 * k as f32 / sr as f32).sin() + 0.5 * prng(&mut seed);
                master[pos + k] += env * carrier * 0.6;
            }
            pos += burst_len + 300 + ((seed >> 20) as usize % 2200);
        }

        // Synthesize a completely phase-scrambled distant cathedral mic:
        // independent white-noise carrier modulated ONLY by master's slow reverb-smeared energy,
        // so waveform phase correlation (GCC-PHAT) is literally ZERO!
        let offset_sec = 2.185;
        let offset_samples = (offset_sec * sr as f64).round() as usize;
        let len_b = sr * 18;
        let mut clip_b = vec![0.0f32; len_b];
        let mut env_smooth = 0.0f32;
        for i in 0..len_b {
            let m = master[offset_samples + i].abs();
            // Fast attack, slow 120 ms church reverb decay
            env_smooth = if m > env_smooth {
                0.7 * env_smooth + 0.3 * m
            } else {
                0.999 * env_smooth + 0.001 * m
            };
            // Pure random phase carrier -> GCC-PHAT cannot possibly lock!
            clip_b[i] = env_smooth * prng(&mut seed) + 0.08 * prng(&mut seed);
        }

        let res = align_multiband_envelope(&master, &clip_b, sr as u32, 2.35, 1.5).unwrap();
        let err_ms = (res.offset_seconds - offset_sec).abs() * 1000.0;
        assert!(
            err_ms < 25.0,
            "expected < 25 ms zero-phase error, got {err_ms:.2} ms (z={:.1}, psr={:.2})",
            res.z_score,
            res.psr
        );
        assert!(res.z_score > 7.5, "low multiband z_score {}", res.z_score);
        assert!(res.psr > 1.45, "low multiband psr {}", res.psr);

        // Unrelated audio must be rejected (low z-score / low psr)
        let mut unrelated = vec![0.0f32; len_b];
        for s in &mut unrelated {
            *s = prng(&mut seed);
        }
        if let Some(false_res) = align_multiband_envelope(&master, &unrelated, sr as u32, 2.35, 1.5)
        {
            assert!(
                false_res.z_score < 6.5 || false_res.psr < 1.35,
                "false positive on unrelated audio: z={:.1}, psr={:.2}",
                false_res.z_score,
                false_res.psr
            );
        }
    }
}
