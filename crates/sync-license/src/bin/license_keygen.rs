use clap::{Parser, Subcommand};
use ed25519_dalek::{SigningKey, VerifyingKey};
use rand::rngs::OsRng;
use std::time::{SystemTime, UNIX_EPOCH};
use sync_license::{
    decode_hex_32, encode_hex, issue_license_key, verify_license_key, LicenseEdition,
    LicensePayload, CURRENT_MAJOR_VERSION,
};

#[derive(Parser, Debug)]
#[command(
    name = "license-keygen",
    about = "Vendor Ed25519 keypair & perpetual license key generator for ResolveSync"
)]
struct Cli {
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand, Debug)]
enum Commands {
    /// Generate a fresh Ed25519 signing/verifying keypair.
    GenerateKeypair,
    /// Issue a signed offline-verifiable RSYNC1 perpetual license key.
    Issue {
        /// 64-char hex Ed25519 signing (private) key — KEEP SECRET!
        #[arg(long)]
        signing_key: String,
        #[arg(long)]
        email: String,
        #[arg(long)]
        name: String,
        #[arg(long)]
        order_id: String,
        #[arg(long, default_value_t = 3)]
        max_activations: u32,
    },
    /// Verify a RSYNC1 license key against a 64-char hex Ed25519 public key.
    Verify {
        #[arg(long)]
        public_key: String,
        #[arg(long)]
        key: String,
    },
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let cli = Cli::parse();
    match cli.command {
        Commands::GenerateKeypair => {
            let signing_key = SigningKey::generate(&mut OsRng);
            let verifying_key = signing_key.verifying_key();
            println!("SIGNING_KEY_HEX (KEEP SECRET): {}", encode_hex(&signing_key.to_bytes()));
            println!("PUBLIC_KEY_HEX (EMBED IN APP): {}", encode_hex(&verifying_key.to_bytes()));
            println!("RUST_PUBLIC_KEY_BYTES: {:?}", verifying_key.to_bytes());
        }
        Commands::Issue {
            signing_key,
            email,
            name,
            order_id,
            max_activations,
        } => {
            let sk = SigningKey::from_bytes(&decode_hex_32(&signing_key)?);
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0);
            let payload = LicensePayload {
                license_id: order_id,
                customer_name: name,
                customer_email: email,
                edition: LicenseEdition::PerpetualV1,
                major_version: CURRENT_MAJOR_VERSION,
                issued_at_unix: now,
                max_activations,
            };
            let key = issue_license_key(&payload, &sk)?;
            println!("{key}");
        }
        Commands::Verify { public_key, key } => {
            let vk = VerifyingKey::from_bytes(&decode_hex_32(&public_key)?)?;
            let payload = verify_license_key(&key, &vk)?;
            println!("{}", serde_json::to_string_pretty(&payload)?);
        }
    }
    Ok(())
}
