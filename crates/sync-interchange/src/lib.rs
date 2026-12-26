pub mod aaf;
pub mod aaf_ffi;
pub mod fcpxml;
pub mod otio;
pub mod uri;
pub mod xmeml;

pub use aaf::{
    build_aaf_export_plan, smpte_basic_umid_hex, AafEditRate, AafExportOptions, AafExportPlan,
    AafSegment, AafTrackPlan,
};
pub use aaf_ffi::{export_linked_aaf_native, has_amwa_aaf_sdk, validate_aaf_plan_native};
pub use fcpxml::{
    export_fcpxml, parse_fcpxml, parse_fcpxml_time, FcpXmlExportOptions, FcpXmlTimelineMode,
    FcpXmlVersion, InterchangeError,
};
pub use otio::{export_otio, OtioExportOptions};
pub use uri::{file_uri_to_path, path_to_file_uri};
pub use xmeml::{export_xmeml, parse_xmeml, XmemlExportOptions};

/// Auto-detect and parse either an FCPXML (v1.8–v1.11 `.fcpxml`) or Final Cut Pro 7 XML
/// (`<xmeml version="4|5">` `.xml`) timeline exported from DaVinci Resolve.
pub fn parse_resolve_timeline_xml(xml: &str) -> Result<sync_model::Project, InterchangeError> {
    let head = &xml[..xml.len().min(2048)];
    let lower = head.to_ascii_lowercase();
    if lower.contains("<xmeml") {
        parse_xmeml(xml)
    } else if lower.contains("<fcpxml") {
        parse_fcpxml(xml)
    } else {
        // Fallback: try FCPXML then XMEML
        parse_fcpxml(xml).or_else(|_| parse_xmeml(xml))
    }
}
