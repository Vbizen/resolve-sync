use std::collections::HashMap;
use std::path::{Path, PathBuf};
use sync_dsp::mixdown_and_resample;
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
/// On macOS, Swift implements this using `AVFoundation` (`AVAssetReader` / `CoreAudio`);
/// on Windows, Media Foundation or FFmpeg can implement the exact same contract.
pub trait MediaDecoder: Send + Sync {
    fn probe(&self, path: &Path) -> Result<MediaMetadata, DecodeError>;
    fn decode_mono_pcm(&self, path: &Path, target_sample_rate: u32)
        -> Result<Vec<f32>, DecodeError>;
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
            Ok(sync_dsp::resample_mono(pcm, meta.sample_rate, target_sample_rate))
        }
    }
}

/// Resample a drifted multi-channel WAV file using windowed-sinc drift correction
/// (`signed_ppm`, matching `DriftWarning.ppm`) and write a drift-free 32-bit float WAV.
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
