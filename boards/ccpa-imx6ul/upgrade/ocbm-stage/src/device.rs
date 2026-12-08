// SPDX-License-Identifier: GPL-3.0-or-later
//! The on-unit flow on the STOCK firmware (vendor MTD map): identify, back up, plan, write, verify, erase
//! the env block. Every path is relative to Platform::root() so the whole flow runs in host tests against
//! a stand-in /proc, /sys and an in-memory NOR model.

use crate::flash::{read_all, Flash, MtdInfo, MTD_NORFLASH, MTD_WRITEABLE};
use crate::stage::{self, hex, sha256, Layout, UpgKey, ERASE, ENV_BLOCK, HEAD, KERNEL_PART, R, UBOOT_PART, UPDATE_BLOCK};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

pub const EXIT_OK: i32 = 0;
pub const EXIT_FAILED_ROLLED_BACK: i32 = 1;
pub const EXIT_USAGE: i32 = 2;
pub const EXIT_NOTHING: i32 = 3;
pub const EXIT_REFUSED: i32 = 4;
pub const EXIT_FAILED_UNBOOTABLE: i32 = 5;

pub const ROOTFS_PART_VENDOR: usize = 0xC8_0000;
/// /proc/mtd of the stock 3.14.52 kernel (bootargs mtdparts=21e0000.qspi:256k(uboot),3328K(kernel),12800K(rootfs);
/// sizes: CPC200-CCPA_resources documentation/01_Firmware_Architecture/kernel_compilation.md; erasesize 64 KiB:
/// flash_layout.md). Compared line by line after trimming trailing blanks.
pub const PROC_MTD: &str = "dev:    size   erasesize  name\n\
mtd0: 00040000 00010000 \"uboot\"\n\
mtd1: 00340000 00010000 \"kernel\"\n\
mtd2: 00c80000 00010000 \"rootfs\"\n";
pub const MTDPARTS: &str = "mtdparts=21e0000.qspi:256k(uboot),3328K(kernel),12800K(rootfs)";
const PART_SIZES: [usize; 3] = [UBOOT_PART, KERNEL_PART, ROOTFS_PART_VENDOR];
const OTP_WORDS: [&str; 4] = ["HW_OCOTP_CFG0", "HW_OCOTP_CFG1", "HW_OCOTP_MAC0", "HW_OCOTP_MAC1"];

pub trait Platform {
    fn root(&self) -> &Path;
    fn open_mtd(&self, n: usize, write: bool) -> R<Box<dyn Flash>>;
    /// sync + drop the page cache, so a following read of a file on the stick comes from the medium.
    fn drop_caches(&self);
    fn p(&self, rel: &str) -> PathBuf {
        self.root().join(rel.trim_start_matches('/'))
    }
}

#[cfg(target_os = "linux")]
pub struct RealPlatform;

#[cfg(target_os = "linux")]
impl Platform for RealPlatform {
    fn root(&self) -> &Path {
        Path::new("/")
    }
    fn open_mtd(&self, n: usize, write: bool) -> R<Box<dyn Flash>> {
        Ok(Box::new(crate::flash::dev::DevMtd::open(&format!("/dev/mtd{}", n), write)?))
    }
    fn drop_caches(&self) {
        unsafe { libc::sync() };
        let _ = fs::write("/proc/sys/vm/drop_caches", "3\n");
    }
}

macro_rules! say {
    ($($a:tt)*) => {{ println!("ocbm-stage: {}", format!($($a)*)); let _ = std::io::stdout().flush(); }};
}

pub struct Refused(pub i32, pub String);
type X<T> = Result<T, Refused>;
fn refuse<T>(m: impl Into<String>) -> X<T> {
    Err(Refused(EXIT_REFUSED, m.into()))
}
fn rf(e: String) -> Refused {
    Refused(EXIT_REFUSED, e)
}

fn read_text(pl: &dyn Platform, rel: &str) -> R<String> {
    fs::read(pl.p(rel)).map(|b| String::from_utf8_lossy(&b).into_owned()).map_err(|e| format!("{}: {}", rel, e))
}

/// Parse a /sys/fsl_otp word: "0x" followed by 1..8 hex digits (the driver's exact printf is UNVERIFIED).
pub fn parse_otp(s: &str) -> R<u32> {
    let t = s.trim();
    let d = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")).ok_or_else(|| format!("OCOTP word {:?} is not 0x<hex>", t))?;
    if d.is_empty() || d.len() > 8 || !d.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Err(format!("OCOTP word {:?} is not 0x<1..8 hex digits>", t));
    }
    Ok(u32::from_str_radix(d, 16).unwrap())
}

pub struct Unit {
    pub fuses: [u32; 4],
    pub uuid: String,
    pub mtd0: Vec<u8>,
    pub layout: Layout,
}

fn norm_lines(s: &str) -> Vec<String> {
    s.lines().map(|l| l.trim_end().to_string()).filter(|l| !l.is_empty()).collect()
}

fn read_twice(pl: &dyn Platform, n: usize) -> R<Vec<u8>> {
    let mut f = pl.open_mtd(n, false)?;
    let a = read_all(&mut *f)?;
    let b = read_all(&mut *f)?;
    if sha256(&a) != sha256(&b) {
        return Err(format!("mtd{} reads differently twice", n));
    }
    Ok(a)
}

