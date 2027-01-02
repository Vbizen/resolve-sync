use crate::decoder::{conform_drifted_wav, DecodeError, MediaDecoder};
use rayon::prelude::*;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use sync_cache::{CacheError, DiskCache, WaveformMipmaps};
use sync_dsp::{
    align_multiband_envelope, extract_coarse_multiband_envelope, extract_fingerprint,
    find_envelope_offsets, find_multiband_offsets, find_quietest_split_time,
    fine_align_pair_with_options, measure_clock_drift, ClipFingerprint, CoarseMultiBandEnvelope,
    FingerprintIndex, PrecomputedEnvelope,
};
use sync_model::{
    ClipOrderPolicy, DriftExportMode, ExportCleanupOptions, Project, SyncConfidence, SyncMode,
    SyncStatus, TimecodeSyncPolicy,
};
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
            known_zero_audio: bool,
        }
        let mut unique_sources: Vec<UniqueSource> = Vec::new();
        let mut hash_to_unique: HashMap<String, usize> = HashMap::new();
        let mut clip_to_unique: Vec<usize> = Vec::with_capacity(n);

        for clip in &project.clips {
            let clip_zero_audio = clip.media.channels == 0
                && clip.media.file_size > 0
                && clip.media.duration_seconds > 0.0;
            if let Some(&u_idx) = hash_to_unique.get(&clip.content_hash) {
                unique_sources[u_idx].clip_count += 1;
                unique_sources[u_idx].known_zero_audio &= clip_zero_audio;
                clip_to_unique.push(u_idx);
            } else {
                let u_idx = unique_sources.len();
                hash_to_unique.insert(clip.content_hash.clone(), u_idx);
                unique_sources.push(UniqueSource {
                    content_hash: clip.content_hash.clone(),
                    path: clip.media.path.clone(),
                    clip_count: 1,
                    known_zero_audio: clip_zero_audio,
                });
                clip_to_unique.push(u_idx);
            }
        }

        let first_decode_err: Mutex<Option<DecodeError>> = Mutex::new(None);
        let decoded_audio_count = AtomicUsize::new(0);

        struct IngestedSource {
            pcm: Arc<Vec<f32>>,
            fp: ClipFingerprint,
            detected_ltc: Option<f64>,
            decode_issue: Option<String>,
        }

        let unique_ingested: Result<Vec<IngestedSource>, SyncError> = unique_sources
            .par_iter()
            .map(|src| {
                if cancel.load(Ordering::Relaxed) {
                    return Err(SyncError::Cancelled);
                }

                // Zero-CPU fast path for probed 0-channel clips (e.g. Sony S&Q silent HFR B-roll)
                if src.known_zero_audio {
                    let done = ingest_done.fetch_add(src.clip_count, Ordering::Relaxed)
                        + src.clip_count;
                    on_progress(SyncProgress {
                        phase: SyncPhase::Ingesting,
                        completed: done,
                        total: n,
                    });
                    return Ok(IngestedSource {
                        pcm: Arc::new(Vec::new()),
                        fp: ClipFingerprint::empty(sr),
                        detected_ltc: None,
                        decode_issue: Some("No audio track (silent / S&Q)".to_string()),
                    });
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
                            return Ok(IngestedSource {
                                pcm: Arc::new(pcm),
                                fp,
                                detected_ltc: None,
                                decode_issue: None,
                            });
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
                        let issue = match &err {
                            DecodeError::NotFound(_) => "Media offline (file not found)".to_string(),
                            DecodeError::Unsupported { reason, .. } => {
                                let lower = reason.to_lowercase();
                                if lower.contains("no audio") || lower.contains("audio track") {
                                    "No audio track".to_string()
                                } else {
                                    format!("Audio decode unavailable ({reason})")
                                }
                            }
                            DecodeError::Io(e) => format!("Media unreadable ({e})"),
                        };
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
                        return Ok(IngestedSource {
                            pcm: Arc::new(Vec::new()),
                            fp: ClipFingerprint::empty(sr),
                            detected_ltc: None,
                            decode_issue: Some(issue),
                        });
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
                Ok(IngestedSource {
                    pcm: Arc::new(pcm),
                    fp,
                    detected_ltc,
                    decode_issue: None,
                })
            })
            .collect();

        let unique_ingested = unique_ingested?;
        let ingest_ms = t0.elapsed().as_millis();

        if cancel.load(Ordering::Relaxed) {
            return Err(SyncError::Cancelled);
        }

        let mut pcms: Vec<Arc<Vec<f32>>> = Vec::with_capacity(n);
        let mut fingerprints: Vec<ClipFingerprint> = Vec::with_capacity(n);
        let mut decode_issues: Vec<Option<String>> = Vec::with_capacity(n);
        for (clip_idx, &u_idx) in clip_to_unique.iter().enumerate() {
            pcms.push(Arc::clone(&unique_ingested[u_idx].pcm));
            fingerprints.push(unique_ingested[u_idx].fp.clone());
            decode_issues.push(unique_ingested[u_idx].decode_issue.clone());
            // Non-destructive Audio LTC attach without ever mutating `start_timecode`.
            if project.clips[clip_idx].media.audio_ltc_seconds.is_none() {
                if let Some(ltc_sec) = unique_ingested[u_idx].detected_ltc {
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
        // Free inverted postings table and per-clip landmark vectors immediately:
        // Stage 2 (GCC-PHAT) and Pass 2 Rescue only use `pcms` and compact `onset_envelope`.
        drop(index);
        for fp in &mut fingerprints {
            fp.landmarks = Vec::new();
        }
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
        let fine_results: Result<Vec<Option<(MatchEdge, bool /*is_multiband*/)>>, SyncError> =
            candidates
                .par_iter()
                .map(|cand| {
                    if cancel.load(Ordering::Relaxed) {
                        return Err(SyncError::Cancelled);
                    }
                    let mut is_mb = false;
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
                        if edge.is_some() {
                            is_mb = true;
                        }
                    }
                    let done = align_done.fetch_add(1, Ordering::Relaxed) + 1;
                    on_progress(SyncProgress {
                        phase: SyncPhase::FineAligning,
                        completed: done,
                        total: total_cands,
                    });
                    Ok(edge.map(|e| (e, is_mb)))
                })
                .collect();

        let mut verified_edges: Vec<MatchEdge> = Vec::new();
        let mut multiband_clips: HashSet<usize> = HashSet::new();
        let mut tc_clips: HashSet<usize> = HashSet::new();
        let mut gcc_clips: HashSet<usize> = HashSet::new();
        for (e, is_mb) in fine_results?.into_iter().flatten() {
            if is_mb {
                multiband_clips.insert(e.a);
                multiband_clips.insert(e.b);
            } else {
                gcc_clips.insert(e.a);
                gcc_clips.insert(e.b);
            }
            verified_edges.push(e);
        }
        let fine_align_ms = t2.elapsed().as_millis();

        // Hybrid Timecode / Audio LTC edge injection (Pass 1)
        let tc_edges_p1 = build_timecode_sync_edges(
            &project.clips,
            &verified_edges,
            project.config.timecode_sync_policy,
        );
        if !tc_edges_p1.is_empty() {
            for e in &tc_edges_p1 {
                tc_clips.insert(e.a);
                tc_clips.insert(e.b);
            }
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

        // Pass 2: All-Track Spectral-Flux Onset-Envelope + Full-Length 4-Band Log-Energy FFT Rescue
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
                // Select up to 2 longest clips per DISTINCT track inside each island (all-track coverage!)
                let mut island_order: Vec<usize> = (0..solved.islands.len()).collect();
                island_order.sort_by(|&a, &b| {
                    solved.islands[b]
                        .clip_ids
                        .len()
                        .cmp(&solved.islands[a].clip_ids.len())
                });
                island_order.truncate(if is_deep { 12 } else { 8 });

                let per_island_cap = if is_deep { 16 } else { 8 };
                let mut island_anchors: Vec<(usize /*island_idx*/, Vec<usize> /*clip_indices*/)> =
                    Vec::new();
                for isl_idx in island_order {
                    let isl = &solved.islands[isl_idx];
                    let mut by_track: HashMap<u32, Vec<usize>> = HashMap::new();
                    for cid in &isl.clip_ids {
                        let i = cid.0 as usize;
                        if !fingerprints[i].onset_envelope.is_empty() {
                            by_track
                                .entry(project.clips[i].track_id.0)
                                .or_default()
                                .push(i);
                        }
                    }
                    let mut members: Vec<usize> = Vec::new();
                    let mut tids: Vec<u32> = by_track.keys().copied().collect();
                    tids.sort_unstable();
                    for tid in tids {
                        if let Some(list) = by_track.get_mut(&tid) {
                            list.sort_by(|&a, &b| {
                                project.clips[b]
                                    .media
                                    .duration_seconds
                                    .total_cmp(&project.clips[a].media.duration_seconds)
                            });
                            members.extend(list.iter().take(if is_deep { 2 } else { 1 }).copied());
                        }
                    }
                    members.sort_by(|&a, &b| {
                        project.clips[b]
                            .media
                            .duration_seconds
                            .total_cmp(&project.clips[a].media.duration_seconds)
                    });
                    members.truncate(per_island_cap);
                    if !members.is_empty() {
                        island_anchors.push((isl_idx, members));
                    }
                }

                // 1) All currently Unmatched clips (that actually have decoded audio) vs all-track island anchors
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

                // Precompute forward FFT once per (anchor, fft_len) bucket for 1-band spectral-flux
                let mut needed_anchor_ffts: HashSet<(usize, usize)> = HashSet::new();
                let mut rescue_clip_set: HashSet<usize> = HashSet::new();
                for &(ref_idx, q_idx) in &rescue_jobs {
                    rescue_clip_set.insert(ref_idx);
                    rescue_clip_set.insert(q_idx);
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

                // Precompute 4-band log-energy coarse envelopes in parallel when DeepBadAudio is enabled
                // (or on small shoots where unmatched clips remain), enabling global phase-invariant
                // church-reverb / distant-mic / wind rescue across the entire clip length!
                let enable_global_4band = is_deep || rescue_jobs.len() <= 96;
                let multiband_envelopes: HashMap<usize, CoarseMultiBandEnvelope> =
                    if enable_global_4band {
                        let clip_vec: Vec<usize> = rescue_clip_set.into_iter().collect();
                        clip_vec
                            .par_iter()
                            .filter_map(|&idx| {
                                if cancel.load(Ordering::Relaxed) || pcms[idx].is_empty() {
                                    return None;
                                }
                                let env = extract_coarse_multiband_envelope(&pcms[idx], sr);
                                if env.bands[0].is_empty() {
                                    None
                                } else {
                                    Some((idx, env))
                                }
                            })
                            .collect()
                    } else {
                        HashMap::new()
                    };

                let top_k = if is_deep { 5 } else { 2 };
                let clips_ref = &project.clips;
                let order_policy = cfg.clip_order_policy;
                let rescue_results: Result<Vec<Option<(MatchEdge, bool)>>, SyncError> = rescue_jobs
                    .par_iter()
                    .map(|&(ref_idx, q_idx)| {
                        if cancel.load(Ordering::Relaxed) {
                            return Err(SyncError::Cancelled);
                        }
                        let env_ref = &fingerprints[ref_idx].onset_envelope;
                        let env_q = &fingerprints[q_idx].onset_envelope;
                        let fr = fingerprints[ref_idx].frame_rate_hz();
                        let fft_len = (env_ref.len() + env_q.len()).next_power_of_two();
                        let mut coarse_offsets: Vec<f64> =
                            if let Some(pre) = precomputed_map.get(&(ref_idx, fft_len)) {
                                pre.find_offsets(env_q, fr, top_k)
                                    .into_iter()
                                    .map(|h| h.coarse_offset_seconds)
                                    .collect()
                            } else {
                                find_envelope_offsets(env_ref, env_q, fr, top_k)
                                    .into_iter()
                                    .map(|h| h.coarse_offset_seconds)
                                    .collect()
                            };

                        // Also collect full-length 4-band log-energy FFT coarse candidates if available
                        if let (Some(mb_ref), Some(mb_q)) = (
                            multiband_envelopes.get(&ref_idx),
                            multiband_envelopes.get(&q_idx),
                        ) {
                            let mb_hits = find_multiband_offsets(mb_ref, mb_q, if is_deep { 4 } else { 2 });
                            for h in mb_hits {
                                if !coarse_offsets
                                    .iter()
                                    .any(|&prev| (prev - h.coarse_offset_seconds).abs() < 0.75)
                                {
                                    coarse_offsets.push(h.coarse_offset_seconds);
                                }
                            }
                        }

                        let ts_ref = clips_ref[ref_idx].media.creation_timestamp_unix;
                        let ts_q = clips_ref[q_idx].media.creation_timestamp_unix;

                        let mut best_edge: Option<(f64, MatchEdge, bool)> = None;
                        let mut second_best_distinct: Option<(f64, f64)> = None; // (score, offset_sec)
                        for coarse_sec in coarse_offsets {
                            let mut is_mb = false;
                            let mut candidate_edge = verify_pair_gcc(
                                &pcms,
                                ref_idx,
                                q_idx,
                                coarse_sec,
                                sr,
                                cfg,
                                true,
                            );
                            if candidate_edge.is_none() && is_deep {
                                candidate_edge = verify_pair_multiband(
                                    &pcms,
                                    ref_idx,
                                    q_idx,
                                    coarse_sec,
                                    sr,
                                    cfg,
                                );
                                if candidate_edge.is_some() {
                                    is_mb = true;
                                }
                            }

                            if let Some(edge) = candidate_edge {
                                let score = score_edge_with_policy(
                                    &edge,
                                    ts_ref,
                                    ts_q,
                                    order_policy,
                                );
                                match best_edge {
                                    None => {
                                        best_edge = Some((score, edge, is_mb));
                                    }
                                    Some((prev_score, prev_edge, _)) => {
                                        if score > prev_score {
                                            if (edge.offset_seconds - prev_edge.offset_seconds).abs() > 0.5 {
                                                second_best_distinct = Some((prev_score, prev_edge.offset_seconds));
                                            }
                                            best_edge = Some((score, edge, is_mb));
                                        } else if (edge.offset_seconds - prev_edge.offset_seconds).abs() > 0.5 {
                                            let update_second = match second_best_distinct {
                                                None => true,
                                                Some((sb, _)) => score > sb,
                                            };
                                            if update_second {
                                                second_best_distinct = Some((score, edge.offset_seconds));
                                            }
                                        }
                                    }
                                }
                                if !is_mb
                                    && edge.z_score >= 22.0
                                    && edge.psr >= 2.4
                                    && (order_policy == ClipOrderPolicy::Ignore
                                        || ts_ref.is_none()
                                        || ts_q.is_none())
                                {
                                    break;
                                }
                            }
                        }
                        // Ambiguity guard: when two distinct candidate positions remain similarly plausible,
                        // decline to guess so the clip stays unmatched and flagged for human review.
                        let accepted = match (best_edge, second_best_distinct) {
                            (Some((best_score, edge, _is_mb)), Some((sec_score, sec_off)))
                                if sec_score >= best_score * 0.90
                                    && (edge.offset_seconds - sec_off).abs() > 0.5
                                    && edge.z_score < 22.0 =>
                            {
                                None
                            }
                            (Some((_, edge, is_mb)), _) => Some((edge, is_mb)),
                            (None, _) => None,
                        };
                        let done = rescue_done.fetch_add(1, Ordering::Relaxed) + 1;
                        on_progress(SyncProgress {
                            phase: SyncPhase::Rescuing,
                            completed: done,
                            total: total_rescue,
                        });
                        Ok(accepted)
                    })
                    .collect();

                let new_pairs: Vec<(MatchEdge, bool)> =
                    rescue_results?.into_iter().flatten().collect();

                rescued_edges = new_pairs.len();
                if !new_pairs.is_empty() {
                    for (e, is_mb) in new_pairs {
                        if is_mb {
                            multiband_clips.insert(e.a);
                            multiband_clips.insert(e.b);
                        } else {
                            gcc_clips.insert(e.a);
                            gcc_clips.insert(e.b);
                        }
                        verified_edges.push(e);
                    }
                    let tc_edges_p2 = build_timecode_sync_edges(
                        &project.clips,
                        &verified_edges,
                        project.config.timecode_sync_policy,
                    );
                    if !tc_edges_p2.is_empty() {
                        for e in &tc_edges_p2 {
                            tc_clips.insert(e.a);
                            tc_clips.insert(e.b);
                        }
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

        // Commit placements + transparent per-clip sync_note diagnostics back onto project
        let mut synced_clips = 0usize;
        let mut locked_clips = 0usize;
        let mut unmatched_clips = 0usize;
        let mut drift_warnings = 0usize;

        for placement in solved.placements {
            let idx = placement.clip_index;
            let clip = &mut project.clips[idx];
            clip.timeline_offset_seconds = placement.timeline_offset_seconds;
            clip.island_id = placement.island_id;
            clip.status = placement.status;
            clip.drift_warning = placement.drift_warning;

            let pcm_slice = &pcms[idx];
            let pcm_peak = pcm_slice
                .iter()
                .step_by(16)
                .fold(0.0f32, |acc, &s| acc.max(s.abs()));

            clip.sync_note = Some(match placement.status {
                SyncStatus::Locked => "Locked by user".to_string(),
                SyncStatus::Pending => "Pending sync".to_string(),
                SyncStatus::Synced { confidence, .. } => {
                    if let Some(dw) = clip.drift_warning {
                        format!(
                            "Audio lock (clock drift {:+.1} ppm / {:.1} frames)",
                            dw.ppm, dw.estimated_slip_frames
                        )
                    } else if multiband_clips.contains(&idx)
                        && !gcc_clips.contains(&idx)
                        && confidence == SyncConfidence::Low
                    {
                        "4-Band Reverb Rescue (spot-check)".to_string()
                    } else if tc_clips.contains(&idx) && !gcc_clips.contains(&idx) {
                        if clip.media.audio_ltc_seconds.is_some() {
                            "Audio LTC timecode sync".to_string()
                        } else {
                            "Hybrid embedded TC sync".to_string()
                        }
                    } else {
                        match confidence {
                            SyncConfidence::High => "Audio GCC-PHAT lock".to_string(),
                            SyncConfidence::Medium => "Audio lock (medium)".to_string(),
                            SyncConfidence::Low => "Audio lock (low — spot-check)".to_string(),
                        }
                    }
                }
                SyncStatus::Unmatched => {
                    if let Some(ref issue) = decode_issues[idx] {
                        issue.clone()
                    } else if pcm_slice.is_empty() {
                        "No audio track".to_string()
                    } else if pcm_peak < 1e-5 {
                        "Digital silence".to_string()
                    } else if clip.active_duration_seconds() < 1.5 {
                        "Clip too short (< 1.5s)".to_string()
                    } else {
                        "No confident audio match".to_string()
                    }
                }
            });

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

        // Auto-stitch contiguous spanned recording continuations (e.g. Zoom/Tascam 2 GB WAV splits
        // & 4 GB camera splits) whose embedded TC/BWF TimeReference continues seamlessly from a
        // synced predecessor on the same track — keeping long ceremonies locked through quiet pauses.
        let spanned_attached = attach_spanned_continuations(project);
        if spanned_attached > 0 {
            synced_clips += spanned_attached;
            unmatched_clips = unmatched_clips.saturating_sub(spanned_attached);
        }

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

/// Auto-stitch contiguous spanned recording continuations (e.g. Zoom/Tascam 2 GB BWF WAV splits
/// and 4 GB camera splits) whose embedded `start_timecode` continues within `±0.06s` of a synced
/// predecessor's exact end on the same track. Iterates to fixed point so 3+ part splits chain cleanly
/// without ever overriding an audio match or creating same-track overlaps.
fn attach_spanned_continuations(project: &mut Project) -> usize {
    const MIN_PREDECESSOR_DURATION_SEC: f64 = 30.0;
    const CONTIGUITY_TOLERANCE_SEC: f64 = 0.06;
    const SECONDS_PER_DAY: f64 = 86_400.0;

    let mut total_attached = 0usize;
    loop {
        let mut attached_this_pass = 0usize;
        let n = project.clips.len();

        for cand_idx in 0..n {
            if project.clips[cand_idx].status != SyncStatus::Unmatched {
                continue;
            }
            let Some(cand_tc_rt) = project.clips[cand_idx].media.start_timecode else {
                continue;
            };
            let cand_tc = cand_tc_rt.to_seconds();
            let cand_track = project.clips[cand_idx].track_id;
            let cand_dur = project.clips[cand_idx].active_duration_seconds();

            let mut best_pred: Option<(usize, f64)> = None;
            for pred_idx in 0..n {
                if pred_idx == cand_idx || project.clips[pred_idx].track_id != cand_track {
                    continue;
                }
                let is_anchored = matches!(
                    project.clips[pred_idx].status,
                    SyncStatus::Synced { .. } | SyncStatus::Locked
                );
                if !is_anchored {
                    continue;
                }
                let pred_dur = project.clips[pred_idx].active_duration_seconds();
                if pred_dur < MIN_PREDECESSOR_DURATION_SEC {
                    continue;
                }
                let Some(pred_tc_rt) = project.clips[pred_idx].media.start_timecode else {
                    continue;
                };
                let pred_end_tc = pred_tc_rt.to_seconds() + pred_dur;
                let mut diff = (cand_tc - pred_end_tc).abs();
                if diff > SECONDS_PER_DAY * 0.5 {
                    diff = (diff - SECONDS_PER_DAY).abs();
                }
                if diff <= CONTIGUITY_TOLERANCE_SEC {
                    if best_pred.map(|(_, d)| diff < d).unwrap_or(true) {
                        best_pred = Some((pred_idx, diff));
                    }
                }
            }

            let Some((pred_idx, _)) = best_pred else {
                continue;
            };

            let target_start = project.clips[pred_idx].timeline_offset_seconds
                + project.clips[pred_idx].active_duration_seconds();
            let target_end = target_start + cand_dur;

            // Refuse placement if it would overlap an existing synced/locked clip on the same track
            let overlaps = project.clips.iter().enumerate().any(|(other_idx, other)| {
                other_idx != cand_idx
                    && other.track_id == cand_track
                    && matches!(other.status, SyncStatus::Synced { .. } | SyncStatus::Locked)
                    && (other.timeline_offset_seconds + other.active_duration_seconds())
                        .min(target_end)
                        - other.timeline_offset_seconds.max(target_start)
                        > 0.05
            });
            if overlaps {
                continue;
            }

            let pred_island = project.clips[pred_idx].island_id;
            let cand_id = project.clips[cand_idx].id;
            project.clips[cand_idx].timeline_offset_seconds = target_start;
            project.clips[cand_idx].island_id = pred_island;
            project.clips[cand_idx].status = SyncStatus::Synced {
                confidence: SyncConfidence::High,
                z_score: 25.0,
            };
            project.clips[cand_idx].sync_note =
                Some("Spanned continuation (contiguous TC/BWF)".to_string());

            if let Some(isl_id) = pred_island {
                if let Some(isl) = project.islands.iter_mut().find(|i| i.id == isl_id) {
                    if !isl.clip_ids.contains(&cand_id) {
                        isl.clip_ids.push(cand_id);
                    }
                    let new_end = target_end.max(isl.start_seconds + isl.duration_seconds);
                    isl.duration_seconds = (new_end - isl.start_seconds).max(0.0);
                }
            }

            attached_this_pass += 1;
            total_attached += 1;
        }

        if attached_this_pass == 0 {
            break;
        }
    }

    total_attached
}

/// Prepare a synced project for export using all configured timeline cleanups
/// and Zero-Compound-Clip drift fixes:
/// - `unmatched_mode`: `KeepOnTrack`, `ChronologicalInPlace`, `SeparateBRollTrack`, `Exclude`.
/// - `cut_lone_recorder_audio`: trims silent/lone external recorder regions outside camera coverage (±2s).
/// - `remove_common_gaps`: compacts multi-track dead gaps > 2s down to 1s.
/// - `drift_export_mode`:
///   - `Off`: markers/warnings only (0 edits, 0 Compound Clips).
///   - `AutoSplitAtSilence`: uses cached mono PCM (`DiskCache`) + `find_quietest_split_time` (±15s)
///     to cut drifted audio clips cleanly at quiet pauses and realign segments (0 Compound Clips).
///   - `AutoBakeWav`: bakes windowed-sinc drift-free WAVs into `<export_dir>/_ConformedAudio/`
///     and relinks exported audio clips directly to them (0 Compound Clips).
pub fn prepare_project_for_export(
    project: &Project,
    cache: Option<&DiskCache>,
    cleanup: ExportCleanupOptions,
    export_dir: Option<&Path>,
) -> Project {
    use std::cell::RefCell;

    let sr = project.config.analysis_sample_rate;
    let pcm_memo: RefCell<HashMap<String, Option<Vec<f32>>>> = RefCell::new(HashMap::new());
    let mut prepared = project.prepared_for_export_with_cleanup(cleanup, |clip, ideal_sec| {
        if let Some(c) = cache {
            let mut memo = pcm_memo.borrow_mut();
            let entry = memo
                .entry(clip.content_hash.clone())
                .or_insert_with(|| c.get_pcm(&clip.content_hash, sr).ok().flatten());
            if let Some(pcm) = entry.as_deref() {
                if !pcm.is_empty() {
                    return find_quietest_split_time(pcm, sr, ideal_sec, 15.0);
                }
            }
        }
        ideal_sec
    });
    drop(pcm_memo);

    if cleanup.drift_export_mode == DriftExportMode::AutoBakeWav {
        if let Some(base_dir) = export_dir {
            let conformed_dir = base_dir.join("_ConformedAudio");
            let mut baked_map: HashMap<(PathBuf, i64), PathBuf> = HashMap::new();
            let mut used_out_names: HashSet<String> = HashSet::new();
            for clip in &mut prepared.clips {
                let Some(dw) = clip.drift_warning else {
                    continue;
                };
                if dw.ppm.abs() < 5.0 {
                    continue;
                }
                let is_wav = clip
                    .media
                    .path
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|e| e.eq_ignore_ascii_case("wav"))
                    .unwrap_or(false);
                if !is_wav || !clip.media.path.exists() {
                    continue;
                }
                let ppm_key = (dw.ppm * 100.0).round() as i64;
                let key = (clip.media.path.clone(), ppm_key);
                let conformed_path = if let Some(existing) = baked_map.get(&key) {
                    Some(existing.clone())
                } else {
                    let _ = std::fs::create_dir_all(&conformed_dir);
                    let stem = clip
                        .media
                        .path
                        .file_stem()
                        .and_then(|s| s.to_str())
                        .unwrap_or("audio");
                    let base_name = format!("{stem}_conformed.wav");
                    let out_name = if used_out_names.insert(base_name.to_ascii_lowercase()) {
                        base_name
                    } else {
                        let short_hash: String = clip.content_hash.chars().take(6).collect();
                        let suffix = if short_hash.is_empty() {
                            format!("{}", clip.id.0)
                        } else {
                            short_hash
                        };
                        let alt = format!("{stem}_{suffix}_conformed.wav");
                        used_out_names.insert(alt.to_ascii_lowercase());
                        alt
                    };
                    let out_wav = conformed_dir.join(out_name);
                    match conform_drifted_wav(&clip.media.path, &out_wav, dw.ppm) {
                        Ok(()) => {
                            baked_map.insert(key, out_wav.clone());
                            Some(out_wav)
                        }
                        Err(_) => None,
                    }
                };
                if let Some(new_path) = conformed_path {
                    clip.media.path = new_path;
                    clip.drift_warning = None;
                    clip.sync_note = Some(format!(
                        "Auto-baked drift-free WAV ({:+.1} ppm)",
                        dw.ppm
                    ));
                }
            }
        }
    }

    prepared
}

/// Score a candidate verified edge, respecting `ClipOrderPolicy`.
/// Never hard-rejects cameras with wrong/unset clocks — in `Auto`, only applies a gentle
/// tie-breaker bonus when both timestamps look plausibly within 48 hours of each other.
fn score_edge_with_policy(
    edge: &MatchEdge,
    ts_a: Option<i64>,
    ts_b: Option<i64>,
    policy: ClipOrderPolicy,
) -> f64 {
    let base = (edge.z_score as f64) * (edge.psr as f64).clamp(1.0, 4.0);
    match policy {
        ClipOrderPolicy::Ignore | ClipOrderPolicy::ByFilename => base,
        ClipOrderPolicy::ByDateTime => {
            if let (Some(ta), Some(tb)) = (ts_a, ts_b) {
                let expected_offset = (tb - ta) as f64;
                let err = (edge.offset_seconds - expected_offset).abs();
                let bonus = 0.45 / (1.0 + err / 15.0);
                return base * (1.0 + bonus);
            }
            base
        }
        ClipOrderPolicy::Auto => {
            if let (Some(ta), Some(tb)) = (ts_a, ts_b) {
                // Wrong-clock guard: ignore timestamps that are clearly years/days apart
                if ta > 0 && tb > 0 && (tb - ta).abs() <= 48 * 3600 {
                    let expected_offset = (tb - ta) as f64;
                    let err = (edge.offset_seconds - expected_offset).abs();
                    let bonus = 0.30 / (1.0 + err / 15.0);
                    return base * (1.0 + bonus);
                }
            }
            base
        }
    }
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
                ..Default::default()
            },
            h_drone,
        );

        let cancel = AtomicBool::new(false);
        let metrics = engine
            .sync_project(&mut project, &decoder, &cancel, |_| {})
            .unwrap();

        // 2 audio-bearing unique sources (zoom, cam_a) -> 2 misses, 1 in-memory dedup hit for cam_a_dup.
        // The 0-channel drone clip is fast-skipped with zero decode CPU!
        assert_eq!(metrics.cache_misses, 2);
        assert_eq!(metrics.cache_hits, 1);
        assert_eq!(metrics.synced_clips, 3);
        assert_eq!(metrics.unmatched_clips, 1);
        assert_eq!(project.clips[3].status, SyncStatus::Unmatched);
        assert!(
            project.clips[3]
                .sync_note
                .as_deref()
                .is_some_and(|msg| msg.contains("No audio track")),
            "expected explicit no-audio diagnostic, got {:?}",
            project.clips[3].sync_note
        );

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
                ..Default::default()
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
                ..Default::default()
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
                ..Default::default()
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
                ..Default::default()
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
        assert_eq!(
            project.clips[0].sync_note.as_deref(),
            Some("Digital silence")
        );
    }

    #[test]
    fn export_cleanup_handles_chronological_lone_audio_quiet_split_and_bake_wav() {
        let tmp = std::env::temp_dir().join(format!("resolve_sync_cleanup_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let sr = 8_000u32;
        // 600s drifted audio with a crisp silent valley around 304.0s
        let dur_sec = 600usize;
        let mut pcm = vec![0.4f32; sr as usize * dur_sec];
        for s in &mut pcm[(303 * sr as usize)..(305 * sr as usize)] {
            *s = 0.0001;
        }
        let cache = DiskCache::open(tmp.join("cache")).unwrap();
        cache.put_pcm("hash_rec", sr, &pcm).unwrap();

        let wav_path = tmp.join("zoom_long.wav");
        write_test_wav(&wav_path, sr, &pcm[..sr as usize * 4]);

        let mut project = Project::new("Cleanup Test", FrameRate::Fps24);
        let t_cam = project.add_track("Cam A", TrackKind::Camera);
        let t_rec = project.add_track("Zoom H6", TrackKind::ExternalAudio);

        let make_meta = |path: PathBuf, dur: f64| sync_model::MediaMetadata {
            path,
            file_size: 1000,
            sample_rate: sr,
            channels: 1,
            duration_seconds: dur,
            frame_rate: Some(FrameRate::Fps24),
            start_timecode: None,
            creation_timestamp_unix: None,
            audio_ltc_seconds: None,
            is_vfr: false,
                ..Default::default()
        };

        // Cam A: C001 synced at 10..40, C002 unmatched (should land chronologically right after C001!), C003 synced at 100..130
        let c1 = project.add_clip(t_cam, "C001.MP4", make_meta(tmp.join("C001.MP4"), 30.0), "h1".into());
        let c2 = project.add_clip(t_cam, "C002.MP4", make_meta(tmp.join("C002.MP4"), 15.0), "h2".into());
        let c3 = project.add_clip(t_cam, "C003.MP4", make_meta(tmp.join("C003.MP4"), 30.0), "h3".into());
        let r1 = project.add_clip(t_rec, "zoom_long.wav", make_meta(wav_path.clone(), 600.0), "hash_rec".into());

        project.clips[c1.0 as usize].timeline_offset_seconds = 10.0;
        project.clips[c1.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 25.0,
        };
        project.clips[c2.0 as usize].timeline_offset_seconds = 999.0;
        project.clips[c2.0 as usize].status = SyncStatus::Unmatched;
        project.clips[c3.0 as usize].timeline_offset_seconds = 100.0;
        project.clips[c3.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 25.0,
        };
        project.clips[r1.0 as usize].timeline_offset_seconds = 0.0;
        project.clips[r1.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 28.0,
        };
        project.clips[r1.0 as usize].drift_warning = Some(sync_model::DriftWarning {
            ppm: 100.0, // 0.06s over 600s (~1.44 frames at 24fps => 1 split near ~312s, snapped into 304s silence!)
            estimated_slip_ms: 60.0,
            estimated_slip_frames: 1.44,
            reference_clip_id: c1,
        });

        // 1) Test ChronologicalInPlace + AutoSplitAtSilence + Remove Common Gaps
        let cleaned = prepare_project_for_export(
            &project,
            Some(&cache),
            ExportCleanupOptions {
                unmatched_mode: sync_model::UnmatchedExportMode::ChronologicalInPlace,
                remove_common_gaps: true,
                cut_lone_recorder_audio: false,
                drift_export_mode: DriftExportMode::AutoSplitAtSilence,
            },
            Some(&tmp),
        );
        let c2_out = cleaned.clips.iter().find(|c| c.name == "C002.MP4").unwrap();
        let c1_out = cleaned.clips.iter().find(|c| c.name == "C001.MP4").unwrap();
        let c3_out = cleaned.clips.iter().find(|c| c.name == "C003.MP4").unwrap();
        assert!(
            c2_out.timeline_offset_seconds >= c1_out.timeline_end_seconds()
                && c2_out.timeline_end_seconds() <= c3_out.timeline_offset_seconds,
            "C002 should sit chronologically between C001 and C003"
        );
        let rec_segs: Vec<_> = cleaned.clips.iter().filter(|c| c.track_id == t_rec).collect();
        assert!(
            rec_segs.len() >= 2,
            "drifted 600s recorder should split cleanly at silence without Compound Clips"
        );
        assert!(
            (rec_segs[1].source_in_seconds - 304.0).abs() <= 2.5,
            "split should snap into the 303-305s quiet valley, got {:.2}s",
            rec_segs[1].source_in_seconds
        );

        // 2) Test Cut Lone Recorder Audio
        let trimmed = prepare_project_for_export(
            &project,
            Some(&cache),
            ExportCleanupOptions {
                unmatched_mode: sync_model::UnmatchedExportMode::Exclude,
                remove_common_gaps: false,
                cut_lone_recorder_audio: true,
                drift_export_mode: DriftExportMode::Off,
            },
            Some(&tmp),
        );
        let rec_trimmed: Vec<_> = trimmed.clips.iter().filter(|c| c.track_id == t_rec).collect();
        assert_eq!(rec_trimmed.len(), 2, "lone audio outside two camera windows should split into 2 kept windows");
        assert!(rec_trimmed[0].active_duration_seconds() < 40.0);

        // 3) Test AutoBakeWav
        let baked = prepare_project_for_export(
            &project,
            Some(&cache),
            ExportCleanupOptions {
                unmatched_mode: sync_model::UnmatchedExportMode::KeepOnTrack,
                remove_common_gaps: false,
                cut_lone_recorder_audio: false,
                drift_export_mode: DriftExportMode::AutoBakeWav,
            },
            Some(&tmp),
        );
        let rec_baked = baked.clips.iter().find(|c| c.track_id == t_rec).unwrap();
        assert!(rec_baked.media.path.ends_with("_ConformedAudio/zoom_long_conformed.wav"));
        assert!(rec_baked.media.path.exists());
        assert!(rec_baked.drift_warning.is_none());

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn spanned_continuations_stitch_seamlessly_across_three_parts() {
        let mut project = Project::new("Spanned Ceremony", FrameRate::Fps23_976);
        let t_rec = project.add_track("Zoom F6", TrackKind::ExternalAudio);

        let mk = |name: &str, tc_sec: f64, dur: f64| sync_model::MediaMetadata {
            path: PathBuf::from(format!("/Volumes/Zoom/{name}")),
            file_size: 2_000_000_000,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: dur,
            frame_rate: None,
            start_timecode: Some(sync_model::RationalTime::from_seconds_quantized(
                tc_sec, 48_000,
            )),
            ..Default::default()
        };

        let c1 = project.add_clip(t_rec, "ZOOM0001_01.WAV", mk("ZOOM0001_01.WAV", 3600.0, 120.0), "h1".into());
        let c2 = project.add_clip(t_rec, "ZOOM0001_02.WAV", mk("ZOOM0001_02.WAV", 3720.0, 120.0), "h2".into());
        let c3 = project.add_clip(t_rec, "ZOOM0001_03.WAV", mk("ZOOM0001_03.WAV", 3840.02, 90.0), "h3".into());
        let c_unrel = project.add_clip(t_rec, "ZOOM0002.WAV", mk("ZOOM0002.WAV", 7200.0, 60.0), "h4".into());

        // Part 1 synced at timeline offset 10.0s in Island 0; Parts 2 & 3 were quiet/unmatched
        project.clips[c1.0 as usize].timeline_offset_seconds = 10.0;
        project.clips[c1.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 30.0,
        };
        project.clips[c1.0 as usize].island_id = Some(sync_model::IslandId(0));
        project.clips[c2.0 as usize].status = SyncStatus::Unmatched;
        project.clips[c3.0 as usize].status = SyncStatus::Unmatched;
        project.clips[c_unrel.0 as usize].status = SyncStatus::Unmatched;
        project.islands.push(sync_model::SyncIsland {
            id: sync_model::IslandId(0),
            name: "Group 1".into(),
            clip_ids: vec![c1],
            start_seconds: 10.0,
            duration_seconds: 120.0,
            estimated_wall_time_unix: None,
        });

        let attached = attach_spanned_continuations(&mut project);
        assert_eq!(attached, 2, "Parts 2 and 3 should chain seamlessly onto Part 1");
        assert!((project.clips[c2.0 as usize].timeline_offset_seconds - 130.0).abs() < 1e-6);
        assert!((project.clips[c3.0 as usize].timeline_offset_seconds - 250.0).abs() < 1e-6);
        assert_eq!(project.clips[c_unrel.0 as usize].status, SyncStatus::Unmatched);
        assert_eq!(project.islands[0].clip_ids.len(), 3);
        assert!((project.islands[0].duration_seconds - 330.0).abs() < 1e-6);
    }
}
