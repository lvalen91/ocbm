// SPDX-License-Identifier: GPL-3.0-or-later
// Port of baseline/arm-imx6ul/tools/stage_kernel.py (GPL-3.0-or-later; derived from LIVI by Lasse Heitgres,
// https://github.com/f-io/LIVI, native/livi-link/crates/imx6ul-uboot/src/lib.rs): UpgKey, read_env(),
// env_vars(), layout(), zimage_info(), require_dtb(), kernel_partition(), plan(). Same checks, same
// refusals; one stricter check: the appended DTB must end exactly at the end of the image.
//! Kernel-partition planning for the vendor U-Boot staging path (baseline/README.md §1, §5).

use crate::inflate::{crc32, gunzip};
use aes::cipher::{generic_array::GenericArray, BlockDecrypt, BlockEncrypt, KeyInit};
use aes::Aes128;
use sha2::{Digest, Sha256};

pub const ERASE: usize = 0x10000;
pub const UPDATE_BLOCK: usize = 0x20000;
pub const ENV_BLOCK: usize = 0x30000;
pub const KERNEL: usize = 0x40000;
pub const HEAD: usize = 3 * ERASE;
pub const ENV_SIZE: usize = 0x10000;
pub const ENV_VARS_END: usize = 0x800;
pub const ENV_CRC2_AT: usize = ENV_SIZE - 4;
pub const ZIMAGE_MAGIC: u32 = 0x016F_2818;
pub const FDT_MAGIC: u32 = 0xD00D_FEED;
pub const LOAD: u64 = 0x8080_0000;
pub const KERNEL_PART: usize = 0x34_0000;
pub const UBOOT_PART: usize = 0x4_0000;

pub type R<T> = Result<T, String>;

pub fn sha256(b: &[u8]) -> [u8; 32] {
    Sha256::digest(b).into()
}

pub fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{:02x}", x)).collect()
}

pub fn cbc_encrypt(c: &Aes128, iv: &[u8; 16], data: &[u8]) -> R<Vec<u8>> {
    if data.len() % 16 != 0 {
        return Err("CBC data is not a multiple of 16 bytes".into());
    }
    let mut out = Vec::with_capacity(data.len());
    let mut prev = *iv;
    for blk in data.chunks(16) {
        let mut x = [0u8; 16];
        for i in 0..16 {
            x[i] = blk[i] ^ prev[i];
        }
        let mut g = GenericArray::clone_from_slice(&x);
        c.encrypt_block(&mut g);
        prev.copy_from_slice(&g);
        out.extend_from_slice(&g);
    }
    Ok(out)
}

pub fn cbc_decrypt(c: &Aes128, iv: &[u8; 16], data: &[u8]) -> R<Vec<u8>> {
    if data.len() % 16 != 0 {
        return Err("CBC data is not a multiple of 16 bytes".into());
    }
    let mut out = Vec::with_capacity(data.len());
    let mut prev = *iv;
    for blk in data.chunks(16) {
        let mut g = GenericArray::clone_from_slice(blk);
        c.decrypt_block(&mut g);
        for i in 0..16 {
            out.push(g[i] ^ prev[i]);
        }
        prev.copy_from_slice(blk);
    }
    Ok(out)
}

pub fn aes128(key: &[u8; 16]) -> Aes128 {
    Aes128::new(GenericArray::from_slice(key))
}

/// key || IV = ASCII hex of OCOTP CFG0, CFG1, MAC0, MAC1 (stage_kernel.py UpgKey).
pub struct UpgKey {
    pub text: String,
    key: [u8; 16],
    iv: [u8; 16],
    aes: Aes128,
}

