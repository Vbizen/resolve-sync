use crate::uri::{file_uri_to_path, path_to_file_uri};
use quick_xml::events::{BytesDecl, BytesEnd, BytesStart, Event};
use quick_xml::{Reader, Writer};
use std::collections::{BTreeMap, HashMap};
use std::io::Cursor;
use std::path::PathBuf;
use sync_model::{
    ClipId, FrameRate, MediaMetadata, Project, RationalTime, SyncStatus, TrackId, TrackKind,
};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum InterchangeError {
    #[error("XML error: {0}")]
    Xml(#[from] quick_xml::Error),
    #[error("XML attribute error: {0}")]
    XmlAttr(#[from] quick_xml::events::attributes::AttrError),
    #[error("UTF-8 error: {0}")]
    Utf8(#[from] std::string::FromUtf8Error),
    #[error("Invalid FCPXML document: {0}")]
    InvalidFcpxml(String),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("AAF export error: {0}")]
    Aaf(String),
}

/// Output timeline shape inside DaVinci Resolve.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FcpXmlTimelineMode {
    /// Traditional stacked multicam timeline (one track per camera/recorder).
    StackedTimeline,
    /// Native DaVinci Resolve Multicam Clip (`<media><multicam>` + `<mc-clip>`) ready for
    /// live multi-angle switching (keys 1-9) in Resolve's Edit/Cut pages.
    NativeMulticam,
}

/// Configuration for FCPXML v1.9 export targeting DaVinci Resolve.
#[derive(Debug, Clone)]
pub struct FcpXmlExportOptions {
    pub event_name: String,
    pub width: u32,
    pub height: u32,
    /// Sequence starting timecode in seconds (default 3600.0 = 01:00:00:00, Resolve standard).
    pub start_timecode_seconds: f64,
    pub drop_frame: bool,
    pub timeline_mode: FcpXmlTimelineMode,
    /// When true, clips carrying a `DriftWarning` receive an exact FCPXML `<timeMap>`
    /// linear speed conform to eliminate accumulated clock drift in Resolve.
    pub apply_drift_correction: bool,
    pub include_island_markers: bool,
    pub include_drift_markers: bool,
    pub include_unmatched_markers: bool,
}

impl Default for FcpXmlExportOptions {
    fn default() -> Self {
        Self {
            event_name: "Synced Multicam".to_string(),
            width: 1920,
            height: 1080,
            start_timecode_seconds: 3600.0,
            drop_frame: false,
            timeline_mode: FcpXmlTimelineMode::StackedTimeline,
            apply_drift_correction: false,
            include_island_markers: true,
            include_drift_markers: true,
            include_unmatched_markers: true,
        }
    }
}

/// Export a synced `Project` into a DaVinci Resolve-compatible FCPXML v1.9 document.
///
/// Design details for Resolve reliability:
/// - Primary `<spine>` holds a single `<gap>` spanning the timeline; tracks attach via explicit
///   lanes (`lane="1", "2", ...` for cameras, `lane="-1", "-2", ...` for external audio) so
///   stop-start gaps and disconnected islands never cause ripple shifts.
/// - Every unique media path gets a distinct `<asset id="rN" uid="...">` + `<media-rep>` with
///   full `file://` URI and native `<format>` / embedded SMPTE `start` timecode to prevent
///   Resolve Media Pool timecode extent mismatches and same-name relinking collisions.
/// - Video clips snap to timeline frame boundaries (`RationalTime::snap_to_frame`); external audio
///   preserves sub-frame sample precision (`1/48000s` or source sample rate).
/// - Camera tracks with `mute_scratch_audio_on_export = true` emit `<adjust-volume amount="-96dB"/>`
///   so picture remains active while scratch audio is silenced.
pub fn export_fcpxml(
    project: &Project,
    opts: &FcpXmlExportOptions,
) -> Result<String, InterchangeError> {
    let mut writer = Writer::new_with_indent(Cursor::new(Vec::new()), b' ', 2);

    // XML declaration + FCPXML DOCTYPE
    writer.write_event(Event::Decl(BytesDecl::new("1.0", Some("UTF-8"), None)))?;
    writer.write_event(Event::DocType(quick_xml::events::BytesText::new("fcpxml")))?;

    let mut root = BytesStart::new("fcpxml");
    root.push_attribute(("version", "1.9"));
    writer.write_event(Event::Start(root))?;

    // Build format & asset tables
    let seq_fps = project.timeline_fps;
    let seq_frame_dur = seq_fps.frame_duration();
    let seq_format_name = fcpxml_format_name(opts.width, opts.height, seq_fps);

    // Map track_id -> lane index (+1, +2, ... for Camera; -1, -2, ... for ExternalAudio)
    let mut track_lanes: HashMap<TrackId, i32> = HashMap::new();
    let mut cam_lane = 0i32;
    let mut aud_lane = 0i32;
    for track in &project.tracks {
        match track.kind {
            TrackKind::Camera => {
                cam_lane += 1;
                track_lanes.insert(track.id, cam_lane);
            }
            TrackKind::ExternalAudio => {
                aud_lane -= 1;
                track_lanes.insert(track.id, aud_lane);
            }
        }
    }

    let track_by_id: HashMap<TrackId, &sync_model::Track> =
        project.tracks.iter().map(|t| (t.id, t)).collect();

    // Collect distinct clip frame rates so mixed-FPS camera assets declare their exact native
    // timebase format in <resources> (prevents DaVinci Resolve Media Pool timecode mismatch).
    let mut format_ids: HashMap<FrameRate, String> = HashMap::new();
    let mut extra_formats: Vec<(String, FrameRate)> = Vec::new();
    format_ids.insert(seq_fps, "r1".to_string());
    let mut next_res_num = 2usize; // r1 is reserved for sequence format

    for clip in &project.clips {
        let is_video = track_by_id
            .get(&clip.track_id)
            .map(|t| t.kind == TrackKind::Camera)
            .unwrap_or(false);
        if is_video {
            if let Some(clip_fps) = clip.media.frame_rate {
                if !format_ids.contains_key(&clip_fps) {
                    let fid = format!("r{next_res_num}");
                    next_res_num += 1;
                    format_ids.insert(clip_fps, fid.clone());
                    extra_formats.push((fid, clip_fps));
                }
            }
        }
    }

    // Assign unique asset resource IDs per unique (path, content_hash)
    let mut asset_ids: HashMap<(PathBuf, String), String> = HashMap::new();
    let mut ordered_assets: Vec<(String, usize)> = Vec::new(); // (res_id, first_clip_idx)

    for (idx, clip) in project.clips.iter().enumerate() {
        let key = (clip.media.path.clone(), clip.content_hash.clone());
        if !asset_ids.contains_key(&key) {
            let rid = format!("r{next_res_num}");
            next_res_num += 1;
            asset_ids.insert(key, rid.clone());
            ordered_assets.push((rid, idx));
        }
    }

    // <resources>
    writer.write_event(Event::Start(BytesStart::new("resources")))?;

    let w_str = opts.width.to_string();
    let h_str = opts.height.to_string();
    let mut fmt_el = BytesStart::new("format");
    fmt_el.push_attribute(("id", "r1"));
    fmt_el.push_attribute(("name", seq_format_name.as_str()));
    let fd_str = seq_frame_dur.to_fcpxml_string();
    fmt_el.push_attribute(("frameDuration", fd_str.as_str()));
    fmt_el.push_attribute(("width", w_str.as_str()));
    fmt_el.push_attribute(("height", h_str.as_str()));
    writer.write_event(Event::Empty(fmt_el))?;

    for (fid, extra_fps) in &extra_formats {
        let e_name = fcpxml_format_name(opts.width, opts.height, *extra_fps);
        let e_fd = extra_fps.frame_duration().to_fcpxml_string();
        let mut ef = BytesStart::new("format");
        ef.push_attribute(("id", fid.as_str()));
        ef.push_attribute(("name", e_name.as_str()));
        ef.push_attribute(("frameDuration", e_fd.as_str()));
        ef.push_attribute(("width", w_str.as_str()));
        ef.push_attribute(("height", h_str.as_str()));
        writer.write_event(Event::Empty(ef))?;
    }

    for (rid, clip_idx) in &ordered_assets {
        let clip = &project.clips[*clip_idx];
        let is_video = track_by_id
            .get(&clip.track_id)
            .map(|t| t.kind == TrackKind::Camera)
            .unwrap_or(false);
        let clip_fps = clip.media.frame_rate.unwrap_or(seq_fps);
        let asset_fmt_id = format_ids
            .get(&clip_fps)
            .map(String::as_str)
            .unwrap_or("r1");

        let uid = stable_uid(&clip.content_hash, &clip.media.path);
        let asset_start = match clip.media.start_timecode {
            Some(tc) if is_video => RationalTime::snap_to_frame(tc.to_seconds(), clip_fps),
            Some(tc) => RationalTime::from_seconds_quantized(
                tc.to_seconds(),
                clip.media.sample_rate.max(48_000) as i64,
            ),
            None => RationalTime::ZERO,
        };
        let asset_dur = if is_video {
            RationalTime::snap_to_frame(clip.media.duration_seconds, clip_fps)
        } else {
            RationalTime::from_seconds_quantized(
                clip.media.duration_seconds,
                clip.media.sample_rate.max(48_000) as i64,
            )
        };
        let start_s = asset_start.to_fcpxml_string();
        let dur_s = asset_dur.to_fcpxml_string();
        let ch_s = clip.media.channels.max(1).to_string();
        let sr_s = clip.media.sample_rate.max(48_000).to_string();

        let mut asset_el = BytesStart::new("asset");
        asset_el.push_attribute(("id", rid.as_str()));
        asset_el.push_attribute(("name", clip.name.as_str()));
        asset_el.push_attribute(("uid", uid.as_str()));
        asset_el.push_attribute(("start", start_s.as_str()));
        asset_el.push_attribute(("duration", dur_s.as_str()));
        if is_video {
            asset_el.push_attribute(("hasVideo", "1"));
            asset_el.push_attribute(("format", asset_fmt_id));
        }
        asset_el.push_attribute(("hasAudio", "1"));
        asset_el.push_attribute(("audioSources", "1"));
        asset_el.push_attribute(("audioChannels", ch_s.as_str()));
        asset_el.push_attribute(("audioRate", sr_s.as_str()));
        writer.write_event(Event::Start(asset_el))?;

        let uri = path_to_file_uri(&clip.media.path);
        let mut rep_el = BytesStart::new("media-rep");
        rep_el.push_attribute(("kind", "original-media"));
        rep_el.push_attribute(("src", uri.as_str()));
        writer.write_event(Event::Empty(rep_el))?;

        writer.write_event(Event::End(BytesEnd::new("asset")))?;
    }

    // Compute total timeline span before closing <resources> (needed by <multicam>)
    let total_end_sec = project
        .clips
        .iter()
        .map(|c| c.timeline_end_seconds())
        .fold(0.0f64, f64::max)
        .max(1.0);
    let total_dur = RationalTime::snap_to_frame(total_end_sec + 1.0, seq_fps);
    let tc_start = RationalTime::snap_to_frame(opts.start_timecode_seconds, seq_fps);
    let tc_format = if opts.drop_frame { "DF" } else { "NDF" };

    // Optional Native Multicam resource (`<media id="rMC"><multicam>...</multicam></media>`)
    let mut primary_video_angle_id: Option<String> = None;
    let mut primary_audio_angle_id: Option<String> = None;

    if opts.timeline_mode == FcpXmlTimelineMode::NativeMulticam {
        let mc_uid = stable_uid("multicam_clip", std::path::Path::new(&project.name));
        let mc_name = format!("{} (Multicam)", project.name);
        let mut media_el = BytesStart::new("media");
        media_el.push_attribute(("id", "rMC"));
        media_el.push_attribute(("name", mc_name.as_str()));
        media_el.push_attribute(("uid", mc_uid.as_str()));
        writer.write_event(Event::Start(media_el))?;

        let mut mc_el = BytesStart::new("multicam");
        mc_el.push_attribute(("format", "r1"));
        mc_el.push_attribute(("tcStart", "0s"));
        mc_el.push_attribute(("tcFormat", tc_format));
        writer.write_event(Event::Start(mc_el))?;

        // Emit camera angles first, then external audio angles
        let mut ordered_tracks: Vec<&sync_model::Track> = project.tracks.iter().collect();
        ordered_tracks.sort_by_key(|t| match t.kind {
            TrackKind::Camera => (0u8, t.id.0),
            TrackKind::ExternalAudio => (1u8, t.id.0),
        });

        for track in ordered_tracks {
            let angle_id = format!("angle_{}", track.id.0);
            if track.kind == TrackKind::Camera && primary_video_angle_id.is_none() {
                primary_video_angle_id = Some(angle_id.clone());
            }
            if track.kind == TrackKind::ExternalAudio && primary_audio_angle_id.is_none() {
                primary_audio_angle_id = Some(angle_id.clone());
            }

            let mut angle_el = BytesStart::new("mc-angle");
            angle_el.push_attribute(("name", track.name.as_str()));
            angle_el.push_attribute(("angleID", angle_id.as_str()));
            writer.write_event(Event::Start(angle_el))?;

            let mut track_clips: Vec<&sync_model::Clip> = project
                .clips
                .iter()
                .filter(|c| c.track_id == track.id)
                .collect();
            track_clips.sort_by(|a, b| {
                a.timeline_offset_seconds
                    .total_cmp(&b.timeline_offset_seconds)
            });

            let is_video = track.kind == TrackKind::Camera;
            let mut cursor_sec = 0.0f64;

            for clip in track_clips {
                let start_sec = clip.timeline_offset_seconds.max(cursor_sec);
                let gap_sec = start_sec - cursor_sec;
                if gap_sec > 1e-4 {
                    let gap_off = if is_video {
                        RationalTime::snap_to_frame(cursor_sec, seq_fps)
                    } else {
                        RationalTime::from_seconds_quantized(cursor_sec, 48_000)
                    };
                    let gap_dur = if is_video {
                        RationalTime::snap_to_frame(gap_sec, seq_fps)
                    } else {
                        RationalTime::from_seconds_quantized(gap_sec, 48_000)
                    };
                    if gap_dur.num > 0 {
                        let gap_off_s = gap_off.to_fcpxml_string();
                        let gap_dur_s = gap_dur.to_fcpxml_string();
                        let mut g = BytesStart::new("gap");
                        g.push_attribute(("name", "Gap"));
                        g.push_attribute(("offset", gap_off_s.as_str()));
                        g.push_attribute(("start", "0s"));
                        g.push_attribute(("duration", gap_dur_s.as_str()));
                        writer.write_event(Event::Empty(g))?;
                    }
                }

                let key = (clip.media.path.clone(), clip.content_hash.clone());
                let rid = asset_ids.get(&key).unwrap();
                let clip_fps = clip.media.frame_rate.unwrap_or(seq_fps);
                let asset_fmt_id = format_ids
                    .get(&clip_fps)
                    .map(String::as_str)
                    .unwrap_or("r1");
                let placed_dur_sec = write_asset_clip(
                    &mut writer,
                    clip,
                    rid,
                    asset_fmt_id,
                    clip_fps,
                    None, // Sequential inside <mc-angle>, no lane attribute
                    is_video,
                    track.mute_scratch_audio_on_export,
                    seq_fps,
                    opts.apply_drift_correction,
                    start_sec,
                )?;
                cursor_sec = start_sec + placed_dur_sec;
            }

            writer.write_event(Event::End(BytesEnd::new("mc-angle")))?;
        }

        if primary_audio_angle_id.is_none() {
            primary_audio_angle_id = primary_video_angle_id.clone();
        }

        writer.write_event(Event::End(BytesEnd::new("multicam")))?;
        writer.write_event(Event::End(BytesEnd::new("media")))?;
    }

    writer.write_event(Event::End(BytesEnd::new("resources")))?;

    // <library><event><project><sequence><spine>
    writer.write_event(Event::Start(BytesStart::new("library")))?;

    let mut ev_el = BytesStart::new("event");
    ev_el.push_attribute(("name", opts.event_name.as_str()));
    writer.write_event(Event::Start(ev_el))?;

    let mut proj_el = BytesStart::new("project");
    proj_el.push_attribute(("name", project.name.as_str()));
    writer.write_event(Event::Start(proj_el))?;

    let dur_str = total_dur.to_fcpxml_string();
    let tc_start_str = tc_start.to_fcpxml_string();
    let mut seq_el = BytesStart::new("sequence");
    seq_el.push_attribute(("format", "r1"));
    seq_el.push_attribute(("duration", dur_str.as_str()));
    seq_el.push_attribute(("tcStart", tc_start_str.as_str()));
    seq_el.push_attribute(("tcFormat", tc_format));
    seq_el.push_attribute(("audioLayout", "stereo"));
    seq_el.push_attribute(("audioRate", "48k"));
    writer.write_event(Event::Start(seq_el))?;

    writer.write_event(Event::Start(BytesStart::new("spine")))?;

    let marker_dur_s = seq_frame_dur.to_fcpxml_string();

    match opts.timeline_mode {
        FcpXmlTimelineMode::StackedTimeline => {
            let mut gap_el = BytesStart::new("gap");
            gap_el.push_attribute(("name", "Timeline Base"));
            gap_el.push_attribute(("offset", tc_start_str.as_str()));
            gap_el.push_attribute(("start", "0s"));
            gap_el.push_attribute(("duration", dur_str.as_str()));
            writer.write_event(Event::Start(gap_el))?;

            let mut clip_order: Vec<usize> = (0..project.clips.len()).collect();
            clip_order.sort_by(|&a, &b| {
                let la = track_lanes.get(&project.clips[a].track_id).copied().unwrap_or(0);
                let lb = track_lanes.get(&project.clips[b].track_id).copied().unwrap_or(0);
                la.cmp(&lb).then_with(|| {
                    project.clips[a]
                        .timeline_offset_seconds
                        .total_cmp(&project.clips[b].timeline_offset_seconds)
                })
            });

            for idx in clip_order {
                let clip = &project.clips[idx];
                let track = track_by_id.get(&clip.track_id).copied();
                let is_video = track.map(|t| t.kind == TrackKind::Camera).unwrap_or(false);
                let mute_audio = track
                    .map(|t| t.mute_scratch_audio_on_export)
                    .unwrap_or(false);
                let lane = track_lanes.get(&clip.track_id).copied().unwrap_or(1);
                let key = (clip.media.path.clone(), clip.content_hash.clone());
                let rid = asset_ids.get(&key).unwrap();
                let clip_fps = clip.media.frame_rate.unwrap_or(seq_fps);
                let asset_fmt_id = format_ids
                    .get(&clip_fps)
                    .map(String::as_str)
                    .unwrap_or("r1");

                let _ = write_asset_clip(
                    &mut writer,
                    clip,
                    rid,
                    asset_fmt_id,
                    clip_fps,
                    Some(lane),
                    is_video,
                    mute_audio,
                    seq_fps,
                    opts.apply_drift_correction,
                    clip.timeline_offset_seconds,
                )?;
            }

            write_timeline_markers(&mut writer, project, opts, seq_fps, &marker_dur_s)?;
            writer.write_event(Event::End(BytesEnd::new("gap")))?;
        }
        FcpXmlTimelineMode::NativeMulticam => {
            let mc_name = format!("{} (Multicam)", project.name);
            let mut mc_clip = BytesStart::new("mc-clip");
            mc_clip.push_attribute(("ref", "rMC"));
            mc_clip.push_attribute(("offset", tc_start_str.as_str()));
            mc_clip.push_attribute(("name", mc_name.as_str()));
            mc_clip.push_attribute(("start", "0s"));
            mc_clip.push_attribute(("duration", dur_str.as_str()));
            writer.write_event(Event::Start(mc_clip))?;

            if let Some(ref vid_angle) = primary_video_angle_id {
                let mut src_v = BytesStart::new("mc-source");
                src_v.push_attribute(("angleID", vid_angle.as_str()));
                src_v.push_attribute(("srcEnable", "video"));
                writer.write_event(Event::Empty(src_v))?;
            }
            if let Some(ref aud_angle) = primary_audio_angle_id {
                let mut src_a = BytesStart::new("mc-source");
                src_a.push_attribute(("angleID", aud_angle.as_str()));
                src_a.push_attribute(("srcEnable", "audio"));
                writer.write_event(Event::Empty(src_a))?;
            }

            write_timeline_markers(&mut writer, project, opts, seq_fps, &marker_dur_s)?;
            writer.write_event(Event::End(BytesEnd::new("mc-clip")))?;
        }
    }

    writer.write_event(Event::End(BytesEnd::new("spine")))?;
    writer.write_event(Event::End(BytesEnd::new("sequence")))?;
    writer.write_event(Event::End(BytesEnd::new("project")))?;
    writer.write_event(Event::End(BytesEnd::new("event")))?;
    writer.write_event(Event::End(BytesEnd::new("library")))?;
    writer.write_event(Event::End(BytesEnd::new("fcpxml")))?;

    let bytes = writer.into_inner().into_inner();
    Ok(String::from_utf8(bytes)?)
}

#[allow(clippy::too_many_arguments)]
fn write_asset_clip(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    clip: &sync_model::Clip,
    rid: &str,
    asset_fmt_id: &str,
    clip_fps: FrameRate,
    lane: Option<i32>,
    is_video: bool,
    mute_audio: bool,
    seq_fps: FrameRate,
    apply_drift_correction: bool,
    offset_sec: f64,
) -> Result<f64, InterchangeError> {
    let sample_rate_i64 = clip.media.sample_rate.max(48_000) as i64;
    let clip_offset = if is_video {
        RationalTime::snap_to_frame(offset_sec, seq_fps)
    } else {
        RationalTime::from_seconds_quantized(offset_sec, sample_rate_i64)
    };

    let source_dur_sec = clip.media.duration_seconds;
    let drift_ppm = if apply_drift_correction {
        clip.drift_warning.map(|dw| dw.ppm)
    } else {
        None
    };
    let has_timemap = drift_ppm.map(|p| p.abs() >= 0.5).unwrap_or(false);

    // Exact source duration matching `<asset duration="...">`
    let source_dur_rt = if is_video {
        RationalTime::snap_to_frame(source_dur_sec, clip_fps)
    } else {
        RationalTime::from_seconds_quantized(source_dur_sec, sample_rate_i64)
    };

    // Corrected timeline duration = source_duration * (1 - signed_ppm * 1e-6)
    let effective_dur_sec = match drift_ppm {
        Some(ppm) if ppm.abs() >= 0.5 => source_dur_sec * (1.0 - ppm * 1.0e-6),
        _ => source_dur_sec,
    };

    let clip_dur = if has_timemap {
        if is_video {
            RationalTime::snap_to_frame(effective_dur_sec, seq_fps)
        } else {
            RationalTime::from_seconds_quantized(effective_dur_sec, sample_rate_i64)
        }
    } else if !is_video || clip_fps == seq_fps {
        // Identical to `<asset duration="...">` so Resolve sees exact media extent
        source_dur_rt
    } else {
        // Mixed-FPS video clip on a different timeline FPS: snap to sequence frames without
        // ever exceeding the source asset's duration (which triggers Resolve timecode-extent errors).
        let mut d = RationalTime::snap_to_frame(source_dur_sec, seq_fps);
        let seq_fd = seq_fps.frame_duration();
        if d.to_seconds() > source_dur_rt.to_seconds() + 1e-9 && d.num > seq_fd.num {
            d = RationalTime::new(d.num - seq_fd.num, d.den);
        }
        d
    };

    // Identical quantization to `<asset start="...">` so `<asset-clip start>` matches Media Pool TC.
    let clip_src_start = match clip.media.start_timecode {
        Some(tc) if is_video => RationalTime::snap_to_frame(tc.to_seconds(), clip_fps),
        Some(tc) => RationalTime::from_seconds_quantized(tc.to_seconds(), sample_rate_i64),
        None => RationalTime::ZERO,
    };
    let off_s = clip_offset.to_fcpxml_string();
    let start_s = clip_src_start.to_fcpxml_string();
    let dur_s = clip_dur.to_fcpxml_string();
    let lane_s = lane.map(|l| l.to_string());

    let audio_role = if is_video {
        if mute_audio {
            "scratch.muted"
        } else {
            "dialogue.camera"
        }
    } else {
        "dialogue.master"
    };

    let mut ac = BytesStart::new("asset-clip");
    ac.push_attribute(("ref", rid));
    if let Some(ref l) = lane_s {
        ac.push_attribute(("lane", l.as_str()));
    }
    ac.push_attribute(("offset", off_s.as_str()));
    ac.push_attribute(("name", clip.name.as_str()));
    ac.push_attribute(("start", start_s.as_str()));
    ac.push_attribute(("duration", dur_s.as_str()));
    if is_video {
        ac.push_attribute(("format", asset_fmt_id));
    } else if mute_audio {
        ac.push_attribute(("enabled", "0"));
    }
    ac.push_attribute(("audioRole", audio_role));

    let has_mute_vol = is_video && mute_audio;

    if has_timemap || has_mute_vol {
        writer.write_event(Event::Start(ac))?;
        if has_timemap {
            let src_end = RationalTime::from_seconds_quantized(
                clip_src_start.to_seconds() + source_dur_rt.to_seconds(),
                sample_rate_i64,
            );
            let src_end_s = src_end.to_fcpxml_string();

            writer.write_event(Event::Start(BytesStart::new("timeMap")))?;
            let mut tp0 = BytesStart::new("timept");
            tp0.push_attribute(("time", "0s"));
            tp0.push_attribute(("value", start_s.as_str()));
            tp0.push_attribute(("interp", "linear"));
            writer.write_event(Event::Empty(tp0))?;

            let mut tp1 = BytesStart::new("timept");
            tp1.push_attribute(("time", dur_s.as_str()));
            tp1.push_attribute(("value", src_end_s.as_str()));
            tp1.push_attribute(("interp", "linear"));
            writer.write_event(Event::Empty(tp1))?;
            writer.write_event(Event::End(BytesEnd::new("timeMap")))?;
        }
        if has_mute_vol {
            let mut vol = BytesStart::new("adjust-volume");
            vol.push_attribute(("amount", "-96dB"));
            writer.write_event(Event::Empty(vol))?;
        }
        writer.write_event(Event::End(BytesEnd::new("asset-clip")))?;
    } else {
        writer.write_event(Event::Empty(ac))?;
    }

    Ok(clip_dur.to_seconds())
}

fn write_timeline_markers(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    project: &Project,
    opts: &FcpXmlExportOptions,
    seq_fps: FrameRate,
    marker_dur_s: &str,
) -> Result<(), InterchangeError> {
    if opts.include_island_markers {
        for island in &project.islands {
            let m_start = RationalTime::snap_to_frame(island.start_seconds, seq_fps);
            let m_start_s = m_start.to_fcpxml_string();
            let mut m = BytesStart::new("marker");
            m.push_attribute(("start", m_start_s.as_str()));
            m.push_attribute(("duration", marker_dur_s));
            m.push_attribute(("value", island.name.as_str()));
            writer.write_event(Event::Empty(m))?;
        }
    }

    if opts.include_drift_markers {
        for clip in &project.clips {
            if let Some(dw) = clip.drift_warning {
                let m_start = RationalTime::snap_to_frame(clip.timeline_offset_seconds, seq_fps);
                let m_start_s = m_start.to_fcpxml_string();
                let action = if opts.apply_drift_correction {
                    "DRIFT CONFORMED"
                } else {
                    "DRIFT WARNING"
                };
                let label = format!(
                    "{action}: {} ({:+.1} ppm / ~{:.2}f)",
                    clip.name, dw.ppm, dw.estimated_slip_frames
                );
                let mut m = BytesStart::new("marker");
                m.push_attribute(("start", m_start_s.as_str()));
                m.push_attribute(("duration", marker_dur_s));
                m.push_attribute(("value", label.as_str()));
                writer.write_event(Event::Empty(m))?;
            }
        }
    }

    if opts.include_unmatched_markers {
        for clip in &project.clips {
            if matches!(clip.status, SyncStatus::Unmatched) {
                let m_start = RationalTime::snap_to_frame(clip.timeline_offset_seconds, seq_fps);
                let m_start_s = m_start.to_fcpxml_string();
                let label = format!("UNMATCHED: {}", clip.name);
                let mut m = BytesStart::new("marker");
                m.push_attribute(("start", m_start_s.as_str()));
                m.push_attribute(("duration", marker_dur_s));
                m.push_attribute(("value", label.as_str()));
                writer.write_event(Event::Empty(m))?;
            }
        }
    }
    Ok(())
}

/// Parse an FCPXML v1.8–v1.11 document (such as an export from DaVinci Resolve or our own exporter)
/// back into a `Project` ready for syncing or inspection.
pub fn parse_fcpxml(xml: &str) -> Result<Project, InterchangeError> {
    #[derive(Debug, Clone)]
    struct ParsedPlacement {
        asset_ref: String,
        name: String,
        lane: i32,
        seq_offset_sec: f64,
        duration_sec: f64,
        muted_audio: bool,
    }

    #[derive(Debug, Clone)]
    struct ContainerFrame {
        /// Absolute sequence time (seconds) where this container begins.
        seq_origin_sec: f64,
        /// Container's internal `start` time (seconds).
        local_start_sec: f64,
        /// Inherited lane (e.g. from Resolve `<clip lane="1"><video ref="r3"/></clip>`).
        lane: Option<i32>,
        /// Inherited clip display name from enclosing `<clip name="...">`.
        name: Option<String>,
        /// Asset ref of the enclosing `<video>` or `<asset-clip>` so linked embedded `<audio>`
        /// referencing the exact same camera asset does not duplicate as an ExternalAudio clip.
        owner_asset_ref: Option<String>,
    }

    let mut reader = Reader::from_str(xml);
    reader.config_mut().trim_text(true);

    let mut formats: HashMap<String, FrameRate> = HashMap::new();
    let mut assets: HashMap<String, ParsedAsset> = HashMap::new();
    let mut placements: Vec<ParsedPlacement> = Vec::new();

    let mut project_name = String::from("Imported Timeline");
    let mut timeline_fps = FrameRate::Fps23_976;
    let mut seq_tc_start_sec = 0.0f64;

    let mut current_asset_id: Option<String> = None;
    let mut in_spine = false;
    let mut container_stack: Vec<ContainerFrame> = Vec::new();
    let mut current_placement_idx: Option<usize> = None;

    let mut buf = Vec::new();
    loop {
        match reader.read_event_into(&mut buf)? {
            Event::Start(ref e) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let attrs = collect_attrs(e)?;
                match tag.as_str() {
                    "format" => register_format(&attrs, &mut formats),
                    "asset" => {
                        if let Some(id) = attrs.get("id").cloned() {
                            assets.insert(id.clone(), parse_asset_attrs(&attrs));
                            current_asset_id = Some(id);
                        }
                    }
                    "media-rep" => {
                        if let (Some(aid), Some(src)) = (&current_asset_id, attrs.get("src")) {
                            if let Some(a) = assets.get_mut(aid) {
                                a.path = Some(file_uri_to_path(src));
                            }
                        }
                    }
                    "project" => {
                        if let Some(name) = attrs.get("name") {
                            project_name = name.clone();
                        }
                    }
                    "sequence" => {
                        if let Some(fmt_ref) = attrs.get("format") {
                            if let Some(&fps) = formats.get(fmt_ref) {
                                timeline_fps = fps;
                            }
                        }
                        seq_tc_start_sec = attrs
                            .get("tcStart")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(0.0);
                    }
                    "spine" => {
                        in_spine = true;
                        container_stack.push(ContainerFrame {
                            seq_origin_sec: 0.0,
                            local_start_sec: seq_tc_start_sec,
                            lane: None,
                            name: None,
                            owner_asset_ref: None,
                        });
                    }
                    "gap" if in_spine => {
                        let parent = container_stack.last().cloned().unwrap_or(ContainerFrame {
                            seq_origin_sec: 0.0,
                            local_start_sec: 0.0,
                            lane: None,
                            name: None,
                            owner_asset_ref: None,
                        });
                        let off = attrs
                            .get("offset")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(parent.local_start_sec);
                        let start = attrs
                            .get("start")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(0.0);
                        container_stack.push(ContainerFrame {
                            seq_origin_sec: parent.seq_origin_sec + (off - parent.local_start_sec),
                            local_start_sec: start,
                            lane: None,
                            name: None,
                            owner_asset_ref: None,
                        });
                    }
                    "asset-clip" | "clip" | "sync-clip" | "video" | "audio" if in_spine => {
                        let parent = container_stack.last().cloned().unwrap_or(ContainerFrame {
                            seq_origin_sec: 0.0,
                            local_start_sec: 0.0,
                            lane: None,
                            name: None,
                            owner_asset_ref: None,
                        });
                        let off = attrs
                            .get("offset")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(parent.local_start_sec);
                        let start = attrs
                            .get("start")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(0.0);
                        let seq_off = parent.seq_origin_sec + (off - parent.local_start_sec);
                        let dur = attrs
                            .get("duration")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(0.0);
                        let explicit_lane = attrs.get("lane").and_then(|s| s.parse::<i32>().ok());
                        let lane = explicit_lane.or(parent.lane).unwrap_or(0);
                        let muted = attrs.get("enabled").map(|s| s == "0").unwrap_or(false);
                        let explicit_name = attrs.get("name").cloned();

                        let mut next_owner_ref = parent.owner_asset_ref.clone();
                        if let Some(asset_ref) = attrs.get("ref").cloned() {
                            // Skip embedded camera scratch <audio ref="rX"> inside <video ref="rX">
                            let is_duplicate_embedded_audio = tag == "audio"
                                && parent.owner_asset_ref.as_deref() == Some(asset_ref.as_str());
                            if !is_duplicate_embedded_audio {
                                let name = explicit_name
                                    .clone()
                                    .or_else(|| parent.name.clone())
                                    .unwrap_or_else(|| asset_ref.clone());
                                let idx = placements.len();
                                placements.push(ParsedPlacement {
                                    asset_ref: asset_ref.clone(),
                                    name,
                                    lane,
                                    seq_offset_sec: seq_off,
                                    duration_sec: dur,
                                    muted_audio: muted,
                                });
                                current_placement_idx = Some(idx);
                            }
                            if tag != "audio" {
                                next_owner_ref = Some(asset_ref);
                            }
                        }

                        let inherit_lane = if matches!(tag.as_str(), "clip" | "sync-clip") {
                            Some(lane)
                        } else {
                            None
                        };
                        let inherit_name = if matches!(tag.as_str(), "clip" | "sync-clip") {
                            explicit_name
                        } else {
                            None
                        };

                        container_stack.push(ContainerFrame {
                            seq_origin_sec: seq_off,
                            local_start_sec: start,
                            lane: inherit_lane,
                            name: inherit_name,
                            owner_asset_ref: next_owner_ref,
                        });
                    }
                    "adjust-volume" if in_spine => {
                        if let (Some(idx), Some(amt)) = (current_placement_idx, attrs.get("amount"))
                        {
                            if parse_db_amount(amt).map(|db| db <= -90.0).unwrap_or(false) {
                                placements[idx].muted_audio = true;
                            }
                        }
                    }
                    _ => {}
                }
            }
            Event::Empty(ref e) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let attrs = collect_attrs(e)?;
                match tag.as_str() {
                    "format" => register_format(&attrs, &mut formats),
                    "asset" => {
                        if let Some(id) = attrs.get("id").cloned() {
                            assets.insert(id, parse_asset_attrs(&attrs));
                        }
                    }
                    "media-rep" => {
                        if let (Some(aid), Some(src)) = (&current_asset_id, attrs.get("src")) {
                            if let Some(a) = assets.get_mut(aid) {
                                a.path = Some(file_uri_to_path(src));
                            }
                        }
                    }
                    "asset-clip" | "video" | "audio" if in_spine => {
                        let parent = container_stack.last().cloned().unwrap_or(ContainerFrame {
                            seq_origin_sec: 0.0,
                            local_start_sec: 0.0,
                            lane: None,
                            name: None,
                            owner_asset_ref: None,
                        });
                        let off = attrs
                            .get("offset")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(parent.local_start_sec);
                        let seq_off = parent.seq_origin_sec + (off - parent.local_start_sec);
                        let dur = attrs
                            .get("duration")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds())
                            .unwrap_or(0.0);
                        let lane = attrs
                            .get("lane")
                            .and_then(|s| s.parse::<i32>().ok())
                            .or(parent.lane)
                            .unwrap_or(0);
                        let muted = attrs.get("enabled").map(|s| s == "0").unwrap_or(false);

                        if let Some(asset_ref) = attrs.get("ref").cloned() {
                            let is_duplicate_embedded_audio = tag == "audio"
                                && parent.owner_asset_ref.as_deref() == Some(asset_ref.as_str());
                            if !is_duplicate_embedded_audio {
                                let name = attrs
                                    .get("name")
                                    .cloned()
                                    .or_else(|| parent.name.clone())
                                    .unwrap_or_else(|| asset_ref.clone());
                                placements.push(ParsedPlacement {
                                    asset_ref,
                                    name,
                                    lane,
                                    seq_offset_sec: seq_off,
                                    duration_sec: dur,
                                    muted_audio: muted,
                                });
                            }
                        }
                    }
                    "adjust-volume" if in_spine => {
                        if let (Some(idx), Some(amt)) = (current_placement_idx, attrs.get("amount"))
                        {
                            if parse_db_amount(amt).map(|db| db <= -90.0).unwrap_or(false) {
                                placements[idx].muted_audio = true;
                            }
                        }
                    }
                    _ => {}
                }
            }
            Event::End(ref e) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                match tag.as_str() {
                    "asset" => current_asset_id = None,
                    "spine" => {
                        in_spine = false;
                        container_stack.pop();
                    }
                    "gap" if in_spine => {
                        container_stack.pop();
                    }
                    "asset-clip" | "clip" | "sync-clip" | "video" | "audio" if in_spine => {
                        container_stack.pop();
                        current_placement_idx = None;
                    }
                    _ => {}
                }
            }
            Event::Eof => break,
            _ => {}
        }
        buf.clear();
    }

    if assets.is_empty() && placements.is_empty() {
        return Err(InterchangeError::InvalidFcpxml(
            "No assets or timeline clips found".to_string(),
        ));
    }

    // Group placements by lane cleanly into Project tracks
    let mut by_lane: BTreeMap<i32, Vec<ParsedPlacement>> = BTreeMap::new();
    for pl in placements {
        by_lane.entry(pl.lane).or_default().push(pl);
    }

    let mut project = Project::new(project_name, timeline_fps);

    // Order lanes: positive/zero lanes ascending (V1, V2, ...), then negative lanes descending (-1, -2, ...)
    let mut lane_keys: Vec<i32> = by_lane.keys().copied().collect();
    lane_keys.sort_by(|a, b| match (*a >= 0, *b >= 0) {
        (true, true) => a.cmp(b),
        (true, false) => std::cmp::Ordering::Less,
        (false, true) => std::cmp::Ordering::Greater,
        (false, false) => b.cmp(a),
    });

    let mut cam_num = 0usize;
    let mut aud_num = 0usize;

    for lane in lane_keys {
        let items = &by_lane[&lane];
        let any_video = items.iter().any(|pl| {
            assets
                .get(&pl.asset_ref)
                .map(|a| a.has_video)
                .unwrap_or(lane >= 0)
        });
        let kind = if any_video && lane >= 0 {
            cam_num += 1;
            TrackKind::Camera
        } else {
            aud_num += 1;
            TrackKind::ExternalAudio
        };
        let track_name = match kind {
            TrackKind::Camera => format!("Video Track {cam_num}"),
            TrackKind::ExternalAudio => format!("Audio Track {aud_num}"),
        };
        let track_id = project.add_track(track_name, kind);
        let all_muted = !items.is_empty() && items.iter().all(|pl| pl.muted_audio);
        project.tracks[track_id.0 as usize].mute_scratch_audio_on_export = all_muted;

        for pl in items {
            let Some(asset) = assets.get(&pl.asset_ref) else {
                continue;
            };
            let path = asset
                .path
                .clone()
                .unwrap_or_else(|| PathBuf::from(&asset.name));
            let content_hash = asset.uid.clone().unwrap_or_else(|| {
                blake3::hash(path.to_string_lossy().as_bytes())
                    .to_hex()
                    .to_string()
            });
            let duration = if pl.duration_sec > 0.0 {
                pl.duration_sec
            } else {
                asset.duration_sec
            };
            let meta = MediaMetadata {
                path,
                file_size: 0,
                sample_rate: asset.sample_rate,
                channels: asset.channels,
                duration_seconds: duration,
                frame_rate: if kind == TrackKind::Camera {
                    Some(
                        asset
                            .format_ref
                            .as_deref()
                            .and_then(|f| formats.get(f).copied())
                            .unwrap_or(timeline_fps),
                    )
                } else {
                    None
                },
                start_timecode: asset.start_tc,
                creation_timestamp_unix: None,
            };
            let cid: ClipId = project.add_clip(track_id, pl.name.clone(), meta, content_hash);
            project.clips[cid.0 as usize].timeline_offset_seconds = pl.seq_offset_sec;
        }
    }

    Ok(project)
}

