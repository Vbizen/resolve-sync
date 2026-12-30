use rayon::prelude::*;
use rustfft::{num_complex::Complex, FftPlanner};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::f32::consts::PI;
use std::hash::{BuildHasherDefault, Hasher};

pub const FP_FFT_SIZE: usize = 512;
pub const FP_HOP_SIZE: usize = 256; // 32 ms frames at 8 kHz — naturally absorbs early room reflections

// At 8 kHz, bin spacing = 15.625 Hz.
// Bins 19..=218 correspond to ~297 Hz .. ~3406 Hz (speech & music core, rejects wind/rumble).
const MIN_BIN: usize = 19;
const MAX_BIN: usize = 218;
const PEAK_TIME_RADIUS: usize = 3; // ±96 ms
const PEAK_FREQ_RADIUS: usize = 5; // ±78 Hz
const MAX_PEAKS_PER_FRAME: usize = 2; // prominent peaks (~20-35 peaks/sec)
const TARGET_DT_MIN: usize = 3; // ~96 ms at 8 kHz
const TARGET_DT_MAX: usize = 45; // ~1.44 s at 8 kHz
const FAN_OUT: usize = 6;
const MIN_LOG_MAG_FLOOR: f32 = 0.012;

/// Fast non-cryptographic FxHash for hot DSP hash maps (zero extra dependencies).
#[derive(Default)]
struct FxHasher {
    hash: u64,
}

impl Hasher for FxHasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.hash
    }

    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.hash = (self.hash.rotate_left(5) ^ b as u64).wrapping_mul(0x517cc1b727220a95);
        }
    }

    #[inline]
    fn write_u32(&mut self, i: u32) {
        self.hash = (self.hash.rotate_left(5) ^ i as u64).wrapping_mul(0x517cc1b727220a95);
    }

    #[inline]
    fn write_u64(&mut self, i: u64) {
        self.hash = (self.hash.rotate_left(5) ^ i).wrapping_mul(0x517cc1b727220a95);
    }

    #[inline]
    fn write_i32(&mut self, i: i32) {
        self.write_u32(i as u32);
    }
}

type FxHashMap<K, V> = HashMap<K, V, BuildHasherDefault<FxHasher>>;
type FxHashSet<K> = HashSet<K, BuildHasherDefault<FxHasher>>;

/// A single acoustic landmark hash `(f1_q, f2_q, dt)` occurring at frame `time_frame`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Landmark {
    pub hash: u32,
    pub time_frame: u32,
}

/// Serialized fingerprint + compact onset-flux envelope for one clip.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ClipFingerprint {
    pub sample_rate: u32,
    pub hop_size: u32,
    pub num_frames: u32,
    pub landmarks: Vec<Landmark>,
    /// Spectral-flux onset envelope at `sample_rate / hop_size` Hz (31.25 Hz at 8 kHz)
    /// used for sub-10ms Pass 2 rescue on unmatched noisy clips & detached islands.
    pub onset_envelope: Vec<f32>,
}

impl ClipFingerprint {
    pub fn empty(sample_rate: u32) -> Self {
        Self {
            sample_rate,
            hop_size: FP_HOP_SIZE as u32,
            num_frames: 0,
            landmarks: Vec::new(),
            onset_envelope: Vec::new(),
        }
    }

