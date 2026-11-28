use p256::ecdsa::{signature::hazmat::PrehashSigner, Signature, SigningKey};
use p256::pkcs8::DecodePrivateKey;
use std::env;
use std::error::Error;
use std::io::{self, Write};

const USAGE: &str = "Usage: authv3-sign cert [--hex]\n       authv3-sign sign <64-character SHA-256 hex digest> [--hex]\n       authv3-sign <64-character SHA-256 hex digest> [--hex]";
// build.rs validates the selected identity before the files are embedded.
const CERTIFICATE: &[u8] = include_bytes!(env!("AUTHV3_CERTIFICATE_PATH"));
const PRIVATE_KEY: &[u8] = include_bytes!(env!("AUTHV3_PRIVATE_KEY_PATH"));

fn run() -> Result<(), Box<dyn Error>> {
    let mut operands = Vec::new();
    let mut print_hex = false;
    for arg in env::args().skip(1) {
        match arg.as_str() {
            "-h" | "--help" => {
                println!("{USAGE}");
                return Ok(());
            }
            "--hex" => print_hex = true,
            _ => operands.push(arg),
        }
    }
    match operands.as_slice() {
        [command] if command == "cert" => write_output(CERTIFICATE, print_hex),
        [digest] if digest != "sign" => sign(digest, print_hex),
        [command, digest] if command == "sign" => sign(digest, print_hex),
        _ => Err(USAGE.into()),
    }
}

fn sign(digest_hex: &str, print_hex: bool) -> Result<(), Box<dyn Error>> {
    let mut digest = [0; 32];
    hex::decode_to_slice(digest_hex, &mut digest)
        .map_err(|_| "expected exactly 64 hex characters for the SHA-256 digest")?;
    let key = SigningKey::from_pkcs8_der(PRIVATE_KEY)?;
    let signature: Signature = key
        .sign_prehash(&digest)
        .map_err(|_| "ECDSA signing failed")?;
    write_output(&signature.to_bytes(), print_hex)
}

fn write_output(bytes: &[u8], print_hex: bool) -> Result<(), Box<dyn Error>> {
    let mut stdout = io::stdout().lock();
    if print_hex {
        writeln!(stdout, "{}", hex::encode(bytes))?;
    } else {
        stdout.write_all(bytes)?;
    }
    stdout.flush()?;
    Ok(())
}

fn main() {
    if let Err(error) = run() {
        eprintln!("authv3-sign: {error}");
        std::process::exit(1);
    }
}
