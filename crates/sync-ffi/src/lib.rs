use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use sync_cache::{compute_file_content_hash, DiskCache, WaveformMipmaps};
use sync_dsp::analyze_multichannel_audio;
use sync_engine::{
    conform_drifted_wav, decode_mxf_mono_pcm, prepare_project_for_export, probe_mxf, DecodeError,
    MediaDecoder, SymphoniaMediaDecoder, SyncEngine, SyncMetrics, SyncPhase, SyncProgress,
};
use sync_interchange::{
    atomic_write_fcpxmld_bundle, atomic_write_string, build_aaf_export_plan, export_fcpxml,
    export_linked_aaf_native, export_otio, export_xmeml, has_amwa_aaf_sdk, parse_timeline_file,
    project_from_aaf_import_json, validate_aaf_plan_native, validate_exported_output,
    validate_fcpxml_output, validate_project_for_export, AafExportOptions, ExportFormatKind,
    FcpXmlExportOptions, FcpXmlTimelineMode, FcpXmlVersion, OtioExportOptions, ValidationSeverity,
    XmemlExportOptions,
};
use sync_model::{
    Clip, ClipOrderPolicy, DriftExportMode, DriftWarning, ExportCleanupOptions, FrameRate,
    ImportedTimelineFormat, MediaMetadata, MetadataProvenance, Project, RationalTime,
    RetimingKind, SyncConfidence, SyncIsland, SyncMode, SyncStatus, TimecodeSyncPolicy, Track,
    TrackId, TrackKind, UnmatchedExportMode,
};
use thiserror::Error;

uniffi::setup_scaffolding!();

#[derive(Debug, Error, uniffi::Error)]
pub enum FfiError {
    #[error("I/O error: {message}")]
    Io { message: String },
    #[error("Decode error: {message}")]
    Decode { message: String },
    #[error("Sync error: {message}")]
    Sync { message: String },
    #[error("Interchange error: {message}")]
    Interchange { message: String },
    #[error("Invalid argument: {message}")]
    InvalidArgument { message: String },
    #[error("Cancelled")]
    Cancelled,
}

