use rand::{rngs::StdRng, Rng, SeedableRng};
use std::f32::consts::PI;
use std::path::PathBuf;
use std::sync::atomic::AtomicBool;
use sync_cache::{compute_bytes_hash, DiskCache};
use sync_engine::{InMemoryDecoder, SyncEngine};
use sync_model::{FrameRate, MediaMetadata, Project, SyncStatus, TrackId, TrackKind};

struct GroundTruthClip {
    clip_idx: usize,
    island: Option<usize>,
    true_island_offset_sec: f64,
    expect_drift: bool,
}

fn main() {
    println!("=== DaVinci Resolve Multicam Sync — Synthetic Wedding Benchmark ===\n");

    run_scenario(
        "Scenario 1: Medium Ceremony (45 clips, 4 cameras + 2 recorders, 1 island)",
        ScenarioSpec {
            seed: 101,
            islands: vec![IslandSpec {
                name: "Ceremony",
                duration_sec: 1200.0, // 20 min
                wall_time_unix: 1_750_000_000,
                camera_clips: 40,
                drifted_recorder_ppm: None,
            }],
            num_cameras: 4,
            unmatched_broll_clips: 3,
            use_cache: false,
        },
    );

    run_scenario(
        "Scenario 2: Full-Day Wedding Scale (500 clips, 5 cameras + 2 recorders, 3 islands + 35 ppm drift + 15 B-roll)",
        ScenarioSpec {
            seed: 2026,
            islands: vec![
                IslandSpec {
                    name: "Prep",
                    duration_sec: 2400.0, // 40 min
                    wall_time_unix: 1_750_010_000,
                    camera_clips: 130,
                    drifted_recorder_ppm: None,
                },
                IslandSpec {
                    name: "Ceremony",
                    duration_sec: 3600.0, // 60 min
                    wall_time_unix: 1_750_025_000,
                    camera_clips: 185,
                    drifted_recorder_ppm: Some(35.0),
                },
                IslandSpec {
                    name: "Reception",
                    duration_sec: 3600.0, // 60 min
                    wall_time_unix: 1_750_045_000,
                    camera_clips: 164,
                    drifted_recorder_ppm: None,
                },
            ],
            num_cameras: 5,
            unmatched_broll_clips: 15,
            use_cache: false,
        },
    );

    run_lock_and_cache_scenario();
}

struct IslandSpec {
    name: &'static str,
    duration_sec: f64,
    wall_time_unix: i64,
    camera_clips: usize,
    drifted_recorder_ppm: Option<f64>,
}

struct ScenarioSpec {
    seed: u64,
    islands: Vec<IslandSpec>,
    num_cameras: usize,
    unmatched_broll_clips: usize,
    use_cache: bool,
}

/// Generate realistic speech/music/transient room audio at 8 kHz with non-repeating time structure.
fn generate_room_master(sr: u32, duration_sec: f64, rng: &mut StdRng) -> Vec<f32> {
    let n = (duration_sec * sr as f64) as usize;
    let mut out = vec![0.0f32; n];

    // Segment into 0.4s..1.8s speech/music phrases with varying pitches, formants, and transients
    let mut pos = 0usize;
    let mut phase1 = 0.0f32;
    let mut phase2 = 0.0f32;
    let mut phase3 = 0.0f32;

    while pos < n {
        let seg_len = rng.gen_range((sr as usize * 3 / 10)..(sr as usize * 18 / 10)).min(n - pos);
        let is_quiet_pause = rng.gen_bool(0.12);
        let f1_base = rng.gen_range(350.0f32..950.0);
        let f2_base = rng.gen_range(1050.0f32..2100.0);
        let f3_base = rng.gen_range(2200.0f32..3200.0);
        let f1_slope = rng.gen_range(-180.0f32..180.0);
        let f2_slope = rng.gen_range(-320.0f32..3200.0 / 6.0);
        let amp = if is_quiet_pause {
            0.05
        } else {
            rng.gen_range(0.35f32..0.85)
        };
        let noise_mix = rng.gen_range(0.15f32..0.45);
        let clap_pos = if !is_quiet_pause && rng.gen_bool(0.35) {
            Some(rng.gen_range(0..seg_len))
        } else {
            None
        };

        for i in 0..seg_len {
            let frac = i as f32 / seg_len as f32;
            let env = (PI * frac).sin().powf(0.4);
            let f1 = (f1_base + f1_slope * frac).clamp(280.0, 3400.0);
            let f2 = (f2_base + f2_slope * frac).clamp(320.0, 3500.0);
            let f3 = f3_base;

            phase1 += 2.0 * PI * f1 / sr as f32;
            phase2 += 2.0 * PI * f2 / sr as f32;
            phase3 += 2.0 * PI * f3 / sr as f32;

            let white: f32 = rng.gen_range(-1.0..1.0);
            let mut sample = amp
                * env
                * (0.40 * phase1.sin()
                    + 0.30 * phase2.sin()
                    + 0.15 * phase3.sin()
                    + noise_mix * white);

            if let Some(cp) = clap_pos {
                let d = i as isize - cp as isize;
                if (0..180).contains(&d) {
                    let decay = (-(d as f32) / 35.0).exp();
                    sample += 0.9 * decay * rng.gen_range(-1.0..1.0);
                }
            }
            out[pos + i] = sample.clamp(-1.0, 1.0);
        }
        pos += seg_len;
    }

    out
}

