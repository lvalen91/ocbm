// SPDX-License-Identifier: GPL-3.0-or-later
//! MTD access. On the unit: /dev/mtdN character devices, MEMGETINFO and MEMERASE ioctls, data written
//! with pwrite() into erased blocks (the mtdchar write path that mtd-utils `flashcp` uses on NOR; MEMWRITE
//! exists for NAND OOB/raw modes and is not needed on NOR). Tests use an in-memory NOR model.

use crate::stage::R;

pub const MTD_NORFLASH: u8 = 3;
pub const MTD_WRITEABLE: u32 = 0x400;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MtdInfo {
    pub kind: u8,
    pub flags: u32,
    pub size: usize,
    pub erasesize: usize,
}

pub trait Flash {
    fn info(&self) -> MtdInfo;
    fn read_at(&mut self, off: usize, buf: &mut [u8]) -> R<()>;
    fn erase(&mut self, off: usize, len: usize) -> R<()>;
    fn write_at(&mut self, off: usize, data: &[u8]) -> R<()>;
}

pub fn read_all(f: &mut dyn Flash) -> R<Vec<u8>> {
    let n = f.info().size;
    let mut v = vec![0u8; n];
    let mut off = 0;
    while off < n {
        let end = (off + 0x10000).min(n);
        f.read_at(off, &mut v[off..end])?;
        off = end;
    }
    Ok(v)
}

#[cfg(target_os = "linux")]
pub mod dev {
    use super::*;
    use std::fs::{File, OpenOptions};
    use std::os::unix::fs::FileExt;
    use std::os::unix::io::AsRawFd;

    #[repr(C)]
    #[derive(Default)]
    struct MtdInfoUser {
        kind: u8,
        flags: u32,
        size: u32,
        erasesize: u32,
        writesize: u32,
        oobsize: u32,
        padding: u64,
    }
    #[repr(C)]
    struct EraseInfoUser {
        start: u32,
        length: u32,
    }
    const fn ioc(dir: u32, nr: u32, size: usize) -> u32 {
        (dir << 30) | ((size as u32) << 16) | ((b'M' as u32) << 8) | nr
    }
    // include/uapi/mtd/mtd-abi.h: MEMGETINFO _IOR('M', 1, struct mtd_info_user), MEMERASE _IOW('M', 2, ...)
    const MEMGETINFO: u32 = ioc(2, 1, std::mem::size_of::<MtdInfoUser>());
    const MEMERASE: u32 = ioc(1, 2, std::mem::size_of::<EraseInfoUser>());
    const _: () = assert!(std::mem::size_of::<MtdInfoUser>() == 32);
    const _: () = assert!(MEMGETINFO == 0x8020_4D01 && MEMERASE == 0x4008_4D02);

    pub struct DevMtd {
        f: File,
        info: MtdInfo,
        path: String,
    }

    impl DevMtd {
        pub fn open(path: &str, write: bool) -> R<DevMtd> {
            let f = OpenOptions::new().read(true).write(write).open(path).map_err(|e| format!("{}: {}", path, e))?;
            let mut u = MtdInfoUser::default();
            let r = unsafe { libc::ioctl(f.as_raw_fd(), MEMGETINFO as _, &mut u as *mut MtdInfoUser) };
            if r != 0 {
                return Err(format!("{}: MEMGETINFO failed: {}", path, std::io::Error::last_os_error()));
            }
            let info = MtdInfo { kind: u.kind, flags: u.flags, size: u.size as usize, erasesize: u.erasesize as usize };
            Ok(DevMtd { f, info, path: path.to_string() })
        }
    }

    impl Flash for DevMtd {
        fn info(&self) -> MtdInfo {
            self.info
        }
        fn read_at(&mut self, off: usize, buf: &mut [u8]) -> R<()> {
            self.f.read_exact_at(buf, off as u64).map_err(|e| format!("{}: read at {:#x}: {}", self.path, off, e))
        }
        fn erase(&mut self, off: usize, len: usize) -> R<()> {
            let e = EraseInfoUser { start: off as u32, length: len as u32 };
            let r = unsafe { libc::ioctl(self.f.as_raw_fd(), MEMERASE as _, &e as *const EraseInfoUser) };
            if r != 0 {
                return Err(format!("{}: MEMERASE {:#x}+{:#x} failed: {}", self.path, off, len, std::io::Error::last_os_error()));
            }
            Ok(())
        }
        fn write_at(&mut self, off: usize, data: &[u8]) -> R<()> {
            self.f.write_all_at(data, off as u64).map_err(|e| format!("{}: write at {:#x}: {}", self.path, off, e))?;
            self.f.sync_all().ok();
            Ok(())
        }
    }
}

/// In-memory NOR model for tests: erase sets 0xFF per erase block, a write can only clear bits.
#[cfg(test)]
pub struct MemNor {
    pub data: std::rc::Rc<std::cell::RefCell<Vec<u8>>>,
    pub info: MtdInfo,
    /// fail the Nth erase/write from now (0 = never); counts down shared across the handle
    pub fail_at: std::rc::Rc<std::cell::Cell<usize>>,
    pub writes: std::rc::Rc<std::cell::Cell<usize>>,
    pub fail_always: bool,
    /// once the counted failure fires, this many consecutive erase/write calls fail (shared counter)
    pub burst: usize,
    pub burst_left: std::rc::Rc<std::cell::Cell<usize>>,
}

#[cfg(test)]
impl MemNor {
    fn tick(&self) -> R<()> {
        self.writes.set(self.writes.get() + 1);
        if self.fail_always {
            return Err("injected flash failure (persistent)".into());
        }
        if self.burst_left.get() > 0 {
            self.burst_left.set(self.burst_left.get() - 1);
            return Err("injected flash failure (burst)".into());
        }
        let n = self.fail_at.get();
        if n > 0 {
            if n == 1 {
                self.fail_at.set(0);
                self.burst_left.set(self.burst.saturating_sub(1));
                return Err("injected flash failure".into());
            }
            self.fail_at.set(n - 1);
        }
        Ok(())
    }
}

#[cfg(test)]
impl Flash for MemNor {
    fn info(&self) -> MtdInfo {
        self.info
    }
    fn read_at(&mut self, off: usize, buf: &mut [u8]) -> R<()> {
        let d = self.data.borrow();
        buf.copy_from_slice(&d[off..off + buf.len()]);
        Ok(())
    }
    fn erase(&mut self, off: usize, len: usize) -> R<()> {
        assert!(off % self.info.erasesize == 0 && len % self.info.erasesize == 0, "unaligned erase");
        self.tick()?;
        for b in self.data.borrow_mut()[off..off + len].iter_mut() {
            *b = 0xFF;
        }
        Ok(())
    }
    fn write_at(&mut self, off: usize, data: &[u8]) -> R<()> {
        self.tick()?;
        let mut d = self.data.borrow_mut();
        for (i, b) in data.iter().enumerate() {
            d[off + i] &= *b;
        }
        Ok(())
    }
}