    pub fn frame_rate_hz(&self) -> f64 {
        self.sample_rate as f64 / self.hop_size.max(1) as f64
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out =
            Vec::with_capacity(28 + self.landmarks.len() * 8 + self.onset_envelope.len() * 4);
        out.extend_from_slice(b"RSFP");
        out.extend_from_slice(&4u32.to_le_bytes());
        out.extend_from_slice(&self.sample_rate.to_le_bytes());
        out.extend_from_slice(&self.hop_size.to_le_bytes());
        out.extend_from_slice(&self.num_frames.to_le_bytes());
        out.extend_from_slice(&(self.landmarks.len() as u32).to_le_bytes());
        out.extend_from_slice(&(self.onset_envelope.len() as u32).to_le_bytes());
        for lm in &self.landmarks {
            out.extend_from_slice(&lm.hash.to_le_bytes());
            out.extend_from_slice(&lm.time_frame.to_le_bytes());
        }
        for &v in &self.onset_envelope {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out
    }

    pub fn from_bytes(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < 28 || &bytes[0..4] != b"RSFP" {
            return None;
        }
        let version = u32::from_le_bytes(bytes[4..8].try_into().ok()?);
        if version != 4 {
            return None;
        }
        let sample_rate = u32::from_le_bytes(bytes[8..12].try_into().ok()?);
        let hop_size = u32::from_le_bytes(bytes[12..16].try_into().ok()?);
        let num_frames = u32::from_le_bytes(bytes[16..20].try_into().ok()?);
        let lm_count = u32::from_le_bytes(bytes[20..24].try_into().ok()?) as usize;
        let env_count = u32::from_le_bytes(bytes[24..28].try_into().ok()?) as usize;
        let expected_len = 28 + lm_count * 8 + env_count * 4;
        if bytes.len() != expected_len {
            return None;
        }

        let lm_end = 28 + lm_count * 8;
        let mut landmarks = Vec::with_capacity(lm_count);
        for chunk in bytes[28..lm_end].chunks_exact(8) {
            let hash = u32::from_le_bytes(chunk[0..4].try_into().ok()?);
            let time_frame = u32::from_le_bytes(chunk[4..8].try_into().ok()?);
            landmarks.push(Landmark { hash, time_frame });
        }

        let mut onset_envelope = Vec::with_capacity(env_count);
        for chunk in bytes[lm_end..].chunks_exact(4) {
            onset_envelope.push(f32::from_le_bytes(chunk.try_into().ok()?));
        }

        Some(Self {
            sample_rate,
            hop_size,
            num_frames,
            landmarks,
            onset_envelope,
        })
    }
}

/// Candidate match pair returned by Stage 1 coarse retrieval.
/// Offset sign convention: `coarse_offset_seconds ≈ T_b - T_a = t_a - t_b`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CandidatePair {
    pub clip_a: usize,
    pub clip_b: usize,
    pub coarse_offset_seconds: f64,
    pub votes: u32,
}

