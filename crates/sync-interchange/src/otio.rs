use crate::fcpxml::InterchangeError;
use crate::uri::path_to_file_uri;
use serde_json::{json, Value};
use sync_model::{Clip, FrameRate, Project, SyncStatus, TrackKind, UnmatchedExportMode};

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

/// Export a synced `Project` to OpenTimelineIO JSON (`.otio`, `Timeline.1` / `Clip.2`).
pub fn export_otio(project: &Project, opts: &OtioExportOptions) -> Result<String, InterchangeError> {
    let prepared = project.prepared_for_export(opts.unmatched_mode);
    let project = &prepared;

    let tl_rate = fps_exact_rate(project.timeline_fps);
    let nominal_tb = fps_nominal_timebase(project.timeline_fps);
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

    // Assign deterministic Resolve_OTIO Link Group IDs for each camera clip (linking V and A)
    let mut link_group_ids: std::collections::HashMap<u32, u32> = std::collections::HashMap::new();
    let mut next_link_id = 1u32;
    for clip in &project.clips {
        let is_cam = camera_tracks.iter().any(|t| t.id == clip.track_id);
        if is_cam {
            link_group_ids.insert(clip.id.0, next_link_id);
            next_link_id += 1;
        }
    }

    let mut stack_children: Vec<Value> = Vec::new();

    // 1. Video Tracks (V1..Vn)
    for track in &camera_tracks {
        let mut clips: Vec<&Clip> = project
            .clips
            .iter()
            .filter(|c| c.track_id == track.id)
            .collect();
        clips.sort_by(|a, b| {
            a.timeline_offset_seconds
                .total_cmp(&b.timeline_offset_seconds)
        });

        let children = build_track_items(
            &clips,
            project.timeline_fps,
            tl_rate,
            true,
            false,
            opts.include_markers,
            &link_group_ids,
        );

        stack_children.push(json!({
            "OTIO_SCHEMA": "Track.1",
            "metadata": {},
            "name": track.name,
            "source_range": null,
            "effects": [],
            "markers": [],
            "enabled": true,
            "children": children,
            "kind": "Video"
        }));
    }

    // 2. Camera Scratch Audio Tracks (A1..An, linked to V1..Vn via Link Group ID)
    for track in &camera_tracks {
        let mut clips: Vec<&Clip> = project
            .clips
            .iter()
            .filter(|c| c.track_id == track.id && c.media.channels > 0)
            .collect();
        if clips.is_empty() {
            continue;
        }
        clips.sort_by(|a, b| {
            a.timeline_offset_seconds
                .total_cmp(&b.timeline_offset_seconds)
        });

        let muted = track.mute_scratch_audio_on_export;
        let children = build_track_items(
            &clips,
            project.timeline_fps,
            tl_rate,
            false,
            muted,
            false,
            &link_group_ids,
        );

        stack_children.push(json!({
            "OTIO_SCHEMA": "Track.1",
            "metadata": {},
            "name": format!("{} Audio", track.name),
            "source_range": null,
            "effects": [],
            "markers": [],
            "enabled": !muted,
            "children": children,
            "kind": "Audio"
        }));
    }

    // 3. External Audio Master Tracks (Zoom / Sound Devices / Tascam / Tentacle)
    for track in &audio_tracks {
        let mut clips: Vec<&Clip> = project
            .clips
            .iter()
            .filter(|c| c.track_id == track.id)
            .collect();
        clips.sort_by(|a, b| {
            a.timeline_offset_seconds
                .total_cmp(&b.timeline_offset_seconds)
        });

        let children = build_track_items(
            &clips,
            project.timeline_fps,
            tl_rate,
            false,
            false,
            opts.include_markers,
            &link_group_ids,
        );

        stack_children.push(json!({
            "OTIO_SCHEMA": "Track.1",
            "metadata": {},
            "name": track.name,
            "source_range": null,
            "effects": [],
            "markers": [],
            "enabled": true,
            "children": children,
            "kind": "Audio"
        }));
    }

    // Timeline-level Sync Island markers
    let mut stack_markers: Vec<Value> = Vec::new();
    if opts.include_markers {
        for island in &project.islands {
            let start_f = (island.start_seconds * tl_rate).round().max(0.0);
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

    let doc = json!({
        "OTIO_SCHEMA": "Timeline.1",
        "metadata": {
            "ResolveSync": {
                "version": "0.6.0"
            }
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
        let start_frame = (clip.timeline_offset_seconds * tl_rate).round().max(0.0) as i64;
        let dur_frames = (clip.media.duration_seconds * tl_rate).round().max(1.0) as i64;

        // Prevent negative gaps if two clips slightly overlap on the same track
        let effective_start = start_frame.max(cursor_frames);
        let gap_frames = effective_start - cursor_frames;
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

        // Source media native rate & exact embedded SMPTE start timecode (never overwritten by Audio LTC!)
        let (src_rate, src_start_units, src_dur_units) = if is_video || clip.media.frame_rate.is_some()
        {
            let clip_fps = clip.media.frame_rate.unwrap_or(timeline_fps);
            let r = fps_exact_rate(clip_fps);
            let start_u = clip
                .media
                .start_timecode
                .map(|tc| (tc.to_seconds() * r).round().max(0.0))
                .unwrap_or(0.0);
            let dur_u = (clip.media.duration_seconds * r).round().max(1.0);
            (r, start_u, dur_u)
        } else {
            // External audio: sample-accurate rate (48000 / 96000 Hz)
            let sr = clip.media.sample_rate.max(48_000) as f64;
            let start_u = clip
                .media
                .start_timecode
                .map(|tc| (tc.to_seconds() * sr).round().max(0.0))
                .unwrap_or(0.0);
            let dur_u = (clip.media.duration_seconds * sr).round().max(1.0);
            (sr, start_u, dur_u)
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
                        "start_time": rational_time(src_start_units, src_rate),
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
                        "start_time": rational_time(src_start_units, src_rate),
                        "duration": rational_time(1.0, src_rate)
                    },
                    "color": "YELLOW",
                    "comment": "Placed chronologically after synced takes"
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
        let available_range = json!({
            "OTIO_SCHEMA": "TimeRange.1",
            "start_time": rational_time(src_start_units, src_rate),
            "duration": rational_time(src_dur_units, src_rate)
        });

        items.push(json!({
            "OTIO_SCHEMA": "Clip.2",
            "metadata": Value::Object(clip_meta),
            "name": clip.name,
            "source_range": available_range,
            "effects": [],
            "markers": clip_markers,
            "enabled": !muted,
            "media_references": {
                "DEFAULT_MEDIA": {
                    "OTIO_SCHEMA": "ExternalReference.1",
                    "metadata": {},
                    "name": clip.name,
                    "available_range": {
                        "OTIO_SCHEMA": "TimeRange.1",
                        "start_time": rational_time(src_start_units, src_rate),
                        "duration": rational_time(src_dur_units, src_rate)
                    },
                    "target_url": target_url
                }
            },
            "active_media_reference_key": "DEFAULT_MEDIA"
        }));

        cursor_frames = effective_start + dur_frames;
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
    match fps {
        FrameRate::Fps23_976 | FrameRate::Fps24 => 24.0,
        FrameRate::Fps25 => 25.0,
        FrameRate::Fps29_97 | FrameRate::Fps30 => 30.0,
        FrameRate::Fps50 => 50.0,
        FrameRate::Fps59_94 | FrameRate::Fps60 => 60.0,
    }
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
}