impl UpgKey {
    pub fn new(w: [u32; 4]) -> UpgKey {
        let text = format!("{:08x}{:08x}{:08x}{:08x}", w[0], w[1], w[2], w[3]);
        let mut key = [0u8; 16];
        let mut iv = [0u8; 16];
        key.copy_from_slice(&text.as_bytes()[..16]);
        iv.copy_from_slice(&text.as_bytes()[16..]);
        let aes = aes128(&key);
        UpgKey { text, key, iv, aes }
    }
    pub fn key_bytes(&self) -> &[u8; 16] {
        &self.key
    }
    pub fn iv_bytes(&self) -> &[u8; 16] {
        &self.iv
    }
    /// Every 64 KiB block (and the env payload) is its own CBC stream starting at the same IV.
    pub fn encrypt(&self, d: &[u8]) -> R<Vec<u8>> {
        cbc_encrypt(&self.aes, &self.iv, d)
    }
    pub fn decrypt(&self, d: &[u8]) -> R<Vec<u8>> {
        cbc_decrypt(&self.aes, &self.iv, d)
    }
}

/// unit_info.txt: exactly four lines '0x%08x' (after trimming) = CFG0 CFG1 MAC0 MAC1, other lines ignored.
pub fn fuses_from_unit_info(text: &str) -> R<[u32; 4]> {
    let mut w = Vec::new();
    for line in text.lines() {
        let l = line.trim();
        if l.len() == 10 && l.starts_with("0x") && l[2..].bytes().all(|c| c.is_ascii_hexdigit()) {
            w.push(u32::from_str_radix(&l[2..], 16).unwrap());
        }
    }
    if w.len() != 4 {
        return Err(format!("unit_info: expected exactly 4 lines of the form 0x%08x (CFG0 CFG1 MAC0 MAC1), found {}", w.len()));
    }
    Ok([w[0], w[1], w[2], w[3]])
}

pub fn read_env(block: &[u8], key: &UpgKey) -> R<Vec<u8>> {
    if block.len() != ERASE {
        return Err(format!("update block is {} bytes, not {}", block.len(), ERASE));
    }
    let n = u32::from_le_bytes(block[ERASE - 4..].try_into().unwrap()) as usize;
    if n == 0 || n > ERASE || n % 16 != 0 {
        return Err(format!("update block holds no environment (length word {:#x})", n));
    }
    let payload = key.decrypt(&block[ERASE - n..])?;
    let env = gunzip(&payload, ENV_SIZE + 1).map_err(|e| format!("update environment does not unpack with this unit's key: {}", e))?;
    if env.len() != ENV_SIZE {
        return Err(format!("update environment is {:#x} bytes, not {:#x}", env.len(), ENV_SIZE));
    }
    if crc32(&env[4..ENV_VARS_END]) != u32::from_le_bytes(env[..4].try_into().unwrap()) {
        return Err("update environment fails its CRC".into());
    }
    if crc32(&env[..ENV_CRC2_AT]) != u32::from_le_bytes(env[ENV_CRC2_AT..].try_into().unwrap()) {
        return Err(format!(
            "update environment fails its second CRC (over env[0:{:#x}], stored at {:#x})",
            ENV_CRC2_AT, ENV_CRC2_AT
        ));
    }
    Ok(env)
}

fn latin1(b: &[u8]) -> String {
    b.iter().map(|&c| c as char).collect()
}

/// Python str.split() whitespace for latin-1 text.
fn is_py_ws(c: char) -> bool {
    matches!(c, '\t' | '\n' | '\x0b' | '\x0c' | '\r' | '\x1c' | '\x1d' | '\x1e' | '\x1f' | ' ' | '\u{85}' | '\u{a0}')
}

pub fn env_vars(env: &[u8]) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    for v in env[4..ENV_VARS_END].split(|&b| b == 0) {
        if v.is_empty() {
            break;
        }
        let s = latin1(v);
        if let Some(i) = s.find('=') {
            let (k, x) = (s[..i].to_string(), s[i + 1..].to_string());
            if !out.iter().any(|(kk, _)| *kk == k) {
                out.push((k, x));
            }
        }
    }
    out
}

fn var<'a>(v: &'a [(String, String)], k: &str) -> Option<&'a str> {
    v.iter().find(|(kk, _)| kk == k).map(|(_, x)| x.as_str())
}

fn commands(script: &str) -> Vec<Vec<String>> {
    script
        .split(';')
        .map(|c| c.split(is_py_ws).filter(|t| !t.is_empty()).map(String::from).collect::<Vec<_>>())
        .filter(|c| !c.is_empty())
        .collect()
}