/// Simulate a distant noisy camera scratch mic: fractional sample offset, multi-tap venue reverb,
/// mild coloration, and additive crowd/room noise.
fn render_camera_mic_clip(
    master: &[f32],
    sr: u32,
    start_sec: f64,
    dur_sec: f64,
    noise_level: f32,
    drift_ppm: f64,
    rng: &mut StdRng,
) -> Vec<f32> {
    let n = (dur_sec * sr as f64) as usize;
    let start_sample = start_sec * sr as f64;
    let rate = 1.0 + drift_ppm * 1e-6;
    let max_idx = master.len().saturating_sub(2);

    // Extract with fractional interpolation & optional clock drift
    let mut dry = Vec::with_capacity(n);
    for i in 0..n {
        let pos = start_sample + i as f64 * rate;
        let idx = (pos.floor() as usize).min(max_idx);
        let frac = (pos - idx as f64) as f32;
        dry.push(master[idx] * (1.0 - frac) + master[idx + 1] * frac);
    }

    // Apply sparse early room reflections + single-pole coloration + crowd noise
    let taps: [(usize, f32); 4] = [
        ((0.017 * sr as f32) as usize, 0.28),
        ((0.039 * sr as f32) as usize, 0.19),
        ((0.073 * sr as f32) as usize, 0.13),
        ((0.128 * sr as f32) as usize, 0.08),
    ];

    let mut out = vec![0.0f32; n];
    let mut lp_state = 0.0f32;
    let mut hp_prev_in = 0.0f32;
    let mut hp_prev_out = 0.0f32;

    for i in 0..n {
        let mut s = dry[i];
        for &(delay, gain) in &taps {
            if i >= delay {
                s += dry[i - delay] * gain;
            }
        }
        // Simple camera mic coloration: gentle low-pass + high-pass
        lp_state = 0.65 * s + 0.35 * lp_state;
        let hp = 0.92 * (hp_prev_out + lp_state - hp_prev_in);
        hp_prev_in = lp_state;
        hp_prev_out = hp;

        let crowd = noise_level * rng.gen_range(-1.0f32..1.0);
        out[i] = (hp * 0.75 + crowd).clamp(-1.0, 1.0);
    }
    out
}

