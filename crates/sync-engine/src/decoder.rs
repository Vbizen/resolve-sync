use crate::mxf::{decode_mxf_mono_pcm, probe_mxf};
use std::collections::HashMap;
use std::fs::File;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::FormatOptions;
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use sync_dsp::{analyze_multichannel_audio, decode_ltc_channel, resample_mono};
use sync_model::MediaMetadata;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum DecodeError {
    #[error("Media file not found: {0}")]
    NotFound(PathBuf),
    #[error("Unsupported or unreadable media at {path}: {reason}")]
    Unsupported { path: PathBuf, reason: String },
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

/// Platform-agnostic media probing and mono PCM extraction interface.
/// On macOS, `HybridMediaDecoder` combines pure-Rust `SymphoniaMediaDecoder` + native MXF KLV
/// with native `AVFoundation` (`ExtAudioFile` / `AVAssetReader` / `ffmpeg`) fallback.
pub trait MediaDecoder: Send + Sync {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError>;
    fn decode_mono_pcm(&self, path: &Path, target_sample_rate: u32)
        -> Result<Vec<f32>, DecodeError>;

    /// Decode mono speech-optimized PCM AND return any non-destructively detected
    /// SMPTE 12M Audio LTC start timecode (seconds since midnight) from a dedicated LTC channel.
    fn decode_mono_pcm_with_ltc(
        &self,
        path: &Path,
        target_sample_rate: u32,
    ) -> Result<(Vec<f32>, Option<f64>), DecodeError> {
        Ok((self.decode_mono_pcm(path, target_sample_rate)?, None))
    }
}

fn is_mxf_extension(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| e.eq_ignore_ascii_case("mxf"))
        .unwrap_or(false)
}

/// Given per-channel PCM vectors at `src_rate`, run LTC + speech channel analysis,
/// reject any SMPTE LTC screech track (preserving its decoded start timecode),
/// select the best speech/ambient channel (or equal non-LTC mixdown), and resample to `target_rate`.
fn select_best_channel_and_resample(
    mut channels: Vec<Vec<f32>>,
    src_rate: u32,
    target_rate: u32,
) -> (Vec<f32>, Option<f64>) {
    if channels.is_empty() {
        return (Vec::new(), None);
    }
    let (selected, detected_ltc) = if channels.len() == 1 {
        let ltc = decode_ltc_channel(&channels[0], src_rate).map(|r| r.start_seconds);
        (std::mem::take(&mut channels[0]), ltc)
    } else {
        let analysis = analyze_multichannel_audio(&channels, src_rate);
        let ltc = analysis.ltc.map(|r| r.start_seconds);
        let idx = analysis.best_speech_channel.min(channels.len() - 1);
        (std::mem::take(&mut channels[idx]), ltc)
    };

    let resampled = if src_rate == target_rate || selected.is_empty() {
        selected
    } else {
        resample_mono(&selected, src_rate, target_rate)
    };
    (resampled, detected_ltc)
}

/// Pure-Rust multi-codec media decoder powered by Project Symphonia (`opt-simd`).
///
/// Supports `MP4`, `MOV`, `M4A`, `MKV`, `WEBM`, `WAV`, `AIFF`, `CAF`, `FLAC`, `OGG`,
/// `MP3`, `AAC`, `ALAC`, `PCM`, `ADPCM`, and `Vorbis` with zero external binaries,
/// per-channel LTC rejection + smart speech channel selection + Rubato FFT downsampling.
#[derive(Debug, Default, Clone)]
pub struct SymphoniaMediaDecoder;

