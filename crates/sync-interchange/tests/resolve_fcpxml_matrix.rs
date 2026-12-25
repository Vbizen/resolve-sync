use std::path::PathBuf;
use sync_interchange::{
    build_aaf_export_plan, export_fcpxml, parse_fcpxml, validate_aaf_plan_native, AafExportOptions,
    FcpXmlExportOptions,
};
use sync_model::{FrameRate, MediaMetadata, Project, TrackKind};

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
