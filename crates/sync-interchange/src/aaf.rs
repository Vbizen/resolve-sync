use crate::fcpxml::InterchangeError;
use crate::uri::path_to_file_uri;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;
use sync_model::{FrameRate, Project, TrackId, TrackKind, UnmatchedExportMode};

/// Rational edit rate as represented in AAF (`aafRational_t`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AafEditRate {
    pub numerator: i32,
    pub denominator: i32,
}

impl AafEditRate {
    pub fn from_frame_rate(fps: FrameRate) -> Self {
        let fd = fps.frame_duration();
        Self {
            numerator: fd.den as i32,
            denominator: fd.num as i32,
        }
    }

    pub fn from_sample_rate(sample_rate: u32) -> Self {
        Self {
            numerator: sample_rate as i32,
            denominator: 1,
        }
    }

    pub fn units_per_second(self) -> f64 {
        self.numerator as f64 / self.denominator as f64
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum AafSegment {
    Filler {
        length_units: i64,
    },
    Clip {
        length_units: i64,
        source_start_units: i64,
        clip_name: String,
        media_uri: String,
        /// 64-character hex string encoding a 32-byte SMPTE ST 330M Basic UMID.
        umid_hex: String,
        sample_rate: u32,
        channels: u16,
        muted: bool,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AafTrackPlan {
    pub slot_id: u32,
    pub name: String,
    pub is_video: bool,
    pub edit_rate: AafEditRate,
    pub segments: Vec<AafSegment>,
}

/// Complete, verified linked-media AAF composition graph ready to pass directly
/// into `native/aaf-shim` (`rsaaf_export_linked_aaf`) or serialize as `.aaf.json` for diagnostics.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AafExportPlan {
    pub timeline_name: String,
    pub edit_rate: AafEditRate,
    pub start_tc_frames: i64,
    pub drop_frame: bool,
    pub tracks: Vec<AafTrackPlan>,
}

#[derive(Debug, Clone)]
pub struct AafExportOptions {
    pub start_timecode_seconds: f64,
    pub drop_frame: bool,
    /// When true, also include picture tracks alongside audio tracks in the AAF.
    pub include_video_tracks: bool,
    pub unmatched_mode: UnmatchedExportMode,
}

impl Default for AafExportOptions {
    fn default() -> Self {
        Self {
            start_timecode_seconds: 3600.0,
            drop_frame: false,
            include_video_tracks: true,
            unmatched_mode: UnmatchedExportMode::KeepOnTrack,
        }
    }
}

/// Build a deterministic, gap-free AAF track/sequence plan (alternating `Filler` and `Clip`
/// segments with deterministic SMPTE Basic UMIDs and RFC 8089 `file://` NetworkLocators).
pub fn build_aaf_export_plan(project: &Project, opts: &AafExportOptions) -> AafExportPlan {
    let prepared = project.prepared_for_export(opts.unmatched_mode);
    let project = &prepared;
    let seq_rate = AafEditRate::from_frame_rate(project.timeline_fps);
    let start_tc_frames = (opts.start_timecode_seconds * seq_rate.units_per_second()).round() as i64;

    let mut clips_by_track: HashMap<TrackId, Vec<usize>> = HashMap::new();
    for (idx, clip) in project.clips.iter().enumerate() {
        clips_by_track.entry(clip.track_id).or_default().push(idx);
    }

    let mut tracks_out = Vec::new();
    let mut next_slot_id = 1u32;

    // 1. Video tracks (if enabled)
    if opts.include_video_tracks {
        for track in &project.tracks {
            if track.kind != TrackKind::Camera {
                continue;
            }
            let Some(indices) = clips_by_track.get(&track.id) else {
                continue;
            };
            let segments = build_track_segments(project, indices, seq_rate, false);
            if !segments.is_empty() {
                tracks_out.push(AafTrackPlan {
                    slot_id: next_slot_id,
                    name: format!("V - {}", track.name),
                    is_video: true,
                    edit_rate: seq_rate,
                    segments,
                });
                next_slot_id += 1;
            }
        }
    }

    // 2. Audio tracks (camera scratch audio + external audio recorders)
    for track in &project.tracks {
        let Some(indices) = clips_by_track.get(&track.id) else {
            continue;
        };
        let audio_rate = AafEditRate::from_sample_rate(48_000);
        let segments =
            build_track_segments(project, indices, audio_rate, track.mute_scratch_audio_on_export);
        if !segments.is_empty() {
            tracks_out.push(AafTrackPlan {
                slot_id: next_slot_id,
                name: format!("A - {}", track.name),
                is_video: false,
                edit_rate: audio_rate,
                segments,
            });
            next_slot_id += 1;
        }
    }

    AafExportPlan {
        timeline_name: project.name.clone(),
        edit_rate: seq_rate,
        start_tc_frames,
        drop_frame: opts.drop_frame,
        tracks: tracks_out,
    }
}

impl AafExportPlan {
    /// Save the structured AAF composition plan as JSON for diagnostics, golden tests,
    /// or passing to an out-of-process AMWA AAF SDK exporter.
    pub fn write_plan_json(&self, path: &Path) -> Result<(), InterchangeError> {
        let json = serde_json::to_string_pretty(self)
            .map_err(|e| InterchangeError::Aaf(e.to_string()))?;
        std::fs::write(path, json)?;
        Ok(())
    }
}

fn build_track_segments(
    project: &Project,
    clip_indices: &[usize],
    edit_rate: AafEditRate,
    muted: bool,
) -> Vec<AafSegment> {
    let mut sorted = clip_indices.to_vec();
    sorted.sort_by(|&a, &b| {
        project.clips[a]
            .timeline_offset_seconds
            .total_cmp(&project.clips[b].timeline_offset_seconds)
    });

    let ups = edit_rate.units_per_second();
    let mut cursor_units = 0i64;
    let mut segments = Vec::new();

    for idx in sorted {
        let clip = &project.clips[idx];
        let start_units = (clip.timeline_offset_seconds * ups).round() as i64;
        let len_units = (clip.media.duration_seconds * ups).round().max(1.0) as i64;

        let effective_start = start_units.max(cursor_units);
        if effective_start > cursor_units {
            segments.push(AafSegment::Filler {
                length_units: effective_start - cursor_units,
            });
        }

        let src_start_units = clip
            .media
            .start_timecode
            .map(|rt| (rt.to_seconds() * ups).round() as i64)
            .unwrap_or(0);

        segments.push(AafSegment::Clip {
            length_units: len_units,
            source_start_units: src_start_units,
            clip_name: clip.name.clone(),
            media_uri: path_to_file_uri(&clip.media.path),
            umid_hex: smpte_basic_umid_hex(&clip.content_hash, &clip.media.path),
            sample_rate: clip.media.sample_rate.max(48_000),
            channels: clip.media.channels.max(1),
            muted,
        });
        cursor_units = effective_start + len_units;
    }

    segments
}

/// Generate a deterministic 32-byte SMPTE ST 330M Basic UMID (64 uppercase hex chars).
/// Standard 12-byte SMPTE UMID universal label prefix + 4-byte length/instance + 16-byte material hash.
pub fn smpte_basic_umid_hex(content_hash: &str, path: &Path) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(content_hash.as_bytes());
    hasher.update(b"|");
    hasher.update(path.to_string_lossy().as_bytes());
    let digest = hasher.finalize();

    // SMPTE 330M Basic UMID prefix (16 bytes) + 16-byte BLAKE3 material number
    let mut umid = [0u8; 32];
    umid[0..16].copy_from_slice(&[
        0x06, 0x0A, 0x2B, 0x34, 0x01, 0x01, 0x01, 0x05, 0x01, 0x01, 0x0D, 0x43, 0x13, 0x00, 0x00,
        0x00,
    ]);
    umid[16..32].copy_from_slice(&digest.as_bytes()[0..16]);

    let mut hex = String::with_capacity(64);
    for b in umid {
        hex.push_str(&format!("{b:02X}"));
    }
    hex
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use sync_model::MediaMetadata;

    #[test]
    fn builds_contiguous_filler_and_clip_aaf_plan_with_valid_smpte_umids() {
        let mut p = Project::new("Wedding AAF", FrameRate::Fps23_976);
        let cam_a = p.add_track("Cam A", TrackKind::Camera);
        let rec = p.add_track("Zoom", TrackKind::ExternalAudio);
        p.tracks[cam_a.0 as usize].mute_scratch_audio_on_export = true;

        let c0 = p.add_clip(
            cam_a,
            "C0001.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/CardA/C0001.MP4"),
                file_size: 1000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 10.0,
                frame_rate: Some(FrameRate::Fps23_976),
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
                path: PathBuf::from("/Volumes/Zoom/Zoom.wav"),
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
        p.clips[c0.0 as usize].timeline_offset_seconds = 5.0;
        p.clips[c1.0 as usize].timeline_offset_seconds = 0.0;

        let plan = build_aaf_export_plan(&p, &AafExportOptions::default());
        assert_eq!(plan.edit_rate, AafEditRate { numerator: 24_000, denominator: 1001 });
        // 1 video track + 2 audio tracks (Cam A scratch + Zoom)
        assert_eq!(plan.tracks.len(), 3);
        assert!(plan.tracks[0].is_video);
        assert_eq!(plan.tracks[0].segments.len(), 2); // 5s Filler + 10s Clip
        assert!(matches!(plan.tracks[0].segments[0], AafSegment::Filler { .. }));

        // Verify SMPTE Basic UMID formatting (64 hex chars starting with SMPTE label)
        if let AafSegment::Clip { umid_hex, muted, .. } = &plan.tracks[1].segments[1] {
            assert_eq!(umid_hex.len(), 64);
            assert!(umid_hex.starts_with("060A2B3401010105"));
            assert!(*muted);
        } else {
            panic!("expected Clip segment");
        }
    }
}