/// Parse an FCPXML rational time string such as `"1001/24000s"`, `"3600s"`, `"0s"`, or `"12.5s"`.
pub fn parse_fcpxml_time(raw: &str) -> Option<RationalTime> {
    let s = raw.trim().strip_suffix('s')?;
    if let Some((num_s, den_s)) = s.split_once('/') {
        let num = num_s.trim().parse::<i64>().ok()?;
        let den = den_s.trim().parse::<i64>().ok()?;
        if den == 0 {
            return None;
        }
        Some(RationalTime::new(num, den))
    } else if let Ok(int_sec) = s.parse::<i64>() {
        Some(RationalTime::new(int_sec, 1))
    } else if let Ok(f_sec) = s.parse::<f64>() {
        Some(RationalTime::from_seconds_quantized(f_sec, 48_000))
    } else {
        None
    }
}

fn parse_db_amount(raw: &str) -> Option<f64> {
    raw.trim()
        .strip_suffix("dB")
        .or_else(|| raw.trim().strip_suffix("db"))
        .unwrap_or(raw.trim())
        .trim()
        .parse::<f64>()
        .ok()
}

fn collect_attrs(e: &BytesStart<'_>) -> Result<HashMap<String, String>, InterchangeError> {
    let mut map = HashMap::new();
    for attr in e.attributes() {
        let attr = attr?;
        let key = String::from_utf8_lossy(attr.key.as_ref()).into_owned();
        let val = attr.unescape_value()?.into_owned();
        map.insert(key, val);
    }
    Ok(map)
}