fn run_scenario(title: &str, spec: ScenarioSpec) {
    println!("--- {title} ---");
    let mut rng = StdRng::seed_from_u64(spec.seed);
    let sr = 8_000u32;

    let mut project = Project::new(title, FrameRate::Fps23_976);
    let mut decoder = InMemoryDecoder::new();
    let mut cam_tracks: Vec<TrackId> = Vec::new();
    for c in 0..spec.num_cameras {
        cam_tracks.push(project.add_track(format!("Cam {}", (b'A' + c as u8) as char), TrackKind::Camera));
    }
    let rec_a = project.add_track("Zoom F8n Master", TrackKind::ExternalAudio);
    let rec_b = project.add_track("Tascam Backup", TrackKind::ExternalAudio);

    let mut truths: Vec<GroundTruthClip> = Vec::new();
    let mut clip_counter = 0usize;

    for (island_idx, island) in spec.islands.iter().enumerate() {
        let master = generate_room_master(sr, island.duration_sec + 10.0, &mut rng);

        // Recorder A covers the full island cleanly
        let rec_a_pcm = render_camera_mic_clip(&master, sr, 0.0, island.duration_sec, 0.02, 0.0, &mut rng);
        let rec_a_path = PathBuf::from(format!("mem://island_{island_idx}_recA.wav"));
        let rec_a_meta = MediaMetadata {
            path: rec_a_path.clone(),
            file_size: (rec_a_pcm.len() * 4) as u64,
            sample_rate: sr,
            channels: 1,
            duration_seconds: island.duration_sec,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix: Some(island.wall_time_unix),
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
        };
        let cid_a = project.add_clip(
            rec_a,
            format!("{}_Zoom.wav", island.name),
            rec_a_meta.clone(),
            compute_bytes_hash(rec_a_path.to_string_lossy().as_bytes()),
        );
        decoder.insert(rec_a_path, rec_a_meta, rec_a_pcm);
        truths.push(GroundTruthClip {
            clip_idx: cid_a.0 as usize,
            island: Some(island_idx),
            true_island_offset_sec: 0.0,
            expect_drift: false,
        });

        // Recorder B covers a long 600s overlapping segment (optionally with clock drift!)
        let rec_b_dur = island.duration_sec.min(600.0);
        let rec_b_start = if island.duration_sec > 700.0 { 120.341 } else { 15.127 };
        let drift_ppm = island.drifted_recorder_ppm.unwrap_or(0.0);
        let rec_b_pcm = render_camera_mic_clip(
            &master,
            sr,
            rec_b_start,
            rec_b_dur,
            0.05,
            drift_ppm,
            &mut rng,
        );
        let rec_b_path = PathBuf::from(format!("mem://island_{island_idx}_recB.wav"));
        let rec_b_meta = MediaMetadata {
            path: rec_b_path.clone(),
            file_size: (rec_b_pcm.len() * 4) as u64,
            sample_rate: sr,
            channels: 1,
            duration_seconds: rec_b_dur,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix: Some(island.wall_time_unix + rec_b_start as i64),
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
        };
        let cid_b = project.add_clip(
            rec_b,
            format!("{}_Tascam.wav", island.name),
            rec_b_meta.clone(),
            compute_bytes_hash(rec_b_path.to_string_lossy().as_bytes()),
        );
        decoder.insert(rec_b_path, rec_b_meta, rec_b_pcm);
        truths.push(GroundTruthClip {
            clip_idx: cid_b.0 as usize,
            island: Some(island_idx),
            true_island_offset_sec: rec_b_start,
            expect_drift: drift_ppm.abs() >= 15.0,
        });

        // Generate non-overlapping stop-start clips distributed evenly across cameras
        let per_cam = island.camera_clips / spec.num_cameras;
        let extra = island.camera_clips % spec.num_cameras;

        for cam_idx in 0..spec.num_cameras {
            let count = per_cam + usize::from(cam_idx < extra);
            if count == 0 {
                continue;
            }
            let slot = (island.duration_sec - 20.0) / count as f64;
            for k in 0..count {
                let slot_start = 5.0 + k as f64 * slot;
                let max_dur = (slot * 0.80).clamp(12.0, 90.0);
                let min_dur = (slot * 0.45).clamp(10.0, max_dur - 1.0);
                let dur = rng.gen_range(min_dur..=max_dur);
                let jitter_max = (slot - dur - 1.5).max(0.0);
                let start = slot_start + rng.gen_range(0.0..=jitter_max);

                let noise = rng.gen_range(0.18f32..0.38); // noisy wedding venue scratch mic
                let pcm = render_camera_mic_clip(&master, sr, start, dur, noise, 0.0, &mut rng);

                // Deliberately corrupt Cam C's wall clock by +4 hours to test median-wall-time resilience
                let clock_bias = if cam_idx == 2 { 14_400 } else { 0 };
                let path = PathBuf::from(format!("mem://i{island_idx}_c{cam_idx}_clip{clip_counter}.mov"));
                let meta = MediaMetadata {
                    path: path.clone(),
                    file_size: (pcm.len() * 4) as u64,
                    sample_rate: sr,
                    channels: 1,
                    duration_seconds: dur,
                    frame_rate: Some(FrameRate::Fps23_976),
                    start_timecode: None,
                    creation_timestamp_unix: Some(island.wall_time_unix + start as i64 + clock_bias),
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
                };
                let cid = project.add_clip(
                    cam_tracks[cam_idx],
                    format!("C{:04}.MP4", k + 1), // identical filenames across cameras!
                    meta.clone(),
                    compute_bytes_hash(path.to_string_lossy().as_bytes()),
                );
                decoder.insert(path, meta, pcm);
                truths.push(GroundTruthClip {
                    clip_idx: cid.0 as usize,
                    island: Some(island_idx),
                    true_island_offset_sec: start,
                    expect_drift: false,
                });
                clip_counter += 1;
            }
        }
    }

    // Add unmatched B-roll clips with completely independent audio
    for u in 0..spec.unmatched_broll_clips {
        let dur = rng.gen_range(12.0..25.0);
        let pcm = generate_room_master(sr, dur, &mut rng);
        let cam_idx = u % spec.num_cameras;
        let path = PathBuf::from(format!("mem://unmatched_broll_{u}.mov"));
        let meta = MediaMetadata {
            path: path.clone(),
            file_size: (pcm.len() * 4) as u64,
            sample_rate: sr,
            channels: 1,
            duration_seconds: dur,
            frame_rate: Some(FrameRate::Fps23_976),
            start_timecode: None,
            creation_timestamp_unix: Some(1_750_060_000 + u as i64 * 30),
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
        };
        let cid = project.add_clip(
            cam_tracks[cam_idx],
            format!("BROLL_{u:02}.MP4"),
            meta.clone(),
            compute_bytes_hash(path.to_string_lossy().as_bytes()),
        );
        decoder.insert(path, meta, pcm);
        truths.push(GroundTruthClip {
            clip_idx: cid.0 as usize,
            island: None,
            true_island_offset_sec: 0.0,
            expect_drift: false,
        });
    }

    let cache = if spec.use_cache {
        let dir = std::env::temp_dir().join("resolve_sync_bench_cache");
        let _ = std::fs::remove_dir_all(&dir);
        Some(DiskCache::open(dir).unwrap())
    } else {
        None
    };

    let engine = SyncEngine::new(cache);
    let cancel = AtomicBool::new(false);
    let metrics = engine
        .sync_project(&mut project, &decoder, &cancel, |_| {})
        .expect("sync failed");

    // Evaluate accuracy per island relative to each island's Zoom Master recorder
    let mut errors_ms: Vec<f64> = Vec::new();
    let mut expected_syncable = 0usize;
    let mut matched_syncable = 0usize;
    let mut false_positives = 0usize;
    let mut expected_drift_hits = 0usize;
    let mut total_expected_drifts = 0usize;

    // Map true island_idx -> reference clip index (first clip of each island = Zoom Master)
    let mut ref_for_island = vec![0usize; spec.islands.len()];
    for t in &truths {
        if let Some(isl) = t.island {
            if t.true_island_offset_sec == 0.0 && ref_for_island[isl] == 0 {
                ref_for_island[isl] = t.clip_idx;
            }
        }
    }

    for t in &truths {
        let clip = &project.clips[t.clip_idx];
        match t.island {
            Some(isl) => {
                expected_syncable += 1;
                let ref_clip = &project.clips[ref_for_island[isl]];
                if matches!(clip.status, SyncStatus::Synced { .. })
                    && clip.island_id == ref_clip.island_id
                    && clip.island_id.is_some()
                {
                    let est_rel = clip.timeline_offset_seconds - ref_clip.timeline_offset_seconds;
                    let err_ms = (est_rel - t.true_island_offset_sec).abs() * 1000.0;
                    // For a drifted clip, mid-point offset differs from start offset by ~0.5 * ppm * dur
                    let tol_ms = if t.expect_drift { 35.0 } else { 15.0 };
                    if err_ms <= tol_ms {
                        matched_syncable += 1;
                        if !t.expect_drift {
                            errors_ms.push(err_ms);
                        }
                    }
                }
                if t.expect_drift {
                    total_expected_drifts += 1;
                    if let Some(dw) = clip.drift_warning {
                        expected_drift_hits += 1;
                        println!(
                            "  [Drift Detected] {} -> {:.1} ppm (~{:.1} ms / {:.2} frames)",
                            clip.name, dw.ppm, dw.estimated_slip_ms, dw.estimated_slip_frames
                        );
                    }
                }
            }
            None => {
                if !matches!(clip.status, SyncStatus::Unmatched) {
                    false_positives += 1;
                }
            }
        }
    }

    errors_ms.sort_by(|a, b| a.total_cmp(b));
    let median_err = errors_ms.get(errors_ms.len() / 2).copied().unwrap_or(0.0);
    let p95_err = errors_ms
        .get((errors_ms.len() as f64 * 0.95) as usize)
        .copied()
        .unwrap_or(0.0);
    let recall = 100.0 * matched_syncable as f64 / expected_syncable.max(1) as f64;

    println!("  Total clips:       {} ({} syncable, {} B-roll)", project.clips.len(), expected_syncable, spec.unmatched_broll_clips);
    println!("  Islands found:     {} (expected {})", metrics.islands_found, spec.islands.len());
    println!("  Recall:            {matched_syncable}/{expected_syncable} ({recall:.2}%)");
    println!("  False positives:   {false_positives}/{}", spec.unmatched_broll_clips);
    println!("  Timing error:      median = {median_err:.3} ms, p95 = {p95_err:.3} ms");
    println!("  Drift detection:   {expected_drift_hits}/{total_expected_drifts} expected drift warnings");
    println!(
        "  Timing breakdown:  ingest={} ms | index={} ms | gcc_phat={} ms | rescue={} ms | solve={} ms | TOTAL={} ms",
        metrics.ingest_ms,
        metrics.index_ms,
        metrics.fine_align_ms,
        metrics.rescue_ms,
        metrics.solve_ms,
        metrics.total_ms
    );
    println!(
        "  Graph stats:       candidates={} | verified_edges={} (rescued={}) | pruned_cycles={} | rejected_overlaps={}\n",
        metrics.candidate_pairs,
        metrics.verified_edges,
        metrics.rescued_edges,
        metrics.pruned_inconsistent_edges,
        metrics.rejected_overlap_edges
    );

    assert_eq!(metrics.islands_found, spec.islands.len(), "island count mismatch");
    assert_eq!(false_positives, 0, "unexpected false positive on B-roll");
    assert!(recall >= 98.0, "recall too low: {recall:.2}%");
    assert!(median_err < 1.5, "median timing error too high: {median_err:.3} ms");
    assert_eq!(
        expected_drift_hits, total_expected_drifts,
        "failed to flag expected clock drift"
    );
}