impl From<std::io::Error> for FfiError {
    fn from(err: std::io::Error) -> Self {
        FfiError::Io {
            message: err.to_string(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiFrameRate {
    Fps23_976,
    Fps24,
    Fps25,
    Fps29_97,
    Fps30,
    Fps47_952,
    Fps48,
    Fps50,
    Fps59_94,
    Fps60,
    Fps100,
    Fps119_88,
    Fps120,
}

impl From<FfiFrameRate> for FrameRate {
    fn from(v: FfiFrameRate) -> Self {
        match v {
            FfiFrameRate::Fps23_976 => FrameRate::Fps23_976,
            FfiFrameRate::Fps24 => FrameRate::Fps24,
            FfiFrameRate::Fps25 => FrameRate::Fps25,
            FfiFrameRate::Fps29_97 => FrameRate::Fps29_97,
            FfiFrameRate::Fps30 => FrameRate::Fps30,
            FfiFrameRate::Fps47_952 => FrameRate::Fps47_952,
            FfiFrameRate::Fps48 => FrameRate::Fps48,
            FfiFrameRate::Fps50 => FrameRate::Fps50,
            FfiFrameRate::Fps59_94 => FrameRate::Fps59_94,
            FfiFrameRate::Fps60 => FrameRate::Fps60,
            FfiFrameRate::Fps100 => FrameRate::Fps100,
            FfiFrameRate::Fps119_88 => FrameRate::Fps119_88,
            FfiFrameRate::Fps120 => FrameRate::Fps120,
        }
    }
}

impl From<FrameRate> for FfiFrameRate {
    fn from(v: FrameRate) -> Self {
        match v {
            FrameRate::Fps23_976 => FfiFrameRate::Fps23_976,
            FrameRate::Fps24 => FfiFrameRate::Fps24,
            FrameRate::Fps25 => FfiFrameRate::Fps25,
            FrameRate::Fps29_97 => FfiFrameRate::Fps29_97,
            FrameRate::Fps30 => FfiFrameRate::Fps30,
            FrameRate::Fps47_952 => FfiFrameRate::Fps47_952,
            FrameRate::Fps48 => FfiFrameRate::Fps48,
            FrameRate::Fps50 => FfiFrameRate::Fps50,
            FrameRate::Fps59_94 => FfiFrameRate::Fps59_94,
            FrameRate::Fps60 => FfiFrameRate::Fps60,
            FrameRate::Fps100 => FfiFrameRate::Fps100,
            FrameRate::Fps119_88 => FfiFrameRate::Fps119_88,
            FrameRate::Fps120 => FfiFrameRate::Fps120,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiImportedTimelineFormat {
    Xmeml,
    Fcpxml,
    FcpxmldBundle,
    Otio,
    Aaf,
    DirectMedia,
}

impl From<ImportedTimelineFormat> for FfiImportedTimelineFormat {
    fn from(v: ImportedTimelineFormat) -> Self {
        match v {
            ImportedTimelineFormat::Xmeml => Self::Xmeml,
            ImportedTimelineFormat::Fcpxml => Self::Fcpxml,
            ImportedTimelineFormat::FcpxmldBundle => Self::FcpxmldBundle,
            ImportedTimelineFormat::Otio => Self::Otio,
            ImportedTimelineFormat::Aaf => Self::Aaf,
            ImportedTimelineFormat::DirectMedia => Self::DirectMedia,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiRetimingKind {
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

impl From<RetimingKind> for FfiRetimingKind {
    fn from(v: RetimingKind) -> Self {
        match v {
            RetimingKind::Normal => Self::Normal,
            RetimingKind::MixedRateNormalSpeed => Self::MixedRateNormalSpeed,
            RetimingKind::RateConformed => Self::RateConformed,
            RetimingKind::Interpreted => Self::Interpreted,
            RetimingKind::ConstantSpeed => Self::ConstantSpeed,
            RetimingKind::VariableSpeedRamp => Self::VariableSpeedRamp,
            RetimingKind::Reverse => Self::Reverse,
            RetimingKind::FreezeFrame => Self::FreezeFrame,
            RetimingKind::VariableFrameRate => Self::VariableFrameRate,
            RetimingKind::HighSpeedNoAudio => Self::HighSpeedNoAudio,
            RetimingKind::Unknown => Self::Unknown,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiValidationSeverity {
    Info,
    Warning,
    Error,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiValidationIssue {
    pub severity: FfiValidationSeverity,
    pub code: String,
    pub message: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiExportValidationReport {
    pub has_errors: bool,
    pub error_count: u32,
    pub warning_count: u32,
    pub summary: String,
    pub issues: Vec<FfiValidationIssue>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTrackKind {
    Camera,
    ExternalAudio,
}

impl From<FfiTrackKind> for TrackKind {
    fn from(v: FfiTrackKind) -> Self {
        match v {
            FfiTrackKind::Camera => TrackKind::Camera,
            FfiTrackKind::ExternalAudio => TrackKind::ExternalAudio,
        }
    }
}

impl From<TrackKind> for FfiTrackKind {
    fn from(v: TrackKind) -> Self {
        match v {
            TrackKind::Camera => FfiTrackKind::Camera,
            TrackKind::ExternalAudio => FfiTrackKind::ExternalAudio,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSyncConfidence {
    High,
    Medium,
    Low,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSyncMode {
    Normal,
    DeepBadAudio,
}

impl From<FfiSyncMode> for SyncMode {
    fn from(m: FfiSyncMode) -> Self {
        match m {
            FfiSyncMode::Normal => SyncMode::Normal,
            FfiSyncMode::DeepBadAudio => SyncMode::DeepBadAudio,
        }
    }
}

impl From<SyncMode> for FfiSyncMode {
    fn from(m: SyncMode) -> Self {
        match m {
            SyncMode::Normal => FfiSyncMode::Normal,
            SyncMode::DeepBadAudio => FfiSyncMode::DeepBadAudio,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiTimecodeSyncPolicy {
    Auto,
    Off,
    ForceTcLtc,
}

impl From<FfiTimecodeSyncPolicy> for TimecodeSyncPolicy {
    fn from(p: FfiTimecodeSyncPolicy) -> Self {
        match p {
            FfiTimecodeSyncPolicy::Auto => TimecodeSyncPolicy::Auto,
            FfiTimecodeSyncPolicy::Off => TimecodeSyncPolicy::Off,
            FfiTimecodeSyncPolicy::ForceTcLtc => TimecodeSyncPolicy::ForceTcLtc,
        }
    }
}

impl From<TimecodeSyncPolicy> for FfiTimecodeSyncPolicy {
    fn from(p: TimecodeSyncPolicy) -> Self {
        match p {
            TimecodeSyncPolicy::Auto => FfiTimecodeSyncPolicy::Auto,
            TimecodeSyncPolicy::Off => FfiTimecodeSyncPolicy::Off,
            TimecodeSyncPolicy::ForceTcLtc => FfiTimecodeSyncPolicy::ForceTcLtc,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiClipOrderPolicy {
    Auto,
    ByDateTime,
    ByFilename,
    Ignore,
}

impl From<FfiClipOrderPolicy> for ClipOrderPolicy {
    fn from(p: FfiClipOrderPolicy) -> Self {
        match p {
            FfiClipOrderPolicy::Auto => ClipOrderPolicy::Auto,
            FfiClipOrderPolicy::ByDateTime => ClipOrderPolicy::ByDateTime,
            FfiClipOrderPolicy::ByFilename => ClipOrderPolicy::ByFilename,
            FfiClipOrderPolicy::Ignore => ClipOrderPolicy::Ignore,
        }
    }
}

impl From<ClipOrderPolicy> for FfiClipOrderPolicy {
    fn from(p: ClipOrderPolicy) -> Self {
        match p {
            ClipOrderPolicy::Auto => FfiClipOrderPolicy::Auto,
            ClipOrderPolicy::ByDateTime => FfiClipOrderPolicy::ByDateTime,
            ClipOrderPolicy::ByFilename => FfiClipOrderPolicy::ByFilename,
            ClipOrderPolicy::Ignore => FfiClipOrderPolicy::Ignore,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiDriftExportMode {
    Off,
    AutoSplitAtSilence,
    AutoBakeWav,
}

impl From<FfiDriftExportMode> for DriftExportMode {
    fn from(m: FfiDriftExportMode) -> Self {
        match m {
            FfiDriftExportMode::Off => DriftExportMode::Off,
            FfiDriftExportMode::AutoSplitAtSilence => DriftExportMode::AutoSplitAtSilence,
            FfiDriftExportMode::AutoBakeWav => DriftExportMode::AutoBakeWav,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiUnmatchedExportMode {
    KeepOnTrack,
    ChronologicalInPlace,
    SeparateBRollTrack,
    Exclude,
}

impl From<FfiUnmatchedExportMode> for UnmatchedExportMode {
    fn from(m: FfiUnmatchedExportMode) -> Self {
        match m {
            FfiUnmatchedExportMode::KeepOnTrack => UnmatchedExportMode::KeepOnTrack,
            FfiUnmatchedExportMode::ChronologicalInPlace => {
                UnmatchedExportMode::ChronologicalInPlace
            }
            FfiUnmatchedExportMode::SeparateBRollTrack => UnmatchedExportMode::SeparateBRollTrack,
            FfiUnmatchedExportMode::Exclude => UnmatchedExportMode::Exclude,
        }
    }
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiExportCleanupOptions {
    pub unmatched_mode: FfiUnmatchedExportMode,
    pub remove_common_gaps: bool,
    pub cut_lone_recorder_audio: bool,
    pub drift_export_mode: FfiDriftExportMode,
}

impl From<FfiExportCleanupOptions> for ExportCleanupOptions {
    fn from(o: FfiExportCleanupOptions) -> Self {
        Self {
            unmatched_mode: o.unmatched_mode.into(),
            remove_common_gaps: o.remove_common_gaps,
            cut_lone_recorder_audio: o.cut_lone_recorder_audio,
            drift_export_mode: o.drift_export_mode.into(),
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiChannelAnalysis {
    pub best_speech_channel: u32,
    pub ltc_channel: Option<u32>,
    pub ltc_start_seconds: Option<f64>,
    pub antiphase_detected: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum FfiSyncStatus {
    Pending,
    Synced {
        confidence: FfiSyncConfidence,
        z_score: f32,
    },
    Locked,
    Unmatched,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiSyncPhase {
    Ingesting,
    Indexing,
    FineAligning,
    Rescuing,
    Solving,
    Complete,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct FfiSyncProgress {
    pub phase: FfiSyncPhase,
    pub completed: u32,
    pub total: u32,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMediaMetadata {
    pub path: String,
    pub file_size: u64,
    pub sample_rate: u32,
    pub channels: u16,
    pub duration_seconds: f64,
    pub frame_rate: Option<FfiFrameRate>,
    pub start_timecode_seconds: Option<f64>,
    pub creation_timestamp_unix: Option<i64>,
    pub audio_ltc_seconds: Option<f64>,
    pub is_vfr: bool,
    pub video_width: Option<u32>,
    pub video_height: Option<u32>,
    pub camera_device_id: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiMediaTrackBatch {
    pub track_name: String,
    pub kind: FfiTrackKind,
    /// When set, appends files directly onto this existing track ID instead of creating a new track.
    pub target_track_id: Option<u32>,
    pub file_paths: Vec<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiBatchImportReport {
    pub added_clips: u32,
    pub skipped_duplicates: u32,
    pub failed_files: u32,
    pub probe_cache_hits: u32,
    pub tracks_created: u32,
}

impl From<FfiMediaMetadata> for MediaMetadata {
    fn from(m: FfiMediaMetadata) -> Self {
        let frame_rate: Option<FrameRate> = m.frame_rate.map(Into::into);
        let sr = if m.sample_rate > 0 { m.sample_rate } else { 48_000 };
        let start_timecode = m.start_timecode_seconds.map(|s| {
            if let Some(fps) = frame_rate {
                RationalTime::snap_to_frame(s, fps)
            } else {
                RationalTime::from_seconds_quantized(s, sr as i64)
            }
        });
        let (fps_n, fps_d) = frame_rate
            .map(|f| {
                let (n, d) = f.as_rational();
                (Some(n as u32), Some(d as u32))
            })
            .unwrap_or((None, None));
        let prov = if frame_rate.is_some() {
            MetadataProvenance::PhysicalMedia
        } else {
            MetadataProvenance::Unknown
        };
        Self {
            path: PathBuf::from(m.path),
            file_size: m.file_size,
            sample_rate: m.sample_rate,
            channels: m.channels,
            duration_seconds: m.duration_seconds,
            frame_rate,
            start_timecode,
            creation_timestamp_unix: m.creation_timestamp_unix,
            audio_ltc_seconds: m.audio_ltc_seconds,
            is_vfr: m.is_vfr,
            source_fps_num: fps_n,
            source_fps_den: fps_d,
            source_fps_provenance: prov,
            start_timecode_drop_frame: None,
            is_interlaced: false,
            audio_stream_count: None,
            channel_layout: None,
            video_width: m.video_width,
            video_height: m.video_height,
            camera_device_id: m.camera_device_id,
        }
    }
}

impl From<&MediaMetadata> for FfiMediaMetadata {
    fn from(m: &MediaMetadata) -> Self {
        Self {
            path: m.path.to_string_lossy().into_owned(),
            file_size: m.file_size,
            sample_rate: m.sample_rate,
            channels: m.channels,
            duration_seconds: m.duration_seconds,
            frame_rate: m.frame_rate.map(Into::into),
            start_timecode_seconds: m.start_timecode.map(|rt| rt.to_seconds()),
            creation_timestamp_unix: m.creation_timestamp_unix,
            audio_ltc_seconds: m.audio_ltc_seconds,
            is_vfr: m.is_vfr,
            video_width: m.video_width,
            video_height: m.video_height,
            camera_device_id: m.camera_device_id.clone(),
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiDriftWarning {
    pub ppm: f64,
    pub estimated_slip_ms: f64,
    pub estimated_slip_frames: f64,
    pub reference_clip_id: u32,
}

impl From<DriftWarning> for FfiDriftWarning {
    fn from(d: DriftWarning) -> Self {
        Self {
            ppm: d.ppm,
            estimated_slip_ms: d.estimated_slip_ms,
            estimated_slip_frames: d.estimated_slip_frames,
            reference_clip_id: d.reference_clip_id.0,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiTrack {
    pub id: u32,
    pub name: String,
    pub kind: FfiTrackKind,
    pub mute_scratch_audio_on_export: bool,
}

impl From<&Track> for FfiTrack {
    fn from(t: &Track) -> Self {
        Self {
            id: t.id.0,
            name: t.name.clone(),
            kind: t.kind.into(),
            mute_scratch_audio_on_export: t.mute_scratch_audio_on_export,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiClip {
    pub id: u32,
    pub track_id: u32,
    pub name: String,
    pub media: FfiMediaMetadata,
    pub content_hash: String,
    pub timeline_offset_seconds: f64,
    pub source_in_seconds: f64,
    pub active_duration_seconds: f64,
    pub island_id: Option<u32>,
    pub status: FfiSyncStatus,
    pub locked: bool,
    pub drift_warning: Option<FfiDriftWarning>,
    pub sync_note: Option<String>,
    pub retiming_kind: FfiRetimingKind,
    pub playback_speed_percent: Option<f64>,
    pub needs_review: bool,
    pub review_reason: Option<String>,
    pub original_timeline_offset_seconds: Option<f64>,
}

impl From<&Clip> for FfiClip {
    fn from(c: &Clip) -> Self {
        let status = match c.status {
            SyncStatus::Pending => FfiSyncStatus::Pending,
            SyncStatus::Locked => FfiSyncStatus::Locked,
            SyncStatus::Unmatched => FfiSyncStatus::Unmatched,
            SyncStatus::Synced {
                confidence,
                z_score,
            } => FfiSyncStatus::Synced {
                confidence: match confidence {
                    SyncConfidence::High => FfiSyncConfidence::High,
                    SyncConfidence::Medium => FfiSyncConfidence::Medium,
                    SyncConfidence::Low => FfiSyncConfidence::Low,
                },
                z_score,
            },
        };
        Self {
            id: c.id.0,
            track_id: c.track_id.0,
            name: c.name.clone(),
            media: (&c.media).into(),
            content_hash: c.content_hash.clone(),
            timeline_offset_seconds: c.timeline_offset_seconds,
            source_in_seconds: c.source_in_seconds,
            active_duration_seconds: c.active_duration_seconds(),
            island_id: c.island_id.map(|i| i.0),
            status,
            locked: c.locked,
            drift_warning: c.drift_warning.map(Into::into),
            sync_note: c.sync_note.clone(),
            retiming_kind: c.retiming_kind.into(),
            playback_speed_percent: c.playback_speed_percent,
            needs_review: c.needs_review,
            review_reason: c.review_reason.clone(),
            original_timeline_offset_seconds: c.original_timeline_offset_seconds,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSyncIsland {
    pub id: u32,
    pub name: String,
    pub clip_ids: Vec<u32>,
    pub start_seconds: f64,
    pub duration_seconds: f64,
    pub estimated_wall_time_unix: Option<i64>,
}

impl From<&SyncIsland> for FfiSyncIsland {
    fn from(i: &SyncIsland) -> Self {
        Self {
            id: i.id.0,
            name: i.name.clone(),
            clip_ids: i.clip_ids.iter().map(|c| c.0).collect(),
            start_seconds: i.start_seconds,
            duration_seconds: i.duration_seconds,
            estimated_wall_time_unix: i.estimated_wall_time_unix,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiProjectSnapshot {
    pub name: String,
    pub timeline_fps: FfiFrameRate,
    pub tracks: Vec<FfiTrack>,
    pub clips: Vec<FfiClip>,
    pub islands: Vec<FfiSyncIsland>,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub start_timecode_seconds: Option<f64>,
    pub drop_frame: Option<bool>,
    pub audio_sample_rate: Option<u32>,
    pub pixel_aspect_ratio: Option<String>,
    pub imported_format: Option<FfiImportedTimelineFormat>,
    pub imported_format_version: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSyncMetrics {
    pub ingest_ms: u64,
    pub index_ms: u64,
    pub fine_align_ms: u64,
    pub rescue_ms: u64,
    pub solve_ms: u64,
    pub total_ms: u64,
    pub cache_hits: u32,
    pub cache_misses: u32,
    pub synced_clips: u32,
    pub locked_clips: u32,
    pub unmatched_clips: u32,
    pub islands_found: u32,
    pub drift_warnings: u32,
}

impl From<SyncMetrics> for FfiSyncMetrics {
    fn from(m: SyncMetrics) -> Self {
        Self {
            ingest_ms: m.ingest_ms as u64,
            index_ms: m.index_ms as u64,
            fine_align_ms: m.fine_align_ms as u64,
            rescue_ms: m.rescue_ms as u64,
            solve_ms: m.solve_ms as u64,
            total_ms: m.total_ms as u64,
            cache_hits: m.cache_hits as u32,
            cache_misses: m.cache_misses as u32,
            synced_clips: m.synced_clips as u32,
            locked_clips: m.locked_clips as u32,
            unmatched_clips: m.unmatched_clips as u32,
            islands_found: m.islands_found as u32,
            drift_warnings: m.drift_warnings as u32,
        }
    }
}

/// Flat min/max peak arrays for direct GPU/Metal vertex upload on macOS.
#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWaveformLevel {
    pub samples_per_bucket: u32,
    pub mins: Vec<f32>,
    pub maxs: Vec<f32>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiWaveformMipmaps {
    pub sample_rate: u32,
    pub total_samples: u64,
    pub levels: Vec<FfiWaveformLevel>,
}

impl From<WaveformMipmaps> for FfiWaveformMipmaps {
    fn from(mm: WaveformMipmaps) -> Self {
        Self {
            sample_rate: mm.sample_rate,
            total_samples: mm.total_samples,
            levels: mm
                .levels
                .into_iter()
                .map(|lvl| {
                    let mut mins = Vec::with_capacity(lvl.peaks.len());
                    let mut maxs = Vec::with_capacity(lvl.peaks.len());
                    for [lo, hi] in lvl.peaks {
                        mins.push(lo);
                        maxs.push(hi);
                    }
                    FfiWaveformLevel {
                        samples_per_bucket: lvl.samples_per_bucket,
                        mins,
                        maxs,
                    }
                })
                .collect(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiFcpXmlVersion {
    V1_9,
    V1_10,
    V1_11,
    V1_12,
    V1_13,
    V1_14,
}

impl From<FfiFcpXmlVersion> for FcpXmlVersion {
    fn from(v: FfiFcpXmlVersion) -> Self {
        match v {
            FfiFcpXmlVersion::V1_9 => FcpXmlVersion::V1_9,
            FfiFcpXmlVersion::V1_10 => FcpXmlVersion::V1_10,
            FfiFcpXmlVersion::V1_11 => FcpXmlVersion::V1_11,
            FfiFcpXmlVersion::V1_12 => FcpXmlVersion::V1_12,
            FfiFcpXmlVersion::V1_13 => FcpXmlVersion::V1_13,
            FfiFcpXmlVersion::V1_14 => FcpXmlVersion::V1_14,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiFcpXmlTimelineMode {
    StackedTimeline,
    NativeMulticam,
    BothTimelineAndMulticam,
}

impl From<FfiFcpXmlTimelineMode> for FcpXmlTimelineMode {
    fn from(m: FfiFcpXmlTimelineMode) -> Self {
        match m {
            FfiFcpXmlTimelineMode::StackedTimeline => FcpXmlTimelineMode::StackedTimeline,
            FfiFcpXmlTimelineMode::NativeMulticam => FcpXmlTimelineMode::NativeMulticam,
            FfiFcpXmlTimelineMode::BothTimelineAndMulticam => {
                FcpXmlTimelineMode::BothTimelineAndMulticam
            }
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiFcpXmlExportOptions {
    pub version: FfiFcpXmlVersion,
    pub event_name: String,
    pub width: u32,
    pub height: u32,
    pub start_timecode_seconds: f64,
    pub drop_frame: bool,
    pub timeline_mode: FfiFcpXmlTimelineMode,
    pub apply_drift_correction: bool,
    pub include_island_markers: bool,
    pub include_drift_markers: bool,
    pub include_unmatched_markers: bool,
    pub cleanup: FfiExportCleanupOptions,
    pub primary_video_track_id: Option<u32>,
    pub master_audio_track_id: Option<u32>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiCachedPcm {
    pub sample_rate: u32,
    pub samples: Vec<f32>,
}

/// Callback implemented in Swift via `AVFoundation` / `CoreAudio` on macOS.
#[uniffi::export(callback_interface)]
pub trait ForeignMediaDecoder: Send + Sync {
    fn probe(&self, path: String) -> Result<FfiMediaMetadata, FfiError>;
    fn decode_mono_pcm(&self, path: String, target_sample_rate: u32)
        -> Result<Vec<f32>, FfiError>;
}

/// Optional progress listener invoked from worker threads during `run_sync`.
#[uniffi::export(callback_interface)]
pub trait ForeignProgressListener: Send + Sync {
    fn on_progress(&self, progress: FfiSyncProgress);
}

struct DecoderAdapter {
    inner: Box<dyn ForeignMediaDecoder>,
}

fn is_mxf_path(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| e.eq_ignore_ascii_case("mxf"))
        .unwrap_or(false)
}

impl MediaDecoder for DecoderAdapter {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError> {
        if is_mxf_path(path) {
            if let Ok(meta) = probe_mxf(path) {
                return Ok(meta);
            }
        }
        let path_str = path.to_string_lossy().into_owned();
        let primary_err = match self.inner.probe(path_str) {
            Ok(meta) => return Ok(meta.into()),
            Err(err) => err,
        };
        if SymphoniaMediaDecoder::is_candidate_extension(path) {
            if let Ok(meta) = SymphoniaMediaDecoder.probe(path) {
                return Ok(meta);
            }
        }
        Err(DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: primary_err.to_string(),
        })
    }

    fn decode_mono_pcm(
        &self,
        path: &Path,
        target_sample_rate: u32,
    ) -> Result<Vec<f32>, DecodeError> {
        Ok(self.decode_mono_pcm_with_ltc(path, target_sample_rate)?.0)
    }

    fn decode_mono_pcm_with_ltc(
        &self,
        path: &Path,
        target_sample_rate: u32,
    ) -> Result<(Vec<f32>, Option<f64>), DecodeError> {
        if is_mxf_path(path) {
            if let Ok((pcm, ltc)) = decode_mxf_mono_pcm(path, target_sample_rate) {
                if !pcm.is_empty() {
                    return Ok((pcm, ltc));
                }
            }
        }
        if SymphoniaMediaDecoder::is_candidate_extension(path) {
            if let Ok((pcm, ltc)) =
                SymphoniaMediaDecoder.decode_mono_pcm_with_ltc(path, target_sample_rate)
            {
                if !pcm.is_empty() {
                    return Ok((pcm, ltc));
                }
            }
        }
        let pcm = self
            .inner
            .decode_mono_pcm(path.to_string_lossy().into_owned(), target_sample_rate)
            .map_err(|e| DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: e.to_string(),
            })?;
        Ok((pcm, None))
    }
}

/// Thread-safe session handle owned by the Swift macOS app.
#[derive(uniffi::Object)]
pub struct SyncSession {
    project: Mutex<Project>,
    cache: Option<DiskCache>,
    cancel_flag: AtomicBool,
}

#[uniffi::export]
impl SyncSession {
    #[uniffi::constructor]
    pub fn new(
        name: String,
        fps: FfiFrameRate,
        cache_dir: Option<String>,
    ) -> Result<Arc<Self>, FfiError> {
        let cache = open_opt_cache(cache_dir)?;
        Ok(Arc::new(Self {
            project: Mutex::new(Project::new(name, fps.into())),
            cache,
            cancel_flag: AtomicBool::new(false),
        }))
    }

    #[uniffi::constructor]
    pub fn open_project(
        project_path: String,
        cache_dir: Option<String>,
    ) -> Result<Arc<Self>, FfiError> {
        let project = Project::load_from_file(Path::new(&project_path)).map_err(|e| {
            FfiError::Io {
                message: e.to_string(),
            }
        })?;
        let cache = open_opt_cache(cache_dir)?;
        Ok(Arc::new(Self {
            project: Mutex::new(project),
            cache,
            cancel_flag: AtomicBool::new(false),
        }))
    }

    /// Instant (< 100 ms) import of `.otio`, `.fcpxml`, `.fcpxmld` bundle, or `.xml` timelines.
    /// Preserves original XML/OTIO start timecodes & trim points without blocking on full disk probing.
    #[uniffi::constructor]
    pub fn import_timeline(
        timeline_path: String,
        cache_dir: Option<String>,
    ) -> Result<Arc<Self>, FfiError> {
        let project = parse_timeline_file(Path::new(&timeline_path)).map_err(|e| {
            FfiError::Interchange {
                message: e.to_string(),
            }
        })?;
        let cache = open_opt_cache(cache_dir)?;
        Ok(Arc::new(Self {
            project: Mutex::new(project),
            cache,
            cancel_flag: AtomicBool::new(false),
        }))
    }

    /// Backwards-compatible alias for `import_timeline`.
    #[uniffi::constructor]
    pub fn import_fcpxml(
        fcpxml_path: String,
        cache_dir: Option<String>,
    ) -> Result<Arc<Self>, FfiError> {
        Self::import_timeline(fcpxml_path, cache_dir)
    }

    /// Import a timeline parsed from a binary `.aaf` file (`AafExportPlan` JSON emitted by `aaf_importer.py`).
    #[uniffi::constructor]
    pub fn import_aaf_json(
        aaf_plan_json: String,
        cache_dir: Option<String>,
    ) -> Result<Arc<Self>, FfiError> {
        let project = project_from_aaf_import_json(&aaf_plan_json).map_err(|e| {
            FfiError::Interchange {
                message: e.to_string(),
            }
        })?;
        let cache = open_opt_cache(cache_dir)?;
        Ok(Arc::new(Self {
            project: Mutex::new(project),
            cache,
            cancel_flag: AtomicBool::new(false),
        }))
    }

    pub fn save_project(&self, project_path: String) -> Result<(), FfiError> {
        let guard = self.project.lock().unwrap();
        guard
            .save_to_file(Path::new(&project_path))
            .map_err(|e| FfiError::Io {
                message: e.to_string(),
            })
    }

    pub fn set_timeline_fps(&self, fps: FfiFrameRate) {
        let mut guard = self.project.lock().unwrap();
        guard.timeline_fps = fps.into();
    }

    pub fn add_track(&self, name: String, kind: FfiTrackKind) -> u32 {
        let mut guard = self.project.lock().unwrap();
        guard.add_track(name, kind.into()).0
    }

    pub fn set_track_mute_scratch(&self, track_id: u32, muted: bool) -> Result<(), FfiError> {
        let mut guard = self.project.lock().unwrap();
        let track = guard
            .tracks
            .get_mut(track_id as usize)
            .ok_or_else(|| FfiError::InvalidArgument {
                message: format!("Unknown track_id {track_id}"),
            })?;
        track.mute_scratch_audio_on_export = muted;
        Ok(())
    }

    pub fn add_clip_with_decoder(
        &self,
        track_id: u32,
        file_path: String,
        decoder: Box<dyn ForeignMediaDecoder>,
    ) -> Result<u32, FfiError> {
        let path = Path::new(&file_path);
        let meta: MediaMetadata = decoder.probe(file_path.clone())?.into();
        let hash = compute_file_content_hash(path)?;
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or(file_path);

        let mut guard = self.project.lock().unwrap();
        if (track_id as usize) >= guard.tracks.len() {
            return Err(FfiError::InvalidArgument {
                message: format!("Unknown track_id {track_id}"),
            });
        }
        let cid = guard.add_clip(TrackId(track_id), name, meta, hash);
        Ok(cid.0)
    }

    /// Re-probe imported timeline clips in parallel (deduplicated by unique path)
    /// via the native decoder and compute fast 128 KB BLAKE3 content hashes,
    /// always preserving original XML/OTIO `start_timecode` and `frame_rate` first.
    pub fn refresh_imported_clips(
        &self,
        decoder: Box<dyn ForeignMediaDecoder>,
    ) -> Result<u32, FfiError> {
        let adapter = DecoderAdapter { inner: decoder };
        let mut guard = self.project.lock().unwrap();
        Ok(refresh_unprobed_clips_inner(&mut guard, &adapter, true))
    }

    pub fn set_clip_offset(&self, clip_id: u32, offset_seconds: f64) -> Result<(), FfiError> {
        let mut guard = self.project.lock().unwrap();
        let clip = guard
            .clips
            .get_mut(clip_id as usize)
            .ok_or_else(|| FfiError::InvalidArgument {
                message: format!("Unknown clip_id {clip_id}"),
            })?;
        clip.timeline_offset_seconds = offset_seconds.max(0.0);
        Ok(())
    }

    pub fn set_clip_locked(&self, clip_id: u32, locked: bool) -> Result<(), FfiError> {
        let mut guard = self.project.lock().unwrap();
        let clip = guard
            .clips
            .get_mut(clip_id as usize)
            .ok_or_else(|| FfiError::InvalidArgument {
                message: format!("Unknown clip_id {clip_id}"),
            })?;
        clip.locked = locked;
        if locked {
            clip.status = SyncStatus::Locked;
        }
        Ok(())
    }

    pub fn cancel_sync(&self) {
        self.cancel_flag.store(true, Ordering::Relaxed);
    }

    pub fn run_sync(
        &self,
        decoder: Box<dyn ForeignMediaDecoder>,
        progress: Option<Box<dyn ForeignProgressListener>>,
    ) -> Result<FfiSyncMetrics, FfiError> {
        self.cancel_flag.store(false, Ordering::Relaxed);
        let adapter = DecoderAdapter { inner: decoder };
        let engine = SyncEngine::new(self.cache.clone());

        // Snapshot project briefly so the Main Thread is never blocked on `self.project`
        // mutex while multi-second/multi-minute audio decoding & sync runs.
        let mut working = {
            let guard = self.project.lock().unwrap();
            guard.clone()
        };

        // Lazily compute real BLAKE3 hashes & missing file metadata on-the-fly for instantly-opened
        // timelines while preserving original XML/OTIO start_timecode first.
        let _ = refresh_unprobed_clips_inner(&mut working, &adapter, false);

        let res = engine.sync_project(&mut working, &adapter, &self.cancel_flag, |p: SyncProgress| {
            if let Some(listener) = &progress {
                listener.on_progress(FfiSyncProgress {
                    phase: match p.phase {
                        SyncPhase::Ingesting => FfiSyncPhase::Ingesting,
                        SyncPhase::Indexing => FfiSyncPhase::Indexing,
                        SyncPhase::FineAligning => FfiSyncPhase::FineAligning,
                        SyncPhase::Rescuing => FfiSyncPhase::Rescuing,
                        SyncPhase::Solving => FfiSyncPhase::Solving,
                        SyncPhase::Complete => FfiSyncPhase::Complete,
                    },
                    completed: p.completed as u32,
                    total: p.total as u32,
                });
            }
        });

        match res {
            Ok(metrics) => {
                let mut guard = self.project.lock().unwrap();
                // Preserve any non-sync metadata edits made while sync ran
                let current_name = guard.name.clone();
                let current_ui_state = guard.ui_state_json.clone();
                let current_mutes: Vec<(TrackId, bool)> = guard
                    .tracks
                    .iter()
                    .map(|t| (t.id, t.mute_scratch_audio_on_export))
                    .collect();

                working.name = current_name;
                working.ui_state_json = current_ui_state;
                for (tid, muted) in current_mutes {
                    if let Some(track) = working.tracks.iter_mut().find(|t| t.id == tid) {
                        track.mute_scratch_audio_on_export = muted;
                    }
                }
                *guard = working;
                Ok(metrics.into())
            }
            Err(sync_engine::SyncError::Cancelled) => Err(FfiError::Cancelled),
            Err(e) => Err(FfiError::Sync {
                message: e.to_string(),
            }),
        }
    }

    pub fn snapshot(&self) -> FfiProjectSnapshot {
        let guard = self.project.lock().unwrap();
        let tm = &guard.timeline_metadata;
        FfiProjectSnapshot {
            name: guard.name.clone(),
            timeline_fps: guard.timeline_fps.into(),
            tracks: guard.tracks.iter().map(Into::into).collect(),
            clips: guard.clips.iter().map(Into::into).collect(),
            islands: guard.islands.iter().map(Into::into).collect(),
            width: tm.width,
            height: tm.height,
            start_timecode_seconds: tm.start_timecode_seconds,
            drop_frame: tm.drop_frame,
            audio_sample_rate: tm.audio_sample_rate,
            pixel_aspect_ratio: tm.pixel_aspect_ratio.clone(),
            imported_format: tm.imported_format.map(Into::into),
            imported_format_version: tm.imported_format_version.clone(),
        }
    }

    /// Run centralized pre-export validation checks for the target format (`"xmeml"`, `"fcpxml"`, `"otio"`, `"aaf"`).
    pub fn validate_export_preflight(&self, format: String) -> FfiExportValidationReport {
        let kind = match format.to_ascii_lowercase().as_str() {
            "xmeml" | "xml" => ExportFormatKind::Xmeml,
            "fcpxmld" => ExportFormatKind::FcpxmldBundle,
            "fcpxml" => ExportFormatKind::Fcpxml,
            "otio" => ExportFormatKind::Otio,
            "aaf" => ExportFormatKind::Aaf,
            _ => ExportFormatKind::Xmeml,
        };
        let guard = self.project.lock().unwrap();
        let report = validate_project_for_export(&guard, kind);
        FfiExportValidationReport {
            has_errors: report.has_errors(),
            error_count: report.error_count() as u32,
            warning_count: report.warning_count() as u32,
            summary: report.summary(),
            issues: report
                .issues
                .into_iter()
                .map(|i| FfiValidationIssue {
                    severity: match i.severity {
                        ValidationSeverity::Info => FfiValidationSeverity::Info,
                        ValidationSeverity::Warning => FfiValidationSeverity::Warning,
                        ValidationSeverity::Error => FfiValidationSeverity::Error,
                    },
                    code: i.code.to_string(),
                    message: i.message,
                })
                .collect(),
        }
    }

    pub fn load_waveform_mipmaps(&self, clip_id: u32) -> Result<Option<FfiWaveformMipmaps>, FfiError> {
        let Some(cache) = &self.cache else {
            return Ok(None);
        };
        let (hash, sr) = {
            let guard = self.project.lock().unwrap();
            let clip = guard
                .clips
                .get(clip_id as usize)
                .ok_or_else(|| FfiError::InvalidArgument {
                    message: format!("Unknown clip_id {clip_id}"),
                })?;
            (clip.content_hash.clone(), guard.config.analysis_sample_rate)
        };
        let mm = cache.get_mipmaps(&hash, sr).map_err(|e| FfiError::Io {
            message: e.to_string(),
        })?;
        Ok(mm.map(Into::into))
    }

    pub fn export_fcpxml_to_file(
        &self,
        out_path: String,
        opts: FfiFcpXmlExportOptions,
    ) -> Result<(), FfiError> {
        let dest = Path::new(&out_path);
        let is_bundle = dest
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| e.eq_ignore_ascii_case("fcpxmld"))
            .unwrap_or(false);
        let format_kind = if is_bundle {
            ExportFormatKind::FcpxmldBundle
        } else {
            ExportFormatKind::Fcpxml
        };

        let guard = self.project.lock().unwrap();
        let mut prepared = prepare_project_for_export(
            &guard,
            self.cache.as_ref(),
            opts.cleanup.into(),
            dest.parent(),
        );
        prepared.timeline_metadata.width = Some(opts.width);
        prepared.timeline_metadata.height = Some(opts.height);
        prepared.timeline_metadata.start_timecode_seconds = Some(opts.start_timecode_seconds);
        prepared.timeline_metadata.drop_frame = Some(opts.drop_frame);

        let pre = validate_project_for_export(&prepared, format_kind);
        if let Some(err) = pre.first_error() {
            return Err(FfiError::Interchange {
                message: format!("Pre-export validation failed: {err}"),
            });
        }

        let tl_mode: FcpXmlTimelineMode = opts.timeline_mode.into();
        // Guarantee drift correction is never applied twice: if AutoSplitAtSilence or AutoBakeWav
        // already handled drift in `prepare_project_for_export`, disable FCPXML <timeMap> stretch.
        let effective_timemap_drift =
            opts.apply_drift_correction && opts.cleanup.drift_export_mode == FfiDriftExportMode::Off;
        let xml = export_fcpxml(
            &prepared,
            &FcpXmlExportOptions {
                version: opts.version.into(),
                event_name: opts.event_name,
                width: opts.width,
                height: opts.height,
                start_timecode_seconds: opts.start_timecode_seconds,
                drop_frame: opts.drop_frame,
                timeline_mode: tl_mode,
                apply_drift_correction: effective_timemap_drift,
                include_island_markers: opts.include_island_markers,
                include_drift_markers: opts.include_drift_markers,
                include_unmatched_markers: opts.include_unmatched_markers,
                unmatched_mode: UnmatchedExportMode::KeepOnTrack,
                primary_video_track_id: opts.primary_video_track_id.map(TrackId),
                master_audio_track_id: opts.master_audio_track_id.map(TrackId),
            },
        )
        .map_err(|e| FfiError::Interchange {
            message: e.to_string(),
        })?;

        let post = validate_fcpxml_output(format_kind, &xml, &prepared, tl_mode);
        if let Some(err) = post.first_error() {
            return Err(FfiError::Interchange {
                message: format!("Export validation failed (existing file preserved): {err}"),
            });
        }

        if is_bundle {
            atomic_write_fcpxmld_bundle(dest, &xml)
        } else {
            atomic_write_string(dest, &xml)
        }
        .map_err(|e| FfiError::Interchange {
            message: e.to_string(),
        })?;
        Ok(())
    }

    /// Export an OpenTimelineIO (`.otio`, `Timeline.1` / `Clip.2`) timeline with validation & atomic write.
    pub fn export_otio_to_file(
        &self,
        out_path: String,
        start_timecode_seconds: f64,
        include_markers: bool,
        cleanup: FfiExportCleanupOptions,
    ) -> Result<(), FfiError> {
        let dest = Path::new(&out_path);
        let guard = self.project.lock().unwrap();
        let prepared = prepare_project_for_export(
            &guard,
            self.cache.as_ref(),
            cleanup.into(),
            dest.parent(),
        );
        let pre = validate_project_for_export(&prepared, ExportFormatKind::Otio);
        if let Some(err) = pre.first_error() {
            return Err(FfiError::Interchange {
                message: format!("Pre-export validation failed: {err}"),
            });
        }
        let otio_json = export_otio(
            &prepared,
            &OtioExportOptions {
                start_timecode_seconds,
                include_markers,
                unmatched_mode: UnmatchedExportMode::KeepOnTrack,
            },
        )
        .map_err(|e| FfiError::Interchange {
            message: e.to_string(),
        })?;
        let post = validate_exported_output(ExportFormatKind::Otio, &otio_json, &prepared);
        if let Some(err) = post.first_error() {
            return Err(FfiError::Interchange {
                message: format!("Export validation failed (existing file preserved): {err}"),
            });
        }
        atomic_write_string(dest, &otio_json).map_err(|e| FfiError::Interchange {
            message: e.to_string(),
        })?;
        Ok(())
    }

    /// Export a Final Cut Pro 7 XML (`<xmeml version="5">`, `.xml`) with validation & atomic write.
    pub fn export_xmeml_to_file(
        &self,
        out_path: String,
        width: u32,
        height: u32,
        start_timecode_seconds: f64,
        drop_frame: bool,
        cleanup: FfiExportCleanupOptions,
    ) -> Result<(), FfiError> {
        let dest = Path::new(&out_path);
        let guard = self.project.lock().unwrap();
        let mut prepared = prepare_project_for_export(
            &guard,
            self.cache.as_ref(),
            cleanup.into(),
            dest.parent(),
        );
        prepared.timeline_metadata.width = Some(width);
        prepared.timeline_metadata.height = Some(height);
        prepared.timeline_metadata.start_timecode_seconds = Some(start_timecode_seconds);
        prepared.timeline_metadata.drop_frame = Some(drop_frame);

        let pre = validate_project_for_export(&prepared, ExportFormatKind::Xmeml);
        if let Some(err) = pre.first_error() {
            return Err(FfiError::Interchange {
                message: format!("Pre-export validation failed: {err}"),
            });
        }
        let mut xopts = XmemlExportOptions::from_project(&prepared);
        xopts.width = width;
        xopts.height = height;
        xopts.start_timecode_seconds = start_timecode_seconds;
        xopts.drop_frame = drop_frame;
        xopts.unmatched_mode = UnmatchedExportMode::KeepOnTrack;
        let xml = export_xmeml(&prepared, &xopts).map_err(|e| FfiError::Interchange {
            message: e.to_string(),
        })?;
        let post = validate_exported_output(ExportFormatKind::Xmeml, &xml, &prepared);
        if let Some(err) = post.first_error() {
            return Err(FfiError::Interchange {
                message: format!("Export validation failed (existing file preserved): {err}"),
            });
        }
        atomic_write_string(dest, &xml).map_err(|e| FfiError::Interchange {
            message: e.to_string(),
        })?;
        Ok(())
    }

    /// Bake a sinc-resampled, drift-corrected 32-bit float WAV for a WAV clip carrying a drift warning.
    pub fn conform_drifted_wav_to_file(
        &self,
        clip_id: u32,
        out_path: String,
    ) -> Result<(), FfiError> {
        let (in_path, ppm) = {
            let guard = self.project.lock().unwrap();
            let clip = guard
                .clips
                .get(clip_id as usize)
                .ok_or_else(|| FfiError::InvalidArgument {
                    message: format!("Invalid clip id {clip_id}"),
                })?;
            let dw = clip.drift_warning.ok_or_else(|| FfiError::InvalidArgument {
                message: format!("Clip '{}' has no clock drift warning to conform", clip.name),
            })?;
            (clip.media.path.clone(), dw.ppm)
        };
        conform_drifted_wav(&in_path, Path::new(&out_path), ppm).map_err(|e| FfiError::Decode {
            message: e.to_string(),
        })
    }

    pub fn has_amwa_aaf_sdk(&self) -> bool {
        has_amwa_aaf_sdk()
    }

    pub fn export_aaf_plan_to_file(
        &self,
        out_path: String,
        include_video: bool,
        cleanup: FfiExportCleanupOptions,
    ) -> Result<(), FfiError> {
        let guard = self.project.lock().unwrap();
        let prepared = prepare_project_for_export(
            &guard,
            self.cache.as_ref(),
            cleanup.into(),
            Path::new(&out_path).parent(),
        );
        let plan = build_aaf_export_plan(
            &prepared,
            &AafExportOptions {
                include_video_tracks: include_video,
                unmatched_mode: UnmatchedExportMode::KeepOnTrack,
                ..Default::default()
            },
        );
        validate_aaf_plan_native(&plan).map_err(|e| FfiError::Interchange {
            message: e.to_string(),
        })?;
        plan.write_plan_json(Path::new(&out_path))
            .map_err(|e| FfiError::Interchange {
                message: e.to_string(),
            })
    }

    pub fn export_linked_aaf_to_file(
        &self,
        out_path: String,
        include_video: bool,
        cleanup: FfiExportCleanupOptions,
    ) -> Result<(), FfiError> {
        let guard = self.project.lock().unwrap();
        let prepared = prepare_project_for_export(
            &guard,
            self.cache.as_ref(),
            cleanup.into(),
            Path::new(&out_path).parent(),
        );
        let plan = build_aaf_export_plan(
            &prepared,
            &AafExportOptions {
                include_video_tracks: include_video,
                unmatched_mode: UnmatchedExportMode::KeepOnTrack,
                ..Default::default()
            },
        );
        export_linked_aaf_native(&plan, Path::new(&out_path)).map_err(|e| {
            FfiError::Interchange {
                message: e.to_string(),
            }
        })
    }

    pub fn set_project_name(&self, name: String) {
        let mut guard = self.project.lock().unwrap();
        if !name.trim().is_empty() {
            guard.name = name;
        }
    }

    pub fn get_sync_mode(&self) -> FfiSyncMode {
        let guard = self.project.lock().unwrap();
        guard.config.sync_mode.into()
    }

    pub fn set_sync_mode(&self, mode: FfiSyncMode) {
        let mut guard = self.project.lock().unwrap();
        guard.config.sync_mode = mode.into();
    }

    pub fn get_timecode_sync_policy(&self) -> FfiTimecodeSyncPolicy {
        let guard = self.project.lock().unwrap();
        guard.config.timecode_sync_policy.into()
    }

    pub fn set_timecode_sync_policy(&self, policy: FfiTimecodeSyncPolicy) {
        let mut guard = self.project.lock().unwrap();
        guard.config.timecode_sync_policy = policy.into();
    }

    pub fn get_clip_order_policy(&self) -> FfiClipOrderPolicy {
        let guard = self.project.lock().unwrap();
        guard.config.clip_order_policy.into()
    }

    pub fn set_clip_order_policy(&self, policy: FfiClipOrderPolicy) {
        let mut guard = self.project.lock().unwrap();
        guard.config.clip_order_policy = policy.into();
    }

    /// Lay out every track's clips side-by-side chronologically.
    pub fn layout_tracks_chronologically(&self, gap_seconds: f64) {
        let mut guard = self.project.lock().unwrap();
        guard.layout_tracks_chronologically(gap_seconds);
    }

    /// Reset all clips back to `Pending` pre-sync state while preserving tracks and imported media.
    pub fn reset_sync(&self) {
        let mut guard = self.project.lock().unwrap();
        guard.reset_sync();
    }

    pub fn rename_track(&self, track_id: u32, new_name: String) -> Result<(), FfiError> {
        let trimmed = new_name.trim();
        if trimmed.is_empty() {
            return Err(FfiError::InvalidArgument {
                message: "Track name cannot be empty".to_string(),
            });
        }
        let mut guard = self.project.lock().unwrap();
        let track = guard
            .tracks
            .get_mut(track_id as usize)
            .ok_or_else(|| FfiError::InvalidArgument {
                message: format!("Unknown track_id {track_id}"),
            })?;
        track.name = trimmed.to_string();
        Ok(())
    }

    pub fn swap_tracks(&self, track_a: u32, track_b: u32) -> Result<(), FfiError> {
        let mut guard = self.project.lock().unwrap();
        if !guard.swap_tracks(track_a as usize, track_b as usize) {
            return Err(FfiError::InvalidArgument {
                message: format!("Cannot swap tracks {track_a} and {track_b}"),
            });
        }
        Ok(())
    }

    pub fn delete_track(&self, track_id: u32) -> Result<(), FfiError> {
        let mut guard = self.project.lock().unwrap();
        if !guard.delete_track(track_id as usize) {
            return Err(FfiError::InvalidArgument {
                message: format!("Unknown track_id {track_id}"),
            });
        }
        Ok(())
    }

    /// Merge all clips from `source_track_id` into `target_track_id` and remove `source_track_id`.
    pub fn merge_tracks(
        &self,
        source_track_id: u32,
        target_track_id: u32,
    ) -> Result<(), FfiError> {
        let mut guard = self.project.lock().unwrap();
        if !guard.merge_tracks(source_track_id as usize, target_track_id as usize) {
            return Err(FfiError::InvalidArgument {
                message: format!(
                    "Cannot merge track {source_track_id} into track {target_track_id}"
                ),
            });
        }
        Ok(())
    }

    /// Remove a single clip by ID and compact remaining clip/island references cleanly.
    pub fn remove_clip(&self, clip_id: u32) -> Result<(), FfiError> {
        let mut guard = self.project.lock().unwrap();
        if !guard.remove_clip(clip_id as usize) {
            return Err(FfiError::InvalidArgument {
                message: format!("Unknown clip_id {clip_id}"),
            });
        }
        Ok(())
    }

    /// Update timeline resolution, frame rate, drop-frame flag, and start timecode
    /// (used by the clickable top-bar subtitle popover on direct-media shoots).
    pub fn set_timeline_metadata(
        &self,
        width: u32,
        height: u32,
        fps: FfiFrameRate,
        drop_frame: bool,
        start_timecode_seconds: f64,
    ) {
        let mut guard = self.project.lock().unwrap();
        guard.timeline_fps = fps.into();
        if width > 0 && height > 0 {
            guard.timeline_metadata.width = Some(width);
            guard.timeline_metadata.height = Some(height);
        }
        guard.timeline_metadata.drop_frame = Some(drop_frame);
        guard.timeline_metadata.start_timecode_seconds = Some(start_timecode_seconds.max(0.0));
        // Re-classify mixed-FPS clips against the newly selected timeline FPS
        guard.infer_direct_media_timeline_defaults(true);
    }

    /// Returns true if the project contains any `Pending` clips (e.g., newly dropped Camera 4
    /// appended to an already-synchronized project, triggering Auto-Incremental Sync).
    pub fn has_pending_clips(&self) -> bool {
        let guard = self.project.lock().unwrap();
        guard
            .clips
            .iter()
            .any(|c| matches!(c.status, SyncStatus::Pending))
    }

    /// High-speed batch direct-media import for whole-shoot camera folders and loose files:
    /// - Canonical-path deduplication (skips re-dropped files while preserving identical Sony
    ///   filenames in distinct camera folders).
    /// - Persistent disk probe cache keyed by BLAKE3(`canonical_path|file_size|mtime_nanos`)
    ///   so re-dropping 500+ raw files completes in `< 50 ms` with zero media re-reads.
    /// - Parallel probing via Rayon with cancellation support and live progress reporting.
    /// - Auto-infers smart base cinema/broadcast FPS, max display resolution, sample rate,
    ///   and `01:00:00:00` start timecode for direct-media shoots, without disturbing existing
    ///   synced/locked clip offsets when appending additional cameras later.
    pub fn batch_import_media_tracks(
        &self,
        batches: Vec<FfiMediaTrackBatch>,
        decoder: Box<dyn ForeignMediaDecoder>,
        progress: Option<Box<dyn ForeignProgressListener>>,
        preserve_manual_timeline_settings: bool,
    ) -> Result<FfiBatchImportReport, FfiError> {
        use rayon::prelude::*;
        use std::sync::atomic::AtomicU32;
        use std::time::UNIX_EPOCH;

        self.cancel_flag.store(false, Ordering::Relaxed);
        let adapter = DecoderAdapter { inner: decoder };

        // Snapshot existing canonical paths so accidental duplicate drops are skipped cleanly
        let (existing_paths, already_has_synced) = {
            let guard = self.project.lock().unwrap();
            let mut set: HashSet<String> = HashSet::with_capacity(guard.clips.len());
            for c in &guard.clips {
                set.insert(canonical_path_key(&c.media.path));
            }
            let has_synced = guard
                .clips
                .iter()
                .any(|c| matches!(c.status, SyncStatus::Synced { .. } | SyncStatus::Locked));
            (set, has_synced)
        };

        // Flatten unique new files across all incoming track batches while preserving order
        struct ProbeJob {
            batch_idx: usize,
            raw_path: String,
            canon_key: String,
            probe_cache_key: Option<String>,
        }

        let mut seen_in_drop: HashSet<String> = HashSet::new();
        let mut jobs: Vec<ProbeJob> = Vec::new();
        let mut skipped_duplicates: u32 = 0;

        for (batch_idx, batch) in batches.iter().enumerate() {
            for raw_path in &batch.file_paths {
                let p = Path::new(raw_path);
                let canon_key = canonical_path_key(p);
                if existing_paths.contains(&canon_key) || !seen_in_drop.insert(canon_key.clone()) {
                    skipped_duplicates += 1;
                    continue;
                }
                let probe_cache_key = fs::metadata(p).ok().map(|md| {
                    let size = md.len();
                    let mtime_ns = md
                        .modified()
                        .ok()
                        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                        .map(|d| d.as_nanos())
                        .unwrap_or(0);
                    let raw = format!("v1|{canon_key}|{size}|{mtime_ns}");
                    sync_cache::compute_bytes_hash(raw.as_bytes())
                });
                jobs.push(ProbeJob {
                    batch_idx,
                    raw_path: raw_path.clone(),
                    canon_key,
                    probe_cache_key,
                });
            }
        }

        let total = jobs.len() as u32;
        if total == 0 {
            return Ok(FfiBatchImportReport {
                added_clips: 0,
                skipped_duplicates,
                failed_files: 0,
                probe_cache_hits: 0,
                tracks_created: 0,
            });
        }

        if let Some(cb) = progress.as_ref() {
            cb.on_progress(FfiSyncProgress {
                phase: FfiSyncPhase::Ingesting,
                completed: 0,
                total,
            });
        }

        struct ProbedItem {
            batch_idx: usize,
            meta: MediaMetadata,
            content_hash: String,
        }

        let done_counter = AtomicU32::new(0);
        let cache_hit_counter = AtomicU32::new(0);
        let failed_counter = AtomicU32::new(0);
        let cache_ref = self.cache.as_ref();
        let cancel_ref = &self.cancel_flag;

        let probed: Result<Vec<Option<ProbedItem>>, FfiError> = jobs
            .par_iter()
            .map(|job| {
                if cancel_ref.load(Ordering::Relaxed) {
                    return Err(FfiError::Cancelled);
                }
                let p = Path::new(&job.raw_path);

                // 1) Try persistent disk probe cache first (< 0.1 ms, zero media header open)
                let mut meta_opt: Option<MediaMetadata> = None;
                if let (Some(cache), Some(pk)) = (cache_ref, job.probe_cache_key.as_ref()) {
                    if let Ok(Some(bytes)) = cache.get_probe_blob(pk) {
                        if let Ok(mut cached_meta) = serde_json::from_slice::<MediaMetadata>(&bytes)
                        {
                            cached_meta.path = PathBuf::from(&job.raw_path);
                            meta_opt = Some(cached_meta);
                            cache_hit_counter.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                }

                // 2) Cache miss -> probe via native AVFoundation / MXF / Symphonia / FFmpeg decoder
                let meta = match meta_opt {
                    Some(m) => m,
                    None => match adapter.probe(p) {
                        Ok(mut m) => {
                            if m.path.as_os_str().is_empty() {
                                m.path = PathBuf::from(&job.raw_path);
                            }
                            if let (Some(cache), Some(pk)) =
                                (cache_ref, job.probe_cache_key.as_ref())
                            {
                                if let Ok(json_bytes) = serde_json::to_vec(&m) {
                                    let _ = cache.put_probe_blob(pk, &json_bytes);
                                }
                            }
                            m
                        }
                        Err(_) => {
                            failed_counter.fetch_add(1, Ordering::Relaxed);
                            let done = done_counter.fetch_add(1, Ordering::Relaxed) + 1;
                            if let Some(cb) = progress.as_ref() {
                                cb.on_progress(FfiSyncProgress {
                                    phase: FfiSyncPhase::Ingesting,
                                    completed: done,
                                    total,
                                });
                            }
                            return Ok(None);
                        }
                    },
                };

                let content_hash = compute_file_content_hash(p)
                    .unwrap_or_else(|_| sync_cache::compute_bytes_hash(job.canon_key.as_bytes()));

                let done = done_counter.fetch_add(1, Ordering::Relaxed) + 1;
                if let Some(cb) = progress.as_ref() {
                    cb.on_progress(FfiSyncProgress {
                        phase: FfiSyncPhase::Ingesting,
                        completed: done,
                        total,
                    });
                }

                Ok(Some(ProbedItem {
                    batch_idx: job.batch_idx,
                    meta,
                    content_hash,
                }))
            })
            .collect();

        let probed_items: Vec<ProbedItem> = probed?.into_iter().flatten().collect();

        // Group successful probes back by batch_idx in original order
        let mut by_batch: Vec<Vec<ProbedItem>> = (0..batches.len()).map(|_| Vec::new()).collect();
        for item in probed_items {
            by_batch[item.batch_idx].push(item);
        }

        let mut added_clips: u32 = 0;
        let mut tracks_created: u32 = 0;
        let mut touched_track_ids: Vec<TrackId> = Vec::new();

        {
            let mut guard = self.project.lock().unwrap();
            let was_empty = guard.clips.is_empty();

            for (batch_idx, items) in by_batch.into_iter().enumerate() {
                if items.is_empty() {
                    continue;
                }
                let batch = &batches[batch_idx];
                let batch_kind: TrackKind = batch.kind.into();
                let norm_batch_name: String = batch
                    .track_name
                    .trim()
                    .to_lowercase()
                    .replace(['_', '-'], " ")
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ");
                let track_id = if let Some(existing_tid) = batch.target_track_id {
                    if (existing_tid as usize) < guard.tracks.len() {
                        TrackId(existing_tid)
                    } else {
                        tracks_created += 1;
                        guard.add_track(batch.track_name.clone(), batch_kind)
                    }
                } else if let Some(matched) = guard.tracks.iter().find(|t| {
                    if t.kind != batch_kind {
                        return false;
                    }
                    let existing_norm: String = t
                        .name
                        .trim()
                        .to_lowercase()
                        .replace(['_', '-'], " ")
                        .split_whitespace()
                        .collect::<Vec<_>>()
                        .join(" ");
                    !norm_batch_name.is_empty() && existing_norm == norm_batch_name
                }) {
                    matched.id
                } else {
                    tracks_created += 1;
                    guard.add_track(batch.track_name.clone(), batch_kind)
                };
                if !touched_track_ids.contains(&track_id) {
                    touched_track_ids.push(track_id);
                }

                for item in items {
                    let clip_name = item
                        .meta
                        .path
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_else(|| "Untitled".to_string());
                    guard.add_clip(track_id, clip_name, item.meta, item.content_hash);
                    added_clips += 1;
                }
            }

            // Smart Direct-Media defaults (base cinema FPS, max resolution, 01:00:00:00 start TC,
            // mixed-FPS retiming classification) — preserves manual settings if user edited them
            // or if this project originated from an imported XML/FCPXML/OTIO/AAF timeline.
            let is_xml_origin = matches!(
                guard.timeline_metadata.imported_format,
                Some(
                    sync_model::ImportedTimelineFormat::Xmeml
                        | sync_model::ImportedTimelineFormat::Fcpxml
                        | sync_model::ImportedTimelineFormat::FcpxmldBundle
                        | sync_model::ImportedTimelineFormat::Otio
                        | sync_model::ImportedTimelineFormat::Aaf
                )
            );
            guard.infer_direct_media_timeline_defaults(
                preserve_manual_timeline_settings || is_xml_origin,
            );

            // Lay out newly added tracks chronologically without disturbing already-synced clips
            if was_empty || !already_has_synced {
                guard.layout_tracks_chronologically(0.5);
            } else {
                for tid in touched_track_ids {
                    let mut anchor_end = 0.0f64;
                    let mut pending_indices: Vec<usize> = Vec::new();
                    for (idx, c) in guard.clips.iter().enumerate() {
                        if c.track_id != tid {
                            continue;
                        }
                        if matches!(c.status, SyncStatus::Pending) {
                            pending_indices.push(idx);
                        } else {
                            anchor_end = anchor_end.max(c.timeline_end_seconds());
                        }
                    }
                    pending_indices.sort_by(|&a, &b| {
                        let ca = &guard.clips[a];
                        let cb = &guard.clips[b];
                        ca.media
                            .creation_timestamp_unix
                            .unwrap_or(i64::MAX)
                            .cmp(&cb.media.creation_timestamp_unix.unwrap_or(i64::MAX))
                            .then_with(|| ca.name.cmp(&cb.name))
                    });
                    let mut cursor = if anchor_end > 0.0 {
                        anchor_end + 1.0
                    } else {
                        0.0
                    };
                    for idx in pending_indices {
                        guard.clips[idx].timeline_offset_seconds = cursor;
                        cursor += guard.clips[idx].active_duration_seconds().max(0.1) + 0.5;
                    }
                }
            }
        }

        Ok(FfiBatchImportReport {
            added_clips,
            skipped_duplicates,
            failed_files: failed_counter.load(Ordering::Relaxed),
            probe_cache_hits: cache_hit_counter.load(Ordering::Relaxed),
            tracks_created,
        })
    }

    pub fn set_track_clips_locked(&self, track_id: u32, locked: bool) -> Result<u32, FfiError> {
        let mut guard = self.project.lock().unwrap();
        if (track_id as usize) >= guard.tracks.len() {
            return Err(FfiError::InvalidArgument {
                message: format!("Unknown track_id {track_id}"),
            });
        }
        let mut count = 0u32;
        for clip in &mut guard.clips {
            if clip.track_id == TrackId(track_id) {
                clip.locked = locked;
                if locked {
                    clip.status = SyncStatus::Locked;
                } else if matches!(clip.status, SyncStatus::Locked) {
                    clip.status = SyncStatus::Synced {
                        confidence: SyncConfidence::High,
                        z_score: 0.0,
                    };
                }
                count += 1;
            }
        }
        Ok(count)
    }

    pub fn set_all_camera_tracks_mute_scratch(&self, muted: bool) {
        let mut guard = self.project.lock().unwrap();
        for track in &mut guard.tracks {
            if track.kind == TrackKind::Camera {
                track.mute_scratch_audio_on_export = muted;
            }
        }
    }

    pub fn get_ui_state_json(&self) -> Option<String> {
        let guard = self.project.lock().unwrap();
        guard.ui_state_json.clone()
    }

    pub fn set_ui_state_json(&self, json: Option<String>) {
        let mut guard = self.project.lock().unwrap();
        guard.ui_state_json = json;
    }

    pub fn serialize_project_json(&self) -> Result<String, FfiError> {
        let guard = self.project.lock().unwrap();
        serde_json::to_string(&*guard).map_err(|e| FfiError::Io {
            message: e.to_string(),
        })
    }

    pub fn restore_project_json(&self, json: String) -> Result<(), FfiError> {
        let parsed: Project = serde_json::from_str(&json).map_err(|e| FfiError::Io {
            message: e.to_string(),
        })?;
        let mut guard = self.project.lock().unwrap();
        *guard = parsed;
        Ok(())
    }

    /// Load cached mono PCM audio for instant zero-latency camera scratch playback in the macOS app.
    pub fn load_cached_pcm(&self, clip_id: u32) -> Result<Option<FfiCachedPcm>, FfiError> {
        let Some(cache) = &self.cache else {
            return Ok(None);
        };
        let (hash, sr) = {
            let guard = self.project.lock().unwrap();
            let clip = guard
                .clips
                .get(clip_id as usize)
                .ok_or_else(|| FfiError::InvalidArgument {
                    message: format!("Unknown clip_id {clip_id}"),
                })?;
            (clip.content_hash.clone(), guard.config.analysis_sample_rate)
        };
        let pcm = cache.get_pcm(&hash, sr).map_err(|e| FfiError::Io {
            message: e.to_string(),
        })?;
        Ok(pcm.map(|samples| FfiCachedPcm {
            sample_rate: sr,
            samples,
        }))
    }

    /// Lock every already-synchronized clip (`Matched` or `Anchored`) so a follow-up Smart Re-Sync
    /// preserves verified placements and focuses only on unmatched/unlocked clips.
    pub fn lock_verified_clips(&self) -> u32 {
        let mut guard = self.project.lock().unwrap();
        let mut locked_count = 0u32;
        for clip in &mut guard.clips {
            if matches!(clip.status, SyncStatus::Synced { .. } | SyncStatus::Locked) {
                clip.locked = true;
                locked_count += 1;
            }
        }
        locked_count
    }

    /// Recursively scan `folder_path` and relink any offline clips whose media file is missing on disk.
    /// Protects against duplicate filenames across cameras/cards (e.g. multiple Sony `C0001.MP4` files)
    /// by disambiguating via content hash, exact file size, and matching parent directory names,
    /// and refusing ambiguous ties instead of silently linking the wrong camera clip.
    pub fn relink_media_folder(&self, folder_path: String) -> Result<u32, FfiError> {
        use std::collections::HashMap;
        let root = Path::new(&folder_path);
        if !root.is_dir() {
            return Err(FfiError::InvalidArgument {
                message: format!("Not a directory: {folder_path}"),
            });
        }

        let mut by_name: HashMap<String, Vec<(PathBuf, u64)>> = HashMap::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(dir) = stack.pop() {
            let Ok(entries) = std::fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                let Ok(ft) = entry.file_type() else {
                    continue;
                };
                if ft.is_dir() {
                    if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                        if !name.starts_with('.') {
                            stack.push(path);
                        }
                    }
                } else if ft.is_file() {
                    if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                        let size = entry.metadata().map(|m| m.len()).unwrap_or(0);
                        by_name
                            .entry(name.to_ascii_lowercase())
                            .or_default()
                            .push((path, size));
                    }
                }
            }
        }

        fn trailing_parent_match_score(orig: &Path, cand: &Path) -> u32 {
            let orig_parts: Vec<String> = orig
                .parent()
                .map(|p| {
                    p.components()
                        .rev()
                        .take(3)
                        .map(|c| c.as_os_str().to_string_lossy().to_ascii_lowercase())
                        .collect()
                })
                .unwrap_or_default();
            let cand_parts: Vec<String> = cand
                .parent()
                .map(|p| {
                    p.components()
                        .rev()
                        .take(3)
                        .map(|c| c.as_os_str().to_string_lossy().to_ascii_lowercase())
                        .collect()
                })
                .unwrap_or_default();
            let mut score = 0u32;
            for (a, b) in orig_parts.iter().zip(cand_parts.iter()) {
                if a == b {
                    score += 1;
                } else {
                    break;
                }
            }
            score
        }

        let mut candidate_hash_cache: HashMap<PathBuf, Option<String>> = HashMap::new();
        let mut relinked = 0u32;
        let mut guard = self.project.lock().unwrap();
        for clip in &mut guard.clips {
            if clip.media.path.is_file() {
                continue;
            }
            let Some(fname) = clip
                .media
                .path
                .file_name()
                .and_then(|n| n.to_str())
                .map(|s| s.to_ascii_lowercase())
            else {
                continue;
            };
            let Some(candidates) = by_name.get(&fname) else {
                continue;
            };

            let chosen: Option<(&PathBuf, u64)> = if candidates.len() == 1 {
                let (p, sz) = &candidates[0];
                Some((p, *sz))
            } else {
                // Multiple candidates share the exact same filename (e.g. Sony C0001.MP4 across cards).
                // Score strictly by: (1) content hash match, (2) exact file size, (3) parent folder path match.
                let mut scored: Vec<(u32, &PathBuf, u64)> = Vec::with_capacity(candidates.len());
                for (p, sz) in candidates {
                    let mut score = 0u32;
                    if !clip.content_hash.is_empty() {
                        let cand_hash = candidate_hash_cache
                            .entry(p.clone())
                            .or_insert_with(|| compute_file_content_hash(p).ok());
                        if cand_hash.as_deref() == Some(clip.content_hash.as_str()) {
                            score += 1000;
                        }
                    }
                    if clip.media.file_size > 0 && *sz == clip.media.file_size {
                        score += 100;
                    }
                    score += trailing_parent_match_score(&clip.media.path, p) * 10;
                    scored.push((score, p, *sz));
                }
                scored.sort_by_key(|a| std::cmp::Reverse(a.0));
                if scored.len() >= 2 && (scored[0].0 == 0 || scored[0].0 == scored[1].0) {
                    // Ambiguous tie across duplicate filenames — never silently relink the wrong camera!
                    None
                } else {
                    scored.first().map(|(_, p, sz)| (*p, *sz))
                }
            };

            if let Some((new_path, new_size)) = chosen {
                clip.media.path = new_path.clone();
                if new_size > 0 {
                    clip.media.file_size = new_size;
                }
                if let Ok(hash) = compute_file_content_hash(new_path) {
                    clip.content_hash = hash;
                }
                relinked += 1;
            }
        }
        Ok(relinked)
    }

    pub fn prune_cache(&self, max_bytes: u64) -> Result<u64, FfiError> {
        match &self.cache {
            Some(cache) => cache.prune_to_max_bytes(max_bytes).map_err(|e| FfiError::Io {
                message: e.to_string(),
            }),
            None => Ok(0),
        }
    }
}

fn open_opt_cache(cache_dir: Option<String>) -> Result<Option<DiskCache>, FfiError> {
    match cache_dir {
        Some(dir) => DiskCache::open(dir).map(Some).map_err(|e| FfiError::Io {
            message: e.to_string(),
        }),
        None => Ok(None),
    }
}

/// Lazily hash & probe clips imported from XML/OTIO/AAF (deduplicated by unique file path)
/// while ALWAYS preserving original XML/OTIO `start_timecode` and `frame_rate` first so
/// DaVinci Resolve Media Pool relinking stays 100% intact.
fn refresh_unprobed_clips_inner(
    project: &mut Project,
    decoder: &DecoderAdapter,
    force_all: bool,
) -> u32 {
    use rayon::prelude::*;
    use std::collections::HashMap;

    let mut targets: Vec<(usize, String)> = Vec::new();
    for (idx, c) in project.clips.iter().enumerate() {
        let needs_probe = force_all || c.media.file_size == 0 || c.media.duration_seconds <= 0.01;
        if needs_probe {
            targets.push((idx, c.media.path.to_string_lossy().into_owned()));
        }
    }
    if targets.is_empty() {
        return 0;
    }

    let mut unique_paths: Vec<String> = Vec::new();
    let mut path_to_unique: HashMap<String, usize> = HashMap::new();
    for (_, p) in &targets {
        if !path_to_unique.contains_key(p) {
            let u = unique_paths.len();
            path_to_unique.insert(p.clone(), u);
            unique_paths.push(p.clone());
        }
    }

    let probed: Vec<Option<(MediaMetadata, String)>> = unique_paths
        .par_iter()
        .map(|p| {
            let path = Path::new(p);
            if !path.is_file() {
                return None;
            }
            let hash = compute_file_content_hash(path).ok()?;
            let meta = decoder.probe(path).ok()?;
            Some((meta, hash))
        })
        .collect();

    let mut refreshed = 0u32;
    for (idx, p) in targets {
        if let Some(&u_idx) = path_to_unique.get(&p) {
            if let Some((ref meta, ref hash)) = probed[u_idx] {
                if let Some(clip) = project.clips.get_mut(idx) {
                    // Always preserve original XML/OTIO start_timecode when present so NLE Media Pool
                    // relinking stays intact, but NEVER let a guessed/timeline-derived FPS override
                    // reliable physical media FPS!
                    let prev_tc = clip.media.start_timecode;
                    let prev_tc_df = clip.media.start_timecode_drop_frame;
                    let prev_fps = clip.media.frame_rate;
                    let prev_fps_num = clip.media.source_fps_num;
                    let prev_fps_den = clip.media.source_fps_den;
                    let prev_prov = clip.media.source_fps_provenance;
                    let prev_dur = clip.media.duration_seconds;
                    let mut merged = meta.clone();
                    if prev_tc.is_some() {
                        merged.start_timecode = prev_tc;
                        merged.start_timecode_drop_frame = prev_tc_df;
                    }
                    let keep_prev_fps = prev_fps.is_some()
                        && (matches!(
                            prev_prov,
                            MetadataProvenance::PhysicalMedia | MetadataProvenance::ContainerHeader
                        ) || merged.frame_rate.is_none());
                    if keep_prev_fps {
                        merged.frame_rate = prev_fps;
                        merged.source_fps_num = prev_fps_num;
                        merged.source_fps_den = prev_fps_den;
                        merged.source_fps_provenance = prev_prov;
                    }
                    if merged.duration_seconds <= 0.01 && prev_dur > 0.01 {
                        merged.duration_seconds = prev_dur;
                    }
                    let tl_fps = project.timeline_fps;
                    if let Some(src_fps) = merged.frame_rate {
                        if src_fps != tl_fps && clip.retiming_kind == RetimingKind::Normal {
                            clip.retiming_kind = RetimingKind::MixedRateNormalSpeed;
                            clip.playback_speed_percent = Some(100.0);
                        }
                    }
                    clip.media = merged;
                    clip.content_hash = hash.clone();
                    refreshed += 1;
                }
            }
        }
    }
    refreshed
}

/// Fast pure-Rust SMPTE ST 377-1 MXF probe (Sony FX6/FX9/FS7/Burano, Canon C70/C80/C300, ARRI).
#[uniffi::export]
pub fn probe_mxf_native(path: String) -> Result<FfiMediaMetadata, FfiError> {
    let meta = probe_mxf(Path::new(&path)).map_err(|e| FfiError::Decode {
        message: e.to_string(),
    })?;
    Ok(FfiMediaMetadata::from(&meta))
}

/// Fast pure-Rust SMPTE ST 377-1 MXF uncompressed PCM audio decode (with per-channel LTC rejection).
#[uniffi::export]
pub fn decode_mxf_pcm_native(path: String, target_sample_rate: u32) -> Result<Vec<f32>, FfiError> {
    let (pcm, _ltc) = decode_mxf_mono_pcm(Path::new(&path), target_sample_rate).map_err(|e| {
        FfiError::Decode {
            message: e.to_string(),
        }
    })?;
    Ok(pcm)
}

/// Inspect interleaved multi-channel PCM (up to 8 channels) to detect SMPTE 12M Audio LTC
/// and out-of-phase stereo cables, selecting the cleanest discrete speech channel for sync.
#[uniffi::export]
pub fn analyze_pcm_channels_native(
    interleaved: Vec<f32>,
    channels: u16,
    sample_rate: u32,
) -> FfiChannelAnalysis {
    let ch = (channels as usize).clamp(1, 8);
    let frames = interleaved.len() / ch;
    let mut per_ch: Vec<Vec<f32>> = (0..ch).map(|_| Vec::with_capacity(frames)).collect();
    for frame in interleaved[..frames * ch].chunks_exact(ch) {
        for c in 0..ch {
            per_ch[c].push(frame[c]);
        }
    }
    let analysis = analyze_multichannel_audio(&per_ch, sample_rate);
    FfiChannelAnalysis {
        best_speech_channel: analysis.best_speech_channel as u32,
        ltc_channel: analysis.ltc_channel.map(|c| c as u32),
        ltc_start_seconds: analysis.ltc.map(|r| r.start_seconds),
        antiphase_detected: analysis.antiphase_detected,
    }
}

fn canonical_path_key(path: &Path) -> String {
    fs::canonicalize(path)
        .unwrap_or_else(|_| path.to_path_buf())
        .to_string_lossy()
        .into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

    struct DummyForeignDecoder {
        sr: u32,
        samples: Vec<f32>,
    }

    impl ForeignMediaDecoder for DummyForeignDecoder {
        fn probe(&self, path: String) -> Result<FfiMediaMetadata, FfiError> {
            Ok(FfiMediaMetadata {
                path,
                file_size: 4096,
                sample_rate: self.sr,
                channels: 1,
                duration_seconds: self.samples.len() as f64 / self.sr as f64,
                frame_rate: Some(FfiFrameRate::Fps23_976),
                start_timecode_seconds: None,
                creation_timestamp_unix: Some(1_750_000_000),
                audio_ltc_seconds: None,
                is_vfr: false,
                video_width: Some(3840),
                video_height: Some(2160),
                camera_device_id: None,
            })
        }

        fn decode_mono_pcm(
            &self,
            path: String,
            _target_sample_rate: u32,
        ) -> Result<Vec<f32>, FfiError> {
            if path.ends_with("cam.mov") {
                let shift = (2.0 * self.sr as f32) as usize;
                Ok(self.samples[shift..].to_vec())
            } else {
                Ok(self.samples.clone())
            }
        }
    }

    #[test]
    fn ffi_session_syncs_caches_mipmaps_and_roundtrips_otio_and_fcpxml() {
        let tmp = std::env::temp_dir().join(format!("resolve_sync_ffi_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let rec_path = tmp.join("zoom.wav");
        let cam_path = tmp.join("cam.mov");
        std::fs::write(&rec_path, b"rec-bytes-unique").unwrap();
        std::fs::write(&cam_path, b"cam-bytes-unique").unwrap();

        let sr = 8_000u32;
        let mut seed = 1337u64;
        let master: Vec<f32> = (0..(sr as usize * 15))
            .map(|i| {
                let t = i as f32 / sr as f32;
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
                let white = ((seed >> 33) as f32 / (u32::MAX as f32)) * 2.0 - 1.0;
                let env = (0.5 + 0.5 * (2.0 * PI * 2.7 * t).sin()).powf(2.0);
                let tone = 0.4 * (2.0 * PI * (550.0 + 300.0 * (2.0 * PI * 0.9 * t).sin()) * t).sin();
                (0.45 * white * env + 0.35 * tone).clamp(-0.95, 0.95)
            })
            .collect();

        let cache_dir = tmp.join("cache").to_string_lossy().into_owned();
        let session = SyncSession::new(
            "FFI Session".into(),
            FfiFrameRate::Fps23_976,
            Some(cache_dir.clone()),
        )
        .unwrap();

        let t_rec = session.add_track("Zoom".into(), FfiTrackKind::ExternalAudio);
        let t_cam = session.add_track("Cam A".into(), FfiTrackKind::Camera);
        session.set_track_mute_scratch(t_cam, true).unwrap();

        let c_rec = session
            .add_clip_with_decoder(
                t_rec,
                rec_path.to_string_lossy().into_owned(),
                Box::new(DummyForeignDecoder {
                    sr,
                    samples: master.clone(),
                }),
            )
            .unwrap();
        let c_cam = session
            .add_clip_with_decoder(
                t_cam,
                cam_path.to_string_lossy().into_owned(),
                Box::new(DummyForeignDecoder {
                    sr,
                    samples: master.clone(),
                }),
            )
            .unwrap();

        let metrics = session
            .run_sync(
                Box::new(DummyForeignDecoder {
                    sr,
                    samples: master,
                }),
                None,
            )
            .unwrap();
        assert_eq!(metrics.synced_clips, 2);

        let snap = session.snapshot();
        let delta = snap.clips[c_cam as usize].timeline_offset_seconds
            - snap.clips[c_rec as usize].timeline_offset_seconds;
        assert!((delta - 2.0).abs() < 0.005, "got delta {delta}");
        assert!(snap.clips[c_cam as usize].sync_note.is_some());

        // Verify cached waveform mipmaps are directly readable for Metal UI rendering
        let mm = session.load_waveform_mipmaps(c_rec).unwrap().unwrap();
        assert_eq!(mm.levels.len(), 4);
        assert!(!mm.levels[0].mins.is_empty());

        let default_cleanup = FfiExportCleanupOptions {
            unmatched_mode: FfiUnmatchedExportMode::ChronologicalInPlace,
            remove_common_gaps: true,
            cut_lone_recorder_audio: false,
            drift_export_mode: FfiDriftExportMode::Off,
        };

        let otio_path = tmp.join("out.otio");
        session
            .export_otio_to_file(
                otio_path.to_string_lossy().into_owned(),
                3600.0,
                true,
                default_cleanup,
            )
            .unwrap();
        let otio_json = std::fs::read_to_string(&otio_path).unwrap();
        assert!(otio_json.contains("\"OTIO_SCHEMA\": \"Timeline.1\""));

        // Verify instant re-import via import_timeline
        let reimported = SyncSession::import_timeline(
            otio_path.to_string_lossy().into_owned(),
            Some(cache_dir),
        )
        .unwrap();
        let re_snap = reimported.snapshot();
        assert_eq!(re_snap.clips.len(), 2);

        for (fname, mode) in [
            ("out_stacked.fcpxml", FfiFcpXmlTimelineMode::StackedTimeline),
            ("out_multicam.fcpxml", FfiFcpXmlTimelineMode::NativeMulticam),
            (
                "out_both.fcpxmld",
                FfiFcpXmlTimelineMode::BothTimelineAndMulticam,
            ),
        ] {
            let out_p = tmp.join(fname);
            session
                .export_fcpxml_to_file(
                    out_p.to_string_lossy().into_owned(),
                    FfiFcpXmlExportOptions {
                        version: FfiFcpXmlVersion::V1_10,
                        event_name: "Wedding".into(),
                        width: 1920,
                        height: 1080,
                        start_timecode_seconds: 3600.0,
                        drop_frame: false,
                        timeline_mode: mode,
                        apply_drift_correction: false,
                        include_island_markers: true,
                        include_drift_markers: true,
                        include_unmatched_markers: true,
                        cleanup: default_cleanup,
                        primary_video_track_id: None,
                        master_audio_track_id: None,
                    },
                )
                .unwrap();
            if fname.ends_with(".fcpxmld") {
                assert!(out_p.join("Info.fcpxml").is_file());
            } else {
                assert!(out_p.is_file());
            }
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn duplicate_sony_filenames_relink_to_correct_camera_and_refuse_ambiguous_ties() {
        let tmp = std::env::temp_dir().join(format!(
            "resolve_sync_relink_dup_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        let card_a = tmp.join("CamA").join("CLIP");
        let card_b = tmp.join("CamB").join("CLIP");
        std::fs::create_dir_all(&card_a).unwrap();
        std::fs::create_dir_all(&card_b).unwrap();

        let file_a = card_a.join("C0001.MP4");
        let file_b = card_b.join("C0001.MP4");
        std::fs::write(&file_a, vec![1u8; 4096]).unwrap();
        std::fs::write(&file_b, vec![2u8; 8192]).unwrap();

        let session = SyncSession::new("DupTest".into(), FfiFrameRate::Fps23_976, None).unwrap();
        let ta = session.add_track("Cam A".into(), FfiTrackKind::Camera);
        let tb = session.add_track("Cam B".into(), FfiTrackKind::Camera);
        {
            let mut g = session.project.lock().unwrap();
            g.add_clip(
                TrackId(ta),
                "C0001.MP4",
                MediaMetadata {
                    path: PathBuf::from("/OldDrive/CamA/CLIP/C0001.MP4"),
                    file_size: 4096,
                    sample_rate: 48_000,
                    channels: 2,
                    duration_seconds: 10.0,
                    frame_rate: Some(FrameRate::Fps23_976),
                    ..Default::default()
                },
                "old_hash_a".into(),
            );
            g.add_clip(
                TrackId(tb),
                "C0001.MP4",
                MediaMetadata {
                    path: PathBuf::from("/OldDrive/CamB/CLIP/C0001.MP4"),
                    file_size: 8192,
                    sample_rate: 48_000,
                    channels: 2,
                    duration_seconds: 10.0,
                    frame_rate: Some(FrameRate::Fps23_976),
                    ..Default::default()
                },
                "old_hash_b".into(),
            );
            // Ambiguous clip with zero size and unrelated parent folder must NOT guess blindly
            g.add_clip(
                TrackId(tb),
                "C0001.MP4",
                MediaMetadata {
                    path: PathBuf::from("/MysteryDrive/UnknownFolder/C0001.MP4"),
                    file_size: 0,
                    sample_rate: 48_000,
                    channels: 2,
                    duration_seconds: 10.0,
                    frame_rate: Some(FrameRate::Fps23_976),
                    ..Default::default()
                },
                String::new(),
            );
        }

        let relinked = session
            .relink_media_folder(tmp.to_string_lossy().into_owned())
            .unwrap();
        assert_eq!(relinked, 2, "Expected 2 unambiguous relinks and 1 refused tie");
        let snap = session.snapshot();
        assert_eq!(snap.clips[0].media.path, file_a.to_string_lossy());
        assert_eq!(snap.clips[1].media.path, file_b.to_string_lossy());
        assert_eq!(
            snap.clips[2].media.path,
            "/MysteryDrive/UnknownFolder/C0001.MP4"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn fcpxml_double_drift_guard_and_lock_verified_clips() {
        let tmp = std::env::temp_dir().join(format!(
            "resolve_sync_drift_guard_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();

        let session = SyncSession::new("DriftGuard".into(), FfiFrameRate::Fps23_976, None).unwrap();
        let t1 = session.add_track("Cam A".into(), FfiTrackKind::Camera);
        let t2 = session.add_track("Zoom".into(), FfiTrackKind::ExternalAudio);
        {
            let mut g = session.project.lock().unwrap();
            let c1 = g.add_clip(
                TrackId(t1),
                "CamA.mov",
                MediaMetadata {
                    path: PathBuf::from("/Volumes/Media/CamA.mov"),
                    file_size: 0,
                    sample_rate: 48_000,
                    channels: 2,
                    duration_seconds: 600.0,
                    frame_rate: Some(FrameRate::Fps23_976),
                    ..Default::default()
                },
                "h1".into(),
            );
            let c2 = g.add_clip(
                TrackId(t2),
                "Zoom.wav",
                MediaMetadata {
                    path: PathBuf::from("/Volumes/Media/Zoom.wav"),
                    file_size: 0,
                    sample_rate: 48_000,
                    channels: 2,
                    duration_seconds: 600.0,
                    frame_rate: None,
                    ..Default::default()
                },
                "h2".into(),
            );
            g.clips[c1.0 as usize].status = SyncStatus::Synced {
                confidence: SyncConfidence::High,
                z_score: 25.0,
            };
            g.clips[c2.0 as usize].status = SyncStatus::Unmatched;
            g.clips[c2.0 as usize].drift_warning = Some(DriftWarning {
                ppm: 35.0,
                estimated_slip_ms: 21.0,
                estimated_slip_frames: 0.5,
                reference_clip_id: c1,
            });
        }

        // Only the Synced clip is locked by lock_verified_clips; Unmatched stays unlocked for retry
        assert_eq!(session.lock_verified_clips(), 1);
        let snap = session.snapshot();
        assert!(snap.clips[0].locked);
        assert!(!snap.clips[1].locked);

        // Passing AutoSplitAtSilence + apply_drift_correction=true MUST suppress <timeMap>
        let out_xml = tmp.join("guarded.fcpxml");
        session
            .export_fcpxml_to_file(
                out_xml.to_string_lossy().into_owned(),
                FfiFcpXmlExportOptions {
                    version: FfiFcpXmlVersion::V1_10,
                    event_name: "Test".into(),
                    width: 1920,
                    height: 1080,
                    start_timecode_seconds: 3600.0,
                    drop_frame: false,
                    timeline_mode: FfiFcpXmlTimelineMode::StackedTimeline,
                    apply_drift_correction: true,
                    include_island_markers: true,
                    include_drift_markers: true,
                    include_unmatched_markers: true,
                    cleanup: FfiExportCleanupOptions {
                        unmatched_mode: FfiUnmatchedExportMode::KeepOnTrack,
                        remove_common_gaps: false,
                        cut_lone_recorder_audio: false,
                        drift_export_mode: FfiDriftExportMode::AutoSplitAtSilence,
                    },
                    primary_video_track_id: None,
                    master_audio_track_id: None,
                },
            )
            .unwrap();
        let xml = std::fs::read_to_string(&out_xml).unwrap();
        assert!(
            !xml.contains("<timeMap>"),
            "Double-drift guard failed: <timeMap> emitted while AutoSplitAtSilence was active"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn batch_direct_media_import_mixed_fps_probe_cache_merge_and_dedup() {
        use std::sync::atomic::AtomicU32;

        struct MixedFpsProbeDecoder {
            probe_calls: Arc<AtomicU32>,
        }

        impl ForeignMediaDecoder for MixedFpsProbeDecoder {
            fn probe(&self, path: String) -> Result<FfiMediaMetadata, FfiError> {
                self.probe_calls.fetch_add(1, Ordering::Relaxed);
                let lower = path.to_lowercase();
                if lower.ends_with(".wav") {
                    return Ok(FfiMediaMetadata {
                        path,
                        file_size: 8192,
                        sample_rate: 44_100,
                        channels: 2,
                        duration_seconds: 120.0,
                        frame_rate: None,
                        start_timecode_seconds: Some(3600.0),
                        creation_timestamp_unix: Some(1_760_000_000),
                        audio_ltc_seconds: None,
                        is_vfr: false,
                        video_width: None,
                        video_height: None,
                        camera_device_id: Some("ZOOM F6".into()),
                    });
                }
                let (fps, w, h, ch) = if lower.contains("cam_a") {
                    (FfiFrameRate::Fps23_976, 3840, 2160, 2)
                } else if lower.contains("cam_b") {
                    (FfiFrameRate::Fps59_94, 3840, 2160, 2)
                } else {
                    // Silent 120fps S&Q B-roll
                    (FfiFrameRate::Fps120, 1920, 1080, 0)
                };
                Ok(FfiMediaMetadata {
                    path,
                    file_size: 4096,
                    sample_rate: 48_000,
                    channels: ch,
                    duration_seconds: 60.0,
                    frame_rate: Some(fps),
                    start_timecode_seconds: Some(3600.0),
                    creation_timestamp_unix: Some(1_760_000_010),
                    audio_ltc_seconds: None,
                    is_vfr: false,
                    video_width: Some(w),
                    video_height: Some(h),
                    camera_device_id: None,
                })
            }

            fn decode_mono_pcm(&self, _path: String, _sr: u32) -> Result<Vec<f32>, FfiError> {
                Ok(vec![0.0; 16_000])
            }
        }

        let tmp = std::env::temp_dir().join(format!("resolve_sync_direct_media_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let cam_a = tmp.join("Cam_A");
        let cam_b = tmp.join("Cam_B");
        let cam_c = tmp.join("Cam_C_Card2");
        let zoom = tmp.join("Zoom");
        for d in [&cam_a, &cam_b, &cam_c, &zoom] {
            std::fs::create_dir_all(d).unwrap();
        }
        // Duplicate Sony filename C0001.MP4 in Cam_A and Cam_B (distinct paths -> BOTH must import!)
        let fa = cam_a.join("C0001.MP4");
        let fb = cam_b.join("C0001.MP4");
        let fc = cam_c.join("C0002_SQ.MP4");
        let fz = zoom.join("ZOOM0001.WAV");
        std::fs::write(&fa, b"cam-a-payload").unwrap();
        std::fs::write(&fb, b"cam-b-payload").unwrap();
        std::fs::write(&fc, b"cam-c-sq-payload").unwrap();
        std::fs::write(&fz, b"zoom-wav-payload").unwrap();

        let cache_dir = tmp.join("cache");
        let probe_calls = Arc::new(AtomicU32::new(0));
        let session = SyncSession::new(
            "Wedding_Day".into(),
            FfiFrameRate::Fps30,
            Some(cache_dir.to_string_lossy().into_owned()),
        )
        .unwrap();

        let batches = vec![
            FfiMediaTrackBatch {
                track_name: "Cam A".into(),
                kind: FfiTrackKind::Camera,
                target_track_id: None,
                file_paths: vec![fa.to_string_lossy().into_owned()],
            },
            FfiMediaTrackBatch {
                track_name: "Cam B".into(),
                kind: FfiTrackKind::Camera,
                target_track_id: None,
                file_paths: vec![fb.to_string_lossy().into_owned()],
            },
            FfiMediaTrackBatch {
                track_name: "Cam A Card 2".into(),
                kind: FfiTrackKind::Camera,
                target_track_id: None,
                file_paths: vec![fc.to_string_lossy().into_owned()],
            },
            FfiMediaTrackBatch {
                track_name: "Zoom F6".into(),
                kind: FfiTrackKind::ExternalAudio,
                target_track_id: None,
                file_paths: vec![fz.to_string_lossy().into_owned()],
            },
        ];

        let report = session
            .batch_import_media_tracks(
                batches.clone(),
                Box::new(MixedFpsProbeDecoder {
                    probe_calls: Arc::clone(&probe_calls),
                }),
                None,
                false,
            )
            .unwrap();
        assert_eq!(report.added_clips, 4);
        assert_eq!(report.skipped_duplicates, 0);
        assert_eq!(report.tracks_created, 4);
        assert_eq!(probe_calls.load(Ordering::Relaxed), 4);
        assert!(session.has_pending_clips());

        let snap = session.snapshot();
        // Smart base cinema FPS prefers 23.976 over 59.94 & 120 HFR!
        assert_eq!(snap.timeline_fps, FfiFrameRate::Fps23_976);
        assert_eq!(snap.width, Some(3840));
        assert_eq!(snap.height, Some(2160));
        assert_eq!(snap.start_timecode_seconds, Some(3600.0));
        assert_eq!(snap.imported_format, Some(FfiImportedTimelineFormat::DirectMedia));
        // Mixed-FPS 59.94 clip is classified MixedRateNormalSpeed; silent 120fps is HighSpeedNoAudio
        assert_eq!(snap.clips[1].retiming_kind, FfiRetimingKind::MixedRateNormalSpeed);
        assert_eq!(snap.clips[2].retiming_kind, FfiRetimingKind::HighSpeedNoAudio);

        // Re-dropping the exact same files skips all 4 duplicates cleanly
        let dup_report = session
            .batch_import_media_tracks(
                batches.clone(),
                Box::new(MixedFpsProbeDecoder {
                    probe_calls: Arc::clone(&probe_calls),
                }),
                None,
                false,
            )
            .unwrap();
        assert_eq!(dup_report.added_clips, 0);
        assert_eq!(dup_report.skipped_duplicates, 4);

        // New session pointing at the SAME cache_dir hits persistent disk probe cache (0 decoder calls!)
        let session2 = SyncSession::new(
            "Wedding_Day_2".into(),
            FfiFrameRate::Fps30,
            Some(cache_dir.to_string_lossy().into_owned()),
        )
        .unwrap();
        let cached_report = session2
            .batch_import_media_tracks(
                batches,
                Box::new(MixedFpsProbeDecoder {
                    probe_calls: Arc::clone(&probe_calls),
                }),
                None,
                false,
            )
            .unwrap();
        assert_eq!(cached_report.added_clips, 4);
        assert_eq!(cached_report.probe_cache_hits, 4);
        assert_eq!(probe_calls.load(Ordering::Relaxed), 4);

        // Merge "Cam A Card 2" (track 2) into "Cam A" (track 0) -> 3 tracks total, 2 clips on Cam A
        session.merge_tracks(2, 0).unwrap();
        let after_merge = session.snapshot();
        assert_eq!(after_merge.tracks.len(), 3);
        assert_eq!(
            after_merge.clips.iter().filter(|c| c.track_id == 0).count(),
            2
        );

        // Remove 1 clip and update timeline metadata via top-bar popover API
        session.remove_clip(1).unwrap();
        assert_eq!(session.snapshot().clips.len(), 3);
        session.set_timeline_metadata(1080, 1920, FfiFrameRate::Fps29_97, true, 0.0);
        let updated = session.snapshot();
        assert_eq!(updated.width, Some(1080));
        assert_eq!(updated.height, Some(1920));
        assert_eq!(updated.timeline_fps, FfiFrameRate::Fps29_97);
        assert_eq!(updated.drop_frame, Some(true));
        assert_eq!(updated.start_timecode_seconds, Some(0.0));

        // Auto-append matching normalized track name & kind ("cam_a" merges into existing "Cam A")
        let fa2 = tmp.join("cam_a_card3_23976.mp4");
        std::fs::write(&fa2, b"camA_card3_media").unwrap();
        let append_report = session
            .batch_import_media_tracks(
                vec![FfiMediaTrackBatch {
                    track_name: "cam_a".into(),
                    kind: FfiTrackKind::Camera,
                    target_track_id: None,
                    file_paths: vec![fa2.to_string_lossy().into_owned()],
                }],
                Box::new(MixedFpsProbeDecoder {
                    probe_calls: Arc::clone(&probe_calls),
                }),
                None,
                true,
            )
            .unwrap();
        assert_eq!(append_report.added_clips, 1);
        assert_eq!(append_report.tracks_created, 0);
        assert_eq!(session.snapshot().tracks.len(), 3);
        assert_eq!(session.snapshot().clips.len(), 4);

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
