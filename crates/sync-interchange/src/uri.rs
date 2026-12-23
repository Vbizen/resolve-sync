use std::path::{Path, PathBuf};

/// Encode a filesystem path into an RFC 8089 `file://` URI suitable for FCPXML and AAF.
/// Percent-encodes spaces, `#`, `%`, non-ASCII UTF-8 bytes, and reserved characters while
/// preserving forward slashes.
pub fn path_to_file_uri(path: &Path) -> String {
    let raw = path.to_string_lossy();
    // Already a URI (e.g. mem:// or file://)
    if raw.starts_with("file://") || raw.contains("://") {
        return raw.into_owned();
    }

    let normalized = raw.replace('\\', "/");
    let mut out = String::with_capacity(normalized.len() + 16);
    out.push_str("file://");
    if !normalized.starts_with('/') {
        out.push('/');
    }

    for &b in normalized.as_bytes() {
        let keep = b.is_ascii_alphanumeric()
            || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~' | b':');
        if keep {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// Decode a `file://` or `file://localhost/` URI back into a `PathBuf`.
pub fn file_uri_to_path(uri: &str) -> PathBuf {
    let stripped = if let Some(rest) = uri.strip_prefix("file://localhost") {
        rest
    } else if let Some(rest) = uri.strip_prefix("file://") {
        rest
    } else {
        return PathBuf::from(uri);
    };

    let bytes = stripped.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                decoded.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        decoded.push(bytes[i]);
        i += 1;
    }

    let s = String::from_utf8_lossy(&decoded).into_owned();
    // Handle Windows drive letter URIs like `/C:/Footage/...`
    if s.len() >= 3
        && s.as_bytes()[0] == b'/'
        && s.as_bytes()[1].is_ascii_alphabetic()
        && s.as_bytes()[2] == b':'
    {
        PathBuf::from(&s[1..])
    } else {
        PathBuf::from(s)
    }
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrips_macos_paths_with_spaces_hash_and_unicode() {
        let p = Path::new("/Volumes/Wedding SSD/Cam A/Take #1 — Café.mov");
        let uri = path_to_file_uri(p);
        assert!(uri.starts_with("file:///Volumes/Wedding%20SSD/Cam%20A/Take%20%231"));
        assert_eq!(file_uri_to_path(&uri), p);
    }

    #[test]
    fn decodes_localhost_prefix() {
        let p = file_uri_to_path("file://localhost/Volumes/CardA/C0001.MP4");
        assert_eq!(p, Path::new("/Volumes/CardA/C0001.MP4"));
    }
}