fn run_lock_and_cache_scenario() {
    println!("--- Scenario 3: Lock & Re-Sync + Disk Cache Speedup ---");
    let mut rng = StdRng::seed_from_u64(999);
    let sr = 8_000u32;
    let master = generate_room_master(sr, 90.0, &mut rng);

    let tmp_cache = std::env::temp_dir().join(format!("resolve_sync_bench_cache_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp_cache);
    let cache = DiskCache::open(&tmp_cache).unwrap();
    let engine = SyncEngine::new(Some(cache));

    let mut project = Project::new("Lock & Cache", FrameRate::Fps23_976);
    let mut decoder = InMemoryDecoder::new();
    let t_rec = project.add_track("Recorder", TrackKind::ExternalAudio);
    let t_cam = project.add_track("Cam A", TrackKind::Camera);
    let t_cam2 = project.add_track("Cam B", TrackKind::Camera);

    let specs = [
        (t_rec, "Rec.wav", 0.0, 80.0),
        (t_cam, "CamA.mov", 12.5, 45.0),
        (t_cam2, "CamB.mov", 25.0, 40.0),
    ];
    for (idx, (track, name, start, dur)) in specs.into_iter().enumerate() {
        let pcm = render_camera_mic_clip(&master, sr, start, dur, 0.15, 0.0, &mut rng);
        let path = PathBuf::from(format!("mem://lock_{idx}.wav"));
        let meta = MediaMetadata {
            path: path.clone(),
            file_size: (pcm.len() * 4) as u64,
            sample_rate: sr,
            channels: 1,
            duration_seconds: dur,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix: Some(1_750_000_000 + start as i64),
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
        };
        project.add_clip(
            track,
            name,
            meta.clone(),
            compute_bytes_hash(path.to_string_lossy().as_bytes()),
        );
        decoder.insert(path, meta, pcm);
    }

    let cancel = AtomicBool::new(false);
    let m1 = engine.sync_project(&mut project, &decoder, &cancel, |_| {}).unwrap();

    // User moves and locks Recorder to timeline position 500.0s, then re-syncs
    project.clips[0].timeline_offset_seconds = 500.0;
    project.clips[0].locked = true;
    project.clips[1].timeline_offset_seconds = 0.0;
    project.clips[2].timeline_offset_seconds = 0.0;

    let m2 = engine.sync_project(&mut project, &decoder, &cancel, |_| {}).unwrap();
    let cam_a_err = (project.clips[1].timeline_offset_seconds - 512.5).abs() * 1000.0;
    let cam_b_err = (project.clips[2].timeline_offset_seconds - 525.0).abs() * 1000.0;

    println!(
        "  Cold run: {} ms (misses={}) | Cached Lock-and-Resync: {} ms (hits={})",
        m1.total_ms, m1.cache_misses, m2.total_ms, m2.cache_hits
    );
    println!("  Locked anchor at 500.0s -> Cam A err={cam_a_err:.3} ms, Cam B err={cam_b_err:.3} ms\n");

    assert_eq!(m2.cache_hits, 3);
    assert!((project.clips[0].timeline_offset_seconds - 500.0).abs() < 1e-6);
    assert!(cam_a_err < 1.5 && cam_b_err < 1.5);

    let _ = std::fs::remove_dir_all(&tmp_cache);
    println!("ALL BENCHMARK ASSERTIONS PASSED!");
}
