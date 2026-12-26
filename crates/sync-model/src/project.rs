use crate::time::{FrameRate, RationalTime};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use thiserror::Error;

pub const PROJECT_SCHEMA_VERSION: u32 = 1;

#[derive(Debug, Error)]
pub enum ModelError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON serialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("Unsupported project schema version {found} (supported: {supported})")]
    UnsupportedSchemaVersion { found: u32, supported: u32 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct TrackId(pub u32);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct ClipId(pub u32);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct IslandId(pub u32);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TrackKind {
    Camera,
    ExternalAudio,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Track {
    pub id: TrackId,
    pub name: String,
    pub kind: TrackKind,
    /// When true, camera scratch audio is exported muted/disabled in Resolve.
    pub mute_scratch_audio_on_export: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MediaMetadata {
    pub path: PathBuf,
    pub file_size: u64,
    pub sample_rate: u32,
    pub channels: u16,
    pub duration_seconds: f64,
    pub frame_rate: Option<FrameRate>,
    pub start_timecode: Option<RationalTime>,
    pub creation_timestamp_unix: Option<i64>,
    /// Non-destructive SMPTE 12M Audio LTC timecode decoded from an audio channel
    /// (e.g. RØDE Wireless PRO / Tentacle / Deity on L-channel). Kept separate from
    /// `start_timecode` so original camera conform timecode is never overwritten.
    #[serde(default)]
    pub audio_ltc_seconds: Option<f64>,
    /// True if variable frame rate (VFR) was detected (e.g. iPhone / screen recording / DJI).
    #[serde(default)]
    pub is_vfr: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SyncConfidence {
    High,
    Medium,
    Low,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub enum SyncStatus {
    Pending,
    Synced {
        confidence: SyncConfidence,
        z_score: f32,
    },
    Locked,
    Unmatched,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct DriftWarning {
    /// Measured relative clock drift in parts per million.
    pub ppm: f64,
    /// Estimated accumulated slip over the clip duration in milliseconds.
    pub estimated_slip_ms: f64,
    /// Estimated accumulated slip in timeline frames.
    pub estimated_slip_frames: f64,
    /// Reference clip against which drift was measured.
    pub reference_clip_id: ClipId,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Clip {
    pub id: ClipId,
    pub track_id: TrackId,
    pub name: String,
    pub media: MediaMetadata,
    /// Content hash hex digest used to key disk caches.
    pub content_hash: String,
    /// Placed timeline start offset in seconds.
    pub timeline_offset_seconds: f64,
    pub island_id: Option<IslandId>,
    pub status: SyncStatus,
    /// When locked, re-sync treats this clip's timeline offset as a fixed anchor.
    pub locked: bool,
    pub drift_warning: Option<DriftWarning>,
}

impl Clip {
    pub fn timeline_end_seconds(&self) -> f64 {
        self.timeline_offset_seconds + self.media.duration_seconds
    }

    pub fn export_start_time(&self, timeline_fps: FrameRate, is_video_track: bool) -> RationalTime {
        if is_video_track {
            RationalTime::snap_to_frame(self.timeline_offset_seconds, timeline_fps)
        } else {
            RationalTime::from_seconds_quantized(
                self.timeline_offset_seconds,
                self.media.sample_rate.max(48_000) as i64,
            )
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncIsland {
    pub id: IslandId,
    pub name: String,
    pub clip_ids: Vec<ClipId>,
    pub start_seconds: f64,
    pub duration_seconds: f64,
    pub estimated_wall_time_unix: Option<i64>,
}

/// Audio alignment mode controlling how aggressively ResolveSync rescues noisy,
/// windy, distant, or heavily reverberant scratch audio.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum SyncMode {
    /// Fast, precision-first sync (Landmarks -> Speech-Active GCC-PHAT -> Envelope Rescue).
    #[default]
    Normal,
    /// Deeper bad-audio rescue: wider speech-active window search, soft-AGC leveling,
    /// 4-band zero-phase energy envelope fallback, and relaxed verification thresholds.
    DeepBadAudio,
}

/// How embedded SMPTE timecode and non-destructive Audio LTC participate in hybrid sync.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum TimecodeSyncPolicy {
    /// Smart Auto: uses Audio LTC when detected across tracks, or embedded SMPTE TC when
    /// multiple tracks genuinely agree (never breaks non-TC shoots with mismatched camera clocks).
    #[default]
    Auto,
    /// Pure audio waveform sync only (ignores embedded TC and audio LTC).
    Off,
    /// Force TC/LTC alignment first whenever valid overlapping timecodes exist, then
    /// waveform-sync remaining non-TC cameras/recorders onto the same timeline.
    ForceTcLtc,
}

/// How unmatched / silent B-roll clips are placed when exporting timelines.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum UnmatchedExportMode {
    /// Keep unmatched clips on their original camera/audio tracks at the end of the timeline.
    #[default]
    KeepOnTrack,
    /// Group all unmatched clips onto a dedicated trailing `B-Roll / Unmatched` track.
    SeparateBRollTrack,
    /// Omit unmatched clips from the exported timeline.
    Exclude,
}

/// Configurable parameters for the audio sync pipeline.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncConfig {
    /// Analysis sample rate for fingerprinting & coarse/fine alignment (default 8000 Hz).
    pub analysis_sample_rate: u32,
    /// Minimum GCC-PHAT Z-score to accept a pairwise match.
    pub min_gcc_zscore: f32,
    /// Minimum peak-to-second-peak ratio to reject periodic false matches.
    pub min_gcc_psr: f32,
    /// Minimum overlap duration (seconds) before checking for clock drift.
    pub min_drift_overlap_seconds: f64,
    /// Drift threshold in ppm above which a DriftWarning is attached.
    pub drift_warning_ppm: f64,
    /// Accumulated slip threshold (frames) above which a DriftWarning is attached.
    pub drift_warning_frames: f64,
    /// Maximum allowed cycle residual (seconds) in triangle consistency pruning.
    pub max_cycle_residual_seconds: f64,
    /// Gap inserted between sequential disconnected sync islands (seconds).
    pub island_gap_seconds: f64,
    /// Maximum number of candidate pairs evaluated per clip in Stage 2.
    pub max_candidates_per_clip: usize,
    /// Minimum landmark vote count for Stage 1 -> Stage 2 promotion.
    pub min_landmark_votes: u32,
    /// Tolerance for intra-track overlap checks (seconds).
    pub track_overlap_tolerance_seconds: f64,
    /// Sync preset mode (`Normal` vs `DeepBadAudio`). Defaults to `Normal` for backward compatibility.
    #[serde(default)]
    pub sync_mode: SyncMode,
    /// Hybrid timecode / audio LTC policy (`Auto` by default).
    #[serde(default)]
    pub timecode_sync_policy: TimecodeSyncPolicy,
}

impl SyncConfig {
    /// Effective minimum Z-score threshold accounting for `sync_mode`.
    pub fn effective_min_zscore(&self) -> f32 {
        match self.sync_mode {
            SyncMode::Normal => self.min_gcc_zscore,
            SyncMode::DeepBadAudio => self.min_gcc_zscore * 0.80,
        }
    }

    /// Effective minimum PSR threshold accounting for `sync_mode`.
    pub fn effective_min_psr(&self) -> f32 {
        match self.sync_mode {
            SyncMode::Normal => self.min_gcc_psr,
            SyncMode::DeepBadAudio => self.min_gcc_psr * 0.90,
        }
    }
}

impl Default for SyncConfig {
    fn default() -> Self {
        Self {
            analysis_sample_rate: 8_000,
            min_gcc_zscore: 9.0,
            min_gcc_psr: 1.55,
            min_drift_overlap_seconds: 120.0,
            drift_warning_ppm: 15.0,
            drift_warning_frames: 0.5,
            max_cycle_residual_seconds: 0.035,
            island_gap_seconds: 5.0,
            max_candidates_per_clip: 10,
            min_landmark_votes: 3,
            track_overlap_tolerance_seconds: 0.15,
            sync_mode: SyncMode::Normal,
            timecode_sync_policy: TimecodeSyncPolicy::Auto,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Project {
    pub schema_version: u32,
    pub name: String,
    pub timeline_fps: FrameRate,
    pub config: SyncConfig,
    pub tracks: Vec<Track>,
    pub clips: Vec<Clip>,
    pub islands: Vec<SyncIsland>,
    /// Optional serialized desktop UI workspace state (track heights, disabled preview tracks,
    /// muted/soloed preview state, zoom, playhead, multicam grid mode).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ui_state_json: Option<String>,
}

impl Project {
    pub fn new(name: impl Into<String>, timeline_fps: FrameRate) -> Self {
        Self {
            schema_version: PROJECT_SCHEMA_VERSION,
            name: name.into(),
            timeline_fps,
            config: SyncConfig::default(),
            tracks: Vec::new(),
            clips: Vec::new(),
            islands: Vec::new(),
            ui_state_json: None,
        }
    }

    pub fn add_track(&mut self, name: impl Into<String>, kind: TrackKind) -> TrackId {
        let id = TrackId(self.tracks.len() as u32);
        self.tracks.push(Track {
            id,
            name: name.into(),
            kind,
            mute_scratch_audio_on_export: false,
        });
        id
    }

    pub fn add_clip(
        &mut self,
        track_id: TrackId,
        name: impl Into<String>,
        media: MediaMetadata,
        content_hash: String,
    ) -> ClipId {
        let id = ClipId(self.clips.len() as u32);
        self.clips.push(Clip {
            id,
            track_id,
            name: name.into(),
            media,
            content_hash,
            timeline_offset_seconds: 0.0,
            island_id: None,
            status: SyncStatus::Pending,
            locked: false,
            drift_warning: None,
        });
        id
    }

    /// Swap two tracks by index while preserving `tracks[i].id == TrackId(i)` and updating clip references.
    pub fn swap_tracks(&mut self, a: usize, b: usize) -> bool {
        if a >= self.tracks.len() || b >= self.tracks.len() || a == b {
            return false;
        }
        self.tracks.swap(a, b);
        self.tracks[a].id = TrackId(a as u32);
        self.tracks[b].id = TrackId(b as u32);
        let ta = TrackId(a as u32);
        let tb = TrackId(b as u32);
        for clip in &mut self.clips {
            if clip.track_id == ta {
                clip.track_id = tb;
            } else if clip.track_id == tb {
                clip.track_id = ta;
            }
        }
        true
    }

    /// Delete a track and all clips belonging to it, compacting remaining track/clip/island IDs cleanly.
    pub fn delete_track(&mut self, track_index: usize) -> bool {
        if track_index >= self.tracks.len() {
            return false;
        }
        let target_tid = TrackId(track_index as u32);
        self.tracks.remove(track_index);
        for (idx, track) in self.tracks.iter_mut().enumerate() {
            track.id = TrackId(idx as u32);
        }

        // Build old_clip_id -> new_clip_id remap while removing clips on the deleted track
        let mut old_to_new: Vec<Option<ClipId>> = vec![None; self.clips.len()];
        let mut kept_clips: Vec<Clip> = Vec::with_capacity(self.clips.len());
        for (old_idx, mut clip) in self.clips.drain(..).enumerate() {
            if clip.track_id == target_tid {
                continue;
            }
            if clip.track_id.0 as usize > track_index {
                clip.track_id = TrackId(clip.track_id.0 - 1);
            }
            let new_id = ClipId(kept_clips.len() as u32);
            clip.id = new_id;
            old_to_new[old_idx] = Some(new_id);
            kept_clips.push(clip);
        }

        // Remap drift warning references
        for clip in &mut kept_clips {
            if let Some(ref mut dw) = clip.drift_warning {
                let old_ref = dw.reference_clip_id.0 as usize;
                if let Some(Some(new_ref)) = old_to_new.get(old_ref) {
                    dw.reference_clip_id = *new_ref;
                } else {
                    clip.drift_warning = None;
                }
            }
        }
        self.clips = kept_clips;

        // Remap island clip lists and drop empty islands
        let mut kept_islands: Vec<SyncIsland> = Vec::with_capacity(self.islands.len());
        for mut isl in self.islands.drain(..) {
            isl.clip_ids = isl
                .clip_ids
                .into_iter()
                .filter_map(|cid| old_to_new.get(cid.0 as usize).copied().flatten())
                .collect();
            if !isl.clip_ids.is_empty() {
                let new_isl_id = IslandId(kept_islands.len() as u32);
                isl.id = new_isl_id;
                for &cid in &isl.clip_ids {
                    if let Some(c) = self.clips.get_mut(cid.0 as usize) {
                        c.island_id = Some(new_isl_id);
                    }
                }
                kept_islands.push(isl);
            }
        }
        self.islands = kept_islands;
        true
    }

    /// Lay out every track's clips side-by-side in chronological order (creation timestamp,
    /// then clip name) with a small visual gap — ideal for PluralEyes-style folder drops and
    /// pre-sync inspection so clips never pile up on top of each other at 00:00:00.
    pub fn layout_tracks_chronologically(&mut self, gap_seconds: f64) {
        let gap = gap_seconds.max(0.0);
        let mut by_track: std::collections::HashMap<TrackId, Vec<usize>> =
            std::collections::HashMap::new();
        for (idx, clip) in self.clips.iter().enumerate() {
            by_track.entry(clip.track_id).or_default().push(idx);
        }
        for indices in by_track.values_mut() {
            indices.sort_by(|&a, &b| {
                let ca = &self.clips[a];
                let cb = &self.clips[b];
                ca.media
                    .creation_timestamp_unix
                    .unwrap_or(i64::MAX)
                    .cmp(&cb.media.creation_timestamp_unix.unwrap_or(i64::MAX))
                    .then_with(|| ca.name.cmp(&cb.name))
                    .then_with(|| ca.id.cmp(&cb.id))
            });
            let mut cursor = 0.0f64;
            for &idx in indices.iter() {
                self.clips[idx].timeline_offset_seconds = cursor;
                cursor += self.clips[idx].media.duration_seconds.max(0.1) + gap;
            }
        }
    }

    /// Revert a completed sync back to pre-sync `Pending` state while keeping all imported
    /// tracks and clips intact so the editor can change sync mode or re-sync cleanly.
    pub fn reset_sync(&mut self) {
        self.islands.clear();
        for clip in &mut self.clips {
            clip.status = SyncStatus::Pending;
            clip.island_id = None;
            clip.locked = false;
            clip.drift_warning = None;
        }
        self.layout_tracks_chronologically(0.5);
    }

    /// Return a cloned `Project` transformed according to `UnmatchedExportMode` so
    /// OTIO, FCPXML, FCP7 XML, and AAF exporters all share identical unmatched B-roll handling.
    pub fn prepared_for_export(&self, mode: UnmatchedExportMode) -> Project {
        match mode {
            UnmatchedExportMode::KeepOnTrack => self.clone(),
            UnmatchedExportMode::Exclude => {
                let mut out = self.clone();
                out.clips
                    .retain(|c| !matches!(c.status, SyncStatus::Unmatched));
                for (i, c) in out.clips.iter_mut().enumerate() {
                    c.id = ClipId(i as u32);
                }
                out
            }
            UnmatchedExportMode::SeparateBRollTrack => {
                let mut out = self.clone();
                let has_unmatched = out
                    .clips
                    .iter()
                    .any(|c| matches!(c.status, SyncStatus::Unmatched));
                if !has_unmatched {
                    return out;
                }
                let synced_end = out
                    .clips
                    .iter()
                    .filter(|c| !matches!(c.status, SyncStatus::Unmatched))
                    .map(|c| c.timeline_end_seconds())
                    .fold(0.0f64, f64::max);
                let broll_cam = out.add_track("B-Roll / Unmatched", TrackKind::Camera);
                let mut cursor = if synced_end > 0.0 {
                    synced_end + out.config.island_gap_seconds.max(2.0)
                } else {
                    0.0
                };
                let mut unmatched_indices: Vec<usize> = out
                    .clips
                    .iter()
                    .enumerate()
                    .filter(|(_, c)| matches!(c.status, SyncStatus::Unmatched))
                    .map(|(i, _)| i)
                    .collect();
                unmatched_indices.sort_by(|&a, &b| {
                    let ta = out.clips[a].media.creation_timestamp_unix;
                    let tb = out.clips[b].media.creation_timestamp_unix;
                    match (ta, tb) {
                        (Some(x), Some(y)) => x.cmp(&y),
                        _ => out.clips[a].name.cmp(&out.clips[b].name),
                    }
                });
                for idx in unmatched_indices {
                    out.clips[idx].track_id = broll_cam;
                    out.clips[idx].timeline_offset_seconds = cursor;
                    cursor += out.clips[idx].media.duration_seconds.max(0.04) + 1.0;
                }
                out
            }
        }
    }

    pub fn save_to_file(&self, path: &Path) -> Result<(), ModelError> {
        let json = serde_json::to_string_pretty(self)?;
        std::fs::write(path, json)?;
        Ok(())
    }

    pub fn load_from_file(path: &Path) -> Result<Self, ModelError> {
        let text = std::fs::read_to_string(path)?;
        let project: Project = serde_json::from_str(&text)?;
        if project.schema_version != PROJECT_SCHEMA_VERSION {
            return Err(ModelError::UnsupportedSchemaVersion {
                found: project.schema_version,
                supported: PROJECT_SCHEMA_VERSION,
            });
        }
        Ok(project)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_round_trips_json() {
        let mut p = Project::new("Wedding Day", FrameRate::Fps23_976);
        let cam_a = p.add_track("Cam A", TrackKind::Camera);
        p.add_clip(
            cam_a,
            "C0001.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/CardA/C0001.MP4"),
                file_size: 1_024_000,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 120.5,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: Some(1_700_000_000),
                audio_ltc_seconds: None,
                is_vfr: false,
            },
            "deadbeef".to_string(),
        );
        let serialized = serde_json::to_string(&p).unwrap();
        let restored: Project = serde_json::from_str(&serialized).unwrap();
        assert_eq!(restored.clips.len(), 1);
        assert_eq!(restored.tracks.len(), 1);
        assert_eq!(restored.timeline_fps, FrameRate::Fps23_976);
    }

    #[test]
    fn swap_and_delete_tracks_preserve_invariants() {
        let mut p = Project::new("Multicam", FrameRate::Fps24);
        let t0 = p.add_track("Cam A", TrackKind::Camera);
        let t1 = p.add_track("Cam B", TrackKind::Camera);
        let t2 = p.add_track("Zoom", TrackKind::ExternalAudio);
        let mk_meta = |name: &str| MediaMetadata {
            path: PathBuf::from(name),
            file_size: 100,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: 10.0,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
        };
        let c0 = p.add_clip(t0, "A1", mk_meta("a1.mov"), "h0".into());
        let c1 = p.add_clip(t1, "B1", mk_meta("b1.mov"), "h1".into());
        let c2 = p.add_clip(t2, "Z1", mk_meta("z1.wav"), "h2".into());
        p.islands.push(SyncIsland {
            id: IslandId(0),
            name: "Group 1".into(),
            clip_ids: vec![c0, c1, c2],
            start_seconds: 0.0,
            duration_seconds: 10.0,
            estimated_wall_time_unix: None,
        });

        assert!(p.swap_tracks(0, 1));
        assert_eq!(p.tracks[0].name, "Cam B");
        assert_eq!(p.tracks[0].id, TrackId(0));
        assert_eq!(p.clips[0].track_id, TrackId(1)); // A1 followed Cam A to index 1
        assert_eq!(p.clips[1].track_id, TrackId(0)); // B1 followed Cam B to index 0

        assert!(p.delete_track(0)); // deletes Cam B and B1
        assert_eq!(p.tracks.len(), 2);
        assert_eq!(p.tracks[0].name, "Cam A");
        assert_eq!(p.tracks[0].id, TrackId(0));
        assert_eq!(p.tracks[1].name, "Zoom");
        assert_eq!(p.tracks[1].id, TrackId(1));
        assert_eq!(p.clips.len(), 2);
        assert_eq!(p.clips[0].name, "A1");
        assert_eq!(p.clips[0].id, ClipId(0));
        assert_eq!(p.clips[0].track_id, TrackId(0));
        assert_eq!(p.clips[1].name, "Z1");
        assert_eq!(p.clips[1].id, ClipId(1));
        assert_eq!(p.clips[1].track_id, TrackId(1));
        assert_eq!(p.islands[0].clip_ids, vec![ClipId(0), ClipId(1)]);

        p.ui_state_json = Some("{\"grid\":\"2x2\"}".into());
        let json = serde_json::to_string(&p).unwrap();
        let back: Project = serde_json::from_str(&json).unwrap();
        assert_eq!(back.ui_state_json.as_deref(), Some("{\"grid\":\"2x2\"}"));
    }

    #[test]
    fn layout_and_reset_sync_restore_chronological_pending_state() {
        let mut p = Project::new("PluralEyes Drop", FrameRate::Fps25);
        let cam_a = p.add_track("Cam A", TrackKind::Camera);
        let mk_meta = |name: &str, dur: f64, ts: i64| MediaMetadata {
            path: PathBuf::from(name),
            file_size: 100,
            sample_rate: 48_000,
            channels: 2,
            duration_seconds: dur,
            frame_rate: Some(FrameRate::Fps25),
            start_timecode: None,
            creation_timestamp_unix: Some(ts),
                audio_ltc_seconds: None,
                is_vfr: false,
        };
        let c_late = p.add_clip(cam_a, "C002.MP4", mk_meta("c2.mp4", 12.0, 200), "h2".into());
        let c_early = p.add_clip(cam_a, "C001.MP4", mk_meta("c1.mp4", 10.0, 100), "h1".into());
        p.clips[c_late.0 as usize].timeline_offset_seconds = 55.0;
        p.clips[c_late.0 as usize].status = SyncStatus::Synced {
            confidence: SyncConfidence::High,
            z_score: 42.0,
        };
        p.clips[c_late.0 as usize].locked = true;
        p.islands.push(SyncIsland {
            id: IslandId(0),
            name: "Group 1".into(),
            clip_ids: vec![c_late, c_early],
            start_seconds: 0.0,
            duration_seconds: 70.0,
            estimated_wall_time_unix: Some(100),
        });

        p.reset_sync();
        assert!(p.islands.is_empty());
        assert_eq!(p.clips[c_early.0 as usize].status, SyncStatus::Pending);
        assert_eq!(p.clips[c_late.0 as usize].status, SyncStatus::Pending);
        assert!(!p.clips[c_late.0 as usize].locked);
        assert!((p.clips[c_early.0 as usize].timeline_offset_seconds - 0.0).abs() < 1e-6);
        assert!((p.clips[c_late.0 as usize].timeline_offset_seconds - 10.5).abs() < 1e-6);
    }
}
