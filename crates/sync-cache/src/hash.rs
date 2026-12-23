use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

const SAMPLE_CHUNK_BYTES: usize = 64 * 1024;

/// Fast content hash for large video/audio files:
/// `BLAKE3(file_size_le || first_64KB || last_64KB)`.
/// Uniquely distinguishes identical filenames (`C0001.MP4`) across camera cards
/// without reading multi-gigabyte ProRes files in full.
pub fn compute_file_content_hash(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
    let file_size = file.metadata()?.len();

    let mut hasher = blake3::Hasher::new();
    hasher.update(&file_size.to_le_bytes());

    let mut buf = vec![0u8; SAMPLE_CHUNK_BYTES];
    let head_len = file.read(&mut buf)?;
    hasher.update(&buf[..head_len]);

    if file_size > SAMPLE_CHUNK_BYTES as u64 {
        let tail_start = file_size.saturating_sub(SAMPLE_CHUNK_BYTES as u64);
        file.seek(SeekFrom::Start(tail_start))?;
        let tail_len = file.read(&mut buf)?;
        hasher.update(&buf[..tail_len]);
    }

    Ok(hasher.finalize().to_hex().to_string())
}

/// Hash raw in-memory bytes (used for synthetic clips or embedded buffers).
pub fn compute_bytes_hash(data: &[u8]) -> String {
    blake3::hash(data).to_hex().to_string()
}

/// Hash an f32 PCM slice directly.
pub fn compute_pcm_hash(sample_rate: u32, samples: &[f32]) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(&sample_rate.to_le_bytes());
    hasher.update(&(samples.len() as u64).to_le_bytes());
    for &s in samples {
        hasher.update(&s.to_le_bytes());
    }
    hasher.finalize().to_hex().to_string()
}
