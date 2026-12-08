#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Synthetic builder inputs for test/host_test.sh (no real kernel, rootfs or OCBM binaries):
  OUT/rootfs.img          'hsqs' superblock stand-in, bytes_used set, 4 KiB multiple
  OUT/overlay.img         OCBM-OVERLAY 1 header + gzip'd ustar with every ocbm-set entry + boot glue + MANIFEST
  OUT/overlay-partial.img the same without one ocbm-set binary (must be refused, Rule #1)
  OUT/rootfs-big.img      a squashfs stand-in larger than OVERLAY_OFFSET (must be refused)
  OUT/zimg/ccpa-baseline-<radio>.zimg   one shared synthetic zImage + a per-radio DTB
  OUT/zimg-mixed/...      the same but one radio with a different zImage (must be refused)

  python3 -I make_synthetic.py OUT
"""
import hashlib
import io
import os
import struct
import sys
import tarfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".."))
RADIOS = ("none", "iw416", "rtl8822cs", "rtl8822bs")


def squashfs(size, used):
    b = bytearray(size)
    b[:4] = b"hsqs"
    struct.pack_into("<Q", b, 40, used)
    return bytes(b)


def overlay(drop=None):
    files = {"bin/ocbmd-launch": b"#!/bin/sh\n", "etc/rc.ocbm": b"#!/bin/sh\n", "etc/BUNDLE": b"synthetic\n"}
    with open(os.path.join(REPO, "baseline", "common", "shared", "ocbm-set")) as f:
        for line in f:
            p = line.split()
            if len(p) >= 2 and p[0] in ("bin", "script"):
                files["%s/%s" % (p[0], p[1])] = ("synthetic %s\n" % p[1]).encode() * 50
    if drop:
        del files[drop]
    files["etc/MANIFEST"] = "".join("%s  %s\n" % (hashlib.sha256(v).hexdigest(), k) for k, v in sorted(files.items())).encode()
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w:gz", format=tarfile.USTAR_FORMAT) as t:
        for k, v in sorted(files.items()):
            ti = tarfile.TarInfo("./" + k)
            ti.size = len(v)
            ti.mode = 0o755
            t.addfile(ti, io.BytesIO(v))
    payload = raw.getvalue()
    hdr = ("OCBM-OVERLAY 1\npayload_bytes=%d\npayload_sha256=%s\nversion=synthetic test overlay\n"
           % (len(payload), hashlib.sha256(payload).hexdigest())).encode()
    return hdr + b"\0" * (4096 - len(hdr)) + payload


def zimage(n, seed):
    z = bytearray(((i * 7 + i // 251 + seed) & 0xFF) for i in range(n))
    struct.pack_into("<I", z, 0x24, 0x016F2818)
    struct.pack_into("<II", z, 0x28, 0, n)
    return bytes(z)


def dtb(tag):
    body = tag.encode() + b"\0"
    total = 0x28 + len(body)
    return struct.pack(">II", 0xD00DFEED, total) + bytes(0x20) + body


def main(out):
    os.makedirs(os.path.join(out, "zimg"), exist_ok=True)
    os.makedirs(os.path.join(out, "zimg-mixed"), exist_ok=True)
    w = lambda p, b: open(os.path.join(out, p), "wb").write(b)
    w("rootfs.img", squashfs(0x10000, 0x0F123))
    w("rootfs-big.img", squashfs(0x801000, 0x801000))
    w("overlay.img", overlay())
    w("overlay-partial.img", overlay(drop="bin/carplayd"))
    z = zimage(0x200000, 0)
    for r in RADIOS:
        w("zimg/ccpa-baseline-%s.zimg" % r, z + dtb("radio-" + r))
        w("zimg-mixed/ccpa-baseline-%s.zimg" % r, (zimage(0x200000, 1) if r == "iw416" else z) + dtb("radio-" + r))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