/// Compute Shazam/Audfprint-style spectral peak-pair landmarks + spectral-flux onset envelope
/// in a single STFT pass over mono PCM (typically 8 kHz).
pub fn extract_fingerprint(samples: &[f32], sample_rate: u32) -> ClipFingerprint {
    if samples.len() < FP_FFT_SIZE {
        return ClipFingerprint {
            sample_rate,
            hop_size: FP_HOP_SIZE as u32,
            num_frames: 0,
            landmarks: Vec::new(),
            onset_envelope: Vec::new(),
        };
    }

    let num_frames = (samples.len() - FP_FFT_SIZE) / FP_HOP_SIZE + 1;
    let active_bins = MAX_BIN - MIN_BIN + 1;

    static HANN_WINDOW: std::sync::OnceLock<[f32; FP_FFT_SIZE]> = std::sync::OnceLock::new();
    let window = HANN_WINDOW.get_or_init(|| {
        let mut w = [0.0f32; FP_FFT_SIZE];
        for (i, slot) in w.iter_mut().enumerate() {
            *slot = 0.5 * (1.0 - (2.0 * PI * i as f32 / (FP_FFT_SIZE - 1) as f32).cos());
        }
        w
    });

    static FP_FFT: std::sync::OnceLock<std::sync::Arc<dyn rustfft::Fft<f32>>> =
        std::sync::OnceLock::new();
    let fft = FP_FFT.get_or_init(|| {
        let mut planner = FftPlanner::<f32>::new();
        planner.plan_fft_forward(FP_FFT_SIZE)
    });

    let mut fft_buf = [Complex::new(0.0f32, 0.0f32); FP_FFT_SIZE];
    let mut scratch = vec![Complex::new(0.0f32, 0.0f32); fft.get_inplace_scratch_len()];

    let mut spec = vec![0.0f32; num_frames * active_bins];
    let mut bin_sum = vec![0.0f64; active_bins];

    for f in 0..num_frames {
        let start = f * FP_HOP_SIZE;
        let frame = &samples[start..start + FP_FFT_SIZE];
        for i in 0..FP_FFT_SIZE {
            fft_buf[i] = Complex::new(frame[i] * window[i], 0.0);
        }
        fft.process_with_scratch(&mut fft_buf, &mut scratch);

        let row_offset = f * active_bins;
        let inv_fft = 1.0 / (FP_FFT_SIZE as f32);
        for b in 0..active_bins {
            let mag = fft_buf[MIN_BIN + b].norm() * inv_fft;
            let log_mag = (1.0 + 40.0 * mag).ln();
            spec[row_offset + b] = log_mag;
            bin_sum[b] += log_mag as f64;
        }
    }

    // Per-frequency-bin mean subtraction flattens camera-mic coloration
    let inv_frames = 1.0 / num_frames as f64;
    let bin_mean: Vec<f32> = bin_sum.iter().map(|&s| (s * inv_frames) as f32).collect();
    let mut frame_medians = vec![0.0f32; num_frames];
    let mut sort_buf = vec![0.0f32; active_bins];
    let mut onset_envelope = vec![0.0f32; num_frames];

    for f in 0..num_frames {
        let row = f * active_bins;
        let mut flux = 0.0f32;
        for b in 0..active_bins {
            let v = (spec[row + b] - bin_mean[b]).max(0.0);
            if f > 0 {
                let prev = spec[(f - 1) * active_bins + b];
                let diff = v - prev;
                if diff > 0.0 {
                    flux += diff;
                }
            }
            spec[row + b] = v;
            sort_buf[b] = v;
        }
        onset_envelope[f] = flux;
        let mid = active_bins / 2;
        let (_, median, _) = sort_buf.select_nth_unstable_by(mid, |a, b| a.total_cmp(b));
        frame_medians[f] = *median;
    }

    // 2D local peak picking
    let mut peaks: Vec<(u32, u16, f32)> = Vec::with_capacity(num_frames * 2);
    let mut frame_peaks: Vec<(f32, u16)> = Vec::with_capacity(16);

    for t in 0..num_frames {
        let thresh = (frame_medians[t] * 1.8).max(MIN_LOG_MAG_FLOOR);
        frame_peaks.clear();

        let t_lo = t.saturating_sub(PEAK_TIME_RADIUS);
        let t_hi = (t + PEAK_TIME_RADIUS).min(num_frames - 1);

        for b in 0..active_bins {
            let val = spec[t * active_bins + b];
            if val <= thresh {
                continue;
            }
            let b_lo = b.saturating_sub(PEAK_FREQ_RADIUS);
            let b_hi = (b + PEAK_FREQ_RADIUS).min(active_bins - 1);

            let mut is_max = true;
            'nbr: for nt in t_lo..=t_hi {
                let row = nt * active_bins;
                for nb in b_lo..=b_hi {
                    if nt == t && nb == b {
                        continue;
                    }
                    let other = spec[row + nb];
                    if other > val || (other == val && (nt < t || (nt == t && nb < b))) {
                        is_max = false;
                        break 'nbr;
                    }
                }
            }
            if is_max {
                frame_peaks.push((val, b as u16));
            }
        }

        if frame_peaks.len() > MAX_PEAKS_PER_FRAME {
            frame_peaks.sort_unstable_by(|a, b| b.0.total_cmp(&a.0));
            frame_peaks.truncate(MAX_PEAKS_PER_FRAME);
        }
        for &(val, b) in &frame_peaks {
            peaks.push((t as u32, b, val));
        }
    }

    // Combinatorial peak pairing: 31.25 Hz bin quantization (f >> 1) for reverb/noise resilience
    let mut landmarks = Vec::with_capacity(peaks.len() * FAN_OUT);
    let mut zone_targets: Vec<(f32, u32, u16)> = Vec::with_capacity(64);

    for i in 0..peaks.len() {
        let (t1, f1, _) = peaks[i];
        zone_targets.clear();

        for &(t2, f2, val2) in &peaks[i + 1..] {
            let dt = (t2 - t1) as usize;
            if dt < TARGET_DT_MIN {
                continue;
            }
            if dt > TARGET_DT_MAX {
                break;
            }
            zone_targets.push((val2, t2, f2));
        }

        if zone_targets.len() > FAN_OUT {
            zone_targets.sort_unstable_by(|a, b| b.0.total_cmp(&a.0));
            zone_targets.truncate(FAN_OUT);
        }

        let f1_q = ((f1 >> 1) as u32) & 0x7F;
        for &(_, t2, f2) in &zone_targets {
            let f2_q = ((f2 >> 1) as u32) & 0x7F;
            let dt_q = ((t2 - t1) as u32) & 0x3F;
            let hash = (f1_q << 13) | (f2_q << 6) | dt_q;
            landmarks.push(Landmark {
                hash,
                time_frame: t1,
            });
        }
    }

    ClipFingerprint {
        sample_rate,
        hop_size: FP_HOP_SIZE as u32,
        num_frames: num_frames as u32,
        landmarks,
        onset_envelope,
    }
}

