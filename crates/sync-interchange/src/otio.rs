use crate::fcpxml::InterchangeError;
use crate::uri::path_to_file_uri;
use serde_json::{json, Value};
use sync_model::{
    Clip, FrameRate, ImportedTimelineFormat, MetadataProvenance, Project, RationalTime,
    RetimingKind, SyncStatus, TrackKind, UnmatchedExportMode,
};

/// Options for exporting an OpenTimelineIO (`OTIO_SCHEMA: "Timeline.1"`, `.otio`) timeline.
///
/// OpenTimelineIO is supported natively in DaVinci Resolve (Free & Studio 17–21) via
/// `File → Import → Timeline` with direct file linking, exact SMPTE timecode preservation,
/// linked camera video+audio, and zero Compound Clips.
#[derive(Debug, Clone)]
pub struct OtioExportOptions {
    /// Sequence starting timecode in seconds (default 3600.0 = 01:00:00:00).
    pub start_timecode_seconds: f64,
    pub include_markers: bool,
    /// How unmatched B-roll clips are arranged on export.
    pub unmatched_mode: UnmatchedExportMode,
}

impl Default for OtioExportOptions {
    fn default() -> Self {
        Self {
            start_timecode_seconds: 3600.0,
            include_markers: true,
            unmatched_mode: UnmatchedExportMode::KeepOnTrack,
        }
    }
}

impl OtioExportOptions {
    pub fn from_project(project: &Project) -> Self {
        Self {
            start_timecode_seconds: project.timeline_metadata.start_timecode_seconds.unwrap_or(3600.0),
            include_markers: true,
            unmatched_mode: UnmatchedExportMode::KeepOnTrack,
        }
    }
}