impl SymphoniaMediaDecoder {
    /// Extensions that Symphonia natively demuxes & decodes in pure Rust.
    pub fn is_audio_only_extension(path: &Path) -> bool {
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            return false;
        };
        matches!(
            ext.to_ascii_lowercase().as_str(),
            "wav" | "aif" | "aiff" | "flac" | "mp3" | "ogg" | "m4a" | "caf" | "aac"
        )
    }

    /// Extensions worth attempting in Symphonia before falling back to OS/FFmpeg decoders.
    pub fn is_candidate_extension(path: &Path) -> bool {
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            return false;
        };
        matches!(
            ext.to_ascii_lowercase().as_str(),
            "wav"
                | "aif"
                | "aiff"
                | "flac"
                | "mp3"
                | "ogg"
                | "m4a"
                | "caf"
                | "aac"
                | "mp4"
                | "mov"
                | "m4v"
                | "mkv"
                | "webm"
        )
    }

    fn open_probed(
        path: &Path,
    ) -> Result<symphonia::core::probe::ProbeResult, DecodeError> {
        let file = File::open(path).map_err(|e| {
            if e.kind() == ErrorKind::NotFound {
                DecodeError::NotFound(path.to_path_buf())
            } else {
                DecodeError::Io(e)
            }
        })?;
        let mss = MediaSourceStream::new(Box::new(file), Default::default());
        let mut hint = Hint::new();
        if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
            hint.with_extension(&ext.to_ascii_lowercase());
        }
        symphonia::default::get_probe()
            .format(
                &hint,
                mss,
                &FormatOptions {
                    enable_gapless: true,
                    ..Default::default()
                },
                &MetadataOptions::default(),
            )
            .map_err(|e| DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: format!("symphonia probe: {e}"),
            })
    }
}

impl MediaDecoder for SymphoniaMediaDecoder {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError> {
        if is_mxf_extension(path) {
            return probe_mxf(path);
        }
        let meta = std::fs::metadata(path).map_err(|_| DecodeError::NotFound(path.to_path_buf()))?;
        let probed = Self::open_probed(path)?;
        let format = probed.format;

        let track = format
            .tracks()
            .iter()
            .find(|t| t.codec_params.codec != CODEC_TYPE_NULL && t.codec_params.sample_rate.is_some())
            .ok_or_else(|| DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: "no supported audio track found".to_string(),
            })?;

        let sample_rate = track.codec_params.sample_rate.unwrap_or(48_000);
        let channels = track
            .codec_params
            .channels
            .map(|c| c.count() as u16)
            .unwrap_or(1)
            .max(1);

