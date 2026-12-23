use crate::decoder::{DecodeError, MediaDecoder};
use rayon::prelude::*;
use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Instant;
use sync_cache::{CacheError, DiskCache, WaveformMipmaps};
use sync_dsp::{
    extract_fingerprint, find_envelope_offsets, fine_align_pair, measure_clock_drift,
    ClipFingerprint, FingerprintIndex,
};
use sync_model::{Project, SyncStatus};
use sync_solver::{solve_global_timeline, MatchEdge};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum SyncError {
    #[error("Sync cancelled by user")]
    Cancelled,
    #[error("Decode error: {0}")]
    Decode(#[from] DecodeError),
    #[error("Cache error: {0}")]
    Cache(#[from] CacheError),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncPhase {
    Ingesting,
    Indexing,
    FineAligning,
    Rescuing,
    Solving,
    Complete,
}

#[derive(Debug, Clone, Copy)]
pub struct SyncProgress {
    pub phase: SyncPhase,
    pub completed: usize,
    pub total: usize,
}

#[derive(Debug, Clone, Default)]
pub struct SyncMetrics {
    pub ingest_ms: u128,
    pub index_ms: u128,
    pub fine_align_ms: u128,
    pub rescue_ms: u128,
    pub solve_ms: u128,
    pub total_ms: u128,
    pub cache_hits: usize,
    pub cache_misses: usize,
    pub candidate_pairs: usize,
    pub verified_edges: usize,
    pub rescued_edges: usize,
    pub pruned_inconsistent_edges: usize,
    pub rejected_overlap_edges: usize,
    pub synced_clips: usize,
    pub locked_clips: usize,
    pub unmatched_clips: usize,
    pub islands_found: usize,
    pub drift_warnings: usize,
}

/// High-level orchestrator running the full multi-stage multicam sync pipeline:
/// 0. Parallel ingest, disk cache lookup/store, waveform mipmaps & STFT extraction
/// 1. Stage 1: Acoustic landmark inverted-index candidate retrieval
/// 2. Stage 2: Parallel band-limited regularized GCC-PHAT + clock drift detection
/// 3. Pass 2 Rescue: O(N log N) spectral-flux onset-envelope correlation for unmatched clips & small detached islands
/// 4. Stage 3: Global cycle-consistent IRLS graph solve + chronological island compaction
pub struct SyncEngine {
    cache: Option<DiskCache>,
}

impl SyncEngine {
    pub fn new(cache: Option<DiskCache>) -> Self {
        Self { cache }
    }

    pub fn sync_project<F>(
        &self,
        project: &mut Project,
        decoder: &dyn MediaDecoder,
        cancel: &AtomicBool,
        on_progress: F,
    ) -> Result<SyncMetrics, SyncError>
    where
        F: Fn(SyncProgress) + Send + Sync,
    {
        let total_start = Instant::now();
        let n = project.clips.len();
        if n == 0 {
            return Ok(SyncMetrics::default());
        }

        let sr = project.config.analysis_sample_rate;
        let cache_hits = AtomicUsize::new(0);
        let cache_misses = AtomicUsize::new(0);
        let ingest_done = AtomicUsize::new(0);

        // Stage 0 & 1A: Parallel decode/cache load + waveform mipmap generation + fingerprinting
        let t0 = Instant::now();
        on_progress(SyncProgress {
            phase: SyncPhase::Ingesting,
            completed: 0,
            total: n,
        });

        let ingested: Result<Vec<(Vec<f32>, ClipFingerprint)>, SyncError> = project
            .clips
            .par_iter()
            .map(|clip| {
                if cancel.load(Ordering::Relaxed) {
                    return Err(SyncError::Cancelled);
                }

                if let Some(cache) = &self.cache {
                    if let (Ok(Some(pcm)), Ok(Some(fp_bytes))) = (
                        cache.get_pcm(&clip.content_hash, sr),
                        cache.get_fingerprint_blob(&clip.content_hash, sr),
                    ) {
                        if let Some(fp) = ClipFingerprint::from_bytes(&fp_bytes) {
                            cache_hits.fetch_add(1, Ordering::Relaxed);
                            let done = ingest_done.fetch_add(1, Ordering::Relaxed) + 1;
                            on_progress(SyncProgress {
                                phase: SyncPhase::Ingesting,
                                completed: done,
                                total: n,
                            });
                            return Ok((pcm, fp));
                        }
                    }
                }

                cache_misses.fetch_add(1, Ordering::Relaxed);
                let pcm = decoder.decode_mono_pcm(&clip.media.path, sr)?;
                let fp = extract_fingerprint(&pcm, sr);

                if let Some(cache) = &self.cache {
                    let mipmaps = WaveformMipmaps::build(sr, &pcm);
                    let _ = cache.put_pcm(&clip.content_hash, sr, &pcm);
                    let _ = cache.put_mipmaps(&clip.content_hash, &mipmaps);
                    let _ = cache.put_fingerprint_blob(&clip.content_hash, sr, &fp.to_bytes());
                }

                let done = ingest_done.fetch_add(1, Ordering::Relaxed) + 1;
                on_progress(SyncProgress {
                    phase: SyncPhase::Ingesting,
                    completed: done,
                    total: n,
                });
                Ok((pcm, fp))
            })
            .collect();

        let ingested = ingested?;
        let ingest_ms = t0.elapsed().as_millis();

        if cancel.load(Ordering::Relaxed) {
            return Err(SyncError::Cancelled);
        }

        let (pcms, fingerprints): (Vec<Vec<f32>>, Vec<ClipFingerprint>) =
            ingested.into_iter().unzip();

        // Stage 1B: Build inverted landmark index with tight per-track stop-hash cap
        let t1 = Instant::now();
        on_progress(SyncProgress {
            phase: SyncPhase::Indexing,
            completed: 0,
            total: 1,
        });

        let track_ids: Vec<u32> = project.clips.iter().map(|c| c.track_id.0).collect();
        let num_tracks = project.tracks.len().max(2);
        let max_postings = (num_tracks * 16).clamp(48, 140);
        let index = FingerprintIndex::build(&fingerprints, max_postings);
        let candidates = index.find_candidates(
            &fingerprints,
            &track_ids,
            project.config.min_landmark_votes,
            project.config.max_candidates_per_clip,
        );
        let index_ms = t1.elapsed().as_millis();

        if cancel.load(Ordering::Relaxed) {
            return Err(SyncError::Cancelled);
        }

        // Stage 2: Parallel Band-Limited GCC-PHAT fine alignment + long-clip drift check
        let t2 = Instant::now();
        let total_cands = candidates.len();
        let align_done = AtomicUsize::new(0);
        on_progress(SyncProgress {
            phase: SyncPhase::FineAligning,
            completed: 0,
            total: total_cands,
        });

        let cfg = &project.config;
        let fine_results: Result<Vec<Option<MatchEdge>>, SyncError> = candidates
            .par_iter()
            .map(|cand| {
                if cancel.load(Ordering::Relaxed) {
                    return Err(SyncError::Cancelled);
                }
                let edge = verify_pair_gcc(
                    &pcms,
                    cand.clip_a,
                    cand.clip_b,
                    cand.coarse_offset_seconds,
                    sr,
                    cfg,
                );
                let done = align_done.fetch_add(1, Ordering::Relaxed) + 1;
                on_progress(SyncProgress {
                    phase: SyncPhase::FineAligning,
                    completed: done,
                    total: total_cands,
                });
                Ok(edge)
            })
            .collect();

        let mut verified_edges: Vec<MatchEdge> = fine_results?.into_iter().flatten().collect();
        let fine_align_ms = t2.elapsed().as_millis();

        // Pass 1 Solve
        let t_solve1 = Instant::now();
        let mut solved = solve_global_timeline(
            &project.clips,
            &verified_edges,
            project.timeline_fps,
            &project.config,
        );
        let mut solve_ms = t_solve1.elapsed().as_millis();

        // Pass 2: Spectral-Flux Onset-Envelope Rescue for unmatched clips & small detached islands
        let t_rescue = Instant::now();
        let mut rescued_edges = 0usize;

        if !solved.islands.is_empty() && !cancel.load(Ordering::Relaxed) {
            // Select up to 2 longest anchor clips per island (typically master audio recorders)
            let mut island_anchors: Vec<(usize /*island_idx*/, Vec<usize> /*clip_indices*/)> =
                Vec::new();
            for (isl_idx, isl) in solved.islands.iter().enumerate() {
                let mut members: Vec<usize> = isl.clip_ids.iter().map(|c| c.0 as usize).collect();
                members.sort_by(|&a, &b| {
                    project.clips[b]
                        .media
                        .duration_seconds
                        .total_cmp(&project.clips[a].media.duration_seconds)
                });
                members.truncate(2);
                island_anchors.push((isl_idx, members));
            }

            // Rescue targets:
            // 1) All currently Unmatched clips
            // 2) Up to 2 longest clips from any small island (size <= 6) tested against larger islands
            let mut rescue_jobs: Vec<(usize /*ref_clip*/, usize /*query_clip*/)> = Vec::new();
            let mut existing_pairs: HashSet<(usize, usize)> = verified_edges
                .iter()
                .map(|e| (e.a.min(e.b), e.a.max(e.b)))
                .collect();

            // Unmatched clips vs anchors of all islands
            for p in &solved.placements {
                if matches!(p.status, SyncStatus::Unmatched) {
                    let q = p.clip_index;
                    for (_, anchors) in &island_anchors {
                        for &anchor in anchors {
                            if project.clips[anchor].track_id == project.clips[q].track_id {
                                continue;
                            }
                            let key = (anchor.min(q), anchor.max(q));
                            if existing_pairs.insert(key) {
                                rescue_jobs.push((anchor, q));
                            }
                        }
                    }
                }
            }

            // Small detached islands vs anchors of larger islands
            for (small_idx, small_isl) in solved.islands.iter().enumerate() {
                if small_isl.clip_ids.len() > 6 {
                    continue;
                }
                let small_reps = &island_anchors[small_idx].1;
                for (other_idx, other_isl) in solved.islands.iter().enumerate() {
                    if other_idx == small_idx || other_isl.clip_ids.len() < small_isl.clip_ids.len()
                    {
                        continue;
                    }
                    let other_anchors = &island_anchors[other_idx].1;
                    for &rep in small_reps {
                        for &anchor in other_anchors {
                            if project.clips[anchor].track_id == project.clips[rep].track_id {
                                continue;
                            }
                            let key = (anchor.min(rep), anchor.max(rep));
                            if existing_pairs.insert(key) {
                                rescue_jobs.push((anchor, rep));
                            }
                        }
                    }
                }
            }

            if !rescue_jobs.is_empty() {
                on_progress(SyncProgress {
                    phase: SyncPhase::Rescuing,
                    completed: 0,
                    total: rescue_jobs.len(),
                });

                let new_edges: Vec<MatchEdge> = rescue_jobs
                    .par_iter()
                    .filter_map(|&(ref_idx, q_idx)| {
                        if cancel.load(Ordering::Relaxed) {
                            return None;
                        }
                        let env_ref = &fingerprints[ref_idx].onset_envelope;
                        let env_q = &fingerprints[q_idx].onset_envelope;
                        let fr = fingerprints[ref_idx].frame_rate_hz();
                        let coarse_hits = find_envelope_offsets(env_ref, env_q, fr, 2);
                        for hit in coarse_hits {
                            // hit.coarse_offset_seconds = T_q - T_ref
                            if let Some(edge) = verify_pair_gcc(
                                &pcms,
                                ref_idx,
                                q_idx,
                                hit.coarse_offset_seconds,
                                sr,
                                cfg,
                            ) {
                                return Some(edge);
                            }
                        }
                        None
                    })
                    .collect();

                rescued_edges = new_edges.len();
                if !new_edges.is_empty() {
                    verified_edges.extend(new_edges);
                    let t_solve2 = Instant::now();
                    on_progress(SyncProgress {
                        phase: SyncPhase::Solving,
                        completed: 0,
                        total: 1,
                    });
                    solved = solve_global_timeline(
                        &project.clips,
                        &verified_edges,
                        project.timeline_fps,
                        &project.config,
                    );
                    solve_ms += t_solve2.elapsed().as_millis();
                }
            }
        }
        let rescue_ms = t_rescue.elapsed().as_millis();

        // Commit placements back onto project
        let mut synced_clips = 0usize;
        let mut locked_clips = 0usize;
        let mut unmatched_clips = 0usize;
        let mut drift_warnings = 0usize;

        for placement in solved.placements {
            let clip = &mut project.clips[placement.clip_index];
            clip.timeline_offset_seconds = placement.timeline_offset_seconds;
            clip.island_id = placement.island_id;
            clip.status = placement.status;
            clip.drift_warning = placement.drift_warning;

            if clip.drift_warning.is_some() {
                drift_warnings += 1;
            }
            match placement.status {
                SyncStatus::Synced { .. } => synced_clips += 1,
                SyncStatus::Locked => locked_clips += 1,
                SyncStatus::Unmatched | SyncStatus::Pending => unmatched_clips += 1,
            }
        }
        project.islands = solved.islands;

        let total_ms = total_start.elapsed().as_millis();

        on_progress(SyncProgress {
            phase: SyncPhase::Complete,
            completed: n,
            total: n,
        });

        Ok(SyncMetrics {
            ingest_ms,
            index_ms,
            fine_align_ms,
            rescue_ms,
            solve_ms,
            total_ms,
            cache_hits: cache_hits.load(Ordering::Relaxed),
            cache_misses: cache_misses.load(Ordering::Relaxed),
            candidate_pairs: total_cands,
            verified_edges: verified_edges.len(),
            rescued_edges,
            pruned_inconsistent_edges: solved.pruned_inconsistent_edges,
            rejected_overlap_edges: solved.rejected_overlap_edges,
            synced_clips,
            locked_clips,
            unmatched_clips,
            islands_found: project.islands.len(),
            drift_warnings,
        })
    }
}

fn verify_pair_gcc(
    pcms: &[Vec<f32>],
    a: usize,
    b: usize,
    coarse_offset_seconds: f64,
    sr: u32,
    cfg: &sync_model::SyncConfig,
) -> Option<MatchEdge> {
    let aligned = fine_align_pair(&pcms[a], &pcms[b], sr, coarse_offset_seconds, 0.75)?;
    if aligned.z_score < cfg.min_gcc_zscore || aligned.psr < cfg.min_gcc_psr {
        return None;
    }
    let drift = measure_clock_drift(
        &pcms[a],
        &pcms[b],
        sr,
        aligned.offset_seconds,
        cfg.min_drift_overlap_seconds,
        cfg.min_gcc_zscore * 1.05,
    );
    Some(MatchEdge {
        a,
        b,
        offset_seconds: aligned.offset_seconds,
        z_score: aligned.z_score,
        psr: aligned.psr,
        drift,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decoder::WavMediaDecoder;
    use std::f32::consts::PI;
    use sync_cache::compute_file_content_hash;
    use sync_model::{FrameRate, TrackKind};

    fn write_test_wav(path: &std::path::Path, sr: u32, samples: &[f32]) {
        let spec = hound::WavSpec {
            channels: 1,
            sample_rate: sr,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        let mut w = hound::WavWriter::create(path, spec).unwrap();
        for &s in samples {
            let clamped = (s.clamp(-1.0, 1.0) * 32767.0) as i16;
            w.write_sample(clamped).unwrap();
        }
        w.finalize().unwrap();
    }

    #[test]
    fn end_to_end_wav_sync_and_cache_hit() {
        let tmp = std::env::temp_dir().join(format!("resolve_sync_e2e_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let sr = 48_000u32;
        let total_sec = 20.0f32;
        let n = (sr as f32 * total_sec) as usize;

        let mut seed = 777u64;
        let master: Vec<f32> = (0..n)
            .map(|i| {
                let t = i as f32 / sr as f32;
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                let white = ((seed >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0;
                let env = (0.5 + 0.5 * (2.0 * PI * 3.1 * t).sin()).powf(2.0);
                let tone =
                    0.4 * (2.0 * PI * (600.0 + 350.0 * (2.0 * PI * 0.8 * t).sin()) * t).sin();
                (0.45 * white * env + 0.35 * tone).clamp(-0.95, 0.95)
            })
            .collect();

        let path_a = tmp.join("rec.wav");
        let path_b = tmp.join("cam_a.wav");
        write_test_wav(&path_a, sr, &master[0..(18 * sr as usize)]);
        let start_b = (2.750 * sr as f64) as usize;
        write_test_wav(&path_b, sr, &master[start_b..start_b + (14 * sr as usize)]);

        let decoder = WavMediaDecoder;
        let cache = DiskCache::open(tmp.join("cache")).unwrap();
        let engine = SyncEngine::new(Some(cache));

        let mut project = Project::new("E2E WAV", FrameRate::Fps23_976);
        let t_rec = project.add_track("Zoom", TrackKind::ExternalAudio);
        let t_cam = project.add_track("Cam A", TrackKind::Camera);

        let m_a = decoder.probe(&path_a).unwrap();
        let m_b = decoder.probe(&path_b).unwrap();
        project.add_clip(
            t_rec,
            "rec.wav",
            m_a,
            compute_file_content_hash(&path_a).unwrap(),
        );
        project.add_clip(
            t_cam,
            "cam_a.wav",
            m_b,
            compute_file_content_hash(&path_b).unwrap(),
        );

        let cancel = AtomicBool::new(false);
        let metrics1 = engine
            .sync_project(&mut project, &decoder, &cancel, |_| {})
            .unwrap();
        assert_eq!(metrics1.cache_misses, 2);
        assert_eq!(metrics1.synced_clips, 2);

        let offset =
            project.clips[1].timeline_offset_seconds - project.clips[0].timeline_offset_seconds;
        let err_ms = (offset - 2.750).abs() * 1000.0;
        assert!(err_ms < 1.0, "expected < 1 ms error, got {err_ms:.3} ms");

        let metrics2 = engine
            .sync_project(&mut project, &decoder, &cancel, |_| {})
            .unwrap();
        assert_eq!(metrics2.cache_hits, 2);
        assert_eq!(metrics2.cache_misses, 0);

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