/// Pre-flight on the running STOCK system. Nothing is written anywhere.
pub fn check_stock(pl: &dyn Platform) -> X<Unit> {
    let rel = read_text(pl, "proc/sys/kernel/osrelease").map_err(rf)?;
    if !rel.trim().starts_with("3.14.") {
        return refuse(format!("kernel {} is not the stock 3.14 kernel; this tool runs only on the stock firmware", rel.trim()));
    }
    say!("kernel {}: stock series", rel.trim());
    let compat = fs::read(pl.p("proc/device-tree/compatible"))
        .or_else(|_| fs::read(pl.p("sys/firmware/devicetree/base/compatible")))
        .map_err(|e| rf(format!("device-tree compatible not readable: {}", e)))?;
    let ok = compat.split(|&b| b == 0).any(|c| c == b"fsl,imx6ull" || c == b"fsl,imx6ul");
    if !ok {
        return refuse(format!("device tree compatible {:?} names no fsl,imx6ul/fsl,imx6ull", String::from_utf8_lossy(&compat)));
    }
    say!("SoC: i.MX6UL/ULL (device-tree compatible)");
    let pm = read_text(pl, "proc/mtd").map_err(rf)?;
    if norm_lines(&pm) != norm_lines(PROC_MTD) {
        return refuse(format!("/proc/mtd is not the vendor map (uboot 256K, kernel 3328K, rootfs 12800K):\n{}", pm.trim_end()));
    }
    let cl = read_text(pl, "proc/cmdline").map_err(rf)?;
    if !cl.split_whitespace().any(|t| t == MTDPARTS) {
        return refuse(format!("kernel command line lacks {} (partition offsets unproven)", MTDPARTS));
    }
    say!("MTD map: vendor (uboot @0x0 0x40000, kernel @0x40000 0x340000, rootfs @0x380000 0xc80000)");
    for (n, sz) in PART_SIZES.iter().enumerate() {
        let f = pl.open_mtd(n, false).map_err(rf)?;
        let i: MtdInfo = f.info();
        if i.kind != MTD_NORFLASH || i.size != *sz || i.erasesize != ERASE || i.flags & MTD_WRITEABLE == 0 {
            return refuse(format!("mtd{}: MEMGETINFO {:?} is not NOR, {:#x} B, 64 KiB erase, writeable", n, i, sz));
        }
    }
    let mut w = [0u32; 4];
    for (i, name) in OTP_WORDS.iter().enumerate() {
        let t = read_text(pl, &format!("sys/fsl_otp/{}", name)).map_err(rf)?;
        w[i] = parse_otp(&t).map_err(rf)?;
    }
    if w[0] == 0 && w[1] == 0 {
        return refuse("OCOTP CFG0 and CFG1 read as zero");
    }
    say!("OCOTP CFG0 CFG1 MAC0 MAC1 read from /sys/fsl_otp (values not printed)");
    let mtd0 = read_twice(pl, 0).map_err(rf)?;
    let key = UpgKey::new(w);
    let env = stage::read_env(&mtd0[UPDATE_BLOCK..UPDATE_BLOCK + ERASE], &key).map_err(rf)?;
    let lay = stage::layout(&env, KERNEL_PART).map_err(rf)?;
    say!(
        "update env: decrypts with this unit's key, gzip and both CRCs OK; kernel_len {:#x}, staging at partition offset {:#x}",
        lay.kernel_len,
        lay.staging - stage::KERNEL
    );
    Ok(Unit { fuses: w, uuid: key.text.clone(), mtd0, layout: lay })
}

// ------------------------------------------------------------------ stick

fn canon(p: &Path) -> R<PathBuf> {
    fs::canonicalize(p).map_err(|e| format!("{}: {}", p.display(), e))
}

/// The stick must be a directory on a read-write vfat mount (/proc/mounts, longest matching mount point).
pub fn check_stick(pl: &dyn Platform, stick: &Path, need: u64) -> X<PathBuf> {
    let s = canon(stick).map_err(rf)?;
    if !s.is_dir() {
        return refuse(format!("{}: not a directory", s.display()));
    }
    let mounts = read_text(pl, "proc/mounts").map_err(rf)?;
    let mut best: Option<(usize, String, String)> = None;
    for l in mounts.lines() {
        let f: Vec<&str> = l.split_whitespace().collect();
        if f.len() < 4 {
            continue;
        }
        let mp = f[1].replace("\\040", " ");
        let inside = s == Path::new(&mp) || s.starts_with(&mp);
        if inside && best.as_ref().map_or(true, |b| mp.len() >= b.0) {
            best = Some((mp.len(), f[2].to_string(), f[3].to_string()));
        }
    }
    let (_, fstype, opts) = best.ok_or_else(|| rf(format!("{}: no mount in /proc/mounts", s.display())))?;
    if fstype != "vfat" {
        return refuse(format!("{}: filesystem {} is not vfat", s.display(), fstype));
    }
    if !opts.split(',').any(|o| o == "rw") {
        return refuse(format!("{}: mounted read-only ({})", s.display(), opts));
    }
    let free = free_bytes(&s).map_err(rf)?;
    if free < need {
        return refuse(format!("{}: {} bytes free, {} needed", s.display(), free, need));
    }
    let probe = s.join(".ocbm-probe");
    let data: Vec<u8> = (0..4096u32).map(|i| (i.wrapping_mul(2654435761) >> 13) as u8).collect();
    let w = (|| -> R<()> {
        let mut f = File::create(&probe).map_err(|e| e.to_string())?;
        f.write_all(&data).map_err(|e| e.to_string())?;
        f.sync_all().map_err(|e| e.to_string())
    })();
    if let Err(e) = w {
        let _ = fs::remove_file(&probe);
        return refuse(format!("{}: cannot write to the stick: {}", s.display(), e));
    }
    pl.drop_caches();
    let back = fs::read(&probe).unwrap_or_default();
    let _ = fs::remove_file(&probe);
    if back != data {
        return refuse(format!("{}: a probe file does not read back as written", s.display()));
    }
    say!("stick {}: vfat, read-write, {} bytes free, probe write/read OK", s.display(), free);
    Ok(s)
}

