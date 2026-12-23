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

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MediaMetadata {
    pub path: PathBuf,
    pub file_size: u64,
    pub sample_rate: u32,
    pub channels: u16,
    pub duration_seconds: f64,
    pub frame_rate: Option<FrameRate>,
    pub start_timecode: Option<RationalTime>,
    pub creation_timestamp_unix: Option<i64>,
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
            },
            "deadbeef".to_string(),
        );
        let serialized = serde_json::to_string(&p).unwrap();
        let restored: Project = serde_json::from_str(&serialized).unwrap();
        assert_eq!(restored.clips.len(), 1);
        assert_eq!(restored.tracks.len(), 1);
        assert_eq!(restored.timeline_fps, FrameRate::Fps23_976);
    }
}