fn register_format(attrs: &HashMap<String, String>, formats: &mut HashMap<String, FrameRate>) {
    if let (Some(id), Some(fd)) = (attrs.get("id"), attrs.get("frameDuration")) {
        if let Some(rt) = parse_fcpxml_time(fd) {
            let secs = rt.to_seconds();
            if secs > 0.0 {
                if let Some(fps) = FrameRate::from_approx_fps(1.0 / secs) {
                    formats.insert(id.clone(), fps);
                }
            }
        }
    }
}

fn parse_asset_attrs(attrs: &HashMap<String, String>) -> ParsedAsset {
    let name = attrs.get("name").cloned().unwrap_or_default();
    let uid = attrs.get("uid").cloned();
    // FCPXML 1.8 put `src` directly on `<asset>`; 1.9/1.10 uses child `<media-rep src="..."/>`.
    let path = attrs.get("src").map(|s| file_uri_to_path(s));
    let format_ref = attrs.get("format").cloned();
    let duration_sec = attrs
        .get("duration")
        .and_then(|s| parse_fcpxml_time(s))
        .map(|r| r.to_seconds())
        .unwrap_or(0.0);
    let start_tc = attrs.get("start").and_then(|s| parse_fcpxml_time(s));
    let has_video = attrs.get("hasVideo").map(|s| s == "1").unwrap_or(false);
    let sample_rate = attrs
        .get("audioRate")
        .and_then(|s| parse_audio_rate(s))
        .unwrap_or(48_000);
    let channels = attrs
        .get("audioChannels")
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(2);

    ParsedAsset {
        name,
        uid,
        path,
        format_ref,
        duration_sec,
        start_tc,
        has_video,
        sample_rate,
        channels,
    }
}

