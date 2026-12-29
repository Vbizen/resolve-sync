pub mod aaf;
pub mod aaf_ffi;
pub mod fcpxml;
pub mod otio;
pub mod uri;
pub mod validate;
pub mod xmeml;

pub use aaf::{
    build_aaf_export_plan, project_from_aaf_import_json, smpte_basic_umid_hex, AafEditRate,
    AafExportOptions, AafExportPlan, AafSegment, AafTrackPlan,
};
pub use aaf_ffi::{export_linked_aaf_native, has_amwa_aaf_sdk, validate_aaf_plan_native};
pub use fcpxml::{
    export_fcpxml, parse_fcpxml, parse_fcpxml_time, FcpXmlExportOptions, FcpXmlTimelineMode,
    FcpXmlVersion, InterchangeError,
};
pub use otio::{export_otio, parse_otio, OtioExportOptions};
pub use uri::{file_uri_to_path, path_to_file_uri};
pub use validate::{
    atomic_write_bytes, atomic_write_fcpxmld_bundle, atomic_write_string,
    validate_exported_output, validate_fcpxml_output, validate_project_for_export,
    ExportFormatKind, ExportValidationReport, ValidationIssue, ValidationSeverity,
};
pub use xmeml::{export_xmeml, parse_xmeml, XmemlExportOptions};

/// Auto-detect and parse an OpenTimelineIO (`.otio`), FCPXML (`.fcpxml` v1.8–v1.14),
/// or Final Cut Pro 7 XML (`<xmeml version="4|5">` `.xml`) timeline from text content.
pub fn parse_resolve_timeline_xml(content: &str) -> Result<sync_model::Project, InterchangeError> {
    let trimmed = content.trim_start();
    if trimmed.starts_with('{') {
        return parse_otio(content);
    }
    let head = &trimmed[..trimmed.len().min(2048)];
    let lower = head.to_ascii_lowercase();
    if lower.contains("<xmeml") {
        parse_xmeml(content)
    } else if lower.contains("<fcpxml") {
        parse_fcpxml(content)
    } else {
        parse_fcpxml(content).or_else(|_| parse_xmeml(content))
    }
}

/// Parse a timeline file or `.fcpxmld` bundle directory from disk.
/// Supports `.otio`, `.fcpxml`, `.fcpxmld` (`Info.fcpxml` inside bundle), and `.xml`.
pub fn parse_timeline_file(path: &std::path::Path) -> Result<sync_model::Project, InterchangeError> {
    let is_bundle = path.is_dir();
    let target = if is_bundle {
        let info = path.join("Info.fcpxml");
        if info.exists() {
            info
        } else {
            return Err(InterchangeError::InvalidFcpxml(format!(
                "Bundle directory {} does not contain Info.fcpxml",
                path.display()
            )));
        }
    } else {
        path.to_path_buf()
    };
    let text = std::fs::read_to_string(&target)?;
    let mut project = parse_resolve_timeline_xml(&text)?;
    if is_bundle {
        project.timeline_metadata.imported_format =
            Some(sync_model::ImportedTimelineFormat::FcpxmldBundle);
    }
    Ok(project)
}
