//! Bounded subprocess interface for the opt-in AuthV3 bench signer.

use std::path::Path;
use std::time::Duration;

use crate::process::run_bounded;

pub const BOX_SIGNER_PATH: &str = "/opt/ocbm/bin/authv3-sign";

pub fn requested(config: &[u8]) -> bool {
    config.split(|&byte| byte == b'\n').any(|line| {
        std::str::from_utf8(line).is_ok_and(|line| {
            line.strip_prefix("mfi_test_signer:")
                .is_some_and(|value| value.trim() == "true")
        })
    })
}

#[cfg(test)]
#[test]
fn request_must_be_a_top_level_boolean() {
    assert!(requested(b"wireless: true\nmfi_test_signer: true\n"));
    assert!(!requested(b"mfi_test_signer: false\n"));
    assert!(!requested(b"name: |-\n  mfi_test_signer: true\n"));
    assert!(!requested(b"mfi_test_signer: /tmp/other\n"));
}

pub fn configured_path() -> std::io::Result<Option<std::path::PathBuf>> {
    let path = std::env::var_os("OCBM_MFI_TEST_SIGNER").map(std::path::PathBuf::from);
    if path.as_ref().is_some_and(|path| !path.is_absolute()) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "OCBM_MFI_TEST_SIGNER must be an absolute executable path",
        ));
    }
    Ok(path)
}

pub fn certificate(path: &Path) -> Option<Vec<u8>> {
    run_bounded(path, &["cert"], 2048, Duration::from_secs(3)).filter(|cert| !cert.is_empty())
}

pub fn sign(path: &Path, challenge: &[u8]) -> Option<Vec<u8>> {
    use std::fmt::Write as _;
    if challenge.len() != 32 {
        return None;
    }
    let mut digest = String::with_capacity(64);
    for byte in challenge {
        write!(digest, "{byte:02x}").ok()?;
    }
    run_bounded(path, &["sign", &digest], 64, Duration::from_secs(3)).filter(|sig| sig.len() == 64)
}
