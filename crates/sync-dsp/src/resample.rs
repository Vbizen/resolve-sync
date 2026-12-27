use rubato::{FftFixedIn, Resampler};
use std::f32::consts::PI;

/// Mix interleaved multi-channel audio down to mono and resample to `dst_rate`
/// using `rubato`'s brick-wall FFT synchronous resampler when applicable, with a
/// Hann-windowed FIR fallback for very short buffers.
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

/// Resample mono `f32` PCM from `src_rate` to `dst_rate` with phase-compensated
/// brick-wall anti-aliasing powered by `rubato::FftFixedIn`.
pub fn resample_mono(mono: &[f32], src_rate: u32, dst_rate: u32) -> Vec<f32> {
    if mono.is_empty() || src_rate == 0 || dst_rate == 0 {
        return Vec::new();
    }
    if src_rate == dst_rate {
        return mono.to_vec();
    }

    let ratio = src_rate as f64 / dst_rate as f64;
    let expected_len = ((mono.len() as f64) / ratio).floor() as usize;
    if expected_len == 0 {
        return Vec::new();
    }

    // Use Rubato's high-speed FFT synchronous resampler for real clips (>= 2048 samples).
    // Compensate its deterministic group delay (`output_delay()`) so time alignment at t=0
    // stays sample-accurate for GCC-PHAT sync.
    if mono.len() >= 2048 {
        if let Some(resampled) = resample_with_rubato_fft(mono, src_rate, dst_rate, expected_len) {
            return resampled;
        }
    }

    resample_mono_fir_fallback(mono, src_rate, dst_rate, expected_len)
}

fn resample_with_rubato_fft(
    mono: &[f32],
    src_rate: u32,
    dst_rate: u32,
    expected_len: usize,
) -> Option<Vec<f32>> {
    let chunk_size = 4096usize;
    let mut resampler =
        FftFixedIn::<f32>::new(src_rate as usize, dst_rate as usize, chunk_size, 2, 1).ok()?;
    let delay = resampler.output_delay();
    let ratio = dst_rate as f64 / src_rate as f64;
    let pad_in = ((delay as f64 / ratio).ceil() as usize) + chunk_size;

    let mut raw_out = Vec::with_capacity(expected_len + delay + chunk_size);
    let mut pos = 0usize;

    while pos + chunk_size <= mono.len() {
        let waves_in = [&mono[pos..pos + chunk_size]];
        let out = resampler.process(&waves_in, None).ok()?;
        raw_out.extend_from_slice(&out[0]);
        pos += chunk_size;
    }

    // Flush remaining input samples + zero-padding to drain the FFT filter delay cleanly.
    let mut tail = Vec::with_capacity((mono.len() - pos) + pad_in);
    tail.extend_from_slice(&mono[pos..]);
    tail.resize(tail.len() + pad_in, 0.0f32);

    let mut tpos = 0usize;
    while tpos + chunk_size <= tail.len() && raw_out.len() < expected_len + delay {
        let waves_in = [&tail[tpos..tpos + chunk_size]];
        let out = resampler.process(&waves_in, None).ok()?;
        raw_out.extend_from_slice(&out[0]);
        tpos += chunk_size;
    }
    if tpos < tail.len() && raw_out.len() < expected_len + delay {
        let waves_in = [&tail[tpos..]];
        if let Ok(out) = resampler.process_partial(Some(&waves_in), None) {
            raw_out.extend_from_slice(&out[0]);
        }
    }

    if raw_out.len() < delay + expected_len {
        raw_out.resize(delay + expected_len, 0.0f32);
    }

    Some(raw_out[delay..delay + expected_len].to_vec())
}