        let duration_seconds = if let (Some(n_frames), Some(tb)) =
            (track.codec_params.n_frames, track.codec_params.time_base)
        {
            let t = tb.calc_time(n_frames);
            t.seconds as f64 + t.frac
        } else if let Some(n_frames) = track.codec_params.n_frames {
            n_frames as f64 / sample_rate.max(1) as f64
        } else {
            return Err(DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: "audio track missing frame count metadata".to_string(),
            });
        };

        let creation_timestamp_unix = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64);

        Ok(MediaMetadata {
            path: path.to_path_buf(),
            file_size: meta.len(),
            sample_rate,
            channels,
            duration_seconds,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix,
            audio_ltc_seconds: None,
            is_vfr: false,
            ..Default::default()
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
        if is_mxf_extension(path) {
            return decode_mxf_mono_pcm(path, target_sample_rate);
        }

        let probed = Self::open_probed(path)?;
        let mut format = probed.format;

        let (track_id, codec_params, hint_rate, hint_frames, hint_channels) = {
            let track = format
                .tracks()
                .iter()
                .find(|t| {
                    t.codec_params.codec != CODEC_TYPE_NULL && t.codec_params.sample_rate.is_some()
                })
                .ok_or_else(|| DecodeError::Unsupported {
                    path: path.to_path_buf(),
                    reason: "no supported audio track found".to_string(),
                })?;
            (
                track.id,
                track.codec_params.clone(),
                track.codec_params.sample_rate.unwrap_or(48_000),
                track.codec_params.n_frames.unwrap_or(0) as usize,
                track
                    .codec_params
                    .channels
                    .map(|c| c.count())
                    .unwrap_or(1)
                    .clamp(1, 8),
            )
        };

        let mut decoder = symphonia::default::get_codecs()
            .make(&codec_params, &DecoderOptions::default())
            .map_err(|e| DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: format!("symphonia codec: {e}"),
            })?;

        let mut src_rate = hint_rate;
        let probe_limit_frames = (hint_rate as usize).max(8_000) * 30;
        let est_out = if hint_frames > 0 && hint_rate > 0 {
            ((hint_frames as f64) * (target_sample_rate as f64) / (hint_rate as f64)).ceil()
                as usize
        } else {
            target_sample_rate as usize * 30
        };

        // Phase 1 (<= 30s): buffer up to 8 discrete channels for LTC + anti-phase + speech analysis.
        // Phase 2 (> 30s): lock onto the single winning speech channel, drop all unused channels,
        // and stream chunks directly into `StreamingMonoResampler` (~40x lower peak RAM on 8-ch 2-hr WAVs).
        let cap_frames = hint_frames.min(probe_limit_frames);
        let mut per_channel: Vec<Vec<f32>> =
            (0..hint_channels).map(|_| Vec::with_capacity(cap_frames)).collect();
        let mut chosen_channel: Option<usize> = None;
        let mut detected_ltc: Option<f64> = None;
        let mut resampler: Option<sync_dsp::StreamingMonoResampler> = None;
        let mut mono_chunk: Vec<f32> = Vec::with_capacity(4096);
        let mut sample_buf: Option<SampleBuffer<f32>> = None;

        loop {
            let packet = match format.next_packet() {
                Ok(p) => p,
                Err(SymphoniaError::IoError(e)) if e.kind() == ErrorKind::UnexpectedEof => break,
                Err(SymphoniaError::ResetRequired) => {
                    decoder.reset();
                    continue;
                }
                Err(e) => {
                    let has_data = chosen_channel.is_some()
                        || per_channel.first().map(|c| !c.is_empty()).unwrap_or(false);
                    if has_data {
                        break;
                    }
                    return Err(DecodeError::Unsupported {
                        path: path.to_path_buf(),
                        reason: format!("symphonia demux: {e}"),
                    });
                }
            };

            if packet.track_id() != track_id {
                continue;
            }

            let decoded = match decoder.decode(&packet) {
                Ok(d) => d,
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(SymphoniaError::IoError(e)) if e.kind() == ErrorKind::UnexpectedEof => break,
                Err(e) => {
                    let has_data = chosen_channel.is_some()
                        || per_channel.first().map(|c| !c.is_empty()).unwrap_or(false);
                    if has_data {
                        break;
                    }
                    return Err(DecodeError::Unsupported {
                        path: path.to_path_buf(),
                        reason: format!("symphonia decode: {e}"),
                    });
                }
            };

            let spec = *decoded.spec();
            let frames = decoded.frames();
            if frames == 0 {
                continue;
            }
            src_rate = spec.rate;
            let channels = spec.channels.count().max(1);
            let tracked = channels.min(8);

            let needed_capacity = decoded.capacity() as u64;
            let buf = match sample_buf.as_mut() {
                Some(b) if b.capacity() >= frames * channels => b,
                _ => {
                    sample_buf = Some(SampleBuffer::<f32>::new(needed_capacity, spec));
                    sample_buf.as_mut().unwrap()
                }
            };
            buf.copy_interleaved_ref(decoded);
            let interleaved = buf.samples();

            if let Some(ch_idx) = chosen_channel {
                let target_ch = ch_idx.min(channels - 1);
                mono_chunk.clear();
                if channels == 1 {
                    mono_chunk.extend_from_slice(&interleaved[..frames]);
                } else {
                    for frame in interleaved[..frames * channels].chunks_exact(channels) {
                        mono_chunk.push(frame[target_ch]);
                    }
                }
                if let Some(rs) = resampler.as_mut() {
                    rs.push(&mono_chunk);
                }
            } else {
                if per_channel.len() != tracked {
                    per_channel.resize_with(tracked, Vec::new);
                }
                if channels == 1 {
                    per_channel[0].extend_from_slice(&interleaved[..frames]);
                } else {
                    for frame in interleaved[..frames * channels].chunks_exact(channels) {
                        for c in 0..tracked {
                            per_channel[c].push(frame[c]);
                        }
                    }
                }

                // Transition to streaming single-channel resampling once we have >= 30s of probe audio
                let active_probe_limit = (src_rate as usize).max(8_000) * 30;
                if per_channel[0].len() >= active_probe_limit {
                    let (winner_idx, ltc) = if per_channel.len() == 1 {
                        let l = decode_ltc_channel(&per_channel[0], src_rate)
                            .map(|r| r.start_seconds);
                        (0usize, l)
                    } else {
                        let analysis = analyze_multichannel_audio(&per_channel, src_rate);
                        (
                            analysis.best_speech_channel.min(per_channel.len() - 1),
                            analysis.ltc.map(|r| r.start_seconds),
                        )
                    };
                    detected_ltc = ltc;
                    chosen_channel = Some(winner_idx);

                    let mut rs = sync_dsp::StreamingMonoResampler::new(
                        src_rate,
                        target_sample_rate,
                        est_out,
                    );
                    rs.push(&per_channel[winner_idx]);
                    resampler = Some(rs);

                    // Immediately release all multi-channel probe buffers
                    per_channel.clear();
                    per_channel.shrink_to_fit();
                }
            }
        }

        if let Some(rs) = resampler {
            let out = rs.finish();
            if out.is_empty() {
                return Err(DecodeError::Unsupported {
                    path: path.to_path_buf(),
                    reason: "symphonia decoded 0 audio samples".to_string(),
                });
            }
            return Ok((out, detected_ltc));
        }

        if per_channel.first().map(|c| c.is_empty()).unwrap_or(true) {
            return Err(DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: "symphonia decoded 0 audio samples".to_string(),
            });
        }

        Ok(select_best_channel_and_resample(
            per_channel,
            src_rate,
            target_sample_rate,
        ))
    }
}

