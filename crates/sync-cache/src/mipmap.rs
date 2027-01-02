use serde::{Deserialize, Serialize};

pub const DEFAULT_MIPMAP_BUCKETS: [u32; 4] = [256, 1024, 4096, 16384];

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WaveformMipmapLevel {
    pub samples_per_bucket: u32,
    /// `[min, max]` pairs per bucket.
    pub peaks: Vec<[f32; 2]>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct WaveformMipmaps {
    pub sample_rate: u32,
    pub total_samples: u64,
    pub levels: Vec<WaveformMipmapLevel>,
}

impl WaveformMipmaps {
    /// Compute multi-resolution min/max waveform pyramids from mono PCM samples.
    pub fn build(sample_rate: u32, samples: &[f32]) -> Self {
        let mut levels = Vec::with_capacity(DEFAULT_MIPMAP_BUCKETS.len());

        // Base level from raw PCM
        let base_bucket = DEFAULT_MIPMAP_BUCKETS[0] as usize;
        let base_peaks = compute_base_peaks(samples, base_bucket);
        levels.push(WaveformMipmapLevel {
            samples_per_bucket: DEFAULT_MIPMAP_BUCKETS[0],
            peaks: base_peaks,
        });

        // Coarser levels derived hierarchically from the previous level (4x decimation)
        for &bucket_size in &DEFAULT_MIPMAP_BUCKETS[1..] {
            let prev = levels.last().unwrap();
            let factor = (bucket_size / prev.samples_per_bucket) as usize;
            let peaks = decimate_peaks(&prev.peaks, factor);
            levels.push(WaveformMipmapLevel {
                samples_per_bucket: bucket_size,
                peaks,
            });
        }

        Self {
            sample_rate,
            total_samples: samples.len() as u64,
            levels,
        }
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(b"RSWM"); // magic
        out.extend_from_slice(&1u32.to_le_bytes()); // version
        out.extend_from_slice(&self.sample_rate.to_le_bytes());
        out.extend_from_slice(&self.total_samples.to_le_bytes());
        out.extend_from_slice(&(self.levels.len() as u32).to_le_bytes());
        for level in &self.levels {
            out.extend_from_slice(&level.samples_per_bucket.to_le_bytes());
            out.extend_from_slice(&(level.peaks.len() as u32).to_le_bytes());
            for &[min, max] in &level.peaks {
                out.extend_from_slice(&min.to_le_bytes());
                out.extend_from_slice(&max.to_le_bytes());
            }
        }
        out
    }

    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < 24 || &bytes[0..4] != b"RSWM" {
            return None;
        }
        let mut cursor = 4;
        let read_u32 = |c: &mut usize| -> Option<u32> {
            let slice = bytes.get(*c..*c + 4)?;
            *c += 4;
            Some(u32::from_le_bytes(slice.try_into().ok()?))
        };
        let read_u64 = |c: &mut usize| -> Option<u64> {
            let slice = bytes.get(*c..*c + 8)?;
            *c += 8;
            Some(u64::from_le_bytes(slice.try_into().ok()?))
        };
        let read_f32 = |c: &mut usize| -> Option<f32> {
            let slice = bytes.get(*c..*c + 4)?;
            *c += 4;
            Some(f32::from_le_bytes(slice.try_into().ok()?))
        };

        let version = read_u32(&mut cursor)?;
        if version != 1 {
            return None;
        }
        let sample_rate = read_u32(&mut cursor)?;
        let total_samples = read_u64(&mut cursor)?;
        let num_levels = read_u32(&mut cursor)? as usize;
        let mut levels = Vec::with_capacity(num_levels);
        for _ in 0..num_levels {
            let samples_per_bucket = read_u32(&mut cursor)?;
            let count = read_u32(&mut cursor)? as usize;
            let mut peaks = Vec::with_capacity(count);
            for _ in 0..count {
                let min = read_f32(&mut cursor)?;
                let max = read_f32(&mut cursor)?;
                peaks.push([min, max]);
            }
            levels.push(WaveformMipmapLevel {
                samples_per_bucket,
                peaks,
            });
        }
        Some(Self {
            sample_rate,
            total_samples,
            levels,
        })
    }
}

fn compute_base_peaks(samples: &[f32], bucket: usize) -> Vec<[f32; 2]> {
    if samples.is_empty() {
        return Vec::new();
    }
    samples
        .chunks(bucket)
        .map(|chunk| {
            let mut min = 1.0f32;
            let mut max = -1.0f32;
            let mut any = false;
            for &raw in chunk {
                let s = if raw.is_finite() {
                    raw.clamp(-1.0, 1.0)
                } else {
                    0.0
                };
                if !any {
                    min = s;
                    max = s;
                    any = true;
                } else {
                    if s < min {
                        min = s;
                    }
                    if s > max {
                        max = s;
                    }
                }
            }
            if any { [min, max] } else { [0.0, 0.0] }
        })
        .collect()
}

fn decimate_peaks(peaks: &[[f32; 2]], factor: usize) -> Vec<[f32; 2]> {
    peaks
        .chunks(factor.max(1))
        .map(|chunk| {
            let mut min = 1.0f32;
            let mut max = -1.0f32;
            let mut any = false;
            for &[raw_lo, raw_hi] in chunk {
                let lo = if raw_lo.is_finite() {
                    raw_lo.clamp(-1.0, 1.0)
                } else {
                    0.0
                };
                let hi = if raw_hi.is_finite() {
                    raw_hi.clamp(-1.0, 1.0)
                } else {
                    0.0
                };
                if !any {
                    min = lo;
                    max = hi;
                    any = true;
                } else {
                    if lo < min {
                        min = lo;
                    }
                    if hi > max {
                        max = hi;
                    }
                }
            }
            if any { [min, max] } else { [0.0, 0.0] }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mipmap_binary_roundtrip_preserves_extrema() {
        let mut samples = vec![0.0f32; 20_000];
        samples[500] = 0.95;
        samples[501] = -0.85;
        let mm = WaveformMipmaps::build(8_000, &samples);
        assert_eq!(mm.levels.len(), 4);
        assert_eq!(mm.levels[3].peaks[0], [-0.85, 0.95]);
        let decoded = WaveformMipmaps::from_bytes(&mm.to_bytes()).unwrap();
        assert_eq!(mm, decoded);
    }

    #[test]
    fn mipmap_clamps_32bit_float_overshoot_within_unit_bounds() {
        let mut samples = vec![0.0f32; 1024];
        samples[10] = 1.45;
        samples[11] = -1.32;
        samples[12] = f32::NAN;
        let mm = WaveformMipmaps::build(8_000, &samples);
        assert_eq!(mm.levels[0].peaks[0], [-1.0, 1.0]);
    }
}
