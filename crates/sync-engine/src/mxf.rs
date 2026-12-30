use crate::decoder::DecodeError;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::{BufReader, ErrorKind, Read, Seek, SeekFrom};
use std::path::Path;
use sync_dsp::analyze_multichannel_audio;
use sync_model::{FrameRate, MediaMetadata, RationalTime};

/// Universal Label (UL) prefix for all SMPTE ST 377-1 / ST 336 KLV packets.
const SMPTE_UL_PREFIX: [u8; 4] = [0x06, 0x0E, 0x2B, 0x34];

/// Header metadata local-set prefix (`06 0E 2B 34 02 53 01 01 0D 01 01 01 01 01`).
const METADATA_SET_PREFIX: [u8; 14] = [
    0x06, 0x0E, 0x2B, 0x34, 0x02, 0x53, 0x01, 0x01, 0x0D, 0x01, 0x01, 0x01, 0x01, 0x01,
];

/// Generic Container Essence Element prefix (`06 0E 2B 34 01 02 01 01 0D 01 03 01`).
const GC_ESSENCE_PREFIX: [u8; 12] = [
    0x06, 0x0E, 0x2B, 0x34, 0x01, 0x02, 0x01, 0x01, 0x0D, 0x01, 0x03, 0x01,
];

#[derive(Debug, Default, Clone)]
struct MxfHeaderInfo {
    video_fps: Option<FrameRate>,
    video_fps_float: Option<f64>,
    video_duration_frames: Option<u64>,
    audio_sample_rate: Option<u32>,
    audio_descriptor_channels: Vec<u32>,
    audio_bits_per_sample: Option<u32>,
    audio_duration_frames: Option<u64>,
    audio_is_compressed: bool,
    start_timecode: Option<RationalTime>,
}

/// Fast pure-Rust SMPTE ST 377-1 MXF header probe.
///
/// Extracts Material Package Start Timecode, Video FPS, duration, sample rate,
/// and audio channel count in milliseconds without calling external `ffprobe`,
/// skipping picture essence KLV payloads via `seek()`.
pub fn probe_mxf(path: &Path) -> Result<MediaMetadata, DecodeError> {
    let fs_meta = std::fs::metadata(path).map_err(|e| {
        if e.kind() == ErrorKind::NotFound {
            DecodeError::NotFound(path.to_path_buf())
        } else {
            DecodeError::Io(e)
        }
    })?;
    let file = File::open(path).map_err(|e| {
        if e.kind() == ErrorKind::NotFound {
            DecodeError::NotFound(path.to_path_buf())
        } else {
            DecodeError::Io(e)
        }
    })?;
    let mut reader = BufReader::with_capacity(256 * 1024, file);
    let info = parse_mxf_header(&mut reader, path)?;

    let sample_rate = info.audio_sample_rate.unwrap_or(48_000).max(8_000);
    let total_channels: u16 = if info.audio_descriptor_channels.is_empty() {
        2
    } else {
        let sum: u32 = info.audio_descriptor_channels.iter().sum();
        sum.clamp(1, 32) as u16
    };

    let duration_seconds = if let (Some(frames), Some(fps)) =
        (info.video_duration_frames, info.video_fps_float)
    {
        if fps > 0.0 && frames > 0 {
            frames as f64 / fps
        } else {
            0.0
        }
    } else if let Some(a_frames) = info.audio_duration_frames {
        if a_frames > 0 {
            a_frames as f64 / sample_rate as f64
        } else {
            0.0
        }
    } else {
        0.0
    };

    if duration_seconds <= 0.0 && info.video_fps.is_none() && info.audio_sample_rate.is_none() {
        return Err(DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: "unrecognized or empty MXF header metadata".to_string(),
        });
    }

    let creation_timestamp_unix = fs_meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64);

    Ok(MediaMetadata {
        path: path.to_path_buf(),
        file_size: fs_meta.len(),
        sample_rate,
        channels: total_channels,
        duration_seconds: duration_seconds.max(0.01),
        frame_rate: info.video_fps,
        start_timecode: info.start_timecode,
        creation_timestamp_unix,
        audio_ltc_seconds: None,
        is_vfr: false,
        ..Default::default()
    })
}

