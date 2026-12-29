use crate::uri::{file_uri_to_path, path_to_file_uri};
use quick_xml::events::{BytesDecl, BytesEnd, BytesStart, Event};
use quick_xml::{Reader, Writer};
use std::collections::{BTreeMap, HashMap};
use std::io::Cursor;
use std::path::PathBuf;
use sync_model::{
    ClipId, FrameRate, ImportedTimelineFormat, MediaMetadata, MetadataProvenance, Project,
    RationalTime, RetimingKind, SyncStatus, TrackId, TrackKind, UnmatchedExportMode,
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

/// Supported FCPXML schema versions for DaVinci Resolve and Final Cut Pro.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum FcpXmlVersion {
    /// FCPXML 1.9 — DaVinci Resolve 17+, FCP 10.5+.
    V1_9,
    /// FCPXML 1.10 — DaVinci Resolve 18+, FCP 10.6+.
    #[default]
    V1_10,
    /// FCPXML 1.11 — DaVinci Resolve 19+, FCP 10.6.6+.
    V1_11,
    /// FCPXML 1.12 — FCP 10.8+.
    V1_12,
    /// FCPXML 1.13 — DaVinci Resolve 20+, FCP 11+.
    V1_13,
    /// FCPXML 1.14 — FCP 11.x / current Apple DTD schema.
    V1_14,
}

impl FcpXmlVersion {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::V1_9 => "1.9",
            Self::V1_10 => "1.10",
            Self::V1_11 => "1.11",
            Self::V1_12 => "1.12",
            Self::V1_13 => "1.13",
            Self::V1_14 => "1.14",
        }
    }

    pub fn from_str_opt(raw: &str) -> Option<Self> {
        match raw.trim() {
            "1.9" => Some(Self::V1_9),
            "1.10" => Some(Self::V1_10),
            "1.11" => Some(Self::V1_11),
            "1.12" => Some(Self::V1_12),
            "1.13" => Some(Self::V1_13),
            "1.14" => Some(Self::V1_14),
            _ => None,
        }
    }
}

/// Output timeline shape inside Final Cut Pro and DaVinci Resolve.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FcpXmlTimelineMode {
    /// Traditional stacked multicam timeline (Camera 1 on V1 primary storyline, Camera 2..N on V2..Vn, Audio on A1..An).
    StackedTimeline,
    /// Native Final Cut Pro / DaVinci Resolve Multicam Clip (`<media><multicam>` + standalone `<mc-clip>` in `<event>` + ready `<project>`).
    NativeMulticam,
    /// Both: exports `<media><multicam>` + standalone `<mc-clip>` in `<event>`, a `<project>` with `<mc-clip>`, AND the standard stacked `<project>` timeline.
    BothTimelineAndMulticam,
}

/// Configuration for FCPXML (v1.9–v1.14) export targeting DaVinci Resolve and Final Cut Pro.
#[derive(Debug, Clone)]
pub struct FcpXmlExportOptions {
    pub version: FcpXmlVersion,
    pub event_name: String,
    pub width: u32,
    pub height: u32,
    /// Sequence starting timecode in seconds (default 3600.0 = 01:00:00:00, Resolve standard).
    pub start_timecode_seconds: f64,
    pub drop_frame: bool,
    pub timeline_mode: FcpXmlTimelineMode,
    /// When true, clips carrying a `DriftWarning` receive an FCPXML `<timeMap>` speed conform.
    /// Defaults to `false` because DaVinci Resolve wraps `<timeMap>` clips in Compound Clips.
    pub apply_drift_correction: bool,
    pub include_island_markers: bool,
    pub include_drift_markers: bool,
    pub include_unmatched_markers: bool,
    pub unmatched_mode: UnmatchedExportMode,
    /// Optional explicit primary camera track for Native Multicam active video angle (and stacked V1).
    /// When `None`, automatically selects the camera track whose earliest clip starts first.
    pub primary_video_track_id: Option<TrackId>,
    /// Optional explicit master audio track for Native Multicam active audio angle.
    /// When `None`, enables all external audio recorder angles simultaneously (or falls back to primary camera audio).
    pub master_audio_track_id: Option<TrackId>,
}

impl Default for FcpXmlExportOptions {
    fn default() -> Self {
        Self {
            version: FcpXmlVersion::V1_10,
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
            unmatched_mode: UnmatchedExportMode::KeepOnTrack,
            primary_video_track_id: None,
            master_audio_track_id: None,
        }
    }
}

impl FcpXmlExportOptions {
    /// Populate resolution, start TC, DF/NDF, and version from original imported `timeline_metadata`.
    pub fn from_project(project: &Project) -> Self {
        let tm = &project.timeline_metadata;
        let version = tm
            .imported_format_version
            .as_deref()
            .and_then(FcpXmlVersion::from_str_opt)
            .unwrap_or(FcpXmlVersion::V1_10);
        Self {
            version,
            width: tm.width.filter(|&w| w > 0).unwrap_or(1920),
            height: tm.height.filter(|&h| h > 0).unwrap_or(1080),
            start_timecode_seconds: tm.start_timecode_seconds.unwrap_or(3600.0),
            drop_frame: tm.drop_frame.unwrap_or(false) && project.timeline_fps.is_drop_frame_capable(),
            ..Default::default()
        }
    }
}

