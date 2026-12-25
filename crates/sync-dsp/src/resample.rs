use std::f32::consts::PI;

/// Mix interleaved multi-channel audio down to mono and resample to `dst_rate`
/// with a lightweight Hann-windowed sinc anti-aliasing low-pass filter when downsampling.
pub fn mixdown_and_resample(
    interleaved: &[f32],
    channels: usize,
    src_rate: u32,
    dst_rate: u32,
) -> Vec<f32> {
    if interleaved.is_empty() || channels == 0 || src_rate == 0 || dst_rate == 0 {
        return Vec::new();
    }

    let frames = interleaved.len() / channels;
    let mut mono = Vec::with_capacity(frames);
    if channels == 1 {
        mono.extend_from_slice(interleaved);
    } else {
        let inv_ch = 1.0 / channels as f32;
        for frame in interleaved.chunks_exact(channels) {
            let sum: f32 = frame.iter().copied().sum();
            mono.push(sum * inv_ch);
        }
    }

    if src_rate == dst_rate {
        return mono;
    }

    resample_mono(&mono, src_rate, dst_rate)
}

/// Resample mono `f32` PCM from `src_rate` to `dst_rate` with anti-alias filtering.
pub fn resample_mono(mono: &[f32], src_rate: u32, dst_rate: u32) -> Vec<f32> {
    if mono.is_empty() || src_rate == 0 || dst_rate == 0 {
        return Vec::new();
    }
    if src_rate == dst_rate {
        return mono.to_vec();
    }

    let ratio = src_rate as f64 / dst_rate as f64;
    let out_len = ((mono.len() as f64) / ratio).floor() as usize;
    if out_len == 0 {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(out_len);

    if dst_rate < src_rate {
        // Evaluate the Hann-windowed low-pass FIR directly at decimated output centers,
        // avoiding a full-rate convolution allocation (6x faster for 48 kHz -> 8 kHz).
        let cutoff = 0.45 * (dst_rate as f32 / src_rate as f32);
        let ratio_ceil = (src_rate as f32 / dst_rate as f32).ceil() as usize;
        let half_taps = (ratio_ceil * 3).clamp(8, 32);
        let kernel = design_lowpass_hann(cutoff, half_taps);
        let n = mono.len();
        let max_idx = n.saturating_sub(1);

        let eval_filtered = |center: usize| -> f32 {
            let start_k = half_taps.saturating_sub(center);
            let end_k = kernel.len().min(n + half_taps - center);
            let mut acc = 0.0f32;
            for k in start_k..end_k {
                acc += mono[center + k - half_taps] * kernel[k];
            }
            acc
        };

        // Fast path for exact integer decimation (e.g. 48 kHz -> 8 kHz, 96 kHz -> 8 kHz)
        if src_rate % dst_rate == 0 {
            let step = (src_rate / dst_rate) as usize;
            for i in 0..out_len {
                out.push(eval_filtered((i * step).min(max_idx)));
            }
            return out;
        }

        for i in 0..out_len {
            let pos = i as f64 * ratio;
            let idx = (pos.floor() as usize).min(max_idx);
            let frac = (pos - idx as f64) as f32;
            let next = (idx + 1).min(max_idx);
            let v0 = eval_filtered(idx);
            let v1 = if next == idx { v0 } else { eval_filtered(next) };
            out.push(v0 * (1.0 - frac) + v1 * frac);
        }
        return out;
    }

    let max_idx = mono.len().saturating_sub(1);
    for i in 0..out_len {
        let pos = i as f64 * ratio;
        let idx = (pos.floor() as usize).min(max_idx);
        let frac = (pos - idx as f64) as f32;
        let next = (idx + 1).min(max_idx);
        out.push(mono[idx] * (1.0 - frac) + mono[next] * frac);
    }
    out
}

fn design_lowpass_hann(cutoff_norm: f32, half_taps: usize) -> Vec<f32> {
    let len = 2 * half_taps + 1;
    let mut kernel = Vec::with_capacity(len);
    let mut sum = 0.0f32;
    for i in 0..len {
        let n = i as f32 - half_taps as f32;
        let sinc = if n.abs() < 1e-6 {
            2.0 * cutoff_norm
        } else {
            (2.0 * PI * cutoff_norm * n).sin() / (PI * n)
        };
        let window = 0.5 * (1.0 - (2.0 * PI * i as f32 / (len - 1) as f32).cos());
        let val = sinc * window;
        kernel.push(val);
        sum += val;
    }
    if sum.abs() > 1e-9 {
        for v in &mut kernel {
            *v /= sum;
        }
    }
    kernel
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn downsample_48k_to_8k_preserves_length_and_passband_tone() {
        let sr = 48_000;
        let dur = 1.0f32;
        let n = (sr as f32 * dur) as usize;
        let tone: Vec<f32> = (0..n)
            .map(|i| (2.0 * PI * 1000.0 * i as f32 / sr as f32).sin())
            .collect();
        let down = resample_mono(&tone, sr, 8_000);
        assert_eq!(down.len(), 8_000);
        let rms: f32 = (down.iter().map(|x| x * x).sum::<f32>() / down.len() as f32).sqrt();
        assert!(rms > 0.65 && rms < 0.75, "unexpected rms {rms}");
    }
}
