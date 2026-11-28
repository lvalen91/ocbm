use p256::ecdsa::SigningKey;
use p256::pkcs8::{DecodePrivateKey, EncodePublicKey};
use std::env;
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};

fn openssl(args: &[&str], input: &[u8]) -> Result<Vec<u8>, &'static str> {
    let mut child = Command::new("openssl")
        .args(args)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "OpenSSL is required on the build host")?;
    let mut stdin = child.stdin.take().ok_or("OpenSSL stdin unavailable")?;
    let written = stdin.write_all(input);
    drop(stdin);
    let output = child
        .wait_with_output()
        .map_err(|_| "OpenSSL did not complete")?;
    if written.is_err() || !output.status.success() {
        return Err("OpenSSL could not parse the DER certificate bundle or its certificates");
    }
    Ok(output.stdout)
}

fn input_path(
    variable: &str,
    default: &str,
    missing: &'static str,
) -> Result<PathBuf, &'static str> {
    println!("cargo:rerun-if-env-changed={variable}");
    let path = env::var_os(variable).map_or_else(|| PathBuf::from(default), PathBuf::from);
    let path = path.canonicalize().map_err(|_| missing)?;
    if !path
        .to_str()
        .is_some_and(|name| !name.contains(['\n', '\r']))
    {
        return Err("identity paths must be UTF-8 and cannot contain newlines");
    }
    println!("cargo:rerun-if-changed={}", path.display());
    Ok(path)
}

fn validate_identity() -> Result<(), &'static str> {
    let cert_path = input_path(
        "AUTHV3_CERTIFICATE",
        "../certificate.p7b",
        "certificate file unavailable; pass --certificate FILE.p7b to build-rust-signer.sh",
    )?;
    let key_path = input_path(
        "AUTHV3_PRIVATE_KEY",
        "../identity.pk8",
        "private key file unavailable; pass --key FILE.pk8 to build-rust-signer.sh",
    )?;
    let cert = fs::read(&cert_path).map_err(|_| "could not read the certificate bundle")?;
    let key = fs::read(&key_path).map_err(|_| "could not read the private key")?;
    let signing_key = SigningKey::from_pkcs8_der(&key)
        .map_err(|_| "expected an unencrypted P-256 PKCS#8 DER private key")?;
    let public_key = signing_key
        .verifying_key()
        .to_public_key_der()
        .map_err(|_| "could not encode the public key")?;
    let certs = openssl(&["pkcs7", "-inform", "DER", "-print_certs"], &cert)?;
    let certs = String::from_utf8_lossy(&certs);
    const BEGIN: &str = "-----BEGIN CERTIFICATE-----";
    const END: &str = "-----END CERTIFICATE-----";
    for pem in certs.split(BEGIN).skip(1) {
        let (body, _) = pem
            .split_once(END)
            .ok_or("incomplete certificate in PKCS#7 bundle")?;
        let pem = format!("{BEGIN}{body}{END}\n");
        let pem_key = openssl(&["x509", "-pubkey", "-noout"], pem.as_bytes())?;
        let der_key = openssl(&["pkey", "-pubin", "-outform", "DER"], &pem_key)?;
        if der_key == public_key.as_bytes() {
            println!(
                "cargo:rustc-env=AUTHV3_CERTIFICATE_PATH={}",
                cert_path.display()
            );
            println!(
                "cargo:rustc-env=AUTHV3_PRIVATE_KEY_PATH={}",
                key_path.display()
            );
            return Ok(());
        }
    }
    Err("the PKCS#8 private key does not match any certificate in the PKCS#7 bundle")
}

fn main() {
    if let Err(error) = validate_identity() {
        eprintln!("authv3-sign: {error}");
        std::process::exit(1);
    }
}