/// Export a synced `Project` into a DaVinci Resolve-compatible FCPXML (v1.9–v1.13) document.
///
/// Design details for Resolve reliability:
/// - Camera 1 sits directly on the primary `<spine>` (`V1`) with sequential `<gap>` elements
///   between stop-start takes (matching Resolve's own native FCPXML export, with no empty V1
///   track and no Compound Clip wrappers). Additional cameras attach on `lane="1", "2", ...`
///   (`V2..Vn`) and external audio tracks attach on `lane="-1", "-2", ...` (`A1..An`).
/// - Every unique media path gets a distinct `<asset id="rN" uid="...">` + `<media-rep>` with
///   full `file://` URI, native `<format>`, and embedded SMPTE `start` timecode so Resolve
///   links directly to Media Pool clips without timecode-extent mismatches or filename collisions.
/// - Video clips snap to timeline frame boundaries (`RationalTime::snap_to_frame`); external audio
///   preserves sub-frame sample precision (`1/48000s` or source sample rate).
/// - Camera tracks with `mute_scratch_audio_on_export = true` emit `<adjust-volume amount="-96dB"/>`
///   so picture remains active while scratch audio is silenced.
pub fn export_fcpxml(
    project: &Project,
    opts: &FcpXmlExportOptions,
) -> Result<String, InterchangeError> {
    let prepared = project.prepared_for_export(opts.unmatched_mode);
    let project = &prepared;
    let mut writer = Writer::new_with_indent(Cursor::new(Vec::new()), b' ', 2);

    // XML declaration + FCPXML DOCTYPE
    writer.write_event(Event::Decl(BytesDecl::new("1.0", Some("UTF-8"), None)))?;
    writer.write_event(Event::DocType(quick_xml::events::BytesText::new("fcpxml")))?;

    let mut root = BytesStart::new("fcpxml");
    root.push_attribute(("version", opts.version.as_str()));
    writer.write_event(Event::Start(root))?;

    // Build format & asset tables
    let seq_fps = project.timeline_fps;
    let seq_frame_dur = seq_fps.frame_duration();
    let seq_format_name = fcpxml_format_name(opts.width, opts.height, seq_fps);

    // Pre-group clips by track once in O(n) to avoid repeated O(tracks * clips) scans.
    let mut clips_by_track: HashMap<TrackId, Vec<usize>> = HashMap::new();
    for (idx, clip) in project.clips.iter().enumerate() {
        clips_by_track.entry(clip.track_id).or_default().push(idx);
    }
    for indices in clips_by_track.values_mut() {
        indices.sort_by(|&a, &b| {
            project.clips[a]
                .timeline_offset_seconds
                .total_cmp(&project.clips[b].timeline_offset_seconds)
                .then_with(|| project.clips[a].id.0.cmp(&project.clips[b].id.0))
        });
    }

    let track_by_id: HashMap<TrackId, &sync_model::Track> =
        project.tracks.iter().map(|t| (t.id, t)).collect();

    // Primary storyline track (V1 = lane 0): user-selected camera if valid, else first Camera track.
    // Remaining Camera tracks get lanes +1, +2, ... (V2, V3, ...).
    // ExternalAudio tracks get lanes -1, -2, ... (A1, A2, ...).
    let primary_track_id: Option<TrackId> = opts
        .primary_video_track_id
        .filter(|tid| {
            track_by_id
                .get(tid)
                .map(|t| t.kind == TrackKind::Camera)
                .unwrap_or(false)
        })
        .or_else(|| {
            project
                .tracks
                .iter()
                .find(|t| t.kind == TrackKind::Camera)
                .map(|t| t.id)
        });

    let mut track_lanes: HashMap<TrackId, i32> = HashMap::new();
    let mut cam_lane = 0i32;
    let mut aud_lane = 0i32;
    for track in &project.tracks {
        match track.kind {
            TrackKind::Camera => {
                if Some(track.id) == primary_track_id {
                    track_lanes.insert(track.id, 0);
                } else {
                    cam_lane += 1;
                    track_lanes.insert(track.id, cam_lane);
                }
            }
            TrackKind::ExternalAudio => {
                aud_lane -= 1;
                track_lanes.insert(track.id, aud_lane);
            }
        }
    }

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
                if let std::collections::hash_map::Entry::Vacant(e) = format_ids.entry(clip_fps) {
                    let fid = format!("r{next_res_num}");
                    next_res_num += 1;
                    e.insert(fid.clone());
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
        if let std::collections::hash_map::Entry::Vacant(e) = asset_ids.entry(key) {
            let rid = format!("r{next_res_num}");
            next_res_num += 1;
            e.insert(rid.clone());
            ordered_assets.push((rid, idx));
        }
    }

    // Sequence audio sample rate (real imported/project sample rate, falling back to 48 kHz only if genuinely absent)
    let seq_audio_sr = project
        .timeline_metadata
        .audio_sample_rate
        .filter(|&sr| sr > 0)
        .or_else(|| {
            project
                .clips
                .iter()
                .map(|c| c.media.sample_rate)
                .find(|&sr| sr > 0)
        })
        .unwrap_or(48_000);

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
        let clip_sr = if clip.media.sample_rate > 0 {
            clip.media.sample_rate
        } else {
            seq_audio_sr
        };
        let asset_start = match clip.media.start_timecode {
            Some(tc) if is_video => RationalTime::snap_to_frame(tc.to_seconds(), clip_fps),
            Some(tc) => RationalTime::from_seconds_quantized(tc.to_seconds(), clip_sr as i64),
            None => RationalTime::ZERO,
        };
        let asset_dur = if is_video {
            RationalTime::snap_to_frame(clip.media.duration_seconds, clip_fps)
        } else {
            RationalTime::from_seconds_quantized(clip.media.duration_seconds, clip_sr as i64)
        };
        let start_s = asset_start.to_fcpxml_string();
        let dur_s = asset_dur.to_fcpxml_string();
        let has_audio = !is_video || clip.media.channels > 0;
        let ch_s = clip.media.channels.max(1).to_string();
        let sr_s = clip_sr.to_string();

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
        if has_audio {
            asset_el.push_attribute(("hasAudio", "1"));
            asset_el.push_attribute(("audioSources", "1"));
            asset_el.push_attribute(("audioChannels", ch_s.as_str()));
            asset_el.push_attribute(("audioRate", sr_s.as_str()));
        }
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
    let tc_format = if opts.drop_frame && seq_fps.is_drop_frame_capable() {
        "DF"
    } else {
        "NDF"
    };

    // Native Multicam resource (`<media id="rMC"><multicam>...</multicam></media>`)
    // Emitted for both `NativeMulticam` and `BothTimelineAndMulticam`.
    let include_multicam = matches!(
        opts.timeline_mode,
        FcpXmlTimelineMode::NativeMulticam | FcpXmlTimelineMode::BothTimelineAndMulticam
    );
    let mut primary_video_angle_id: Option<String> = None;
    let mut active_audio_angle_ids: Vec<String> = Vec::new();

    if include_multicam {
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

        // Separate unmatched clips into a dedicated "Unmatched" angle ONLY when the project
        // actually has synchronized clips (so pure no-sync roundtrips keep camera angle grouping).
        let has_any_synced = project
            .clips
            .iter()
            .any(|c| matches!(c.status, SyncStatus::Synced { .. } | SyncStatus::Locked));
        let mut unmatched_clip_indices: Vec<usize> = Vec::new();

        // Emit camera angles first, then external audio angles, then optional Unmatched angle(s).
        let mut ordered_tracks: Vec<&sync_model::Track> = project.tracks.iter().collect();
        ordered_tracks.sort_by_key(|t| match t.kind {
            TrackKind::Camera => (0u8, t.id.0),
            TrackKind::ExternalAudio => (1u8, t.id.0),
        });

        // Track metadata for smart default camera & master audio selection:
        // (earliest_start_sec, track_id, angle_id, is_muted)
        let mut emitted_cam_angles: Vec<(f64, TrackId, String, bool)> = Vec::new();
        let mut emitted_ext_audio_angles: Vec<(TrackId, String)> = Vec::new();

        for track in ordered_tracks {
            let is_video = track.kind == TrackKind::Camera;
            let raw_indices = clips_by_track
                .get(&track.id)
                .map(Vec::as_slice)
                .unwrap_or(&[]);

            let mut active_indices: Vec<usize> = Vec::with_capacity(raw_indices.len());
            for &idx in raw_indices {
                if has_any_synced && matches!(project.clips[idx].status, SyncStatus::Unmatched) {
                    unmatched_clip_indices.push(idx);
                } else {
                    active_indices.push(idx);
                }
            }

            if active_indices.is_empty() && !raw_indices.is_empty() {
                // Every clip on this track was moved into the dedicated Unmatched angle.
                continue;
            }

            let track_audio_sr = active_indices
                .iter()
                .map(|&i| project.clips[i].media.sample_rate)
                .find(|&sr| sr > 0)
                .unwrap_or(seq_audio_sr);

            // Partition overlapping clips on the same track into deterministic overflow angles
            // so ZERO synchronized clips are ever silently displaced!
            let lanes = if active_indices.is_empty() {
                vec![Vec::new()]
            } else {
                partition_multicam_angle_lanes(
                    &active_indices,
                    project,
                    is_video,
                    seq_fps,
                    opts.apply_drift_correction,
                )
            };

            for (lane_idx, lane_clips) in lanes.iter().enumerate() {
                let angle_id = if lane_idx == 0 {
                    format!("angle_{}", track.id.0)
                } else {
                    format!("angle_{}_ov{}", track.id.0, lane_idx + 1)
                };
                let angle_name = if lane_idx == 0 {
                    track.name.clone()
                } else {
                    format!("{} (Overflow {})", track.name, lane_idx + 1)
                };

                if is_video && !lane_clips.is_empty() {
                    let earliest = project.clips[lane_clips[0]].timeline_offset_seconds.max(0.0);
                    emitted_cam_angles.push((
                        earliest,
                        track.id,
                        angle_id.clone(),
                        track.mute_scratch_audio_on_export,
                    ));
                } else if !is_video && !lane_clips.is_empty() {
                    emitted_ext_audio_angles.push((track.id, angle_id.clone()));
                }

                write_multicam_angle(
                    &mut writer,
                    &angle_name,
                    &angle_id,
                    lane_clips,
                    project,
                    is_video,
                    track.mute_scratch_audio_on_export,
                    seq_fps,
                    track_audio_sr,
                    &asset_ids,
                    &format_ids,
                    opts.apply_drift_correction,
                )?;
            }
        }

        // Emit dedicated "Unmatched" angle(s) for unmatched clips so they stay accessible without
        // polluting synchronized camera/recorder angles.
        if !unmatched_clip_indices.is_empty() {
            unmatched_clip_indices.sort_by(|&a, &b| {
                project.clips[a]
                    .timeline_offset_seconds
                    .total_cmp(&project.clips[b].timeline_offset_seconds)
                    .then_with(|| project.clips[a].id.0.cmp(&project.clips[b].id.0))
            });
            let unmatched_lanes = partition_multicam_angle_lanes(
                &unmatched_clip_indices,
                project,
                true,
                seq_fps,
                opts.apply_drift_correction,
            );
            for (lane_idx, lane_clips) in unmatched_lanes.iter().enumerate() {
                let angle_id = if lane_idx == 0 {
                    "angle_unmatched".to_string()
                } else {
                    format!("angle_unmatched_ov{}", lane_idx + 1)
                };
                let angle_name = if lane_idx == 0 {
                    "Unmatched".to_string()
                } else {
                    format!("Unmatched (Overflow {})", lane_idx + 1)
                };
                let mut angle_el = BytesStart::new("mc-angle");
                angle_el.push_attribute(("name", angle_name.as_str()));
                angle_el.push_attribute(("angleID", angle_id.as_str()));
                writer.write_event(Event::Start(angle_el))?;

                let mut cursor_rt = RationalTime::ZERO;
                for &idx in lane_clips {
                    let clip = &project.clips[idx];
                    let clip_is_video = track_by_id
                        .get(&clip.track_id)
                        .map(|t| t.kind == TrackKind::Camera)
                        .unwrap_or(true);
                    let clip_sr = if clip.media.sample_rate > 0 {
                        clip.media.sample_rate
                    } else {
                        seq_audio_sr
                    };
                    let clip_start_rt = if clip_is_video {
                        RationalTime::snap_to_frame(clip.timeline_offset_seconds.max(0.0), seq_fps)
                    } else {
                        RationalTime::from_seconds_quantized(
                            clip.timeline_offset_seconds.max(0.0),
                            clip_sr as i64,
                        )
                    };
                    let gap_sec = clip_start_rt.to_seconds() - cursor_rt.to_seconds();
                    if gap_sec > 1e-6 {
                        let gap_dur = if clip_is_video {
                            RationalTime::snap_to_frame(gap_sec, seq_fps)
                        } else {
                            RationalTime::from_seconds_quantized(gap_sec, clip_sr as i64)
                        };
                        if gap_dur.num > 0 {
                            let gap_off_s = cursor_rt.to_fcpxml_string();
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
                    let mute_audio = track_by_id
                        .get(&clip.track_id)
                        .map(|t| t.mute_scratch_audio_on_export)
                        .unwrap_or(false);
                    let placed_dur_sec = write_asset_clip(
                        &mut writer,
                        clip,
                        rid,
                        asset_fmt_id,
                        clip_fps,
                        None,
                        clip_is_video,
                        mute_audio,
                        seq_fps,
                        opts.apply_drift_correction,
                        clip_start_rt.to_seconds(),
                    )?;
                    cursor_rt = if clip_is_video {
                        RationalTime::snap_to_frame(
                            clip_start_rt.to_seconds() + placed_dur_sec,
                            seq_fps,
                        )
                    } else {
                        RationalTime::from_seconds_quantized(
                            clip_start_rt.to_seconds() + placed_dur_sec,
                            clip_sr as i64,
                        )
                    };
                }
                writer.write_event(Event::End(BytesEnd::new("mc-angle")))?;
            }
        }

        // Smart default camera selection:
        // 1) User-selected primary_video_track_id if it has an emitted camera angle.
        // 2) Otherwise the camera angle whose earliest synchronized clip begins FIRST on the timeline.
        if let Some(wanted_cam) = opts.primary_video_track_id {
            if let Some((_, _, aid, _)) = emitted_cam_angles.iter().find(|x| x.1 == wanted_cam) {
                primary_video_angle_id = Some(aid.clone());
            }
        }
        if primary_video_angle_id.is_none() {
            primary_video_angle_id = emitted_cam_angles
                .iter()
                .min_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1 .0.cmp(&b.1 .0)))
                .map(|x| x.2.clone());
        }

        // Smart master audio selection:
        // 1) User-selected master_audio_track_id (if it matches an external audio or camera track).
        // 2) Otherwise ALL external audio angles enabled simultaneously so multi-recorder shoots play together.
        // 3) Fallback to earliest non-muted camera angle (or primary camera) when no external audio exists.
        if let Some(wanted_aud) = opts.master_audio_track_id {
            let matching_ext: Vec<String> = emitted_ext_audio_angles
                .iter()
                .filter(|(tid, _)| *tid == wanted_aud)
                .map(|(_, aid)| aid.clone())
                .collect();
            if !matching_ext.is_empty() {
                active_audio_angle_ids = matching_ext;
            } else if let Some((_, _, aid, _)) =
                emitted_cam_angles.iter().find(|x| x.1 == wanted_aud)
            {
                active_audio_angle_ids.push(aid.clone());
            }
        }
        if active_audio_angle_ids.is_empty() {
            if !emitted_ext_audio_angles.is_empty() {
                active_audio_angle_ids = emitted_ext_audio_angles
                    .iter()
                    .map(|(_, aid)| aid.clone())
                    .collect();
            } else if let Some(unmuted_cam) = emitted_cam_angles
                .iter()
                .filter(|x| !x.3)
                .min_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1 .0.cmp(&b.1 .0)))
            {
                active_audio_angle_ids.push(unmuted_cam.2.clone());
            } else if let Some(ref vid_aid) = primary_video_angle_id {
                active_audio_angle_ids.push(vid_aid.clone());
            }
        }

        writer.write_event(Event::End(BytesEnd::new("multicam")))?;
        writer.write_event(Event::End(BytesEnd::new("media")))?;
    }

    writer.write_event(Event::End(BytesEnd::new("resources")))?;

    // <library><event>
    writer.write_event(Event::Start(BytesStart::new("library")))?;

    let mut ev_el = BytesStart::new("event");
    ev_el.push_attribute(("name", opts.event_name.as_str()));
    writer.write_event(Event::Start(ev_el))?;

    let seq_audio_rate_str = format_fcpxml_audio_rate(seq_audio_sr);
    let dur_str = total_dur.to_fcpxml_string();
    let tc_start_str = tc_start.to_fcpxml_string();
    let marker_dur_s = seq_frame_dur.to_fcpxml_string();

    // Emit standalone <mc-clip> directly in <event> (immediately visible in FCP Event Browser
    // for Angle Viewer) + ready-to-edit Multicam <project> when NativeMulticam or Both is selected.
    if include_multicam {
        let mc_name = format!("{} (Multicam)", project.name);
        write_mc_clip_element(
            &mut writer,
            &mc_name,
            "0s",
            &dur_str,
            primary_video_angle_id.as_deref(),
            &active_audio_angle_ids,
            project,
            opts,
            seq_fps,
            &marker_dur_s,
        )?;

        let mc_proj_name = if opts.timeline_mode == FcpXmlTimelineMode::BothTimelineAndMulticam {
            format!("{} (Multicam)", project.name)
        } else {
            project.name.clone()
        };
        let mut proj_el = BytesStart::new("project");
        proj_el.push_attribute(("name", mc_proj_name.as_str()));
        writer.write_event(Event::Start(proj_el))?;

        let mut seq_el = BytesStart::new("sequence");
        seq_el.push_attribute(("format", "r1"));
        seq_el.push_attribute(("duration", dur_str.as_str()));
        seq_el.push_attribute(("tcStart", tc_start_str.as_str()));
        seq_el.push_attribute(("tcFormat", tc_format));
        seq_el.push_attribute(("audioLayout", "stereo"));
        seq_el.push_attribute(("audioRate", seq_audio_rate_str.as_str()));
        writer.write_event(Event::Start(seq_el))?;
        writer.write_event(Event::Start(BytesStart::new("spine")))?;

        write_mc_clip_element(
            &mut writer,
            &mc_name,
            &tc_start_str,
            &dur_str,
            primary_video_angle_id.as_deref(),
            &active_audio_angle_ids,
            project,
            opts,
            seq_fps,
            &marker_dur_s,
        )?;

        writer.write_event(Event::End(BytesEnd::new("spine")))?;
        writer.write_event(Event::End(BytesEnd::new("sequence")))?;
        writer.write_event(Event::End(BytesEnd::new("project")))?;
    }

    // Emit standard stacked synchronized <project> for StackedTimeline and BothTimelineAndMulticam.
    if matches!(
        opts.timeline_mode,
        FcpXmlTimelineMode::StackedTimeline | FcpXmlTimelineMode::BothTimelineAndMulticam
    ) {
        let mut proj_el = BytesStart::new("project");
        proj_el.push_attribute(("name", project.name.as_str()));
        writer.write_event(Event::Start(proj_el))?;

        let mut seq_el = BytesStart::new("sequence");
        seq_el.push_attribute(("format", "r1"));
        seq_el.push_attribute(("duration", dur_str.as_str()));
        seq_el.push_attribute(("tcStart", tc_start_str.as_str()));
        seq_el.push_attribute(("tcFormat", tc_format));
        seq_el.push_attribute(("audioLayout", "stereo"));
        seq_el.push_attribute(("audioRate", seq_audio_rate_str.as_str()));
        writer.write_event(Event::Start(seq_el))?;
        writer.write_event(Event::Start(BytesStart::new("spine")))?;

        struct SpineItem {
            seq_start_rt: RationalTime,
            seq_dur_rt: RationalTime,
            local_start_rt: RationalTime,
            clip_idx: Option<usize>,
        }

        let mut spine_items: Vec<SpineItem> = Vec::new();
        let mut overflow_primary_indices: Vec<usize> = Vec::new();
        let primary_indices: Vec<usize> = primary_track_id
            .and_then(|ptid| clips_by_track.get(&ptid))
            .cloned()
            .unwrap_or_default();

        let mut cursor_rt = RationalTime::ZERO;
        for idx in primary_indices {
            let clip = &project.clips[idx];
            let clip_start_rt =
                RationalTime::snap_to_frame(clip.timeline_offset_seconds.max(0.0), seq_fps);
            // NEVER silently shift an overlapping primary-track clip forward!
            // Place it on a connected video lane at its exact synchronized offset.
            if clip_start_rt.to_seconds() + 1e-6 < cursor_rt.to_seconds() {
                overflow_primary_indices.push(idx);
                continue;
            }
            let gap_sec = clip_start_rt.to_seconds() - cursor_rt.to_seconds();
            if gap_sec > 1e-6 {
                let gap_dur = RationalTime::snap_to_frame(gap_sec, seq_fps);
                if gap_dur.num > 0 {
                    spine_items.push(SpineItem {
                        seq_start_rt: cursor_rt,
                        seq_dur_rt: gap_dur,
                        local_start_rt: RationalTime::ZERO,
                        clip_idx: None,
                    });
                    cursor_rt = clip_start_rt;
                }
            }

            let clip_fps = clip.media.frame_rate.unwrap_or(seq_fps);
            let (clip_src_start, clip_dur, _, _) =
                compute_clip_timing(clip, true, clip_fps, seq_fps, opts.apply_drift_correction);
            spine_items.push(SpineItem {
                seq_start_rt: cursor_rt,
                seq_dur_rt: clip_dur,
                local_start_rt: clip_src_start,
                clip_idx: Some(idx),
            });
            cursor_rt = RationalTime::snap_to_frame(
                cursor_rt.to_seconds() + clip_dur.to_seconds(),
                seq_fps,
            );
        }

        let tail_sec = total_dur.to_seconds() - cursor_rt.to_seconds();
        if spine_items.is_empty() || tail_sec > 1e-6 {
            let tail_dur = if spine_items.is_empty() {
                total_dur
            } else {
                RationalTime::snap_to_frame(tail_sec, seq_fps)
            };
            if tail_dur.num > 0 {
                spine_items.push(SpineItem {
                    seq_start_rt: cursor_rt,
                    seq_dur_rt: tail_dur,
                    local_start_rt: RationalTime::ZERO,
                    clip_idx: None,
                });
            }
        }

        // Binary search covering spine item in O(log n) instead of O(n) scan.
        let find_spine_index = |seq_sec: f64| -> usize {
            let idx = spine_items.partition_point(|item| item.seq_start_rt.to_seconds() <= seq_sec + 1e-6);
            idx.saturating_sub(1)
        };

        let overflow_set: std::collections::HashSet<usize> =
            overflow_primary_indices.iter().copied().collect();

        // Attach non-primary clips (V2..Vn, A1..An) AND any overlapping primary clips
        // to their covering spine item without altering their exact timeline offsets.
        let mut attached_clips: Vec<Vec<usize>> = vec![Vec::new(); spine_items.len()];
        let mut connected_indices: Vec<usize> = (0..project.clips.len())
            .filter(|&i| {
                Some(project.clips[i].track_id) != primary_track_id || overflow_set.contains(&i)
            })
            .collect();
        let overflow_lane = cam_lane + 1;
        connected_indices.sort_by(|&a, &b| {
            let la = if overflow_set.contains(&a) {
                overflow_lane
            } else {
                track_lanes.get(&project.clips[a].track_id).copied().unwrap_or(0)
            };
            let lb = if overflow_set.contains(&b) {
                overflow_lane
            } else {
                track_lanes.get(&project.clips[b].track_id).copied().unwrap_or(0)
            };
            la.cmp(&lb).then_with(|| {
                project.clips[a]
                    .timeline_offset_seconds
                    .total_cmp(&project.clips[b].timeline_offset_seconds)
            })
        });
        for idx in connected_indices {
            let si = find_spine_index(project.clips[idx].timeline_offset_seconds.max(0.0));
            attached_clips[si].push(idx);
        }

        // Attach timeline markers to their covering spine item.
        let mut attached_markers: Vec<Vec<(f64, String)>> = vec![Vec::new(); spine_items.len()];
        for (m_sec, m_label) in collect_timeline_markers(project, opts) {
            let si = find_spine_index(m_sec.max(0.0));
            attached_markers[si].push((m_sec.max(0.0), m_label));
        }

        let tc_start_sec = tc_start.to_seconds();
        for (si, item) in spine_items.iter().enumerate() {
            let item_seq_origin = item.seq_start_rt.to_seconds();
            let item_local_start = item.local_start_rt.to_seconds();
            let item_abs_offset =
                RationalTime::snap_to_frame(tc_start_sec + item_seq_origin, seq_fps);
            let children = &attached_clips[si];
            let markers = &attached_markers[si];

            match item.clip_idx {
                None => {
                    let off_s = item_abs_offset.to_fcpxml_string();
                    let gap_dur_s = item.seq_dur_rt.to_fcpxml_string();
                    let mut gap_el = BytesStart::new("gap");
                    gap_el.push_attribute(("name", "Gap"));
                    gap_el.push_attribute(("offset", off_s.as_str()));
                    gap_el.push_attribute(("start", "0s"));
                    gap_el.push_attribute(("duration", gap_dur_s.as_str()));

                    if children.is_empty() && markers.is_empty() {
                        writer.write_event(Event::Empty(gap_el))?;
                    } else {
                        writer.write_event(Event::Start(gap_el))?;
                        for &c_idx in children {
                            let c = &project.clips[c_idx];
                            let track = track_by_id.get(&c.track_id).copied();
                            let is_video =
                                track.map(|t| t.kind == TrackKind::Camera).unwrap_or(false);
                            let mute_audio = track
                                .map(|t| t.mute_scratch_audio_on_export)
                                .unwrap_or(false);
                            let lane = if overflow_set.contains(&c_idx) {
                                overflow_lane
                            } else {
                                track_lanes.get(&c.track_id).copied().unwrap_or(1)
                            };
                            let key = (c.media.path.clone(), c.content_hash.clone());
                            let rid = asset_ids.get(&key).unwrap();
                            let c_fps = c.media.frame_rate.unwrap_or(seq_fps);
                            let c_fmt = format_ids.get(&c_fps).map(String::as_str).unwrap_or("r1");
                            let child_off_sec =
                                item_local_start + (c.timeline_offset_seconds - item_seq_origin);
                            let _ = write_asset_clip(
                                &mut writer,
                                c,
                                rid,
                                c_fmt,
                                c_fps,
                                Some(lane),
                                is_video,
                                mute_audio,
                                seq_fps,
                                opts.apply_drift_correction,
                                child_off_sec,
                            )?;
                        }
                        for (m_sec, m_label) in markers {
                            let local_m = item_local_start + (*m_sec - item_seq_origin);
                            let m_rt = RationalTime::snap_to_frame(local_m, seq_fps);
                            let m_s = m_rt.to_fcpxml_string();
                            let mut m = BytesStart::new("marker");
                            m.push_attribute(("start", m_s.as_str()));
                            m.push_attribute(("duration", marker_dur_s.as_str()));
                            m.push_attribute(("value", m_label.as_str()));
                            writer.write_event(Event::Empty(m))?;
                        }
                        writer.write_event(Event::End(BytesEnd::new("gap")))?;
                    }
                }
                Some(p_idx) => {
                    let p_clip = &project.clips[p_idx];
                    let p_track = track_by_id.get(&p_clip.track_id).copied();
                    let p_mute = p_track
                        .map(|t| t.mute_scratch_audio_on_export)
                        .unwrap_or(false);
                    let p_key = (p_clip.media.path.clone(), p_clip.content_hash.clone());
                    let p_rid = asset_ids.get(&p_key).unwrap();
                    let p_fps = p_clip.media.frame_rate.unwrap_or(seq_fps);
                    let p_fmt = format_ids.get(&p_fps).map(String::as_str).unwrap_or("r1");

                    let _ = write_asset_clip_with_children(
                        &mut writer,
                        p_clip,
                        p_rid,
                        p_fmt,
                        p_fps,
                        None, // V1 primary storyline — no lane attribute!
                        true,
                        p_mute,
                        seq_fps,
                        opts.apply_drift_correction,
                        item_abs_offset.to_seconds(),
                        !children.is_empty() || !markers.is_empty(),
                        |w| {
                            for &c_idx in children {
                                let c = &project.clips[c_idx];
                                let track = track_by_id.get(&c.track_id).copied();
                                let is_video =
                                    track.map(|t| t.kind == TrackKind::Camera).unwrap_or(false);
                                let mute_audio = track
                                    .map(|t| t.mute_scratch_audio_on_export)
                                    .unwrap_or(false);
                                let lane = if overflow_set.contains(&c_idx) {
                                    overflow_lane
                                } else {
                                    track_lanes.get(&c.track_id).copied().unwrap_or(1)
                                };
                                let key = (c.media.path.clone(), c.content_hash.clone());
                                let rid = asset_ids.get(&key).unwrap();
                                let c_fps = c.media.frame_rate.unwrap_or(seq_fps);
                                let c_fmt =
                                    format_ids.get(&c_fps).map(String::as_str).unwrap_or("r1");
                                let child_off_sec = item_local_start
                                    + (c.timeline_offset_seconds - item_seq_origin);
                                let _ = write_asset_clip(
                                    w,
                                    c,
                                    rid,
                                    c_fmt,
                                    c_fps,
                                    Some(lane),
                                    is_video,
                                    mute_audio,
                                    seq_fps,
                                    opts.apply_drift_correction,
                                    child_off_sec,
                                )?;
                            }
                            for (m_sec, m_label) in markers {
                                let local_m = item_local_start + (*m_sec - item_seq_origin);
                                let m_rt = RationalTime::snap_to_frame(local_m, seq_fps);
                                let m_s = m_rt.to_fcpxml_string();
                                let mut m = BytesStart::new("marker");
                                m.push_attribute(("start", m_s.as_str()));
                                m.push_attribute(("duration", marker_dur_s.as_str()));
                                m.push_attribute(("value", m_label.as_str()));
                                w.write_event(Event::Empty(m))?;
                            }
                            Ok(())
                        },
                    )?;
                }
            }
        }

        writer.write_event(Event::End(BytesEnd::new("spine")))?;
        writer.write_event(Event::End(BytesEnd::new("sequence")))?;
        writer.write_event(Event::End(BytesEnd::new("project")))?;
    }

    writer.write_event(Event::End(BytesEnd::new("event")))?;
    writer.write_event(Event::End(BytesEnd::new("library")))?;
    writer.write_event(Event::End(BytesEnd::new("fcpxml")))?;

    let bytes = writer.into_inner().into_inner();
    Ok(String::from_utf8(bytes)?)
}

