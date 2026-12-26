use std::path::PathBuf;
use sync_interchange::{
    build_aaf_export_plan, export_fcpxml, parse_fcpxml, validate_aaf_plan_native, AafExportOptions,
    FcpXmlExportOptions, FcpXmlTimelineMode,
};
use sync_model::{ClipId, DriftWarning, FrameRate, MediaMetadata, Project, TrackKind};

#[test]
fn roundtrips_all_broadcast_frame_rates_and_drop_frame() {
    let matrix = [
        (FrameRate::Fps23_976, false, "1001/24000s", "NDF"),
        (FrameRate::Fps24, false, "1/24s", "NDF"),
        (FrameRate::Fps25, false, "1/25s", "NDF"),
        (FrameRate::Fps29_97, true, "1001/30000s", "DF"),
        (FrameRate::Fps30, false, "1/30s", "NDF"),
        (FrameRate::Fps50, false, "1/50s", "NDF"),
        (FrameRate::Fps59_94, true, "1001/60000s", "DF"),
        (FrameRate::Fps60, false, "1/60s", "NDF"),
    ];

    for (fps, drop_frame, expected_fd, expected_tc_fmt) in matrix {
        let mut p = Project::new(format!("Matrix {fps:?}"), fps);
        let cam = p.add_track("Cam A", TrackKind::Camera);
        let rec = p.add_track("Zoom", TrackKind::ExternalAudio);
        let c0 = p.add_clip(
            cam,
            "ClipA.mov",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/ClipA.mov"),
                file_size: 1000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 12.0,
                frame_rate: Some(fps),
                start_timecode: None,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
            },
            "ha".into(),
        );
        let c1 = p.add_clip(
            rec,
            "Zoom.wav",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/Zoom.wav"),
                file_size: 2000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 20.0,
                frame_rate: None,
                start_timecode: None,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
            },
            "hz".into(),
        );
        p.clips[c0.0 as usize].timeline_offset_seconds = 2.0;
        p.clips[c1.0 as usize].timeline_offset_seconds = 0.0;

        let opts = FcpXmlExportOptions {
            drop_frame,
            ..Default::default()
        };
        let xml = export_fcpxml(&p, &opts).unwrap();
        assert!(
            xml.contains(&format!("frameDuration=\"{expected_fd}\"")),
            "missing frameDuration {expected_fd} for {fps:?}"
        );
        assert!(
            xml.contains(&format!("tcFormat=\"{expected_tc_fmt}\"")),
            "missing tcFormat {expected_tc_fmt} for {fps:?}"
        );

        let parsed = parse_fcpxml(&xml).unwrap();
        assert_eq!(parsed.timeline_fps, fps);
        assert_eq!(parsed.clips.len(), 2);

        // Validate linked-media AAF plan across the real C++ shim ABI for every frame rate!
        let aaf_plan = build_aaf_export_plan(
            &p,
            &AafExportOptions {
                drop_frame,
                ..Default::default()
            },
        );
        validate_aaf_plan_native(&aaf_plan).expect("C++ AAF validation failed");
    }
}

#[test]
fn preserves_xml_special_chars_and_four_identical_card_filenames() {
    let mut p = Project::new("A&B \"Ceremony\" <Main>", FrameRate::Fps23_976);
    let paths = [
        "/Volumes/Card A & B/C0001.MP4",
        "/Volumes/Cam \"2\"/C0001.MP4",
        "/Volumes/Shoot <Final>/C0001.MP4",
        "/Volumes/Audio's #1/C0001.MP4",
    ];

    for (idx, path_str) in paths.iter().enumerate() {
        let tid = p.add_track(format!("Cam {}", idx + 1), TrackKind::Camera);
        let cid = p.add_clip(
            tid,
            "C0001.MP4",
            MediaMetadata {
                path: PathBuf::from(path_str),
                file_size: 1000 + idx as u64,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 15.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
            },
            format!("unique_hash_{idx}"),
        );
        p.clips[cid.0 as usize].timeline_offset_seconds = idx as f64 * 1.5;
    }

    let xml = export_fcpxml(&p, &FcpXmlExportOptions::default()).unwrap();
    let parsed = parse_fcpxml(&xml).unwrap();
    assert_eq!(parsed.name, "A&B \"Ceremony\" <Main>");
    assert_eq!(parsed.clips.len(), 4);
    for (idx, expected) in paths.iter().enumerate() {
        assert_eq!(parsed.clips[idx].media.path, PathBuf::from(expected));
    }

    // Also verify all 4 identical filenames get distinct UMIDs & pass C++ AAF validation
    let plan = build_aaf_export_plan(&p, &AafExportOptions::default());
    validate_aaf_plan_native(&plan).unwrap();
}