struct ParsedAsset {
    name: String,
    uid: Option<String>,
    path: Option<PathBuf>,
    format_ref: Option<String>,
    duration_sec: f64,
    start_tc: Option<RationalTime>,
    has_video: bool,
    sample_rate: u32,
    channels: u16,
}

fn parse_audio_rate(raw: &str) -> Option<u32> {
    let s = raw.trim().to_ascii_lowercase();
    if let Some(k) = s.strip_suffix('k') {
        let khz = k.parse::<f64>().ok()?;
        Some((khz * 1000.0).round() as u32)
    } else {
        s.parse::<u32>().ok()
    }
}

fn fcpxml_format_name(width: u32, height: u32, fps: FrameRate) -> String {
    let fps_tag = match fps {
        FrameRate::Fps23_976 => "2398",
        FrameRate::Fps24 => "24",
        FrameRate::Fps25 => "25",
        FrameRate::Fps29_97 => "2997",
        FrameRate::Fps30 => "30",
        FrameRate::Fps50 => "50",
        FrameRate::Fps59_94 => "5994",
        FrameRate::Fps60 => "60",
    };
    if width == 3840 && height == 2160 {
        format!("FFVideoFormat3840x2160p{fps_tag}")
    } else if width == 1920 && height == 1080 {
        format!("FFVideoFormat1080p{fps_tag}")
    } else {
        format!("FFVideoFormat{width}x{height}p{fps_tag}")
    }
}