#[cfg(unix)]
fn free_bytes(p: &Path) -> R<u64> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let c = CString::new(p.as_os_str().as_bytes()).map_err(|e| e.to_string())?;
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut st) } != 0 {
        return Err(format!("statvfs {}: {}", p.display(), std::io::Error::last_os_error()));
    }
    Ok(st.f_bavail as u64 * st.f_frsize as u64)
}

fn evict(f: &File) {
    #[cfg(target_os = "linux")]
    unsafe {
        use std::os::unix::io::AsRawFd;
        libc::posix_fadvise(f.as_raw_fd(), 0, 0, libc::POSIX_FADV_DONTNEED);
    }
    let _ = f;
}

fn sha_file(pl: &dyn Platform, p: &Path) -> R<[u8; 32]> {
    use sha2::{Digest, Sha256};
    pl.drop_caches();
    let mut f = File::open(p).map_err(|e| format!("{}: {}", p.display(), e))?;
    evict(&f);
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 0x10000];
    loop {
        let n = f.read(&mut buf).map_err(|e| format!("{}: {}", p.display(), e))?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(h.finalize().into())
}

fn fsync_dir(p: &Path) {
    if let Ok(d) = File::open(p) {
        let _ = d.sync_all();
    }
}

const BACKUP_FILES: [&str; 3] = ["mtd0.bin", "mtd1.bin", "mtd2.bin"];

fn unit_info_text(u: &Unit, proc_mtd: &str) -> String {
    let mut s = String::from("# ocbm-stage backup: OCOTP CFG0 CFG1 MAC0 MAC1 (the unit's UpgKey; keep private)\n");
    for l in proc_mtd.lines() {
        s.push_str(&format!("# {}\n", l));
    }
    for w in u.fuses {
        s.push_str(&format!("0x{:08x}\n", w));
    }
    s
}

/// Stream mtdN to `dst` while hashing (pass A), read it again hashing only (pass B); equal or retry.
fn backup_one(pl: &dyn Platform, n: usize, dst: &Path) -> R<[u8; 32]> {
    use sha2::{Digest, Sha256};
    for attempt in 1..=3 {
        let mut f = pl.open_mtd(n, false)?;
        let size = f.info().size;
        let mut out = File::create(dst).map_err(|e| format!("{}: {}", dst.display(), e))?;
        let (mut ha, mut hb) = (Sha256::new(), Sha256::new());
        let mut buf = vec![0u8; 0x10000];
        let mut off = 0;
        while off < size {
            let end = (off + buf.len()).min(size);
            f.read_at(off, &mut buf[..end - off])?;
            ha.update(&buf[..end - off]);
            out.write_all(&buf[..end - off]).map_err(|e| format!("{}: {}", dst.display(), e))?;
            off = end;
        }
        out.sync_all().map_err(|e| format!("{}: fsync: {}", dst.display(), e))?;
        drop(out);
        off = 0;
        while off < size {
            let end = (off + buf.len()).min(size);
            f.read_at(off, &mut buf[..end - off])?;
            hb.update(&buf[..end - off]);
            off = end;
        }
        let (a, b): ([u8; 32], [u8; 32]) = (ha.finalize().into(), hb.finalize().into());
        if a == b {
            return Ok(a);
        }
        say!("mtd{}: two reads differ (attempt {} of 3), reading again", n, attempt);
    }
    Err(format!("mtd{} never read identically twice in 3 attempts", n))
}

fn parse_sums(t: &str) -> Vec<(String, String)> {
    t.lines()
        .filter_map(|l| {
            let mut it = l.split_whitespace();
            let h = it.next()?;
            let n = it.next()?.trim_start_matches('*');
            Some((n.to_string(), h.to_string()))
        })
        .collect()
}

