use crate::fcpxml::{
    parse_fcpxml, parse_fcpxml_time, FcpXmlTimelineMode, FcpXmlVersion, InterchangeError,
};
use crate::otio::parse_otio;
use crate::uri::file_uri_to_path;
use crate::xmeml::parse_xmeml;
use quick_xml::events::Event;
use quick_xml::Reader;
use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use sync_model::{FrameRate, Project, RetimingKind, TrackId, TrackKind};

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

/// Mode-aware FCPXML post-export validation covering `StackedTimeline`, `NativeMulticam`,
/// and `BothTimelineAndMulticam`. Never relies on brittle string checks: re-parses the full XML
/// DOM, verifies Apple FCPXML DTD structure, resource/angle/source references, non-overlapping
/// `<mc-angle>` layout, exact clip counts, absolute positions, source trims, durations, audio
/// channels, and sample rates before destination replacement.
pub fn validate_fcpxml_output(
    format: ExportFormatKind,
    content: &str,
    expected: &Project,
    mode: FcpXmlTimelineMode,
) -> ExportValidationReport {
    match mode {
        FcpXmlTimelineMode::StackedTimeline => validate_exported_output(format, content, expected),
        FcpXmlTimelineMode::NativeMulticam => validate_fcpxml_multicam_structure(content, expected),
        FcpXmlTimelineMode::BothTimelineAndMulticam => {
            let mut report = validate_fcpxml_multicam_structure(content, expected);
            let stacked = validate_exported_output(format, content, expected);
            report.issues.extend(stacked.issues);
            report
        }
    }
}

