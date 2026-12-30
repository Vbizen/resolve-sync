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
                ..Default::default()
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
                ..Default::default()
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
                ..Default::default()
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
                ..Default::default()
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
                ..Default::default()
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
                ..Default::default()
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
      <project name="Resolve Multicam Test">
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
    assert_eq!(project.name, "Resolve Multicam Test");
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

#[test]
fn v091_preserves_resolutions_start_tc_and_drop_frame_across_formats() {
    let cases = [
        (3840u32, 2160u32, FrameRate::Fps29_97, true, 7200.0),
        (4096, 2160, FrameRate::Fps24, false, 0.0),
        (1080, 1920, FrameRate::Fps59_94, true, 3600.0),
        (1440, 1440, FrameRate::Fps59_94, false, 1800.0),
    ];

    for (w, h, fps, df, start_tc) in cases {
        let mut p = Project::new(format!("Res {w}x{h}"), fps);
        p.timeline_metadata.width = Some(w);
        p.timeline_metadata.height = Some(h);
        p.timeline_metadata.start_timecode_seconds = Some(start_tc);
        p.timeline_metadata.drop_frame = Some(df);
        p.timeline_metadata.audio_sample_rate = Some(44_100);
        let t = p.add_track("Cam A", TrackKind::Camera);
        p.add_clip(
            t,
            "A001.mov",
            MediaMetadata {
                path: PathBuf::from("/Volumes/Media/A001.mov"),
                file_size: 4096,
                sample_rate: 44_100,
                channels: 2,
                duration_seconds: 12.0,
                frame_rate: Some(fps),
                start_timecode: Some(sync_model::RationalTime::snap_to_frame(start_tc, fps)),
                start_timecode_drop_frame: Some(df),
                ..Default::default()
            },
            "h_res".into(),
        );

        let xmeml = sync_interchange::export_xmeml(
            &p,
            &sync_interchange::XmemlExportOptions::from_project(&p),
        )
        .unwrap();
        let rx = sync_interchange::parse_xmeml(&xmeml).unwrap();
        assert_eq!(rx.timeline_metadata.width, Some(w));
        assert_eq!(rx.timeline_metadata.height, Some(h));
        assert_eq!(rx.timeline_metadata.drop_frame, Some(df));
        assert_eq!(rx.timeline_metadata.audio_sample_rate, Some(44_100));
        assert_eq!(rx.timeline_fps, fps);
        assert!(
            (rx.timeline_metadata.start_timecode_seconds.unwrap() - start_tc).abs() < 0.05,
            "xmeml start TC drift for {w}x{h}"
        );

        let fcpxml = sync_interchange::export_fcpxml(
            &p,
            &sync_interchange::FcpXmlExportOptions::from_project(&p),
        )
        .unwrap();
        let rf = sync_interchange::parse_fcpxml(&fcpxml).unwrap();
        assert_eq!(rf.timeline_metadata.width, Some(w));
        assert_eq!(rf.timeline_metadata.height, Some(h));
        assert_eq!(rf.timeline_metadata.drop_frame, Some(df));
        assert_eq!(rf.timeline_metadata.audio_sample_rate, Some(44_100));
        assert_eq!(rf.timeline_fps, fps);
        assert!(
            (rf.timeline_metadata.start_timecode_seconds.unwrap() - start_tc).abs() < 0.05,
            "fcpxml start TC drift for {w}x{h}"
        );

        let otio = sync_interchange::export_otio(
            &p,
            &sync_interchange::OtioExportOptions::from_project(&p),
        )
        .unwrap();
        let ro = sync_interchange::parse_otio(&otio).unwrap();
        assert_eq!(ro.timeline_metadata.width, Some(w));
        assert_eq!(ro.timeline_metadata.height, Some(h));
        assert_eq!(ro.timeline_metadata.drop_frame, Some(df));
        assert_eq!(ro.timeline_metadata.audio_sample_rate, Some(44_100));
        assert_eq!(ro.timeline_fps, fps);
        assert!(
            (ro.timeline_metadata.start_timecode_seconds.unwrap() - start_tc).abs() < 0.05,
            "otio start TC drift for {w}x{h}"
        );
    }
}