/// Backup of mtd0..2 + unit_info.txt + SHA256SUMS into <stick>/ocbm-backup/<uuid>/, verified from the stick.
/// An existing complete backup of this unit is verified and kept instead (its mtd0/mtd1 must equal flash now).
pub fn backup(pl: &dyn Platform, stick: &Path, u: &Unit) -> X<[[u8; 32]; 3]> {
    let dir = stick.join("ocbm-backup").join(&u.uuid);
    let sums_p = dir.join("SHA256SUMS");
    let proc_mtd = read_text(pl, "proc/mtd").map_err(rf)?;
    if sums_p.exists() {
        say!("existing backup in ocbm-backup/{}/: verifying it", u.uuid);
        let sums = parse_sums(&fs::read_to_string(&sums_p).map_err(|e| rf(e.to_string()))?);
        let mut out = [[0u8; 32]; 3];
        for name in BACKUP_FILES.iter().chain(["unit_info.txt"].iter()) {
            let want = sums.iter().find(|(n, _)| n == name).map(|(_, h)| h.clone()).ok_or_else(|| rf(format!("existing backup: SHA256SUMS has no {}", name)))?;
            let got = hex(&sha_file(pl, &dir.join(name)).map_err(rf)?);
            if got != want {
                return refuse(format!("existing backup ocbm-backup/{}/{} does not match its SHA256SUMS; move that directory away and retry", u.uuid, name));
            }
            if let Some(i) = BACKUP_FILES.iter().position(|b| b == name) {
                out[i].copy_from_slice(&hex_to(&got));
            }
        }
        let ui = fs::read_to_string(dir.join("unit_info.txt")).map_err(|e| rf(e.to_string()))?;
        if stage::fuses_from_unit_info(&ui).map_err(rf)? != u.fuses {
            return refuse("existing backup's unit_info.txt is of another unit");
        }
        for n in 0..2 {
            let now = sha256(&read_twice(pl, n).map_err(rf)?);
            if now != out[n] {
                return refuse(format!("existing backup's mtd{}.bin differs from flash now; move ocbm-backup/{} away and retry", n, u.uuid));
            }
        }
        say!("existing backup verified (all files match SHA256SUMS, mtd0/mtd1 equal flash now); kept");
        return Ok(out);
    }
    fs::create_dir_all(&dir).map_err(|e| rf(format!("{}: {}", dir.display(), e)))?;
    let mut hs = [[0u8; 32]; 3];
    for (n, name) in BACKUP_FILES.iter().enumerate() {
        let part = dir.join(format!("{}.part", name));
        hs[n] = backup_one(pl, n, &part).map_err(rf)?;
        fs::rename(&part, dir.join(name)).map_err(|e| rf(format!("rename {}: {}", name, e)))?;
        say!("mtd{}: read twice identical, sha256 {}, written to ocbm-backup/{}/{}", n, hex(&hs[n]), u.uuid, name);
    }
    let ui = unit_info_text(u, &proc_mtd);
    write_synced(&dir.join("unit_info.txt"), ui.as_bytes()).map_err(rf)?;
    let mut sums = String::new();
    for (n, name) in BACKUP_FILES.iter().enumerate() {
        sums.push_str(&format!("{}  {}\n", hex(&hs[n]), name));
    }
    sums.push_str(&format!("{}  unit_info.txt\n", hex(&sha256(ui.as_bytes()))));
    let tmp = dir.join("SHA256SUMS.part");
    write_synced(&tmp, sums.as_bytes()).map_err(rf)?;
    fs::rename(&tmp, &sums_p).map_err(|e| rf(e.to_string()))?;
    fsync_dir(&dir);
    fsync_dir(stick);
    for (n, name) in BACKUP_FILES.iter().enumerate() {
        if sha_file(pl, &dir.join(name)).map_err(rf)? != hs[n] {
            return refuse(format!("ocbm-backup/{}/{} does not read back from the stick as written", u.uuid, name));
        }
    }
    if sha_file(pl, &dir.join("unit_info.txt")).map_err(rf)? != sha256(ui.as_bytes()) || fs::read(&sums_p).map_err(|e| rf(e.to_string()))? != sums.as_bytes() {
        return refuse("unit_info.txt or SHA256SUMS does not read back from the stick as written");
    }
    say!("backup complete and re-read from the stick: ocbm-backup/{}/ (mtd0-2, unit_info.txt, SHA256SUMS)", u.uuid);
    Ok(hs)
}

fn hex_to(h: &str) -> Vec<u8> {
    (0..h.len() / 2).map(|i| u8::from_str_radix(&h[2 * i..2 * i + 2], 16).unwrap_or(0)).collect()
}

fn write_synced(p: &Path, d: &[u8]) -> R<()> {
    let mut f = OpenOptions::new().write(true).create(true).truncate(true).open(p).map_err(|e| format!("{}: {}", p.display(), e))?;
    f.write_all(d).map_err(|e| format!("{}: {}", p.display(), e))?;
    f.sync_all().map_err(|e| format!("{}: {}", p.display(), e))
}

// ------------------------------------------------------------------ write

fn write_block(f: &mut dyn Flash, i: usize, data: &[u8]) -> R<()> {
    let off = i * ERASE;
    let mut last = String::new();
    for _ in 0..2 {
        if let Err(e) = f.erase(off, ERASE) {
            last = e;
            continue;
        }
        let mut b = vec![0u8; ERASE];
        f.read_at(off, &mut b)?;
        if b.iter().any(|&x| x != 0xFF) {
            last = format!("block {:#x} not erased after MEMERASE", off);
            continue;
        }
        if let Err(e) = f.write_at(off, data) {
            last = e;
            continue;
        }
        f.read_at(off, &mut b)?;
        if b == data {
            return Ok(());
        }
        last = format!("block {:#x} does not read back as written", off);
    }
    Err(last)
}

fn rollback(f: &mut dyn Flash, cur: &[u8], touched: &[usize]) -> bool {
    say!("ROLLBACK: restoring {} block(s) of the kernel partition from the copy read before the write", touched.len());
    let mut ok = true;
    for &i in touched {
        if let Err(e) = write_block(f, i, &cur[i * ERASE..(i + 1) * ERASE]) {
            say!("ROLLBACK: block {:#x}: {}", i * ERASE, e);
            ok = false;
        }
    }
    let now = read_all(f).map(|v| sha256(&v));
    let good = ok && now.as_ref().map_or(false, |h| *h == sha256(cur));
    if good {
        say!("ROLLBACK verified: the kernel partition equals the stock one again (sha256 {})", hex(&sha256(cur)));
    } else {
        say!("ROLLBACK FAILED: the kernel partition is not the stock one. DO NOT POWER OFF the unit; keep the stick (ocbm-backup/) for an SPI-programmer restore");
    }
    good
}