#[test]
fn parses_resolve_multi_gap_and_nonzero_tcstart_sequence() {
    let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>
<fcpxml version="1.10">
  <resources>
    <format id="r1" name="FFVideoFormat1080p2398" frameDuration="1001/24000s" width="1920" height="1080"/>
    <asset id="r2" name="A001.MOV" start="0s" duration="240240/24000s" hasVideo="1" format="r1" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">
      <media-rep kind="original-media" src="file:///Volumes/Shoot/A001.MOV"/>
    </asset>
    <asset id="r3" name="A002.MOV" start="0s" duration="240240/24000s" hasVideo="1" format="r1" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">
      <media-rep kind="original-media" src="file:///Volumes/Shoot/A002.MOV"/>
    </asset>
  </resources>
  <library>
    <event name="Resolve">
      <project name="NonZero TCStart">
        <sequence format="r1" duration="60s" tcStart="3600s" tcFormat="NDF">
          <spine>
            <gap name="Gap 1" offset="3600s" start="0s" duration="20s">
              <asset-clip ref="r2" lane="1" offset="5s" name="A001.MOV" start="0s" duration="10s"/>
            </gap>
            <gap name="Gap 2" offset="3620s" start="0s" duration="20s">
              <asset-clip ref="r3" lane="1" offset="4s" name="A002.MOV" start="0s" duration="10s"/>
            </gap>
          </spine>
        </sequence>
      </project>
    </event>
  </library>
</fcpxml>"#;

    let parsed = parse_fcpxml(xml).unwrap();
    assert_eq!(parsed.clips.len(), 2);
    assert!((parsed.clips[0].timeline_offset_seconds - 5.0).abs() < 1e-6);
    // Second gap starts at 3620s - 3600s = 20s, plus child offset 4s = 24s
    assert!((parsed.clips[1].timeline_offset_seconds - 24.0).abs() < 1e-6);
}

