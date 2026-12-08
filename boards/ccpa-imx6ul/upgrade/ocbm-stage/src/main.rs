// SPDX-License-Identifier: GPL-3.0-or-later
//! ocbm-stage: stage 1 of the CCPA stock -> OCBM baseline upgrade, run by tmp/once.sh on the STOCK firmware
//! (boards/ccpa-imx6ul/upgrade/README.md).
//!
//!   ocbm-stage --self-test
//!   ocbm-stage --check-stock
//!   ocbm-stage [--dry-run] --stick DIR --zimage FILE [--dtb FILE] --expect-sha256 HEX
//!   ocbm-stage plan --mtd0 F --mtd1 F --zimage F [--dtb F] --unit-info F [--out F]     (offline, no device)
//!
//! The image is FILE (zImage + appended DTB) or, with --dtb, FILE (zImage without DTB) followed by the DTB;
//! --expect-sha256 is the sha256 of that combined image.
//! Exit: 0 staged (dry run: would stage), 3 nothing to do (already staged / installed), 4 refused (nothing
//! written to flash), 1 failed after the write started and the stock kernel partition was restored and
//! verified, 5 failed and the restore failed (unit will not boot), 2 usage.

// Off Linux only --self-test and plan are built in; the device flow is exercised by the host unit tests.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

mod device;
mod flash;
mod inflate;
mod selftest;
mod stage;

fn usage() -> i32 {
    eprintln!(
        "usage: ocbm-stage --self-test | --check-stock\n       \
         ocbm-stage [--dry-run] --stick DIR --zimage FILE [--dtb FILE] --expect-sha256 HEX\n       \
         ocbm-stage plan --mtd0 F --mtd1 F --zimage F [--dtb F] --unit-info F [--out F]"
    );
    device::EXIT_USAGE
}

struct Args {
    flags: Vec<String>,
    kv: Vec<(String, String)>,
}

fn parse(argv: &[String], with_value: &[&str]) -> Option<Args> {
    let mut a = Args { flags: vec![], kv: vec![] };
    let mut i = 0;
    while i < argv.len() {
        let s = &argv[i];
        if with_value.contains(&s.as_str()) {
            let v = argv.get(i + 1)?.clone();
            if a.kv.iter().any(|(k, _)| k == s) {
                return None;
            }
            a.kv.push((s.clone(), v));
            i += 2;
        } else {
            a.flags.push(s.clone());
            i += 1;
        }
    }
    Some(a)
}

impl Args {
    fn get(&self, k: &str) -> Option<&str> {
        self.kv.iter().find(|(kk, _)| kk == k).map(|(_, v)| v.as_str())
    }
}

fn load_image(zimage: &str, dtb: Option<&str>) -> Result<Vec<u8>, String> {
    let mut z = std::fs::read(zimage).map_err(|e| format!("{}: {}", zimage, e))?;
    if let Some(d) = dtb {
        let zi = stage::zimage_info(&z)?;
        if zi.dtb_at.is_some() || zi.zimage_len != z.len() {
            return Err(format!("{}: with --dtb the zImage must be exactly the zImage proper ({} B header length, {} B file)", zimage, zi.zimage_len, z.len()));
        }
        z.extend(std::fs::read(d).map_err(|e| format!("{}: {}", d, e))?);
    }
    Ok(z)
}