pub struct Opts<'a> {
    pub stick: &'a Path,
    pub image: Vec<u8>,
    pub expect_sha256: String,
    pub dry_run: bool,
}

pub fn ignore_signals() {
    #[cfg(unix)]
    unsafe {
        for s in [libc::SIGHUP, libc::SIGINT, libc::SIGTERM, libc::SIGPIPE, libc::SIGQUIT] {
            libc::signal(s, libc::SIG_IGN);
        }
    }
}

const BACKUP_BYTES: u64 = (UBOOT_PART + KERNEL_PART + ROOTFS_PART_VENDOR) as u64;

pub fn install(pl: &dyn Platform, o: Opts) -> i32 {
    match install_inner(pl, o) {
        Ok(c) => c,
        Err(Refused(c, m)) => {
            if c == EXIT_REFUSED {
                say!("REFUSED: {} (nothing written to flash)", m);
            } else {
                say!("{}", m);
            }
            c
        }
    }
}

fn install_inner(pl: &dyn Platform, o: Opts) -> X<i32> {
    ignore_signals();
    let z = o.image;
    let got = hex(&sha256(&z));
    if got != o.expect_sha256 {
        return refuse(format!("image sha256 {} != expected {}", got, o.expect_sha256));
    }
    let zi = stage::require_dtb(&z).map_err(rf)?;
    say!("image: {} B, sha256 {}, zImage {} B + DTB {} B", z.len(), got, zi.zimage_len, zi.dtb_size);
    let u = check_stock(pl)?;
    if z.len() > u.layout.kernel_len {
        return refuse(format!("image is {} B, this unit's U-Boot reads {} B", z.len(), u.layout.kernel_len));
    }
    let have_backup = o.stick.join("ocbm-backup").join(&u.uuid).join("SHA256SUMS").exists();
    let need = if o.dry_run || have_backup { 0x10_0000 } else { BACKUP_BYTES + 0x10_0000 };
    let stick = check_stick(pl, o.stick, need)?;
    // The kernel partition and mtd0 as they are now (plan input); compared against the backup below.
    let cur = read_twice(pl, 1).map_err(rf)?;
    let pl0 = stage::plan(&u.mtd0, &cur, &z, u.fuses).map_err(rf)?;
    for l in &pl0.report {
        say!("plan: {}", l);
    }
    let part = pl0.part;
    // Self-checks of the plan before anything is written.
    let key = UpgKey::new(u.fuses);
    let so = u.layout.staging - stage::KERNEL;
    let mut staged = Vec::new();
    for i in 0..3 {
        staged.extend(key.decrypt(&part[so + i * ERASE..so + (i + 1) * ERASE]).map_err(rf)?);
    }
    if staged != z[..HEAD] || part[..HEAD] != cur[..HEAD] || part[HEAD..z.len()] != z[HEAD..] {
        return refuse("internal plan check failed (staged head, kept head or body)");
    }
    let again = stage::plan(&u.mtd0, &part, &z, u.fuses).map_err(rf)?;
    if !again.unchanged {
        return refuse("internal plan check failed (the plan is not a fixed point)");
    }
    let env_erased = u.mtd0[ENV_BLOCK..ENV_BLOCK + ERASE].iter().all(|&b| b == 0xFF);
    let converted = part != cur && part[HEAD..] == cur[HEAD..];
    if converted {
        say!("the kernel partition already holds this kernel (U-Boot converted its staged head): nothing to do");
        return Ok(EXIT_NOTHING);
    }
    if pl0.unchanged && env_erased {
        say!("the kernel partition already holds this staged image and the env block is erased: the conversion runs at the next boot; nothing to do");
        return Ok(EXIT_NOTHING);
    }
    if !pl0.unchanged && env_erased {
        return refuse("the env block is already erased while the kernel partition differs from the plan: an unknown conversion is pending");
    }
    let nb = KERNEL_PART / ERASE;
    let diff: Vec<usize> = (0..nb).filter(|&i| part[i * ERASE..(i + 1) * ERASE] != cur[i * ERASE..(i + 1) * ERASE]).collect();
    if diff.iter().any(|&i| i < HEAD / ERASE) {
        return refuse("internal plan check failed (the plan changes the head blocks)");
    }
    let kl = u.layout.kernel_len;
    // Phase A: blocks reaching past kernel_len (staging). U-Boot reads only [0, kernel_len), so with the old
    // body bytes kept below kernel_len in a shared block the stock kernel still boots after phase A.
    let mut phase_a: Vec<(usize, Vec<u8>)> = Vec::new();
    for &i in diff.iter().filter(|&&i| (i + 1) * ERASE > kl) {
        let mut b = part[i * ERASE..(i + 1) * ERASE].to_vec();
        if i * ERASE < kl {
            b[..kl - i * ERASE].copy_from_slice(&cur[i * ERASE..kl]);
        }
        if b[..] != cur[i * ERASE..(i + 1) * ERASE] {
            phase_a.push((i, b));
        }
    }
    let phase_b: Vec<usize> = diff.iter().copied().filter(|&i| i * ERASE < kl).collect();
    say!(
        "write plan: {} differing 64 KiB block(s); phase A (staging, stock kernel still bootable): {}; phase B (kernel body, NOT bootable until the env erase): {}; then env erase",
        diff.len(),
        phase_a.len(),
        phase_b.len()
    );
    if o.dry_run {
        say!("dry run: no backup written, nothing written to flash");
        return Ok(if pl0.unchanged { EXIT_NOTHING } else { EXIT_OK });
    }
    let hs = backup(pl, &stick, &u)?;
    if sha256(&cur) != hs[1] || sha256(&u.mtd0) != hs[0] {
        return refuse("mtd0/mtd1 as planned differ from the backup just made");
    }
    // ---- flash writes start here
    let mut k = pl.open_mtd(1, true).map_err(rf)?;
    let mut touched: Vec<usize> = Vec::new();
    let fail = |k: &mut dyn Flash, touched: &[usize], m: String| -> X<i32> {
        say!("FAILED: {}", m);
        if rollback(k, &cur, touched) {
            Err(Refused(EXIT_FAILED_ROLLED_BACK, "failed after the write started; the kernel partition was restored and verified: the unit boots stock".into()))
        } else {
            Err(Refused(EXIT_FAILED_UNBOOTABLE, "failed and the restore failed: the unit will not boot; SPI programmer + ocbm-backup/ needed".into()))
        }
    };
    if !pl0.unchanged {
        for (i, b) in &phase_a {
            touched.push(*i);
            if let Err(e) = write_block(&mut *k, *i, b) {
                return fail(&mut *k, &touched, e);
            }
        }
        let mut low = vec![0u8; kl];
        if let Err(e) = k.read_at(0, &mut low) {
            return fail(&mut *k, &touched, e);
        }
        if low[..] != cur[..kl] {
            return fail(&mut *k, &touched, "phase A changed bytes below kernel_len".into());
        }
        say!("phase A done and verified: staging written, stock kernel bytes unchanged");
        say!("phase B: writing the kernel body; from now until the env erase completes a power loss needs an SPI programmer");
        for &i in &phase_b {
            if !touched.contains(&i) {
                touched.push(i);
            }
            if let Err(e) = write_block(&mut *k, i, &part[i * ERASE..(i + 1) * ERASE]) {
                return fail(&mut *k, &touched, e);
            }
        }
        match read_all(&mut *k) {
            Ok(v) if sha256(&v) == sha256(&part) => say!("kernel partition read back in full: sha256 {} = plan", hex(&sha256(&part))),
            Ok(v) => return fail(&mut *k, &touched, format!("kernel partition reads back as {}, plan {}", hex(&sha256(&v)), hex(&sha256(&part)))),
            Err(e) => return fail(&mut *k, &touched, e),
        }
    } else {
        say!("the kernel partition already holds this staged image; only the env erase is left");
    }
    // ---- env block (mtd0 + 0x30000, one block); the rest of mtd0 must not change
    let mut m0 = pl.open_mtd(0, true).map_err(rf)?;
    let mut erased = false;
    for attempt in 1..=3 {
        if let Err(e) = m0.erase(ENV_BLOCK, ERASE) {
            say!("env erase attempt {}: {}", attempt, e);
            continue;
        }
        let mut b = vec![0u8; ERASE];
        if m0.read_at(ENV_BLOCK, &mut b).is_ok() && b.iter().all(|&x| x == 0xFF) {
            erased = true;
            break;
        }
        say!("env erase attempt {}: block does not read back all 0xFF", attempt);
    }
    let m0now = read_all(&mut *m0).map_err(|e| e.to_string());
    let rest_ok = m0now.as_ref().map_or(false, |v| v[..ENV_BLOCK] == u.mtd0[..ENV_BLOCK] && v[ENV_BLOCK + ERASE..] == u.mtd0[ENV_BLOCK + ERASE..]);
    if !erased || !rest_ok {
        let m = if !rest_ok { "mtd0 outside the env block changed or is unreadable (U-Boot region!)" } else { "the env block did not erase" };
        // A restored stock partition still carries its own staged head, so U-Boot converts back to stock if the
        // env is gone (round trip, kernel_encryption.md "Round trip, stock kernel").
        return fail(&mut *k, &touched, m.into());
    }
    say!("env block erased and read back all 0xFF; mtd0 outside it unchanged (U-Boot untouched)");
    match read_all(&mut *k) {
        Ok(v) if sha256(&v) == sha256(&part) => {}
        _ => return fail(&mut *k, &touched, "kernel partition changed after the env erase".into()),
    }
    say!("STAGED: at the next boot U-Boot converts the staged head and boots the OCBM baseline kernel");
    Ok(EXIT_OK)
}

