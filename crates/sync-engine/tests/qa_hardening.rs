use std::f32::consts::PI;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use sync_cache::{compute_bytes_hash, DiskCache};
use sync_engine::{InMemoryDecoder, MediaDecoder, SyncEngine, SyncError};
use sync_model::{FrameRate, MediaMetadata, Project, SyncStatus, TrackKind};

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
