// SPDX-License-Identifier: GPL-3.0-or-later
//! `ocbm-stage --self-test`: synthetic data only, no unit identity, no device access. Mirrors
//! stage_kernel.py's self-test (FIPS-197 / SP 800-38A vectors, env, layout, partition, plan) plus
//! SHA-256, CRC-32 and inflate vectors.

use crate::inflate::{crc32, gunzip, vectors};
use crate::stage::*;

pub fn run() -> i32 {
    let mut fails: Vec<String> = Vec::new();
    let mut check = |name: &str, ok: bool| {
        println!("  {:<66} {}", name, if ok { "ok" } else { "FAIL" });
        if !ok {
            fails.push(name.to_string());
        }
    };
    println!("self-test (synthetic data only, no unit identity)");
    let h = |s: &str| -> Vec<u8> { (0..s.len() / 2).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).unwrap()).collect() };
    let k16 = |s: &str| -> [u8; 16] { h(s).try_into().unwrap() };

    let a = aes128(&k16("000102030405060708090a0b0c0d0e0f"));
    let iv0 = [0u8; 16];
    // single block ECB == CBC with zero IV
    let ct = cbc_encrypt(&a, &iv0, &h("00112233445566778899aabbccddeeff")).unwrap();
    check("AES-128 FIPS-197 C.1 encrypt", hex(&ct) == "69c4e0d86a7b0430d8cdb78070b4c55a");
    check("AES-128 FIPS-197 C.1 decrypt", hex(&cbc_decrypt(&a, &iv0, &ct).unwrap()) == "00112233445566778899aabbccddeeff");
    let k = aes128(&k16("2b7e151628aed2a6abf7158809cf4f3c"));
    let iv = k16("000102030405060708090a0b0c0d0e0f");
    let pt = h("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51");
    let c = cbc_encrypt(&k, &iv, &pt).unwrap();
    check("CBC SP800-38A F.2.1 (two blocks)", hex(&c) == "7649abac8119b246cee98e9b12e9197d5086cb9b507219ee95db113a917678b2");
    check("CBC SP800-38A F.2.2 decrypt", cbc_decrypt(&k, &iv, &c).unwrap() == pt);
    check("CBC refuses a partial block", cbc_encrypt(&k, &iv, &pt[..17]).is_err());
    check("SHA-256 FIPS 180-2 'abc'", hex(&sha256(b"abc")) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    check("SHA-256 of empty input", hex(&sha256(b"")) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    check("CRC-32 check value '123456789'", crc32(b"123456789") == 0xCBF4_3926);
    for (name, gz, want) in vectors() {
        check(name, gunzip(&gz, 1 << 20).map_or(false, |o| o == want));
    }

    const FUSES: [u32; 4] = [0x0123ABCD, 0x89EF4567, 0xDEADBEEF, 1]; // LIVI's test constants, not a unit
    let key = UpgKey::new(FUSES);
    check("UpgKey is the fuse words in hex", key.key_bytes() == b"0123abcd89ef4567" && key.iv_bytes() == b"deadbeef00000001");
    let ui = "dev:    size   erasesize  name\nmtd0: 00040000 00010000 \"uboot\"\n0x0123abcd\n0x89ef4567\n0xdeadbeef\n0x00000001\n";
    check("unit_info parser: four 0x%08x lines", fuses_from_unit_info(ui).ok() == Some(FUSES));
    check("unit_info parser refuses five words", fuses_from_unit_info(&format!("{}0x00000000\n", ui)).is_err());

    let venv = vendor_env(0x302FD8);
    check("update env unpacks and checks its CRC", read_env(&update_block(&venv, &key), &key).ok() == Some(venv.clone()));
    let mut bad = venv.clone();
    bad[0x10] ^= 1;
    check("corrupted env fails its CRC", read_env(&update_block(&bad, &key), &key).is_err());
    for (at, what) in [(0x9000usize, "FDT area"), (ENV_CRC2_AT, "stored second CRC"), (0x800, "FDT magic")] {
        let mut b2 = venv.clone();
        b2[at] ^= 0x40;
        let r = read_env(&update_block(&b2, &key), &key);
        check(
            &format!("env with a bad byte in the {} fails the second CRC", what),
            crc32(&b2[4..ENV_VARS_END]) == u32::from_le_bytes(b2[..4].try_into().unwrap()) && r.as_ref().err().map_or(false, |e| e.contains("second CRC")),
        );
    }
    let other = UpgKey::new([FUSES[0], FUSES[1], FUSES[2], 2]);
    check("wrong key is refused", read_env(&update_block(&venv, &key), &other).is_err());
    let lay = layout(&venv, KERNEL_PART);
    check("layout from norboot + heweiencrypt", lay.as_ref().map_or(false, |l| (l.kernel_len, l.staging) == (0x302FD8, 0x342FD8)));
    check("layout outside the partition refused", layout(&venv, 0x320000).is_err());
    check("norboot without kernel read refused", layout(&env_with(&["norboot=bootz 0x80800000".into()]), KERNEL_PART).is_err());
    let lay_0225 = layout(&vendor_env(0x303080), KERNEL_PART);
    check("layout of a 0x303080 (2025.02.25.1521-style) env", lay_0225.map_or(false, |l| (l.kernel_len, l.staging) == (0x303080, 0x343080)));

    let dtb = synthetic_dtb();
    let cur: Vec<u8> = (0..KERNEL_PART).map(|i| (i % 13) as u8).collect();
    let z = synthetic_zimage(0x2F0001, &dtb);
    let lay2 = Layout { kernel_len: 0x300000, staging: 0x340000, pairs: vec![] };
    match kernel_partition(&cur, &z, &lay2, &key) {
        Ok(part) => {
            check("head kept from current", part[..HEAD] == cur[..HEAD]);
            check("body is the zImage after the head", part[HEAD..z.len()] == z[HEAD..]);
            check("gap after the zImage is 0xFF", part[z.len()..0x300000].iter().all(|&b| b == 0xFF));
            let mut staged = Vec::new();
            for i in 0..3 {
                staged.extend(key.decrypt(&part[0x300000 + i * ERASE..0x300000 + (i + 1) * ERASE]).unwrap());
            }
            check("staged blocks decrypt (fresh IV per 64 KiB) to the zImage head", staged == z[..HEAD]);
            check("after the staging blocks is 0xFF", part[0x330000..].iter().all(|&b| b == 0xFF));
        }
        Err(e) => check(&format!("kernel_partition: {}", e), false),
    }
    let small = Layout { kernel_len: 0x100000, staging: 0x140000, pairs: vec![] };
    check("zImage U-Boot would cut off is refused", kernel_partition(&cur, &synthetic_zimage(0x100001, &dtb), &small, &key).is_err());
    check("non-zImage refused", kernel_partition(&cur, &vec![0u8; 0x100000], &lay2, &key).is_err());
    check("image without an appended DTB refused", kernel_partition(&cur, &synthetic_zimage(0x2F0001, &[]), &lay2, &key).is_err());
    check("image with a truncated appended DTB refused", kernel_partition(&cur, &synthetic_zimage(0x2F0001, &dtb[..0x20]), &lay2, &key).is_err());
    let mut trailing = synthetic_zimage(0x2F0001, &dtb);
    trailing.extend_from_slice(&[0u8; 16]);
    check("image with bytes after the DTB refused", kernel_partition(&cur, &trailing, &lay2, &key).is_err());

    let mut uboot = vec![0x5Au8; 0x40000];
    uboot[UPDATE_BLOCK..UPDATE_BLOCK + ERASE].copy_from_slice(&update_block(&venv, &key));
    match plan(&uboot, &cur, &z, FUSES) {
        Ok(p1) => {
            let direct = kernel_partition(&cur, &z, &layout(&venv, KERNEL_PART).unwrap(), &key).unwrap();
            check("plan() from a uboot dump equals kernel_partition()", p1.part == direct && !p1.unchanged);
            check("plan() is a fixed point", plan(&uboot, &p1.part, &z, FUSES).map_or(false, |p| p.unchanged));
        }
        Err(e) => check(&format!("plan(): {}", e), false),
    }
    check("appended DTB detected", zimage_info(&z).map_or(false, |i| i.dtb_at == Some(0x2F0001)));
    check("plan() refuses another unit's key", plan(&uboot, &cur, &z, [1, 2, 3, 4]).is_err());
    check("plan() refuses an image without an appended DTB", plan(&uboot, &cur, &synthetic_zimage(0x2F0001, &[]), FUSES).is_err());
    check("device: /sys/fsl_otp word parser", crate::device::parse_otp("0x1d16c1d7\n").ok() == Some(0x1d16c1d7) && crate::device::parse_otp("0x0").ok() == Some(0) && crate::device::parse_otp("1d16").is_err() && crate::device::parse_otp("0x123456789").is_err());

    println!("self-test: {}", if fails.is_empty() { "PASS".to_string() } else { format!("FAIL ({}): {}", fails.len(), fails.join(", ")) });
    if fails.is_empty() {
        0
    } else {
        1
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn self_test_passes() {
        assert_eq!(super::run(), 0);
    }
}