/// Pure-Rust MXF uncompressed PCM audio decoder (`BWF` SMPTE 382M & `AES3` SMPTE 331M).
///
/// Seeks directly past video essence KLV packets so multi-gigabyte 4K/6K MXF files
/// from Sony FX6/FX9/FS7/Burano, Canon C70/C80/C300/C500, Panasonic EVA1, and ARRI
/// decode audio at near-disk-bandwidth speed without Homebrew `ffmpeg`.
///
/// Automatically inspects all audio channels (up to 8) via `analyze_multichannel_audio`
/// to reject LTC timecode tracks and pick the cleanest speech/ambient channel, while
/// returning any detected non-destructive `audio_ltc_seconds`.
pub fn decode_mxf_mono_pcm(
    path: &Path,
    target_sample_rate: u32,
) -> Result<(Vec<f32>, Option<f64>), DecodeError> {
    let file = File::open(path).map_err(|e| {
        if e.kind() == ErrorKind::NotFound {
            DecodeError::NotFound(path.to_path_buf())
        } else {
            DecodeError::Io(e)
        }
    })?;
    let mut reader = BufReader::with_capacity(512 * 1024, file);
    let info = parse_mxf_header(&mut reader, path)?;

    if info.audio_is_compressed {
        return Err(DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: "MXF uses compressed audio essence; delegate to ffmpeg fallback".to_string(),
        });
    }

    let sample_rate = info.audio_sample_rate.unwrap_or(48_000).max(8_000);
    let bits = info.audio_bits_per_sample.unwrap_or(24);
    let bytes_per_sample: usize = match bits {
        16 => 2,
        24 => 3,
        32 => 4,
        _ => {
            return Err(DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: format!("unsupported MXF PCM bit depth: {bits}"),
            });
        }
    };

    // Rewind and scan all KLV packets, seeking past non-sound essence elements.
    reader.seek(SeekFrom::Start(0))?;

    // Track sound elements by their 4-byte GC Item+Track key (`ul[12..16]`).
    // Single-track interleaved BWF has 1 key with N channels; multi-track Sony FX6/FX9
    // OP1a MXF has 4 or 8 separate mono track keys (`0x16040100..0x16040103`).
    let mut track_buffers: BTreeMap<u32, Vec<u8>> = BTreeMap::new();
    let mut track_is_aes3_331m: BTreeMap<u32, bool> = BTreeMap::new();

    // Limit total raw PCM captured per file to ~256 MB (~22 min @ 8ch 24-bit 48kHz,
    // or ~90 min @ 2ch 24-bit 48kHz) — plenty for normal takes; huge multi-hour files
    // still decode safely if capped or stream-decimated.
    let mut total_audio_bytes: usize = 0;
    const MAX_RAW_AUDIO_BYTES: usize = 512 * 1024 * 1024;

    while let Some((ul, len)) = read_klv_header(&mut reader)? {
        if ul[0..12] == GC_ESSENCE_PREFIX && ul[12] == 0x16 {
            // Generic Container Sound Element (0x16)
            let key = u32::from_be_bytes([ul[12], ul[13], ul[14], ul[15]]);
            let is_aes3 = ul[14] == 0x03 || ul[14] == 0x04;
            track_is_aes3_331m.entry(key).or_insert(is_aes3);

            let chunk_len = len as usize;
            if chunk_len > 0 && total_audio_bytes + chunk_len <= MAX_RAW_AUDIO_BYTES {
                let buf = track_buffers.entry(key).or_default();
                let start = buf.len();
                buf.resize(start + chunk_len, 0);
                if reader.read_exact(&mut buf[start..]).is_err() {
                    buf.truncate(start);
                    break;
                }
                total_audio_bytes += chunk_len;
            } else {
                // Skip overflow or empty packet cleanly
                if reader.seek(SeekFrom::Current(len as i64)).is_err() {
                    break;
                }
            }
        } else {
            // Fast-skip picture essence (0x15), fill, partition packs, index tables, etc.
            if len > 0 && reader.seek(SeekFrom::Current(len as i64)).is_err() {
                break;
            }
        }
    }

    if track_buffers.is_empty() {
        return Err(DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: "no uncompressed MXF sound essence packets found".to_string(),
        });
    }

    // Step 1: Unpack at most the first 30s per channel for LTC + anti-phase + speech analysis
    // so multi-track Sony FX6/FX9/Canon MXF clips never allocate full-length f32 buffers for unused channels.
    let probe_max_frames = (sample_rate as usize) * 30;
    let num_sound_keys = track_buffers.len();
    let mut track_entries: Vec<(u32, usize, Vec<u8>)> = Vec::with_capacity(num_sound_keys);
    let mut probe_channels: Vec<Vec<f32>> = Vec::new();
    let mut channel_origin: Vec<(usize /*track_entry_idx*/, usize /*local_ch*/)> = Vec::new();

    for (idx, (key, raw)) in track_buffers.into_iter().enumerate() {
        if probe_channels.len() >= 8 {
            break;
        }
        let _is_aes3 = *track_is_aes3_331m.get(&key).unwrap_or(&false);
        let desc_ch = info
            .audio_descriptor_channels
            .get(idx)
            .copied()
            .unwrap_or_else(|| {
                if num_sound_keys == 1 {
                    info.audio_descriptor_channels.first().copied().unwrap_or(2)
                } else {
                    1
                }
            })
            .clamp(1, 8) as usize;

        let frame_bytes = bytes_per_sample * desc_ch;
        let probe_byte_limit = (probe_max_frames.saturating_mul(frame_bytes)).min(raw.len());
        let unpacked_probe = decode_packed_pcm_le(&raw[..probe_byte_limit], bytes_per_sample, desc_ch);
        let entry_idx = track_entries.len();
        track_entries.push((key, desc_ch, raw));

        for (local_ch, ch_vec) in unpacked_probe.into_iter().enumerate() {
            if probe_channels.len() < 8 && !ch_vec.is_empty() {
                probe_channels.push(ch_vec);
                channel_origin.push((entry_idx, local_ch));
            }
        }
    }

    if probe_channels.is_empty() || probe_channels.iter().all(|c| c.is_empty()) {
        return Err(DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: "MXF sound essence decoded 0 audio samples".to_string(),
        });
    }

    let (winner_flat_idx, detected_ltc) = if probe_channels.len() == 1 {
        let ltc = sync_dsp::decode_ltc_channel(&probe_channels[0], sample_rate)
            .map(|r| r.start_seconds);
        (0usize, ltc)
    } else {
        let analysis = analyze_multichannel_audio(&probe_channels, sample_rate);
        let ltc = analysis.ltc.map(|r| r.start_seconds);
        let idx = analysis.best_speech_channel.min(probe_channels.len() - 1);
        (idx, ltc)
    };
    drop(probe_channels);

    // Step 2: Retain ONLY the winning track buffer and unpack+stream-resample ONLY the winning channel.
    let (win_entry_idx, win_local_ch) = channel_origin[winner_flat_idx];
    let (_, win_desc_ch, win_raw) = track_entries.swap_remove(win_entry_idx);
    drop(track_entries);

    let frame_bytes = bytes_per_sample * win_desc_ch;
    if frame_bytes == 0 || win_raw.len() < frame_bytes {
        return Err(DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: "MXF winning sound essence empty".to_string(),
        });
    }
    let total_frames = win_raw.len() / frame_bytes;
    let est_out = ((total_frames as f64) * (target_sample_rate as f64) / (sample_rate as f64))
        .ceil() as usize;
    let mut streamer = sync_dsp::StreamingMonoResampler::new(sample_rate, target_sample_rate, est_out);
    let chunk_frames = 16_384usize;
    let mut mono_chunk = Vec::with_capacity(chunk_frames);
    let mut frame_idx = 0usize;
    while frame_idx < total_frames {
        let end_frame = (frame_idx + chunk_frames).min(total_frames);
        mono_chunk.clear();
        decode_single_channel_le(
            &win_raw[frame_idx * frame_bytes..end_frame * frame_bytes],
            bytes_per_sample,
            win_desc_ch,
            win_local_ch,
            &mut mono_chunk,
        );
        streamer.push(&mono_chunk);
        frame_idx = end_frame;
    }

    Ok((streamer.finish(), detected_ltc))
}