/// Partition clips belonging to one multicam angle into deterministic, strictly non-overlapping
/// angle lanes so overlapping synchronized clips are NEVER silently displaced.
fn partition_multicam_angle_lanes(
    sorted_indices: &[usize],
    project: &Project,
    is_video: bool,
    seq_fps: FrameRate,
    apply_drift_correction: bool,
) -> Vec<Vec<usize>> {
    let mut lanes: Vec<(f64, Vec<usize>)> = Vec::new();
    for &idx in sorted_indices {
        let clip = &project.clips[idx];
        let clip_fps = clip.media.frame_rate.unwrap_or(seq_fps);
        let start_sec = if is_video {
            RationalTime::snap_to_frame(clip.timeline_offset_seconds.max(0.0), seq_fps).to_seconds()
        } else {
            let sr = if clip.media.sample_rate > 0 {
                clip.media.sample_rate as i64
            } else {
                48_000
            };
            RationalTime::from_seconds_quantized(clip.timeline_offset_seconds.max(0.0), sr)
                .to_seconds()
        };
        let (_, dur_rt, _, _) =
            compute_clip_timing(clip, is_video, clip_fps, seq_fps, apply_drift_correction);
        let end_sec = start_sec + dur_rt.to_seconds();

        if let Some(lane) = lanes
            .iter_mut()
            .find(|(cursor_end, _)| start_sec + 1e-4 >= *cursor_end)
        {
            lane.0 = end_sec;
            lane.1.push(idx);
        } else {
            lanes.push((end_sec, vec![idx]));
        }
    }
    lanes.into_iter().map(|(_, v)| v).collect()
}