fn stable_uid(content_hash: &str, path: &std::path::Path) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(content_hash.as_bytes());
    hasher.update(b"|");
    hasher.update(path.to_string_lossy().as_bytes());
    hasher.finalize().to_hex()[..32].to_ascii_uppercase()
}

#[cfg(test)]
mod tests {
    use super::*;
    use sync_model::{DriftWarning, IslandId, SyncConfidence, SyncIsland};

    #[test]
    fn fcpxml_roundtrip_preserves_tracks_same_names_subframe_audio_and_mutes() {
        let mut p = Project::new("Smith Wedding", FrameRate::Fps23_976);
        let cam_a = p.add_track("Cam A", TrackKind::Camera);
        let cam_b = p.add_track("Cam B", TrackKind::Camera);
        let rec = p.add_track("Zoom F8n", TrackKind::ExternalAudio);
        p.tracks[cam_a.0 as usize].mute_scratch_audio_on_export = true;

        // Identical filename C0001.MP4 on two different cards!
        let c0 = p.add_clip(
            cam_a,
            "C0001.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/Card A/C0001.MP4"),
                file_size: 500_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 30.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: None,
            },
            "hash_card_a".into(),
        );
        let c1 = p.add_clip(
            cam_b,
            "C0001.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/Card B/C0001.MP4"),
                file_size: 600_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 25.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: None,
            },
            "hash_card_b".into(),
        );
        let c2 = p.add_clip(
            rec,
            "Ceremony Master.wav",
            MediaMetadata {
                path: PathBuf::from("/Volumes/Zoom F8n/Ceremony Master.wav"),
                file_size: 900_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 60.0,
                frame_rate: None,
                start_timecode: None,
                creation_timestamp_unix: None,
            },
            "hash_zoom".into(),
        );

        p.clips[c0.0 as usize].timeline_offset_seconds = 5.005;
        p.clips[c0.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 28.0,
        };
        p.clips[c1.0 as usize].timeline_offset_seconds = 10.010;
        p.clips[c2.0 as usize].timeline_offset_seconds = 0.0125; // exact 600/48000s sub-frame audio offset
        p.clips[c2.0 as usize].drift_warning = Some(DriftWarning {
            ppm: -35.0,
            estimated_slip_ms: 21.0,
            estimated_slip_frames: 0.50,
            reference_clip_id: c0,
        });
        p.islands.push(SyncIsland {
            id: IslandId(0),
            name: "Sync Group 1".into(),
            clip_ids: vec![c0, c1, c2],
            start_seconds: 0.0,
            duration_seconds: 60.0,
            estimated_wall_time_unix: None,
        });

        let xml = export_fcpxml(&p, &FcpXmlExportOptions::default()).unwrap();
        assert!(xml.contains("<!DOCTYPE fcpxml>"));
        assert!(xml.contains("version=\"1.9\""));
        assert!(xml.contains("adjust-volume amount=\"-96dB\""));
        assert!(xml.contains("DRIFT WARNING: Ceremony Master.wav"));
        assert!(xml.contains("file:///Volumes/Card%20A/C0001.MP4"));
        assert!(xml.contains("file:///Volumes/Card%20B/C0001.MP4"));

        let parsed = parse_fcpxml(&xml).unwrap();
        assert_eq!(parsed.name, "Smith Wedding");
        assert_eq!(parsed.timeline_fps, FrameRate::Fps23_976);
        assert_eq!(parsed.tracks.len(), 3);
        assert_eq!(parsed.clips.len(), 3);
        assert!(parsed.tracks[0].mute_scratch_audio_on_export);
        assert!(!parsed.tracks[1].mute_scratch_audio_on_export);

        // Verify distinct paths survived for the two identical C0001.MP4 filenames
        assert_eq!(
            parsed.clips[0].media.path,
            PathBuf::from("/Volumes/Card A/C0001.MP4")
        );
        assert_eq!(
            parsed.clips[1].media.path,
            PathBuf::from("/Volumes/Card B/C0001.MP4")
        );
        // Verify sub-frame sample precision survived for external audio
        assert!((parsed.clips[2].timeline_offset_seconds - 0.0125).abs() < 1e-6);
    }

    #[test]
    fn parses_resolve_fcpxml_1_8_direct_asset_src() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE fcpxml>
