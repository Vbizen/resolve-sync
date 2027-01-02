use crate::fcpxml::InterchangeError;
use crate::uri::{file_uri_to_path, path_to_file_uri};
use quick_xml::events::{BytesDecl, BytesEnd, BytesStart, BytesText, Event};
use quick_xml::{Reader, Writer};
use std::collections::{HashMap, HashSet};
use std::io::Cursor;
use std::path::PathBuf;
use sync_model::{
    ClipId, FrameRate, ImportedTimelineFormat, MediaMetadata, MetadataProvenance, Project,
    RationalTime, RetimingKind, TrackKind, UnmatchedExportMode,
};

/// Options for exporting a DaVinci Resolve & Adobe Premiere Pro compatible Final Cut Pro 7 XML (`<xmeml version="5">`).
#[derive(Debug, Clone)]
pub struct XmemlExportOptions {
    pub width: u32,
    pub height: u32,
    /// Sequence starting timecode in seconds (default 3600.0 = 01:00:00:00).
    pub start_timecode_seconds: f64,
    pub drop_frame: bool,
    pub include_markers: bool,
    pub unmatched_mode: UnmatchedExportMode,
}

impl Default for XmemlExportOptions {
    fn default() -> Self {
        Self {
            width: 1920,
            height: 1080,
            start_timecode_seconds: 3600.0,
            drop_frame: false,
            include_markers: true,
            unmatched_mode: UnmatchedExportMode::KeepOnTrack,
        }
    }
}

impl XmemlExportOptions {
    /// Populate defaults from the project's original imported `timeline_metadata` before falling back.
    pub fn from_project(project: &Project) -> Self {
        let tm = &project.timeline_metadata;
        Self {
            width: tm.width.filter(|&w| w > 0).unwrap_or(1920),
            height: tm.height.filter(|&h| h > 0).unwrap_or(1080),
            start_timecode_seconds: tm.start_timecode_seconds.unwrap_or(3600.0),
            drop_frame: tm.drop_frame.unwrap_or(false) && project.timeline_fps.is_drop_frame_capable(),
            include_markers: true,
            unmatched_mode: UnmatchedExportMode::KeepOnTrack,
        }
    }
}

#[derive(Debug, Clone, Default)]
struct XmemlFileDef {
    name: String,
    path: Option<PathBuf>,
    duration_frames: Option<f64>,
    timebase: Option<u32>,
    ntsc: Option<bool>,
    sample_rate: Option<u32>,
    channels: Option<u16>,
    channel_layout: Option<String>,
    tc_frame: Option<i64>,
    tc_timebase: Option<u32>,
    tc_ntsc: Option<bool>,
    tc_drop_frame: Option<bool>,
    is_interlaced: bool,
    has_video: bool,
}

#[derive(Debug, Clone, Default)]
struct XmemlClipItem {
    id: String,
    name: String,
    file_id: Option<String>,
    start_frames: Option<f64>,
    end_frames: Option<f64>,
    in_frames: Option<f64>,
    out_frames: Option<f64>,
    timebase: Option<u32>,
    ntsc: Option<bool>,
    enabled: bool,
    linked_ids: Vec<String>,
    source_track_index: Option<u32>,
}

