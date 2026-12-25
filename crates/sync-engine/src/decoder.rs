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
use sync_dsp::{mixdown_and_resample, resample_mono};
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
/// On macOS, `HybridMediaDecoder` combines pure-Rust `SymphoniaMediaDecoder`
/// with native `AVFoundation` (`ExtAudioFile` / `AVAssetReader` / `ffmpeg`) fallback.
pub trait MediaDecoder: Send + Sync {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError>;
    fn decode_mono_pcm(&self, path: &Path, target_sample_rate: u32)
        -> Result<Vec<f32>, DecodeError>;
}

/// Pure-Rust multi-codec media decoder powered by Project Symphonia (`opt-simd`).
///
/// Supports `MP4`, `MOV`, `M4A`, `MKV`, `WEBM`, `WAV`, `AIFF`, `CAF`, `FLAC`, `OGG`,
/// `MP3`, `AAC`, `ALAC`, `PCM`, `ADPCM`, and `Vorbis` with zero external binaries,
/// streaming multi-channel audio straight to mono + Rubato FFT downsampling.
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
        })
    }

    fn decode_mono_pcm(
        &self,
        path: &Path,
        target_sample_rate: u32,
    ) -> Result<Vec<f32>, DecodeError> {
        let probed = Self::open_probed(path)?;
        let mut format = probed.format;

        let (track_id, codec_params, hint_rate, hint_frames) = {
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
            )
        };

        let mut decoder = symphonia::default::get_codecs()
            .make(&codec_params, &DecoderOptions::default())
            .map_err(|e| DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: format!("symphonia codec: {e}"),
            })?;

        let mut src_rate = hint_rate;
        let mut mono = Vec::<f32>::with_capacity(hint_frames.min(48_000 * 600));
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
                    if !mono.is_empty() {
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
                    if !mono.is_empty() {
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

            if channels == 1 {
                mono.extend_from_slice(&interleaved[..frames]);
            } else {
                let inv_ch = 1.0 / channels as f32;
                for frame in interleaved[..frames * channels].chunks_exact(channels) {
                    let sum: f32 = frame.iter().copied().sum();
                    mono.push(sum * inv_ch);
                }
            }
        }

        if mono.is_empty() {
            return Err(DecodeError::Unsupported {
                path: path.to_path_buf(),
                reason: "symphonia decoded 0 audio samples".to_string(),
            });
        }

        if src_rate == target_sample_rate {
            Ok(mono)
        } else {
            Ok(resample_mono(&mono, src_rate, target_sample_rate))
        }
    }
}

/// Rust-first hybrid decoder: tries pure-Rust `SymphoniaMediaDecoder` first for fast,
/// multi-threaded Rayon audio extraction (`MP4`, `MOV`, `MKV`, `WAV`, `FLAC`, `AIFF`, `M4A`, `MP3`),
/// and falls back seamlessly to `fallback` (e.g. macOS `AVFoundationMediaDecoder` + `ffmpeg`
/// for `MXF`, `BRAW`, `MTS`, AC-3, or video frame-rate/timecode probing).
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
        // For audio-only files, pure-Rust Symphonia avoids FFI/OS probing overhead.
        // For video containers, prefer fallback first so macOS AVFoundation populates
        // exact video frame rate & SMPTE start timecode, falling back to Symphonia if needed.
        if SymphoniaMediaDecoder::is_audio_only_extension(path) {
            if let Ok(meta) = self.symphonia.probe(path) {
                return Ok(meta);
            }
            return self.fallback.probe(path);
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
        if SymphoniaMediaDecoder::is_candidate_extension(path) {
            if let Ok(pcm) = self.symphonia.decode_mono_pcm(path, target_sample_rate) {
                if !pcm.is_empty() {
                    return Ok(pcm);
                }
            }
        }
        self.fallback.decode_mono_pcm(path, target_sample_rate)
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
        })
    }

    fn decode_mono_pcm(
        &self,
        path: &Path,
        target_sample_rate: u32,
    ) -> Result<Vec<f32>, DecodeError> {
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

        Ok(mixdown_and_resample(
            &interleaved,
            spec.channels as usize,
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
}