#[test]
fn v091_preserves_trims_multiple_instances_44k_and_multichannel_audio() {
    let mut p = Project::new("Multichannel & Trims", FrameRate::Fps24);
    p.timeline_metadata.audio_sample_rate = Some(44_100);
    let t_cam = p.add_track("Cam A", TrackKind::Camera);
    let t_aud4 = p.add_track("Recorder 4ch", TrackKind::ExternalAudio);
    let t_aud6 = p.add_track("Recorder 6ch", TrackKind::ExternalAudio);
    let t_aud8 = p.add_track("Recorder 8ch", TrackKind::ExternalAudio);

    let shared_path = PathBuf::from("/Volumes/Media/Shared.mov");
    let c1 = p.add_clip(
        t_cam,
        "Shared_Part1",
        MediaMetadata {
            path: shared_path.clone(),
            file_size: 1000,
            sample_rate: 44_100,
            channels: 2,
            duration_seconds: 120.0,
            frame_rate: Some(FrameRate::Fps24),
            ..Default::default()
        },
        "shared".into(),
    );
    p.clips[c1.0 as usize].source_in_seconds = 10.0;
    p.clips[c1.0 as usize].source_duration_seconds = Some(15.0);
    p.clips[c1.0 as usize].timeline_offset_seconds = 0.0;

    let c2 = p.add_clip(
        t_cam,
        "Shared_Part2",
        MediaMetadata {
            path: shared_path,
            file_size: 1000,
            sample_rate: 44_100,
            channels: 2,
            duration_seconds: 120.0,
            frame_rate: Some(FrameRate::Fps24),
            ..Default::default()
        },
        "shared".into(),
    );
    p.clips[c2.0 as usize].source_in_seconds = 45.0;
    p.clips[c2.0 as usize].source_duration_seconds = Some(20.0);
    p.clips[c2.0 as usize].timeline_offset_seconds = 20.0;

    for (track, name, ch) in [(t_aud4, "ch4.wav", 4u16), (t_aud6, "ch6.wav", 6u16), (t_aud8, "ch8.wav", 8u16)] {
        let cid = p.add_clip(
            track,
            name,
            MediaMetadata {
                path: PathBuf::from(format!("/Volumes/Audio/{name}")),
                file_size: 2000,
                sample_rate: 44_100,
                channels: ch,
                duration_seconds: 60.0,
                frame_rate: None,
                ..Default::default()
            },
            format!("h_{name}"),
        );
        p.clips[cid.0 as usize].timeline_offset_seconds = 0.0;
    }

    // XMEML round-trip
    let xmeml = sync_interchange::export_xmeml(&p, &sync_interchange::XmemlExportOptions::from_project(&p)).unwrap();
    let rx = sync_interchange::parse_xmeml(&xmeml).unwrap();
    assert_eq!(rx.clips.len(), 5);
    assert!((rx.clips[0].source_in_seconds - 10.0).abs() < 0.05);
    assert!((rx.clips[0].active_duration_seconds() - 15.0).abs() < 0.05);
    assert!((rx.clips[1].source_in_seconds - 45.0).abs() < 0.05);
    assert!((rx.clips[1].active_duration_seconds() - 20.0).abs() < 0.05);
    assert!((rx.clips[0].media.duration_seconds - 120.0).abs() < 0.1);
    assert!(rx.clips.iter().all(|c| c.media.sample_rate == 44_100));
    let mut rx_ch: Vec<u16> = rx.clips.iter().map(|c| c.media.channels).collect();
    rx_ch.sort();
    assert_eq!(rx_ch, vec![2, 2, 4, 6, 8]);

    // OTIO round-trip
    let otio = sync_interchange::export_otio(&p, &sync_interchange::OtioExportOptions::from_project(&p)).unwrap();
    let ro = sync_interchange::parse_otio(&otio).unwrap();
    assert_eq!(ro.clips.len(), 5);
    assert!(ro.clips.iter().all(|c| c.media.sample_rate == 44_100));
    let mut ro_ch: Vec<u16> = ro.clips.iter().map(|c| c.media.channels).collect();
    ro_ch.sort();
    assert_eq!(ro_ch, vec![2, 2, 4, 6, 8]);

    // FCPXML round-trip
    let fcpxml = sync_interchange::export_fcpxml(&p, &sync_interchange::FcpXmlExportOptions::from_project(&p)).unwrap();
    let rf = sync_interchange::parse_fcpxml(&fcpxml).unwrap();
    assert_eq!(rf.clips.len(), 5);
    assert!(rf.clips.iter().all(|c| c.media.sample_rate == 44_100));
}

