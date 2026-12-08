#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Host-side checks and composition for tools/ocbm_upgrade_img.sh (boards/ccpa-imx6ul/upgrade/README.md).
Run with python3 -I. Constants come from baseline/arm-imx6ul/board.env (parsed, not sourced).

  upgrade_checks.py compose   ROOTFS OVERLAY OUT              rootfs squashfs + overlay at OVERLAY_OFFSET
  upgrade_checks.py composite IMG [SHA256FILE]                the checks flash-rootfs and ocbm-overlay make
  upgrade_checks.py overlay   OVERLAY                         header/payload/complete-set checks
  upgrade_checks.py zimg-split OUTDIR RADIO=FILE...           one zImage + per-radio DTBs + kernel.sha256
"""
import hashlib
import io
import os
import re
import struct
import sys
import tarfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".."))
BOARD_ENV = os.path.join(REPO, "baseline", "arm-imx6ul", "board.env")
OCBM_SET = os.path.join(REPO, "baseline", "common", "shared", "ocbm-set")
RADIOS = ("none", "iw416", "rtl8822cs", "rtl8822bs")
HDR = 4096
ZIMAGE_MAGIC = 0x016F2818
FDT_MAGIC = 0xD00DFEED
HEAD = 0x30000


class CheckError(Exception):
    pass


def board_env():
    vals = {}
    with open(BOARD_ENV) as f:
        for line in f:
            m = re.match(r"^([A-Z_]+)=([0-9]+)\b", line)
            if m:
                vals[m.group(1)] = int(m.group(2))
    for k in ("OVERLAY_OFFSET", "OVERLAY_SIZE", "ROOTFS_PART_SIZE", "KERNEL_MAX"):
        if k not in vals:
            raise CheckError("%s: no numeric %s" % (BOARD_ENV, k))
    if vals["OVERLAY_OFFSET"] + vals["OVERLAY_SIZE"] != vals["ROOTFS_PART_SIZE"]:
        raise CheckError("board.env: OVERLAY_OFFSET + OVERLAY_SIZE != ROOTFS_PART_SIZE")
    return vals


def sha(b):
    return hashlib.sha256(b).hexdigest()


def check_squashfs(b, limit):
    """flash-rootfs: hsqs magic, whole 4 KiB blocks; ocbm-overlay: bytes_used ends at or before the region."""
    if b[:4] != b"hsqs":
        raise CheckError("rootfs does not start with the squashfs magic hsqs")
    if len(b) % 4096:
        raise CheckError("rootfs is %d B, not a whole number of 4 KiB blocks" % len(b))
    if len(b) < 48:
        raise CheckError("rootfs is too short for a squashfs superblock")
    used = struct.unpack_from("<Q", b, 40)[0]
    if used == 0 or used > limit or used > len(b):
        raise CheckError("squashfs bytes_used %d is 0, past the image (%d B) or past OVERLAY_OFFSET %d" % (used, len(b), limit))
    if len(b) > limit:
        raise CheckError("rootfs image is %d B, more than OVERLAY_OFFSET %d" % (len(b), limit))
    return used


def overlay_header(b):
    """ocbm-overlay hdr_parse + check_image (baseline/common/rootfs/usr/sbin/ocbm-overlay)."""
    lines = b[:HDR].split(b"\n")
    if lines[0] != b"OCBM-OVERLAY 1":
        raise CheckError("overlay: no 'OCBM-OVERLAY 1' header")
    h = {}
    for ln in lines[1:4]:
        k, _, v = ln.decode("latin-1").partition("=")
        h[k] = v
    if not re.fullmatch(r"[0-9]+", h.get("payload_bytes", "")) or not re.fullmatch(r"[0-9a-f]{64}", h.get("payload_sha256", "")):
        raise CheckError("overlay: header lacks payload_bytes / payload_sha256")
    return int(h["payload_bytes"]), h["payload_sha256"], h.get("version", "")


def check_overlay(b, env, complete=True):
    n, want, ver = overlay_header(b)
    if not (1 <= n <= env["OVERLAY_SIZE"] - HDR):
        raise CheckError("overlay: payload_bytes %d out of range" % n)
    if len(b) != HDR + n:
        raise CheckError("overlay: %d B, the header says %d B" % (len(b), HDR + n))
    if len(b) > env["OVERLAY_SIZE"]:
        raise CheckError("overlay: %d B does not fit the region (%d B)" % (len(b), env["OVERLAY_SIZE"]))
    payload = b[HDR:]
    if sha(payload) != want:
        raise CheckError("overlay: payload sha256 %s, the header says %s" % (sha(payload), want))
    if complete:
        check_complete_set(payload)
    return ver


def check_complete_set(payload):
    """Rule #1: every line of ocbm-set, the boot glue, a MANIFEST that matches; no bench signer."""
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as t:
        files = {}
        for m in t.getmembers():
            name = m.name[2:] if m.name.startswith("./") else m.name
            if m.isfile():
                files[name] = t.extractfile(m).read()
    need = ["bin/ocbmd-launch", "etc/rc.ocbm", "etc/MANIFEST"]
    with open(OCBM_SET) as f:
        for line in f:
            p = line.split()
            if len(p) >= 2 and p[0] in ("bin", "script"):
                need.append("%s/%s" % (p[0], p[1]))
    missing = [x for x in need if x not in files]
    if missing:
        raise CheckError("overlay is not the complete OCBM set (Rule #1): missing %s" % ", ".join(missing))
    if any(os.path.basename(x).startswith("authv3") for x in files):
        raise CheckError("overlay carries an AuthV3 bench signer (private key material): never distributable")
    man = {}
    for line in files["etc/MANIFEST"].decode().splitlines():
        h, _, nm = line.partition("  ")
        man[nm.strip()] = h.strip()
    for nm, data in files.items():
        if nm == "etc/MANIFEST":
            continue
        if man.get(nm) != sha(data):
            raise CheckError("overlay: %s does not match etc/MANIFEST" % nm)
    if set(man) - set(files):
        raise CheckError("overlay: etc/MANIFEST lists files that are missing: %s" % sorted(set(man) - set(files)))