fn hexnum(s: &str) -> Option<u64> {
    let d = s.strip_prefix("0x")?;
    if d.is_empty() || !d.bytes().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    u64::from_str_radix(d, 16).ok()
}

#[derive(Debug, Clone, PartialEq)]
pub struct Layout {
    pub kernel_len: usize,
    pub staging: usize,
    pub pairs: Vec<(usize, usize)>,
}

pub fn layout(env: &[u8], kernel_part: usize) -> R<Layout> {
    let v = env_vars(env);
    let norboot = commands(var(&v, "norboot").ok_or("no norboot in the update environment")?);
    let mut kl = None;
    for c in &norboot {
        if c.len() == 5 && c[0] == "sf" && c[1] == "read" && hexnum(&c[2]) == Some(LOAD) && c[3] == "0x40000" {
            if let Some(k) = hexnum(&c[4]) {
                kl = Some(k as usize);
                break;
            }
        }
    }
    let kl = kl.ok_or("norboot does not read the kernel from 0x40000")?;
    let head: Vec<Option<u64>> = norboot
        .iter()
        .filter(|c| c.len() == 4 && c[0] == "mm" && c[1] == "w" && c[3] == "0x10000")
        .map(|c| hexnum(&c[2]))
        .collect();
    if head != vec![Some(LOAD), Some(LOAD + ERASE as u64), Some(LOAD + 2 * ERASE as u64)] {
        return Err("norboot does not decrypt exactly the first three blocks".into());
    }
    let hw = commands(var(&v, "heweiencrypt").ok_or("no heweiencrypt in the update environment")?);
    let mut frm: Option<u64> = None;
    let mut pairs = Vec::new();
    for c in &hw {
        if c.len() == 5 && c[0] == "sf" && c[1] == "read" && hexnum(&c[2]) == Some(LOAD) && c[4] == "0x10000" {
            frm = hexnum(&c[3]);
        } else if c.len() == 5 && c[0] == "sf" && c[1] == "update" && hexnum(&c[2]) == Some(LOAD) && c[4] == "0x10000" {
            let dst = hexnum(&c[3]);
            if let (Some(f), Some(d)) = (frm, dst) {
                pairs.push((f as usize, d as usize));
            }
            frm = None;
        }
    }
    if pairs.is_empty() {
        return Err("heweiencrypt converts no kernel blocks".into());
    }
    let staging = pairs[0].0;
    let expected: Vec<(usize, usize)> = (0..3).map(|i| (staging + i * ERASE, KERNEL + i * ERASE)).collect();
    let got: Vec<(usize, usize)> = pairs.iter().copied().filter(|p| p.1 != ENV_BLOCK).collect();
    if got != expected {
        return Err("heweiencrypt does not convert three consecutive staging blocks".into());
    }
    if kl <= HEAD || staging < KERNEL + kl || staging + HEAD > KERNEL + kernel_part {
        return Err(format!("kernel {:#x} and staging at {:#x} do not fit the kernel partition", kl, staging));
    }
    Ok(Layout { kernel_len: kl, staging, pairs })
}

#[derive(Debug, Clone, Copy)]
pub struct ZInfo {
    pub zimage_len: usize,
    pub dtb_at: Option<usize>,
    pub dtb_size: usize,
}

pub fn zimage_info(z: &[u8]) -> R<ZInfo> {
    if z.len() <= HEAD || z.len() < 0x30 || u32::from_le_bytes(z[0x24..0x28].try_into().unwrap()) != ZIMAGE_MAGIC {
        return Err("not an ARM zImage".into());
    }
    let start = u32::from_le_bytes(z[0x28..0x2c].try_into().unwrap()) as i64;
    let end = u32::from_le_bytes(z[0x2c..0x30].try_into().unwrap()) as i64;
    let zlen = end - start;
    let mut zi = ZInfo { zimage_len: zlen.max(0) as usize, dtb_at: None, dtb_size: 0 };
    if zlen > 0 && (zlen as usize) < z.len() && z.len() - zlen as usize >= 8 {
        let at = zlen as usize;
        if u32::from_be_bytes(z[at..at + 4].try_into().unwrap()) == FDT_MAGIC {
            zi.dtb_at = Some(at);
            zi.dtb_size = u32::from_be_bytes(z[at + 4..at + 8].try_into().unwrap()) as usize;
        }
    }
    Ok(zi)
}