#[test]
fn v091_overlapping_clips_keep_exact_positions_without_silent_shift() {
    let mut p = Project::new("Overlap Guard", FrameRate::Fps24);
    let t = p.add_track("Cam A", TrackKind::Camera);
    let c0 = p.add_clip(
        t,
        "Clip1.mov",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/Clip1.mov"),
            file_size: 100,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 10.0,
            frame_rate: Some(FrameRate::Fps24),
            ..Default::default()
        },
        "ov1".into(),
    );
    let c1 = p.add_clip(
        t,
        "Clip2.mov",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/Clip2.mov"),
            file_size: 100,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 10.0,
            frame_rate: Some(FrameRate::Fps24),
            ..Default::default()
        },
        "ov2".into(),
    );
    p.clips[c0.0 as usize].timeline_offset_seconds = 0.0;
    p.clips[c1.0 as usize].timeline_offset_seconds = 4.0; // overlaps Clip1 [0..10]

    // OTIO must preserve 4.0s by placing Clip2 on an overflow track
    let otio = sync_interchange::export_otio(&p, &sync_interchange::OtioExportOptions::from_project(&p)).unwrap();
    let ro = sync_interchange::parse_otio(&otio).unwrap();
    assert_eq!(ro.clips.len(), 2);
    let mut offs: Vec<f64> = ro.clips.iter().map(|c| c.timeline_offset_seconds).collect();
    offs.sort_by(|a, b| a.total_cmp(b));
    assert!((offs[0] - 0.0).abs() < 1e-4);
    assert!((offs[1] - 4.0).abs() < 1e-4, "expected 4.0s preserved, got {}", offs[1]);

    // XMEML must preserve 4.0s without pushing to 10.0s
    let xmeml = sync_interchange::export_xmeml(&p, &sync_interchange::XmemlExportOptions::from_project(&p)).unwrap();
    let rx = sync_interchange::parse_xmeml(&xmeml).unwrap();
    assert_eq!(rx.clips.len(), 2);
    let mut xoffs: Vec<f64> = rx.clips.iter().map(|c| c.timeline_offset_seconds).collect();
    xoffs.sort_by(|a, b| a.total_cmp(b));
    assert!((xoffs[1] - 4.0).abs() < 0.05, "xmeml silently shifted overlap to {}", xoffs[1]);

    // FCPXML must preserve 4.0s via overflow lane
    let fcpxml = sync_interchange::export_fcpxml(&p, &sync_interchange::FcpXmlExportOptions::from_project(&p)).unwrap();
    let rf = sync_interchange::parse_fcpxml(&fcpxml).unwrap();
    assert_eq!(rf.clips.len(), 2);
    let mut foffs: Vec<f64> = rf.clips.iter().map(|c| c.timeline_offset_seconds).collect();
    foffs.sort_by(|a, b| a.total_cmp(b));
    assert!((foffs[1] - 4.0).abs() < 0.05, "fcpxml silently shifted overlap to {}", foffs[1]);
}

