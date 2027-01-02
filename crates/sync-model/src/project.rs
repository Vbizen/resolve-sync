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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum MetadataProvenance {
    PhysicalMedia,
    ContainerHeader,
    TimelineDeclared,
    Inferred,
    #[default]
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ImportedTimelineFormat {
    Xmeml,
    Fcpxml,
    FcpxmldBundle,
    Otio,
    Aaf,
    DirectMedia,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum RetimingKind {
    #[default]
    Normal,
    MixedRateNormalSpeed,
    RateConformed,
    Interpreted,
    ConstantSpeed,
    VariableSpeedRamp,
    Reverse,
    FreezeFrame,
    VariableFrameRate,
    HighSpeedNoAudio,
    Unknown,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TimelineMetadata {
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub pixel_aspect_ratio: Option<String>,
    pub start_timecode_seconds: Option<f64>,
    pub drop_frame: Option<bool>,
    pub audio_sample_rate: Option<u32>,
    pub imported_format: Option<ImportedTimelineFormat>,
    pub imported_format_version: Option<String>,
    pub metadata_source: Option<String>,
    pub is_interlaced: Option<bool>,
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
    /// Exact rational FPS numerator/denominator from physical media or container metadata.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_fps_num: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_fps_den: Option<u32>,
    /// Provenance of `frame_rate` so guessed/timeline-derived rates never override physical media.
    #[serde(default)]
    pub source_fps_provenance: MetadataProvenance,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_timecode_drop_frame: Option<bool>,
    #[serde(default)]
    pub is_interlaced: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_stream_count: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_layout: Option<String>,
    /// Encoded display video width (accounting for QuickTime rotation transform, e.g. 1080 for 9:16 portrait).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_width: Option<u32>,
    /// Encoded display video height (accounting for QuickTime rotation transform, e.g. 1920 for 9:16 portrait).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_height: Option<u32>,
    /// Embedded camera/recorder device identifier (e.g. Sony model+serial, QuickTime model, BWF Originator)
    /// used to auto-separate loose multi-camera drops without folders.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub camera_device_id: Option<String>,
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
    /// Trim start inside source media (seconds from start of media file, default 0.0).
    /// Preserves pre-trimmed XML/OTIO/AAF clips and powers Cut Lone Audio & Zero-Compound-Clip drift splits.
    #[serde(default)]
    pub source_in_seconds: f64,
    /// Optional trimmed active duration in seconds (`None` = full `media.duration_seconds - source_in_seconds`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_duration_seconds: Option<f64>,
    pub island_id: Option<IslandId>,
    pub status: SyncStatus,
    /// When locked, re-sync treats this clip's timeline offset as a fixed anchor.
    pub locked: bool,
    pub drift_warning: Option<DriftWarning>,
    /// Human-readable Sync Log diagnostic note (e.g. "GCC-PHAT lock", "4-Band Reverb Rescue", "No audio track").
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sync_note: Option<String>,
    /// Classified timing/retiming behavior for mixed-FPS, slow-motion, and VFR protection.
    #[serde(default)]
    pub retiming_kind: RetimingKind,
    /// Playback speed percentage (e.g., 100.0 for real-time, 40.0 for 60p interpreted at 24p).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub playback_speed_percent: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interpreted_fps: Option<FrameRate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_timeline_offset_seconds: Option<f64>,
    #[serde(default)]
    pub needs_review: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub review_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_clip_id: Option<String>,
}

impl Clip {
    /// Active timeline duration in seconds (respects trimmed `source_duration_seconds` while
    /// keeping `media.duration_seconds` intact as the full source asset length for NLE conform).
    pub fn active_duration_seconds(&self) -> f64 {
        match self.source_duration_seconds {
            Some(d) if d.is_finite() && d > 0.0 => d,
            _ => (self.media.duration_seconds - self.source_in_seconds).max(0.01),
        }
    }

    pub fn timeline_end_seconds(&self) -> f64 {
        self.timeline_offset_seconds + self.active_duration_seconds()
    }

    pub fn export_start_time(&self, timeline_fps: FrameRate, is_video_track: bool) -> RationalTime {
        if is_video_track {
            RationalTime::snap_to_frame(self.timeline_offset_seconds, timeline_fps)
        } else {
            let sr = if self.media.sample_rate > 0 {
                self.media.sample_rate
            } else {
                48_000
            };
            RationalTime::from_seconds_quantized(self.timeline_offset_seconds, sr as i64)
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
    /// full-length 4-band zero-phase energy envelope rescue, and relaxed verification thresholds.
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

/// Chronological clip ordering protection for disambiguating repeating music / DJ beats.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum ClipOrderPolicy {
    /// Wrong-clock-safe automatic tie-breaking using same-track order & valid timestamps when consistent.
    #[default]
    Auto,
    /// Prefer file creation / recording timestamp ordering.
    ByDateTime,
    /// Prefer filename alphabetical/numeric ordering (`C0001 -> C0002 -> C0003`).
    ByFilename,
    /// Ignore clip ordering heuristics completely (pure audio correlation score only).
    Ignore,
}

/// How unmatched / silent B-roll clips are placed when exporting timelines.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum UnmatchedExportMode {
    /// Keep unmatched clips on their original camera/audio tracks at the end of the timeline.
    #[default]
    KeepOnTrack,
    /// Interleave unmatched clips chronologically between synced neighbors on their own track
    /// (wrong-clock-safe: uses same-track sequence order so silent B-roll lands in context).
    ChronologicalInPlace,
    /// Group all unmatched clips onto a dedicated trailing `B-Roll / Unmatched` track.
    SeparateBRollTrack,
    /// Omit unmatched clips from the exported timeline.
    Exclude,
}

/// Zero-Compound-Clip clock drift handling during export.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum DriftExportMode {
    /// Default: leave clips untouched and attach drift warning markers only (0 Compound Clips).
    #[default]
    Off,
    /// Split drifted long clips at quiet silence valleys and realign each piece (0 Compound Clips, 0 re-encode).
    AutoSplitAtSilence,
    /// Bake windowed-sinc resampled drift-free WAVs into `_ConformedAudio/` beside export (0 Compound Clips).
    AutoBakeWav,
}

/// Bundled timeline cleanup & drift options applied during export.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ExportCleanupOptions {
    pub unmatched_mode: UnmatchedExportMode,
    /// Compact empty gaps (> 2s) common to all tracks down to 1s.
    pub remove_common_gaps: bool,
    /// Trim dead portions of External Audio recordings where no camera was rolling (±2s handles).
    pub cut_lone_recorder_audio: bool,
    /// Zero-Compound-Clip drift fix applied on export.
    pub drift_export_mode: DriftExportMode,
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
    /// Chronological clip ordering protection (`Auto` by default).
    #[serde(default)]
    pub clip_order_policy: ClipOrderPolicy,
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
            min_drift_overlap_seconds: 60.0,
            drift_warning_ppm: 15.0,
            drift_warning_frames: 0.5,
            max_cycle_residual_seconds: 0.035,
            island_gap_seconds: 5.0,
            max_candidates_per_clip: 10,
            min_landmark_votes: 3,
            track_overlap_tolerance_seconds: 0.15,
            sync_mode: SyncMode::Normal,
            timecode_sync_policy: TimecodeSyncPolicy::Auto,
            clip_order_policy: ClipOrderPolicy::Auto,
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
    /// Original imported timeline properties (resolution, start TC, DF/NDF, format, version).
    #[serde(default)]
    pub timeline_metadata: TimelineMetadata,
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
            timeline_metadata: TimelineMetadata::default(),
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
            source_in_seconds: 0.0,
            source_duration_seconds: None,
            island_id: None,
            status: SyncStatus::Pending,
            locked: false,
            drift_warning: None,
            sync_note: None,
            retiming_kind: RetimingKind::Normal,
            playback_speed_percent: None,
            interpreted_fps: None,
            original_timeline_offset_seconds: None,
            needs_review: false,
            review_reason: None,
            original_clip_id: None,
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

    /// Merge all clips from `source_index` into `target_index`, removing `source_index`
    /// while compacting remaining track IDs cleanly. Ideal for combining Card 1 + Card 2
    /// from the same camera into a single track.
    pub fn merge_tracks(&mut self, source_index: usize, target_index: usize) -> bool {
        if source_index >= self.tracks.len()
            || target_index >= self.tracks.len()
            || source_index == target_index
        {
            return false;
        }
        let source_tid = TrackId(source_index as u32);
        let target_tid = TrackId(target_index as u32);
        for clip in &mut self.clips {
            if clip.track_id == source_tid {
                clip.track_id = target_tid;
            }
        }
        self.tracks.remove(source_index);
        for (idx, track) in self.tracks.iter_mut().enumerate() {
            track.id = TrackId(idx as u32);
        }
        for clip in &mut self.clips {
            if clip.track_id.0 as usize > source_index {
                clip.track_id = TrackId(clip.track_id.0 - 1);
            }
        }
        if self.islands.is_empty() {
            self.layout_tracks_chronologically(0.5);
        }
        true
    }

    /// Remove a single clip by index, compacting remaining clip IDs and remapping
    /// drift warning references and islands cleanly.
    pub fn remove_clip(&mut self, clip_index: usize) -> bool {
        if clip_index >= self.clips.len() {
            return false;
        }
        let mut old_to_new: Vec<Option<ClipId>> = vec![None; self.clips.len()];
        let mut kept_clips: Vec<Clip> = Vec::with_capacity(self.clips.len().saturating_sub(1));
        for (old_idx, mut clip) in self.clips.drain(..).enumerate() {
            if old_idx == clip_index {
                continue;
            }
            let new_id = ClipId(kept_clips.len() as u32);
            clip.id = new_id;
            old_to_new[old_idx] = Some(new_id);
            kept_clips.push(clip);
        }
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

    /// Infer smart timeline FPS, resolution, sample rate, start timecode (`01:00:00:00`),
    /// and per-clip mixed-FPS retiming classification for direct-media shoots (no XML).
    ///
    /// - Prefers base cinema/broadcast frame rates (`23.976`, `24`, `25`, `29.97`, `30`) over
    ///   HFR (`50`/`59.94`/`60`/`100`/`119.88`/`120`) whenever any base-rate camera is present.
    /// - Picks the highest display resolution across camera clips (respecting portrait 9:16).
    /// - Classifies mixed-FPS clips as `MixedRateNormalSpeed` (100% real-time speed) so audio
    ///   stays locked across mixed-FPS cameras and external recorders.
    pub fn infer_direct_media_timeline_defaults(&mut self, preserve_manual_settings: bool) {
        let camera_track_ids: std::collections::HashSet<TrackId> = self
            .tracks
            .iter()
            .filter(|t| t.kind == TrackKind::Camera)
            .map(|t| t.id)
            .collect();

        if !preserve_manual_settings {
            let mut base_counts: std::collections::HashMap<FrameRate, usize> =
                std::collections::HashMap::new();
            let mut all_counts: std::collections::HashMap<FrameRate, usize> =
                std::collections::HashMap::new();
            let mut best_res: Option<(u32, u32)> = None;
            let mut best_sr: u32 = 0;

            for clip in &self.clips {
                if clip.media.sample_rate > best_sr {
                    best_sr = clip.media.sample_rate;
                }
                if camera_track_ids.contains(&clip.track_id) {
                    if let Some(fps) = clip.media.frame_rate {
                        *all_counts.entry(fps).or_insert(0) += 1;
                        let is_base = matches!(
                            fps,
                            FrameRate::Fps23_976
                                | FrameRate::Fps24
                                | FrameRate::Fps25
                                | FrameRate::Fps29_97
                                | FrameRate::Fps30
                        );
                        if is_base {
                            *base_counts.entry(fps).or_insert(0) += 1;
                        }
                    }
                    if let (Some(w), Some(h)) = (clip.media.video_width, clip.media.video_height) {
                        if w > 0 && h > 0 {
                            let area = u64::from(w) * u64::from(h);
                            let cur_area = best_res
                                .map(|(cw, ch)| u64::from(cw) * u64::from(ch))
                                .unwrap_or(0);
                            if area > cur_area {
                                best_res = Some((w, h));
                            }
                        }
                    }
                }
            }

            let pick_winner = |map: &std::collections::HashMap<FrameRate, usize>| -> Option<FrameRate> {
                map.iter()
                    .max_by(|(fa, ca), (fb, cb)| {
                        ca.cmp(cb).then_with(|| {
                            // Deterministic tie-break: prefer lower/cinema rate (e.g. 23.976 < 24 < 29.97 < 30)
                            fb.as_f64()
                                .partial_cmp(&fa.as_f64())
                                .unwrap_or(std::cmp::Ordering::Equal)
                        })
                    })
                    .map(|(&fps, _)| fps)
            };

            if let Some(fps) = pick_winner(&base_counts).or_else(|| pick_winner(&all_counts)) {
                self.timeline_fps = fps;
            }
            if let Some((w, h)) = best_res {
                self.timeline_metadata.width = Some(w);
                self.timeline_metadata.height = Some(h);
            } else if self.timeline_metadata.width.is_none() {
                self.timeline_metadata.width = Some(1920);
                self.timeline_metadata.height = Some(1080);
            }
            self.timeline_metadata.audio_sample_rate =
                Some(if best_sr > 0 { best_sr } else { 48_000 });
            if self.timeline_metadata.start_timecode_seconds.is_none() {
                self.timeline_metadata.start_timecode_seconds = Some(3600.0);
            }
            if self.timeline_metadata.drop_frame.is_none() {
                self.timeline_metadata.drop_frame = Some(false);
            }
            self.timeline_metadata.imported_format = Some(ImportedTimelineFormat::DirectMedia);
            if self.timeline_metadata.metadata_source.is_none() {
                self.timeline_metadata.metadata_source = Some("Direct Media".into());
            }
        }

        // Classify mixed-FPS, VFR, and silent HFR clips for accurate downstream interchange
        let tl_fps = self.timeline_fps;
        for clip in &mut self.clips {
            if !camera_track_ids.contains(&clip.track_id) {
                continue;
            }
            if clip.media.is_vfr {
                clip.retiming_kind = RetimingKind::VariableFrameRate;
                clip.playback_speed_percent = Some(100.0);
            } else if let Some(src_fps) = clip.media.frame_rate {
                if clip.media.channels == 0 && src_fps.as_f64() > 48.5 {
                    clip.retiming_kind = RetimingKind::HighSpeedNoAudio;
                    clip.playback_speed_percent = Some(100.0);
                } else if src_fps != tl_fps {
                    clip.retiming_kind = RetimingKind::MixedRateNormalSpeed;
                    clip.playback_speed_percent = Some(100.0);
                } else {
                    clip.retiming_kind = RetimingKind::Normal;
                    clip.playback_speed_percent = Some(100.0);
                }
            }
        }
    }

    /// Lay out every track's clips side-by-side in chronological order (creation timestamp,
    /// then clip name) with a small visual gap so pre-sync clips never pile up at 00:00:00.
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
            clip.sync_note = None;
        }
        self.layout_tracks_chronologically(0.5);
    }

    /// Return a cloned `Project` transformed according to `UnmatchedExportMode` so
    /// OTIO, FCPXML, FCP7 XML, and AAF exporters all share identical unmatched B-roll handling.
    pub fn prepared_for_export(&self, mode: UnmatchedExportMode) -> Project {
        self.prepared_for_export_with_cleanup(
            ExportCleanupOptions {
                unmatched_mode: mode,
                ..Default::default()
            },
            |_clip, ideal_sec| ideal_sec,
        )
    }

    /// Full Zero-Compound-Clip export preparation pipeline:
    /// 1. Unmatched clip placement (`KeepOnTrack`, `ChronologicalInPlace`, `SeparateBRollTrack`, `Exclude`).
    /// 2. Optional `Cut Lone Recorder Audio` (trims dead External Audio outside camera coverage ±2s).
    /// 3. Optional `AutoSplitAtSilence` drift fix (splits drifted clips at quiet pauses via `quiet_split_fn`).
    /// 4. Optional `Remove Common Gaps` (compacts multi-track dead gaps > 2s down to 1s).
    pub fn prepared_for_export_with_cleanup<F>(
        &self,
        cleanup: ExportCleanupOptions,
        quiet_split_fn: F,
    ) -> Project
    where
        F: Fn(&Clip, f64) -> f64,
    {
        let mut out = self.clone();

        // 1. Unmatched clip handling
        match cleanup.unmatched_mode {
            UnmatchedExportMode::KeepOnTrack => {}
            UnmatchedExportMode::Exclude => {
                out.clips
                    .retain(|c| !matches!(c.status, SyncStatus::Unmatched));
            }
            UnmatchedExportMode::SeparateBRollTrack => {
                let has_unmatched = out
                    .clips
                    .iter()
                    .any(|c| matches!(c.status, SyncStatus::Unmatched));
                if has_unmatched {
                    let synced_end = out
                        .clips
                        .iter()
                        .filter(|c| !matches!(c.status, SyncStatus::Unmatched))
                        .map(|c| c.timeline_end_seconds())
                        .fold(0.0f64, f64::max);
                    let broll_cam = out.add_track("Unmatched B-Roll", TrackKind::Camera);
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
                        out.clips[a]
                            .name
                            .cmp(&out.clips[b].name)
                            .then_with(|| out.clips[a].id.cmp(&out.clips[b].id))
                    });
                    for idx in unmatched_indices {
                        out.clips[idx].track_id = broll_cam;
                        out.clips[idx].timeline_offset_seconds = cursor;
                        cursor += out.clips[idx].active_duration_seconds().max(0.04) + 1.0;
                    }
                }
            }
            UnmatchedExportMode::ChronologicalInPlace => {
                // Wrong-clock-safe chronological placement:
                // For each track independently, order clips by same-track sequence (`name` / `id`),
                // then place each unmatched clip cleanly right after its previous synced neighbor
                // without overlapping the next synced neighbor (falling back to tail only if no gap fits).
                let track_ids: Vec<TrackId> = out.tracks.iter().map(|t| t.id).collect();
                for tid in track_ids {
                    let mut indices: Vec<usize> = out
                        .clips
                        .iter()
                        .enumerate()
                        .filter(|(_, c)| c.track_id == tid)
                        .map(|(i, _)| i)
                        .collect();
                    if !indices
                        .iter()
                        .any(|&i| matches!(out.clips[i].status, SyncStatus::Unmatched))
                    {
                        continue;
                    }
                    // Sort by track sequence (filename natural/lex order, then original clip ID)
                    indices.sort_by(|&a, &b| {
                        out.clips[a]
                            .name
                            .cmp(&out.clips[b].name)
                            .then_with(|| out.clips[a].id.cmp(&out.clips[b].id))
                    });

                    // Collect occupied intervals of synced/locked clips on this track
                    let mut occupied: Vec<(f64, f64)> = indices
                        .iter()
                        .copied()
                        .filter(|&i| !matches!(out.clips[i].status, SyncStatus::Unmatched))
                        .map(|i| {
                            (
                                out.clips[i].timeline_offset_seconds,
                                out.clips[i].timeline_end_seconds(),
                            )
                        })
                        .collect();
                    occupied.sort_by(|a, b| a.0.total_cmp(&b.0));

                    let track_tail_base = occupied
                        .iter()
                        .map(|(_, e)| *e)
                        .fold(0.0f64, f64::max);
                    let mut tail_cursor = if track_tail_base > 0.0 {
                        track_tail_base + 2.0
                    } else {
                        0.0
                    };

                    for pos in 0..indices.len() {
                        let idx = indices[pos];
                        if !matches!(out.clips[idx].status, SyncStatus::Unmatched) {
                            continue;
                        }
                        let dur = out.clips[idx].active_duration_seconds();
                        // Find nearest previous synced neighbor's end
                        let prev_end = indices[..pos]
                            .iter()
                            .rev()
                            .copied()
                            .find(|&p| !matches!(out.clips[p].status, SyncStatus::Unmatched))
                            .map(|p| out.clips[p].timeline_end_seconds());
                        // Find nearest next synced neighbor's start
                        let next_start = indices[pos + 1..]
                            .iter()
                            .copied()
                            .find(|&n| !matches!(out.clips[n].status, SyncStatus::Unmatched))
                            .map(|n| out.clips[n].timeline_offset_seconds);

                        let candidate = match (prev_end, next_start) {
                            (Some(pe), Some(ns)) if ns - pe >= dur + 0.5 => Some(pe + 0.25),
                            (Some(pe), None) => Some(pe + 0.5),
                            (None, Some(ns)) if ns >= dur + 0.5 => Some((ns - dur - 0.25).max(0.0)),
                            _ => None,
                        };

                        let chosen = if let Some(cand) = candidate {
                            let overlaps = occupied
                                .iter()
                                .any(|&(s, e)| cand < e - 0.02 && cand + dur > s + 0.02);
                            if !overlaps {
                                cand
                            } else {
                                let t = tail_cursor;
                                tail_cursor += dur + 1.0;
                                t
                            }
                        } else {
                            let t = tail_cursor;
                            tail_cursor += dur + 1.0;
                            t
                        };

                        out.clips[idx].timeline_offset_seconds = chosen;
                        occupied.push((chosen, chosen + dur));
                    }
                }
            }
        }

        // 2. Cut Lone Recorder Audio (trims dead External Audio outside camera coverage ±2s handles)
        if cleanup.cut_lone_recorder_audio {
            let mut cam_intervals: Vec<(f64, f64)> = out
                .clips
                .iter()
                .filter(|c| {
                    out.tracks
                        .get(c.track_id.0 as usize)
                        .map(|t| t.kind == TrackKind::Camera)
                        .unwrap_or(false)
                        && !matches!(c.status, SyncStatus::Unmatched)
                })
                .map(|c| {
                    (
                        (c.timeline_offset_seconds - 2.0).max(0.0),
                        c.timeline_end_seconds() + 2.0,
                    )
                })
                .collect();

            if !cam_intervals.is_empty() {
                cam_intervals.sort_by(|a, b| a.0.total_cmp(&b.0));
                let mut merged: Vec<(f64, f64)> = Vec::new();
                for (s, e) in cam_intervals {
                    if let Some(last) = merged.last_mut() {
                        if s <= last.1 + 0.5 {
                            last.1 = last.1.max(e);
                            continue;
                        }
                    }
                    merged.push((s, e));
                }

                let mut new_clips: Vec<Clip> = Vec::with_capacity(out.clips.len());
                for clip in out.clips.drain(..) {
                    let is_ext_audio = out
                        .tracks
                        .get(clip.track_id.0 as usize)
                        .map(|t| t.kind == TrackKind::ExternalAudio)
                        .unwrap_or(false);
                    if !is_ext_audio || matches!(clip.status, SyncStatus::Unmatched) {
                        new_clips.push(clip);
                        continue;
                    }
                    let c_start = clip.timeline_offset_seconds;
                    let c_end = clip.timeline_end_seconds();
                    let mut pieces_added = 0usize;
                    for &(ms, me) in &merged {
                        let isect_s = c_start.max(ms);
                        let isect_e = c_end.min(me);
                        if isect_e - isect_s >= 0.5 {
                            let mut piece = clip.clone();
                            let delta_in = isect_s - c_start;
                            piece.timeline_offset_seconds = isect_s;
                            piece.source_in_seconds = clip.source_in_seconds + delta_in;
                            piece.source_duration_seconds = Some(isect_e - isect_s);
                            new_clips.push(piece);
                            pieces_added += 1;
                        }
                    }
                    // If no camera overlapped this external audio clip at all, keep original untouched
                    if pieces_added == 0 {
                        new_clips.push(clip);
                    }
                }
                out.clips = new_clips;
            }
        }

        // 3. Zero-Compound-Clip Auto-Split Drifted Audio at Quiet Silence Valleys
        if cleanup.drift_export_mode == DriftExportMode::AutoSplitAtSilence {
            let fps = out.timeline_fps.as_f64();
            let mut new_clips: Vec<Clip> = Vec::with_capacity(out.clips.len());
            for clip in out.clips.drain(..) {
                let Some(dw) = clip.drift_warning else {
                    new_clips.push(clip);
                    continue;
                };
                let dur = clip.active_duration_seconds();
                let total_slip_frames = (dw.ppm.abs() * 1e-6 * dur) * fps;
                if total_slip_frames < 0.75 || dur < 30.0 {
                    new_clips.push(clip);
                    continue;
                }
                // Number of segments so residual drift per segment stays <= ~0.4 frames
                let num_segs = ((total_slip_frames / 0.75).ceil() as usize).clamp(2, 64);
                let step = dur / num_segs as f64;
                let mut split_points: Vec<f64> = Vec::with_capacity(num_segs + 1);
                split_points.push(clip.source_in_seconds);
                for k in 1..num_segs {
                    let ideal_src = clip.source_in_seconds + step * k as f64;
                    let quiet_src = quiet_split_fn(&clip, ideal_src);
                    let prev = *split_points.last().unwrap();
                    let max_allowed = clip.source_in_seconds + dur - 2.0;
                    let clamped = quiet_src.clamp(prev + 2.0, max_allowed.max(prev + 2.0));
                    if clamped < clip.source_in_seconds + dur - 0.5 {
                        split_points.push(clamped);
                    }
                }
                split_points.push(clip.source_in_seconds + dur);

                // Drift sign: `dw.ppm` is relative clock drift in ppm; compensate each piece's
                // timeline start by `-dw.ppm * 1e-6 * elapsed_mid` so every segment stays dead-locked!
                let ppm_factor = dw.ppm * 1e-6;
                for w in split_points.windows(2) {
                    let s_in = w[0];
                    let s_out = w[1];
                    let seg_dur = s_out - s_in;
                    if seg_dur < 0.25 {
                        continue;
                    }
                    let rel_start = s_in - clip.source_in_seconds;
                    let rel_mid = rel_start + seg_dur * 0.5;
                    let drift_comp_sec = -ppm_factor * rel_mid;
                    let mut seg = clip.clone();
                    seg.source_in_seconds = s_in;
                    seg.source_duration_seconds = Some(seg_dur);
                    seg.timeline_offset_seconds =
                        (clip.timeline_offset_seconds + rel_start + drift_comp_sec).max(0.0);
                    seg.drift_warning = None; // Drift resolved via zero-compound-clip silence splits
                    seg.sync_note = Some(format!(
                        "Drift auto-split at silence ({:+.1} ppm resolved)",
                        dw.ppm
                    ));
                    new_clips.push(seg);
                }
            }
            out.clips = new_clips;
        }

        // 4. Remove Common Gaps (compact multi-track dead intervals > 2.0s down to 1.0s)
        if cleanup.remove_common_gaps && !out.clips.is_empty() {
            let mut intervals: Vec<(f64, f64)> = out
                .clips
                .iter()
                .map(|c| (c.timeline_offset_seconds, c.timeline_end_seconds()))
                .collect();
            intervals.sort_by(|a, b| a.0.total_cmp(&b.0));

            let mut merged: Vec<(f64, f64)> = Vec::new();
            for (s, e) in intervals {
                if let Some(last) = merged.last_mut() {
                    if s <= last.1 {
                        last.1 = last.1.max(e);
                        continue;
                    }
                }
                merged.push((s, e));
            }

            // Build cumulative shift schedule for gaps > 2.0s (leaving a clean 1.0s breather)
            let mut shifts: Vec<(f64 /*gap_end*/, f64 /*removed_sec*/)> = Vec::new();
            if let Some(&(first_start, _)) = merged.first() {
                if first_start > 0.5 {
                    shifts.push((first_start, first_start));
                }
            }
            for w in merged.windows(2) {
                let gap = w[1].0 - w[0].1;
                if gap > 2.0 {
                    shifts.push((w[1].0, gap - 1.0));
                }
            }

            if !shifts.is_empty() {
                let shift_at = |t: f64| -> f64 {
                    let mut total = 0.0;
                    for &(threshold, removed) in &shifts {
                        if t >= threshold - 1e-4 {
                            total += removed;
                        }
                    }
                    total
                };
                for clip in &mut out.clips {
                    let delta = shift_at(clip.timeline_offset_seconds);
                    clip.timeline_offset_seconds = (clip.timeline_offset_seconds - delta).max(0.0);
                }
                for isl in &mut out.islands {
                    let delta = shift_at(isl.start_seconds);
                    isl.start_seconds = (isl.start_seconds - delta).max(0.0);
                }
            }
        }

        // Renumber clip IDs deterministically
        for (i, c) in out.clips.iter_mut().enumerate() {
            c.id = ClipId(i as u32);
        }
        out
    }

    pub fn save_to_file(&self, path: &Path) -> Result<(), ModelError> {
        let json = serde_json::to_string_pretty(self)?;
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        std::fs::create_dir_all(parent)?;
        let stem = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("project.syncproj");
        let tmp_path = parent.join(format!(".{stem}.{}.tmp", std::process::id()));
        {
            use std::io::Write;
            let mut file = std::fs::File::create(&tmp_path)?;
            file.write_all(json.as_bytes())?;
            file.sync_all()?;
        }
        if let Err(err) = std::fs::rename(&tmp_path, path) {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(err.into());
        }
        Ok(())
    }

    pub fn load_from_file(path: &Path) -> Result<Self, ModelError> {
        let text = std::fs::read_to_string(path)?;
        let mut project: Project = serde_json::from_str(&text)?;
        if project.schema_version == 0 || project.schema_version > PROJECT_SCHEMA_VERSION {
            return Err(ModelError::UnsupportedSchemaVersion {
                found: project.schema_version,
                supported: PROJECT_SCHEMA_VERSION,
            });
        }
        project.schema_version = PROJECT_SCHEMA_VERSION;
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
                sample_rate: 44_100,
                channels: 6,
                duration_seconds: 120.5,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: Some(1_700_000_000),
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
            },
            "deadbeef".to_string(),
        );
        let serialized = serde_json::to_string(&p).unwrap();
        let restored: Project = serde_json::from_str(&serialized).unwrap();
        assert_eq!(restored.clips.len(), 1);
        assert_eq!(restored.tracks.len(), 1);
        assert_eq!(restored.timeline_fps, FrameRate::Fps23_976);
        assert_eq!(restored.clips[0].media.sample_rate, 44_100);
        assert_eq!(restored.clips[0].media.channels, 6);
    }

    #[test]
    fn loads_legacy_v090_project_json_without_new_fields() {
        let legacy_json = r#"{
          "schema_version": 1,
          "name": "Legacy Shoot",
          "timeline_fps": "Fps23_976",
          "config": {
            "analysis_sample_rate": 8000,
            "min_gcc_zscore": 9.0,
            "min_gcc_psr": 1.55,
            "min_drift_overlap_seconds": 60.0,
            "drift_warning_ppm": 15.0,
            "drift_warning_frames": 0.5,
            "max_cycle_residual_seconds": 0.035,
            "island_gap_seconds": 5.0,
            "max_candidates_per_clip": 10,
            "min_landmark_votes": 3,
            "track_overlap_tolerance_seconds": 0.15
          },
          "tracks": [{"id": 0, "name": "Cam A", "kind": "Camera", "mute_scratch_audio_on_export": false}],
          "clips": [{
            "id": 0,
            "track_id": 0,
            "name": "A001.MOV",
            "media": {
              "path": "/Volumes/Card/A001.MOV",
              "file_size": 1024,
              "sample_rate": 44100,
              "channels": 4,
              "duration_seconds": 30.0,
              "frame_rate": "Fps23_976",
              "start_timecode": null,
              "creation_timestamp_unix": null
            },
            "content_hash": "abc123",
            "timeline_offset_seconds": 1.5,
            "island_id": null,
            "status": "Pending",
            "locked": false,
            "drift_warning": null
          }],
          "islands": []
        }"#;
        let p: Project = serde_json::from_str(legacy_json).unwrap();
        assert_eq!(p.name, "Legacy Shoot");
        assert_eq!(p.clips[0].media.sample_rate, 44_100);
        assert_eq!(p.clips[0].media.channels, 4);
        assert_eq!(p.clips[0].export_start_time(p.timeline_fps, false), RationalTime::from_seconds_quantized(1.5, 44_100));
        assert_eq!(p.timeline_metadata.width, None);
        assert_eq!(p.clips[0].retiming_kind, RetimingKind::Normal);
        assert!(!p.clips[0].needs_review);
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
            ..Default::default()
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
        let mut p = Project::new("Chronological Track Layout", FrameRate::Fps25);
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
            ..Default::default()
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
