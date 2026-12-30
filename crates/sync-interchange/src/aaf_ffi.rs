use crate::aaf::{AafExportPlan, AafSegment};
use crate::fcpxml::InterchangeError;
use std::ffi::{c_char, c_int, CStr, CString};
use std::path::Path;
use std::ptr;

#[repr(C)]
#[allow(dead_code)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RsaafStatus {
    Ok = 0,
    ErrInvalidArg = 1,
    ErrValidation = 2,
    ErrSdkNotLinked = 3,
    ErrSdkFailure = 4,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RsaafSegmentKind {
    Filler = 0,
    Clip = 1,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
struct RsaafEditRate {
    numerator: i32,
    denominator: i32,
}

#[repr(C)]
struct RsaafSegment {
    kind: RsaafSegmentKind,
    length_units: i64,
    source_start_units: i64,
    clip_name: *const c_char,
    media_uri: *const c_char,
    umid_hex: *const c_char,
    sample_rate: u32,
    channels: u16,
    muted: u8,
}

#[repr(C)]
struct RsaafTrack {
    slot_id: u32,
    name: *const c_char,
    is_video: u8,
    edit_rate: RsaafEditRate,
    segments: *const RsaafSegment,
    segment_count: usize,
}

#[repr(C)]
struct RsaafTimeline {
    name: *const c_char,
    edit_rate: RsaafEditRate,
    start_tc_frames: i64,
    drop_frame: u8,
    tracks: *const RsaafTrack,
    track_count: usize,
}

extern "C" {
    fn rsaaf_has_amwa_sdk() -> c_int;
    fn rsaaf_validate_timeline(
        timeline: *const RsaafTimeline,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> RsaafStatus;
    fn rsaaf_export_linked_aaf(
        timeline: *const RsaafTimeline,
        out_path: *const c_char,
        err_buf: *mut c_char,
        err_cap: usize,
    ) -> RsaafStatus;
}

/// Returns true if `native/aaf-shim` was compiled with `AMWA_AAF_SDK_ROOT` linked.
pub fn has_amwa_aaf_sdk() -> bool {
    unsafe { rsaaf_has_amwa_sdk() != 0 }
}

struct MarshaledTimeline {
    // Keep all CStrings and backing Vecs alive for the duration of the FFI call.
    _strings: Vec<CString>,
    _segment_vecs: Vec<Vec<RsaafSegment>>,
    tracks: Vec<RsaafTrack>,
    timeline_name: CString,
    plan_edit_rate: RsaafEditRate,
    start_tc_frames: i64,
    drop_frame: u8,
}

impl MarshaledTimeline {
    fn from_plan(plan: &AafExportPlan) -> Result<Self, InterchangeError> {
        let mut strings: Vec<CString> = Vec::new();
        let mut segment_vecs: Vec<Vec<RsaafSegment>> = Vec::with_capacity(plan.tracks.len());
        let mut tracks: Vec<RsaafTrack> = Vec::with_capacity(plan.tracks.len());

        let timeline_name = to_cstring(&plan.timeline_name)?;

        for tr in &plan.tracks {
            let mut segs: Vec<RsaafSegment> = Vec::with_capacity(tr.segments.len());
            for seg in &tr.segments {
                match seg {
                    AafSegment::Filler { length_units } => {
                        segs.push(RsaafSegment {
                            kind: RsaafSegmentKind::Filler,
                            length_units: *length_units,
                            source_start_units: 0,
                            clip_name: ptr::null(),
                            media_uri: ptr::null(),
                            umid_hex: ptr::null(),
                            sample_rate: 0,
                            channels: 0,
                            muted: 0,
                        });
                    }
                    AafSegment::Clip {
                        length_units,
                        source_start_units,
                        clip_name,
                        media_uri,
                        umid_hex,
                        sample_rate,
                        channels,
                        muted,
                    } => {
                        let c_name = to_cstring(clip_name)?;
                        let c_uri = to_cstring(media_uri)?;
                        let c_umid = to_cstring(umid_hex)?;
                        let p_name = c_name.as_ptr();
                        let p_uri = c_uri.as_ptr();
                        let p_umid = c_umid.as_ptr();
                        strings.push(c_name);
                        strings.push(c_uri);
                        strings.push(c_umid);

                        segs.push(RsaafSegment {
                            kind: RsaafSegmentKind::Clip,
                            length_units: *length_units,
                            source_start_units: *source_start_units,
                            clip_name: p_name,
                            media_uri: p_uri,
                            umid_hex: p_umid,
                            sample_rate: *sample_rate,
                            channels: *channels,
                            muted: u8::from(*muted),
                        });
                    }
                }
            }

            let c_track_name = to_cstring(&tr.name)?;
            let p_track_name = c_track_name.as_ptr();
            strings.push(c_track_name);

            let seg_ptr = if segs.is_empty() {
                ptr::null()
            } else {
                segs.as_ptr()
            };
            let seg_len = segs.len();
            segment_vecs.push(segs);

            tracks.push(RsaafTrack {
                slot_id: tr.slot_id,
                name: p_track_name,
                is_video: u8::from(tr.is_video),
                edit_rate: RsaafEditRate {
                    numerator: tr.edit_rate.numerator,
                    denominator: tr.edit_rate.denominator,
                },
                segments: seg_ptr,
                segment_count: seg_len,
            });
        }

        Ok(Self {
            _strings: strings,
            _segment_vecs: segment_vecs,
            tracks,
            timeline_name,
            plan_edit_rate: RsaafEditRate {
                numerator: plan.edit_rate.numerator,
                denominator: plan.edit_rate.denominator,
            },
            start_tc_frames: plan.start_tc_frames,
            drop_frame: u8::from(plan.drop_frame),
        })
    }

    fn as_raw_timeline(&self) -> RsaafTimeline {
        RsaafTimeline {
            name: self.timeline_name.as_ptr(),
            edit_rate: self.plan_edit_rate,
            start_tc_frames: self.start_tc_frames,
            drop_frame: self.drop_frame,
            tracks: if self.tracks.is_empty() {
                ptr::null()
            } else {
                self.tracks.as_ptr()
            },
            track_count: self.tracks.len(),
        }
    }
}

/// Validate an `AafExportPlan` directly across the linked C++ `resolve_aaf_shim` ABI.
pub fn validate_aaf_plan_native(plan: &AafExportPlan) -> Result<(), InterchangeError> {
    let marshaled = MarshaledTimeline::from_plan(plan)?;
    let raw = marshaled.as_raw_timeline();
    let mut err_buf = [0 as c_char; 512];

    let status = unsafe { rsaaf_validate_timeline(&raw, err_buf.as_mut_ptr(), err_buf.len()) };
    if status == RsaafStatus::Ok {
        Ok(())
    } else {
        Err(InterchangeError::Aaf(read_err_buf(&err_buf, status)))
    }
}

/// Export a binary linked-media `.aaf` file via the linked C++ AMWA AAF SDK shim.
/// Returns a descriptive error if built without `AMWA_AAF_SDK_ROOT` linked.
pub fn export_linked_aaf_native(
    plan: &AafExportPlan,
    out_path: &Path,
) -> Result<(), InterchangeError> {
    let marshaled = MarshaledTimeline::from_plan(plan)?;
    let raw = marshaled.as_raw_timeline();
    let c_out = to_cstring(&out_path.to_string_lossy())?;
    let mut err_buf = [0 as c_char; 512];

    let status = unsafe {
        rsaaf_export_linked_aaf(&raw, c_out.as_ptr(), err_buf.as_mut_ptr(), err_buf.len())
    };
    if status == RsaafStatus::Ok {
        Ok(())
    } else {
        Err(InterchangeError::Aaf(read_err_buf(&err_buf, status)))
    }
}

fn to_cstring(s: &str) -> Result<CString, InterchangeError> {
    CString::new(s).map_err(|_| {
        InterchangeError::Aaf(format!("String contains interior NUL byte: {s:?}"))
    })
}

fn read_err_buf(buf: &[c_char], status: RsaafStatus) -> String {
    let msg = unsafe { CStr::from_ptr(buf.as_ptr()) }
        .to_string_lossy()
        .into_owned();
    if msg.is_empty() {
        format!("AAF shim returned status {status:?}")
    } else {
        msg
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::aaf::{build_aaf_export_plan, AafExportOptions};
    use std::path::PathBuf;
    use sync_model::{FrameRate, MediaMetadata, Project, TrackKind};

    #[test]
    fn marshals_rust_aaf_plan_through_cpp_shim_validation() {
        let mut p = Project::new("Native FFI AAF Test", FrameRate::Fps23_976);
        let cam = p.add_track("Cam A", TrackKind::Camera);
        let rec = p.add_track("Zoom", TrackKind::ExternalAudio);

        let c0 = p.add_clip(
            cam,
            "C0001.MP4",
            MediaMetadata {
                path: PathBuf::from("/Volumes/CardA/C0001.MP4"),
                file_size: 4096,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 15.0,
                frame_rate: Some(FrameRate::Fps23_976),
                start_timecode: None,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
            },
            "hash_a".into(),
        );
        let c1 = p.add_clip(
            rec,
            "Zoom.wav",
            MediaMetadata {
                path: PathBuf::from("/Volumes/Zoom/Zoom.wav"),
                file_size: 8192,
                sample_rate: 48_000,
                channels: 2,
                duration_seconds: 25.0,
                frame_rate: None,
                start_timecode: None,
                creation_timestamp_unix: None,
                audio_ltc_seconds: None,
                is_vfr: false,
                ..Default::default()
            },
            "hash_z".into(),
        );
        p.clips[c0.0 as usize].timeline_offset_seconds = 3.0;
        p.clips[c1.0 as usize].timeline_offset_seconds = 0.0;

        let plan = build_aaf_export_plan(&p, &AafExportOptions::default());
        validate_aaf_plan_native(&plan).expect("C++ shim validation failed");

        if !has_amwa_aaf_sdk() {
            let err = export_linked_aaf_native(&plan, Path::new("/tmp/test_stub.aaf"))
                .expect_err("expected SDK_NOT_LINKED without AMWA SDK");
            assert!(
                err.to_string().contains("AMWA AAF SDK not linked"),
                "unexpected err: {err}"
            );
        }
    }
}