#[test]
fn v091_mixed_fps_matrix_preserves_independent_source_and_timeline_rates() {
    let pairs = [
        (FrameRate::Fps59_94, FrameRate::Fps23_976),
        (FrameRate::Fps59_94, FrameRate::Fps24),
        (FrameRate::Fps59_94, FrameRate::Fps29_97),
        (FrameRate::Fps59_94, FrameRate::Fps30),
        (FrameRate::Fps60, FrameRate::Fps23_976),
        (FrameRate::Fps60, FrameRate::Fps24),
        (FrameRate::Fps60, FrameRate::Fps29_97),
        (FrameRate::Fps60, FrameRate::Fps30),
        (FrameRate::Fps23_976, FrameRate::Fps24),
        (FrameRate::Fps24, FrameRate::Fps23_976),
        (FrameRate::Fps25, FrameRate::Fps24),
        (FrameRate::Fps50, FrameRate::Fps25),
        (FrameRate::Fps119_88, FrameRate::Fps23_976),
        (FrameRate::Fps120, FrameRate::Fps24),
    ];

    for (src_fps, tl_fps) in pairs {
        let mut p = Project::new("Mixed FPS", tl_fps);
        let t = p.add_track("Cam A", TrackKind::Camera);
        p.add_clip(
            t,
            "HFR.mov",
            MediaMetadata {
                path: PathBuf::from("/Volumes/Media/HFR.mov"),
                file_size: 4096,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 10.0,
                frame_rate: Some(src_fps),
                ..Default::default()
            },
            "hfr".into(),
        );
        let xml = sync_interchange::export_xmeml(&p, &sync_interchange::XmemlExportOptions::from_project(&p)).unwrap();
        let reparsed = sync_interchange::parse_xmeml(&xml).unwrap();
        assert_eq!(reparsed.timeline_fps, tl_fps);
        assert_eq!(
            reparsed.clips[0].media.frame_rate,
            Some(src_fps),
            "source FPS lost for {src_fps:?} -> {tl_fps:?}"
        );
        assert_eq!(
            reparsed.clips[0].retiming_kind,
            sync_model::RetimingKind::MixedRateNormalSpeed,
            "expected MixedRateNormalSpeed for {src_fps:?} -> {tl_fps:?}"
        );
    }
}

