use crate::fcpxml::{parse_fcpxml, InterchangeError};
use crate::otio::parse_otio;
use crate::xmeml::parse_xmeml;
use std::collections::HashMap;
use std::io::Write;
use std::path::Path;
use sync_model::{Project, RetimingKind, TrackId};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExportFormatKind {
    Xmeml,
    Fcpxml,
    FcpxmldBundle,
    Otio,
    Aaf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ValidationSeverity {
    Info,
    Warning,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationIssue {
    pub severity: ValidationSeverity,
    pub code: &'static str,
    pub message: String,
}

#[derive(Debug, Clone, Default)]
pub struct ExportValidationReport {
    pub issues: Vec<ValidationIssue>,
}

impl ExportValidationReport {
    pub fn has_errors(&self) -> bool {
        self.issues
            .iter()
            .any(|i| i.severity == ValidationSeverity::Error)
    }

    pub fn error_count(&self) -> usize {
        self.issues
            .iter()
            .filter(|i| i.severity == ValidationSeverity::Error)
            .count()
    }

    pub fn warning_count(&self) -> usize {
        self.issues
            .iter()
            .filter(|i| i.severity == ValidationSeverity::Warning)
            .count()
    }

    pub fn summary(&self) -> String {
        if self.issues.is_empty() {
            return "Validated — 0 issues".to_string();
        }
        format!(
            "{} error(s), {} warning(s)",
            self.error_count(),
            self.warning_count()
        )
    }

    pub fn first_error(&self) -> Option<&str> {
        self.issues
            .iter()
            .find(|i| i.severity == ValidationSeverity::Error)
            .map(|i| i.message.as_str())
    }

    fn push(&mut self, severity: ValidationSeverity, code: &'static str, message: impl Into<String>) {
        self.issues.push(ValidationIssue {
            severity,
            code,
            message: message.into(),
        });
    }
}

/// Centralized pre-export integrity check across all interchange formats.
pub fn validate_project_for_export(
    project: &Project,
    format: ExportFormatKind,
) -> ExportValidationReport {
    let mut report = ExportValidationReport::default();

    if project.clips.is_empty() {
        report.push(
            ValidationSeverity::Warning,
            "EMPTY_TIMELINE",
            "Timeline contains no clips to export.",
        );
    }

    if let (Some(w), Some(h)) = (
        project.timeline_metadata.width,
        project.timeline_metadata.height,
    ) {
        if w == 0 || h == 0 {
            report.push(
                ValidationSeverity::Error,
                "INVALID_DIMENSIONS",
                format!("Invalid timeline resolution {w}x{h}."),
            );
        }
    }

    if project.timeline_metadata.drop_frame == Some(true)
        && !project.timeline_fps.is_drop_frame_capable()
    {
        report.push(
            ValidationSeverity::Error,
            "INVALID_DROP_FRAME",
            format!(
                "Drop-frame timecode is invalid for {:?}; only 29.97 and 59.94 fps support DF.",
                project.timeline_fps
            ),
        );
    }

    let mut track_clips: HashMap<TrackId, Vec<(f64, f64, &str)>> = HashMap::new();
    let mut offline_count = 0usize;
    let mut unsupported_retime_count = 0usize;

    for clip in &project.clips {
        if clip.timeline_offset_seconds < -1e-6 || !clip.timeline_offset_seconds.is_finite() {
            report.push(
                ValidationSeverity::Error,
                "NEGATIVE_OFFSET",
                format!(
                    "Clip '{}' has invalid timeline offset ({:.3}s).",
                    clip.name, clip.timeline_offset_seconds
                ),
            );
        }
        if clip.source_in_seconds < -1e-6 || !clip.source_in_seconds.is_finite() {
            report.push(
                ValidationSeverity::Error,
                "NEGATIVE_SOURCE_IN",
                format!(
                    "Clip '{}' has invalid source In point ({:.3}s).",
                    clip.name, clip.source_in_seconds
                ),
            );
        }
        let active_dur = clip.active_duration_seconds();
        if !active_dur.is_finite() || active_dur <= 0.0 {
            report.push(
                ValidationSeverity::Error,
                "INVALID_DURATION",
                format!("Clip '{}' has non-positive duration.", clip.name),
            );
        }
        if clip.media.duration_seconds > 0.01
            && clip.source_in_seconds + active_dur > clip.media.duration_seconds + 0.05
        {
            report.push(
                ValidationSeverity::Warning,
                "TRIM_EXCEEDS_MEDIA",
                format!(
                    "Clip '{}' trim ({:.3}s + {:.3}s) exceeds reported source duration ({:.3}s).",
                    clip.name,
                    clip.source_in_seconds,
                    active_dur,
                    clip.media.duration_seconds
                ),
            );
        }
        if clip.media.path.as_os_str().is_empty() {
            report.push(
                ValidationSeverity::Error,
                "EMPTY_MEDIA_PATH",
                format!("Clip '{}' has an empty media file path.", clip.name),
            );
        } else if clip.media.file_size > 0 && !clip.media.path.exists() {
            offline_count += 1;
        }
        if matches!(
            clip.retiming_kind,
            RetimingKind::VariableSpeedRamp | RetimingKind::Reverse | RetimingKind::FreezeFrame
        ) {
            unsupported_retime_count += 1;
        }
        if clip.media.channels > 2 && matches!(format, ExportFormatKind::Xmeml) {
            report.push(
                ValidationSeverity::Info,
                "MULTICHANNEL_XMEML",
                format!(
                    "Clip '{}' has {} audio channels; verify discrete channel mapping after NLE import.",
                    clip.name, clip.media.channels
                ),
            );
        }

        track_clips.entry(clip.track_id).or_default().push((
            clip.timeline_offset_seconds,
            clip.timeline_end_seconds(),
            clip.name.as_str(),
        ));
    }

    if offline_count > 0 {
        report.push(
            ValidationSeverity::Warning,
            "OFFLINE_MEDIA",
            format!("{offline_count} clip reference(s) are currently offline on disk."),
        );
    }
    if unsupported_retime_count > 0 {
        report.push(
            ValidationSeverity::Warning,
            "UNSUPPORTED_RETIMING",
            format!(
                "{unsupported_retime_count} clip(s) use complex retiming (ramp/reverse/freeze); verify timing after NLE import."
            ),
        );
    }

    let mut overlap_count = 0usize;
    for intervals in track_clips.values_mut() {
        intervals.sort_by(|a, b| a.0.total_cmp(&b.0));
        for w in intervals.windows(2) {
            if w[1].0 + 0.02 < w[0].1 {
                overlap_count += 1;
            }
        }
    }
    if overlap_count > 0 {
        report.push(
            ValidationSeverity::Warning,
            "OVERLAPPING_CLIPS",
            format!(
                "{overlap_count} overlapping clip pair(s) will be placed on overflow tracks to preserve exact timing."
            ),
        );
    }

    report
}

/// Re-parse and verify generated XML / FCPXML / OTIO text before replacing the destination file.
pub fn validate_exported_output(
    format: ExportFormatKind,
    content: &str,
    expected: &Project,
) -> ExportValidationReport {
    let mut report = ExportValidationReport::default();

    let reparsed = match format {
        ExportFormatKind::Xmeml => parse_xmeml(content),
        ExportFormatKind::Fcpxml | ExportFormatKind::FcpxmldBundle => parse_fcpxml(content),
        ExportFormatKind::Otio => parse_otio(content),
        ExportFormatKind::Aaf => {
            return report;
        }
    };

    let parsed = match reparsed {
        Ok(p) => p,
        Err(err) => {
            report.push(
                ValidationSeverity::Error,
                "REPARSE_FAILED",
                format!("Exported output failed self-validation parse: {err}"),
            );
            return report;
        }
    };

    if parsed.timeline_fps != expected.timeline_fps {
        report.push(
            ValidationSeverity::Error,
            "FPS_MISMATCH",
            format!(
                "Exported timeline FPS ({:?}) does not match expected ({:?}).",
                parsed.timeline_fps, expected.timeline_fps
            ),
        );
    }

    if parsed.clips.len() != expected.clips.len() {
        report.push(
            ValidationSeverity::Error,
            "CLIP_COUNT_MISMATCH",
            format!(
                "Exported clip count ({}) does not match expected ({}).",
                parsed.clips.len(),
                expected.clips.len()
            ),
        );
        return report;
    }

    // Verify resolution preserved when expected explicitly defines it
    if matches!(
        format,
        ExportFormatKind::Xmeml | ExportFormatKind::Fcpxml | ExportFormatKind::FcpxmldBundle
    ) {
        if let (Some(ew), Some(eh)) = (
            expected.timeline_metadata.width,
            expected.timeline_metadata.height,
        ) {
            if parsed.timeline_metadata.width != Some(ew)
                || parsed.timeline_metadata.height != Some(eh)
            {
                report.push(
                    ValidationSeverity::Error,
                    "RESOLUTION_MISMATCH",
                    format!(
                        "Exported resolution ({:?}x{:?}) does not match expected ({ew}x{eh}).",
                        parsed.timeline_metadata.width, parsed.timeline_metadata.height
                    ),
                );
            }
        }
    }

    // Check per-clip timing drift against expected (match deterministically by path + name + sorted offset)
    let frame_dur = expected.timeline_fps.frame_duration().to_seconds();
    let max_video_tol = frame_dur * 0.5 + 1e-4;

    let mut exp_sorted: Vec<_> = expected.clips.iter().collect();
    let mut got_sorted: Vec<_> = parsed.clips.iter().collect();
    exp_sorted.sort_by(|a, b| {
        a.media
            .path
            .cmp(&b.media.path)
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.timeline_offset_seconds.total_cmp(&b.timeline_offset_seconds))
    });
    got_sorted.sort_by(|a, b| {
        a.media
            .path
            .cmp(&b.media.path)
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.timeline_offset_seconds.total_cmp(&b.timeline_offset_seconds))
    });

    for (ec, gc) in exp_sorted.iter().zip(got_sorted.iter()) {
        let delta = (gc.timeline_offset_seconds - ec.timeline_offset_seconds).abs();
        let is_video = ec.media.frame_rate.is_some();
        let tol = if is_video {
            max_video_tol
        } else {
            // Audio quantized to frame in XMEML, sample-accurate in FCPXML/OTIO
            if matches!(format, ExportFormatKind::Xmeml) {
                max_video_tol
            } else {
                1.0 / ec.media.sample_rate.max(8_000) as f64 + 1e-5
            }
        };
        if delta > tol {
            report.push(
                ValidationSeverity::Warning,
                "CLIP_POSITION_SHIFT",
                format!(
                    "Clip '{}' position shifted by {:.4}s during export (tolerance {:.4}s).",
                    ec.name, delta, tol
                ),
            );
        }
        if ec.media.channels > 0
            && ec.media.sample_rate > 0
            && gc.media.sample_rate > 0
            && ec.media.sample_rate != gc.media.sample_rate
        {
            report.push(
                ValidationSeverity::Error,
                "SAMPLE_RATE_MISMATCH",
                format!(
                    "Clip '{}' sample rate changed from {} Hz to {} Hz.",
                    ec.name, ec.media.sample_rate, gc.media.sample_rate
                ),
            );
        }
        if ec.media.channels > 0
            && gc.media.channels > 0
            && ec.media.channels != gc.media.channels
        {
            report.push(
                ValidationSeverity::Error,
                "CHANNEL_COUNT_MISMATCH",
                format!(
                    "Clip '{}' channel count changed from {} to {}.",
                    ec.name, ec.media.channels, gc.media.channels
                ),
            );
        }
    }

    report
}