def compose(rootfs, overlay, env):
    used = check_squashfs(rootfs, env["OVERLAY_OFFSET"])
    check_overlay(overlay, env)
    img = bytearray(rootfs) + b"\xff" * (env["OVERLAY_OFFSET"] - len(rootfs)) + overlay
    img += b"\xff" * (-len(img) % 4096)
    if len(img) > env["ROOTFS_PART_SIZE"]:
        raise CheckError("composed image is %d B, the rootfs partition %d B" % (len(img), env["ROOTFS_PART_SIZE"]))
    return bytes(img), used


def check_composite(img, env, want_sha=None):
    """flash-rootfs (size <= partition, %4096, hsqs, sha256) + ocbm-overlay load at rootfs+OVERLAY_OFFSET."""
    if not (0 < len(img) <= env["ROOTFS_PART_SIZE"]):
        raise CheckError("image is %d B, the partition %d B" % (len(img), env["ROOTFS_PART_SIZE"]))
    if len(img) % 4096:
        raise CheckError("image is %d B, not a whole number of 4 KiB blocks" % len(img))
    if img[:4] != b"hsqs":
        raise CheckError("image does not start with the squashfs magic hsqs")
    if want_sha is not None and sha(img) != want_sha:
        raise CheckError("image sha256 %s, expected %s" % (sha(img), want_sha))
    used = struct.unpack_from("<Q", img, 40)[0]
    if used > env["OVERLAY_OFFSET"]:
        raise CheckError("squashfs bytes_used %d reaches into the overlay region" % used)
    region = img[env["OVERLAY_OFFSET"]:]
    n, want, ver = overlay_header(region)
    payload = region[HDR:HDR + n]
    if len(payload) != n or sha(payload) != want:
        raise CheckError("overlay at +%#x: payload does not match its header" % env["OVERLAY_OFFSET"])
    if any(x != 0xFF for x in region[HDR + n:]):
        raise CheckError("bytes after the overlay are not 0xFF padding")
    check_complete_set(payload)
    return used, n, ver