<fcpxml version="1.8">
  <resources>
    <format id="r0" name="FFVideoFormat1080p25" frameDuration="1/25s" width="1920" height="1080"/>
    <asset id="r1" name="A001.MOV" start="0s" duration="250/25s" hasVideo="1" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000" src="file://localhost/Volumes/Shoot/A001.MOV"/>
    <asset id="r2" name="Zoom.WAV" start="0s" duration="480000/48000s" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000" src="file://localhost/Volumes/Shoot/Zoom.WAV"/>
  </resources>
  <library>
    <event name="Resolve Export">
      <project name="Timeline 1">
        <sequence format="r0" duration="10s" tcStart="3600s" tcFormat="NDF">
          <spine>
            <asset-clip ref="r1" offset="3600s" name="A001.MOV" start="0s" duration="10s">
              <asset-clip ref="r2" lane="-1" offset="2s" name="Zoom.WAV" start="0s" duration="10s"/>
            </asset-clip>
          </spine>
        </sequence>
      </project>
    </event>
  </library>
</fcpxml>"#;

        let parsed = parse_fcpxml(xml).unwrap();
        assert_eq!(parsed.timeline_fps, FrameRate::Fps25);
        assert_eq!(parsed.clips.len(), 2);
        assert_eq!(
            parsed.clips[0].media.path,
            PathBuf::from("/Volumes/Shoot/A001.MOV")
        );
        assert_eq!(
            parsed.clips[1].media.path,
            PathBuf::from("/Volumes/Shoot/Zoom.WAV")
        );
        assert!((parsed.clips[0].timeline_offset_seconds - 0.0).abs() < 1e-6);
        assert!((parsed.clips[1].timeline_offset_seconds - 2.0).abs() < 1e-6);
    }

    #[test]
    fn exports_fcpxml_1_9_with_embedded_sony_timecode_and_mixed_fps_formats() {
        let mut p = Project::new("Sony Multicam", FrameRate::Fps23_976);
        let cam_a = p.add_track("A7S3", TrackKind::Camera);
        let cam_b = p.add_track("FX3 60p", TrackKind::Camera);
        let rec = p.add_track("Zoom BWF", TrackKind::ExternalAudio);

        // Sony A7S clip with real embedded TC 14:23:11:05 at 23.976 fps
        let tc_a = RationalTime::snap_to_frame(14.0 * 3600.0 + 23.0 * 60.0 + 11.0 + 5.0 * (1001.0 / 24_000.0), FrameRate::Fps23_976);
        // Sony FX3 59.94 fps clip with embedded TC 14:23:15:10
        let tc_b = RationalTime::snap_to_frame(14.0 * 3600.0 + 23.0 * 60.0 + 15.0 + 10.0 * (1001.0 / 60_000.0), FrameRate::Fps59_94);
        // BWF WAV with embedded TimeReference at 14:23:00.000
        let tc_rec = RationalTime::from_seconds_quantized(14.0 * 3600.0 + 23.0 * 60.0, 48_000);

        let c0 = p.add_clip(
            cam_a,
            "A7S19266.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/CamA/A7S19266.MP4"),
                file_size: 1_000_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 30.03,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: Some(tc_a),
                creation_timestamp_unix: None,
            },
            "hash_a7s".into(),
        );
        let c1 = p.add_clip(
            cam_b,
            "FX300012.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/CamB/FX300012.MP4"),
                file_size: 2_000_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 20.02,
                frame_rate: Some(FrameRate::Fps59_94),
                start_timecode: Some(tc_b),
                creation_timestamp_unix: None,
            },
            "hash_fx3".into(),
        );
        let c2 = p.add_clip(
            rec,
            "ZOOM001.WAV",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/Audio/ZOOM001.WAV"),
                file_size: 3_000_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 45.0,
                frame_rate: None,
                start_timecode: Some(tc_rec),
                creation_timestamp_unix: None,
            },
            "hash_bwf".into(),
        );
        p.clips[c0.0 as usize].timeline_offset_seconds = 11.0;
        p.clips[c1.0 as usize].timeline_offset_seconds = 15.0;
        p.clips[c2.0 as usize].timeline_offset_seconds = 0.0;

        let xml = export_fcpxml(&p, &FcpXmlExportOptions::default()).unwrap();
        assert!(xml.contains("<fcpxml version=\"1.9\">"));
        // Two formats declared: r1 (23.976 sequence) and r2 (59.94 native clip format)
        assert!(xml.contains("id=\"r1\" name=\"FFVideoFormat1080p2398\" frameDuration=\"1001/24000s\""));
        assert!(xml.contains("id=\"r2\" name=\"FFVideoFormat1080p5994\" frameDuration=\"1001/60000s\""));

        // Exact matching non-zero SMPTE start timecode on both <asset> and <asset-clip>
        let tc_a_str = tc_a.to_fcpxml_string();
        let tc_b_str = tc_b.to_fcpxml_string();
        assert!(xml.contains(&format!("name=\"A7S19266.MP4\"")));
        assert_eq!(xml.matches(&format!("start=\"{tc_a_str}\"")).count(), 2);
        assert_eq!(xml.matches(&format!("start=\"{tc_b_str}\"")).count(), 2);
        // 59.94 clip references its native r2 format on both <asset> and <asset-clip>
        assert!(xml.contains("name=\"FX300012.MP4\""));
        assert_eq!(xml.matches("format=\"r2\"").count(), 2);

        // Round-trip parse preserves embedded timecodes and mixed clip FPS!
        let parsed = parse_fcpxml(&xml).unwrap();
        assert_eq!(parsed.timeline_fps, FrameRate::Fps23_976);
        let a7s = parsed.clips.iter().find(|c| c.name == "A7S19266.MP4").unwrap();
        let fx3 = parsed.clips.iter().find(|c| c.name == "FX300012.MP4").unwrap();
        let bwf = parsed.clips.iter().find(|c| c.name == "ZOOM001.WAV").unwrap();
        assert_eq!(a7s.media.frame_rate, Some(FrameRate::Fps23_976));
        assert_eq!(fx3.media.frame_rate, Some(FrameRate::Fps59_94));
        assert!((a7s.media.start_timecode.unwrap().to_seconds() - tc_a.to_seconds()).abs() < 1e-6);
        assert!((fx3.media.start_timecode.unwrap().to_seconds() - tc_b.to_seconds()).abs() < 1e-6);
        assert!((bwf.media.start_timecode.unwrap().to_seconds() - tc_rec.to_seconds()).abs() < 1e-6);
    }
}