fn decode_single_channel_le(
    raw: &[u8],
    bytes_per_sample: usize,
    channels: usize,
    target_ch: usize,
    out: &mut Vec<f32>,
) {
    let ch = channels.max(1);
    let target = target_ch.min(ch - 1);
    let frame_bytes = bytes_per_sample * ch;
    if frame_bytes == 0 || raw.len() < frame_bytes {
        return;
    }
    let frames = raw.len() / frame_bytes;
    match bytes_per_sample {
        2 => {
            let inv = 1.0 / 32768.0f32;
            for f in 0..frames {
                let off = f * frame_bytes + target * 2;
                let s = i16::from_le_bytes([raw[off], raw[off + 1]]);
                out.push(s as f32 * inv);
            }
        }
        3 => {
            let inv = 1.0 / 8_388_608.0f32;
            for f in 0..frames {
                let off = f * frame_bytes + target * 3;
                let b0 = raw[off] as i32;
                let b1 = (raw[off + 1] as i32) << 8;
                let b2 = (raw[off + 2] as i8 as i32) << 16;
                out.push((b0 | b1 | b2) as f32 * inv);
            }
        }
        4 => {
            let inv = 1.0 / 2_147_483_648.0f32;
            for f in 0..frames {
                let off = f * frame_bytes + target * 4;
                let s = i32::from_le_bytes([raw[off], raw[off + 1], raw[off + 2], raw[off + 3]]);
                out.push(s as f32 * inv);
            }
        }
        _ => {}
    }
}