/// The image must END in a complete appended DTB (without one the vendor U-Boot's FDT takes over:
/// console=ttyLogFile0, vendor partitions, no recovery reachable).
pub fn require_dtb(z: &[u8]) -> R<ZInfo> {
    let zi = zimage_info(z)?;
    let at = zi.dtb_at.ok_or(
        "image has no appended DTB (no FDT magic right after the zImage): the vendor U-Boot's own FDT would take over",
    )?;
    if zi.dtb_size < 0x28 || at + zi.dtb_size > z.len() {
        return Err(format!("appended DTB is truncated (totalsize {}, {} bytes present)", zi.dtb_size, z.len() - at));
    }
    if at + zi.dtb_size != z.len() {
        return Err(format!("{} bytes follow the appended DTB: not a zImage + DTB image", z.len() - at - zi.dtb_size));
    }
    Ok(zi)
}

pub fn kernel_partition(current: &[u8], z: &[u8], lay: &Layout, key: &UpgKey) -> R<Vec<u8>> {
    require_dtb(z)?;
    if z.len() > lay.kernel_len {
        return Err(format!("image is {} bytes, this unit's U-Boot reads {}", z.len(), lay.kernel_len));
    }
    let so = lay.staging - KERNEL;
    if so + HEAD > current.len() {
        return Err("staging blocks lie outside the kernel partition".into());
    }
    let mut part = vec![0xFFu8; current.len()];
    part[..HEAD].copy_from_slice(&current[..HEAD]);
    part[HEAD..z.len()].copy_from_slice(&z[HEAD..]);
    for i in 0..3 {
        let enc = key.encrypt(&z[i * ERASE..(i + 1) * ERASE])?;
        part[so + i * ERASE..so + (i + 1) * ERASE].copy_from_slice(&enc);
    }
    Ok(part)
}

pub struct Plan {
    pub part: Vec<u8>,
    pub unchanged: bool,
    pub report: Vec<String>,
}

/// plan(): mtd0 dump (0x40000 vendor map or 0x30000), current kernel partition, new image, fuse words.
pub fn plan(mtd0: &[u8], cur: &[u8], z: &[u8], fuses: [u32; 4]) -> R<Plan> {
    let mut rep = Vec::new();
    if mtd0.len() != 0x30000 && mtd0.len() != 0x40000 {
        return Err(format!("uboot dump is {:#x} bytes; expected 0x40000 (vendor map) or 0x30000 (ours)", mtd0.len()));
    }
    if cur.len() != KERNEL_PART {
        return Err(format!("kernel dump is {:#x} bytes, not {:#x}", cur.len(), KERNEL_PART));
    }
    let key = UpgKey::new(fuses);
    let env = read_env(&mtd0[UPDATE_BLOCK..UPDATE_BLOCK + ERASE], &key)?;
    rep.push(format!("update env: decrypted with this unit's key, gzip OK, both CRCs OK ({} variables)", env_vars(&env).len()));
    let lay = layout(&env, cur.len())?;
    let so = lay.staging - KERNEL;
    rep.push(format!("layout: kernel_len={:#x} staging={:#x} (partition offset {:#x})", lay.kernel_len, lay.staging, so));
    let zi = require_dtb(z)?;
    rep.push(format!(
        "image: {} bytes sha256 {}; zImage proper {} bytes; appended DTB at {:#x}, totalsize {}",
        z.len(),
        hex(&sha256(z)),
        zi.zimage_len,
        zi.dtb_at.unwrap(),
        zi.dtb_size
    ));
    if z.len() <= lay.kernel_len {
        rep.push(format!("headroom under kernel_len: {} bytes", lay.kernel_len - z.len()));
    }
    let part = kernel_partition(cur, z, &lay, &key)?;
    let unchanged = part == cur;
    rep.push(format!("plan.unchanged (kernel partition already holds this): {}", if unchanged { "True" } else { "False" }));
    rep.push(format!("sha256(current kernel) = {}", hex(&sha256(cur))));
    rep.push(format!("sha256(planned kernel) = {}", hex(&sha256(&part))));
    Ok(Plan { part, unchanged, report: rep })
}