#[test]
fn v091_fcpxml_versions_1_9_through_1_14_and_atomic_write_safety() {
    use sync_interchange::fcpxml::FcpXmlVersion;
    use sync_interchange::validate::{atomic_write_string, validate_exported_output, ExportFormatKind};

    let versions = [
        (FcpXmlVersion::V1_9, "1.9"),
        (FcpXmlVersion::V1_10, "1.10"),
        (FcpXmlVersion::V1_11, "1.11"),
        (FcpXmlVersion::V1_12, "1.12"),
        (FcpXmlVersion::V1_13, "1.13"),
        (FcpXmlVersion::V1_14, "1.14"),
    ];
    let mut p = Project::new("Versions", FrameRate::Fps23_976);
    let t = p.add_track("Cam A", TrackKind::Camera);
    p.add_clip(
        t,
        "A.mov",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/A.mov"),
            file_size: 100,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 10.0,
            frame_rate: Some(FrameRate::Fps23_976),
            ..Default::default()
        },
        "hv".into(),
    );

    for (ver, expected) in versions {
        let mut opts = sync_interchange::FcpXmlExportOptions::from_project(&p);
        opts.version = ver;
        let xml = sync_interchange::export_fcpxml(&p, &opts).unwrap();
        assert!(xml.contains(&format!("version=\"{expected}\"")));
        let report = validate_exported_output(ExportFormatKind::Fcpxml, &xml, &p);
        assert!(!report.has_errors(), "validation errors for FCPXML {expected}: {:?}", report.issues);
        let parsed = sync_interchange::parse_fcpxml(&xml).unwrap();
        assert_eq!(parsed.timeline_metadata.imported_format_version.as_deref(), Some(expected));
    }

    // Verify atomic_write_string replaces cleanly and leaves no .tmp residue
    let tmp_dir = std::env::temp_dir().join(format!("resolvesync_atomic_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp_dir);
    std::fs::create_dir_all(&tmp_dir).unwrap();
    let dest = tmp_dir.join("out.xml");
    std::fs::write(&dest, "ORIGINAL_GOOD_CONTENT").unwrap();
    atomic_write_string(&dest, "UPDATED_CONTENT").unwrap();
    assert_eq!(std::fs::read_to_string(&dest).unwrap(), "UPDATED_CONTENT");
    let entries: Vec<_> = std::fs::read_dir(&tmp_dir).unwrap().collect();
    assert_eq!(entries.len(), 1, "expected no stray temp files");
    let _ = std::fs::remove_dir_all(&tmp_dir);
}

#[test]
fn fcpxml_native_multicam_and_both_modes_pass_structural_validation() {
    use sync_interchange::{
        export_fcpxml, validate_fcpxml_output, ExportFormatKind, FcpXmlExportOptions,
        FcpXmlTimelineMode, FcpXmlVersion,
    };
    use sync_model::{IslandId, RationalTime, SyncConfidence, SyncIsland, SyncStatus};

    let mut p = Project::new("Wedding_Ceremony", FrameRate::Fps23_976);
    p.timeline_metadata.width = Some(3840);
    p.timeline_metadata.height = Some(2160);
    p.timeline_metadata.start_timecode_seconds = Some(3600.0);
    p.timeline_metadata.drop_frame = Some(false);
    p.timeline_metadata.audio_sample_rate = Some(96_000);

    // Cam 1 starts LATE at 180s; Cam 2 starts at 0s -> smart default MUST pick Cam 2!
    let cam1 = p.add_track("Cam A (Late)", TrackKind::Camera);
    let cam2 = p.add_track("Cam B (Early)", TrackKind::Camera);
    let rec1 = p.add_track("Zoom F6", TrackKind::ExternalAudio);
    let rec2 = p.add_track("Tascam DR-40X", TrackKind::ExternalAudio);
    p.tracks[cam1.0 as usize].mute_scratch_audio_on_export = true;
    p.tracks[cam2.0 as usize].mute_scratch_audio_on_export = true;

    let c1 = p.add_clip(
        cam1,
        "A001.MOV",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/CamA/A001.MOV"),
            file_size: 2048,
            sample_rate: 48_000,
            channels: 4,
            duration_seconds: 120.0,
            frame_rate: Some(FrameRate::Fps59_94),
            start_timecode: Some(RationalTime::snap_to_frame(3600.0, FrameRate::Fps59_94)),
            ..Default::default()
        },
        "h_a1".into(),
    );
    p.clips[c1.0 as usize].timeline_offset_seconds = 180.0;
    p.clips[c1.0 as usize].source_in_seconds = 2.0;
    p.clips[c1.0 as usize].source_duration_seconds = Some(60.0);
    p.clips[c1.0 as usize].status = SyncStatus::Synced {
        confidence: SyncConfidence::High,
        z_score: 22.0,
    };

    // Overlapping second clip on Cam A at 200.0s (inside 180..240) -> MUST spawn overflow angle, NEVER shift!
    let c1_ov = p.add_clip(
        cam1,
        "A002_Overlap.MOV",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/CamA/A002.MOV"),
            file_size: 2048,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 30.0,
            frame_rate: Some(FrameRate::Fps23_976),
            ..Default::default()
        },
        "h_a2".into(),
    );
    p.clips[c1_ov.0 as usize].timeline_offset_seconds = 200.0;
    p.clips[c1_ov.0 as usize].status = SyncStatus::Synced {
        confidence: SyncConfidence::High,
        z_score: 19.0,
    };

    // Cam B starts earliest at 0.0s
    let c2 = p.add_clip(
        cam2,
        "B001.MOV",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/CamB/B001.MOV"),
            file_size: 4096,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 260.0,
            frame_rate: Some(FrameRate::Fps23_976),
            ..Default::default()
        },
        "h_b1".into(),
    );
    p.clips[c2.0 as usize].timeline_offset_seconds = 0.0;
    p.clips[c2.0 as usize].status = SyncStatus::Synced {
        confidence: SyncConfidence::High,
        z_score: 25.0,
    };

    // Silent B-roll unmatched clip -> goes into dedicated "Unmatched" angle!
    let c_unmatched = p.add_clip(
        cam2,
        "B099_SilentBRoll.MOV",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/CamB/B099.MOV"),
            file_size: 1024,
            sample_rate: 48_000,
            channels: 0,
            duration_seconds: 15.0,
            frame_rate: Some(FrameRate::Fps23_976),
            ..Default::default()
        },
        "h_b99".into(),
    );
    p.clips[c_unmatched.0 as usize].timeline_offset_seconds = 270.0;
    p.clips[c_unmatched.0 as usize].status = SyncStatus::Unmatched;

    // External Recorder 1: 96 kHz, 6 channels, starts at 10.5s (verifies 96 kHz gap, NOT 48 kHz!)
    let r1 = p.add_clip(
        rec1,
        "ZOOM_F6.WAV",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/Audio/ZOOM_F6.WAV"),
            file_size: 8192,
            sample_rate: 96_000,
            channels: 6,
            duration_seconds: 250.0,
            frame_rate: None,
            ..Default::default()
        },
        "h_r1".into(),
    );
    p.clips[r1.0 as usize].timeline_offset_seconds = 10.5;
    p.clips[r1.0 as usize].status = SyncStatus::Synced {
        confidence: SyncConfidence::High,
        z_score: 30.0,
    };

    // External Recorder 2: 44.1 kHz, 2 channels, starts at 5.25s (verifies 44.1 kHz gap!)
    let r2 = p.add_clip(
        rec2,
        "TASCAM_44K.WAV",
        MediaMetadata {
            path: PathBuf::from("/Volumes/Media/Audio/TASCAM_44K.WAV"),
            file_size: 4096,
            sample_rate: 44_100,
            channels: 2,
            duration_seconds: 255.0,
            frame_rate: None,
            ..Default::default()
        },
        "h_r2".into(),
    );
    p.clips[r2.0 as usize].timeline_offset_seconds = 5.25;
    p.clips[r2.0 as usize].status = SyncStatus::Synced {
        confidence: SyncConfidence::High,
        z_score: 28.0,
    };

    p.islands.push(SyncIsland {
        id: IslandId(0),
        name: "Sync Group 1".into(),
        start_seconds: 0.0,
        duration_seconds: 260.0,
        clip_ids: vec![c1, c1_ov, c2, r1, r2],
        estimated_wall_time_unix: None,
    });

    for mode in [
        FcpXmlTimelineMode::NativeMulticam,
        FcpXmlTimelineMode::BothTimelineAndMulticam,
    ] {
        let mut opts = FcpXmlExportOptions::from_project(&p);
        opts.version = FcpXmlVersion::V1_13;
        opts.timeline_mode = mode;

        let xml = export_fcpxml(&p, &opts).unwrap();
        let report = validate_fcpxml_output(ExportFormatKind::Fcpxml, &xml, &p, mode);
        assert!(
            !report.has_errors(),
            "Multicam validation failed for {mode:?}: {:?}",
            report.issues
        );

        // Smart default camera MUST select Cam B (angle_1, starts at 0s) instead of late Cam A (angle_0, starts at 180s)
        assert!(
            xml.contains("<mc-source angleID=\"angle_1\" srcEnable=\"video\"/>"),
            "Expected earliest camera angle_1 as active video source"
        );
        // Multi-recorder master audio MUST enable BOTH Zoom F6 (angle_2) and Tascam (angle_3)
        assert!(
            xml.contains("<mc-source angleID=\"angle_2\" srcEnable=\"audio\"/>"),
            "Expected Zoom F6 audio angle enabled"
        );
        assert!(
            xml.contains("<mc-source angleID=\"angle_3\" srcEnable=\"audio\"/>"),
            "Expected Tascam audio angle enabled"
        );
        // Overflow angle created for overlapping Cam A clip (zero silent displacement!)
        assert!(xml.contains("angle_0_ov2"), "Expected overflow angle for overlapping clip");
        // Unmatched B-roll stays trailing on its own camera angle (no extra Unmatched track created!)
        assert!(
            !xml.contains("angleID=\"angle_unmatched\""),
            "Should not create extra Unmatched angle by default; unmatched clips trail on their own camera angle"
        );
        assert!(
            xml.contains("B099.MOV"),
            "Expected unmatched B-roll preserved on its camera angle"
        );
        // Exact 96 kHz and 44.1 kHz denominators preserved in audio gaps (not hardcoded 48000!)
        assert!(xml.contains("audioRate=\"96000\""), "Expected 96 kHz asset audioRate");
        assert!(xml.contains("audioRate=\"44100\""), "Expected 44.1 kHz asset audioRate");
        assert!(xml.contains("audioChannels=\"6\""), "Expected 6ch Zoom F6 preserved");
        assert!(xml.contains("audioChannels=\"4\""), "Expected 4ch Cam A preserved");
        // Sync group marker preserved
        assert!(xml.contains("Sync Group 1"), "Expected Sync Group marker preserved");
    }

    // Explicit user override for Primary Camera (Cam A) and Master Audio (Zoom F6 only)
    let mut override_opts = FcpXmlExportOptions::from_project(&p);
    override_opts.timeline_mode = FcpXmlTimelineMode::NativeMulticam;
    override_opts.primary_video_track_id = Some(cam1);
    override_opts.master_audio_track_id = Some(rec1);
    let override_xml = export_fcpxml(&p, &override_opts).unwrap();
    assert!(override_xml.contains("<mc-source angleID=\"angle_0\" srcEnable=\"video\"/>"));
    assert!(override_xml.contains("<mc-source angleID=\"angle_2\" srcEnable=\"audio\"/>"));
    assert!(!override_xml.contains("<mc-source angleID=\"angle_3\" srcEnable=\"audio\"/>"));
    let override_report = validate_fcpxml_output(
        ExportFormatKind::Fcpxml,
        &override_xml,
        &p,
        FcpXmlTimelineMode::NativeMulticam,
    );
    assert!(!override_report.has_errors(), "{:?}", override_report.issues);
}