/// Inverted hash index across all clips for fast sub-quadratic candidate retrieval.
pub struct FingerprintIndex {
    sample_rate: u32,
    hop_size: u32,
    /// `hash -> [(clip_idx, time_frame)]`
    postings: FxHashMap<u32, Vec<(u32, u32)>>,
}

impl FingerprintIndex {
    /// Build an inverted index from clip fingerprints, pruning per-clip repetitive hum
    /// and globally noisy stop-hashes.
    pub fn build(fingerprints: &[ClipFingerprint], max_postings_per_hash: usize) -> Self {
        let sample_rate = fingerprints
            .iter()
            .find(|f| f.sample_rate > 0)
            .map(|f| f.sample_rate)
            .unwrap_or(8_000);
        let hop_size = fingerprints
            .iter()
            .find(|f| f.hop_size > 0)
            .map(|f| f.hop_size)
            .unwrap_or(FP_HOP_SIZE as u32);

        let total_lm: usize = fingerprints.iter().map(|f| f.landmarks.len()).sum();
        let mut postings: FxHashMap<u32, Vec<(u32, u32)>> =
            HashMap::with_capacity_and_hasher((total_lm / 4).min(500_000), Default::default());

        let mut clip_hash_counts: FxHashMap<u32, u32> = HashMap::default();
        for (clip_idx, fp) in fingerprints.iter().enumerate() {
            if fp.landmarks.is_empty() {
                continue;
            }
            let cid = clip_idx as u32;
            // Suppress only hashes repeating more than once every ~8 seconds within a long clip
            // (constant AC hum, fan drone, metronome) without harming 1-hour speech recordings.
            if fp.landmarks.len() > 20_000 {
                let max_per_clip = (fp.num_frames / 250).max(32);
                clip_hash_counts.clear();
                for lm in &fp.landmarks {
                    *clip_hash_counts.entry(lm.hash).or_insert(0) += 1;
                }
                for lm in &fp.landmarks {
                    if clip_hash_counts
                        .get(&lm.hash)
                        .copied()
                        .unwrap_or(0)
                        > max_per_clip
                    {
                        continue;
                    }
                    postings.entry(lm.hash).or_default().push((cid, lm.time_frame));
                }
            } else {
                for lm in &fp.landmarks {
                    postings.entry(lm.hash).or_default().push((cid, lm.time_frame));
                }
            }
        }

        postings.retain(|_, list| list.len() >= 2 && list.len() <= max_postings_per_hash);

        Self {
            sample_rate,
            hop_size,
            postings,
        }
    }

    /// Single-pass parallel candidate retrieval (shorter clip always queries longer clip),
    /// followed by symmetric per-clip top-K selection so short clips are never starved by long recorders.
    pub fn find_candidates(
        &self,
        fingerprints: &[ClipFingerprint],
        track_ids: &[u32],
        min_votes: u32,
        max_candidates_per_clip: usize,
    ) -> Vec<CandidatePair> {
        self.find_candidates_cancellable(
            fingerprints,
            track_ids,
            min_votes,
            max_candidates_per_clip,
            None,
        )
    }