fn cmd_plan(a: &Args) -> i32 {
    let run = || -> Result<i32, String> {
        let need = |k: &str| a.get(k).ok_or(format!("plan needs {}", k));
        let mtd0 = std::fs::read(need("--mtd0")?).map_err(|e| e.to_string())?;
        let mtd1 = std::fs::read(need("--mtd1")?).map_err(|e| e.to_string())?;
        let z = load_image(need("--zimage")?, a.get("--dtb"))?;
        let ui = std::fs::read_to_string(need("--unit-info")?).map_err(|e| e.to_string())?;
        let f = stage::fuses_from_unit_info(&ui)?;
        println!("fuses: 4 OCOTP words read from {} (values not printed)", need("--unit-info")?);
        let p = stage::plan(&mtd0, &mtd1, &z, f)?;
        for l in &p.report {
            println!("{}", l);
        }
        if let Some(out) = a.get("--out") {
            let tmp = format!("{}.tmp", out);
            std::fs::write(&tmp, &p.part).map_err(|e| e.to_string())?;
            std::fs::rename(&tmp, out).map_err(|e| e.to_string())?;
            println!("wrote {} ({} bytes)", out, p.part.len());
        }
        Ok(0)
    };
    match run() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("ocbm-stage: {}", e);
            device::EXIT_REFUSED
        }
    }
}

fn main() {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let code = real_main(&argv);
    std::process::exit(code);
}

fn real_main(argv: &[String]) -> i32 {
    if argv.is_empty() {
        return usage();
    }
    match argv[0].as_str() {
        "--self-test" if argv.len() == 1 => return selftest::run(),
        "plan" => {
            return match parse(&argv[1..], &["--mtd0", "--mtd1", "--zimage", "--dtb", "--unit-info", "--out"]) {
                Some(a) if a.flags.is_empty() => cmd_plan(&a),
                _ => usage(),
            }
        }
        _ => {}
    }
    device_main(argv)
}

#[cfg(target_os = "linux")]
fn device_main(argv: &[String]) -> i32 {
    use device::{check_stock, install, Opts, RealPlatform, Refused};
    use std::path::PathBuf;
    if argv.len() == 1 && argv[0] == "--check-stock" {
        return match check_stock(&RealPlatform) {
            Ok(_) => {
                println!("ocbm-stage: check-stock: OK (stock firmware, vendor map, update env decrypts with this unit's key)");
                0
            }
            Err(Refused(c, m)) => {
                println!("ocbm-stage: check-stock: REFUSED: {}", m);
                c
            }
        };
    }
    let a = match parse(argv, &["--stick", "--zimage", "--dtb", "--expect-sha256"]) {
        Some(a) => a,
        None => return usage(),
    };
    let dry = a.flags.iter().any(|f| f == "--dry-run");
    if a.flags.iter().any(|f| f != "--dry-run") {
        return usage();
    }
    let (stick, zimage, sha) = match (a.get("--stick"), a.get("--zimage"), a.get("--expect-sha256")) {
        (Some(s), Some(z), Some(h)) => (s, z, h),
        _ => return usage(),
    };
    if sha.len() != 64 || !sha.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)) {
        eprintln!("ocbm-stage: --expect-sha256 must be 64 lowercase hex");
        return device::EXIT_USAGE;
    }
    let image = match load_image(zimage, a.get("--dtb")) {
        Ok(z) => z,
        Err(e) => {
            println!("ocbm-stage: REFUSED: {} (nothing written to flash)", e);
            return device::EXIT_REFUSED;
        }
    };
    let lock = PathBuf::from("/tmp/ocbm-stage.lock");
    let lf = match std::fs::OpenOptions::new().create(true).write(true).open(&lock) {
        Ok(f) => f,
        Err(e) => {
            println!("ocbm-stage: REFUSED: lock {}: {}", lock.display(), e);
            return device::EXIT_REFUSED;
        }
    };
    use std::os::unix::io::AsRawFd;
    if unsafe { libc::flock(lf.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        println!("ocbm-stage: REFUSED: another ocbm-stage is running (nothing written to flash)");
        return device::EXIT_REFUSED;
    }
    let stick = PathBuf::from(stick);
    install(&RealPlatform, Opts { stick: &stick, image, expect_sha256: sha.to_string(), dry_run: dry })
}

#[cfg(not(target_os = "linux"))]
fn device_main(_argv: &[String]) -> i32 {
    eprintln!("ocbm-stage: device modes run only on the unit (Linux); this build offers --self-test and plan");
    device::EXIT_USAGE
}