/// Export a synced `Project` to OpenTimelineIO JSON (`.otio`, `Timeline.1` / `Clip.2`).
pub fn export_otio(project: &Project, opts: &OtioExportOptions) -> Result<String, InterchangeError> {
    let prepared = project.prepared_for_export(opts.unmatched_mode);
    let project = &prepared;

    let tl_fps = project.timeline_fps;
    let tl_rate = fps_exact_rate(tl_fps);
    let nominal_tb = fps_nominal_timebase(tl_fps);
    // Express sequence start timecode (e.g. 01:00:00:00) in nominal frame count at tl_rate
    let global_start_frames = (opts.start_timecode_seconds * nominal_tb).round();

    let camera_tracks: Vec<&sync_model::Track> = project
        .tracks
        .iter()
        .filter(|t| t.kind == TrackKind::Camera)
        .collect();
    let audio_tracks: Vec<&sync_model::Track> = project
        .tracks
        .iter()
        .filter(|t| t.kind == TrackKind::ExternalAudio)
        .collect();

    // Pre-group clips by TrackId once in O(n) to avoid O(tracks * clips) scans on large timelines.
    let mut clips_by_track: std::collections::HashMap<sync_model::TrackId, Vec<&Clip>> =
        std::collections::HashMap::new();
    let cam_track_set: std::collections::HashSet<sync_model::TrackId> =
        camera_tracks.iter().map(|t| t.id).collect();

    // Assign deterministic Resolve_OTIO Link Group IDs for each camera clip (linking V and A)
    let mut link_group_ids: std::collections::HashMap<u32, u32> = std::collections::HashMap::new();
    let mut next_link_id = 1u32;
    for clip in &project.clips {
        clips_by_track.entry(clip.track_id).or_default().push(clip);
        if cam_track_set.contains(&clip.track_id) {
            link_group_ids.insert(clip.id.0, next_link_id);
            next_link_id += 1;
        }
    }

    let mut stack_children: Vec<Value> = Vec::new();

    // 1. Video Tracks (V1..Vn), automatically allocating overflow tracks for overlapping clips
    //    so zero synchronized clips are ever silently shifted!
    for track in &camera_tracks {
        let clips: Vec<&Clip> = clips_by_track
            .get(&track.id)
            .cloned()
            .unwrap_or_default();
        let lanes = partition_clips_into_lanes(clips, tl_fps);
        for (lane_idx, lane_clips) in lanes.iter().enumerate() {
            let children = build_track_items(
                lane_clips,
                tl_fps,
                tl_rate,
                true,
                false,
                opts.include_markers,
                &link_group_ids,
            );
            let name = if lane_idx == 0 {
                track.name.clone()
            } else {
                format!("{} (Overlap {})", track.name, lane_idx + 1)
            };

            stack_children.push(json!({
                "OTIO_SCHEMA": "Track.1",
                "metadata": {},
                "name": name,
                "source_range": null,
                "effects": [],
                "markers": [],
                "enabled": true,
                "children": children,
                "kind": "Video"
            }));
        }
    }

    // 2. Camera Scratch Audio Tracks (A1..An, linked to V1..Vn via Link Group ID)
    for track in &camera_tracks {
        let clips: Vec<&Clip> = clips_by_track
            .get(&track.id)
            .map(|v| v.iter().copied().filter(|c| c.media.channels > 0).collect())
            .unwrap_or_default();
        if clips.is_empty() {
            continue;
        }
        let muted = track.mute_scratch_audio_on_export;
        let lanes = partition_clips_into_lanes(clips, tl_fps);
        for (lane_idx, lane_clips) in lanes.iter().enumerate() {
            let children = build_track_items(
                lane_clips,
                tl_fps,
                tl_rate,
                false,
                muted,
                false,
                &link_group_ids,
            );
            let name = if lane_idx == 0 {
                format!("{} Audio", track.name)
            } else {
                format!("{} Audio (Overlap {})", track.name, lane_idx + 1)
            };

            stack_children.push(json!({
                "OTIO_SCHEMA": "Track.1",
                "metadata": {},
                "name": name,
                "source_range": null,
                "effects": [],
                "markers": [],
                "enabled": !muted,
                "children": children,
                "kind": "Audio"
            }));
        }
    }

    // 3. External Audio Master Tracks (Zoom / Sound Devices / Tascam / Tentacle)
    for track in &audio_tracks {
        let clips: Vec<&Clip> = clips_by_track
            .get(&track.id)
            .cloned()
            .unwrap_or_default();
        let lanes = partition_clips_into_lanes(clips, tl_fps);
        for (lane_idx, lane_clips) in lanes.iter().enumerate() {
            let children = build_track_items(
                lane_clips,
                tl_fps,
                tl_rate,
                false,
                false,
                opts.include_markers,
                &link_group_ids,
            );
            let name = if lane_idx == 0 {
                track.name.clone()
            } else {
                format!("{} (Overlap {})", track.name, lane_idx + 1)
            };

            stack_children.push(json!({
                "OTIO_SCHEMA": "Track.1",
                "metadata": {},
                "name": name,
                "source_range": null,
                "effects": [],
                "markers": [],
                "enabled": true,
                "children": children,
                "kind": "Audio"
            }));
        }
    }

    // Timeline-level Sync Island markers
    let mut stack_markers: Vec<Value> = Vec::new();
    if opts.include_markers {
        for island in &project.islands {
            let start_f = RationalTime::snap_to_frame(island.start_seconds.max(0.0), tl_fps)
                .to_frame_index_nearest(tl_fps) as f64;
            stack_markers.push(json!({
                "OTIO_SCHEMA": "Marker.2",
                "metadata": {},
                "name": island.name,
                "marked_range": {
                    "OTIO_SCHEMA": "TimeRange.1",
                    "start_time": rational_time(start_f, tl_rate),
                    "duration": rational_time(1.0, tl_rate)
                },
                "color": "CYAN",
                "comment": "Sync Group"
            }));
        }
    }

    let mut rs_meta = serde_json::Map::new();
    rs_meta.insert("version".to_string(), json!("0.9.1"));
    if let (Some(w), Some(h)) = (
        project.timeline_metadata.width,
        project.timeline_metadata.height,
    ) {
        rs_meta.insert("width".to_string(), json!(w));
        rs_meta.insert("height".to_string(), json!(h));
    }
    if let Some(df) = project.timeline_metadata.drop_frame {
        rs_meta.insert("drop_frame".to_string(), json!(df));
    }
    if let Some(sr) = project.timeline_metadata.audio_sample_rate {
        rs_meta.insert("audio_sample_rate".to_string(), json!(sr));
    }

    let doc = json!({
        "OTIO_SCHEMA": "Timeline.1",
        "metadata": {
            "ResolveSync": Value::Object(rs_meta)
        },
        "name": project.name,
        "global_start_time": rational_time(global_start_frames, tl_rate),
        "tracks": {
            "OTIO_SCHEMA": "Stack.1",
            "metadata": {},
            "name": "tracks",
            "source_range": null,
            "effects": [],
            "markers": stack_markers,
            "enabled": true,
            "children": stack_children
        }
    });

    serde_json::to_string_pretty(&doc).map_err(|e| InterchangeError::InvalidFcpxml(e.to_string()))
}

