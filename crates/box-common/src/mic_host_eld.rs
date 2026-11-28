//! Product and host selection for the host-encoded CarPlay microphone path.

/// The C2Air product launcher ships the matched ocbmd/carplayd pair and enables the capability.
pub fn supported() -> bool {
    cfg!(target_arch = "riscv32")
        && std::env::var_os("OCBM_MIC_HOST_ELD").is_some_and(|v| v == "1")
}

/// SUBSCRIBE and the receiver's YAML snapshot use the same top-level host opt-in.
pub fn requested(config: &[u8]) -> bool {
    let mut values = config.split(|&byte| byte == b'\n').filter_map(|line| {
        std::str::from_utf8(line).ok()?.strip_prefix("mic_host_eld:")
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