fn resample_mono_fir_fallback(
    mono: &[f32],
    src_rate: u32,
    dst_rate: u32,
    out_len: usize,
) -> Vec<f32> {
    let ratio = src_rate as f64 / dst_rate as f64;
    let mut out = Vec::with_capacity(out_len);

    if dst_rate < src_rate {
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

/// Streaming phase-compensated mono resampler powered by `rubato::FftFixedIn`.
///
/// Consumes arbitrary-size mono chunks at `src_rate` and emits downsampled PCM at `dst_rate`
/// with constant O(1) internal buffer overhead, eliminating multi-gigabyte transient buffers
/// when decoding multi-hour 48/96 kHz recordings.
pub struct StreamingMonoResampler {
    src_rate: u32,
    dst_rate: u32,
    chunk_size: usize,
    resampler: Option<FftFixedIn<f32>>,
    delay: usize,
    pending: Vec<f32>,
    raw_out: Vec<f32>,
    total_in: usize,
    fallback_buf: Vec<f32>,
}

impl StreamingMonoResampler {
    pub fn new(src_rate: u32, dst_rate: u32, estimated_out_samples: usize) -> Self {
        let chunk_size = 4096usize;
        if src_rate == 0 || dst_rate == 0 || src_rate == dst_rate {
            return Self {
                src_rate,
                dst_rate,
                chunk_size,
                resampler: None,
                delay: 0,
                pending: Vec::new(),
                raw_out: Vec::with_capacity(estimated_out_samples),
                total_in: 0,
                fallback_buf: Vec::new(),
            };
        }

        match FftFixedIn::<f32>::new(src_rate as usize, dst_rate as usize, chunk_size, 2, 1) {
            Ok(resampler) => {
                let delay = resampler.output_delay();
                Self {
                    src_rate,
                    dst_rate,
                    chunk_size,
                    resampler: Some(resampler),
                    delay,
                    pending: Vec::with_capacity(chunk_size * 2),
                    raw_out: Vec::with_capacity(estimated_out_samples + delay + chunk_size),
                    total_in: 0,
                    fallback_buf: Vec::new(),
                }
            }
            Err(_) => Self {
                src_rate,
                dst_rate,
                chunk_size,
                resampler: None,
                delay: 0,
                pending: Vec::new(),
                raw_out: Vec::new(),
                total_in: 0,
                fallback_buf: Vec::new(),
            },
        }
    }

    pub fn push(&mut self, samples: &[f32]) {
        if samples.is_empty() || self.src_rate == 0 || self.dst_rate == 0 {
            return;
        }
        self.total_in += samples.len();

        if self.src_rate == self.dst_rate {
            self.raw_out.extend_from_slice(samples);
            return;
        }

        let Some(resampler) = self.resampler.as_mut() else {
            self.fallback_buf.extend_from_slice(samples);
            return;
        };

        self.pending.extend_from_slice(samples);
        let mut consumed = 0usize;
        while consumed + self.chunk_size <= self.pending.len() {
            let waves_in = [&self.pending[consumed..consumed + self.chunk_size]];
            if let Ok(out) = resampler.process(&waves_in, None) {
                self.raw_out.extend_from_slice(&out[0]);
            }
            consumed += self.chunk_size;
        }
        if consumed > 0 {
            self.pending.drain(..consumed);
        }
    }

    pub fn finish(mut self) -> Vec<f32> {
        if self.total_in == 0 || self.src_rate == 0 || self.dst_rate == 0 {
            return Vec::new();
        }
        if self.src_rate == self.dst_rate {
            return self.raw_out;
        }

        let ratio = self.src_rate as f64 / self.dst_rate as f64;
        let expected_len = ((self.total_in as f64) / ratio).floor() as usize;
        if expected_len == 0 {
            return Vec::new();
        }

        // For very short clips (< 2048 samples), delegate cleanly to resample_mono FIR fallback.
        if self.total_in < 2048 && self.raw_out.is_empty() {
            let input = if !self.pending.is_empty() {
                &self.pending
            } else {
                &self.fallback_buf
            };
            return resample_mono(input, self.src_rate, self.dst_rate);
        }

        let Some(mut resampler) = self.resampler.take() else {
            return resample_mono(&self.fallback_buf, self.src_rate, self.dst_rate);
        };

        let inv_ratio = self.dst_rate as f64 / self.src_rate as f64;
        let pad_in = ((self.delay as f64 / inv_ratio).ceil() as usize) + self.chunk_size;
        let mut tail = Vec::with_capacity(self.pending.len() + pad_in);
        tail.extend_from_slice(&self.pending);
        tail.resize(tail.len() + pad_in, 0.0f32);

        let mut tpos = 0usize;
        while tpos + self.chunk_size <= tail.len() && self.raw_out.len() < expected_len + self.delay
        {
            let waves_in = [&tail[tpos..tpos + self.chunk_size]];
            if let Ok(out) = resampler.process(&waves_in, None) {
                self.raw_out.extend_from_slice(&out[0]);
            }
            tpos += self.chunk_size;
        }
        if tpos < tail.len() && self.raw_out.len() < expected_len + self.delay {
            let waves_in = [&tail[tpos..]];
            if let Ok(out) = resampler.process_partial(Some(&waves_in), None) {
                self.raw_out.extend_from_slice(&out[0]);
            }
        }

        if self.raw_out.len() < self.delay + expected_len {
            self.raw_out.resize(self.delay + expected_len, 0.0f32);
        }
        self.raw_out[self.delay..self.delay + expected_len].to_vec()
    }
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

    #[test]
    fn rubato_downsample_preserves_zero_phase_alignment_on_impulse() {
        let sr = 48_000usize;
        let mut signal = vec![0.0f32; sr];
        // Short burst centered at exactly t = 0.500s (sample 24000 -> sample 4000 at 8 kHz)
        for k in 0..12 {
            signal[24_000 + k - 6] = 1.0;
        }
        let down = resample_mono(&signal, 48_000, 8_000);
        assert_eq!(down.len(), 8_000);
        let (peak_idx, _) = down
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.abs().partial_cmp(&b.1.abs()).unwrap())
            .unwrap();
        let err_samples = (peak_idx as isize - 4_000).abs();
        assert!(
            err_samples <= 2,
            "rubato phase delay shifted impulse by {err_samples} samples (peak at {peak_idx})"
        );
    }

    #[test]
    fn streaming_resampler_matches_batch_resample_mono() {
        let sr = 48_000usize;
        let mut signal = vec![0.0f32; sr * 2];
        for i in 0..signal.len() {
            signal[i] = 0.4 * (2.0 * PI * 750.0 * i as f32 / sr as f32).sin();
        }
        for k in 0..10 {
            signal[sr + k - 5] = 0.95;
        }
        let batch = resample_mono(&signal, 48_000, 8_000);

        let mut streamer = StreamingMonoResampler::new(48_000, 8_000, 16_000);
        for chunk in signal.chunks(1023) {
            streamer.push(chunk);
        }
        let streamed = streamer.finish();

        assert_eq!(streamed.len(), batch.len());
        let max_diff = batch
            .iter()
            .zip(streamed.iter())
            .map(|(a, b)| (a - b).abs())
            .fold(0.0f32, f32::max);
        assert!(max_diff < 1e-5, "streaming diverged from batch by {max_diff}");
    }
}
