use crate::mipmap::WaveformMipmaps;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum CacheError {
    #[error("Cache I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Corrupt cache entry at {0}")]
    CorruptEntry(PathBuf),
}

/// Content-addressed persistent disk cache for downsampled mono PCM,
/// waveform mipmaps, and serialized acoustic fingerprints.
#[derive(Debug, Clone)]
pub struct DiskCache {
    root: PathBuf,
}

impl DiskCache {
    pub fn open(root: impl Into<PathBuf>) -> Result<Self, CacheError> {
        let root = root.into();
        fs::create_dir_all(root.join("pcm"))?;
        fs::create_dir_all(root.join("peaks"))?;
        fs::create_dir_all(root.join("fp"))?;
        fs::create_dir_all(root.join("probe"))?;
        Ok(Self { root })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn pcm_path(&self, content_hash: &str, sample_rate: u32) -> PathBuf {
        self.root
            .join("pcm")
            .join(format!("{content_hash}_{sample_rate}.pcm"))
    }

    fn peaks_path(&self, content_hash: &str, sample_rate: u32) -> PathBuf {
        self.root
            .join("peaks")
            .join(format!("{content_hash}_{sample_rate}.peaks"))
    }

    fn fp_path(&self, content_hash: &str, sample_rate: u32) -> PathBuf {
        self.root
            .join("fp")
            .join(format!("{content_hash}_{sample_rate}.fp"))
    }

    fn probe_path(&self, probe_key: &str) -> PathBuf {
        self.root.join("probe").join(format!("{probe_key}.json"))
    }

    pub fn put_pcm(
        &self,
        content_hash: &str,
        sample_rate: u32,
        samples: &[f32],
    ) -> Result<(), CacheError> {
        let mut bytes = Vec::with_capacity(16 + samples.len() * 4);
        bytes.extend_from_slice(b"RSPC");
        bytes.extend_from_slice(&sample_rate.to_le_bytes());
        bytes.extend_from_slice(&(samples.len() as u64).to_le_bytes());
        for &s in samples {
            bytes.extend_from_slice(&s.to_le_bytes());
        }
        atomic_write(&self.pcm_path(content_hash, sample_rate), &bytes)
    }

    pub fn get_pcm(
        &self,
        content_hash: &str,
        sample_rate: u32,
    ) -> Result<Option<Vec<f32>>, CacheError> {
        let path = self.pcm_path(content_hash, sample_rate);
        if !path.exists() {
            return Ok(None);
        }
        let bytes = fs::read(&path)?;
        if bytes.len() < 16 || &bytes[0..4] != b"RSPC" {
            return Err(CacheError::CorruptEntry(path));
        }
        let sr = u32::from_le_bytes(bytes[4..8].try_into().unwrap());
        let len = u64::from_le_bytes(bytes[8..16].try_into().unwrap()) as usize;
        if sr != sample_rate || bytes.len() != 16 + len * 4 {
            return Err(CacheError::CorruptEntry(path));
        }
        let mut out = Vec::with_capacity(len);
        for chunk in bytes[16..].chunks_exact(4) {
            out.push(f32::from_le_bytes(chunk.try_into().unwrap()));
        }
        Ok(Some(out))
    }

    pub fn put_mipmaps(
        &self,
        content_hash: &str,
        mipmaps: &WaveformMipmaps,
    ) -> Result<(), CacheError> {
        atomic_write(
            &self.peaks_path(content_hash, mipmaps.sample_rate),
            &mipmaps.to_bytes(),
        )
    }

    pub fn get_mipmaps(
        &self,
        content_hash: &str,
        sample_rate: u32,
    ) -> Result<Option<WaveformMipmaps>, CacheError> {
        let path = self.peaks_path(content_hash, sample_rate);
        if !path.exists() {
            return Ok(None);
        }
        let bytes = fs::read(&path)?;
        WaveformMipmaps::from_bytes(&bytes)
            .map(Some)
            .ok_or(CacheError::CorruptEntry(path))
    }

    pub fn put_fingerprint_blob(
        &self,
        content_hash: &str,
        sample_rate: u32,
        blob: &[u8],
    ) -> Result<(), CacheError> {
        atomic_write(&self.fp_path(content_hash, sample_rate), blob)
    }

    pub fn get_fingerprint_blob(
        &self,
        content_hash: &str,
        sample_rate: u32,
    ) -> Result<Option<Vec<u8>>, CacheError> {
        let path = self.fp_path(content_hash, sample_rate);
        if !path.exists() {
            return Ok(None);
        }
        Ok(Some(fs::read(&path)?))
    }

    /// Store serialized probe metadata keyed by `(canonical_path, file_size, mtime)` hash
    /// so re-dropping a 500+ clip shoot hits cache in `< 50 ms` with zero media re-reads.
    pub fn put_probe_blob(&self, probe_key: &str, blob: &[u8]) -> Result<(), CacheError> {
        atomic_write(&self.probe_path(probe_key), blob)
    }

    pub fn get_probe_blob(&self, probe_key: &str) -> Result<Option<Vec<u8>>, CacheError> {
        let path = self.probe_path(probe_key);
        if !path.exists() {
            return Ok(None);
        }
        Ok(Some(fs::read(&path)?))
    }

    /// Evict oldest cache files (by modification time) until total cache size <= `max_bytes`.
    pub fn prune_to_max_bytes(&self, max_bytes: u64) -> Result<u64, CacheError> {
        let mut entries: Vec<(PathBuf, u64, SystemTime)> = Vec::new();
        let mut total = 0u64;
        for sub in ["pcm", "peaks", "fp", "probe"] {
            let dir = self.root.join(sub);
            if !dir.exists() {
                continue;
            }
            for entry in fs::read_dir(dir)? {
                let entry = entry?;
                let meta = entry.metadata()?;
                if meta.is_file() {
                    let size = meta.len();
                    let mtime = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
                    total += size;
                    entries.push((entry.path(), size, mtime));
                }
            }
        }
        if total <= max_bytes {
            return Ok(0);
        }
        entries.sort_by_key(|(_, _, mtime)| *mtime);
        let mut freed = 0u64;
        for (path, size, _) in entries {
            if total - freed <= max_bytes {
                break;
            }
            if fs::remove_file(&path).is_ok() {
                freed += size;
            }
        }
        Ok(freed)
    }
}

fn atomic_write(path: &Path, bytes: &[u8]) -> Result<(), CacheError> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let file_name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "cache".to_string());
    let tmp = path.with_file_name(format!(".{file_name}.{}.{seq}.tmp", std::process::id()));
    fs::write(&tmp, bytes)?;
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(err.into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disk_cache_roundtrips_pcm_and_mipmaps() {
        let dir = std::env::temp_dir().join(format!("resolve_sync_cache_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let cache = DiskCache::open(&dir).unwrap();
        let pcm = vec![0.1f32, -0.2, 0.5, -0.4];
        cache.put_pcm("abc123", 8_000, &pcm).unwrap();
        let loaded = cache.get_pcm("abc123", 8_000).unwrap().unwrap();
        assert_eq!(pcm, loaded);

        let mm = WaveformMipmaps::build(8_000, &pcm);
        cache.put_mipmaps("abc123", &mm).unwrap();
        let loaded_mm = cache.get_mipmaps("abc123", 8_000).unwrap().unwrap();
        assert_eq!(mm, loaded_mm);

        let _ = fs::remove_dir_all(&dir);
    }
}
