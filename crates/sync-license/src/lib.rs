use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};
use thiserror::Error;

pub const LICENSE_PREFIX: &str = "RSYNC1";
pub const TRIAL_DURATION_SECONDS: i64 = 14 * 24 * 3600; // 14-day full-featured trial
pub const CURRENT_MAJOR_VERSION: u32 = 1;
const CLOCK_ROLLBACK_GRACE_SECONDS: i64 = 3600; // Allow 1h NTP/DST jitter before flagging rollback

/// Default development Ed25519 public key (replace with your production signing public key
/// generated via `license-keygen generate-keypair` before shipping commercial binaries).
pub const DEFAULT_VENDOR_PUBLIC_KEY_BYTES: [u8; 32] = [
    0x3b, 0x6a, 0x27, 0xbc, 0xce, 0xb6, 0xa4, 0x2d, 0x62, 0xa3, 0xa8, 0xd0, 0x2a, 0x6f, 0x0d, 0x73,
    0x65, 0x32, 0x15, 0x77, 0x1d, 0xe2, 0x43, 0xa6, 0x3a, 0xc0, 0x48, 0xa1, 0x8b, 0x59, 0xda, 0x29,
];

#[derive(Debug, Error)]
pub enum LicenseError {
    #[error("Malformed license key format (expected RSYNC1.<payload>.<signature>)")]
    MalformedKey,
    #[error("Invalid base64 encoding: {0}")]
    Base64(#[from] base64::DecodeError),
    #[error("Invalid JSON payload: {0}")]
    Json(#[from] serde_json::Error),
    #[error("Invalid Ed25519 cryptographic signature")]
    InvalidSignature,
    #[error("License is valid for major version {found}, but this app is v{required}")]
    MajorVersionMismatch { found: u32, required: u32 },
    #[error("Invalid public/signing key bytes")]
    InvalidKeyBytes,
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LicenseEdition {
    PerpetualV1,
    StudioPro,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LicensePayload {
    pub license_id: String,
    pub customer_name: String,
    pub customer_email: String,
    pub edition: LicenseEdition,
    pub major_version: u32,
    pub issued_at_unix: i64,
    pub max_activations: u32,
}

/// Current offline-evaluated entitlement state shown in the app UI and checked before export.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum EntitlementState {
    Licensed {
        license_id: String,
        customer_name: String,
        customer_email: String,
        edition: LicenseEdition,
    },
    TrialActive {
        days_remaining: u32,
        trial_ends_unix: i64,
    },
    TrialExpired {
        expired_at_unix: i64,
        clock_tampered: bool,
    },
}

impl EntitlementState {
    pub fn can_export(&self) -> bool {
        matches!(
            self,
            EntitlementState::Licensed { .. } | EntitlementState::TrialActive { .. }
        )
    }
}

/// Sign a `LicensePayload` into a portable single-line `RSYNC1.<payload>.<sig>` license key.
pub fn issue_license_key(
    payload: &LicensePayload,
    signing_key: &SigningKey,
) -> Result<String, LicenseError> {
    let payload_json = serde_json::to_vec(payload)?;
    let payload_b64 = URL_SAFE_NO_PAD.encode(&payload_json);
    let signing_input = format!("{LICENSE_PREFIX}.{payload_b64}");
    let sig = signing_key.sign(signing_input.as_bytes());
    let sig_b64 = URL_SAFE_NO_PAD.encode(sig.to_bytes());
    Ok(format!("{signing_input}.{sig_b64}"))
}

/// Offline cryptographic verification of a `RSYNC1.<payload>.<sig>` perpetual license key.
pub fn verify_license_key(
    key: &str,
    verifying_key: &VerifyingKey,
) -> Result<LicensePayload, LicenseError> {
    let trimmed = key.trim();
    let mut parts = trimmed.split('.');
    let prefix = parts.next().ok_or(LicenseError::MalformedKey)?;
    let payload_b64 = parts.next().ok_or(LicenseError::MalformedKey)?;
    let sig_b64 = parts.next().ok_or(LicenseError::MalformedKey)?;
    if prefix != LICENSE_PREFIX || parts.next().is_some() {
        return Err(LicenseError::MalformedKey);
    }

    let sig_bytes = URL_SAFE_NO_PAD.decode(sig_b64)?;
    let sig_arr: [u8; 64] = sig_bytes
        .try_into()
        .map_err(|_| LicenseError::InvalidSignature)?;
    let sig = Signature::from_bytes(&sig_arr);

    let signing_input = format!("{LICENSE_PREFIX}.{payload_b64}");
    verifying_key
        .verify(signing_input.as_bytes(), &sig)
        .map_err(|_| LicenseError::InvalidSignature)?;

    let payload_bytes = URL_SAFE_NO_PAD.decode(payload_b64)?;
    let payload: LicensePayload = serde_json::from_slice(&payload_bytes)?;
    if payload.major_version < CURRENT_MAJOR_VERSION {
        return Err(LicenseError::MajorVersionMismatch {
            found: payload.major_version,
            required: CURRENT_MAJOR_VERSION,
        });
    }
    Ok(payload)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PersistedLicenseState {
    trial_started_unix: Option<i64>,
    last_seen_unix: Option<i64>,
    activated_key: Option<String>,
    clock_tampered: bool,
}

/// Offline-first license & 14-day trial persistence manager.
/// Stores activation and monotonic trial timestamps in `state_path` so editors
/// working on location without Wi-Fi are never interrupted.
#[derive(Debug, Clone)]
pub struct LicenseStore {
    state_path: PathBuf,
    verifying_key: VerifyingKey,
}

impl LicenseStore {
    pub fn new(state_path: impl Into<PathBuf>, verifying_key: VerifyingKey) -> Self {
        Self {
            state_path: state_path.into(),
            verifying_key,
        }
    }

    pub fn with_default_vendor_key(state_path: impl Into<PathBuf>) -> Result<Self, LicenseError> {
        let vk = VerifyingKey::from_bytes(&DEFAULT_VENDOR_PUBLIC_KEY_BYTES)
            .map_err(|_| LicenseError::InvalidKeyBytes)?;
        Ok(Self::new(state_path, vk))
    }

    pub fn state_path(&self) -> &Path {
        &self.state_path
    }

    /// Evaluate current entitlement using the system clock, initializing the 14-day trial
    /// on first launch and guarding against clock-rollback tampering.
    pub fn evaluate_now(&self) -> Result<EntitlementState, LicenseError> {
        self.evaluate_at(current_unix_seconds())
    }

    /// Deterministic evaluation at an explicit Unix timestamp (ideal for unit tests).
    pub fn evaluate_at(&self, now_unix: i64) -> Result<EntitlementState, LicenseError> {
        let mut state = self.load_state()?;

        // 1. Check cached offline perpetual license first
        if let Some(ref key) = state.activated_key {
            if let Ok(payload) = verify_license_key(key, &self.verifying_key) {
                return Ok(EntitlementState::Licensed {
                    license_id: payload.license_id,
                    customer_name: payload.customer_name,
                    customer_email: payload.customer_email,
                    edition: payload.edition,
                });
            }
        }

        // 2. Initialize or advance 14-day trial with monotonic clock-rollback detection
        let trial_start = *state.trial_started_unix.get_or_insert(now_unix);
        if let Some(last_seen) = state.last_seen_unix {
            if now_unix + CLOCK_ROLLBACK_GRACE_SECONDS < last_seen {
                state.clock_tampered = true;
            }
        }
        let effective_now = state.last_seen_unix.unwrap_or(now_unix).max(now_unix);
        state.last_seen_unix = Some(effective_now);
        self.save_state(&state)?;

        let trial_ends = trial_start + TRIAL_DURATION_SECONDS;
        if state.clock_tampered || effective_now >= trial_ends {
            return Ok(EntitlementState::TrialExpired {
                expired_at_unix: trial_ends,
                clock_tampered: state.clock_tampered,
            });
        }

        let remaining_sec = (trial_ends - effective_now).max(0);
        let days_remaining = ((remaining_sec + 86_399) / 86_400) as u32;
        Ok(EntitlementState::TrialActive {
            days_remaining,
            trial_ends_unix: trial_ends,
        })
    }

    /// Verify and store a perpetual license key offline.
    pub fn activate_key(&self, key: &str) -> Result<EntitlementState, LicenseError> {
        let payload = verify_license_key(key, &self.verifying_key)?;
        let mut state = self.load_state()?;
        state.activated_key = Some(key.trim().to_string());
        state.clock_tampered = false;
        self.save_state(&state)?;

        Ok(EntitlementState::Licensed {
            license_id: payload.license_id,
            customer_name: payload.customer_name,
            customer_email: payload.customer_email,
            edition: payload.edition,
        })
    }

    /// Remove stored license key (reverts to remaining trial or expired state).
    pub fn deactivate(&self) -> Result<EntitlementState, LicenseError> {
        let mut state = self.load_state()?;
        state.activated_key = None;
        self.save_state(&state)?;
        self.evaluate_now()
    }

    fn load_state(&self) -> Result<PersistedLicenseState, LicenseError> {
        if !self.state_path.exists() {
            return Ok(PersistedLicenseState::default());
        }
        let text = fs::read_to_string(&self.state_path)?;
        Ok(serde_json::from_str(&text)?)
    }

    fn save_state(&self, state: &PersistedLicenseState) -> Result<(), LicenseError> {
        if let Some(parent) = self.state_path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let json = serde_json::to_string_pretty(state)?;
        let tmp = self.state_path.with_extension("tmp");
        fs::write(&tmp, json)?;
        fs::rename(&tmp, &self.state_path)?;
        Ok(())
    }
}

pub fn decode_hex_32(hex: &str) -> Result<[u8; 32], LicenseError> {
    let s = hex.trim();
    if s.len() != 64 {
        return Err(LicenseError::InvalidKeyBytes);
    }
    let mut out = [0u8; 32];
    for i in 0..32 {
        out[i] = u8::from_str_radix(&s[i * 2..i * 2 + 2], 16)
            .map_err(|_| LicenseError::InvalidKeyBytes)?;
    }
    Ok(out)
}

pub fn encode_hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn current_unix_seconds() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_keypair() -> (SigningKey, VerifyingKey) {
        let sk = SigningKey::from_bytes(&[7u8; 32]);
        let vk = sk.verifying_key();
        (sk, vk)
    }

    #[test]
    fn ed25519_license_roundtrip_and_tamper_rejection() {
        let (sk, vk) = test_keypair();
        let payload = LicensePayload {
            license_id: "ORD-2026-0001".into(),
            customer_name: "Alex Editor".into(),
            customer_email: "alex@studio.example".into(),
            edition: LicenseEdition::PerpetualV1,
            major_version: 1,
            issued_at_unix: 1_766_000_000,
            max_activations: 3,
        };

        let key = issue_license_key(&payload, &sk).unwrap();
        assert!(key.starts_with("RSYNC1."));

        let verified = verify_license_key(&key, &vk).unwrap();
        assert_eq!(verified, payload);

        // Tamper with a single character of payload -> must fail cryptographic verification
        let mut tampered = key.clone().into_bytes();
        let idx = 12;
        tampered[idx] = if tampered[idx] == b'A' { b'B' } else { b'A' };
        let tampered_str = String::from_utf8(tampered).unwrap();
        assert!(verify_license_key(&tampered_str, &vk).is_err());

        // Wrong verifying key -> must fail
        let other_vk = SigningKey::from_bytes(&[9u8; 32]).verifying_key();
        assert!(verify_license_key(&key, &other_vk).is_err());
    }

    #[test]
    fn trial_countdown_expiration_rollback_and_offline_activation() {
        let (sk, vk) = test_keypair();
        let tmp = std::env::temp_dir().join(format!(
            "resolve_sync_license_test_{}.json",
            std::process::id()
        ));
        let _ = fs::remove_file(&tmp);
        let store = LicenseStore::new(&tmp, vk);

        let day0 = 1_766_000_000i64;
        let st0 = store.evaluate_at(day0).unwrap();
        assert_eq!(
            st0,
            EntitlementState::TrialActive {
                days_remaining: 14,
                trial_ends_unix: day0 + TRIAL_DURATION_SECONDS
            }
        );
        assert!(st0.can_export());

        // Day 10 -> 4 days remaining
        let st10 = store.evaluate_at(day0 + 10 * 86_400).unwrap();
        assert_eq!(
            st10,
            EntitlementState::TrialActive {
                days_remaining: 4,
                trial_ends_unix: day0 + TRIAL_DURATION_SECONDS
            }
        );

        // Clock rolled back by 5 days -> flagged as tampered/expired!
        let st_back = store.evaluate_at(day0 + 5 * 86_400).unwrap();
        assert!(matches!(
            st_back,
            EntitlementState::TrialExpired {
                clock_tampered: true,
                ..
            }
        ));
        assert!(!st_back.can_export());

        // Activate offline perpetual key -> immediately unlocked!
        let key = issue_license_key(
            &LicensePayload {
                license_id: "ORD-99".into(),
                customer_name: "Wedding Pro".into(),
                customer_email: "pro@weddings.film".into(),
                edition: LicenseEdition::PerpetualV1,
                major_version: 1,
                issued_at_unix: day0,
                max_activations: 2,
            },
            &sk,
        )
        .unwrap();
        let activated = store.activate_key(&key).unwrap();
        assert!(activated.can_export());
        assert!(matches!(activated, EntitlementState::Licensed { .. }));

        // Persists across future offline evaluations
        let st_later = store.evaluate_at(day0 + 365 * 86_400).unwrap();
        assert!(matches!(st_later, EntitlementState::Licensed { .. }));

        let _ = fs::remove_file(&tmp);
    }
}