fn partition_clips_into_lanes<'a>(mut clips: Vec<&'a Clip>, tl_fps: FrameRate) -> Vec<Vec<&'a Clip>> {
    if clips.is_empty() {
        return Vec::new();
    }
    clips.sort_by(|a, b| {
        a.timeline_offset_seconds
            .total_cmp(&b.timeline_offset_seconds)
            .then_with(|| a.id.cmp(&b.id))
    });
    let mut lanes: Vec<(i64 /*end_frame*/, Vec<&'a Clip>)> = Vec::new();
    for clip in clips {
        let start_f = RationalTime::snap_to_frame(clip.timeline_offset_seconds.max(0.0), tl_fps)
            .to_frame_index_nearest(tl_fps);
        let end_f = RationalTime::snap_to_frame(clip.timeline_end_seconds().max(0.0), tl_fps)
            .to_frame_index_nearest(tl_fps)
            .max(start_f + 1);
        if let Some(lane) = lanes.iter_mut().find(|(last_end, _)| start_f >= *last_end) {
            lane.0 = end_f;
            lane.1.push(clip);
        } else {
            lanes.push((end_f, vec![clip]));
        }
    }
    lanes.into_iter().map(|(_, v)| v).collect()
}

/// Parse an OpenTimelineIO (`.otio`, `Timeline.1`) timeline exported from DaVinci Resolve
/// (or another OTIO-compatible NLE) into a `Project`, preserving video layers (`V1..Vn`),
/// standalone external audio tracks (`A1..An`), embedded SMPTE `start_timecode` from
/// `available_range`, trimmed `source_in_seconds` / `source_duration_seconds`, sample rates,
/// and multichannel counts.
pub fn parse_otio(json_str: &str) -> Result<Project, InterchangeError> {
    let doc: Value = serde_json::from_str(json_str)
        .map_err(|e| InterchangeError::InvalidFcpxml(format!("Invalid OTIO JSON: {e}")))?;

    let timeline_name = doc
        .get("name")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or("Imported OTIO Timeline")
        .to_string();

    let gst = doc.get("global_start_time");
    let explicit_tl_rate = gst.and_then(|g| g.get("rate")).and_then(Value::as_f64);
    let mut tl_fps_opt = explicit_tl_rate.filter(|&r| r > 1.0 && r <= 240.0);

    let track_values = doc
        .get("tracks")
        .and_then(|t| t.get("children"))
        .and_then(Value::as_array)
        .ok_or_else(|| {
            InterchangeError::InvalidFcpxml("OTIO document has no tracks.children array".into())
        })?;

    // If global_start_time was null/missing, infer timeline FPS from first Video clip/gap rate
    if tl_fps_opt.is_none() {
        'fps_scan: for tr in track_values {
            if tr.get("kind").and_then(Value::as_str) != Some("Video") {
                continue;
            }
            if let Some(children) = tr.get("children").and_then(Value::as_array) {
                for ch in children {
                    if let Some(rate) = ch
                        .get("source_range")
                        .and_then(|sr| sr.get("duration"))
                        .and_then(|d| d.get("rate"))
                        .and_then(Value::as_f64)
                    {
                        if rate > 1.0 && rate <= 240.0 {
                            tl_fps_opt = Some(rate);
                            break 'fps_scan;
                        }
                    }
                }
            }
        }
    }

    let timeline_fps = match tl_fps_opt {
        Some(rate) => FrameRate::from_approx_fps(rate).ok_or_else(|| {
            InterchangeError::InvalidFcpxml(format!(
                "Unsupported OTIO timeline frame rate: {rate}"
            ))
        })?,
        None => FrameRate::Fps23_976,
    };
    let mut project = Project::new(timeline_name, timeline_fps);

    // Preserve timeline metadata from global_start_time and ResolveSync metadata block
    project.timeline_metadata.imported_format = Some(ImportedTimelineFormat::Otio);
    project.timeline_metadata.imported_format_version = doc
        .get("OTIO_SCHEMA")
        .and_then(Value::as_str)
        .map(String::from);
    project.timeline_metadata.metadata_source = Some("OTIO Timeline.1".to_string());
    if let Some(gst_val) = gst {
        if let (Some(val), Some(rate)) = (
            gst_val.get("value").and_then(Value::as_f64),
            gst_val.get("rate").and_then(Value::as_f64),
        ) {
            if val.is_finite() && rate > 0.0 {
                // Convert nominal global_start_time frames back to seconds at timeline nominal rate
                let nom = fps_nominal_timebase(timeline_fps);
                let use_rate = if (rate - timeline_fps.as_f64()).abs() < 0.01 && timeline_fps.is_ntsc() {
                    nom
                } else {
                    rate
                };
                project.timeline_metadata.start_timecode_seconds = Some(val / use_rate);
            }
        }
    }
    if let Some(rs) = doc.get("metadata").and_then(|m| m.get("ResolveSync")) {
        project.timeline_metadata.width = rs
            .get("width")
            .and_then(Value::as_u64)
            .map(|v| v as u32)
            .filter(|&v| v > 0);
        project.timeline_metadata.height = rs
            .get("height")
            .and_then(Value::as_u64)
            .map(|v| v as u32)
            .filter(|&v| v > 0);
        project.timeline_metadata.drop_frame = rs.get("drop_frame").and_then(Value::as_bool);
        project.timeline_metadata.audio_sample_rate = rs
            .get("audio_sample_rate")
            .and_then(Value::as_u64)
            .map(|v| v as u32)
            .filter(|&v| v > 0);
    }

    // Track linked camera clip keys & Link Group IDs so camera scratch audio tracks are deduplicated
    let mut linked_group_ids: std::collections::HashSet<i64> = std::collections::HashSet::new();
    let mut video_clip_keys: Vec<(std::path::PathBuf, f64)> = Vec::new();

    // First pass: Video tracks; Second pass: Audio tracks
    for pass in 0..2 {
        let want_video = pass == 0;
        let mut track_ordinal = 0usize;

        for tr in track_values {
            let kind_str = tr.get("kind").and_then(Value::as_str).unwrap_or("Video");
            let is_video = kind_str.eq_ignore_ascii_case("Video");
            if is_video != want_video {
                continue;
            }
            track_ordinal += 1;

            let Some(children) = tr.get("children").and_then(Value::as_array) else {
                continue;
            };

            struct PendingOtioClip {
                name: String,
                path: std::path::PathBuf,
                timeline_offset_sec: f64,
                full_dur_sec: f64,
                source_in_sec: f64,
                source_dur_sec: Option<f64>,
                start_tc: Option<RationalTime>,
                clip_fps: Option<FrameRate>,
                fps_provenance: MetadataProvenance,
                sample_rate: u32,
                channels: u16,
                link_group_id: Option<i64>,
            }

            let mut cursor_sec = 0.0f64;
            let mut parsed_clips: Vec<PendingOtioClip> = Vec::new();

            for ch in children {
                let schema = ch.get("OTIO_SCHEMA").and_then(Value::as_str).unwrap_or("");
                let sr_dur = otio_timerange_duration_sec(ch.get("source_range"));

                if schema.starts_with("Gap") {
                    cursor_sec += sr_dur.unwrap_or(0.0).max(0.0);
                    continue;
                }
                if !schema.starts_with("Clip") {
                    cursor_sec += sr_dur.unwrap_or(0.0).max(0.0);
                    continue;
                }

                // Resolve active media reference (Clip.2 `media_references` or Clip.1 `media_reference`)
                let media_ref = ch
                    .get("media_references")
                    .and_then(|refs| {
                        let key = ch
                            .get("active_media_reference_key")
                            .and_then(Value::as_str)
                            .unwrap_or("DEFAULT_MEDIA");
                        refs.get(key)
                            .or_else(|| refs.get("DEFAULT_MEDIA"))
                            .or_else(|| refs.as_object().and_then(|m| m.values().next()))
                    })
                    .or_else(|| ch.get("media_reference"));

                let avail_range = media_ref.and_then(|mr| mr.get("available_range"));
                let avail_start_sec = otio_timerange_start_sec(avail_range);
                let avail_dur_sec = otio_timerange_duration_sec(avail_range);
                let sr_start_sec = otio_timerange_start_sec(ch.get("source_range"));

                let active_dur = sr_dur.or(avail_dur_sec).unwrap_or(0.0).max(0.0);
                let full_dur = avail_dur_sec.unwrap_or(active_dur).max(active_dur);

                let clip_offset = cursor_sec;
                cursor_sec += active_dur;

                let Some(target_url) = media_ref
                    .and_then(|mr| mr.get("target_url"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };

                let path = crate::uri::file_uri_to_path(target_url);
                let name = ch
                    .get("name")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(String::from)
                    .or_else(|| {
                        path.file_name()
                            .map(|n| n.to_string_lossy().into_owned())
                    })
                    .unwrap_or_else(|| "Clip".to_string());

                let link_group_id = ch
                    .get("metadata")
                    .and_then(|m| m.get("Resolve_OTIO"))
                    .and_then(|r| r.get("Link Group ID"))
                    .and_then(Value::as_i64);

                let mr_rs_meta = media_ref
                    .and_then(|mr| mr.get("metadata"))
                    .and_then(|m| m.get("ResolveSync"));
                let ch_rs_meta = ch
                    .get("metadata")
                    .and_then(|m| m.get("ResolveSync"));

                let rate = avail_range
                    .or_else(|| ch.get("source_range"))
                    .and_then(|r| r.get("duration"))
                    .and_then(|d| d.get("rate"))
                    .and_then(Value::as_f64);

                let explicit_sr = mr_rs_meta
                    .or(ch_rs_meta)
                    .and_then(|r| r.get("sample_rate"))
                    .and_then(Value::as_u64)
                    .map(|v| v as u32)
                    .filter(|&v| v > 0);
                let explicit_ch = mr_rs_meta
                    .or(ch_rs_meta)
                    .and_then(|r| r.get("channels"))
                    .and_then(Value::as_u64)
                    .map(|v| v as u16)
                    .filter(|&v| v > 0);

                let (clip_fps, fps_provenance, sample_rate) = if is_video {
                    match rate.filter(|&r| r > 1.0 && r <= 240.0).and_then(FrameRate::from_approx_fps) {
                        Some(fps) => (
                            Some(fps),
                            MetadataProvenance::TimelineDeclared,
                            explicit_sr.unwrap_or(48_000),
                        ),
                        None => (
                            Some(timeline_fps),
                            MetadataProvenance::Inferred,
                            explicit_sr.unwrap_or(48_000),
                        ),
                    }
                } else {
                    let sr_hz = explicit_sr
                        .or_else(|| {
                            rate.filter(|r| (8_000.0..=384_000.0).contains(r))
                                .map(|r| r.round() as u32)
                        })
                        .unwrap_or(48_000);
                    (None, MetadataProvenance::Unknown, sr_hz)
                };
                let channels = explicit_ch.unwrap_or(2);

                let base_tc_sec = avail_start_sec.or(sr_start_sec).unwrap_or(0.0).max(0.0);
                let start_tc = if base_tc_sec > 0.0001 {
                    if let Some(fps) = clip_fps {
                        Some(RationalTime::snap_to_frame(base_tc_sec, fps))
                    } else {
                        Some(RationalTime::from_seconds_quantized(
                            base_tc_sec,
                            sample_rate as i64,
                        ))
                    }
                } else {
                    None
                };

                let source_in_sec = match (sr_start_sec, avail_start_sec) {
                    (Some(s), Some(a)) if s > a + 0.001 => s - a,
                    _ => 0.0,
                };
                let source_dur_sec = if source_in_sec > 0.001 || (active_dur + 0.02 < full_dur) {
                    Some(active_dur)
                } else {
                    None
                };

                if !is_video {
                    let is_linked_cam = link_group_id
                        .map(|id| linked_group_ids.contains(&id))
                        .unwrap_or(false)
                        || video_clip_keys
                            .iter()
                            .any(|(vp, vo)| vp == &path && (*vo - clip_offset).abs() < 0.25);
                    if is_linked_cam {
                        continue;
                    }
                }

                parsed_clips.push(PendingOtioClip {
                    name,
                    path,
                    timeline_offset_sec: clip_offset,
                    full_dur_sec: full_dur,
                    source_in_sec,
                    source_dur_sec,
                    start_tc,
                    clip_fps,
                    fps_provenance,
                    sample_rate,
                    channels,
                    link_group_id,
                });
            }

            if parsed_clips.is_empty() {
                continue;
            }

            let raw_track_name = tr
                .get("name")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(String::from)
                .unwrap_or_else(|| {
                    if is_video {
                        format!("Camera V{track_ordinal}")
                    } else {
                        format!("Audio A{track_ordinal}")
                    }
                });

            let tid = project.add_track(
                raw_track_name,
                if is_video {
                    TrackKind::Camera
                } else {
                    TrackKind::ExternalAudio
                },
            );

            for pc in parsed_clips {
                if is_video {
                    if let Some(lg) = pc.link_group_id {
                        linked_group_ids.insert(lg);
                    }
                    video_clip_keys.push((pc.path.clone(), pc.timeline_offset_sec));
                }
                let content_hash = blake3::hash(pc.path.to_string_lossy().as_bytes())
                    .to_hex()
                    .to_string();
                let (fps_n, fps_d) = pc
                    .clip_fps
                    .map(|f| {
                        let (n, d) = f.as_rational();
                        (Some(n as u32), Some(d as u32))
                    })
                    .unwrap_or((None, None));
                let meta = sync_model::MediaMetadata {
                    path: pc.path,
                    file_size: 0,
                    sample_rate: pc.sample_rate,
                    channels: pc.channels,
                    duration_seconds: pc.full_dur_sec,
                    frame_rate: pc.clip_fps,
                    start_timecode: pc.start_tc,
                    creation_timestamp_unix: None,
                    audio_ltc_seconds: None,
                    is_vfr: false,
                    source_fps_num: fps_n,
                    source_fps_den: fps_d,
                    source_fps_provenance: pc.fps_provenance,
                    start_timecode_drop_frame: None,
                    is_interlaced: false,
                    audio_stream_count: None,
                    channel_layout: None,
                    ..Default::default()
                };
                let cid = project.add_clip(tid, pc.name, meta, content_hash);
                let c = &mut project.clips[cid.0 as usize];
                c.timeline_offset_seconds = pc.timeline_offset_sec;
                c.original_timeline_offset_seconds = Some(pc.timeline_offset_sec);
                c.source_in_seconds = pc.source_in_sec;
                c.source_duration_seconds = pc.source_dur_sec;
                if let Some(cf) = pc.clip_fps {
                    if cf != timeline_fps {
                        c.retiming_kind = RetimingKind::MixedRateNormalSpeed;
                        c.playback_speed_percent = Some(100.0);
                    }
                }
            }
        }
    }

    Ok(project)
}