#[test]
fn exports_native_multicam_clip_with_angles_gaps_and_master_audio_source() {
    let mut p = Project::new("Wedding Ceremony", FrameRate::Fps23_976);
    let cam_a = p.add_track("Cam A (Wide)", TrackKind::Camera);
    let cam_b = p.add_track("Cam B (Tight)", TrackKind::Camera);
    let rec = p.add_track("Zoom F3 Master", TrackKind::ExternalAudio);
    p.tracks[cam_a.0 as usize].mute_scratch_audio_on_export = true;

    let make_meta = |path: &str, dur: f64, is_video: bool| MediaMetadata {
        path: PathBuf::from(path),
        file_size: 4096,
        sample_rate: 48_000,
        channels: 2,
        duration_seconds: dur,
        frame_rate: if is_video {
            Some(FrameRate::Fps23_976)
        } else {
            None
        },
        start_timecode: None,
        creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
    };

    // Cam A has two stop-start takes with a 15s gap between them
    let a1 = p.add_clip(cam_a, "A001.MOV", make_meta("/Volumes/CardA/A001.MOV", 10.0, true), "ha1".into());
    let a2 = p.add_clip(cam_a, "A002.MOV", make_meta("/Volumes/CardA/A002.MOV", 12.0, true), "ha2".into());
    // Cam B starts 5s in
    let b1 = p.add_clip(cam_b, "B001.MOV", make_meta("/Volumes/CardB/B001.MOV", 20.0, true), "hb1".into());
    // Zoom runs continuously from 0s for 40s
    let z1 = p.add_clip(rec, "ZOOM001.WAV", make_meta("/Volumes/Zoom/ZOOM001.WAV", 40.0, false), "hz1".into());

    p.clips[a1.0 as usize].timeline_offset_seconds = 0.0;
    p.clips[a2.0 as usize].timeline_offset_seconds = 25.0;
    p.clips[b1.0 as usize].timeline_offset_seconds = 5.0;
    p.clips[z1.0 as usize].timeline_offset_seconds = 0.0;

    let xml = export_fcpxml(
        &p,
        &FcpXmlExportOptions {
            timeline_mode: FcpXmlTimelineMode::NativeMulticam,
            ..Default::default()
        },
    )
    .unwrap();

    assert!(xml.contains("<media id=\"rMC\" name=\"Wedding Ceremony (Multicam)\""));
    assert!(xml.contains("<multicam format=\"r1\" tcStart=\"0s\" tcFormat=\"NDF\">"));
    assert!(xml.contains("<mc-angle name=\"Cam A (Wide)\" angleID=\"angle_0\">"));
    assert!(xml.contains("<mc-angle name=\"Cam B (Tight)\" angleID=\"angle_1\">"));
    assert!(xml.contains("<mc-angle name=\"Zoom F3 Master\" angleID=\"angle_2\">"));
    // Gap inside Cam A between A001 (ends ~10s) and A002 (starts 25s), and leading 5s gap on Cam B
    assert!(xml.contains("<gap name=\"Gap\""));
    // Active video = first camera angle (angle_0), active audio = external recorder angle (angle_2)
    assert!(xml.contains("<mc-clip ref=\"rMC\""));
    assert!(xml.contains("<mc-source angleID=\"angle_0\" srcEnable=\"video\"/>"));
    assert!(xml.contains("<mc-source angleID=\"angle_2\" srcEnable=\"audio\"/>"));
    // Camera scratch audio muted cleanly via -96dB without disabling video
    assert!(xml.contains("<adjust-volume amount=\"-96dB\"/>"));
    assert!(!xml.contains("lane=\""));
}

#[test]
fn exports_timemap_drift_conform_for_drifted_clip() {
    let mut p = Project::new("Drift Conform Test", FrameRate::Fps23_976);
    let rec_master = p.add_track("Zoom Master", TrackKind::ExternalAudio);
    let rec_drifted = p.add_track("Tascam Backup", TrackKind::ExternalAudio);

    let c_master = p.add_clip(
        rec_master,
        "Zoom.wav",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Audio/Zoom.wav"),
            file_size: 100_000,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 600.0,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
        },
        "hm".into(),
    );
    let c_drift = p.add_clip(
        rec_drifted,
        "Tascam.wav",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Audio/Tascam.wav"),
            file_size: 100_000,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 600.0,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
        },
        "hd".into(),
    );
    p.clips[c_master.0 as usize].timeline_offset_seconds = 0.0;
    p.clips[c_drift.0 as usize].timeline_offset_seconds = 0.0;
    p.clips[c_drift.0 as usize].drift_warning = Some(DriftWarning {
        ppm: -35.0,
        estimated_slip_ms: 21.0,
        estimated_slip_frames: 0.503,
        reference_clip_id: ClipId(0),
    });

    // When apply_drift_correction = true, Tascam gets stretched by +35 ppm (600.0s -> 600.021s)
    // via a linear <timeMap> and a DRIFT CONFORMED marker.
    let xml = export_fcpxml(
        &p,
        &FcpXmlExportOptions {
            apply_drift_correction: true,
            ..Default::default()
        },
    )
    .unwrap();

    assert!(xml.contains("<timeMap>"), "expected <timeMap> in XML:\n{xml}");
    assert!(
        xml.contains("<timept time=\"0s\" value=\"0s\" interp=\"linear\"/>"),
        "missing start timept"
    );
    assert!(
        xml.contains("<timept time=\"600021/1000s\" value=\"600s\" interp=\"linear\"/>"),
        "expected exact +35ppm stretched timept (600021/1000s -> 600s) in XML:\n{xml}"
    );
    assert!(
        xml.contains("DRIFT CONFORMED: Tascam.wav (-35.0 ppm"),
        "missing DRIFT CONFORMED marker"
    );

    // When apply_drift_correction = false, no <timeMap> is emitted and marker stays DRIFT WARNING
    let xml_warn_only = export_fcpxml(
        &p,
        &FcpXmlExportOptions {
            apply_drift_correction: false,
            ..Default::default()
        },
    )
    .unwrap();
    assert!(!xml_warn_only.contains("<timeMap>"));
    assert!(xml_warn_only.contains("DRIFT WARNING: Tascam.wav (-35.0 ppm"));
}