/// Rust-first hybrid decoder: tries pure-Rust `SymphoniaMediaDecoder` & native SMPTE MXF KLV reader
/// first for fast, multi-threaded Rayon audio extraction (`MP4`, `MOV`, `MXF`, `MKV`, `WAV`, `FLAC`,
/// `AIFF`, `M4A`, `MP3`), and falls back seamlessly to `fallback` (e.g. macOS `AVFoundationMediaDecoder`
/// + `ffmpeg` for `BRAW`, `CRM`, `NEV`, `R3D`, `MTS`, AC-3, or video frame-rate/timecode probing).
pub struct HybridMediaDecoder<F: MediaDecoder> {
    symphonia: SymphoniaMediaDecoder,
    fallback: F,
}

impl<F: MediaDecoder> HybridMediaDecoder<F> {
    pub fn new(fallback: F) -> Self {
        Self {
            symphonia: SymphoniaMediaDecoder,
            fallback,
        }
    }
}

impl<F: MediaDecoder> MediaDecoder for HybridMediaDecoder<F> {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError> {
        if is_mxf_extension(path) {
            if let Ok(meta) = probe_mxf(path) {
                return Ok(meta);
            }
            return self.fallback.probe(path);
        }
        // For audio-only files, prefer fallback for WAV/BWF (so BEXT start TC is preserved),
        // or pure-Rust Symphonia if fallback fails.
        if SymphoniaMediaDecoder::is_audio_only_extension(path) {
            if let Ok(meta) = self.fallback.probe(path) {
                return Ok(meta);
            }
            return self.symphonia.probe(path);
        }

        if let Ok(meta) = self.fallback.probe(path) {
            return Ok(meta);
        }
        if SymphoniaMediaDecoder::is_candidate_extension(path) {
            return self.symphonia.probe(path);
        }
        self.fallback.probe(path)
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
        if is_mxf_extension(path) {
            if let Ok((pcm, ltc)) = decode_mxf_mono_pcm(path, target_sample_rate) {
                if !pcm.is_empty() {
                    return Ok((pcm, ltc));
                }
            }
            return self.fallback.decode_mono_pcm_with_ltc(path, target_sample_rate);
        }
        if SymphoniaMediaDecoder::is_candidate_extension(path) {
            if let Ok((pcm, ltc)) = self.symphonia.decode_mono_pcm_with_ltc(path, target_sample_rate) {
                if !pcm.is_empty() {
                    return Ok((pcm, ltc));
                }
            }
        }
        self.fallback.decode_mono_pcm_with_ltc(path, target_sample_rate)
    }
}

/// Built-in cross-platform WAV decoder (16/24/32-bit int & 32-bit float PCM).
#[derive(Debug, Default, Clone)]
pub struct WavMediaDecoder;