/// Parse a DaVinci Resolve / Premiere Pro Final Cut Pro 7 XML (`<xmeml version="4|5">`)
/// timeline into a `Project`, preserving original resolution, start timecode, DF/NDF,
/// source In/Out trims, native source frame rate, sample rate, multichannel counts,
/// camera layers (`V1`, `V2`, ...), and standalone external audio tracks (`A1`, `A2`, ...).
pub fn parse_xmeml(xml: &str) -> Result<Project, InterchangeError> {
    let mut reader = Reader::from_str(xml);
    reader.config_mut().trim_text(true);

    let mut xmeml_version: Option<String> = None;
    let mut seq_name = String::from("Imported Resolve Timeline");
    let mut seq_timebase: u32 = 24;
    let mut seq_ntsc: bool = true;
    let mut seq_has_rate = false;
    let mut seq_width: Option<u32> = None;
    let mut seq_height: Option<u32> = None;
    let mut seq_par: Option<String> = None;
    let mut seq_interlaced: Option<bool> = None;
    let mut seq_audio_sr: Option<u32> = None;
    let mut seq_tc_frame: Option<i64> = None;
    let mut seq_tc_timebase: Option<u32> = None;
    let mut seq_tc_ntsc: Option<bool> = None;
    let mut seq_tc_drop_frame: Option<bool> = None;

    let mut files: HashMap<String, XmemlFileDef> = HashMap::new();
    let mut video_tracks: Vec<Vec<XmemlClipItem>> = Vec::new();
    let mut audio_tracks: Vec<Vec<XmemlClipItem>> = Vec::new();

    // Traversal stack of XML tag names
    let mut path_stack: Vec<String> = Vec::new();
    let mut in_sequence = false;
    let mut in_seq_timecode = false;
    let mut in_file_timecode = false;
    let mut section: Option<&'static str> = None; // Some("video") | Some("audio") inside sequence/media
    let mut current_track_clips: Option<Vec<XmemlClipItem>> = None;
    let mut current_clip: Option<XmemlClipItem> = None;
    let mut current_file_id: Option<String> = None;
    let mut text_buf = String::new();

    let mut buf = Vec::new();
    loop {
        match reader.read_event_into(&mut buf)? {
            Event::Start(ref e) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let attrs = collect_attrs(e)?;
                let parent = path_stack.last().map(|s| s.as_str()).unwrap_or("");

                match tag.as_str() {
                    "xmeml" => {
                        if let Some(v) = attrs.get("version") {
                            xmeml_version = Some(v.clone());
                        }
                    }
                    "sequence" => {
                        in_sequence = true;
                    }
                    "timecode" if current_file_id.is_some() => {
                        in_file_timecode = true;
                    }
                    "timecode" if in_sequence && current_clip.is_none() && parent == "sequence" => {
                        in_seq_timecode = true;
                    }
                    "video" if in_sequence && parent == "media" && current_file_id.is_none() => {
                        section = Some("video");
                    }
                    "audio" if in_sequence && parent == "media" && current_file_id.is_none() => {
                        section = Some("audio");
                    }
                    "video" if current_file_id.is_some() && parent == "media" => {
                        if let Some(ref fid) = current_file_id {
                            if let Some(f) = files.get_mut(fid) {
                                f.has_video = true;
                            }
                        }
                    }
                    "track" if in_sequence && (parent == "video" || parent == "audio") && current_file_id.is_none() => {
                        current_track_clips = Some(Vec::new());
                    }
                    "clipitem" if current_track_clips.is_some() => {
                        let id = attrs.get("id").cloned().unwrap_or_default();
                        current_clip = Some(XmemlClipItem {
                            id,
                            enabled: true,
                            ..Default::default()
                        });
                    }
                    "file" if current_clip.is_some() => {
                        let fid = attrs.get("id").cloned().unwrap_or_else(|| {
                            format!("anon_file_{}", files.len())
                        });
                        if let Some(ref mut clip) = current_clip {
                            clip.file_id = Some(fid.clone());
                        }
                        files.entry(fid.clone()).or_default();
                        current_file_id = Some(fid);
                    }
                    _ => {}
                }

                path_stack.push(tag);
                text_buf.clear();
            }
            Event::Empty(ref e) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let attrs = collect_attrs(e)?;
                if tag == "file" && current_clip.is_some() {
                    if let Some(fid) = attrs.get("id").cloned() {
                        if let Some(ref mut clip) = current_clip {
                            clip.file_id = Some(fid.clone());
                        }
                        files.entry(fid).or_default();
                    }
                } else if tag == "video" && current_file_id.is_some() {
                    if let Some(ref fid) = current_file_id {
                        if let Some(f) = files.get_mut(fid) {
                            f.has_video = true;
                        }
                    }
                }
            }
            Event::Text(ref e) => {
                if let Ok(t) = e.unescape() {
                    text_buf.push_str(&t);
                }
            }
            Event::CData(ref e) => {
                text_buf.push_str(&String::from_utf8_lossy(e.as_ref()));
            }
            Event::End(ref e) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let val = text_buf.trim().to_string();
                let parent = if path_stack.len() >= 2 {
                    path_stack[path_stack.len() - 2].as_str()
                } else {
                    ""
                };
                let grandparent = if path_stack.len() >= 3 {
                    path_stack[path_stack.len() - 3].as_str()
                } else {
                    ""
                };

                if let Some(ref fid) = current_file_id {
                    if let Some(fdef) = files.get_mut(fid) {
                        if in_file_timecode {
                            match tag.as_str() {
                                "frame" if parent == "timecode" => {
                                    if let Ok(fr) = val.parse::<i64>() {
                                        fdef.tc_frame = Some(fr.max(0));
                                    }
                                }
                                "timebase" if parent == "rate" && grandparent == "timecode" => {
                                    if let Ok(tb) = val.parse::<u32>() {
                                        fdef.tc_timebase = Some(tb);
                                    }
                                }
                                "ntsc" if parent == "rate" && grandparent == "timecode" => {
                                    fdef.tc_ntsc = Some(val.eq_ignore_ascii_case("true"));
                                }
                                "displayformat" if parent == "timecode" => {
                                    fdef.tc_drop_frame = Some(val.eq_ignore_ascii_case("DF"));
                                }
                                _ => {}
                            }
                        } else {
                            match tag.as_str() {
                                "name" if parent == "file" && !val.is_empty() => {
                                    fdef.name = val.clone();
                                }
                                "pathurl" if !val.is_empty() => {
                                    fdef.path = Some(file_uri_to_path(&val));
                                }
                                "duration" if parent == "file" => {
                                    if let Ok(d) = val.parse::<f64>() {
                                        fdef.duration_frames = Some(d);
                                    }
                                }
                                "timebase" if parent == "rate" && grandparent == "file" => {
                                    if let Ok(tb) = val.parse::<u32>() {
                                        fdef.timebase = Some(tb);
                                    }
                                }
                                "ntsc" if parent == "rate" && grandparent == "file" => {
                                    fdef.ntsc = Some(val.eq_ignore_ascii_case("true"));
                                }
                                "samplerate" => {
                                    if let Ok(sr) = val.parse::<u32>() {
                                        if sr > 0 {
                                            fdef.sample_rate = Some(sr);
                                        }
                                    }
                                }
                                "channelcount" => {
                                    if let Ok(ch) = val.parse::<u16>() {
                                        if ch > 0 {
                                            fdef.channels = Some(ch);
                                        }
                                    }
                                }
                                "layout" if parent == "audio" && !val.is_empty() => {
                                    fdef.channel_layout = Some(val.to_ascii_lowercase());
                                }
                                "fielddominance" if !val.is_empty() => {
                                    fdef.is_interlaced = !val.eq_ignore_ascii_case("none");
                                }
                                _ => {}
                            }
                        }
                    }
                } else if let Some(ref mut clip) = current_clip {
                    match tag.as_str() {
                        "name" if parent == "clipitem" && !val.is_empty() => {
                            clip.name = val.clone();
                        }
                        "start" if parent == "clipitem" => {
                            if let Ok(v) = val.parse::<f64>() {
                                clip.start_frames = Some(v);
                            }
                        }
                        "end" if parent == "clipitem" => {
                            if let Ok(v) = val.parse::<f64>() {
                                clip.end_frames = Some(v);
                            }
                        }
                        "in" if parent == "clipitem" => {
                            if let Ok(v) = val.parse::<f64>() {
                                clip.in_frames = Some(v);
                            }
                        }
                        "out" if parent == "clipitem" => {
                            if let Ok(v) = val.parse::<f64>() {
                                clip.out_frames = Some(v);
                            }
                        }
                        "timebase" if parent == "rate" && grandparent == "clipitem" => {
                            if let Ok(tb) = val.parse::<u32>() {
                                clip.timebase = Some(tb);
                            }
                        }
                        "ntsc" if parent == "rate" && grandparent == "clipitem" => {
                            clip.ntsc = Some(val.eq_ignore_ascii_case("true"));
                        }
                        "enabled" if parent == "clipitem" => {
                            clip.enabled = !val.eq_ignore_ascii_case("false");
                        }
                        "linkclipref" if parent == "link" && !val.is_empty() => {
                            clip.linked_ids.push(val.clone());
                        }
                        "trackindex" if parent == "sourcetrack" => {
                            if let Ok(idx) = val.parse::<u32>() {
                                clip.source_track_index = Some(idx);
                            }
                        }
                        _ => {}
                    }
                } else if in_seq_timecode {
                    match tag.as_str() {
                        "frame" if parent == "timecode" => {
                            if let Ok(fr) = val.parse::<i64>() {
                                seq_tc_frame = Some(fr.max(0));
                            }
                        }
                        "timebase" if parent == "rate" && grandparent == "timecode" => {
                            if let Ok(tb) = val.parse::<u32>() {
                                seq_tc_timebase = Some(tb);
                            }
                        }
                        "ntsc" if parent == "rate" && grandparent == "timecode" => {
                            seq_tc_ntsc = Some(val.eq_ignore_ascii_case("true"));
                        }
                        "displayformat" if parent == "timecode" => {
                            seq_tc_drop_frame = Some(val.eq_ignore_ascii_case("DF"));
                        }
                        _ => {}
                    }
                } else if in_sequence {
                    match tag.as_str() {
                        "name" if parent == "sequence" && !val.is_empty() => {
                            seq_name = val.clone();
                        }
                        "timebase" if parent == "rate" && grandparent == "sequence" => {
                            if let Ok(tb) = val.parse::<u32>() {
                                seq_timebase = tb;
                                seq_has_rate = true;
                            }
                        }
                        "ntsc" if parent == "rate" && grandparent == "sequence" => {
                            seq_ntsc = val.eq_ignore_ascii_case("true");
                        }
                        "width"
                            if current_track_clips.is_none()
                                && section == Some("video")
                                && parent == "samplecharacteristics" =>
                        {
                            if let Ok(w) = val.parse::<u32>() {
                                if w > 0 {
                                    seq_width = Some(w);
                                }
                            }
                        }
                        "height"
                            if current_track_clips.is_none()
                                && section == Some("video")
                                && parent == "samplecharacteristics" =>
                        {
                            if let Ok(h) = val.parse::<u32>() {
                                if h > 0 {
                                    seq_height = Some(h);
                                }
                            }
                        }
                        "pixelaspectratio"
                            if current_track_clips.is_none()
                                && section == Some("video")
                                && parent == "samplecharacteristics"
                                && !val.is_empty() =>
                        {
                            seq_par = Some(val.clone());
                        }
                        "fielddominance"
                            if current_track_clips.is_none()
                                && section == Some("video")
                                && parent == "samplecharacteristics"
                                && !val.is_empty() =>
                        {
                            seq_interlaced = Some(!val.eq_ignore_ascii_case("none"));
                        }
                        "samplerate"
                            if current_track_clips.is_none()
                                && section == Some("audio")
                                && parent == "samplecharacteristics" =>
                        {
                            if let Ok(sr) = val.parse::<u32>() {
                                if sr > 0 {
                                    seq_audio_sr = Some(sr);
                                }
                            }
                        }
                        _ => {}
                    }
                }

                // Close containers
                match tag.as_str() {
                    "timecode" if in_file_timecode => {
                        in_file_timecode = false;
                    }
                    "timecode" if in_seq_timecode => {
                        in_seq_timecode = false;
                    }
                    "file" => {
                        current_file_id = None;
                    }
                    "clipitem" => {
                        if let (Some(clip), Some(ref mut trk)) =
                            (current_clip.take(), current_track_clips.as_mut())
                        {
                            trk.push(clip);
                        }
                    }
                    "track" if current_file_id.is_none() => {
                        if let Some(clips) = current_track_clips.take() {
                            if !clips.is_empty() {
                                match section {
                                    Some("video") => video_tracks.push(clips),
                                    Some("audio") => audio_tracks.push(clips),
                                    _ => {}
                                }
                            }
                        }
                    }
                    "video" if parent == "media" && current_file_id.is_none() => {
                        section = None;
                    }
                    "audio" if parent == "media" && current_file_id.is_none() => {
                        section = None;
                    }
                    "sequence" => {
                        in_sequence = false;
                        section = None;
                    }
                    _ => {}
                }

                path_stack.pop();
                text_buf.clear();
            }
            Event::Eof => break,
            _ => {}
        }
        buf.clear();
    }

    if video_tracks.is_empty() && audio_tracks.is_empty() {
        return Err(InterchangeError::InvalidFcpxml(
            "No video or audio tracks found in FCP7 XML (<xmeml>)".to_string(),
        ));
    }

    let timeline_fps = if seq_has_rate {
        xmeml_rate_to_fps(seq_timebase, seq_ntsc)
    } else {
        FrameRate::Fps23_976
    };
    let seq_fps_f64 = timeline_fps.as_f64();
    let mut project = Project::new(seq_name, timeline_fps);

    // Preserve original sequence timeline metadata
    project.timeline_metadata.width = seq_width;
    project.timeline_metadata.height = seq_height;
    project.timeline_metadata.pixel_aspect_ratio = seq_par;
    project.timeline_metadata.is_interlaced = seq_interlaced;
    project.timeline_metadata.audio_sample_rate = seq_audio_sr;
    project.timeline_metadata.drop_frame = seq_tc_drop_frame;
    project.timeline_metadata.imported_format = Some(ImportedTimelineFormat::Xmeml);
    project.timeline_metadata.imported_format_version = xmeml_version;
    project.timeline_metadata.metadata_source = Some("XMEML sequence header".to_string());
    if let Some(fr) = seq_tc_frame {
        let tc_fps = match (seq_tc_timebase, seq_tc_ntsc) {
            (Some(tb), Some(nt)) => xmeml_rate_to_fps(tb, nt),
            (Some(tb), None) => xmeml_rate_to_fps(tb, seq_ntsc),
            _ => timeline_fps,
        };
        project.timeline_metadata.start_timecode_seconds =
            Some(RationalTime::from_frame_index(fr, tc_fps).to_seconds());
    }

    // Track linked audio clip IDs and (file_id, start_round, end_round) already covered by video tracks
    let mut linked_to_video_ids: HashSet<String> = HashSet::new();
    let mut video_clip_keys: HashSet<(String, i64, i64)> = HashSet::new();

    // 1. Add every video track (V1, V2, V3, ...) as a Camera track
    for (idx, clips) in video_tracks.iter().enumerate() {
        let tid = project.add_track(format!("Video Track {}", idx + 1), TrackKind::Camera);
        for item in clips {
            for link_id in &item.linked_ids {
                if link_id != &item.id {
                    linked_to_video_ids.insert(link_id.clone());
                }
            }
            let Some(ref fid) = item.file_id else {
                continue;
            };
            let Some(fdef) = files.get(fid) else {
                continue;
            };
            let start_f = item.start_frames.unwrap_or(0.0).max(0.0);
            let end_f = item.end_frames.unwrap_or(start_f);
            video_clip_keys.insert((fid.clone(), start_f.round() as i64, end_f.round() as i64));

            // Preserve source/file frame rate independently from timeline FPS!
            let (source_fps, fps_prov) = if let Some(tb) = fdef.timebase {
                let nt = fdef.ntsc.unwrap_or(false);
                (xmeml_rate_to_fps(tb, nt), MetadataProvenance::TimelineDeclared)
            } else if let Some(tb) = item.timebase {
                let nt = item.ntsc.unwrap_or(false);
                (xmeml_rate_to_fps(tb, nt), MetadataProvenance::TimelineDeclared)
            } else {
                (timeline_fps, MetadataProvenance::Inferred)
            };
            let item_fps = item
                .timebase
                .map(|tb| xmeml_rate_to_fps(tb, item.ntsc.unwrap_or(false)))
                .unwrap_or(timeline_fps);
            let item_fps_f64 = item_fps.as_f64();
            let offset_sec = RationalTime::from_frame_index(start_f.round() as i64, timeline_fps).to_seconds();

            let active_dur_frames = if end_f > start_f {
                Some(end_f - start_f)
            } else if let (Some(in_f), Some(out_f)) = (item.in_frames, item.out_frames) {
                if out_f > in_f {
                    Some(out_f - in_f)
                } else {
                    None
                }
            } else {
                None
            };
            let active_dur_sec = active_dur_frames.map(|d| (d / item_fps_f64).max(0.0));
            let full_dur_sec = fdef
                .duration_frames
                .filter(|&d| d > 0.0)
                .map(|d| d / source_fps.as_f64())
                .or(active_dur_sec)
                .unwrap_or(0.0)
                .max(active_dur_sec.unwrap_or(0.0));

            // Preserve source In / Out trims separately from full source duration
            let source_in_sec = item
                .in_frames
                .filter(|&v| v.is_finite() && v > 0.0)
                .map(|v| v / item_fps_f64)
                .unwrap_or(0.0);
            let source_dur_sec = active_dur_sec.filter(|&ad| {
                source_in_sec > 1e-4 || (full_dur_sec > 0.0 && ad + 0.02 < full_dur_sec)
            });

            let start_tc = fdef.tc_frame.map(|fr| {
                let tc_fps = match (fdef.tc_timebase, fdef.tc_ntsc) {
                    (Some(tb), Some(nt)) => xmeml_rate_to_fps(tb, nt),
                    (Some(tb), None) => xmeml_rate_to_fps(tb, source_fps.is_ntsc()),
                    _ => source_fps,
                };
                RationalTime::from_frame_index(fr, tc_fps)
            });

            let path = fdef
                .path
                .clone()
                .unwrap_or_else(|| PathBuf::from(if !fdef.name.is_empty() { &fdef.name } else { &item.name }));
            let clip_name = if !item.name.is_empty() {
                item.name.clone()
            } else if !fdef.name.is_empty() {
                fdef.name.clone()
            } else {
                path.file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| "Clip".to_string())
            };
            let content_hash = blake3::hash(path.to_string_lossy().as_bytes())
                .to_hex()
                .to_string();

            let (fps_n, fps_d) = source_fps.as_rational();
            let meta = MediaMetadata {
                path,
                file_size: 0,
                sample_rate: fdef.sample_rate.or(seq_audio_sr).unwrap_or(48_000),
                channels: fdef.channels.unwrap_or(2),
                duration_seconds: full_dur_sec,
                frame_rate: Some(source_fps),
                start_timecode: start_tc,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                source_fps_num: Some(fps_n as u32),
                source_fps_den: Some(fps_d as u32),
                source_fps_provenance: fps_prov,
                start_timecode_drop_frame: fdef.tc_drop_frame,
                is_interlaced: fdef.is_interlaced,
                audio_stream_count: None,
                channel_layout: fdef.channel_layout.clone(),
                ..Default::default()
            };
            let cid: ClipId = project.add_clip(tid, clip_name, meta, content_hash);
            let c = &mut project.clips[cid.0 as usize];
            c.timeline_offset_seconds = offset_sec;
            c.original_timeline_offset_seconds = Some(offset_sec);
            c.source_in_seconds = source_in_sec;
            c.source_duration_seconds = source_dur_sec;
            c.original_clip_id = if item.id.is_empty() { None } else { Some(item.id.clone()) };
            if source_fps != timeline_fps {
                c.retiming_kind = RetimingKind::MixedRateNormalSpeed;
                c.playback_speed_percent = Some(100.0);
            }
        }
    }

    // 2. Add standalone ExternalAudio tracks, skipping camera-linked scratch audio and duplicate stereo R-channels
    let mut seen_audio_keys: HashSet<(String, i64, i64)> = HashSet::new();
    let mut aud_num = 0usize;

    for clips in &audio_tracks {
        let mut standalone: Vec<&XmemlClipItem> = Vec::new();
        for item in clips {
            if !item.id.is_empty() && linked_to_video_ids.contains(&item.id) {
                continue;
            }
            let Some(ref fid) = item.file_id else {
                continue;
            };
            let start_f = item.start_frames.unwrap_or(0.0).max(0.0);
            let end_f = item.end_frames.unwrap_or(start_f);
            let key = (fid.clone(), start_f.round() as i64, end_f.round() as i64);

            // Skip camera scratch audio or duplicate stereo R channel of the same audio file
            if video_clip_keys.contains(&key) || seen_audio_keys.contains(&key) {
                continue;
            }
            if let Some(fdef) = files.get(fid) {
                if fdef.has_video {
                    continue;
                }
            }
            seen_audio_keys.insert(key);
            standalone.push(item);
        }

        if standalone.is_empty() {
            continue;
        }

        aud_num += 1;
        let tid = project.add_track(format!("Audio Track {aud_num}"), TrackKind::ExternalAudio);
        for item in standalone {
            let Some(ref fid) = item.file_id else {
                continue;
            };
            let Some(fdef) = files.get(fid) else {
                continue;
            };
            let start_f = item.start_frames.unwrap_or(0.0).max(0.0);
            let end_f = item.end_frames.unwrap_or(start_f);
            let item_fps = item
                .timebase
                .map(|tb| xmeml_rate_to_fps(tb, item.ntsc.unwrap_or(false)))
                .unwrap_or(timeline_fps);
            let item_fps_f64 = item_fps.as_f64();
            let offset_sec = RationalTime::from_frame_index(start_f.round() as i64, timeline_fps).to_seconds();

            let active_dur_frames = if end_f > start_f {
                Some(end_f - start_f)
            } else if let (Some(in_f), Some(out_f)) = (item.in_frames, item.out_frames) {
                if out_f > in_f {
                    Some(out_f - in_f)
                } else {
                    None
                }
            } else {
                None
            };
            let active_dur_sec = active_dur_frames.map(|d| (d / item_fps_f64).max(0.0));
            let file_fps_f64 = fdef
                .timebase
                .map(|tb| xmeml_rate_to_fps(tb, fdef.ntsc.unwrap_or(false)).as_f64())
                .unwrap_or(seq_fps_f64);
            let full_dur_sec = fdef
                .duration_frames
                .filter(|&d| d > 0.0)
                .map(|d| d / file_fps_f64)
                .or(active_dur_sec)
                .unwrap_or(0.0)
                .max(active_dur_sec.unwrap_or(0.0));

            let source_in_sec = item
                .in_frames
                .filter(|&v| v.is_finite() && v > 0.0)
                .map(|v| v / item_fps_f64)
                .unwrap_or(0.0);
            let source_dur_sec = active_dur_sec.filter(|&ad| {
                source_in_sec > 1e-4 || (full_dur_sec > 0.0 && ad + 0.02 < full_dur_sec)
            });

            let sr = fdef.sample_rate.or(seq_audio_sr).unwrap_or(48_000);
            let start_tc = fdef.tc_frame.map(|fr| {
                let tc_fps = match (fdef.tc_timebase, fdef.tc_ntsc) {
                    (Some(tb), Some(nt)) => xmeml_rate_to_fps(tb, nt),
                    (Some(tb), None) => xmeml_rate_to_fps(tb, seq_ntsc),
                    _ => timeline_fps,
                };
                RationalTime::from_frame_index(fr, tc_fps)
            });

            let path = fdef
                .path
                .clone()
                .unwrap_or_else(|| PathBuf::from(if !fdef.name.is_empty() { &fdef.name } else { &item.name }));
            let clip_name = if !item.name.is_empty() {
                item.name.clone()
            } else if !fdef.name.is_empty() {
                fdef.name.clone()
            } else {
                path.file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| "Audio".to_string())
            };
            let content_hash = blake3::hash(path.to_string_lossy().as_bytes())
                .to_hex()
                .to_string();

            let meta = MediaMetadata {
                path,
                file_size: 0,
                sample_rate: sr,
                channels: fdef.channels.unwrap_or(2),
                duration_seconds: full_dur_sec,
                frame_rate: None,
                start_timecode: start_tc,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                source_fps_num: None,
                source_fps_den: None,
                source_fps_provenance: MetadataProvenance::Unknown,
                start_timecode_drop_frame: fdef.tc_drop_frame,
                is_interlaced: false,
                audio_stream_count: None,
                channel_layout: fdef.channel_layout.clone(),
                ..Default::default()
            };
            let cid: ClipId = project.add_clip(tid, clip_name, meta, content_hash);
            let c = &mut project.clips[cid.0 as usize];
            c.timeline_offset_seconds = offset_sec;
            c.original_timeline_offset_seconds = Some(offset_sec);
            c.source_in_seconds = source_in_sec;
            c.source_duration_seconds = source_dur_sec;
            c.original_clip_id = if item.id.is_empty() { None } else { Some(item.id.clone()) };
        }
    }

    Ok(project)
}