fn decode_packed_pcm_le(raw: &[u8], bytes_per_sample: usize, channels: usize) -> Vec<Vec<f32>> {
    let ch = channels.max(1);
    let frame_bytes = bytes_per_sample * ch;
    if frame_bytes == 0 || raw.len() < frame_bytes {
        return Vec::new();
    }
    let frames = raw.len() / frame_bytes;
    let mut out: Vec<Vec<f32>> = (0..ch).map(|_| Vec::with_capacity(frames)).collect();

    match bytes_per_sample {
        2 => {
            let inv = 1.0 / 32768.0f32;
            for f in 0..frames {
                let base = f * frame_bytes;
                for c in 0..ch {
                    let off = base + c * 2;
                    let s = i16::from_le_bytes([raw[off], raw[off + 1]]);
                    out[c].push(s as f32 * inv);
                }
            }
        }
        3 => {
            let inv = 1.0 / 8_388_608.0f32;
            for f in 0..frames {
                let base = f * frame_bytes;
                for c in 0..ch {
                    let off = base + c * 3;
                    let b0 = raw[off] as i32;
                    let b1 = (raw[off + 1] as i32) << 8;
                    let b2 = (raw[off + 2] as i8 as i32) << 16; // sign-extend top byte
                    let s = b0 | b1 | b2;
                    out[c].push(s as f32 * inv);
                }
            }
        }
        4 => {
            let inv = 1.0 / 2_147_483_648.0f32;
            for f in 0..frames {
                let base = f * frame_bytes;
                for c in 0..ch {
                    let off = base + c * 4;
                    let s = i32::from_le_bytes([raw[off], raw[off + 1], raw[off + 2], raw[off + 3]]);
                    out[c].push(s as f32 * inv);
                }
            }
        }
        _ => {}
    }

    out
}