def zimage_split(z):
    if len(z) <= HEAD or struct.unpack_from("<I", z, 0x24)[0] != ZIMAGE_MAGIC:
        raise CheckError("not an ARM zImage")
    s, e = struct.unpack_from("<II", z, 0x28)
    zl = e - s
    if not (0 < zl < len(z) - 8) or struct.unpack_from(">I", z, zl)[0] != FDT_MAGIC:
        raise CheckError("no appended DTB right after the zImage")
    ts = struct.unpack_from(">I", z, zl + 4)[0]
    if ts < 0x28 or zl + ts != len(z):
        raise CheckError("appended DTB is not complete or not at the end (totalsize %d, %d B present)" % (ts, len(z) - zl))
    return z[:zl], z[zl:]


def main(argv):
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    env = board_env()
    cmd = argv[0]
    try:
        if cmd == "compose" and len(argv) == 4:
            img, used = compose(open(argv[1], "rb").read(), open(argv[2], "rb").read(), env)
            with open(argv[3] + ".tmp", "wb") as f:
                f.write(img)
            os.replace(argv[3] + ".tmp", argv[3])
            print("composed %s: %d B (squashfs bytes_used %d, overlay at %#x), sha256 %s" % (argv[3], len(img), used, env["OVERLAY_OFFSET"], sha(img)))
        elif cmd == "composite" and len(argv) in (2, 3):
            img = open(argv[1], "rb").read()
            want = open(argv[2]).read().split()[0] if len(argv) == 3 else None
            used, n, ver = check_composite(img, env, want)
            print("composite OK: %d B, hsqs, %%4096, sha256 %s%s; squashfs %d B; overlay '%s' (%d B payload) at +%#x valid, complete set"
                  % (len(img), sha(img), " (= .sha256)" if want else "", used, ver, n, env["OVERLAY_OFFSET"]))
        elif cmd == "overlay" and len(argv) == 2:
            ver = check_overlay(open(argv[1], "rb").read(), env)
            print("overlay OK: '%s', complete set" % ver)
        elif cmd == "zimg-split" and len(argv) >= 3:
            out = argv[1]
            got = {}
            for a in argv[2:]:
                r, _, p = a.partition("=")
                if r not in RADIOS or not p or r in got:
                    raise CheckError("bad or repeated RADIO=FILE: %s" % a)
                got[r] = open(p, "rb").read()
            if set(got) != set(RADIOS):
                raise CheckError("need all radios: %s" % " ".join(RADIOS))
            zimg = None
            os.makedirs(os.path.join(out, "dtb"), exist_ok=True)
            lines = []
            for r in RADIOS:
                zi, dtb = zimage_split(got[r])
                if len(got[r]) > env["KERNEL_MAX"]:
                    raise CheckError("%s image is %d B, over KERNEL_MAX %d" % (r, len(got[r]), env["KERNEL_MAX"]))
                if zimg is None:
                    zimg = zi
                elif zi != zimg:
                    raise CheckError("the radio images do not share one zImage (%s differs)" % r)
                with open(os.path.join(out, "dtb", r + ".dtb"), "wb") as f:
                    f.write(dtb)
                lines.append("%s  %s\n" % (sha(got[r]), r))
            with open(os.path.join(out, "zImage"), "wb") as f:
                f.write(zimg)
            with open(os.path.join(out, "kernel.sha256"), "w") as f:
                f.writelines(lines)
            print("zImage %d B (sha256 %s) shared by %s; DTBs split" % (len(zimg), sha(zimg), " ".join(RADIOS)))
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except (CheckError, OSError, tarfile.TarError, struct.error) as e:
        print("upgrade_checks: %s" % e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