/// Export a synced `Project` into a DaVinci Resolve & Premiere Pro compatible Final Cut Pro 7 XML
/// (`<xmeml version="5">`) with one video layer per camera (`V1`, `V2`, ...) and dedicated stereo-safe
/// audio tracks for camera audio and external recorders.
pub fn export_xmeml(
    project: &Project,
    opts: &XmemlExportOptions,
) -> Result<String, InterchangeError> {
    let prepared = project.prepared_for_export(opts.unmatched_mode);
    let project = &prepared;

    let mut writer = Writer::new_with_indent(Cursor::new(Vec::new()), b' ', 2);
    writer.write_event(Event::Decl(BytesDecl::new("1.0", Some("UTF-8"), None)))?;
    writer.write_event(Event::DocType(BytesText::new("xmeml")))?;

    let mut root = BytesStart::new("xmeml");
    root.push_attribute(("version", "5"));
    writer.write_event(Event::Start(root))?;

    let tl_fps = project.timeline_fps;
    let (timebase, is_ntsc) = fps_to_xmeml_rate(tl_fps);
    let effective_df = opts.drop_frame && tl_fps.is_drop_frame_capable();
    let total_sec = project
        .clips
        .iter()
        .map(|c| c.timeline_end_seconds())
        .fold(0.0f64, f64::max)
        .max(1.0);
    let total_frames = RationalTime::snap_to_frame(total_sec, tl_fps)
        .to_frame_index_nearest(tl_fps)
        .max(1);
    let tc_start_frames =
        RationalTime::snap_to_frame(opts.start_timecode_seconds, tl_fps).to_frame_index_nearest(tl_fps);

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

    let mut seq = BytesStart::new("sequence");
    seq.push_attribute(("id", "sequence-1"));
    writer.write_event(Event::Start(seq))?;

    write_text_el(&mut writer, "name", &project.name)?;
    write_text_el(&mut writer, "duration", &total_frames.to_string())?;
    write_rate(&mut writer, timebase, is_ntsc)?;

    writer.write_event(Event::Start(BytesStart::new("timecode")))?;
    write_rate(&mut writer, timebase, is_ntsc)?;
    write_text_el(&mut writer, "frame", &tc_start_frames.to_string())?;
    write_text_el(
        &mut writer,
        "displayformat",
        if effective_df { "DF" } else { "NDF" },
    )?;
    writer.write_event(Event::End(BytesEnd::new("timecode")))?;

    // Assign stable file IDs per unique (path, content_hash)
    let mut file_ids: HashMap<(PathBuf, String), String> = HashMap::new();
    let mut defined_files: HashSet<String> = HashSet::new();
    let mut next_file_idx = 1usize;
    for clip in &project.clips {
        let key = (clip.media.path.clone(), clip.content_hash.clone());
        file_ids.entry(key).or_insert_with(|| {
            let id = format!("file-{next_file_idx}");
            next_file_idx += 1;
            id
        });
    }

    writer.write_event(Event::Start(BytesStart::new("media")))?;

    // Pre-group clips by TrackId once in O(n) to avoid O(tracks * clips) scans on large timelines.
    let mut clips_by_track: HashMap<sync_model::TrackId, Vec<usize>> = HashMap::new();
    for (idx, clip) in project.clips.iter().enumerate() {
        clips_by_track.entry(clip.track_id).or_default().push(idx);
    }

    // Partition camera and external audio tracks into non-overlapping lanes so synchronized
    // overlapping clips are NEVER silently moved or stacked illegally on a single XMEML track.
    let mut cam_lanes: Vec<(&sync_model::Track, Vec<usize>)> = Vec::new();
    for track in project.tracks.iter().filter(|t| t.kind == TrackKind::Camera) {
        let mut indices = clips_by_track.remove(&track.id).unwrap_or_default();
        for lane in partition_non_overlapping_indices(project, &mut indices, tl_fps) {
            cam_lanes.push((track, lane));
        }
    }

    let mut ext_audio_lanes: Vec<(&sync_model::Track, Vec<usize>)> = Vec::new();
    for track in project
        .tracks
        .iter()
        .filter(|t| t.kind == TrackKind::ExternalAudio)
    {
        let mut indices = clips_by_track.remove(&track.id).unwrap_or_default();
        for lane in partition_non_overlapping_indices(project, &mut indices, tl_fps) {
            ext_audio_lanes.push((track, lane));
        }
    }

    let mut clipitem_counter = 1usize;
    // Map clip_idx -> (video_clipitem_id, linked_audio_clipitem_id, track_index_1based, clip_index_1based)
    let mut linked_pairs: HashMap<usize, (String, String, usize, usize)> = HashMap::new();

    writer.write_event(Event::Start(BytesStart::new("video")))?;
    writer.write_event(Event::Start(BytesStart::new("format")))?;
    writer.write_event(Event::Start(BytesStart::new("samplecharacteristics")))?;
    write_rate(&mut writer, timebase, is_ntsc)?;
    write_text_el(&mut writer, "width", &opts.width.to_string())?;
    write_text_el(&mut writer, "height", &opts.height.to_string())?;
    if let Some(ref par) = project.timeline_metadata.pixel_aspect_ratio {
        if !par.is_empty() {
            write_text_el(&mut writer, "pixelaspectratio", par)?;
        }
    }
    if let Some(interlaced) = project.timeline_metadata.is_interlaced {
        write_text_el(
            &mut writer,
            "fielddominance",
            if interlaced { "upper" } else { "none" },
        )?;
    }
    writer.write_event(Event::End(BytesEnd::new("samplecharacteristics")))?;
    writer.write_event(Event::End(BytesEnd::new("format")))?;

    for (lane_idx, (_track, clip_indices)) in cam_lanes.iter().enumerate() {
        writer.write_event(Event::Start(BytesStart::new("track")))?;
        for (pos_idx, &clip_idx) in clip_indices.iter().enumerate() {
            let clip = &project.clips[clip_idx];
            let v_id = format!("clipitem-{clipitem_counter}");
            clipitem_counter += 1;
            let a_id = format!("clipitem-{clipitem_counter}");
            clipitem_counter += 1;
            let trk_1 = lane_idx + 1;
            let clip_1 = pos_idx + 1;
            linked_pairs.insert(clip_idx, (v_id.clone(), a_id.clone(), trk_1, clip_1));

            let (start_f, end_f, dur_f, in_f, out_f, full_dur_f) =
                compute_xmeml_boundaries(clip, tl_fps);
            let key = (clip.media.path.clone(), clip.content_hash.clone());
            let fid = &file_ids[&key];

            let mut ci = BytesStart::new("clipitem");
            ci.push_attribute(("id", v_id.as_str()));
            writer.write_event(Event::Start(ci))?;
            write_text_el(&mut writer, "name", &clip.name)?;
            write_text_el(&mut writer, "enabled", "TRUE")?;
            write_text_el(&mut writer, "duration", &full_dur_f.to_string())?;
            write_rate(&mut writer, timebase, is_ntsc)?;
            write_text_el(&mut writer, "start", &start_f.to_string())?;
            write_text_el(&mut writer, "end", &end_f.to_string())?;
            write_text_el(&mut writer, "in", &in_f.to_string())?;
            write_text_el(&mut writer, "out", &out_f.to_string())?;

            let _ = dur_f;
            write_xmeml_file_ref(
                &mut writer,
                fid,
                clip,
                true,
                timebase,
                is_ntsc,
                seq_audio_sr,
                &mut defined_files,
            )?;

            write_link(&mut writer, &v_id, "video", trk_1, clip_1)?;
            write_link(&mut writer, &a_id, "audio", trk_1, clip_1)?;

            writer.write_event(Event::End(BytesEnd::new("clipitem")))?;
        }

        write_text_el(&mut writer, "enabled", "TRUE")?;
        write_text_el(&mut writer, "locked", "FALSE")?;
        writer.write_event(Event::End(BytesEnd::new("track")))?;
    }
    writer.write_event(Event::End(BytesEnd::new("video")))?;

    // <audio> tracks: sequence bus preserves actual sample rate + camera scratch audio + ExternalAudio masters.
    writer.write_event(Event::Start(BytesStart::new("audio")))?;
    write_text_el(&mut writer, "numOutputChannels", "2")?;
    writer.write_event(Event::Start(BytesStart::new("format")))?;
    writer.write_event(Event::Start(BytesStart::new("samplecharacteristics")))?;
    write_text_el(&mut writer, "depth", "24")?;
    write_text_el(&mut writer, "samplerate", &seq_audio_sr.to_string())?;
    writer.write_event(Event::End(BytesEnd::new("samplecharacteristics")))?;
    writer.write_event(Event::End(BytesEnd::new("format")))?;
    writer.write_event(Event::Start(BytesStart::new("outputs")))?;
    writer.write_event(Event::Start(BytesStart::new("group")))?;
    write_text_el(&mut writer, "index", "1")?;
    write_text_el(&mut writer, "numchannels", "2")?;
    write_text_el(&mut writer, "downmix", "0")?;
    writer.write_event(Event::Start(BytesStart::new("channel")))?;
    write_text_el(&mut writer, "index", "1")?;
    writer.write_event(Event::End(BytesEnd::new("channel")))?;
    writer.write_event(Event::Start(BytesStart::new("channel")))?;
    write_text_el(&mut writer, "index", "2")?;
    writer.write_event(Event::End(BytesEnd::new("channel")))?;
    writer.write_event(Event::End(BytesEnd::new("group")))?;
    writer.write_event(Event::End(BytesEnd::new("outputs")))?;

    for (track, clip_indices) in &cam_lanes {
        let max_ch = clip_indices
            .iter()
            .map(|&idx| project.clips[idx].media.channels)
            .max()
            .unwrap_or(2);
        let mut tr = BytesStart::new("track");
        tr.push_attribute(("premiereTrackType", xmeml_track_type(max_ch)));
        writer.write_event(Event::Start(tr))?;

        for &clip_idx in clip_indices {
            let clip = &project.clips[clip_idx];
            let (v_id, a_id, trk_1, clip_1) = &linked_pairs[&clip_idx];
            let (start_f, end_f, _dur_f, in_f, out_f, full_dur_f) =
                compute_xmeml_boundaries(clip, tl_fps);
            let key = (clip.media.path.clone(), clip.content_hash.clone());
            let fid = &file_ids[&key];

            let mut ci = BytesStart::new("clipitem");
            ci.push_attribute(("id", a_id.as_str()));
            ci.push_attribute(("premiereChannelType", xmeml_channel_type(clip.media.channels)));
            writer.write_event(Event::Start(ci))?;
            write_text_el(&mut writer, "name", &clip.name)?;
            write_text_el(
                &mut writer,
                "enabled",
                if track.mute_scratch_audio_on_export {
                    "FALSE"
                } else {
                    "TRUE"
                },
            )?;
            write_text_el(&mut writer, "duration", &full_dur_f.to_string())?;
            write_rate(&mut writer, timebase, is_ntsc)?;
            write_text_el(&mut writer, "start", &start_f.to_string())?;
            write_text_el(&mut writer, "end", &end_f.to_string())?;
            write_text_el(&mut writer, "in", &in_f.to_string())?;
            write_text_el(&mut writer, "out", &out_f.to_string())?;
            write_xmeml_file_ref(
                &mut writer,
                fid,
                clip,
                true,
                timebase,
                is_ntsc,
                seq_audio_sr,
                &mut defined_files,
            )?;
            write_sourcetrack(&mut writer, "audio", 1)?;
            write_link(&mut writer, v_id, "video", *trk_1, *clip_1)?;
            write_link(&mut writer, a_id, "audio", *trk_1, *clip_1)?;
            writer.write_event(Event::End(BytesEnd::new("clipitem")))?;
        }

        write_text_el(
            &mut writer,
            "enabled",
            if track.mute_scratch_audio_on_export {
                "FALSE"
            } else {
                "TRUE"
            },
        )?;
        write_text_el(&mut writer, "locked", "FALSE")?;
        write_text_el(&mut writer, "outputchannelindex", "1")?;
        writer.write_event(Event::End(BytesEnd::new("track")))?;
    }

    for (_track, clip_indices) in &ext_audio_lanes {
        let max_ch = clip_indices
            .iter()
            .map(|&idx| project.clips[idx].media.channels)
            .max()
            .unwrap_or(2);
        let mut tr = BytesStart::new("track");
        tr.push_attribute(("premiereTrackType", xmeml_track_type(max_ch)));
        writer.write_event(Event::Start(tr))?;

        for &clip_idx in clip_indices {
            let clip = &project.clips[clip_idx];
            let a_id = format!("clipitem-{clipitem_counter}");
            clipitem_counter += 1;
            let (start_f, end_f, _dur_f, in_f, out_f, full_dur_f) =
                compute_xmeml_boundaries(clip, tl_fps);
            let key = (clip.media.path.clone(), clip.content_hash.clone());
            let fid = &file_ids[&key];

            let mut ci = BytesStart::new("clipitem");
            ci.push_attribute(("id", a_id.as_str()));
            ci.push_attribute(("premiereChannelType", xmeml_channel_type(clip.media.channels)));
            writer.write_event(Event::Start(ci))?;
            write_text_el(&mut writer, "name", &clip.name)?;
            write_text_el(&mut writer, "enabled", "TRUE")?;
            write_text_el(&mut writer, "duration", &full_dur_f.to_string())?;
            write_rate(&mut writer, timebase, is_ntsc)?;
            write_text_el(&mut writer, "start", &start_f.to_string())?;
            write_text_el(&mut writer, "end", &end_f.to_string())?;
            write_text_el(&mut writer, "in", &in_f.to_string())?;
            write_text_el(&mut writer, "out", &out_f.to_string())?;
            write_xmeml_file_ref(
                &mut writer,
                fid,
                clip,
                false,
                timebase,
                is_ntsc,
                seq_audio_sr,
                &mut defined_files,
            )?;
            write_sourcetrack(&mut writer, "audio", 1)?;
            writer.write_event(Event::End(BytesEnd::new("clipitem")))?;
        }

        write_text_el(&mut writer, "enabled", "TRUE")?;
        write_text_el(&mut writer, "locked", "FALSE")?;
        write_text_el(&mut writer, "outputchannelindex", "1")?;
        writer.write_event(Event::End(BytesEnd::new("track")))?;
    }
    writer.write_event(Event::End(BytesEnd::new("audio")))?;
    writer.write_event(Event::End(BytesEnd::new("media")))?;

    if opts.include_markers {
        for island in &project.islands {
            let frame =
                RationalTime::snap_to_frame(island.start_seconds, tl_fps).to_frame_index_nearest(tl_fps);
            write_marker(&mut writer, &island.name, "Sync Group", frame)?;
        }
        for clip in &project.clips {
            if let Some(dw) = clip.drift_warning {
                let frame = RationalTime::snap_to_frame(clip.timeline_offset_seconds, tl_fps)
                    .to_frame_index_nearest(tl_fps);
                let comment = format!(
                    "DRIFT: {} ({:+.1} ppm / ~{:.2}f)",
                    clip.name, dw.ppm, dw.estimated_slip_frames
                );
                write_marker(&mut writer, "Clock Drift", &comment, frame)?;
            }
        }
    }

    writer.write_event(Event::End(BytesEnd::new("sequence")))?;
    writer.write_event(Event::End(BytesEnd::new("xmeml")))?;

    let bytes = writer.into_inner().into_inner();
    Ok(String::from_utf8(bytes)?)
}