#[allow(clippy::too_many_arguments)]
fn write_multicam_angle(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    angle_name: &str,
    angle_id: &str,
    clip_indices: &[usize],
    project: &Project,
    is_video: bool,
    mute_scratch: bool,
    seq_fps: FrameRate,
    track_audio_sr: u32,
    asset_ids: &HashMap<(PathBuf, String), String>,
    format_ids: &HashMap<FrameRate, String>,
    apply_drift_correction: bool,
) -> Result<(), InterchangeError> {
    let mut angle_el = BytesStart::new("mc-angle");
    angle_el.push_attribute(("name", angle_name));
    angle_el.push_attribute(("angleID", angle_id));
    writer.write_event(Event::Start(angle_el))?;

    let mut cursor_rt = RationalTime::ZERO;
    let sr_i64 = track_audio_sr.max(1) as i64;

    for &idx in clip_indices {
        let clip = &project.clips[idx];
        let clip_sr_i64 = if clip.media.sample_rate > 0 {
            clip.media.sample_rate as i64
        } else {
            sr_i64
        };
        let start_rt = if is_video {
            RationalTime::snap_to_frame(clip.timeline_offset_seconds.max(0.0), seq_fps)
        } else {
            RationalTime::from_seconds_quantized(
                clip.timeline_offset_seconds.max(0.0),
                clip_sr_i64,
            )
        };

        let gap_sec = start_rt.to_seconds() - cursor_rt.to_seconds();
        if gap_sec > 1e-6 {
            let gap_dur = if is_video {
                RationalTime::snap_to_frame(gap_sec, seq_fps)
            } else {
                RationalTime::from_seconds_quantized(gap_sec, clip_sr_i64)
            };
            if gap_dur.num > 0 {
                let gap_off_s = cursor_rt.to_fcpxml_string();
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
            writer,
            clip,
            rid,
            asset_fmt_id,
            clip_fps,
            None, // Sequential inside <mc-angle>, no lane attribute
            is_video,
            mute_scratch,
            seq_fps,
            apply_drift_correction,
            start_rt.to_seconds(),
        )?;

        cursor_rt = if is_video {
            RationalTime::snap_to_frame(start_rt.to_seconds() + placed_dur_sec, seq_fps)
        } else {
            RationalTime::from_seconds_quantized(
                start_rt.to_seconds() + placed_dur_sec,
                clip_sr_i64,
            )
        };
    }

    writer.write_event(Event::End(BytesEnd::new("mc-angle")))?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn write_mc_clip_element(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    mc_name: &str,
    offset_str: &str,
    dur_str: &str,
    primary_video_angle_id: Option<&str>,
    active_audio_angle_ids: &[String],
    project: &Project,
    opts: &FcpXmlExportOptions,
    seq_fps: FrameRate,
    marker_dur_s: &str,
) -> Result<(), InterchangeError> {
    let mut mc_clip = BytesStart::new("mc-clip");
    mc_clip.push_attribute(("ref", "rMC"));
    mc_clip.push_attribute(("offset", offset_str));
    mc_clip.push_attribute(("name", mc_name));
    mc_clip.push_attribute(("start", "0s"));
    mc_clip.push_attribute(("duration", dur_str));
    writer.write_event(Event::Start(mc_clip))?;

    if let Some(vid_angle) = primary_video_angle_id {
        let mut src_v = BytesStart::new("mc-source");
        src_v.push_attribute(("angleID", vid_angle));
        src_v.push_attribute(("srcEnable", "video"));
        writer.write_event(Event::Empty(src_v))?;
    }
    for aud_angle in active_audio_angle_ids {
        let mut src_a = BytesStart::new("mc-source");
        src_a.push_attribute(("angleID", aud_angle.as_str()));
        src_a.push_attribute(("srcEnable", "audio"));
        writer.write_event(Event::Empty(src_a))?;
    }

    write_timeline_markers(writer, project, opts, seq_fps, marker_dur_s)?;
    writer.write_event(Event::End(BytesEnd::new("mc-clip")))?;
    Ok(())
}

fn compute_clip_timing(
    clip: &sync_model::Clip,
    is_video: bool,
    clip_fps: FrameRate,
    seq_fps: FrameRate,
    apply_drift_correction: bool,
) -> (RationalTime, RationalTime, RationalTime, bool) {
    let sample_rate_i64 = if clip.media.sample_rate > 0 {
        clip.media.sample_rate as i64
    } else {
        48_000
    };
    let source_dur_sec = clip.active_duration_seconds();
    let drift_ppm = if apply_drift_correction {
        clip.drift_warning.map(|dw| dw.ppm)
    } else {
        None
    };
    let has_timemap = drift_ppm.map(|p| p.abs() >= 0.5).unwrap_or(false);

    let source_dur_rt = if is_video {
        RationalTime::snap_to_frame(source_dur_sec, clip_fps)
    } else {
        RationalTime::from_seconds_quantized(source_dur_sec, sample_rate_i64)
    };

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
        source_dur_rt
    } else {
        let mut d = RationalTime::snap_to_frame(source_dur_sec, seq_fps);
        let seq_fd = seq_fps.frame_duration();
        if d.to_seconds() > source_dur_rt.to_seconds() + 1e-9
            && d.to_seconds() > seq_fd.to_seconds()
        {
            let num = (d.num as i128) * (seq_fd.den as i128)
                - (seq_fd.num as i128) * (d.den as i128);
            let den = (d.den as i128) * (seq_fd.den as i128);
            if num > 0 {
                if let Some(sub) = RationalTime::from_i128_reduced(num, den) {
                    d = sub;
                }
            }
        }
        d
    };

    let base_start_sec = clip
        .media
        .start_timecode
        .map(|tc| tc.to_seconds())
        .unwrap_or(0.0)
        + clip.source_in_seconds.max(0.0);
    let clip_src_start = if base_start_sec > 1e-9 {
        if is_video {
            RationalTime::snap_to_frame(base_start_sec, clip_fps)
        } else {
            RationalTime::from_seconds_quantized(base_start_sec, sample_rate_i64)
        }
    } else {
        RationalTime::ZERO
    };

    (clip_src_start, clip_dur, source_dur_rt, has_timemap)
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
    write_asset_clip_with_children(
        writer,
        clip,
        rid,
        asset_fmt_id,
        clip_fps,
        lane,
        is_video,
        mute_audio,
        seq_fps,
        apply_drift_correction,
        offset_sec,
        false,
        |_| Ok(()),
    )
}

#[allow(clippy::too_many_arguments)]
fn write_asset_clip_with_children<F>(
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
    has_extra_children: bool,
    write_children: F,
) -> Result<f64, InterchangeError>
where
    F: FnOnce(&mut Writer<Cursor<Vec<u8>>>) -> Result<(), InterchangeError>,
{
    let sample_rate_i64 = if clip.media.sample_rate > 0 {
        clip.media.sample_rate as i64
    } else {
        48_000
    };
    let clip_offset = if is_video {
        RationalTime::snap_to_frame(offset_sec, seq_fps)
    } else {
        RationalTime::from_seconds_quantized(offset_sec, sample_rate_i64)
    };

    let (clip_src_start, clip_dur, source_dur_rt, has_timemap) =
        compute_clip_timing(clip, is_video, clip_fps, seq_fps, apply_drift_correction);

    let off_s = clip_offset.to_fcpxml_string();
    let start_s = clip_src_start.to_fcpxml_string();
    let dur_s = clip_dur.to_fcpxml_string();
    let lane_s = lane.map(|l| l.to_string());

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
    ac.push_attribute(("audioRole", "dialogue"));

    let has_mute_vol = is_video && mute_audio;

    if has_timemap || has_mute_vol || has_extra_children {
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
        if has_extra_children {
            write_children(writer)?;
        }
        writer.write_event(Event::End(BytesEnd::new("asset-clip")))?;
    } else {
        writer.write_event(Event::Empty(ac))?;
    }

    Ok(clip_dur.to_seconds())
}

fn collect_timeline_markers(project: &Project, opts: &FcpXmlExportOptions) -> Vec<(f64, String)> {
    let mut out = Vec::new();
    if opts.include_island_markers {
        for island in &project.islands {
            out.push((island.start_seconds, island.name.clone()));
        }
    }
    if opts.include_drift_markers {
        for clip in &project.clips {
            if let Some(dw) = clip.drift_warning {
                let prefix = if opts.apply_drift_correction {
                    "DRIFT CONFORMED"
                } else {
                    "DRIFT WARNING"
                };
                out.push((
                    clip.timeline_offset_seconds,
                    format!(
                        "{prefix}: {} ({:+.1} ppm / ~{:.2} frames)",
                        clip.name, dw.ppm, dw.estimated_slip_frames
                    ),
                ));
            }
        }
    }
    if opts.include_unmatched_markers {
        for clip in &project.clips {
            if matches!(clip.status, SyncStatus::Unmatched) {
                out.push((
                    clip.timeline_offset_seconds,
                    format!("UNMATCHED: {}", clip.name),
                ));
            }
        }
    }
    out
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

/// Parse an FCPXML v1.8–v1.14 document (such as an export from DaVinci Resolve, Final Cut Pro,
/// or our own exporter) back into a `Project` preserving resolution, timecode, DF/NDF,
/// source trims, mixed FPS, sample rates, multichannel counts, and imported schema version.
pub fn parse_fcpxml(xml: &str) -> Result<Project, InterchangeError> {
    #[derive(Debug, Clone)]
    struct ParsedFormat {
        fps: FrameRate,
        width: Option<u32>,
        height: Option<u32>,
    }

    #[derive(Debug, Clone)]
    struct ParsedPlacement {
        asset_ref: String,
        name: String,
        lane: i32,
        seq_offset_sec: f64,
        source_start_sec: Option<f64>,
        duration_sec: f64,
        muted_audio: bool,
        has_conform_rate: bool,
        has_time_map: bool,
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

    let mut formats: HashMap<String, ParsedFormat> = HashMap::new();
    let mut assets: HashMap<String, ParsedAsset> = HashMap::new();
    let mut placements: Vec<ParsedPlacement> = Vec::new();

    let mut fcpxml_version: Option<String> = None;
    let mut project_name = String::from("Imported Timeline");
    let mut timeline_fps = FrameRate::Fps23_976;
    let mut seq_format_ref: Option<String> = None;
    let mut seq_tc_start_sec = 0.0f64;
    let mut seq_has_tc_start = false;
    let mut seq_drop_frame: Option<bool> = None;
    let mut seq_audio_rate: Option<u32> = None;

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
                    "fcpxml" => {
                        if let Some(v) = attrs.get("version") {
                            fcpxml_version = Some(v.clone());
                        }
                    }
                    "format" => {
                        if let (Some(id), Some(fd)) = (attrs.get("id"), attrs.get("frameDuration")) {
                            if let Some(rt) = parse_fcpxml_time(fd) {
                                if let Some(fps) = FrameRate::from_rational(rt.den, rt.num) {
                                    let width = attrs
                                        .get("width")
                                        .and_then(|s| s.parse::<u32>().ok())
                                        .filter(|&w| w > 0);
                                    let height = attrs
                                        .get("height")
                                        .and_then(|s| s.parse::<u32>().ok())
                                        .filter(|&h| h > 0);
                                    formats.insert(id.clone(), ParsedFormat { fps, width, height });
                                }
                            }
                        }
                    }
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
                            seq_format_ref = Some(fmt_ref.clone());
                            if let Some(fmt) = formats.get(fmt_ref) {
                                timeline_fps = fmt.fps;
                            }
                        }
                        if let Some(tc_s) = attrs.get("tcStart") {
                            if let Some(rt) = parse_fcpxml_time(tc_s) {
                                seq_tc_start_sec = rt.to_seconds();
                                seq_has_tc_start = true;
                            }
                        }
                        if let Some(tcf) = attrs.get("tcFormat") {
                            seq_drop_frame = Some(tcf.eq_ignore_ascii_case("DF"));
                        }
                        if let Some(ar) = attrs.get("audioRate") {
                            seq_audio_rate = parse_audio_rate(ar);
                        }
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
                        let start_opt = attrs
                            .get("start")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds());
                        let start = start_opt.unwrap_or(0.0);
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
                                    source_start_sec: start_opt,
                                    duration_sec: dur,
                                    muted_audio: muted,
                                    has_conform_rate: false,
                                    has_time_map: false,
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
                    "conform-rate" if in_spine => {
                        if let Some(idx) = current_placement_idx {
                            placements[idx].has_conform_rate = true;
                        }
                    }
                    "timeMap" if in_spine => {
                        if let Some(idx) = current_placement_idx {
                            placements[idx].has_time_map = true;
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
            Event::Empty(ref e) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let attrs = collect_attrs(e)?;
                match tag.as_str() {
                    "format" => {
                        if let (Some(id), Some(fd)) = (attrs.get("id"), attrs.get("frameDuration")) {
                            if let Some(rt) = parse_fcpxml_time(fd) {
                                if let Some(fps) = FrameRate::from_rational(rt.den, rt.num) {
                                    let width = attrs
                                        .get("width")
                                        .and_then(|s| s.parse::<u32>().ok())
                                        .filter(|&w| w > 0);
                                    let height = attrs
                                        .get("height")
                                        .and_then(|s| s.parse::<u32>().ok())
                                        .filter(|&h| h > 0);
                                    formats.insert(id.clone(), ParsedFormat { fps, width, height });
                                }
                            }
                        }
                    }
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
                        let start_opt = attrs
                            .get("start")
                            .and_then(|s| parse_fcpxml_time(s))
                            .map(|r| r.to_seconds());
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
                                    source_start_sec: start_opt,
                                    duration_sec: dur,
                                    muted_audio: muted,
                                    has_conform_rate: false,
                                    has_time_map: false,
                                });
                            }
                        }
                    }
                    "conform-rate" if in_spine => {
                        if let Some(idx) = current_placement_idx {
                            placements[idx].has_conform_rate = true;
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
    if let Some(ref fmt_ref) = seq_format_ref {
        if let Some(fmt) = formats.get(fmt_ref) {
            project.timeline_metadata.width = fmt.width;
            project.timeline_metadata.height = fmt.height;
        }
    }
    if seq_has_tc_start {
        project.timeline_metadata.start_timecode_seconds = Some(seq_tc_start_sec);
    }
    project.timeline_metadata.drop_frame = seq_drop_frame;
    project.timeline_metadata.audio_sample_rate = seq_audio_rate;
    project.timeline_metadata.imported_format = Some(ImportedTimelineFormat::Fcpxml);
    project.timeline_metadata.imported_format_version = fcpxml_version;
    project.timeline_metadata.metadata_source = Some("FCPXML sequence/format header".to_string());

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
            let full_duration = if asset.duration_sec > 0.0 {
                asset.duration_sec.max(pl.duration_sec)
            } else {
                pl.duration_sec
            };
            let asset_start_sec = asset.start_tc.map(|tc| tc.to_seconds()).unwrap_or(0.0);
            let source_in_sec = pl
                .source_start_sec
                .map(|s| (s - asset_start_sec).max(0.0))
                .unwrap_or(0.0);
            let source_dur_sec = if pl.duration_sec > 0.0
                && (source_in_sec > 1e-4
                    || (full_duration > 0.0 && pl.duration_sec + 0.02 < full_duration))
            {
                Some(pl.duration_sec)
            } else {
                None
            };

            let (clip_fps, fps_prov) = if kind == TrackKind::Camera {
                match asset.format_ref.as_deref().and_then(|f| formats.get(f)) {
                    Some(fmt) => (Some(fmt.fps), MetadataProvenance::TimelineDeclared),
                    None => (Some(timeline_fps), MetadataProvenance::Inferred),
                }
            } else {
                (None, MetadataProvenance::Unknown)
            };
            let (fps_n, fps_d) = clip_fps
                .map(|f| {
                    let (n, d) = f.as_rational();
                    (Some(n as u32), Some(d as u32))
                })
                .unwrap_or((None, None));
            let meta = MediaMetadata {
                path,
                file_size: 0,
                sample_rate: asset.sample_rate,
                channels: asset.channels,
                duration_seconds: full_duration,
                frame_rate: clip_fps,
                start_timecode: asset.start_tc,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                source_fps_num: fps_n,
                source_fps_den: fps_d,
                source_fps_provenance: fps_prov,
                start_timecode_drop_frame: seq_drop_frame,
                is_interlaced: false,
                audio_stream_count: None,
                channel_layout: None,
            };
            let cid: ClipId = project.add_clip(track_id, pl.name.clone(), meta, content_hash);
            let c = &mut project.clips[cid.0 as usize];
            c.timeline_offset_seconds = pl.seq_offset_sec;
            c.original_timeline_offset_seconds = Some(pl.seq_offset_sec);
            c.source_in_seconds = source_in_sec;
            c.source_duration_seconds = source_dur_sec;
            if pl.has_time_map {
                c.retiming_kind = RetimingKind::VariableSpeedRamp;
                c.needs_review = true;
                c.review_reason = Some("Clip contains FCPXML timeMap retiming".to_string());
            } else if pl.has_conform_rate {
                c.retiming_kind = RetimingKind::RateConformed;
            } else if let Some(cf) = clip_fps {
                if cf != timeline_fps {
                    c.retiming_kind = RetimingKind::MixedRateNormalSpeed;
                    c.playback_speed_percent = Some(100.0);
                }
            }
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
        RationalTime::checked_new(num, den)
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

fn parse_asset_attrs(attrs: &HashMap<String, String>) -> ParsedAsset {
    let name = attrs.get("name").cloned().unwrap_or_default();
    let uid = attrs.get("uid").cloned();
    // FCPXML 1.8 put `src` directly on `<asset>`; 1.9+ uses child `<media-rep src="..."/>`.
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

fn format_fcpxml_audio_rate(sample_rate: u32) -> String {
    match sample_rate {
        32_000 => "32k".to_string(),
        44_100 => "44.1k".to_string(),
        48_000 => "48k".to_string(),
        88_200 => "88.2k".to_string(),
        96_000 => "96k".to_string(),
        176_400 => "176.4k".to_string(),
        192_000 => "192k".to_string(),
        sr => format!("{sr}"),
    }
}

fn fcpxml_format_name(width: u32, height: u32, fps: FrameRate) -> String {
    let fps_tag = match fps {
        FrameRate::Fps23_976 => "2398",
        FrameRate::Fps24 => "24",
        FrameRate::Fps25 => "25",
        FrameRate::Fps29_97 => "2997",
        FrameRate::Fps30 => "30",
        FrameRate::Fps47_952 => "4795",
        FrameRate::Fps48 => "48",
        FrameRate::Fps50 => "50",
        FrameRate::Fps59_94 => "5994",
        FrameRate::Fps60 => "60",
        FrameRate::Fps100 => "100",
        FrameRate::Fps119_88 => "11988",
        FrameRate::Fps120 => "120",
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
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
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
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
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
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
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
        assert!(xml.contains("version=\"1.10\""));
        assert!(!xml.contains("<timeMap>"), "default export must not emit <timeMap> (avoids Resolve Compound Clips)");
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
        // Verify exact video & sub-frame audio offsets survived V1 spine + connected lanes roundtrip
        assert!((parsed.clips[0].timeline_offset_seconds - 5.005).abs() < 0.05);
        assert!((parsed.clips[1].timeline_offset_seconds - 10.010).abs() < 0.05);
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
    fn exports_fcpxml_versions_v1_spine_sony_timecode_and_mixed_fps() {
        let mut p = Project::new("Sony Multicam", FrameRate::Fps23_976);
        let cam_a = p.add_track("A7S3", TrackKind::Camera);
        let cam_b = p.add_track("FX3 60p", TrackKind::Camera);
        let rec = p.add_track("Zoom BWF", TrackKind::ExternalAudio);

        // Sony A7S clip with real embedded TC 14:23:11:05 at 23.976 fps
        let tc_a = RationalTime::snap_to_frame(
            14.0 * 3600.0 + 23.0 * 60.0 + 11.0 + 5.0 * (1001.0 / 24_000.0),
            FrameRate::Fps23_976,
        );
        // Sony FX3 59.94 fps clip with embedded TC 14:23:15:10
        let tc_b = RationalTime::snap_to_frame(
            14.0 * 3600.0 + 23.0 * 60.0 + 15.0 + 10.0 * (1001.0 / 60_000.0),
            FrameRate::Fps59_94,
        );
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
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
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
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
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
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
            },
            "hash_bwf".into(),
        );
        p.clips[c0.0 as usize].timeline_offset_seconds = 11.0;
        p.clips[c1.0 as usize].timeline_offset_seconds = 15.0;
        p.clips[c2.0 as usize].timeline_offset_seconds = 0.0;

        for (ver, expected_str) in [
            (FcpXmlVersion::V1_9, "1.9"),
            (FcpXmlVersion::V1_10, "1.10"),
            (FcpXmlVersion::V1_11, "1.11"),
            (FcpXmlVersion::V1_13, "1.13"),
        ] {
            let xml = export_fcpxml(
                &p,
                &FcpXmlExportOptions {
                    version: ver,
                    ..Default::default()
                },
            )
            .unwrap();
            assert!(xml.contains(&format!("<fcpxml version=\"{expected_str}\">")));
            // Two formats declared: r1 (23.976 sequence) and r2 (59.94 native clip format)
            assert!(xml.contains("id=\"r1\" name=\"FFVideoFormat1080p2398\" frameDuration=\"1001/24000s\""));
            assert!(xml.contains("id=\"r2\" name=\"FFVideoFormat1080p5994\" frameDuration=\"1001/60000s\""));

            // Camera 1 (A7S19266.MP4) sits directly on V1 primary storyline (no lane attr on its asset-clip)
            // Camera 2 (FX300012.MP4) sits on lane="1" (V2), attached inside A7S19266.MP4
            // Audio (ZOOM001.WAV) sits on lane="-1" (A1)
            assert!(xml.contains("lane=\"1\""));
            assert!(xml.contains("lane=\"-1\""));
            assert!(!xml.contains("lane=\"2\""));

            // Exact matching non-zero SMPTE start timecode on both <asset> and <asset-clip>
            let tc_a_str = tc_a.to_fcpxml_string();
            let tc_b_str = tc_b.to_fcpxml_string();
            assert_eq!(xml.matches(&format!("start=\"{tc_a_str}\"")).count(), 2);
            assert_eq!(xml.matches(&format!("start=\"{tc_b_str}\"")).count(), 2);
            assert_eq!(xml.matches("format=\"r2\"").count(), 2);

            // Round-trip parse preserves embedded timecodes, mixed clip FPS, and exact timeline offsets!
            let parsed = parse_fcpxml(&xml).unwrap();
            assert_eq!(parsed.timeline_fps, FrameRate::Fps23_976);
            let a7s = parsed.clips.iter().find(|c| c.name == "A7S19266.MP4").unwrap();
            let fx3 = parsed.clips.iter().find(|c| c.name == "FX300012.MP4").unwrap();
            let bwf = parsed.clips.iter().find(|c| c.name == "ZOOM001.WAV").unwrap();
            assert_eq!(a7s.media.frame_rate, Some(FrameRate::Fps23_976));
            assert_eq!(fx3.media.frame_rate, Some(FrameRate::Fps59_94));
            assert!((a7s.timeline_offset_seconds - 11.0).abs() < 0.05);
            assert!((fx3.timeline_offset_seconds - 15.0).abs() < 0.05);
            assert!((bwf.timeline_offset_seconds - 0.0).abs() < 1e-6);
            assert!((a7s.media.start_timecode.unwrap().to_seconds() - tc_a.to_seconds()).abs() < 1e-6);
            assert!((fx3.media.start_timecode.unwrap().to_seconds() - tc_b.to_seconds()).abs() < 1e-6);
            assert!((bwf.media.start_timecode.unwrap().to_seconds() - tc_rec.to_seconds()).abs() < 1e-6);
        }
    }
}