fn parse_mxf_header<R: Read + Seek>(
    reader: &mut R,
    path: &Path,
) -> Result<MxfHeaderInfo, DecodeError> {
    let mut info = MxfHeaderInfo::default();
    let mut found_any_smpte = false;
    let mut seen_header_metadata = false;
    let mut scanned_packets = 0usize;

    // Scan header metadata packets (stop once we hit Body Essence after reading metadata,
    // or after 4096 KLV packets / 16 MB of header data).
    while scanned_packets < 4096 {
        let Some((ul, len)) = read_klv_header(reader)? else {
            break;
        };
        scanned_packets += 1;

        if ul[0..4] != SMPTE_UL_PREFIX {
            if !found_any_smpte {
                return Err(DecodeError::Unsupported {
                    path: path.to_path_buf(),
                    reason: "not a valid SMPTE MXF file (missing KLV UL prefix)".to_string(),
                });
            }
            break;
        }
        found_any_smpte = true;

        // If we already parsed header metadata and reached the essence body, stop immediately!
        if seen_header_metadata && ul[0..12] == GC_ESSENCE_PREFIX {
            break;
        }

        // Only parse local-tag metadata sets (usually < 64 KB each)
        if ul[0..14] == METADATA_SET_PREFIX && len <= 256 * 1024 {
            seen_header_metadata = true;
            let set_id = u16::from_be_bytes([ul[14], ul[15]]);
            let mut payload = vec![0u8; len as usize];
            reader.read_exact(&mut payload)?;

            match set_id {
                // TimecodeComponent (0x1400)
                0x1400 => parse_timecode_component(&payload, &mut info),
                // Generic Picture / CDCI / RGBA / MPEG Video Essence Descriptor
                0x2700 | 0x2800 | 0x2900 | 0x5100 => parse_picture_descriptor(&payload, &mut info),
                // Generic Sound / AES3 / Wave Audio Essence Descriptor
                0x4200 | 0x4700 | 0x4800 => parse_sound_descriptor(&payload, &mut info),
                _ => {}
            }
        } else if len > 0 {
            if reader.seek(SeekFrom::Current(len as i64)).is_err() {
                break;
            }
        }
    }

    if !found_any_smpte {
        return Err(DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: "file does not contain SMPTE MXF KLV structure".to_string(),
        });
    }

    Ok(info)
}

fn read_klv_header<R: Read>(reader: &mut R) -> Result<Option<([u8; 16], u64)>, DecodeError> {
    let mut ul = [0u8; 16];
    match reader.read_exact(&mut ul) {
        Ok(()) => {}
        Err(e) if e.kind() == ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(DecodeError::Io(e)),
    }

    let mut first = [0u8; 1];
    match reader.read_exact(&mut first) {
        Ok(()) => {}
        Err(e) if e.kind() == ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(DecodeError::Io(e)),
    }

    let len = if (first[0] & 0x80) == 0 {
        first[0] as u64
    } else {
        let count = (first[0] & 0x7F) as usize;
        if count == 0 || count > 8 {
            return Ok(None);
        }
        let mut buf = [0u8; 8];
        reader.read_exact(&mut buf[8 - count..8])?;
        u64::from_be_bytes(buf)
    };

    Ok(Some((ul, len)))
}

fn iter_local_tags(payload: &[u8], mut f: impl FnMut(u16, &[u8])) {
    let mut pos = 0usize;
    while pos + 4 <= payload.len() {
        let tag = u16::from_be_bytes([payload[pos], payload[pos + 1]]);
        let len = u16::from_be_bytes([payload[pos + 2], payload[pos + 3]]) as usize;
        pos += 4;
        if pos + len > payload.len() {
            break;
        }
        f(tag, &payload[pos..pos + len]);
        pos += len;
    }
}

