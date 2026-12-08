#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Cross-check: ocbm-stage `plan` must produce byte-identical kernel partitions to
baseline/arm-imx6ul/tools/stage_kernel.py on synthetic units (zlib-compressed update envs, i.e. the
dynamic-Huffman inflate path), and refuse what it refuses. Synthetic data only, no unit identity.

  python3 -I crosscheck.py OCBM_STAGE_HOST_BINARY [--real-zimg FILE]
"""
import importlib.util
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

sys.dont_write_bytecode = True   # no __pycache__ next to baseline/arm-imx6ul/tools/stage_kernel.py
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".."))
SK_PATH = os.path.join(REPO, "baseline", "arm-imx6ul", "tools", "stage_kernel.py")
spec = importlib.util.spec_from_file_location("stage_kernel", SK_PATH)
sk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sk)

FUSES = (0x0123ABCD, 0x89EF4567, 0xDEADBEEF, 1)


def env_with(vars_):
    env = bytearray(sk.ENV_SIZE)
    text = "\0".join(vars_).encode()
    env[4:4 + len(text)] = text
    env[0x800:0x804] = struct.pack(">I", sk.FDT_MAGIC)
    env[0x804:sk.ENV_CRC2_AT] = b"\xff" * (sk.ENV_CRC2_AT - 0x804)
    env[:4] = struct.pack("<I", zlib.crc32(bytes(env[4:sk.ENV_VARS_END])))
    env[sk.ENV_CRC2_AT:] = struct.pack("<I", zlib.crc32(bytes(env[:sk.ENV_CRC2_AT])))
    return bytes(env)


def vendor_env(kl):
    norboot = ["run norargs", "sf probe 0", "cp 0x80800800 0x83000000 0xf800",
               "sf read 0x80800000 0x40000 %#x" % kl, "mm w 0x80800000 0x10000",
               "mm w 0x80810000 0x10000", "mm w 0x80820000 0x10000", "bootz 0x80800000 - 0x83000000"]
    hewei = ["sf probe 0"]
    for i in range(3):
        hewei += ["sf read 0x80800000 %#x 0x10000" % (sk.KERNEL + kl + i * sk.ERASE), "mm d 0x80800000 0x10000",
                  "mm m 0x80800000 0x10000", "sf update 0x80800000 %#x  0x10000" % (sk.KERNEL + i * sk.ERASE)]
    hewei += [" sf probe 0", "sf read 0x80810000 0x2d000 0x3000", "mm d 0x80810000 0x3000",
              "mm z 0x80810000 0x2ff0 0x80800000 0x10000", "mm m 0x80800000 0x10000",
              "sf update 0x80800000 0x30000  0x10000"]
    return env_with(["bootdelay=3", "norboot=%s;" % ";".join(norboot), "heweiencrypt=%s;" % ";".join(hewei)])


def update_block(env, key):
    co = zlib.compressobj(9, zlib.DEFLATED, 16 + zlib.MAX_WBITS)
    payload = bytearray(co.compress(env) + co.flush())
    payload += b"\0" * (-len(payload) % 0x1000)
    payload = bytearray(key.encrypt(bytes(payload)))
    blk = bytearray(b"\x5a" * sk.ERASE)
    blk[sk.ERASE - len(payload):] = payload
    blk[sk.ERASE - 4:] = struct.pack("<I", len(payload))
    return bytes(blk)


def zimage(n, dtb):
    z = bytearray(((i * 7 + i // 251) & 0xFF) for i in range(n))
    struct.pack_into("<I", z, 0x24, sk.ZIMAGE_MAGIC)
    struct.pack_into("<II", z, 0x28, 0, n)
    return bytes(z) + dtb


DTB = struct.pack(">II", sk.FDT_MAGIC, 0x40) + bytes(0x38)


def main(argv):
    stage = argv[0]
    real = argv[argv.index("--real-zimg") + 1] if "--real-zimg" in argv else None
    tmp = tempfile.mkdtemp(prefix="ocbm-crosscheck-")
    fails = []

    def check(name, ok):
        print("  %-70s %s" % (name, "ok" if ok else "FAIL"))
        if not ok:
            fails.append(name)

    def w(name, data):
        p = os.path.join(tmp, name)
        with open(p, "wb") as f:
            f.write(data)
        return p

    def run_both(mtd0, mtd1, z, ui, split=False):
        a, b = os.path.join(tmp, "a.bin"), os.path.join(tmp, "b.bin")
        for p in (a, b):
            if os.path.exists(p):
                os.remove(p)
        zp = w("z.zimg", z)
        r1 = subprocess.run([sys.executable, "-I", SK_PATH, "--mtd0", mtd0, "--mtd1", mtd1, "--zimage", zp,
                             "--unit-info", ui, "--out", a], capture_output=True, text=True)
        args = [stage, "plan", "--mtd0", mtd0, "--mtd1", mtd1, "--unit-info", ui, "--out", b]
        if split:
            zi = sk.zimage_info(z)
            args += ["--zimage", w("z.only", z[:zi["zimage_len"]]), "--dtb", w("z.dtb", z[zi["zimage_len"]:])]
        else:
            args += ["--zimage", zp]
        r2 = subprocess.run(args, capture_output=True, text=True)
        da = open(a, "rb").read() if r1.returncode == 0 and os.path.exists(a) else None
        db = open(b, "rb").read() if r2.returncode == 0 and os.path.exists(b) else None
        return r1.returncode, r2.returncode, da, db

    try:
        key = sk.UpgKey(*FUSES)
        ui = w("unit_info.txt", ("dev:    size   erasesize  name\n" + "".join("0x%08x\n" % x for x in FUSES)).encode())
        ui_other = w("unit_info_other.txt", "".join("0x%08x\n" % x for x in (FUSES[0], FUSES[1], FUSES[2], 2)).encode())
        cur = bytes((i * 31 + i // 4093) & 0xFF for i in range(sk.KERNEL_PART))
        cases = [(0x302FD8, zimage(0x2F0001, DTB), False, "kernel_len 0x302fd8, 3.0 MB image"),
                 (0x303080, zimage(0x200123, DTB), False, "kernel_len 0x303080 (2025.02.25.1521 layout)"),
                 (0x302FD8, zimage(0x30001, DTB), False, "image just over the head"),
                 (0x302FD8, zimage(0x2F0001, DTB), True, "zImage + --dtb split form")]
        if real:
            cases.append((0x302FD8, open(real, "rb").read(), False, "real image " + os.path.basename(real)))
            cases.append((0x302FD8, open(real, "rb").read(), True, "real image split " + os.path.basename(real)))
        for kl, z, split, name in cases:
            uboot = bytearray(b"\x5a" * 0x40000)
            uboot[sk.UPDATE_BLOCK:sk.UPDATE_BLOCK + sk.ERASE] = update_block(vendor_env(kl), key)
            uboot[sk.ENV_BLOCK:sk.ENV_BLOCK + sk.ERASE] = b"\x33" * sk.ERASE
            m0, m1 = w("mtd0.bin", bytes(uboot)), w("mtd1.bin", cur)
            r1, r2, da, db = run_both(m0, m1, z, ui, split)
            check("identical plan: %s" % name, r1 == 0 and r2 == 0 and da is not None and da == db)
            # fixed point: re-plan from the planned partition
            if da is not None:
                m1b = w("mtd1b.bin", da)
                r1, r2, da2, db2 = run_both(m0, m1b, z, ui, split)
                check("identical fixed point: %s" % name, r1 == 0 and r2 == 0 and da2 == da and db2 == da)
        uboot = bytearray(b"\x5a" * 0x40000)
        uboot[sk.UPDATE_BLOCK:sk.UPDATE_BLOCK + sk.ERASE] = update_block(vendor_env(0x302FD8), key)
        m0, m1 = w("mtd0.bin", bytes(uboot)), w("mtd1.bin", cur)
        for name, z, u in (("another unit's key", zimage(0x2F0001, DTB), ui_other),
                           ("no appended DTB", zimage(0x2F0001, b""), ui),
                           ("truncated DTB", zimage(0x2F0001, DTB[:0x20]), ui),
                           ("image over kernel_len", zimage(0x302FD8, DTB), ui),
                           ("not a zImage", bytes(0x100000), ui)):
            r1, r2, _, _ = run_both(m0, m1, z, u)
            check("both refuse: %s" % name, r1 != 0 and r2 != 0)
        bad = bytearray(uboot)
        n = struct.unpack_from("<I", bad, sk.UPDATE_BLOCK + sk.ERASE - 4)[0]
        bad[sk.UPDATE_BLOCK + sk.ERASE - n + 40] ^= 1   # inside the gzip stream, not its zero padding
        r1, r2, _, _ = run_both(w("mtd0bad.bin", bytes(bad)), m1, zimage(0x2F0001, DTB), ui)
        check("both refuse: damaged update block", r1 != 0 and r2 != 0)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("crosscheck: %s" % ("PASS" if not fails else "FAIL (%d): %s" % (len(fails), ", ".join(fails))))
    return 0 if not fails else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