impl MediaDecoder for WavMediaDecoder {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError> {
        let meta = std::fs::metadata(path).map_err(|_| DecodeError::NotFound(path.to_path_buf()))?;
        let reader = hound::WavReader::open(path).map_err(|e| DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: e.to_string(),
        })?;
        let spec = reader.spec();
        let total_frames = reader.duration();
        let duration_seconds = total_frames as f64 / spec.sample_rate.max(1) as f64;
        let creation_timestamp_unix = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64);

        Ok(MediaMetadata {
            path: path.to_path_buf(),
            file_size: meta.len(),
            sample_rate: spec.sample_rate,
            channels: spec.channels,
            duration_seconds,
            frame_rate: None,
            start_timecode: None,
            creation_timestamp_unix,
            audio_ltc_seconds: None,
            is_vfr: false,
            ..Default::default()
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
        let mut reader = hound::WavReader::open(path).map_err(|e| DecodeError::Unsupported {
            path: path.to_path_buf(),
            reason: e.to_string(),
        })?;
        let spec = reader.spec();
        let interleaved: Vec<f32> = match spec.sample_format {
            hound::SampleFormat::Float => reader
                .samples::<f32>()
                .collect::<Result<Vec<f32>, _>>()
                .map_err(|e| DecodeError::Unsupported {
                    path: path.to_path_buf(),
                    reason: e.to_string(),
                })?,
            hound::SampleFormat::Int => {
                let max_val = (1i64 << (spec.bits_per_sample.saturating_sub(1))) as f32;
                reader
                    .samples::<i32>()
                    .map(|s| s.map(|v| v as f32 / max_val))
                    .collect::<Result<Vec<f32>, _>>()
                    .map_err(|e| DecodeError::Unsupported {
                        path: path.to_path_buf(),
                        reason: e.to_string(),
                    })?
            }
        };

        let ch = (spec.channels as usize).max(1);
        let tracked = ch.min(8);
        let frames = interleaved.len() / ch;
        let mut per_channel: Vec<Vec<f32>> = (0..tracked)
            .map(|_| Vec::with_capacity(frames))
            .collect();
        for frame in interleaved[..frames * ch].chunks_exact(ch) {
            for c in 0..tracked {
                per_channel[c].push(frame[c]);
            }
        }

        Ok(select_best_channel_and_resample(
            per_channel,
            spec.sample_rate,
            target_sample_rate,
        ))
    }
}

/// In-memory decoder for unit tests and high-speed synthetic wedding benchmarks.
#[derive(Debug, Default)]
pub struct InMemoryDecoder {
    clips: HashMap<PathBuf, (MediaMetadata, Vec<f32>)>,
}

impl InMemoryDecoder {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn insert(&mut self, path: impl Into<PathBuf>, metadata: MediaMetadata, mono_pcm: Vec<f32>) {
        self.clips.insert(path.into(), (metadata, mono_pcm));
    }
}

impl MediaDecoder for InMemoryDecoder {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError> {
        self.clips
            .get(path)
            .map(|(m, _)| m.clone())
            .ok_or_else(|| DecodeError::NotFound(path.to_path_buf()))
    }

    fn decode_mono_pcm(
        &self,
        path: &Path,
        target_sample_rate: u32,
    ) -> Result<Vec<f32>, DecodeError> {
        let (meta, pcm) = self
            .clips
            .get(path)
            .ok_or_else(|| DecodeError::NotFound(path.to_path_buf()))?;
        if meta.sample_rate == target_sample_rate {
            Ok(pcm.clone())
        } else {
            Ok(resample_mono(pcm, meta.sample_rate, target_sample_rate))
        }
    }
}