fn parse_timecode_component(payload: &[u8], info: &mut MxfHeaderInfo) {
    let mut start_frames: Option<i64> = None;
    let mut rounded_base: Option<u16> = None;
    let mut drop_frame: bool = false;

    iter_local_tags(payload, |tag, val| match tag {
        0x1501 if val.len() == 8 => {
            start_frames = Some(i64::from_be_bytes(val.try_into().unwrap()));
        }
        0x1502 if val.len() == 2 => {
            rounded_base = Some(u16::from_be_bytes([val[0], val[1]]));
        }
        0x1503 if !val.is_empty() => {
            drop_frame = val[0] != 0;
        }
        _ => {}
    });

    if let (Some(frames), Some(base)) = (start_frames, rounded_base) {
        if frames >= 0 && base > 0 {
            let nominal_fps = match base {
                24 => info.video_fps.unwrap_or(FrameRate::Fps23_976),
                25 => FrameRate::Fps25,
                30 => {
                    if drop_frame {
                        FrameRate::Fps29_97
                    } else {
                        info.video_fps.unwrap_or(FrameRate::Fps29_97)
                    }
                }
                50 => FrameRate::Fps50,
                60 => info.video_fps.unwrap_or(FrameRate::Fps59_94),
                _ => info.video_fps.unwrap_or(FrameRate::Fps23_976),
            };
            let fd = nominal_fps.frame_duration();
            let tc = RationalTime::new(frames * fd.num, fd.den);
            // Prefer the first TimecodeComponent (Material Package), unless it was 00:00:00:00
            // and a subsequent Source Package TimecodeComponent has a real non-zero TC.
            let should_replace = match info.start_timecode {
                None => true,
                Some(existing) => existing.num == 0 && tc.num > 0,
            };
            if should_replace {
                info.start_timecode = Some(tc);
            }
        }
    }
}

fn parse_picture_descriptor(payload: &[u8], info: &mut MxfHeaderInfo) {
    iter_local_tags(payload, |tag, val| match tag {
        0x3001 if val.len() == 8 => {
            let num = i32::from_be_bytes(val[0..4].try_into().unwrap());
            let den = i32::from_be_bytes(val[4..8].try_into().unwrap());
            if num > 0 && den > 0 {
                let fps = num as f64 / den as f64;
                if (12.0..=240.0).contains(&fps) {
                    info.video_fps_float = Some(fps);
                    info.video_fps = FrameRate::from_approx_fps(fps);
                }
            }
        }
        0x3002 if val.len() == 8 => {
            let dur = i64::from_be_bytes(val.try_into().unwrap());
            if dur > 0 {
                info.video_duration_frames = Some(dur as u64);
            }
        }
        _ => {}
    });
}

