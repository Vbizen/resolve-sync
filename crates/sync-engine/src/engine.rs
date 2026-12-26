use crate::decoder::{DecodeError, MediaDecoder};
use rayon::prelude::*;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use sync_cache::{CacheError, DiskCache, WaveformMipmaps};
use sync_dsp::{
    align_multiband_envelope, extract_fingerprint, find_envelope_offsets,
    fine_align_pair_with_options, measure_clock_drift, ClipFingerprint, FingerprintIndex,
    PrecomputedEnvelope,
};
use sync_model::{Project, SyncMode, SyncStatus, TimecodeSyncPolicy};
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

        // Stage 0 & 1A: Deduplicate source files so trimmed subclips referencing the same
        // media file are decoded & fingerprinted once, then run parallel decode/cache load.
        let t0 = Instant::now();
        on_progress(SyncProgress {
            phase: SyncPhase::Ingesting,
            completed: 0,
            total: n,
        });

        struct UniqueSource {
            content_hash: String,
            path: PathBuf,
            clip_count: usize,
        }
        let mut unique_sources: Vec<UniqueSource> = Vec::new();
        let mut hash_to_unique: HashMap<String, usize> = HashMap::new();
        let mut clip_to_unique: Vec<usize> = Vec::with_capacity(n);

        for clip in &project.clips {
            if let Some(&u_idx) = hash_to_unique.get(&clip.content_hash) {
                unique_sources[u_idx].clip_count += 1;
                clip_to_unique.push(u_idx);
            } else {
                let u_idx = unique_sources.len();
                hash_to_unique.insert(clip.content_hash.clone(), u_idx);
                unique_sources.push(UniqueSource {
                    content_hash: clip.content_hash.clone(),
                    path: clip.media.path.clone(),
                    clip_count: 1,
                });
                clip_to_unique.push(u_idx);
            }
        }

        let first_decode_err: Mutex<Option<DecodeError>> = Mutex::new(None);
        let decoded_audio_count = AtomicUsize::new(0);

        let unique_ingested: Result<Vec<(Arc<Vec<f32>>, ClipFingerprint, Option<f64>)>, SyncError> =
            unique_sources
                .par_iter()
                .map(|src| {
                    if cancel.load(Ordering::Relaxed) {
                        return Err(SyncError::Cancelled);
                    }

                    if let Some(cache) = &self.cache {
                        if let (Ok(Some(pcm)), Ok(Some(fp_bytes))) = (
                            cache.get_pcm(&src.content_hash, sr),
                            cache.get_fingerprint_blob(&src.content_hash, sr),
                        ) {
                            if let Some(fp) = ClipFingerprint::from_bytes(&fp_bytes) {
                                cache_hits.fetch_add(src.clip_count, Ordering::Relaxed);
                                if !pcm.is_empty() {
                                    decoded_audio_count.fetch_add(1, Ordering::Relaxed);
                                }
                                let done =
                                    ingest_done.fetch_add(src.clip_count, Ordering::Relaxed)
                                        + src.clip_count;
                                on_progress(SyncProgress {
                                    phase: SyncPhase::Ingesting,
                                    completed: done,
                                    total: n,
                                });
                                return Ok((Arc::new(pcm), fp, None));
                            }
                        }
                    }

                    cache_misses.fetch_add(1, Ordering::Relaxed);
                    if src.clip_count > 1 {
                        cache_hits.fetch_add(src.clip_count - 1, Ordering::Relaxed);
                    }

                    let (pcm, detected_ltc) = match decoder.decode_mono_pcm_with_ltc(&src.path, sr) {
                        Ok(res) => res,
                        Err(err) => {
                            // Keep going if a single clip has no audio track (e.g. drone, still,
                            // graphic, or offline B-roll); it will safely land as Unmatched
                            // (or snap via TC/LTC if timecode-jammed).
                            let mut slot = first_decode_err.lock().unwrap();
                            if slot.is_none() {
                                *slot = Some(err);
                            }
                            let done = ingest_done.fetch_add(src.clip_count, Ordering::Relaxed)
                                + src.clip_count;
                            on_progress(SyncProgress {
                                phase: SyncPhase::Ingesting,
                                completed: done,
                                total: n,
                            });
                            return Ok((Arc::new(Vec::new()), ClipFingerprint::empty(sr), None));
                        }
                    };

                    if !pcm.is_empty() {
                        decoded_audio_count.fetch_add(1, Ordering::Relaxed);
                    }
                    let fp = extract_fingerprint(&pcm, sr);

                    if let Some(cache) = &self.cache {
                        if !pcm.is_empty() {
                            let mipmaps = WaveformMipmaps::build(sr, &pcm);
                            let _ = cache.put_pcm(&src.content_hash, sr, &pcm);
                            let _ = cache.put_mipmaps(&src.content_hash, &mipmaps);
                            let _ =
                                cache.put_fingerprint_blob(&src.content_hash, sr, &fp.to_bytes());
                        }
                    }

                    let done =
                        ingest_done.fetch_add(src.clip_count, Ordering::Relaxed) + src.clip_count;
                    on_progress(SyncProgress {
                        phase: SyncPhase::Ingesting,
                        completed: done,
                        total: n,
                    });
                    Ok((Arc::new(pcm), fp, detected_ltc))
                })
                .collect();

        let unique_ingested = unique_ingested?;
        let ingest_ms = t0.elapsed().as_millis();

        if cancel.load(Ordering::Relaxed) {
            return Err(SyncError::Cancelled);
        }

        let mut pcms: Vec<Arc<Vec<f32>>> = Vec::with_capacity(n);
        let mut fingerprints: Vec<ClipFingerprint> = Vec::with_capacity(n);
        for (clip_idx, &u_idx) in clip_to_unique.iter().enumerate() {
            pcms.push(Arc::clone(&unique_ingested[u_idx].0));
            fingerprints.push(unique_ingested[u_idx].1.clone());
            // Non-destructively attach detected Audio LTC without ever modifying `start_timecode`!
            if project.clips[clip_idx].media.audio_ltc_seconds.is_none() {
                if let Some(ltc_sec) = unique_ingested[u_idx].2 {
                    project.clips[clip_idx].media.audio_ltc_seconds = Some(ltc_sec);
                }
            }
        }
        drop(unique_ingested);

        // If every single clip failed to decode audio AND we have no TC/LTC fallback available,
        // surface the underlying decode error clearly.
        let has_any_sync_tc = project.config.timecode_sync_policy != TimecodeSyncPolicy::Off
            && project
                .clips
                .iter()
                .filter(|c| effective_sync_tc(c).is_some())
                .count()
                >= 2;
        if decoded_audio_count.load(Ordering::Relaxed) == 0 && !has_any_sync_tc {
            if let Some(err) = first_decode_err.into_inner().unwrap() {
                return Err(SyncError::Decode(err));
            }
        }

        // Stage 1B: Build inverted landmark index with per-clip hum suppression & stop-hash cap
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
        let candidates = index.find_candidates_cancellable(
            &fingerprints,
            &track_ids,
            project.config.min_landmark_votes,
            project.config.max_candidates_per_clip,
            Some(cancel),
        );
        let index_ms = t1.elapsed().as_millis();

        if cancel.load(Ordering::Relaxed) {
            return Err(SyncError::Cancelled);
        }

        on_progress(SyncProgress {
            phase: SyncPhase::Indexing,
            completed: 1,
            total: 1,
        });

        // Stage 2: Parallel Band-Limited GCC-PHAT fine alignment (+ zero-phase fallback in DeepBadAudio) + clock drift check
        let t2 = Instant::now();
        let total_cands = candidates.len();
        let align_done = AtomicUsize::new(0);
        on_progress(SyncProgress {
            phase: SyncPhase::FineAligning,
            completed: 0,
            total: total_cands,
        });

        let cfg = &project.config;
        let is_deep = cfg.sync_mode == SyncMode::DeepBadAudio;
        let fine_results: Result<Vec<Option<MatchEdge>>, SyncError> = candidates
            .par_iter()
            .map(|cand| {
                if cancel.load(Ordering::Relaxed) {
                    return Err(SyncError::Cancelled);
                }
                let mut edge = verify_pair_gcc(
                    &pcms,
                    cand.clip_a,
                    cand.clip_b,
                    cand.coarse_offset_seconds,
                    sr,
                    cfg,
                    is_deep,
                );
                if edge.is_none() && is_deep {
                    edge = verify_pair_multiband(
                        &pcms,
                        cand.clip_a,
                        cand.clip_b,
                        cand.coarse_offset_seconds,
                        sr,
                        cfg,
                    );
                }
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

        // Hybrid Timecode / Audio LTC edge injection (Pass 1)
        let tc_edges_p1 = build_timecode_sync_edges(
            &project.clips,
            &verified_edges,
            project.config.timecode_sync_policy,
        );
        if !tc_edges_p1.is_empty() {
            verified_edges.extend(tc_edges_p1);
        }

        // Pass 1 Solve
        let t_solve1 = Instant::now();
        let mut solved = solve_global_timeline(
            &project.clips,
            &verified_edges,
            project.timeline_fps,
            &project.config,
        );
        let mut solve_ms = t_solve1.elapsed().as_millis();

        // Pass 2: Spectral-Flux Onset-Envelope + Soft-AGC Rescue (+ 4-Band Zero-Phase in DeepBadAudio)
        // for unmatched clips, small detached islands, and zero-island bad-audio shoots.
        let t_rescue = Instant::now();
        let mut rescued_edges = 0usize;

        let allow_bootstrap_rescue = solved.islands.is_empty()
            && project.clips.len() >= 2
            && (is_deep || project.clips.len() <= 64);

        if (!solved.islands.is_empty() || allow_bootstrap_rescue)
            && !cancel.load(Ordering::Relaxed)
        {
            let mut rescue_jobs: Vec<(usize /*ref_clip*/, usize /*query_clip*/)> = Vec::new();
            let mut existing_pairs: HashSet<(usize, usize)> = verified_edges
                .iter()
                .map(|e| (e.a.min(e.b), e.a.max(e.b)))
                .collect();

            if !solved.islands.is_empty() {
                // Select up to 2 longest non-silent anchor clips per island (prioritize largest islands)
                let mut island_order: Vec<usize> = (0..solved.islands.len()).collect();
                island_order.sort_by(|&a, &b| {
                    solved.islands[b]
                        .clip_ids
                        .len()
                        .cmp(&solved.islands[a].clip_ids.len())
                });
                island_order.truncate(if is_deep { 12 } else { 8 });

                let mut island_anchors: Vec<(usize /*island_idx*/, Vec<usize> /*clip_indices*/)> =
                    Vec::new();
                for isl_idx in island_order {
                    let isl = &solved.islands[isl_idx];
                    let mut members: Vec<usize> = isl
                        .clip_ids
                        .iter()
                        .map(|c| c.0 as usize)
                        .filter(|&i| !fingerprints[i].onset_envelope.is_empty())
                        .collect();
                    members.sort_by(|&a, &b| {
                        project.clips[b]
                            .media
                            .duration_seconds
                            .total_cmp(&project.clips[a].media.duration_seconds)
                    });
                    members.truncate(if is_deep { 3 } else { 2 });
                    if !members.is_empty() {
                        island_anchors.push((isl_idx, members));
                    }
                }

                // 1) All currently Unmatched clips (that actually have decoded audio) vs top island anchors
                for p in &solved.placements {
                    if matches!(p.status, SyncStatus::Unmatched) {
                        let q = p.clip_index;
                        if fingerprints[q].onset_envelope.is_empty() {
                            continue;
                        }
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

                // 2) Small detached islands vs anchors of larger islands
                for (small_idx, small_isl) in solved.islands.iter().enumerate() {
                    if small_isl.clip_ids.len() > 6 {
                        continue;
                    }
                    let mut small_reps: Vec<usize> = small_isl
                        .clip_ids
                        .iter()
                        .map(|c| c.0 as usize)
                        .filter(|&i| !fingerprints[i].onset_envelope.is_empty())
                        .collect();
                    small_reps.sort_by(|&a, &b| {
                        project.clips[b]
                            .media
                            .duration_seconds
                            .total_cmp(&project.clips[a].media.duration_seconds)
                    });
                    small_reps.truncate(2);

                    for &(other_idx, ref other_anchors) in &island_anchors {
                        if other_idx == small_idx
                            || solved.islands[other_idx].clip_ids.len() < small_isl.clip_ids.len()
                        {
                            continue;
                        }
                        for &rep in &small_reps {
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
            } else {
                // Zero-island bootstrap rescue: when heavy reverb or bad scratch audio prevented
                // Stage 1 landmarks from forming any islands, pick the longest clips on each track
                // as provisional anchors and pair all cross-track audio clips against them.
                let mut by_track: HashMap<u32, Vec<usize>> = HashMap::new();
                for (i, clip) in project.clips.iter().enumerate() {
                    if !fingerprints[i].onset_envelope.is_empty() {
                        by_track.entry(clip.track_id.0).or_default().push(i);
                    }
                }
                let mut provisional_anchors: Vec<usize> = Vec::new();
                let mut track_keys: Vec<u32> = by_track.keys().copied().collect();
                track_keys.sort_unstable();
                for tid in track_keys.into_iter().take(16) {
                    if let Some(indices) = by_track.get_mut(&tid) {
                        indices.sort_by(|&a, &b| {
                            project.clips[b]
                                .media
                                .duration_seconds
                                .total_cmp(&project.clips[a].media.duration_seconds)
                        });
                        provisional_anchors.extend(indices.iter().take(2).copied());
                    }
                }
                for &anchor in &provisional_anchors {
                    for q in 0..project.clips.len() {
                        if fingerprints[q].onset_envelope.is_empty()
                            || project.clips[anchor].track_id == project.clips[q].track_id
                        {
                            continue;
                        }
                        let key = (anchor.min(q), anchor.max(q));
                        if existing_pairs.insert(key) {
                            rescue_jobs.push((anchor, q));
                        }
                    }
                }
            }

            if !rescue_jobs.is_empty() {
                let total_rescue = rescue_jobs.len();
                let rescue_done = AtomicUsize::new(0);
                on_progress(SyncProgress {
                    phase: SyncPhase::Rescuing,
                    completed: 0,
                    total: total_rescue,
                });

                // Precompute forward FFT once per (anchor, fft_len) bucket so long 1-hour
                // master recorders are not FFT'd over and over for every unmatched clip.
                let mut needed_anchor_ffts: HashSet<(usize, usize)> = HashSet::new();
                for &(ref_idx, q_idx) in &rescue_jobs {
                    let n_ref = fingerprints[ref_idx].onset_envelope.len();
                    let n_q = fingerprints[q_idx].onset_envelope.len();
                    if n_ref > 0 && n_q > 0 {
                        let fft_len = (n_ref + n_q).next_power_of_two();
                        needed_anchor_ffts.insert((ref_idx, fft_len));
                    }
                }
                let needed_vec: Vec<(usize, usize)> = needed_anchor_ffts.into_iter().collect();
                let precomputed_map: HashMap<(usize, usize), PrecomputedEnvelope> = needed_vec
                    .par_iter()
                    .filter_map(|&(ref_idx, fft_len)| {
                        if cancel.load(Ordering::Relaxed) {
                            return None;
                        }
                        PrecomputedEnvelope::new(&fingerprints[ref_idx].onset_envelope, fft_len)
                            .map(|pre| ((ref_idx, fft_len), pre))
                    })
                    .collect();

                let top_k = if is_deep { 5 } else { 2 };
                let clips_ref = &project.clips;
                let rescue_results: Result<Vec<Option<MatchEdge>>, SyncError> = rescue_jobs
                    .par_iter()
                    .map(|&(ref_idx, q_idx)| {
                        if cancel.load(Ordering::Relaxed) {
                            return Err(SyncError::Cancelled);
                        }
                        let env_ref = &fingerprints[ref_idx].onset_envelope;
                        let env_q = &fingerprints[q_idx].onset_envelope;
                        let fr = fingerprints[ref_idx].frame_rate_hz();
                        let fft_len = (env_ref.len() + env_q.len()).next_power_of_two();
                        let coarse_hits =
                            if let Some(pre) = precomputed_map.get(&(ref_idx, fft_len)) {
                                pre.find_offsets(env_q, fr, top_k)
                            } else {
                                find_envelope_offsets(env_ref, env_q, fr, top_k)
                            };

                        let ts_ref = clips_ref[ref_idx].media.creation_timestamp_unix;
                        let ts_q = clips_ref[q_idx].media.creation_timestamp_unix;

                        let mut best_edge: Option<(f64, MatchEdge)> = None;
                        for hit in coarse_hits {
                            // hit.coarse_offset_seconds = T_q - T_ref
                            let mut candidate_edge = verify_pair_gcc(
                                &pcms,
                                ref_idx,
                                q_idx,
                                hit.coarse_offset_seconds,
                                sr,
                                cfg,
                                true,
                            );
                            if candidate_edge.is_none() && is_deep {
                                candidate_edge = verify_pair_multiband(
                                    &pcms,
                                    ref_idx,
                                    q_idx,
                                    hit.coarse_offset_seconds,
                                    sr,
                                    cfg,
                                );
                            }

                            if let Some(edge) = candidate_edge {
                                let score =
                                    score_edge_with_timestamp(&edge, ts_ref, ts_q);
                                let replace = match best_edge {
                                    None => true,
                                    Some((prev_score, _)) => score > prev_score,
                                };
                                if replace {
                                    best_edge = Some((score, edge));
                                }
                                // Early exit if we already have an unmistakable GCC-PHAT lock
                                // AND there is no creation-timestamp tie to disambiguate.
                                if edge.z_score >= 22.0
                                    && edge.psr >= 2.4
                                    && (ts_ref.is_none() || ts_q.is_none())
                                {
                                    break;
                                }
                            }
                        }
                        let done = rescue_done.fetch_add(1, Ordering::Relaxed) + 1;
                        on_progress(SyncProgress {
                            phase: SyncPhase::Rescuing,
                            completed: done,
                            total: total_rescue,
                        });
                        Ok(best_edge.map(|(_, e)| e))
                    })
                    .collect();

                let new_edges: Vec<MatchEdge> = rescue_results?.into_iter().flatten().collect();

                rescued_edges = new_edges.len();
                if !new_edges.is_empty() {
                    verified_edges.extend(new_edges);
                    let tc_edges_p2 = build_timecode_sync_edges(
                        &project.clips,
                        &verified_edges,
                        project.config.timecode_sync_policy,
                    );
                    if !tc_edges_p2.is_empty() {
                        verified_edges.extend(tc_edges_p2);
                    }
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

/// Returns `(tc_start_seconds, is_audio_ltc)` for timecode-assisted sync.
/// Always prefers non-destructive `audio_ltc_seconds` over embedded SMPTE `start_timecode`
/// without ever mutating the original camera `start_timecode` used for NLE conform.
fn effective_sync_tc(clip: &sync_model::Clip) -> Option<(f64, bool)> {
    if let Some(ltc) = clip.media.audio_ltc_seconds {
        if ltc.is_finite() && ltc >= 0.0 {
            return Some((ltc, true));
        }
    }
    if let Some(tc) = clip.media.start_timecode {
        let secs = tc.to_seconds();
        if secs.is_finite() && secs > 0.01 {
            return Some((secs, false));
        }
    }
    None
}

/// Build safe hybrid Timecode / Audio LTC edges across distinct tracks.
///
/// - `TimecodeSyncPolicy::Off`: never adds TC/LTC edges (pure audio sync).
/// - `TimecodeSyncPolicy::ForceTcLtc`: injects all overlapping (`>= 1.0s`) cross-track TC/LTC
///   edges not already covered by an audio-verified edge.
/// - `TimecodeSyncPolicy::Auto` (Default):
///   1. Always trusts intentional **Audio LTC** overlaps (`audio_ltc_seconds` on both clips, or
///      Audio LTC paired with embedded SMPTE TC when no audio edge contradicts it).
///   2. Only trusts **embedded SMPTE TC** when audio-verified edges across tracks independently
///      confirm the shoot is TC-jammed (`agreed >= 1 && agreed >= disagreed` within `0.15s`),
///      guaranteeing 0% false TC snaps on non-TC shoots with default `01:00:00:00` or drifted clocks.
fn build_timecode_sync_edges(
    clips: &[sync_model::Clip],
    existing_edges: &[MatchEdge],
    policy: TimecodeSyncPolicy,
) -> Vec<MatchEdge> {
    if policy == TimecodeSyncPolicy::Off || clips.len() < 2 {
        return Vec::new();
    }

    let tcs: Vec<Option<(f64, bool)>> = clips.iter().map(effective_sync_tc).collect();
    let mut existing_pairs: HashSet<(usize, usize)> = HashSet::with_capacity(existing_edges.len());
    let mut embedded_tc_agreed = 0usize;
    let mut embedded_tc_disagreed = 0usize;

    for e in existing_edges {
        existing_pairs.insert((e.a.min(e.b), e.a.max(e.b)));
        if let (Some((tc_a, _)), Some((tc_b, _))) = (tcs[e.a], tcs[e.b]) {
            let expected = tc_b - tc_a;
            let err = (e.offset_seconds - expected).abs();
            if err <= 0.15 {
                embedded_tc_agreed += 1;
            } else if err > 0.25 {
                embedded_tc_disagreed += 1;
            }
        }
    }

    let trust_embedded_tc = match policy {
        TimecodeSyncPolicy::Off => false,
        TimecodeSyncPolicy::ForceTcLtc => true,
        TimecodeSyncPolicy::Auto => {
            embedded_tc_agreed >= 1 && embedded_tc_agreed >= embedded_tc_disagreed
        }
    };

    let mut out = Vec::new();
    for a in 0..clips.len() {
        let Some((tc_a, ltc_a)) = tcs[a] else {
            continue;
        };
        let dur_a = clips[a].media.duration_seconds.max(0.0);
        let end_a = tc_a + dur_a;

        for b in (a + 1)..clips.len() {
            if clips[a].track_id == clips[b].track_id {
                continue;
            }
            if existing_pairs.contains(&(a, b)) {
                continue;
            }
            let Some((tc_b, ltc_b)) = tcs[b] else {
                continue;
            };
            let allowed = match policy {
                TimecodeSyncPolicy::Off => false,
                TimecodeSyncPolicy::ForceTcLtc => true,
                TimecodeSyncPolicy::Auto => {
                    if ltc_a && ltc_b {
                        true
                    } else if ltc_a || ltc_b {
                        // One clip has intentional Audio LTC and the other has embedded TC
                        // (e.g., Tentacle Audio LTC on A7S3 + Tentacle-jammed Zoom/FX6).
                        embedded_tc_disagreed == 0 || embedded_tc_agreed >= embedded_tc_disagreed
                    } else {
                        trust_embedded_tc
                    }
                }
            };
            if !allowed {
                continue;
            }

            let dur_b = clips[b].media.duration_seconds.max(0.0);
            let end_b = tc_b + dur_b;
            let overlap = end_a.min(end_b) - tc_a.max(tc_b);
            if overlap < 1.0 {
                continue;
            }

            // MatchEdge convention: T_b - T_a = offset_seconds
            let offset_seconds = tc_b - tc_a;
            out.push(MatchEdge {
                a,
                b,
                offset_seconds,
                z_score: 28.0,
                psr: 3.0,
                drift: None,
            });
        }
    }
    out
}

/// Score a candidate verified edge, applying a chronological creation-timestamp tie-breaker
/// when both clips carry valid wall-clock timestamps (helps disambiguate repeating DJ beats
/// or chorus loops without ever hard-rejecting cameras with drifted/unset clocks).
fn score_edge_with_timestamp(
    edge: &MatchEdge,
    ts_a: Option<i64>,
    ts_b: Option<i64>,
) -> f64 {
    let base = (edge.z_score as f64) * (edge.psr as f64).clamp(1.0, 4.0);
    if let (Some(ta), Some(tb)) = (ts_a, ts_b) {
        let expected_offset = (tb - ta) as f64;
        let err = (edge.offset_seconds - expected_offset).abs();
        // Smooth proximity boost up to +35% for matching wall-clock timestamps:
        // favors the closer timestamp on repeating loops/choruses while never hard-rejecting
        // cameras whose clocks are drifted or in a different timezone.
        let bonus = 0.35 / (1.0 + err / 15.0);
        return base * (1.0 + bonus);
    }
    base
}

fn verify_pair_gcc(
    pcms: &[Arc<Vec<f32>>],
    a: usize,
    b: usize,
    coarse_offset_seconds: f64,
    sr: u32,
    cfg: &sync_model::SyncConfig,
    use_agc_fallback: bool,
) -> Option<MatchEdge> {
    if pcms[a].is_empty() || pcms[b].is_empty() {
        return None;
    }
    let (search_radius, max_windows) = match cfg.sync_mode {
        SyncMode::Normal => (0.75, 3),
        SyncMode::DeepBadAudio => (1.25, 5),
    };
    let aligned = fine_align_pair_with_options(
        &pcms[a],
        &pcms[b],
        sr,
        coarse_offset_seconds,
        search_radius,
        max_windows,
        use_agc_fallback,
    )?;
    let min_z = cfg.effective_min_zscore();
    let min_psr = cfg.effective_min_psr();
    if aligned.z_score < min_z || aligned.psr < min_psr {
        return None;
    }
    let drift = measure_clock_drift(
        &pcms[a],
        &pcms[b],
        sr,
        aligned.offset_seconds,
        cfg.min_drift_overlap_seconds,
        min_z * 1.05,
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

/// Zero-phase 4-band energy envelope fallback for severe room reverb, distant camera scratch mics,
/// or phase-scrambled wireless feeds where phase-based GCC-PHAT misses.
///
/// Invoked only in `SyncMode::DeepBadAudio` so `Normal` mode maintains 0% false positives on
/// unrelated B-roll. Caps reported Z-score below `13.0` so the solver always classifies zero-phase
/// rescued clips as `SyncConfidence::Low` (amber spot-check indicator) and lets any high-confidence
/// GCC-PHAT lock win precedence in the global graph.
fn verify_pair_multiband(
    pcms: &[Arc<Vec<f32>>],
    a: usize,
    b: usize,
    coarse_offset_seconds: f64,
    sr: u32,
    cfg: &sync_model::SyncConfig,
) -> Option<MatchEdge> {
    if pcms[a].is_empty() || pcms[b].is_empty() {
        return None;
    }
    let mb = align_multiband_envelope(&pcms[a], &pcms[b], sr, coarse_offset_seconds, 1.5)?;
    if mb.z_score < 6.8 || mb.psr < 1.45 {
        return None;
    }
    let solver_min_z = cfg.effective_min_zscore();
    let solver_min_psr = cfg.effective_min_psr();
    Some(MatchEdge {
        a,
        b,
        offset_seconds: mb.offset_seconds,
        z_score: mb.z_score.clamp(solver_min_z + 0.15, 12.2),
        psr: mb.psr.max(solver_min_psr + 0.02),
        drift: None,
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

    #[test]
    fn tolerates_audioless_clips_and_deduplicates_shared_sources() {
        let tmp =
            std::env::temp_dir().join(format!("resolve_sync_audioless_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let sr = 48_000u32;
        let n = (sr as f32 * 16.0) as usize;
        let mut seed = 1337u64;
        let master: Vec<f32> = (0..n)
            .map(|i| {
                let t = i as f32 / sr as f32;
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                let white = ((seed >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0;
                let env = (0.5 + 0.5 * (2.0 * PI * 2.7 * t).sin()).powf(2.0);
                let tone = 0.4 * (2.0 * PI * (550.0 + 300.0 * (2.0 * PI * 0.9 * t).sin()) * t).sin();
                (0.45 * white * env + 0.35 * tone).clamp(-0.95, 0.95)
            })
            .collect();

        let path_rec = tmp.join("zoom.wav");
        let path_cam = tmp.join("cam_a.wav");
        let path_drone = tmp.join("drone_no_audio.mov");
        write_test_wav(&path_rec, sr, &master[0..(14 * sr as usize)]);
        write_test_wav(&path_cam, sr, &master[(1.5 * sr as f64) as usize..(13 * sr as usize)]);
        std::fs::write(&path_drone, b"not a wav file").unwrap();

        let decoder = WavMediaDecoder;
        let engine = SyncEngine::new(None);
        let mut project = Project::new("Mixed Shoot", FrameRate::Fps23_976);
        let t_rec = project.add_track("Zoom", TrackKind::ExternalAudio);
        let t_cam_a = project.add_track("Cam A", TrackKind::Camera);
        let t_cam_b = project.add_track("Cam A Dup", TrackKind::Camera);
        let t_drone = project.add_track("Drone", TrackKind::Camera);

        let m_rec = decoder.probe(&path_rec).unwrap();
        let m_cam = decoder.probe(&path_cam).unwrap();
        let h_rec = compute_file_content_hash(&path_rec).unwrap();
        let h_cam = compute_file_content_hash(&path_cam).unwrap();
        let h_drone = compute_file_content_hash(&path_drone).unwrap();

        project.add_clip(t_rec, "zoom.wav", m_rec, h_rec);
        project.add_clip(t_cam_a, "cam_a.wav", m_cam.clone(), h_cam.clone());
        // Duplicate reference to the same source file (e.g. cut subclip in Resolve XML)
        project.add_clip(t_cam_b, "cam_a_dup.wav", m_cam, h_cam);
        // Unreadable / audio-less drone clip
        project.add_clip(
            t_drone,
            "drone_no_audio.mov",
            sync_model::MediaMetadata {
                path: path_drone,
                file_size: 14,
                sample_rate: 48_000,
                channels: 0,
                duration_seconds: 10.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
            },
            h_drone,
        );

        let cancel = AtomicBool::new(false);
        let metrics = engine
            .sync_project(&mut project, &decoder, &cancel, |_| {})
            .unwrap();

        // 3 unique sources (zoom, cam_a, drone) -> 3 misses, 1 in-memory dedup hit for cam_a_dup
        assert_eq!(metrics.cache_misses, 3);
        assert_eq!(metrics.cache_hits, 1);
        assert_eq!(metrics.synced_clips, 3);
        assert_eq!(metrics.unmatched_clips, 1);
        assert_eq!(project.clips[3].status, SyncStatus::Unmatched);

        let offset =
            project.clips[1].timeline_offset_seconds - project.clips[0].timeline_offset_seconds;
        let err_ms = (offset - 1.500).abs() * 1000.0;
        assert!(err_ms < 1.0, "expected < 1 ms error, got {err_ms:.3} ms");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn hybrid_audio_ltc_syncs_silently_without_mutating_camera_conform_timecode() {
        let mut decoder = crate::decoder::InMemoryDecoder::new();
        let sr = 8_000u32;
        let silent = vec![0.0f32; sr as usize * 12];

        let mut project = Project::new("LTC Hybrid", FrameRate::Fps23_976);
        let t_rec = project.add_track("Zoom F3", TrackKind::ExternalAudio);
        let t_cam = project.add_track("Sony A7S3", TrackKind::Camera);

        let rec_tc = sync_model::RationalTime::new(14 * 3600 + 10 * 60, 1);
        let cam_orig_tc = sync_model::RationalTime::new(3600, 1);

        let p_rec = PathBuf::from("/virtual/zoom_f3.wav");
        let p_cam = PathBuf::from("/virtual/a7s3_ltc.mp4");

        let m_rec = sync_model::MediaMetadata {
            path: p_rec.clone(),
            file_size: 1000,
            sample_rate: sr,
            channels: 2,
            duration_seconds: 12.0,
            frame_rate: None,
            start_timecode: Some(rec_tc),
            creation_timestamp_unix: None,
            audio_ltc_seconds: Some(14.0 * 3600.0 + 10.0 * 60.0),
            is_vfr: false,
        };
        let m_cam = sync_model::MediaMetadata {
            path: p_cam.clone(),
            file_size: 1000,
            sample_rate: sr,
            channels: 2,
            duration_seconds: 12.0,
            frame_rate: Some(FrameRate::Fps23_976),
            start_timecode: Some(cam_orig_tc),
            creation_timestamp_unix: None,
            // Tentacle Audio LTC starts 3.5 seconds after Zoom F3
            audio_ltc_seconds: Some(14.0 * 3600.0 + 10.0 * 60.0 + 3.5),
            is_vfr: false,
        };

        decoder.insert(p_rec, m_rec.clone(), silent.clone());
        decoder.insert(p_cam, m_cam.clone(), silent);

        project.add_clip(t_rec, "zoom_f3.wav", m_rec, "h_rec".to_string());
        project.add_clip(t_cam, "a7s3_ltc.mp4", m_cam, "h_cam".to_string());

        let engine = SyncEngine::new(None);
        let cancel = AtomicBool::new(false);
        let metrics = engine
            .sync_project(&mut project, &decoder, &cancel, |_| {})
            .unwrap();

        assert_eq!(metrics.synced_clips, 2);
        let delta =
            project.clips[1].timeline_offset_seconds - project.clips[0].timeline_offset_seconds;
        assert!(
            (delta - 3.5).abs() < 0.05,
            "expected +3.5s LTC alignment, got {delta}"
        );
        // Critical: original Sony camera start_timecode MUST stay 01:00:00:00 (3600s) for Media Pool relink!
        assert_eq!(project.clips[1].media.start_timecode, Some(cam_orig_tc));
    }

    #[test]
    fn auto_tc_mode_ignores_fake_default_camera_clocks_without_audio_confirmation() {
        let mut decoder = crate::decoder::InMemoryDecoder::new();
        let sr = 8_000u32;
        let silent = vec![0.0f32; sr as usize * 10];

        let mut project = Project::new("Non-TC Shoot", FrameRate::Fps23_976);
        let t_a = project.add_track("Cam A", TrackKind::Camera);
        let t_b = project.add_track("Cam B", TrackKind::Camera);

        let default_tc = sync_model::RationalTime::new(3600, 1);
        let p_a = PathBuf::from("/virtual/cam_a.mp4");
        let p_b = PathBuf::from("/virtual/cam_b.mp4");
        let m_a = sync_model::MediaMetadata {
            path: p_a.clone(),
            file_size: 100,
            sample_rate: sr,
            channels: 2,
            duration_seconds: 10.0,
            frame_rate: Some(FrameRate::Fps23_976),
            start_timecode: Some(default_tc),
            creation_timestamp_unix: None,
            audio_ltc_seconds: None,
            is_vfr: false,
        };
        let m_b = sync_model::MediaMetadata {
            path: p_b.clone(),
            file_size: 100,
            sample_rate: sr,
            channels: 2,
            duration_seconds: 10.0,
            frame_rate: Some(FrameRate::Fps23_976),
            start_timecode: Some(default_tc),
            creation_timestamp_unix: None,
            audio_ltc_seconds: None,
            is_vfr: false,
        };

        decoder.insert(p_a, m_a.clone(), silent.clone());
        decoder.insert(p_b, m_b.clone(), silent);
        project.add_clip(t_a, "cam_a.mp4", m_a, "ha".to_string());
        project.add_clip(t_b, "cam_b.mp4", m_b, "hb".to_string());

        let engine = SyncEngine::new(None);
        let cancel = AtomicBool::new(false);
        let metrics = engine
            .sync_project(&mut project, &decoder, &cancel, |_| {})
            .unwrap();
        // Auto mode MUST NOT falsely snap unrelated clips that merely share default 01:00:00:00 TC!
        assert_eq!(metrics.synced_clips, 0);
        assert_eq!(metrics.unmatched_clips, 2);
    }
}