    /// Same as `find_candidates`, with optional cancellation flag checked between clips.
    pub fn find_candidates_cancellable(
        &self,
        fingerprints: &[ClipFingerprint],
        track_ids: &[u32],
        min_votes: u32,
        max_candidates_per_clip: usize,
        cancel: Option<&std::sync::atomic::AtomicBool>,
    ) -> Vec<CandidatePair> {
        const BUCKET_FRAMES: i32 = 2; // 64 ms bucket width at 32 ms hop
        // Cap query landmarks per clip when comparing two multi-hour clips against each other;
        // shorter clips (<= ~4 min) are never strided and still query 100% of their landmarks.
        const MAX_QUERY_LANDMARKS: usize = 50_000;

        let frame_sec = self.hop_size as f64 / self.sample_rate as f64;
        let n = fingerprints.len();

        let raw_pairs: Vec<CandidatePair> = (0..n)
            .into_par_iter()
            .flat_map_iter(|clip_q| {
                if let Some(flag) = cancel {
                    if flag.load(std::sync::atomic::Ordering::Relaxed) {
                        return Vec::new();
                    }
                }
                let fp_q = &fingerprints[clip_q];
                let len_q = fp_q.landmarks.len();
                if len_q == 0 {
                    return Vec::new();
                }
                let track_q = track_ids[clip_q];
                let stride = (len_q / MAX_QUERY_LANDMARKS).max(1);

                let mut votes: FxHashMap<u64, (u32, i64)> =
                    HashMap::with_capacity_and_hasher(1024, Default::default());

                for lm in fp_q.landmarks.iter().step_by(stride) {
                    if let Some(list) = self.postings.get(&lm.hash) {
                        for &(clip_r_u32, frame_r) in list {
                            let clip_r = clip_r_u32 as usize;
                            // Always query from the shorter clip into the longer clip (tie-break by index)
                            // so 1-hour master recorders never iterate 1M landmarks against 100 short clips.
                            if track_ids[clip_r] == track_q {
                                continue;
                            }
                            let len_r = fingerprints[clip_r].landmarks.len();
                            if (len_r, clip_r) <= (len_q, clip_q) {
                                continue;
                            }
                            let diff = lm.time_frame as i32 - frame_r as i32;
                            let bucket = diff.div_euclid(BUCKET_FRAMES);
                            let key = ((clip_r_u32 as u64) << 32) | (bucket as u32 as u64);
                            let entry = votes.entry(key).or_insert((0, 0));
                            entry.0 += 1;
                            entry.1 += diff as i64;
                        }
                    }
                }

                let mut by_partner: FxHashMap<u32, Vec<(i32, u32, i64)>> =
                    HashMap::with_capacity_and_hasher(64, Default::default());
                for (key, (count, sum_diff)) in votes {
                    if count == 0 {
                        continue;
                    }
                    let clip_r = (key >> 32) as u32;
                    let bucket = (key as u32) as i32;
                    by_partner
                        .entry(clip_r)
                        .or_default()
                        .push((bucket, count, sum_diff));
                }

                let mut local_cands = Vec::new();
                for (clip_r_u32, mut buckets) in by_partner {
                    buckets.sort_unstable_by_key(|&(b, _, _)| b);
                    let mut best_votes = 0u32;
                    let mut best_mean_frames = 0.0f64;

                    for i in 0..buckets.len() {
                        let (b0, c0, s0) = buckets[i];
                        let mut total_c = c0;
                        let mut total_s = s0;
                        if i + 1 < buckets.len() && buckets[i + 1].0 == b0 + 1 {
                            total_c += buckets[i + 1].1;
                            total_s += buckets[i + 1].2;
                        }
                        if total_c > best_votes {
                            best_votes = total_c;
                            best_mean_frames = total_s as f64 / total_c as f64;
                        }
                    }

                    if best_votes >= min_votes {
                        let clip_r = clip_r_u32 as usize;
                        let offset_qr = best_mean_frames * frame_sec; // ≈ T_r - T_q
                        // Canonicalize so clip_a < clip_b and offset ≈ T_b - T_a
                        let (clip_a, clip_b, coarse_offset_seconds) = if clip_q < clip_r {
                            (clip_q, clip_r, offset_qr)
                        } else {
                            (clip_r, clip_q, -offset_qr)
                        };
                        local_cands.push(CandidatePair {
                            clip_a,
                            clip_b,
                            coarse_offset_seconds,
                            votes: best_votes,
                        });
                    }
                }
                local_cands
            })
            .collect();

        // Per-clip symmetric top-K selection
        let mut per_clip_lists: Vec<Vec<usize>> = vec![Vec::new(); n];
        for (idx, c) in raw_pairs.iter().enumerate() {
            per_clip_lists[c.clip_a].push(idx);
            per_clip_lists[c.clip_b].push(idx);
        }

        let mut keep_indices: FxHashSet<usize> = HashSet::default();
        for list in &mut per_clip_lists {
            if list.len() > max_candidates_per_clip {
                list.sort_unstable_by(|&i, &j| raw_pairs[j].votes.cmp(&raw_pairs[i].votes));
                list.truncate(max_candidates_per_clip);
            }
            for &idx in list.iter() {
                keep_indices.insert(idx);
            }
        }

        let mut out: Vec<CandidatePair> = keep_indices.into_iter().map(|i| raw_pairs[i]).collect();
        out.sort_unstable_by(|a, b| b.votes.cmp(&a.votes));
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synth_chirpy_signal(sr: u32, dur_sec: f32) -> Vec<f32> {
        let n = (sr as f32 * dur_sec) as usize;
        let mut out = vec![0.0f32; n];
        for i in 0..n {
            let t = i as f32 / sr as f32;
            let env = (0.5 + 0.5 * (2.0 * PI * 2.3 * t).sin())
                * (0.5 + 0.5 * (2.0 * PI * 0.7 * t).cos());
            let f1 = 450.0 + 300.0 * (2.0 * PI * 0.45 * t).sin();
            let f2 = 1200.0 + 700.0 * (2.0 * PI * 0.85 * t + 1.1).cos();
            let f3 = 2300.0 + 400.0 * (2.0 * PI * 1.3 * t).sin();
            out[i] = env
                * (0.4 * (2.0 * PI * f1 * t).sin()
                    + 0.35 * (2.0 * PI * f2 * t).sin()
                    + 0.25 * (2.0 * PI * f3 * t).sin());
        }
        out
    }

    #[test]
    fn fingerprint_recovers_positive_and_negative_offsets() {
        let sr = 8_000u32;
        let master = synth_chirpy_signal(sr, 25.0);
        let clip_a = &master[0..(20 * sr as usize)];
        let clip_b = &master[(4.25 * sr as f32) as usize..(22 * sr as usize)];

        let fp_a = extract_fingerprint(clip_a, sr);
        let fp_b = extract_fingerprint(clip_b, sr);
        assert!(!fp_a.landmarks.is_empty());
        assert_eq!(fp_a.onset_envelope.len(), fp_a.num_frames as usize);

        let index = FingerprintIndex::build(&[fp_a.clone(), fp_b.clone()], 200);
        let cands = index.find_candidates(&[fp_a.clone(), fp_b.clone()], &[0, 1], 3, 8);
        assert_eq!(cands.len(), 1);
        assert!(
            (cands[0].coarse_offset_seconds - 4.25).abs() < 0.08,
            "got offset {}",
            cands[0].coarse_offset_seconds
        );

        let index_rev = FingerprintIndex::build(&[fp_b.clone(), fp_a.clone()], 200);
        let cands_rev = index_rev.find_candidates(&[fp_b, fp_a], &[1, 0], 3, 8);
        assert_eq!(cands_rev.len(), 1);
        assert!(
            (cands_rev[0].coarse_offset_seconds - (-4.25)).abs() < 0.08,
            "got reverse offset {}",
            cands_rev[0].coarse_offset_seconds
        );
    }

    #[test]
    fn fingerprint_binary_roundtrip() {
        let sr = 8_000u32;
        let master = synth_chirpy_signal(sr, 6.0);
        let fp = extract_fingerprint(&master, sr);
        let restored = ClipFingerprint::from_bytes(&fp.to_bytes()).unwrap();
        assert_eq!(fp.landmarks, restored.landmarks);
        assert_eq!(fp.onset_envelope, restored.onset_envelope);
    }
}