/// Resample a drifted multi-channel WAV file using Rubato Blackman-Harris windowed-sinc
/// drift correction (`signed_ppm`, matching `DriftWarning.ppm`) and write a drift-free 32-bit float WAV.
pub fn conform_drifted_wav(
    in_path: &Path,
    out_path: &Path,
    signed_ppm: f64,
) -> Result<(), DecodeError> {
    let mut reader = hound::WavReader::open(in_path).map_err(|e| DecodeError::Unsupported {
        path: in_path.to_path_buf(),
        reason: e.to_string(),
    })?;
    let spec = reader.spec();
    let ch = spec.channels.max(1) as usize;

    let interleaved: Vec<f32> = match spec.sample_format {
        hound::SampleFormat::Float => reader
            .samples::<f32>()
            .collect::<Result<Vec<f32>, _>>()
            .map_err(|e| DecodeError::Unsupported {
                path: in_path.to_path_buf(),
                reason: e.to_string(),
            })?,
        hound::SampleFormat::Int => {
            let max_val = (1i64 << (spec.bits_per_sample.saturating_sub(1))) as f32;
            reader
                .samples::<i32>()
                .map(|s| s.map(|v| v as f32 / max_val))
                .collect::<Result<Vec<f32>, _>>()
                .map_err(|e| DecodeError::Unsupported {
                    path: in_path.to_path_buf(),
                    reason: e.to_string(),
                })?
        }
    };

    let frames = interleaved.len() / ch;
    let mut corrected_channels: Vec<Vec<f32>> = Vec::with_capacity(ch);
    for c in 0..ch {
        let mut mono = Vec::with_capacity(frames);
        for f in 0..frames {
            mono.push(interleaved[f * ch + c]);
        }
        corrected_channels.push(sync_dsp::correct_drift_pcm(&mono, signed_ppm));
    }

    let out_frames = corrected_channels.first().map(|v| v.len()).unwrap_or(0);
    let out_spec = hound::WavSpec {
        channels: spec.channels,
        sample_rate: spec.sample_rate,
        bits_per_sample: 32,
        sample_format: hound::SampleFormat::Float,
    };
    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    let mut writer = hound::WavWriter::create(out_path, out_spec).map_err(|e| {
        DecodeError::Unsupported {
            path: out_path.to_path_buf(),
            reason: e.to_string(),
        }
    })?;
    for f in 0..out_frames {
        for channel in &corrected_channels {
            writer
                .write_sample(channel[f])
                .map_err(|e| DecodeError::Unsupported {
                    path: out_path.to_path_buf(),
                    reason: e.to_string(),
                })?;
        }
    }
    writer.finalize().map_err(|e| DecodeError::Unsupported {
        path: out_path.to_path_buf(),
        reason: e.to_string(),
    })?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

    #[test]
    fn symphonia_probes_and_decodes_multichannel_wav_to_8khz_mono() {
        let tmp = std::env::temp_dir().join("resolve_sync_symphonia_test.wav");
        let sr = 48_000u32;
        let spec = hound::WavSpec {
            channels: 2,
            sample_rate: sr,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        {
            let mut w = hound::WavWriter::create(&tmp, spec).unwrap();
            for i in 0..sr {
                let v = (2.0 * PI * 440.0 * i as f32 / sr as f32).sin();
                let s = (v * 0.5 * i16::MAX as f32) as i16;
                w.write_sample(s).unwrap();
                w.write_sample(s).unwrap();
            }
            w.finalize().unwrap();
        }

        let dec = SymphoniaMediaDecoder;
        let meta = dec.probe(&tmp).unwrap();
        assert_eq!(meta.sample_rate, 48_000);
        assert_eq!(meta.channels, 2);
        assert!((meta.duration_seconds - 1.0).abs() < 0.01);

        let pcm = dec.decode_mono_pcm(&tmp, 8_000).unwrap();
        assert_eq!(pcm.len(), 8_000);
        let rms: f32 = (pcm.iter().map(|x| x * x).sum::<f32>() / pcm.len() as f32).sqrt();
        assert!(rms > 0.30 && rms < 0.42, "unexpected rms {rms}");

        let _ = std::fs::remove_file(&tmp);
    }

    #[test]
    fn symphonia_streaming_multichannel_selects_speech_over_silence_past_30s() {
        let tmp = std::env::temp_dir().join("resolve_sync_symphonia_stream35s_test.wav");
        let sr = 8_000u32;
        let dur_sec = 35usize;
        let spec = hound::WavSpec {
            channels: 4,
            sample_rate: sr,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        };
        {
            let mut w = hound::WavWriter::create(&tmp, spec).unwrap();
            for i in 0..(sr as usize * dur_sec) {
                let t = i as f32 / sr as f32;
                let mod_env = 0.5 + 0.5 * (2.0 * PI * 2.5 * t).sin();
                let speech = mod_env * (2.0 * PI * 600.0 * t).sin();
                let s = (speech * 0.45 * i16::MAX as f32) as i16;
                // Ch 0: silent, Ch 1: silent, Ch 2: active speech, Ch 3: silent
                w.write_sample(0i16).unwrap();
                w.write_sample(0i16).unwrap();
                w.write_sample(s).unwrap();
                w.write_sample(0i16).unwrap();
            }
            w.finalize().unwrap();
        }

        let dec = SymphoniaMediaDecoder;
        let (pcm, _ltc) = dec.decode_mono_pcm_with_ltc(&tmp, 8_000).unwrap();
        assert_eq!(pcm.len(), sr as usize * dur_sec);
        let tail_rms: f32 = (pcm[sr as usize * 31..]
            .iter()
            .map(|x| x * x)
            .sum::<f32>()
            / (sr as usize * 4) as f32)
            .sqrt();
        assert!(
            tail_rms > 0.15,
            "streaming decoder lost active speech channel after 30s transition (tail_rms={tail_rms})"
        );

        let _ = std::fs::remove_file(&tmp);
    }
}