#[test]
fn stress_1000_clips_all_formats_and_resolutions_validate_cleanly() {
    use sync_interchange::{
        build_aaf_export_plan, export_fcpxml, export_otio, export_xmeml, validate_exported_output,
        validate_fcpxml_output, AafExportOptions, ExportFormatKind, FcpXmlExportOptions,
        FcpXmlTimelineMode, OtioExportOptions, XmemlExportOptions,
    };
    use sync_model::{SyncConfidence, SyncStatus};

    // 1,005 clips across 5 cameras + 2 external recorders, 3 islands, mixed FPS (23.976 + 59.94),
    // mixed sample rates (44.1 / 48 / 96 / 192 kHz), vertical 1080x1920 resolution, non-zero start TC.
    let mut p = Project::new("Wedding_1000Clip_Stress", FrameRate::Fps29_97);
    p.timeline_metadata.width = Some(1080);
    p.timeline_metadata.height = Some(1920);
    p.timeline_metadata.start_timecode_seconds = Some(3600.0);
    p.timeline_metadata.drop_frame = Some(true);
    p.timeline_metadata.audio_sample_rate = Some(48_000);

    let cam_tracks: Vec<_> = (1..=5)
        .map(|i| p.add_track(format!("Camera {i}"), TrackKind::Camera))
        .collect();
    let rec_tracks: Vec<_> = (1..=2)
        .map(|i| p.add_track(format!("Recorder {i}"), TrackKind::ExternalAudio))
        .collect();

    let srs = [44_100u32, 48_000, 96_000, 192_000];
    for c_idx in 0..1000usize {
        let cam_i = c_idx % cam_tracks.len();
        let take = c_idx / cam_tracks.len();
        let island_offset = (take / 70) as f64 * 1200.0;
        let start_sec = island_offset + (take as f64) * 14.0 + (cam_i as f64) * 0.25;
        let fps = if cam_i % 2 == 0 {
            FrameRate::Fps29_97
        } else {
            FrameRate::Fps59_94
        };
        let cid = p.add_clip(
            cam_tracks[cam_i],
            format!("C{:04}.MP4", take + 1),
            MediaMetadata {
                path: PathBuf::from(format!("/Volumes/Shoot/Cam{}/C{:04}.MP4", cam_i + 1, take + 1)),
                file_size: 100_000 + c_idx as u64,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 12.0,
                frame_rate: Some(fps),
                ..Default::default()
            },
            format!("hash_c_{c_idx}"),
        );
        p.clips[cid.0 as usize].timeline_offset_seconds = start_sec;
        p.clips[cid.0 as usize].source_in_seconds = if c_idx % 5 == 0 { 1.0 } else { 0.0 };
        p.clips[cid.0 as usize].source_duration_seconds = if c_idx % 5 == 0 { Some(10.0) } else { None };
        p.clips[cid.0 as usize].status = if c_idx % 50 == 49 {
            SyncStatus::Unmatched
        } else {
            SyncStatus::Synced {
                confidence: SyncConfidence::High,
                z_score: 20.0,
            }
        };
    }

    for r_idx in 0..5usize {
        let rec_t = rec_tracks[r_idx % rec_tracks.len()];
        let sr = srs[r_idx % srs.len()];
        let cid = p.add_clip(
            rec_t,
            format!("REC_{r_idx}.WAV"),
            MediaMetadata {
                path: PathBuf::from(format!("/Volumes/Shoot/Audio/REC_{r_idx}.WAV")),
                file_size: 500_000 + r_idx as u64,
                sample_rate: sr,
                channels: if r_idx % 2 == 0 { 4 } else { 2 },
                duration_seconds: 600.0,
                frame_rate: None,
                ..Default::default()
            },
            format!("hash_r_{r_idx}"),
        );
        p.clips[cid.0 as usize].timeline_offset_seconds = r_idx as f64 * 700.0 + 0.0125;
        p.clips[cid.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 24.0,
        };
    }

    assert_eq!(p.clips.len(), 1005);

    // 1. FCPXML Stacked, NativeMulticam, Both
    for mode in [
        FcpXmlTimelineMode::StackedTimeline,
        FcpXmlTimelineMode::NativeMulticam,
        FcpXmlTimelineMode::BothTimelineAndMulticam,
    ] {
        let mut fcp_opts = FcpXmlExportOptions::from_project(&p);
        fcp_opts.timeline_mode = mode;
        let xml = export_fcpxml(&p, &fcp_opts).unwrap();
        let report = validate_fcpxml_output(ExportFormatKind::Fcpxml, &xml, &p, mode);
        assert!(!report.has_errors(), "1005-clip FCPXML {mode:?} errors: {:?}", report.issues);
    }

    // 2. OTIO
    let otio_json = export_otio(&p, &OtioExportOptions::from_project(&p)).unwrap();
    let otio_report = validate_exported_output(ExportFormatKind::Otio, &otio_json, &p);
    assert!(!otio_report.has_errors(), "1005-clip OTIO errors: {:?}", otio_report.issues);

    // 3. XMEML v5
    let xmeml = export_xmeml(&p, &XmemlExportOptions::from_project(&p)).unwrap();
    let xmeml_report = validate_exported_output(ExportFormatKind::Xmeml, &xmeml, &p);
    assert!(!xmeml_report.has_errors(), "1005-clip XMEML errors: {:?}", xmeml_report.issues);

    // 4. AAF Plan
    let aaf_plan = build_aaf_export_plan(&p, &AafExportOptions::default());
    assert!(aaf_plan.tracks.len() >= 7);
}