fn otio_rational_to_sec(v: Option<&Value>) -> Option<f64> {
    let obj = v?;
    let val = obj.get("value").and_then(Value::as_f64)?;
    let rate = obj.get("rate").and_then(Value::as_f64)?;
    if rate > 0.0 && val.is_finite() {
        Some(val / rate)
    } else {
        None
    }
}

fn otio_timerange_start_sec(tr: Option<&Value>) -> Option<f64> {
    otio_rational_to_sec(tr?.get("start_time"))
}

fn otio_timerange_duration_sec(tr: Option<&Value>) -> Option<f64> {
    otio_rational_to_sec(tr?.get("duration"))
}

fn build_track_items(
    clips: &[&Clip],
    timeline_fps: FrameRate,
    tl_rate: f64,
    is_video: bool,
    muted: bool,
    include_clip_markers: bool,
    link_group_ids: &std::collections::HashMap<u32, u32>,
) -> Vec<Value> {
    let mut items: Vec<Value> = Vec::new();
    let mut cursor_frames: i64 = 0;

    for clip in clips {
        let active_dur_sec = clip.active_duration_seconds();
        let start_frame = RationalTime::snap_to_frame(clip.timeline_offset_seconds.max(0.0), timeline_fps)
            .to_frame_index_nearest(timeline_fps);
        let end_frame = RationalTime::snap_to_frame(clip.timeline_end_seconds().max(0.0), timeline_fps)
            .to_frame_index_nearest(timeline_fps)
            .max(start_frame + 1);
        let dur_frames = end_frame - start_frame;

        // Clips are pre-partitioned into non-overlapping lanes; gap_frames is strictly >= 0.
        let gap_frames = (start_frame - cursor_frames).max(0);
        if gap_frames > 0 {
            items.push(json!({
                "OTIO_SCHEMA": "Gap.1",
                "metadata": {},
                "name": "",
                "source_range": {
                    "OTIO_SCHEMA": "TimeRange.1",
                    "start_time": rational_time(0.0, tl_rate),
                    "duration": rational_time(gap_frames as f64, tl_rate)
                },
                "effects": [],
                "markers": [],
                "enabled": true
            }));
        }

        let native_sr = if clip.media.sample_rate > 0 {
            clip.media.sample_rate
        } else {
            48_000
        };
        let native_ch = clip.media.channels.max(1);

        // Source media native rate & exact embedded SMPTE start timecode (never overwritten by Audio LTC!)
        let (src_rate, avail_start_units, avail_dur_units, trim_in_units, trim_dur_units) =
            if is_video || clip.media.frame_rate.is_some() {
                let clip_fps = clip.media.frame_rate.unwrap_or(timeline_fps);
                let r = fps_exact_rate(clip_fps);
                let base_u = clip
                    .media
                    .start_timecode
                    .map(|tc| tc.to_frame_index_nearest(clip_fps).max(0) as f64)
                    .unwrap_or(0.0);
                let full_u = RationalTime::snap_to_frame(clip.media.duration_seconds.max(0.0), clip_fps)
                    .to_frame_index_nearest(clip_fps)
                    .max(1) as f64;
                let in_u = base_u
                    + RationalTime::snap_to_frame(clip.source_in_seconds.max(0.0), clip_fps)
                        .to_frame_index_nearest(clip_fps) as f64;
                let act_u = RationalTime::snap_to_frame(active_dur_sec.max(0.0), clip_fps)
                    .to_frame_index_nearest(clip_fps)
                    .max(1) as f64;
                (r, base_u, full_u, in_u, act_u)
            } else {
                // External audio: sample-accurate native rate (44100 / 48000 / 88200 / 96000 / 192000 Hz)
                let sr_f = native_sr as f64;
                let base_u = clip
                    .media
                    .start_timecode
                    .map(|tc| tc.to_sample_index_nearest(native_sr).max(0) as f64)
                    .unwrap_or(0.0);
                let full_u = (clip.media.duration_seconds * sr_f).round().max(1.0);
                let in_u = base_u + (clip.source_in_seconds.max(0.0) * sr_f).round();
                let act_u = (active_dur_sec * sr_f).round().max(1.0);
                (sr_f, base_u, full_u, in_u, act_u)
            };

        let mut clip_markers: Vec<Value> = Vec::new();
        if include_clip_markers {
            if let Some(dw) = clip.drift_warning {
                clip_markers.push(json!({
                    "OTIO_SCHEMA": "Marker.2",
                    "metadata": {},
                    "name": "Clock Drift",
                    "marked_range": {
                        "OTIO_SCHEMA": "TimeRange.1",
                        "start_time": rational_time(trim_in_units, src_rate),
                        "duration": rational_time(1.0, src_rate)
                    },
                    "color": "RED",
                    "comment": format!("{:+.1} ppm (~{:.2}f slip)", dw.ppm, dw.estimated_slip_frames)
                }));
            }
            if matches!(clip.status, SyncStatus::Unmatched) {
                clip_markers.push(json!({
                    "OTIO_SCHEMA": "Marker.2",
                    "metadata": {},
                    "name": "Unmatched B-Roll",
                    "marked_range": {
                        "OTIO_SCHEMA": "TimeRange.1",
                        "start_time": rational_time(trim_in_units, src_rate),
                        "duration": rational_time(1.0, src_rate)
                    },
                    "color": "YELLOW",
                    "comment": clip.sync_note.as_deref().unwrap_or("Unmatched clip")
                }));
            }
        }

        let mut clip_meta = serde_json::Map::new();
        if let Some(&link_id) = link_group_ids.get(&clip.id.0) {
            clip_meta.insert(
                "Resolve_OTIO".to_string(),
                json!({ "Link Group ID": link_id }),
            );
        }

        let target_url = path_to_file_uri(&clip.media.path);
        let source_range = json!({
            "OTIO_SCHEMA": "TimeRange.1",
            "start_time": rational_time(trim_in_units, src_rate),
            "duration": rational_time(trim_dur_units, src_rate)
        });

        items.push(json!({
            "OTIO_SCHEMA": "Clip.2",
            "metadata": Value::Object(clip_meta),
            "name": clip.name,
            "source_range": source_range,
            "effects": [],
            "markers": clip_markers,
            "enabled": !muted,
            "media_references": {
                "DEFAULT_MEDIA": {
                    "OTIO_SCHEMA": "ExternalReference.1",
                    "metadata": {
                        "ResolveSync": {
                            "sample_rate": native_sr,
                            "channels": native_ch
                        }
                    },
                    "name": clip.name,
                    "available_range": {
                        "OTIO_SCHEMA": "TimeRange.1",
                        "start_time": rational_time(avail_start_units, src_rate),
                        "duration": rational_time(avail_dur_units, src_rate)
                    },
                    "target_url": target_url
                }
            },
            "active_media_reference_key": "DEFAULT_MEDIA"
        }));

        cursor_frames = start_frame + dur_frames;
    }

    items
}