fn compute_xmeml_boundaries(clip: &sync_model::Clip, tl_fps: FrameRate) -> (i64, i64, i64, i64, i64, i64) {
    let start_f = RationalTime::snap_to_frame(clip.timeline_offset_seconds.max(0.0), tl_fps)
        .to_frame_index_nearest(tl_fps);
    let end_f = RationalTime::snap_to_frame(clip.timeline_end_seconds().max(0.0), tl_fps)
        .to_frame_index_nearest(tl_fps)
        .max(start_f + 1);
    let dur_f = end_f - start_f;
    let in_f = RationalTime::snap_to_frame(clip.source_in_seconds.max(0.0), tl_fps)
        .to_frame_index_nearest(tl_fps);
    let out_f = in_f + dur_f;
    let full_dur_f = RationalTime::snap_to_frame(clip.media.duration_seconds.max(0.0), tl_fps)
        .to_frame_index_nearest(tl_fps)
        .max(out_f);
    (start_f, end_f, dur_f, in_f, out_f, full_dur_f)
}

fn partition_non_overlapping_indices(
    project: &Project,
    indices: &mut [usize],
    tl_fps: FrameRate,
) -> Vec<Vec<usize>> {
    if indices.is_empty() {
        return vec![Vec::new()];
    }
    indices.sort_by(|&a, &b| {
        project.clips[a]
            .timeline_offset_seconds
            .total_cmp(&project.clips[b].timeline_offset_seconds)
            .then_with(|| a.cmp(&b))
    });
    let mut lanes: Vec<(i64 /*last_end_f*/, Vec<usize>)> = Vec::new();
    for &idx in indices.iter() {
        let clip = &project.clips[idx];
        let (start_f, end_f, _, _, _, _) = compute_xmeml_boundaries(clip, tl_fps);
        if let Some(lane) = lanes.iter_mut().find(|(last_end, _)| start_f >= *last_end) {
            lane.0 = end_f;
            lane.1.push(idx);
        } else {
            lanes.push((end_f, vec![idx]));
        }
    }
    lanes.into_iter().map(|(_, v)| v).collect()
}

