use std::f32::consts::PI;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use sync_cache::{compute_bytes_hash, DiskCache};
use sync_engine::{InMemoryDecoder, MediaDecoder, SyncEngine, SyncError};
use sync_model::{
    FrameRate, MediaMetadata, Project, SyncConfidence, SyncMode, SyncStatus, TrackKind,
};

fn synth_speech_like(sr: u32, dur_sec: f64, seed: u64) -> Vec<f32> {
    let n = (sr as f64 * dur_sec) as usize;
    let mut s = seed;
    let mut out = Vec::with_capacity(n);
    let mut phase1 = 0.0f32;
    let mut phase2 = 0.0f32;
    let mut seg_left = 0usize;
    let mut f1 = 500.0f32;
    let mut f2 = 1500.0f32;
    let mut amp = 0.5f32;

    let mut next_u = || -> f32 {
        s = s.wrapping_mul(6364136223846793005).wrapping_add(1);
        ((s >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0
    };

    for _ in 0..n {
        if seg_left == 0 {
            seg_left = ((next_u() * 0.5 + 0.5) * (sr as f32 * 0.9)) as usize + (sr as usize / 4);
            f1 = 350.0 + (next_u() * 0.5 + 0.5) * 650.0;
            f2 = 1100.0 + (next_u() * 0.5 + 0.5) * 1400.0;
            amp = 0.35 + (next_u() * 0.5 + 0.5) * 0.45;
        }
        seg_left -= 1;
        phase1 += 2.0 * PI * f1 / sr as f32;
        phase2 += 2.0 * PI * f2 / sr as f32;
        let sample = amp * (0.45 * phase1.sin() + 0.35 * phase2.sin() + 0.35 * next_u());
        out.push(sample.clamp(-0.95, 0.95));
    }
    out
}

fn mem_meta(path: &str, sr: u32, samples: &[f32], ts: i64) -> MediaMetadata {
    MediaMetadata {
        path: PathBuf::from(path),
        file_size: (samples.len() * 4) as u64,
        sample_rate: sr,
        channels: 1,
        duration_seconds: samples.len() as f64 / sr as f64,
        frame_rate: Some(FrameRate::Fps23_976),
        start_timecode: None,
        creation_timestamp_unix: Some(ts),
                audio_ltc_seconds: None,
                is_vfr: false,
        ..Default::default()
    }
}

#[test]
fn handles_digital_silence_and_micro_clips_without_panicking() {
    let sr = 8_000u32;
    let master = synth_speech_like(sr, 25.0, 101);
    let silent = vec![0.0f32; sr as usize * 15];
    let micro = master[0..(sr as usize / 3)].to_vec(); // 0.33s micro-clip
    let empty: Vec<f32> = Vec::new();

    let mut p = Project::new("Silence & Micro QA", FrameRate::Fps23_976);
    let t_rec = p.add_track("Zoom", TrackKind::ExternalAudio);
    let t_cam = p.add_track("Cam A", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();

    let items = [
        (t_rec, "mem://rec.wav", master[0..sr as usize * 20].to_vec(), 1000),
        (t_cam, "mem://good.mov", master[(3 * sr as usize)..(18 * sr as usize)].to_vec(), 1003),
        (t_cam, "mem://silent.mov", silent, 1030),
        (t_cam, "mem://micro.mov", micro, 1050),
        (t_cam, "mem://empty.mov", empty, 1060),
    ];

    for (tid, path, pcm, ts) in items {
        let meta = mem_meta(path, sr, &pcm, ts);
        p.add_clip(tid, path, meta.clone(), compute_bytes_hash(path.as_bytes()));
        dec.insert(path, meta, pcm);
    }

    let engine = SyncEngine::new(None);
    let cancel = AtomicBool::new(false);
    let metrics = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();

    assert_eq!(metrics.synced_clips, 2);
    assert_eq!(metrics.unmatched_clips, 3);
    assert_eq!(p.clips[2].status, SyncStatus::Unmatched);
    assert_eq!(p.clips[3].status, SyncStatus::Unmatched);
    assert_eq!(p.clips[4].status, SyncStatus::Unmatched);
    let offset = p.clips[1].timeline_offset_seconds - p.clips[0].timeline_offset_seconds;
    assert!((offset - 3.0).abs() < 0.005, "got offset {offset}");
}

#[test]
fn handles_heavily_clipped_and_distorted_wedding_dj_audio() {
    let sr = 8_000u32;
    let master = synth_speech_like(sr, 25.0, 202);
    // Simulate +18 dB hard-clipped camera mic sitting next to a reception PA speaker
    let start = (4.125 * sr as f64) as usize;
    let distorted: Vec<f32> = master[start..start + (15 * sr as usize)]
        .iter()
        .map(|&x| (x * 8.0).clamp(-1.0, 1.0))
        .collect();

    let mut p = Project::new("Hard Clipped PA QA", FrameRate::Fps23_976);
    let t_rec = p.add_track("Board Feed", TrackKind::ExternalAudio);
    let t_cam = p.add_track("Cam A Clipped", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();

    let rec_pcm = master[0..22 * sr as usize].to_vec();
    let m0 = mem_meta("mem://board.wav", sr, &rec_pcm, 1000);
    let m1 = mem_meta("mem://clipped.mov", sr, &distorted, 1004);
    p.add_clip(t_rec, "board.wav", m0.clone(), compute_bytes_hash(b"board"));
    p.add_clip(t_cam, "clipped.mov", m1.clone(), compute_bytes_hash(b"clipped"));
    dec.insert("mem://board.wav", m0, rec_pcm);
    dec.insert("mem://clipped.mov", m1, distorted);

    let engine = SyncEngine::new(None);
    let cancel = AtomicBool::new(false);
    let metrics = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();

    assert_eq!(metrics.synced_clips, 2);
    let offset = p.clips[1].timeline_offset_seconds - p.clips[0].timeline_offset_seconds;
    let err_ms = (offset - 4.125).abs() * 1000.0;
    assert!(err_ms < 1.5, "clipped audio error too high: {err_ms:.3} ms");
}

#[test]
fn rejects_unrelated_identical_bpm_metronome_tracks() {
    let sr = 8_000u32;
    let dur_sec = 20;
    let n = sr as usize * dur_sec;

    // Two unrelated tracks that both have an identical 120 BPM periodic click (0.5s period)
    // plus completely independent speech/room audio. PSR must reject the periodic false peak!
    let make_beat = |seed: u64| -> Vec<f32> {
        let mut base = synth_speech_like(sr, dur_sec as f64, seed);
        for beat in 0..(dur_sec * 2) {
            let idx = beat * (sr as usize / 2);
            for k in 0..40 {
                if idx + k < n {
                    let decay = (-(k as f32) / 10.0).exp();
                    base[idx + k] = (base[idx + k] * 0.4 + 0.55 * decay).clamp(-1.0, 1.0);
                }
            }
        }
        base
    };

    let track_a = make_beat(555);
    let track_b = make_beat(99999);

    let mut p = Project::new("Periodic Metronome QA", FrameRate::Fps24);
    let t0 = p.add_track("Room 1", TrackKind::Camera);
    let t1 = p.add_track("Room 2", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();

    let m0 = mem_meta("mem://r1.mov", sr, &track_a, 1000);
    let m1 = mem_meta("mem://r2.mov", sr, &track_b, 5000);
    p.add_clip(t0, "r1.mov", m0.clone(), compute_bytes_hash(b"r1"));
    p.add_clip(t1, "r2.mov", m1.clone(), compute_bytes_hash(b"r2"));
    dec.insert("mem://r1.mov", m0, track_a);
    dec.insert("mem://r2.mov", m1, track_b);

    let engine = SyncEngine::new(None);
    let cancel = AtomicBool::new(false);
    let metrics = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();

    assert_eq!(
        metrics.synced_clips, 0,
        "unrelated periodic beats should not false-match"
    );
    assert_eq!(metrics.unmatched_clips, 2);
}

#[test]
fn incremental_late_sd_card_resync_reuses_cache_and_pins_locked_clip() {
    let tmp = std::env::temp_dir().join(format!("resolve_sync_inc_qa_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    let cache = DiskCache::open(&tmp).unwrap();
    let engine = SyncEngine::new(Some(cache));

    let sr = 8_000u32;
    let master = synth_speech_like(sr, 90.0, 404);
    let mut p = Project::new("Incremental Card QA", FrameRate::Fps23_976);
    let t_rec = p.add_track("Zoom", TrackKind::ExternalAudio);
    let t_cam_a = p.add_track("Cam A", TrackKind::Camera);
    let t_cam_b = p.add_track("Cam B (Late Card)", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();

    // Initial ingest: 1 master recorder + 4 Cam A clips
    let rec_pcm = master[0..85 * sr as usize].to_vec();
    let rm = mem_meta("mem://zoom.wav", sr, &rec_pcm, 1000);
    p.add_clip(t_rec, "zoom.wav", rm.clone(), compute_bytes_hash(b"zoom"));
    dec.insert("mem://zoom.wav", rm, rec_pcm);

    for k in 0..4 {
        let start_s = 5.0 + k as f64 * 18.0;
        let pcm = master[(start_s * sr as f64) as usize..((start_s + 12.0) * sr as f64) as usize].to_vec();
        let path = format!("mem://cam_a_{k}.mov");
        let meta = mem_meta(&path, sr, &pcm, 1000 + start_s as i64);
        p.add_clip(t_cam_a, format!("A{k}.mov"), meta.clone(), compute_bytes_hash(path.as_bytes()));
        dec.insert(path, meta, pcm);
    }

    let cancel = AtomicBool::new(false);
    let m1 = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();
    assert_eq!(m1.cache_misses, 5);
    assert_eq!(m1.synced_clips, 5);

    // Editor locks Zoom at explicit timeline offset 200.0s, then drops Cam B's late SD card (3 clips)
    p.clips[0].timeline_offset_seconds = 200.0;
    p.clips[0].locked = true;

    let late_starts = [10.5, 34.25, 60.75];
    for (k, &start_s) in late_starts.iter().enumerate() {
        let pcm = master[(start_s * sr as f64) as usize..((start_s + 14.0) * sr as f64) as usize].to_vec();
        let path = format!("mem://cam_b_{k}.mov");
        let meta = mem_meta(&path, sr, &pcm, 1000 + start_s as i64);
        p.add_clip(t_cam_b, format!("B{k}.mov"), meta.clone(), compute_bytes_hash(path.as_bytes()));
        dec.insert(path, meta, pcm);
    }

    let m2 = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();
    assert_eq!(m2.cache_hits, 5, "original 5 clips should hit disk cache");
    assert_eq!(m2.cache_misses, 3, "only the 3 late-card clips should decode");
    assert_eq!(m2.islands_found, 1);
    assert!((p.clips[0].timeline_offset_seconds - 200.0).abs() < 1e-6);

    for (k, &start_s) in late_starts.iter().enumerate() {
        let clip = &p.clips[5 + k];
        let expected = 200.0 + start_s;
        let err_ms = (clip.timeline_offset_seconds - expected).abs() * 1000.0;
        assert!(err_ms < 1.5, "late clip B{k} error {err_ms:.3} ms");
    }

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn cancellation_aborts_sync_cleanly() {
    let sr = 8_000u32;
    let pcm = synth_speech_like(sr, 10.0, 7);
    let mut p = Project::new("Cancel QA", FrameRate::Fps24);
    let t0 = p.add_track("Cam A", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();
    let m0 = mem_meta("mem://a.mov", sr, &pcm, 100);
    p.add_clip(t0, "a.mov", m0.clone(), compute_bytes_hash(b"a"));
    dec.insert("mem://a.mov", m0, pcm);

    let cancel = AtomicBool::new(true);
    let engine = SyncEngine::new(None);
    let err = engine
        .sync_project(&mut p, &dec, &cancel, |_| {
            cancel.store(true, Ordering::Relaxed);
        })
        .expect_err("expected SyncError::Cancelled");
    assert!(matches!(err, SyncError::Cancelled));
}

#[test]
fn conform_drifted_wav_eliminates_clock_drift_on_disk() {
    let tmp = std::env::temp_dir().join(format!("resolve_sync_drift_wav_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).unwrap();

    let sr = 8_000u32;
    let dur_sec = 200.0;
    let master = synth_speech_like(sr, dur_sec + 1.0, 808);

    // Synthesize a secondary WAV whose clock runs +40 ppm fast (so its samples cover slightly
    // more real time -> measured drift relative to master is ~ -40 ppm).
    let n_out = (sr as f64 * dur_sec) as usize;
    let rate_scale = 1.0 + 40.0e-6;
    let drifted: Vec<f32> = (0..n_out)
        .map(|i| {
            let pos = i as f64 * rate_scale;
            let idx = pos.floor() as usize;
            let frac = (pos - idx as f64) as f32;
            let a = master.get(idx).copied().unwrap_or(0.0);
            let b = master.get(idx + 1).copied().unwrap_or(a);
            a + (b - a) * frac
        })
        .collect();

    let in_wav = tmp.join("drifted_stereo.wav");
    let out_wav = tmp.join("conformed_stereo.wav");
    {
        let spec = hound::WavSpec {
            channels: 2,
            sample_rate: sr,
            bits_per_sample: 32,
            sample_format: hound::SampleFormat::Float,
        };
        let mut w = hound::WavWriter::create(&in_wav, spec).unwrap();
        for &s in &drifted {
            w.write_sample(s).unwrap();
            w.write_sample(s * 0.8).unwrap();
        }
        w.finalize().unwrap();
    }

    let ref_slice = &master[..n_out];
    let before = sync_dsp::measure_clock_drift(ref_slice, &drifted, sr, 0.0, 120.0, 8.0)
        .expect("should detect ~40 ppm drift before conform");
    assert!(
        (before.ppm.abs() - 40.0).abs() < 3.0,
        "expected ~40 ppm drift before conform, got {:.2} ppm",
        before.ppm
    );

    // Clip B's signed_ppm relative to reference A is `-before.ppm` (matches DriftWarning.ppm).
    sync_engine::conform_drifted_wav(&in_wav, &out_wav, -before.ppm).unwrap();

    // Decode conformed WAV via WavMediaDecoder and verify residual drift is < 2.0 ppm
    let decoder = sync_engine::WavMediaDecoder;
    let conformed_mono = decoder.decode_mono_pcm(&out_wav, sr).unwrap();
    let after = sync_dsp::measure_clock_drift(ref_slice, &conformed_mono, sr, 0.0, 120.0, 8.0)
        .expect("should still correlate strongly after conform");
    assert!(
        after.ppm.abs() < 2.0,
        "residual drift after WAV conform too high: {:.2} ppm",
        after.ppm
    );

    let _ = std::fs::remove_dir_all(&tmp);
}

#[test]
fn deep_bad_audio_rescues_phase_scrambled_cathedral_reverb_and_marks_low_confidence() {
    let sr = 8_000u32;
    let total_sec = 32.0;
    let n = (sr as f64 * total_sec) as usize;

    // Synthesize rhythmic speech bursts (clear 4-band energy modulation)
    let mut seed = 0xCAFE_BABEu64;
    let mut next_u = || -> f32 {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        ((seed >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0
    };
    let mut master = vec![0.0f32; n];
    let mut cursor = 0usize;
    while cursor < n {
        let dur = ((next_u() * 0.5 + 0.5) * 0.30 * sr as f32) as usize + (sr as usize / 16);
        let pause = ((next_u() * 0.5 + 0.5) * 0.25 * sr as f32) as usize + (sr as usize / 20);
        let f1 = 420.0 + (next_u() * 0.5 + 0.5) * 850.0;
        let f2 = 1350.0 + (next_u() * 0.5 + 0.5) * 1450.0;
        let amp = 0.45 + (next_u() * 0.5 + 0.5) * 0.45;
        let end = (cursor + dur).min(n);
        for (k, sample) in master[cursor..end].iter_mut().enumerate() {
            let t = k as f32 / sr as f32;
            let win = (PI * k as f32 / dur.max(1) as f32).sin();
            *sample = amp
                * win
                * (0.45 * (2.0 * PI * f1 * t).sin()
                    + 0.35 * (2.0 * PI * f2 * t).sin()
                    + 0.30 * next_u());
        }
        cursor = (end + pause).min(n);
    }

    // Distant camera scratch mic in a reverberant cathedral:
    // Independent random-phase carrier modulated by the exact same multi-band speech envelope,
    // smeared with exponential reverb reflections + room noise. Because sample-level waveform phase
    // is completely decorrelated, GCC-PHAT cannot lock — 4-band zero-phase envelope rescue must lock it!
    let true_offset_sec = 5.40;
    let start_b = (true_offset_sec * sr as f64) as usize;
    let len_b = (22.0 * sr as f64) as usize;
    // Measure local RMS envelope of master on a 10 ms sliding window and modulate an independent carrier
    let mut reverb = vec![0.0f32; len_b];
    let mut env_smooth = 0.0f32;
    let mut ph_a = 0.0f32;
    let mut ph_b = 0.0f32;
    for i in 0..len_b {
        let abs_m = master[start_b + i].abs();
        env_smooth = 0.94 * env_smooth + 0.06 * abs_m;
        // Independent carrier phase/frequencies (zero phase coherence with master!)
        ph_a += 2.0 * PI * 710.0 / sr as f32;
        ph_b += 2.0 * PI * 1890.0 / sr as f32;
        let diffused = env_smooth * (0.4 * ph_a.sin() + 0.35 * ph_b.sin() + 0.85 * next_u());
        let tail = if i >= 160 { reverb[i - 160] * 0.32 } else { 0.0 };
        reverb[i] = (diffused + tail + 0.03 * next_u()).clamp(-0.95, 0.95);
    }

    let mut p = Project::new("Cathedral Reverb QA", FrameRate::Fps23_976);
    p.config.sync_mode = SyncMode::DeepBadAudio;
    let t_rec = p.add_track("Lav Recorder", TrackKind::ExternalAudio);
    let t_cam = p.add_track("Back-of-Church Cam", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();

    let m0 = mem_meta("mem://lav.wav", sr, &master, 10_000);
    let m1 = mem_meta("mem://reverb_cam.mov", sr, &reverb, 10_005);
    p.add_clip(t_rec, "lav.wav", m0.clone(), compute_bytes_hash(b"lav_reverb"));
    p.add_clip(
        t_cam,
        "reverb_cam.mov",
        m1.clone(),
        compute_bytes_hash(b"reverb_cam"),
    );
    dec.insert("mem://lav.wav", m0, master);
    dec.insert("mem://reverb_cam.mov", m1, reverb);

    let engine = SyncEngine::new(None);
    let cancel = AtomicBool::new(false);
    let metrics = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();

    assert_eq!(metrics.synced_clips, 2, "reverb clip should be rescued");
    assert_eq!(metrics.unmatched_clips, 0);
    let offset = p.clips[1].timeline_offset_seconds - p.clips[0].timeline_offset_seconds;
    let err_ms = (offset - true_offset_sec).abs() * 1000.0;
    assert!(
        err_ms < 25.0,
        "zero-phase reverb sync error too high: {err_ms:.1} ms (got {offset:.4}s vs {true_offset_sec:.4}s)"
    );
    // Zero-phase rescued clip must be flagged Low confidence (amber spot-check indicator)
    assert!(
        matches!(
            p.clips[1].status,
            SyncStatus::Synced {
                confidence: SyncConfidence::Low,
                ..
            }
        ),
        "expected SyncConfidence::Low for zero-phase rescued clip, got {:?}",
        p.clips[1].status
    );
}

#[test]
fn rescues_windy_quiet_scratch_mic_via_speech_active_windows_and_agc() {
    let sr = 8_000u32;
    let n_master = sr as usize * 30;
    // Mostly quiet master with a clean speech burst in the middle (12s..17s)
    let mut master = vec![0.0f32; n_master];
    let speech = synth_speech_like(sr, 5.0, 9001);
    master[12 * sr as usize..17 * sr as usize].copy_from_slice(&speech);

    // Camera clip starts at +3.25s, has -24 dB quiet speech + loud <120 Hz outdoor wind gusts elsewhere
    let true_offset_sec = 3.25;
    let start_b = (true_offset_sec * sr as f64) as usize;
    let len_b = sr as usize * 22;
    let mut cam = vec![0.0f32; len_b];
    for i in 0..len_b {
        let t = i as f32 / sr as f32;
        let wind = if !(8.5..14.0).contains(&t) {
            0.70 * (2.0 * PI * 42.0 * t).sin() + 0.35 * (2.0 * PI * 75.0 * t).sin()
        } else {
            0.12 * (2.0 * PI * 50.0 * t).sin()
        };
        cam[i] = (master[start_b + i] * 0.06 + wind).clamp(-0.95, 0.95);
    }

    let mut p = Project::new("Windy Vows QA", FrameRate::Fps23_976);
    let t_rec = p.add_track("Lapel", TrackKind::ExternalAudio);
    let t_cam = p.add_track("Outdoor Cam", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();

    let m0 = mem_meta("mem://lapel.wav", sr, &master, 20_000);
    let m1 = mem_meta("mem://windy.mov", sr, &cam, 20_003);
    p.add_clip(t_rec, "lapel.wav", m0.clone(), compute_bytes_hash(b"lapel_wind"));
    p.add_clip(t_cam, "windy.mov", m1.clone(), compute_bytes_hash(b"windy_cam"));
    dec.insert("mem://lapel.wav", m0, master);
    dec.insert("mem://windy.mov", m1, cam);

    let engine = SyncEngine::new(None);
    let cancel = AtomicBool::new(false);
    let metrics = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();

    assert_eq!(metrics.synced_clips, 2, "windy quiet clip should sync cleanly");
    let offset = p.clips[1].timeline_offset_seconds - p.clips[0].timeline_offset_seconds;
    let err_ms = (offset - true_offset_sec).abs() * 1000.0;
    assert!(err_ms < 2.0, "windy scratch mic sync error too high: {err_ms:.3} ms");
}

#[test]
fn creation_timestamp_breaks_ties_on_repeating_audio_loops() {
    let sr = 8_000u32;
    // Build a 40s master containing an identical 10s audio phrase repeated at t=5s and t=25s
    let phrase = synth_speech_like(sr, 10.0, 4242);
    let mut master = vec![0.0f32; sr as usize * 40];
    master[5 * sr as usize..15 * sr as usize].copy_from_slice(&phrase);
    master[25 * sr as usize..35 * sr as usize].copy_from_slice(&phrase);

    // Slightly noise-corrupted camera clip matching the SECOND occurrence (t=25s),
    // with creation timestamp confirming +25s relative to master.
    let mut seed = 12345u64;
    let cam: Vec<f32> = phrase
        .iter()
        .map(|&x| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            let n = ((seed >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0;
            (x * 0.25 + 0.08 * n).clamp(-0.95, 0.95)
        })
        .collect();

    let mut p = Project::new("Repeating Chorus QA", FrameRate::Fps24);
    // Force Pass 2 rescue to evaluate both repeating occurrences (t=5s and t=25s) and tie-break via timestamp
    p.config.min_landmark_votes = 9999;
    let t_rec = p.add_track("DJ Board", TrackKind::ExternalAudio);
    let t_cam = p.add_track("Dancefloor Cam", TrackKind::Camera);
    let mut dec = InMemoryDecoder::new();

    let m0 = mem_meta("mem://dj.wav", sr, &master, 30_000);
    let m1 = mem_meta("mem://cam_repeat.mov", sr, &cam, 30_025);
    p.add_clip(t_rec, "dj.wav", m0.clone(), compute_bytes_hash(b"dj_repeat"));
    p.add_clip(
        t_cam,
        "cam_repeat.mov",
        m1.clone(),
        compute_bytes_hash(b"cam_repeat"),
    );
    dec.insert("mem://dj.wav", m0, master);
    dec.insert("mem://cam_repeat.mov", m1, cam);

    let engine = SyncEngine::new(None);
    let cancel = AtomicBool::new(false);
    let metrics = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();

    assert_eq!(metrics.synced_clips, 2);
    let offset = p.clips[1].timeline_offset_seconds - p.clips[0].timeline_offset_seconds;
    let err_ms = (offset - 25.0).abs() * 1000.0;
    assert!(
        err_ms < 5.0,
        "expected timestamp tie-breaker to pick 25.0s occurrence, got {offset:.4}s (err {err_ms:.1} ms)"
    );
}

#[test]
fn v091_cold_and_warm_cache_produce_identical_offsets() {
    let sr = 8_000u32;
    let master = synth_speech_like(sr, 25.0, 9090);
    let true_offset = 6.25f64;
    let s0 = (true_offset * sr as f64) as usize;
    let s1 = s0 + (8.0 * sr as f64) as usize;
    let cam = master[s0..s1].to_vec();

    let tmp = std::env::temp_dir().join(format!("resolvesync_cache_eq_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);

    let run_once = || {
        let mut p = Project::new("Cache Eq", FrameRate::Fps24);
        let t_rec = p.add_track("Zoom", TrackKind::ExternalAudio);
        let t_cam = p.add_track("Cam A", TrackKind::Camera);
        let mut dec = InMemoryDecoder::new();
        let m0 = mem_meta("mem://zoom_eq.wav", sr, &master, 10_000);
        let m1 = mem_meta("mem://cam_eq.mov", sr, &cam, 10_006);
        p.add_clip(t_rec, "zoom_eq.wav", m0.clone(), compute_bytes_hash(b"zoom_eq"));
        p.add_clip(t_cam, "cam_eq.mov", m1.clone(), compute_bytes_hash(b"cam_eq"));
        dec.insert("mem://zoom_eq.wav", m0, master.clone());
        dec.insert("mem://cam_eq.mov", m1, cam.clone());
        let cache = sync_cache::DiskCache::open(&tmp).unwrap();
        let engine = SyncEngine::new(Some(cache));
        let cancel = AtomicBool::new(false);
        let metrics = engine.sync_project(&mut p, &dec, &cancel, |_| {}).unwrap();
        (
            metrics.cache_hits,
            p.clips[1].timeline_offset_seconds - p.clips[0].timeline_offset_seconds,
        )
    };

    let (hits_cold, off_cold) = run_once();
    let (hits_warm, off_warm) = run_once();
    let _ = std::fs::remove_dir_all(&tmp);

    assert_eq!(hits_cold, 0);
    assert!(hits_warm >= 2, "expected warm cache hits, got {hits_warm}");
    assert!((off_cold - true_offset).abs() < 0.005);
    assert!(
        (off_cold - off_warm).abs() < 1e-6,
        "cold ({off_cold}) vs warm ({off_warm}) cache mismatch"
    );
}