fn rational_time(value: f64, rate: f64) -> Value {
    json!({
        "OTIO_SCHEMA": "RationalTime.1",
        "rate": rate,
        "value": value
    })
}

fn fps_exact_rate(fps: FrameRate) -> f64 {
    fps.as_f64()
}

fn fps_nominal_timebase(fps: FrameRate) -> f64 {
    fps.nominal_int() as f64
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use sync_model::{MediaMetadata, RationalTime, SyncConfidence};

    fn sample_project() -> Project {
        let mut p = Project::new("Wedding Multicam", FrameRate::Fps23_976);
        let t_cam1 = p.add_track("Sony FX3", TrackKind::Camera);
        let t_cam2 = p.add_track("Sony A7S3", TrackKind::Camera);
        let t_aud = p.add_track("Zoom F3", TrackKind::ExternalAudio);

        let c1 = p.add_clip(
            t_cam1,
            "FX32491.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/CamA/FX32491.MP4"),
                file_size: 100_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 10.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: Some(RationalTime::new(3600 * 24000, 24000)),
                creation_timestamp_unix: None,
                audio_ltc_seconds: Some(14.0 * 3600.0),
                is_vfr: false,
                ..Default::default()
            },
            "h1".to_string(),
        );
        let c2 = p.add_clip(
            t_cam2,
            "A7S001.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/CamB/A7S001.MP4"),
                file_size: 100_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 8.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: Some(RationalTime::new(7200, 1)),
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
            },
            "h2".to_string(),
        );
        let c3 = p.add_clip(
            t_cam2,
            "BROLL_01.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/CamB/BROLL_01.MP4"),
                file_size: 50_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 5.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
            },
            "h3".to_string(),
        );
        let c4 = p.add_clip(
            t_aud,
            "ZOOM001.WAV",
            MediaMetadata {
                path: PathBuf::from("/Volumes/SSD/Audio/ZOOM001.WAV"),
                file_size: 200_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 12.0,
                frame_rate: None,
                start_timecode: Some(RationalTime::new(3600, 1)),
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
            },
            "h4".to_string(),
        );

        p.clips[c1.0 as usize].timeline_offset_seconds = 0.0;
        p.clips[c1.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 25.0,
        };
        p.clips[c2.0 as usize].timeline_offset_seconds = 2.0;
        p.clips[c2.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 22.0,
        };
        p.clips[c3.0 as usize].timeline_offset_seconds = 20.0;
        p.clips[c3.0 as usize].status = SyncStatus::Unmatched;
        p.clips[c4.0 as usize].timeline_offset_seconds = 0.0;
        p.clips[c4.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 28.0,
        };

        p
    }

    #[test]
    fn exports_valid_resolve_otio_preserving_embedded_tc_and_unmatched_modes() {
        let project = sample_project();
        let json_str = export_otio(&project, &OtioExportOptions::default()).unwrap();
        let v: Value = serde_json::from_str(&json_str).unwrap();

        assert_eq!(v["OTIO_SCHEMA"], "Timeline.1");
        assert_eq!(v["name"], "Wedding Multicam");
        let tracks = v["tracks"]["children"].as_array().unwrap();
        // 2 Video tracks + 2 Camera Audio tracks + 1 External Audio track = 5 tracks
        assert_eq!(tracks.len(), 5);
        assert_eq!(tracks[0]["kind"], "Video");
        assert_eq!(tracks[2]["kind"], "Audio");
        assert_eq!(tracks[4]["kind"], "Audio");

        // Verify Sony FX3 Clip.2 kept its REAL embedded 01:00:00:00 TC (NOT its 14:00 Audio LTC!)
        let fx3_clip = &tracks[0]["children"][0];
        assert_eq!(fx3_clip["OTIO_SCHEMA"], "Clip.2");
        let start_val = fx3_clip["source_range"]["start_time"]["value"]
            .as_f64()
            .unwrap();
        let expected_frames = (3600.0 * FrameRate::Fps23_976.as_f64()).round();
        assert!((start_val - expected_frames).abs() <= 1.0);
        assert_eq!(
            fx3_clip["media_references"]["DEFAULT_MEDIA"]["target_url"],
            "file:///Volumes/SSD/CamA/FX32491.MP4"
        );

        // Verify Exclude mode omits BROLL_01.MP4
        let excluded = export_otio(
            &project,
            &OtioExportOptions {
                unmatched_mode: UnmatchedExportMode::Exclude,
                ..Default::default()
            },
        )
        .unwrap();
        assert!(!excluded.contains("BROLL_01.MP4"));

        // Verify SeparateBRollTrack creates dedicated "Unmatched B-Roll" video track
        let broll = export_otio(
            &project,
            &OtioExportOptions {
                unmatched_mode: UnmatchedExportMode::SeparateBRollTrack,
                ..Default::default()
            },
        )
        .unwrap();
        assert!(broll.contains("Unmatched B-Roll"));
        assert!(broll.contains("BROLL_01.MP4"));
    }

    #[test]
    fn otio_roundtrips_export_and_parse_with_trim_and_dedup() {
        let mut project = sample_project();
        // Trim Zoom audio to start 2.0s into source and last 6.0s
        project.clips[3].source_in_seconds = 2.0;
        project.clips[3].source_duration_seconds = Some(6.0);

        let json_str = export_otio(&project, &OtioExportOptions::default()).unwrap();
        let imported = parse_otio(&json_str).unwrap();

        assert_eq!(imported.name, "Wedding Multicam");
        // Camera scratch audio tracks deduplicated via Resolve_OTIO.Link Group ID:
        // 2 Camera tracks + 1 External Audio track = 3 tracks
        assert_eq!(imported.tracks.len(), 3);
        assert_eq!(imported.clips.len(), 4);

        let zoom = imported
            .clips
            .iter()
            .find(|c| c.name == "ZOOM001.WAV")
            .unwrap();
        assert!((zoom.source_in_seconds - 2.0).abs() < 0.05);
        assert!((zoom.active_duration_seconds() - 6.0).abs() < 0.05);
        assert!((zoom.media.duration_seconds - 12.0).abs() < 0.05);
    }
}