// ------------------------------------------------------------------ tests (host, stand-in /proc /sys + NOR model)

#[cfg(test)]
pub mod tests {
    use super::*;
    use crate::flash::MemNor;
    use std::cell::{Cell, RefCell};
    use std::rc::Rc;

    pub struct TestPlatform {
        pub root: PathBuf,
        pub mtd: Vec<Rc<RefCell<Vec<u8>>>>,
        pub fail_at: Rc<Cell<usize>>,
        pub writes: Rc<Cell<usize>>,
        pub fail_mtd: Cell<Option<usize>>,
        pub fail_always: Cell<Option<usize>>,
        /// consecutive failing erase/write calls once the injected failure fires
        pub burst: Cell<usize>,
        pub burst_left: Rc<Cell<usize>>,
    }

    impl Platform for TestPlatform {
        fn root(&self) -> &Path {
            &self.root
        }
        fn open_mtd(&self, n: usize, _w: bool) -> R<Box<dyn Flash>> {
            let size = self.mtd[n].borrow().len();
            let inject = self.fail_mtd.get() == Some(n);
            Ok(Box::new(MemNor {
                data: self.mtd[n].clone(),
                info: MtdInfo { kind: MTD_NORFLASH, flags: 0xc00, size, erasesize: ERASE },
                fail_at: if inject { self.fail_at.clone() } else { Rc::new(Cell::new(0)) },
                writes: self.writes.clone(),
                fail_always: self.fail_always.get() == Some(n),
                burst: if inject { self.burst.get() } else { 0 },
                burst_left: self.burst_left.clone(),
            }))
        }
        fn drop_caches(&self) {}
    }