#[test]
fn parses_resolve_nested_clip_video_audio_without_merging_lanes_or_duplicating_scratch() {
    let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>
<fcpxml version="1.10">
  <resources>
    <format id="r1" name="FFVideoFormat1080p2398" frameDuration="1001/24000s" width="1920" height="1080"/>
    <asset id="r2" name="Cam1.MP4" start="0s" duration="240240/24000s" hasVideo="1" format="r1" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">
      <media-rep kind="original-media" src="file:///Volumes/SSD/Cam1/C0001.MP4"/>
    </asset>
    <asset id="r3" name="Cam2.MP4" start="0s" duration="240240/24000s" hasVideo="1" format="r1" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">
      <media-rep kind="original-media" src="file:///Volumes/SSD/Cam2/C0001.MP4"/>
    </asset>
    <asset id="r4" name="Zoom.WAV" start="0s" duration="480000/48000s" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">
      <media-rep kind="original-media" src="file:///Volumes/SSD/Audio/Zoom.WAV"/>
    </asset>
  </resources>
  <library>
    <event name="Timeline 1">
      <project name="Resolve Syncaila Test">
        <sequence format="r1" duration="30s" tcStart="3600s" tcFormat="NDF">
          <spine>
            <clip name="Cam1.MP4" offset="3600s" start="0s" duration="10s">
              <video ref="r2" offset="0s" start="0s" duration="10s">
                <audio ref="r2" lane="-1" offset="0s" start="0s" duration="10s"/>
              </video>
              <clip name="Cam2.MP4" lane="1" offset="2s" start="0s" duration="10s">
                <video ref="r3" offset="0s" start="0s" duration="10s">
                  <audio ref="r3" lane="-1" offset="0s" start="0s" duration="10s"/>
                </video>
              </clip>
              <asset-clip ref="r4" lane="-1" offset="0s" name="Zoom.WAV" start="0s" duration="10s"/>
            </clip>
          </spine>
        </sequence>
      </project>
    </event>
  </library>
</fcpxml>"#;

    let project = sync_interchange::parse_resolve_timeline_xml(xml).unwrap();
    assert_eq!(project.name, "Resolve Syncaila Test");
    // Must produce 2 separate Camera tracks (V1 + V2) + 1 ExternalAudio track (Zoom),
    // NOT merge V2 into V1 and NOT duplicate r2/r3 embedded camera scratch audio!
    assert_eq!(project.tracks.len(), 3);
    assert_eq!(project.tracks[0].kind, TrackKind::Camera);
    assert_eq!(project.tracks[1].kind, TrackKind::Camera);
    assert_eq!(project.tracks[2].kind, TrackKind::ExternalAudio);
    assert_eq!(project.clips.len(), 3);
    assert_eq!(project.clips[0].name, "Cam1.MP4");
    assert_eq!(project.clips[1].name, "Cam2.MP4");
    assert_eq!(project.clips[2].name, "Zoom.WAV");
    assert!((project.clips[1].timeline_offset_seconds - 2.0).abs() < 1e-6);

    // Export as FCP7 XML and auto-parse back through unified parse_resolve_timeline_xml
    let xmeml = sync_interchange::export_xmeml(&project, &sync_interchange::XmemlExportOptions::default()).unwrap();
    let reparsed = sync_interchange::parse_resolve_timeline_xml(&xmeml).unwrap();
    assert_eq!(reparsed.tracks.len(), 3);
    assert_eq!(reparsed.clips.len(), 3);
}