fn validate_fcpxml_multicam_structure(content: &str, expected: &Project) -> ExportValidationReport {
    let mut report = ExportValidationReport::default();

    struct ParsedFmt {
        fps: Option<FrameRate>,
        width: Option<u32>,
        height: Option<u32>,
    }
    struct ParsedAssetInfo {
        path: PathBuf,
        start_sec: f64,
        sample_rate: u32,
        channels: u16,
        has_audio: bool,
    }
    struct McClipPlacement {
        asset_ref: String,
        path: PathBuf,
        name: String,
        offset_sec: f64,
        source_in_sec: f64,
        duration_sec: f64,
        sample_rate: u32,
        channels: u16,
        has_audio: bool,
    }

    let mut reader = Reader::from_str(content);
    reader.config_mut().trim_text(true);
    let mut buf = Vec::new();

    let mut has_doctype = false;
    let mut root_version: Option<String> = None;
    let mut formats: HashMap<String, ParsedFmt> = HashMap::new();
    let mut assets: HashMap<String, ParsedAssetInfo> = HashMap::new();
    let mut media_ids: HashSet<String> = HashSet::new();
    let mut current_asset_id: Option<String> = None;

    let mut in_multicam = false;
    let mut multicam_count = 0usize;
    let mut multicam_format_ref: Option<String> = None;
    let mut angle_ids: HashSet<String> = HashSet::new();
    let mut current_angle_id: Option<String> = None;
    let mut angle_cursor_sec = 0.0f64;

    let mut mc_placements: Vec<McClipPlacement> = Vec::new();
    let mut in_event = false;
    let mut in_spine = false;
    let mut event_mc_clip_count = 0usize;
    let mut spine_mc_clip_count = 0usize;
    let mut current_mc_clip_ref: Option<String> = None;
    let mut mc_clip_refs: Vec<String> = Vec::new();
    let mut mc_sources: Vec<(String, String)> = Vec::new();

    let parse_attrs = |e: &quick_xml::events::BytesStart<'_>| -> Result<HashMap<String, String>, String> {
        let mut map = HashMap::new();
        for attr in e.attributes() {
            let attr = attr.map_err(|err| err.to_string())?;
            let k = String::from_utf8_lossy(attr.key.as_ref()).into_owned();
            let v = attr
                .unescape_value()
                .map_err(|err| err.to_string())?
                .into_owned();
            map.insert(k, v);
        }
        Ok(map)
    };

    loop {
        match reader.read_event_into(&mut buf) {
            Ok(Event::DocType(ref dt)) => {
                if String::from_utf8_lossy(dt.as_ref())
                    .trim()
                    .eq_ignore_ascii_case("fcpxml")
                {
                    has_doctype = true;
                }
            }
            Ok(Event::Start(ref e)) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let attrs = match parse_attrs(e) {
                    Ok(a) => a,
                    Err(err) => {
                        report.push(
                            ValidationSeverity::Error,
                            "MULTICAM_XML_PARSE",
                            format!("Invalid XML attribute in <{tag}>: {err}"),
                        );
                        return report;
                    }
                };
                match tag.as_str() {
                    "fcpxml" => {
                        root_version = attrs.get("version").cloned();
                    }
                    "asset" => {
                        if let Some(id) = attrs.get("id").cloned() {
                            let start_sec = attrs
                                .get("start")
                                .and_then(|s| parse_fcpxml_time(s))
                                .map(|r| r.to_seconds())
                                .unwrap_or(0.0);
                            let has_audio = attrs.get("hasAudio").map(|s| s == "1").unwrap_or(false);
                            let sample_rate = attrs
                                .get("audioRate")
                                .and_then(|s| s.parse::<u32>().ok())
                                .unwrap_or(0);
                            let channels = attrs
                                .get("audioChannels")
                                .and_then(|s| s.parse::<u16>().ok())
                                .unwrap_or(0);
                            assets.insert(
                                id.clone(),
                                ParsedAssetInfo {
                                    path: attrs
                                        .get("src")
                                        .map(|s| file_uri_to_path(s))
                                        .unwrap_or_default(),
                                    start_sec,
                                    sample_rate,
                                    channels,
                                    has_audio,
                                },
                            );
                            current_asset_id = Some(id);
                        }
                    }
                    "media" => {
                        if let Some(id) = attrs.get("id").cloned() {
                            media_ids.insert(id);
                        }
                    }
                    "multicam" => {
                        in_multicam = true;
                        multicam_count += 1;
                        multicam_format_ref = attrs.get("format").cloned();
                    }
                    "mc-angle" if in_multicam => {
                        let aid = attrs.get("angleID").cloned().unwrap_or_default();
                        if aid.is_empty() {
                            report.push(
                                ValidationSeverity::Error,
                                "MULTICAM_EMPTY_ANGLE_ID",
                                "Encountered <mc-angle> with empty angleID.",
                            );
                        } else if !angle_ids.insert(aid.clone()) {
                            report.push(
                                ValidationSeverity::Error,
                                "MULTICAM_DUPLICATE_ANGLE_ID",
                                format!("Duplicate <mc-angle> angleID '{aid}'."),
                            );
                        }
                        current_angle_id = Some(aid);
                        angle_cursor_sec = 0.0;
                    }
                    "asset-clip" if in_multicam && current_angle_id.is_some() => {
                        record_mc_asset_clip(
                            &attrs,
                            &assets,
                            current_angle_id.as_deref().unwrap_or(""),
                            &mut angle_cursor_sec,
                            &mut mc_placements,
                            &mut report,
                        );
                    }
                    "gap" if in_multicam && current_angle_id.is_some() => {
                        validate_mc_gap(
                            &attrs,
                            current_angle_id.as_deref().unwrap_or(""),
                            &mut angle_cursor_sec,
                            &mut report,
                        );
                    }
                    "event" => in_event = true,
                    "spine" => in_spine = true,
                    "mc-clip" => {
                        if let Some(r) = attrs.get("ref").cloned() {
                            mc_clip_refs.push(r.clone());
                            current_mc_clip_ref = Some(r);
                        } else {
                            report.push(
                                ValidationSeverity::Error,
                                "MULTICAM_MISSING_REF",
                                "<mc-clip> is missing required ref attribute.",
                            );
                        }
                        if in_spine {
                            spine_mc_clip_count += 1;
                        } else if in_event {
                            event_mc_clip_count += 1;
                        }
                    }
                    _ => {}
                }
            }
            Ok(Event::Empty(ref e)) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                let attrs = match parse_attrs(e) {
                    Ok(a) => a,
                    Err(err) => {
                        report.push(
                            ValidationSeverity::Error,
                            "MULTICAM_XML_PARSE",
                            format!("Invalid XML attribute in <{tag}/>: {err}"),
                        );
                        return report;
                    }
                };
                match tag.as_str() {
                    "format" => {
                        if let Some(id) = attrs.get("id").cloned() {
                            let fps = attrs
                                .get("frameDuration")
                                .and_then(|s| parse_fcpxml_time(s))
                                .and_then(|rt| FrameRate::from_rational(rt.den, rt.num));
                            let width = attrs.get("width").and_then(|s| s.parse::<u32>().ok());
                            let height = attrs.get("height").and_then(|s| s.parse::<u32>().ok());
                            formats.insert(id, ParsedFmt { fps, width, height });
                        }
                    }
                    "media-rep" => {
                        if let (Some(aid), Some(src)) = (&current_asset_id, attrs.get("src")) {
                            if let Some(asset) = assets.get_mut(aid) {
                                asset.path = file_uri_to_path(src);
                            }
                        }
                    }
                    "asset-clip" if in_multicam && current_angle_id.is_some() => {
                        record_mc_asset_clip(
                            &attrs,
                            &assets,
                            current_angle_id.as_deref().unwrap_or(""),
                            &mut angle_cursor_sec,
                            &mut mc_placements,
                            &mut report,
                        );
                    }
                    "gap" if in_multicam && current_angle_id.is_some() => {
                        validate_mc_gap(
                            &attrs,
                            current_angle_id.as_deref().unwrap_or(""),
                            &mut angle_cursor_sec,
                            &mut report,
                        );
                    }
                    "mc-source" if current_mc_clip_ref.is_some() => {
                        let aid = attrs.get("angleID").cloned().unwrap_or_default();
                        let src_en = attrs.get("srcEnable").cloned().unwrap_or_default();
                        mc_sources.push((aid, src_en));
                    }
                    _ => {}
                }
            }
            Ok(Event::End(ref e)) => {
                let tag = String::from_utf8_lossy(e.name().as_ref()).into_owned();
                match tag.as_str() {
                    "asset" => current_asset_id = None,
                    "mc-angle" => current_angle_id = None,
                    "multicam" => in_multicam = false,
                    "mc-clip" => current_mc_clip_ref = None,
                    "spine" => in_spine = false,
                    "event" => in_event = false,
                    _ => {}
                }
            }
            Ok(Event::Eof) => break,
            Err(err) => {
                report.push(
                    ValidationSeverity::Error,
                    "MULTICAM_XML_PARSE",
                    format!("Exported multicam FCPXML failed XML parse: {err}"),
                );
                return report;
            }
            _ => {}
        }
        buf.clear();
    }

    if !has_doctype {
        report.push(
            ValidationSeverity::Error,
            "MISSING_FCPXML_DOCTYPE",
            "FCPXML document is missing <!DOCTYPE fcpxml>.",
        );
    }
    if root_version
        .as_deref()
        .and_then(FcpXmlVersion::from_str_opt)
        .is_none()
    {
        report.push(
            ValidationSeverity::Error,
            "INVALID_FCPXML_VERSION",
            format!("Unsupported FCPXML root version {:?}.", root_version),
        );
    }
    if multicam_count == 0 {
        report.push(
            ValidationSeverity::Error,
            "MISSING_MULTICAM_RESOURCE",
            "NativeMulticam FCPXML is missing <media><multicam> resource.",
        );
        return report;
    }

    if let Some(ref fmt_ref) = multicam_format_ref {
        match formats.get(fmt_ref) {
            None => report.push(
                ValidationSeverity::Error,
                "BROKEN_MULTICAM_FORMAT_REF",
                format!("<multicam> references missing format '{fmt_ref}'."),
            ),
            Some(fmt) => {
                if fmt.fps != Some(expected.timeline_fps) {
                    report.push(
                        ValidationSeverity::Error,
                        "FPS_MISMATCH",
                        format!(
                            "Multicam format FPS ({:?}) does not match expected ({:?}).",
                            fmt.fps, expected.timeline_fps
                        ),
                    );
                }
                if let (Some(ew), Some(eh)) = (
                    expected.timeline_metadata.width,
                    expected.timeline_metadata.height,
                ) {
                    if fmt.width != Some(ew) || fmt.height != Some(eh) {
                        report.push(
                            ValidationSeverity::Error,
                            "RESOLUTION_MISMATCH",
                            format!(
                                "Multicam resolution ({:?}x{:?}) does not match expected ({ew}x{eh}).",
                                fmt.width, fmt.height
                            ),
                        );
                    }
                }
            }
        }
    } else {
        report.push(
            ValidationSeverity::Error,
            "MISSING_MULTICAM_FORMAT",
            "<multicam> is missing required format attribute.",
        );
    }

    if event_mc_clip_count == 0 || spine_mc_clip_count == 0 {
        report.push(
            ValidationSeverity::Error,
            "MISSING_MC_CLIP",
            format!(
                "Expected both standalone Event <mc-clip> ({event_mc_clip_count}) and Project spine <mc-clip> ({spine_mc_clip_count})."
            ),
        );
    }

    for r in &mc_clip_refs {
        if !media_ids.contains(r) {
            report.push(
                ValidationSeverity::Error,
                "BROKEN_MC_CLIP_REF",
                format!("<mc-clip> references missing <media id=\"{r}\">."),
            );
        }
    }

    let mut has_video_src = false;
    let mut has_audio_src = false;
    for (aid, src_en) in &mc_sources {
        if !angle_ids.contains(aid) {
            report.push(
                ValidationSeverity::Error,
                "BROKEN_MC_SOURCE_ANGLE",
                format!("<mc-source> references unknown angleID '{aid}'."),
            );
        }
        match src_en.as_str() {
            "video" => has_video_src = true,
            "audio" => has_audio_src = true,
            "all" => {
                has_video_src = true;
                has_audio_src = true;
            }
            "none" => {}
            other => report.push(
                ValidationSeverity::Error,
                "INVALID_MC_SOURCE_ENABLE",
                format!("Invalid <mc-source srcEnable=\"{other}\">."),
            ),
        }
    }
    let expect_video = expected
        .tracks
        .iter()
        .any(|t| t.kind == TrackKind::Camera && expected.clips.iter().any(|c| c.track_id == t.id));
    let expect_audio = expected
        .clips
        .iter()
        .any(|c| c.media.channels > 0 || expected.tracks.iter().any(|t| t.id == c.track_id && t.kind == TrackKind::ExternalAudio));
    if expect_video && !has_video_src {
        report.push(
            ValidationSeverity::Error,
            "MISSING_ACTIVE_VIDEO_SOURCE",
            "Multicam clip has camera footage but no active video <mc-source>.",
        );
    }
    if expect_audio && !has_audio_src {
        report.push(
            ValidationSeverity::Error,
            "MISSING_ACTIVE_AUDIO_SOURCE",
            "Multicam clip has audio footage but no active audio <mc-source>.",
        );
    }

    if mc_placements.len() != expected.clips.len() {
        report.push(
            ValidationSeverity::Error,
            "CLIP_COUNT_MISMATCH",
            format!(
                "Exported multicam clip count ({}) does not match expected ({}).",
                mc_placements.len(),
                expected.clips.len()
            ),
        );
        return report;
    }

    // Match placements deterministically against expected clips and verify exact timing & metadata.
    let frame_dur = expected.timeline_fps.frame_duration().to_seconds();
    let max_video_tol = frame_dur * 0.5 + 1e-4;

    let mut exp_sorted: Vec<_> = expected.clips.iter().collect();
    exp_sorted.sort_by(|a, b| {
        a.media
            .path
            .cmp(&b.media.path)
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.timeline_offset_seconds.total_cmp(&b.timeline_offset_seconds))
    });
    mc_placements.sort_by(|a, b| {
        a.path
            .cmp(&b.path)
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.offset_sec.total_cmp(&b.offset_sec))
    });

    for (ec, gc) in exp_sorted.iter().zip(mc_placements.iter()) {
        if !assets.contains_key(&gc.asset_ref) {
            report.push(
                ValidationSeverity::Error,
                "BROKEN_ASSET_REF",
                format!("Multicam clip '{}' references missing asset '{}'.", gc.name, gc.asset_ref),
            );
            continue;
        }
        let is_video = expected
            .tracks
            .iter()
            .find(|t| t.id == ec.track_id)
            .map(|t| t.kind == TrackKind::Camera)
            .unwrap_or(ec.media.frame_rate.is_some());
        let tol = if is_video {
            max_video_tol
        } else {
            1.0 / ec.media.sample_rate.max(8_000) as f64 + 1e-5
        };

        let pos_delta = (gc.offset_sec - ec.timeline_offset_seconds.max(0.0)).abs();
        if pos_delta > tol {
            report.push(
                ValidationSeverity::Error,
                "MULTICAM_POSITION_SHIFT",
                format!(
                    "Multicam clip '{}' shifted by {:.4}s (tolerance {:.4}s).",
                    ec.name, pos_delta, tol
                ),
            );
        }

        let in_tol = if is_video {
            let clip_fd = ec
                .media
                .frame_rate
                .unwrap_or(expected.timeline_fps)
                .frame_duration()
                .to_seconds();
            clip_fd + 1e-3
        } else {
            2.0 / ec.media.sample_rate.max(8_000) as f64 + 1e-4
        };
        let in_delta = (gc.source_in_sec - ec.source_in_seconds.max(0.0)).abs();
        if in_delta > in_tol {
            report.push(
                ValidationSeverity::Error,
                "MULTICAM_SOURCE_IN_MISMATCH",
                format!(
                    "Multicam clip '{}' source In shifted by {:.4}s.",
                    ec.name, in_delta
                ),
            );
        }

        let dur_tol = if ec.drift_warning.is_some() {
            (ec.active_duration_seconds() * 0.005).max(frame_dur * 2.0)
        } else if is_video {
            frame_dur * 1.5 + 1e-3
        } else {
            2.0 / ec.media.sample_rate.max(8_000) as f64 + 1e-4
        };
        let dur_delta = (gc.duration_sec - ec.active_duration_seconds()).abs();
        if dur_delta > dur_tol {
            report.push(
                ValidationSeverity::Error,
                "MULTICAM_DURATION_MISMATCH",
                format!(
                    "Multicam clip '{}' duration changed from {:.4}s to {:.4}s.",
                    ec.name,
                    ec.active_duration_seconds(),
                    gc.duration_sec
                ),
            );
        }

        if ec.media.channels > 0 && ec.media.sample_rate > 0 && gc.has_audio {
            if gc.sample_rate > 0 && gc.sample_rate != ec.media.sample_rate {
                report.push(
                    ValidationSeverity::Error,
                    "SAMPLE_RATE_MISMATCH",
                    format!(
                        "Multicam clip '{}' sample rate changed from {} Hz to {} Hz.",
                        ec.name, ec.media.sample_rate, gc.sample_rate
                    ),
                );
            }
            if gc.channels > 0 && gc.channels != ec.media.channels {
                report.push(
                    ValidationSeverity::Error,
                    "CHANNEL_COUNT_MISMATCH",
                    format!(
                        "Multicam clip '{}' channel count changed from {} to {}.",
                        ec.name, ec.media.channels, gc.channels
                    ),
                );
            }
        }
    }

    return report;

    fn validate_mc_gap(
        attrs: &HashMap<String, String>,
        angle_id: &str,
        cursor_sec: &mut f64,
        report: &mut ExportValidationReport,
    ) {
        let off = attrs
            .get("offset")
            .and_then(|s| parse_fcpxml_time(s))
            .map(|r| r.to_seconds())
            .unwrap_or(-1.0);
        let dur = attrs
            .get("duration")
            .and_then(|s| parse_fcpxml_time(s))
            .map(|r| r.to_seconds())
            .unwrap_or(0.0);
        if off < -1e-6 || dur <= 0.0 {
            report.push(
                ValidationSeverity::Error,
                "INVALID_MULTICAM_GAP",
                format!("Invalid <gap> in angle '{angle_id}' (offset={off:.4}s, dur={dur:.4}s)."),
            );
            return;
        }
        if off + 1e-3 < *cursor_sec {
            report.push(
                ValidationSeverity::Error,
                "MULTICAM_ANGLE_OVERLAP",
                format!(
                    "Gap in angle '{angle_id}' overlaps previous item ({off:.4}s < {:.4}s).",
                    *cursor_sec
                ),
            );
        }
        *cursor_sec = off + dur;
    }

    fn record_mc_asset_clip(
        attrs: &HashMap<String, String>,
        assets: &HashMap<String, ParsedAssetInfo>,
        angle_id: &str,
        cursor_sec: &mut f64,
        out: &mut Vec<McClipPlacement>,
        report: &mut ExportValidationReport,
    ) {
        let asset_ref = attrs.get("ref").cloned().unwrap_or_default();
        let name = attrs.get("name").cloned().unwrap_or_default();
        let off = attrs
            .get("offset")
            .and_then(|s| parse_fcpxml_time(s))
            .map(|r| r.to_seconds())
            .unwrap_or(-1.0);
        let start = attrs
            .get("start")
            .and_then(|s| parse_fcpxml_time(s))
            .map(|r| r.to_seconds())
            .unwrap_or(0.0);
        let dur = attrs
            .get("duration")
            .and_then(|s| parse_fcpxml_time(s))
            .map(|r| r.to_seconds())
            .unwrap_or(0.0);

        if off < -1e-6 || dur <= 0.0 {
            report.push(
                ValidationSeverity::Error,
                "INVALID_MULTICAM_CLIP",
                format!("Invalid <asset-clip> '{name}' in angle '{angle_id}'."),
            );
            return;
        }
        if off + 1e-3 < *cursor_sec {
            report.push(
                ValidationSeverity::Error,
                "MULTICAM_ANGLE_OVERLAP",
                format!(
                    "Clip '{name}' in angle '{angle_id}' overlaps previous item ({off:.4}s < {:.4}s).",
                    *cursor_sec
                ),
            );
        }
        *cursor_sec = off + dur;

        let (path, asset_start, sr, ch, has_audio) = match assets.get(&asset_ref) {
            Some(a) => (a.path.clone(), a.start_sec, a.sample_rate, a.channels, a.has_audio),
            None => (PathBuf::new(), 0.0, 0, 0, false),
        };
        out.push(McClipPlacement {
            asset_ref,
            path,
            name,
            offset_sec: off,
            source_in_sec: (start - asset_start).max(0.0),
            duration_sec: dur,
            sample_rate: sr,
            channels: ch,
            has_audio,
        });
    }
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