    pub const FUSES: [u32; 4] = [0x0123ABCD, 0x89EF4567, 0xDEADBEEF, 1];

    fn tmpdir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("ocbm-stage-test-{}-{}", tag, std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    pub fn setup(tag: &str) -> (TestPlatform, PathBuf, Vec<u8>) {
        let root = tmpdir(tag);
        let w = |rel: &str, s: &[u8]| {
            let p = root.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, s).unwrap();
        };
        w("proc/sys/kernel/osrelease", b"3.14.52+g94d07bb\n");
        w("proc/device-tree/compatible", b"fsl,imx6ul-14x14-evk\0fsl,imx6ull\0");
        w("proc/mtd", PROC_MTD.as_bytes());
        w("proc/cmdline", format!("console=ttyLogFile0 root=/dev/mtdblock2 rootfstype=jffs2 {} rootwait quiet rw\n", MTDPARTS).as_bytes());
        for (n, v) in OTP_WORDS.iter().zip(FUSES) {
            w(&format!("sys/fsl_otp/{}", n), format!("0x{:x}\n", v).as_bytes());
        }
        let stick = root.join("mnt/UPAN");
        fs::create_dir_all(&stick).unwrap();
        let stick = fs::canonicalize(&stick).unwrap();
        w("proc/mounts", format!("rootfs / rootfs rw 0 0\n/dev/sda1 {} vfat rw,relatime,fmask=0022 0 0\n", stick.display()).as_bytes());
        let key = UpgKey::new(FUSES);
        let mut m0 = vec![0x5Au8; UBOOT_PART];
        m0[UPDATE_BLOCK..UPDATE_BLOCK + ERASE].copy_from_slice(&stage::update_block(&stage::vendor_env(0x302FD8), &key));
        for b in m0[ENV_BLOCK..ENV_BLOCK + ERASE].iter_mut() {
            *b = 0x33;
        }
        // stock-like kernel partition: a "DCP head", a body, a staged copy of its own head
        let mut m1: Vec<u8> = (0..KERNEL_PART).map(|i| (i % 13) as u8).collect();
        for b in m1[0x302FD8 + HEAD..].iter_mut() {
            *b = 0xFF;
        }
        let m2: Vec<u8> = (0..ROOTFS_PART_VENDOR).map(|i| (i / 7) as u8).collect();
        let z = stage::synthetic_zimage(0x2F0001, &stage::synthetic_dtb());
        let pl = TestPlatform {
            root,
            mtd: vec![Rc::new(RefCell::new(m0)), Rc::new(RefCell::new(m1)), Rc::new(RefCell::new(m2))],
            fail_at: Rc::new(Cell::new(0)),
            writes: Rc::new(Cell::new(0)),
            fail_mtd: Cell::new(None),
            fail_always: Cell::new(None),
            burst: Cell::new(1),
            burst_left: Rc::new(Cell::new(0)),
        };
        (pl, stick, z)
    }