/// Atomically write UTF-8 text to `dest` via a sibling temp file + `sync_all` + `rename`.
/// Never truncates or destroys an existing destination file if writing fails.
pub fn atomic_write_string(dest: &Path, content: &str) -> Result<(), InterchangeError> {
    atomic_write_bytes(dest, content.as_bytes())
}

/// Atomically write raw bytes to `dest` via a sibling temp file + `sync_all` + `rename`.
pub fn atomic_write_bytes(dest: &Path, bytes: &[u8]) -> Result<(), InterchangeError> {
    let parent = dest
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;

    let fname = dest
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("export.tmp");
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_path = parent.join(format!(".{fname}.{}.{nanos}.tmp", std::process::id()));

    {
        let mut file = std::fs::File::create(&tmp_path)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }

    if let Err(err) = std::fs::rename(&tmp_path, dest) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err.into());
    }
    Ok(())
}

/// Atomically write a `.fcpxmld` bundle directory containing `Info.fcpxml`.
pub fn atomic_write_fcpxmld_bundle(bundle_dir: &Path, xml: &str) -> Result<(), InterchangeError> {
    std::fs::create_dir_all(bundle_dir)?;
    let info_path = bundle_dir.join("Info.fcpxml");
    atomic_write_string(&info_path, xml)
}