fn parse_sound_descriptor(payload: &[u8], info: &mut MxfHeaderInfo) {
    let mut channels_this_desc: Option<u32> = None;

    iter_local_tags(payload, |tag, val| match tag {
        0x3D03 if val.len() == 8 => {
            let num = i32::from_be_bytes(val[0..4].try_into().unwrap());
            let den = i32::from_be_bytes(val[4..8].try_into().unwrap());
            if num > 0 && den > 0 {
                let sr = (num as f64 / den as f64).round() as u32;
                if (8_000..=384_000).contains(&sr) {
                    info.audio_sample_rate = Some(sr);
                }
            }
        }
        0x3D07 if val.len() == 4 => {
            let ch = u32::from_be_bytes(val.try_into().unwrap());
            if (1..=64).contains(&ch) {
                channels_this_desc = Some(ch);
            }
        }
        0x3D01 if val.len() == 4 => {
            let bits = u32::from_be_bytes(val.try_into().unwrap());
            if matches!(bits, 8 | 16 | 24 | 32) {
                info.audio_bits_per_sample = Some(bits);
            }
        }
        0x3002 if val.len() == 8 => {
            let dur = i64::from_be_bytes(val.try_into().unwrap());
            if dur > 0 && info.audio_duration_frames.is_none() {
                info.audio_duration_frames = Some(dur as u64);
            }
        }
        0x3D06 if val.len() == 16 => {
            // SoundEssenceCompression UL:
            // Uncompressed PCM / AES3 ULs have bytes [8..12] == [04, 02, 02, 01] and byte 12 == 0x01 or 0x7F.
            // Compressed codecs (AAC, MP2, AC-3, MPEG audio) have byte 12 == 0x02 or 0x20 or different sub-tree.
            let is_pcm = val[8..12] == [0x04, 0x02, 0x02, 0x01]
                && (val[12] == 0x01 || val[12] == 0x7F || val[12] == 0x00);
            if !is_pcm {
                info.audio_is_compressed = true;
            }
        }
        _ => {}
    });

    if let Some(ch) = channels_this_desc {
        info.audio_descriptor_channels.push(ch);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

    fn write_klv(out: &mut Vec<u8>, ul: &[u8; 16], value: &[u8]) {
        out.extend_from_slice(ul);
        let len = value.len() as u64;
        if len < 128 {
            out.push(len as u8);
        } else {
            out.push(0x84);
            out.extend_from_slice(&(len as u32).to_be_bytes());
        }
        out.extend_from_slice(value);
    }

    fn write_tag(buf: &mut Vec<u8>, tag: u16, val: &[u8]) {
        buf.extend_from_slice(&tag.to_be_bytes());
        buf.extend_from_slice(&(val.len() as u16).to_be_bytes());
        buf.extend_from_slice(val);
    }

    #[test]
    fn probes_and_decodes_synthetic_sony_fx6_24bit_mxf_without_ffmpeg() {
        let mut bytes = Vec::new();

        // 1. Header Partition Pack UL (dummy 16 bytes payload)
        let part_ul: [u8; 16] = [
            0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02,
            0x04, 0x00,
        ];
        write_klv(&mut bytes, &part_ul, &[0u8; 16]);

        // 2. Picture Essence Descriptor (CDCI 0x2800): 24000/1001 fps, 48 frames (2.002s)
        let mut pic_ul = [0u8; 16];
        pic_ul[0..14].copy_from_slice(&METADATA_SET_PREFIX);
        pic_ul[14..16].copy_from_slice(&[0x28, 0x00]);
        let mut pic_payload = Vec::new();
        let mut fps_rat = Vec::new();
        fps_rat.extend_from_slice(&24000i32.to_be_bytes());
        fps_rat.extend_from_slice(&1001i32.to_be_bytes());
        write_tag(&mut pic_payload, 0x3001, &fps_rat);
        write_tag(&mut pic_payload, 0x3002, &48i64.to_be_bytes());
        write_klv(&mut bytes, &pic_ul, &pic_payload);

        // 3. TimecodeComponent (0x1400): Start TC = 14:23:11:05 @ 24 NDF
        let tc_frames: i64 = (14 * 3600 + 23 * 60 + 11) * 24 + 5;
        let mut tc_ul = [0u8; 16];
        tc_ul[0..14].copy_from_slice(&METADATA_SET_PREFIX);
        tc_ul[14..16].copy_from_slice(&[0x14, 0x00]);
        let mut tc_payload = Vec::new();
        write_tag(&mut tc_payload, 0x1501, &tc_frames.to_be_bytes());
        write_tag(&mut tc_payload, 0x1502, &24u16.to_be_bytes());
        write_tag(&mut tc_payload, 0x1503, &[0u8]);
        write_klv(&mut bytes, &tc_ul, &tc_payload);

        // 4. Two mono Wave Audio Essence Descriptors (0x4800): 48kHz, 24-bit PCM
        let mut snd_ul = [0u8; 16];
        snd_ul[0..14].copy_from_slice(&METADATA_SET_PREFIX);
        snd_ul[14..16].copy_from_slice(&[0x48, 0x00]);
        let mut sr_rat = Vec::new();
        sr_rat.extend_from_slice(&48000i32.to_be_bytes());
        sr_rat.extend_from_slice(&1i32.to_be_bytes());
        for _ in 0..2 {
            let mut snd_payload = Vec::new();
            write_tag(&mut snd_payload, 0x3D03, &sr_rat);
            write_tag(&mut snd_payload, 0x3D07, &1u32.to_be_bytes());
            write_tag(&mut snd_payload, 0x3D01, &24u32.to_be_bytes());
            write_klv(&mut bytes, &snd_ul, &snd_payload);
        }

        // 5. Picture essence packet (skipped fast by seek!)
        let mut pic_ess_ul = [0u8; 16];
        pic_ess_ul[0..12].copy_from_slice(&GC_ESSENCE_PREFIX);
        pic_ess_ul[12..16].copy_from_slice(&[0x15, 0x01, 0x05, 0x00]);
        write_klv(&mut bytes, &pic_ess_ul, &vec![0xABu8; 65536]);

        // 6. Two mono 24-bit LE BWF sound elements:
        //    Track 1 = silence (simulating unused XLR Ch 1), Track 2 = 440 Hz tone (1.0s @ 48kHz)
        let mut s1_ul = [0u8; 16];
        s1_ul[0..12].copy_from_slice(&GC_ESSENCE_PREFIX);
        s1_ul[12..16].copy_from_slice(&[0x16, 0x02, 0x01, 0x00]);
        let mut s2_ul = s1_ul;
        s2_ul[15] = 0x01;

        let sr = 48_000usize;
        let ch1_bytes = vec![0u8; sr * 3];
        let mut ch2_bytes = Vec::with_capacity(sr * 3);
        for i in 0..sr {
            let v = 0.5 * (2.0 * PI * 440.0 * i as f32 / sr as f32).sin();
            let s24 = (v * 8_388_607.0) as i32;
            ch2_bytes.push((s24 & 0xFF) as u8);
            ch2_bytes.push(((s24 >> 8) & 0xFF) as u8);
            ch2_bytes.push(((s24 >> 16) & 0xFF) as u8);
        }
        write_klv(&mut bytes, &s1_ul, &ch1_bytes);
        write_klv(&mut bytes, &s2_ul, &ch2_bytes);

        let tmp = std::env::temp_dir().join(format!("resolve_sync_mxf_{}.mxf", std::process::id()));
        std::fs::write(&tmp, &bytes).unwrap();

        let meta = probe_mxf(&tmp).unwrap();
        assert_eq!(meta.frame_rate, Some(FrameRate::Fps23_976));
        assert_eq!(meta.sample_rate, 48_000);
        assert_eq!(meta.channels, 2);
        assert!((meta.duration_seconds - 2.002).abs() < 0.01);
        let tc = meta.start_timecode.expect("start timecode");
        let expected_tc = RationalTime::new(tc_frames * 1001, 24_000);
        assert_eq!(tc, expected_tc);

        let (pcm, ltc) = decode_mxf_mono_pcm(&tmp, 8_000).unwrap();
        assert!(ltc.is_none());
        assert_eq!(pcm.len(), 8_000);
        // Should automatically pick Channel 2 (active 440 Hz tone) over Channel 1 (silence)!
        let rms: f32 = (pcm.iter().map(|x| x * x).sum::<f32>() / pcm.len() as f32).sqrt();
        assert!(rms > 0.30, "expected active speech/tone channel, got rms {rms}");

        let _ = std::fs::remove_file(&tmp);
    }
}