    fn opts(stick: &Path, z: &[u8], dry: bool) -> Opts<'static> {
        Opts { stick: Box::leak(stick.to_path_buf().into_boxed_path()), image: z.to_vec(), expect_sha256: hex(&sha256(z)), dry_run: dry }
    }

    #[test]
    fn check_stock_ok_and_refusals() {
        let (pl, _s, _z) = setup("chk");
        assert!(check_stock(&pl).is_ok());
        fs::write(pl.root.join("proc/mtd"), "dev:    size   erasesize  name\nmtd0: 00030000 00010000 \"uboot\"\n").unwrap();
        assert!(check_stock(&pl).is_err());
        fs::write(pl.root.join("proc/mtd"), PROC_MTD).unwrap();
        fs::write(pl.root.join("sys/fsl_otp/HW_OCOTP_MAC1"), "0x2\n").unwrap();
        assert!(check_stock(&pl).is_err(), "another unit's key must not decrypt the env");
        fs::write(pl.root.join("sys/fsl_otp/HW_OCOTP_MAC1"), "0x1\n").unwrap();
        fs::write(pl.root.join("proc/sys/kernel/osrelease"), "7.2.10\n").unwrap();
        assert!(check_stock(&pl).is_err());
    }

    #[test]
    fn dry_run_writes_nothing() {
        let (pl, s, z) = setup("dry");
        let before: Vec<Vec<u8>> = pl.mtd.iter().map(|m| m.borrow().clone()).collect();
        assert_eq!(install(&pl, opts(&s, &z, true)), EXIT_OK);
        assert_eq!(pl.writes.get(), 0);
        for (m, b) in pl.mtd.iter().zip(before) {
            assert!(*m.borrow() == b);
        }
        assert!(!s.join("ocbm-backup").exists());
    }

    #[test]
    fn full_install_then_idempotent() {
        let (pl, s, z) = setup("full");
        let cur = pl.mtd[1].borrow().clone();
        let m0 = pl.mtd[0].borrow().clone();
        assert_eq!(install(&pl, opts(&s, &z, false)), EXIT_OK);
        let key = UpgKey::new(FUSES);
        let lay = stage::layout(&stage::vendor_env(0x302FD8), KERNEL_PART).unwrap();
        let want = stage::kernel_partition(&cur, &z, &lay, &key).unwrap();
        assert!(*pl.mtd[1].borrow() == want);
        let n0 = pl.mtd[0].borrow().clone();
        assert!(n0[ENV_BLOCK..ENV_BLOCK + ERASE].iter().all(|&b| b == 0xFF));
        assert!(n0[..ENV_BLOCK] == m0[..ENV_BLOCK] && n0[ENV_BLOCK + ERASE..] == m0[ENV_BLOCK + ERASE..]);
        let dir = s.join("ocbm-backup").join(UpgKey::new(FUSES).text);
        assert_eq!(fs::read(dir.join("mtd1.bin")).unwrap(), cur);
        assert_eq!(fs::read(dir.join("mtd0.bin")).unwrap(), m0);
        assert_eq!(stage::fuses_from_unit_info(&fs::read_to_string(dir.join("unit_info.txt")).unwrap()).unwrap(), FUSES);
        let sums = fs::read_to_string(dir.join("SHA256SUMS")).unwrap();
        assert!(sums.contains(&format!("{}  mtd1.bin", hex(&sha256(&cur)))));
        // second run: staged + env erased -> 3, nothing written
        let w = pl.writes.get();
        assert_eq!(install(&pl, opts(&s, &z, false)), EXIT_NOTHING);
        assert_eq!(pl.writes.get(), w);
        // U-Boot converted (head rewritten): still 3
        for b in pl.mtd[1].borrow_mut()[..HEAD].iter_mut() {
            *b ^= 0x55;
        }
        assert_eq!(install(&pl, opts(&s, &z, false)), EXIT_NOTHING);
    }

    #[test]
    fn existing_backup_is_verified_and_kept() {
        let (pl, s, z) = setup("keep");
        assert_eq!(install(&pl, opts(&s, &z, true)), EXIT_OK);
        let u = check_stock(&pl).ok().unwrap();
        assert!(backup(&pl, &s, &u).is_ok());
        assert!(backup(&pl, &s, &u).is_ok(), "second backup run verifies and keeps");
        let p = s.join("ocbm-backup").join(&u.uuid).join("mtd2.bin");
        let mut b = fs::read(&p).unwrap();
        b[5] ^= 1;
        fs::write(&p, b).unwrap();
        assert!(backup(&pl, &s, &u).is_err(), "a damaged existing backup is refused");
    }

    #[test]
    fn readonly_stick_refused_nothing_written() {
        let (pl, s, z) = setup("ro");
        fs::write(pl.root.join("proc/mounts"), format!("/dev/sda1 {} vfat ro,relatime 0 0\n", s.display())).unwrap();
        assert_eq!(install(&pl, opts(&s, &z, false)), EXIT_REFUSED);
        assert_eq!(pl.writes.get(), 0);
    }

    #[test]
    fn wrong_sha_and_oversize_refused() {
        let (pl, s, z) = setup("sha");
        let mut o = opts(&s, &z, false);
        o.expect_sha256 = "00".repeat(32);
        assert_eq!(install(&pl, o), EXIT_REFUSED);
        let big = stage::synthetic_zimage(0x302FD8, &stage::synthetic_dtb());
        assert_eq!(install(&pl, opts(&s, &big, false)), EXIT_REFUSED);
        let nodtb = stage::synthetic_zimage(0x2F0001, &[]);
        assert_eq!(install(&pl, opts(&s, &nodtb, false)), EXIT_REFUSED);
        assert_eq!(pl.writes.get(), 0);
    }

    #[test]
    fn failure_mid_write_rolls_back_to_stock() {
        for at in [1usize, 2, 7, 20, 60] {
            let (pl, s, z) = setup(&format!("rb{}", at));
            let cur = pl.mtd[1].borrow().clone();
            let m0 = pl.mtd[0].borrow().clone();
            pl.fail_mtd.set(Some(1));
            pl.fail_at.set(at);
            pl.burst.set(2); // both attempts of write_block fail; the restore then succeeds
            let rc = install(&pl, opts(&s, &z, false));
            assert_eq!(rc, EXIT_FAILED_ROLLED_BACK, "fail at op {}", at);
            assert!(*pl.mtd[1].borrow() == cur, "kernel partition restored (fail at {})", at);
            assert!(*pl.mtd[0].borrow() == m0, "env untouched (fail at {})", at);
        }
    }

    #[test]
    fn env_erase_failure_rolls_back() {
        // one failed erase, the retry succeeds: staged
        let (pl, s, z) = setup("envretry");
        pl.fail_mtd.set(Some(0));
        pl.fail_at.set(1);
        assert_eq!(install(&pl, opts(&s, &z, false)), EXIT_OK);
        // every env erase fails: the kernel partition is restored, mtd0 unchanged
        let (pl, s, z) = setup("envfail");
        let cur = pl.mtd[1].borrow().clone();
        let m0 = pl.mtd[0].borrow().clone();
        pl.fail_always.set(Some(0));
        assert_eq!(install(&pl, opts(&s, &z, false)), EXIT_FAILED_ROLLED_BACK);
        assert!(*pl.mtd[1].borrow() == cur);
        assert!(*pl.mtd[0].borrow() == m0);
    }

    #[test]
    fn restore_failure_reports_unbootable() {
        let (pl, s, z) = setup("unboot");
        pl.fail_mtd.set(Some(1));
        pl.fail_at.set(30);
        pl.burst.set(100_000);
        assert_eq!(install(&pl, opts(&s, &z, false)), EXIT_FAILED_UNBOOTABLE);
    }
}