// ------------------------------------------------------------------ self-test helpers (synthetic data)

pub fn env_with(vars: &[String]) -> Vec<u8> {
    let mut env = vec![0u8; ENV_SIZE];
    let text = vars.join("\0");
    env[4..4 + text.len()].copy_from_slice(text.as_bytes());
    env[0x800..0x804].copy_from_slice(&FDT_MAGIC.to_be_bytes());
    for b in env[0x804..ENV_CRC2_AT].iter_mut() {
        *b = 0xFF;
    }
    let c1 = crc32(&env[4..ENV_VARS_END]);
    env[..4].copy_from_slice(&c1.to_le_bytes());
    let c2 = crc32(&env[..ENV_CRC2_AT]);
    env[ENV_CRC2_AT..].copy_from_slice(&c2.to_le_bytes());
    env
}

pub fn vendor_env(kl: usize) -> Vec<u8> {
    let norboot = [
        "run norargs".to_string(),
        "sf probe 0".into(),
        "cp 0x80800800 0x83000000 0xf800".into(),
        format!("sf read 0x80800000 0x40000 {:#x}", kl),
        "mm w 0x80800000 0x10000".into(),
        "mm w 0x80810000 0x10000".into(),
        "mm w 0x80820000 0x10000".into(),
        "bootz 0x80800000 - 0x83000000".into(),
    ];
    let mut hw = vec!["sf probe 0".to_string()];
    for i in 0..3 {
        hw.push(format!("sf read 0x80800000 {:#x} 0x10000", KERNEL + kl + i * ERASE));
        hw.push("mm d 0x80800000 0x10000".into());
        hw.push("mm m 0x80800000 0x10000".into());
        hw.push(format!("sf update 0x80800000 {:#x}  0x10000", KERNEL + i * ERASE));
    }
    for s in [
        " sf probe 0",
        "sf read 0x80810000 0x2d000 0x3000",
        "mm d 0x80810000 0x3000",
        "mm z 0x80810000 0x2ff0 0x80800000 0x10000",
        "mm m 0x80800000 0x10000",
        "sf update 0x80800000 0x30000  0x10000",
    ] {
        hw.push(s.into());
    }
    env_with(&[
        "bootdelay=3".into(),
        format!("norboot={};", norboot.join(";")),
        format!("heweiencrypt={};", hw.join(";")),
    ])
}

/// Update block as the vendor stores it: gzip (fixed-Huffman run-length coding here), padded to 4 KiB, UpgKey-encrypted,
/// at the end of the 64 KiB block, the length word in its last 4 bytes.
pub fn update_block(env: &[u8], key: &UpgKey) -> Vec<u8> {
    let mut payload = crate::inflate::gzip_rle(env);
    let pad = (0x1000 - payload.len() % 0x1000) % 0x1000;
    payload.extend(std::iter::repeat(0u8).take(pad));
    let payload = key.encrypt(&payload).unwrap();
    let mut blk = vec![0x5Au8; ERASE];
    let n = payload.len();
    blk[ERASE - n..].copy_from_slice(&payload);
    blk[ERASE - 4..].copy_from_slice(&(n as u32).to_le_bytes());
    blk
}

pub fn synthetic_zimage(n: usize, dtb: &[u8]) -> Vec<u8> {
    let mut z: Vec<u8> = (0..n).map(|i| ((i * 7 + i / 251) & 0xFF) as u8).collect();
    z[0x24..0x28].copy_from_slice(&ZIMAGE_MAGIC.to_le_bytes());
    z[0x28..0x2c].copy_from_slice(&0u32.to_le_bytes());
    z[0x2c..0x30].copy_from_slice(&(n as u32).to_le_bytes());
    z.extend_from_slice(dtb);
    z
}

pub fn synthetic_dtb() -> Vec<u8> {
    let mut d = Vec::new();
    d.extend_from_slice(&FDT_MAGIC.to_be_bytes());
    d.extend_from_slice(&0x40u32.to_be_bytes());
    d.extend_from_slice(&[0u8; 0x38]);
    d
}