fn xmeml_track_type(channels: u16) -> &'static str {
    match channels {
        0 | 1 => "Mono",
        2 => "Stereo",
        _ => "Multichannel",
    }
}

fn xmeml_channel_type(channels: u16) -> &'static str {
    match channels {
        0 | 1 => "mono",
        2 => "stereo",
        _ => "multichannel",
    }
}

fn xmeml_audio_layout(channels: u16, explicit: Option<&str>) -> &'static str {
    if let Some(ex) = explicit {
        if ex == "mono" || ex == "stereo" || ex == "discrete" {
            return match ex {
                "mono" => "mono",
                "stereo" => "stereo",
                _ => "discrete",
            };
        }
    }
    match channels {
        0 | 1 => "mono",
        2 => "stereo",
        _ => "discrete",
    }
}

fn write_text_el(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    tag: &str,
    val: &str,
) -> Result<(), InterchangeError> {
    writer.write_event(Event::Start(BytesStart::new(tag)))?;
    writer.write_event(Event::Text(BytesText::new(val)))?;
    writer.write_event(Event::End(BytesEnd::new(tag)))?;
    Ok(())
}

fn write_rate(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    timebase: u32,
    is_ntsc: bool,
) -> Result<(), InterchangeError> {
    writer.write_event(Event::Start(BytesStart::new("rate")))?;
    write_text_el(writer, "timebase", &timebase.to_string())?;
    write_text_el(writer, "ntsc", if is_ntsc { "TRUE" } else { "FALSE" })?;
    writer.write_event(Event::End(BytesEnd::new("rate")))?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn write_xmeml_file_ref(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    fid: &str,
    clip: &sync_model::Clip,
    has_video: bool,
    seq_timebase: u32,
    seq_is_ntsc: bool,
    seq_audio_sr: u32,
    defined_files: &mut HashSet<String>,
) -> Result<(), InterchangeError> {
    let mut f = BytesStart::new("file");
    f.push_attribute(("id", fid));
    if defined_files.contains(fid) {
        writer.write_event(Event::Empty(f))?;
        return Ok(());
    }
    defined_files.insert(fid.to_string());

    let file_fps = clip
        .media
        .frame_rate
        .unwrap_or_else(|| xmeml_rate_to_fps(seq_timebase, seq_is_ntsc));
    let (file_tb, file_ntsc) = fps_to_xmeml_rate(file_fps);
    let file_dur_frames = RationalTime::snap_to_frame(clip.media.duration_seconds.max(0.0), file_fps)
        .to_frame_index_nearest(file_fps)
        .max(1);

    writer.write_event(Event::Start(f))?;
    write_text_el(writer, "name", &clip.name)?;
    let uri = path_to_file_uri(&clip.media.path);
    write_text_el(writer, "pathurl", &uri)?;
    write_rate(writer, file_tb, file_ntsc)?;
    write_text_el(writer, "duration", &file_dur_frames.to_string())?;
    if let Some(tc) = clip.media.start_timecode {
        let tc_frames = tc.to_frame_index_nearest(file_fps).max(0);
        let tc_df = clip.media.start_timecode_drop_frame.unwrap_or(false)
            && file_fps.is_drop_frame_capable();
        writer.write_event(Event::Start(BytesStart::new("timecode")))?;
        write_rate(writer, file_tb, file_ntsc)?;
        write_text_el(writer, "frame", &tc_frames.to_string())?;
        write_text_el(writer, "displayformat", if tc_df { "DF" } else { "NDF" })?;
        writer.write_event(Event::End(BytesEnd::new("timecode")))?;
    }

    writer.write_event(Event::Start(BytesStart::new("media")))?;
    if has_video {
        writer.write_event(Event::Start(BytesStart::new("video")))?;
        write_text_el(writer, "duration", &file_dur_frames.to_string())?;
        if clip.media.is_interlaced {
            writer.write_event(Event::Start(BytesStart::new("samplecharacteristics")))?;
            write_text_el(writer, "fielddominance", "upper")?;
            writer.write_event(Event::End(BytesEnd::new("samplecharacteristics")))?;
        }
        writer.write_event(Event::End(BytesEnd::new("video")))?;
    }
    let ch_count = clip.media.channels.max(1);
    let sr = if clip.media.sample_rate > 0 {
        clip.media.sample_rate
    } else {
        seq_audio_sr
    };
    writer.write_event(Event::Start(BytesStart::new("audio")))?;
    writer.write_event(Event::Start(BytesStart::new("samplecharacteristics")))?;
    write_text_el(writer, "samplerate", &sr.to_string())?;
    writer.write_event(Event::End(BytesEnd::new("samplecharacteristics")))?;
    write_text_el(writer, "channelcount", &ch_count.to_string())?;
    write_text_el(
        writer,
        "layout",
        xmeml_audio_layout(ch_count, clip.media.channel_layout.as_deref()),
    )?;
    writer.write_event(Event::End(BytesEnd::new("audio")))?;
    writer.write_event(Event::End(BytesEnd::new("media")))?;

    writer.write_event(Event::End(BytesEnd::new("file")))?;
    Ok(())
}

fn write_sourcetrack(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    media_type: &str,
    track_index: usize,
) -> Result<(), InterchangeError> {
    writer.write_event(Event::Start(BytesStart::new("sourcetrack")))?;
    write_text_el(writer, "mediatype", media_type)?;
    write_text_el(writer, "trackindex", &track_index.to_string())?;
    writer.write_event(Event::End(BytesEnd::new("sourcetrack")))?;
    Ok(())
}

fn write_link(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    clip_ref: &str,
    media_type: &str,
    track_index: usize,
    clip_index: usize,
) -> Result<(), InterchangeError> {
    writer.write_event(Event::Start(BytesStart::new("link")))?;
    write_text_el(writer, "linkclipref", clip_ref)?;
    write_text_el(writer, "mediatype", media_type)?;
    write_text_el(writer, "trackindex", &track_index.to_string())?;
    write_text_el(writer, "clipindex", &clip_index.to_string())?;
    writer.write_event(Event::End(BytesEnd::new("link")))?;
    Ok(())
}

fn write_marker(
    writer: &mut Writer<Cursor<Vec<u8>>>,
    name: &str,
    comment: &str,
    frame: i64,
) -> Result<(), InterchangeError> {
    writer.write_event(Event::Start(BytesStart::new("marker")))?;
    write_text_el(writer, "name", name)?;
    write_text_el(writer, "comment", comment)?;
    write_text_el(writer, "in", &frame.to_string())?;
    write_text_el(writer, "out", "-1")?;
    writer.write_event(Event::End(BytesEnd::new("marker")))?;
    Ok(())
}

fn fps_to_xmeml_rate(fps: FrameRate) -> (u32, bool) {
    (fps.nominal_int(), fps.is_ntsc())
}

fn xmeml_rate_to_fps(timebase: u32, ntsc: bool) -> FrameRate {
    match (timebase, ntsc) {
        (24, true) => FrameRate::Fps23_976,
        (24, false) => FrameRate::Fps24,
        (25, _) => FrameRate::Fps25,
        (30, true) => FrameRate::Fps29_97,
        (30, false) => FrameRate::Fps30,
        (48, true) => FrameRate::Fps47_952,
        (48, false) => FrameRate::Fps48,
        (50, _) => FrameRate::Fps50,
        (60, true) => FrameRate::Fps59_94,
        (60, false) => FrameRate::Fps60,
        (100, _) => FrameRate::Fps100,
        (120, true) => FrameRate::Fps119_88,
        (120, false) => FrameRate::Fps120,
        _ => FrameRate::from_approx_fps(timebase as f64).unwrap_or(FrameRate::Fps23_976),
    }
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_resolve_fcp7_xmeml_and_dedups_linked_and_stereo_audio() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE xmeml>
<xmeml version="5">
  <sequence>
    <name>Wedding Ceremony</name>
    <rate><timebase>24</timebase><ntsc>TRUE</ntsc></rate>
    <media>
      <video>
        <track>
          <clipitem id="clipitem-1">
            <name>A001.MOV</name>
            <start>0</start>
            <end>240</end>
            <rate><timebase>24</timebase><ntsc>TRUE</ntsc></rate>
            <file id="file-1">
              <name>A001.MOV</name>
              <pathurl>file://localhost/Volumes/SSD/Cam%20A/A001.MOV</pathurl>
              <duration>240</duration>
              <media><video/><audio><samplecharacteristics><samplerate>48000</samplerate></samplecharacteristics><channelcount>2</channelcount></audio></media>
            </file>
            <link><linkclipref>clipitem-1</linkclipref><mediatype>video</mediatype></link>
            <link><linkclipref>clipitem-2</linkclipref><mediatype>audio</mediatype></link>
          </clipitem>
        </track>
        <track>
          <clipitem id="clipitem-3">
            <name>B001.MOV</name>
            <start>48</start>
            <end>288</end>
            <rate><timebase>24</timebase><ntsc>TRUE</ntsc></rate>
            <file id="file-2">
              <name>B001.MOV</name>
              <pathurl>file://localhost/Volumes/SSD/Cam%20B/B001.MOV</pathurl>
              <duration>240</duration>
              <media><video/><audio><samplecharacteristics><samplerate>48000</samplerate></samplecharacteristics><channelcount>2</channelcount></audio></media>
            </file>
          </clipitem>
        </track>
      </video>
      <audio>
        <track>
          <!-- Linked scratch audio for Cam A: must NOT duplicate as ExternalAudio -->
          <clipitem id="clipitem-2">
            <name>A001.MOV</name>
            <start>0</start>
            <end>240</end>
            <file id="file-1"/>
          </clipitem>
        </track>
        <track>
          <!-- Zoom F3 stereo L channel -->
          <clipitem id="clipitem-10">
            <name>ZOOM001.WAV</name>
            <start>0</start>
            <end>480</end>
            <file id="file-3">
              <name>ZOOM001.WAV</name>
              <pathurl>file://localhost/Volumes/SSD/Zoom/ZOOM001.WAV</pathurl>
              <duration>480</duration>
              <media><audio><samplecharacteristics><samplerate>48000</samplerate></samplecharacteristics><channelcount>2</channelcount></audio></media>
            </file>
            <sourcetrack><mediatype>audio</mediatype><trackindex>1</trackindex></sourcetrack>
          </clipitem>
        </track>
        <track>
          <!-- Zoom F3 stereo R channel (same file & range -> deduplicated) -->
          <clipitem id="clipitem-11">
            <name>ZOOM001.WAV</name>
            <start>0</start>
            <end>480</end>
            <file id="file-3"/>
            <sourcetrack><mediatype>audio</mediatype><trackindex>2</trackindex></sourcetrack>
          </clipitem>
        </track>
      </audio>
    </media>
  </sequence>
</xmeml>"#;

        let project = parse_xmeml(xml).unwrap();
        assert_eq!(project.name, "Wedding Ceremony");
        assert_eq!(project.timeline_fps, FrameRate::Fps23_976);
        // 2 cameras + 1 standalone Zoom audio track (linked A001 audio & stereo R channel deduplicated)
        assert_eq!(project.tracks.len(), 3);
        assert_eq!(project.tracks[0].kind, TrackKind::Camera);
        assert_eq!(project.tracks[1].kind, TrackKind::Camera);
        assert_eq!(project.tracks[2].kind, TrackKind::ExternalAudio);
        assert_eq!(project.clips.len(), 3);
        assert_eq!(
            project.clips[0].media.path,
            PathBuf::from("/Volumes/SSD/Cam A/A001.MOV")
        );
        assert_eq!(
            project.clips[2].media.path,
            PathBuf::from("/Volumes/SSD/Zoom/ZOOM001.WAV")
        );

        // Roundtrip export back to FCP7 XMEML and parse again
        let exported = export_xmeml(&project, &XmemlExportOptions::default()).unwrap();
        let reparsed = parse_xmeml(&exported).unwrap();
        assert_eq!(reparsed.tracks.len(), 3);
        assert_eq!(reparsed.clips.len(), 3);
    }
}
