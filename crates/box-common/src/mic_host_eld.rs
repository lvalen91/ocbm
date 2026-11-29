//! Product and host selection for the host-encoded CarPlay microphone path.

/// Both ocbmd and carplayd must receive the runtime opt-in. The C2Air product
/// launcher sets it, and a CCPA mainline bench can set it for its matched pair.
pub fn supported() -> bool {
    supported_on(
        std::env::consts::ARCH,
        std::env::var_os("OCBM_MIC_HOST_ELD").is_some_and(|v| v == "1"),
        crate::radio_identity::is_ccpa_mainline,
    )
}

fn supported_on(arch: &str, enabled: bool, ccpa_mainline: impl FnOnce() -> bool) -> bool {
    enabled
        && match arch {
            "riscv32" => true,
            "arm" => ccpa_mainline(),
            _ => false,
        }
}

/// SUBSCRIBE and the receiver's YAML snapshot use the same top-level host opt-in.
pub fn requested(config: &[u8]) -> bool {
    let mut values = config.split(|&byte| byte == b'\n').filter_map(|line| {
        std::str::from_utf8(line)
            .ok()?
            .strip_prefix("mic_host_eld:")
    });
    values.next().is_some_and(|v| v.trim() == "true") && values.next().is_none()
}

#[cfg(test)]
#[test]
fn only_a_single_top_level_opt_in_enables_host_encoding() {
    assert!(requested(b"wireless: true\nmic_host_eld: true\n"));
    assert!(!requested(b"mic_host_eld: false\n"));
    assert!(!requested(b"custom: |\n  mic_host_eld: true\n"));
    assert!(!requested(b"mic_host_eld: true\nmic_host_eld: false\n"));
}

#[cfg(test)]
#[test]
fn runtime_opt_in_requires_riscv_or_the_ccpa_mainline_arm_board() {
    assert!(!supported_on("arm", false, || panic!("no opt-in")));
    assert!(supported_on("arm", true, || true));
    assert!(!supported_on("arm", true, || false));
    assert!(!supported_on("riscv32", false, || panic!("no opt-in")));
    assert!(supported_on("riscv32", true, || panic!(
        "C2Air does not probe ARM identity"
    )));
    assert!(!supported_on("aarch64", true, || panic!(
        "unsupported architecture"
    )));
}
