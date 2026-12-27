#!/usr/bin/env python3
"""Turn an ophub h88k box image into an rk3588-minipc-v11 box image.

The rk3588-minipc-v11 firmware uses exactly the same build flow as h88k:

    ImageBuilder (armsr-armv8 generic rootfs)
      -> ophub/amlogic-s9xxx-openwrt packaging (flippy 6.18 kernel, btrfs rootfs)
      -> GPT layout:
           raw  : idbloader @0x8000 + U-Boot FIT @0x800000
           p0   : ext4 boot partition @16MiB  (boot.scr / armbianEnv.txt / Image /
                  uInitrd / dtb/rockchip/...)
           p1   : btrfs rootfs @400MiB

Only two things are board specific and get replaced here:

  1. DTB     - add the converted rk3588-minipc-v11 DTB to the ext4 boot
               partition as /dtb/rockchip/rk3588-minipc-v11.dtb and point
               armbianEnv.txt's fdtfile at it.
  2. U-Boot  - replace the h88k idbloader / U-Boot FIT in the raw boot area
               with the board's rkweb U-Boot (minipc-v11-idbloader.img and
               minipc-v11-uboot.img).

The GPT, kernel, modules and rootfs stay untouched.  Requires e2fsprogs
(`debugfs`, `e2fsck`) on the build host.
"""

import argparse
import gzip
import hashlib
import mmap
import os
import shutil
import struct
import subprocess
import sys
import tempfile

SECTOR = 512
IDB_OFFSET = 0x8000
UBOOT_OFFSET = 0x800000
BOOTLOADER_AREA_END = 0x1000000  # first GPT partition starts at 16 MiB

OLD_DTB_PATH = "/dtb/rockchip/rk3588-hlink-h88k.dtb"
NEW_DTB_PATH = "/dtb/rockchip/rk3588-minipc-v11.dtb"
OLD_FDTFILE = b"fdtfile=rockchip/rk3588-hlink-h88k.dtb"
NEW_FDTFILE = b"fdtfile=rockchip/rk3588-minipc-v11.dtb"


def log(msg):
    print("[box-patch] %s" % msg, flush=True)


def die(msg):
    print("[box-patch] ERROR: %s" % msg, file=sys.stderr, flush=True)
    sys.exit(1)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_gpt(path):
    with open(path, "rb") as f:
        mbr = f.read(SECTOR)
        if len(mbr) < SECTOR or mbr[510:512] != b"\x55\xaa":
            die("no MBR signature in %s" % path)
        f.seek(SECTOR)
        hdr = f.read(SECTOR)
        if hdr[:8] != b"EFI PART":
            die("no GPT header at LBA 1 (expecting the ophub box GPT layout)")
        ent_lba, nent, esz = struct.unpack("<QII", hdr[72:88])
        if ent_lba == 0 or nent == 0 or esz < 128 or esz > 4096:
            die("unexpected GPT entry layout: lba=%d nent=%d esz=%d" % (ent_lba, nent, esz))
        f.seek(ent_lba * SECTOR)
        raw = f.read(nent * esz)
    parts = []
    for i in range(nent):
        e = raw[i * esz:(i + 1) * esz]
        if len(e) < esz:
            break
        if e[:16] == b"\0" * 16:
            continue
        first, last = struct.unpack("<QQ", e[32:48])
        if last < first:
            continue
        name = e[56:128].decode("utf-16-le", "replace").rstrip("\0")
        parts.append({"index": i, "first": first, "last": last, "name": name})
    if not parts:
        die("GPT partition table is empty")
    parts.sort(key=lambda p: p["first"])
    return {"ent_lba": ent_lba, "nent": nent, "esz": esz, "parts": parts}


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--image-gz", required=True, help="input ophub h88k .img.gz (replaced in place unless --out)")
    ap.add_argument("--dtb", required=True, help="converted rk3588-minipc-v11 DTB (output of fix_dtb.py)")
    ap.add_argument("--idbloader", required=True, help="minipc-v11-idbloader.img")
    ap.add_argument("--uboot", required=True, help="minipc-v11-uboot.img (rkweb U-Boot FIT)")
    ap.add_argument("--out", default=None, help="write patched .img.gz here (default: overwrite --image-gz)")
    args = ap.parse_args()

    image_gz = os.path.abspath(args.image_gz)
    out_path = os.path.abspath(args.out) if args.out else image_gz
    dtb_path = os.path.abspath(args.dtb)
    for p in (image_gz, dtb_path, args.idbloader, args.uboot):
        if not os.path.isfile(p):
            die("file not found: %s" % p)

    debugfs = shutil.which("debugfs")
    if not debugfs:
        die("debugfs not found (install e2fsprogs)")
    e2fsck = shutil.which("e2fsck")

    with open(args.idbloader, "rb") as f:
        idb = f.read()
    with open(args.uboot, "rb") as f:
        uboot = f.read()
    dtb_sha = sha256_file(dtb_path)
    if IDB_OFFSET + len(idb) > UBOOT_OFFSET:
        die("idbloader (%d bytes) overlaps U-Boot area" % len(idb))
    if UBOOT_OFFSET + len(uboot) > BOOTLOADER_AREA_END:
        die("U-Boot (%d bytes) overlaps first GPT partition" % len(uboot))
    log("dtb=%s (%d bytes, sha256 %s)" % (dtb_path, os.path.getsize(dtb_path), dtb_sha[:16]))
    log("idbloader=%d bytes @%#x, uboot=%d bytes @%#x" % (len(idb), IDB_OFFSET, len(uboot), UBOOT_OFFSET))

    work = tempfile.mkdtemp(prefix=".minipc-box-patch-", dir=os.path.dirname(out_path) or ".")
    try:
        img = os.path.join(work, "image.img")

        # 1) decompress
        log("[1/7] decompress %s" % os.path.basename(image_gz))
        with gzip.open(image_gz, "rb") as fi, open(img, "wb") as fo:
            shutil.copyfileobj(fi, fo, 8 << 20)
        log("      image size %d bytes" % os.path.getsize(img))

        # 2) parse GPT and locate boot ext4 + rootfs btrfs partitions
        gpt = parse_gpt(img)
        boot = rootfs = None
        with open(img, "rb") as f:
            for p in gpt["parts"]:
                off = p["first"] * SECTOR
                f.seek(off + 1024 + 56)
                if f.read(2) == b"\x53\xef" and boot is None:
                    boot = p
                f.seek(off + 0x10040)
                if f.read(8) == b"_BHRfS_M":
                    rootfs = p
        if boot is None:
            die("no ext4 partition found in GPT")
        if boot["first"] * SECTOR < BOOTLOADER_AREA_END:
            die("boot partition starts at %#x, overlapping the 16MiB bootloader area"
                % (boot["first"] * SECTOR))
        if gpt["ent_lba"] * SECTOR + gpt["nent"] * gpt["esz"] > IDB_OFFSET:
            die("primary GPT entries overlap the idbloader offset")
        msg = "[2/7] GPT: boot(ext4) p%d LBA %d..%d" % (
            boot["index"] + 1, boot["first"], boot["last"])
        if rootfs:
            msg += ", rootfs(btrfs) p%d LBA %d..%d" % (rootfs["index"] + 1, rootfs["first"], rootfs["last"])
        else:
            msg += ", WARNING: no btrfs rootfs partition found"
        log(msg)

        # 3) extract boot partition
        boot_img = os.path.join(work, "boot.ext4")
        boot_off = boot["first"] * SECTOR
        boot_len = (boot["last"] - boot["first"] + 1) * SECTOR
        with open(img, "rb") as fi, open(boot_img, "wb") as fo:
            fi.seek(boot_off)
            left = boot_len
            while left > 0:
                chunk = fi.read(min(8 << 20, left))
                if not chunk:
                    die("unexpected EOF while extracting boot partition")
                fo.write(chunk)
                left -= len(chunk)
        log("[3/7] extracted boot partition (%d bytes)" % boot_len)

        # 4) point armbianEnv.txt fdtfile at the rk3588-minipc-v11 DTB
        with open(boot_img, "r+b") as fb:
            mm = mmap.mmap(fb.fileno(), 0)
            try:
                idx = mm.find(OLD_FDTFILE)
                if idx < 0:
                    if mm.find(NEW_FDTFILE) >= 0:
                        log("[4/7] armbianEnv.txt already uses %s" % NEW_FDTFILE.decode())
                    else:
                        die("fdtfile= line for h88k not found in armbianEnv.txt")
                else:
                    if mm.find(OLD_FDTFILE, idx + 1) >= 0:
                        die("multiple h88k fdtfile= lines found in armbianEnv.txt")
                    mm[idx:idx + len(OLD_FDTFILE)] = NEW_FDTFILE
                    mm.flush()
                    log("[4/7] armbianEnv.txt: fdtfile=%s" % NEW_FDTFILE[len(b"fdtfile="):].decode())
            finally:
                mm.close()

        # 5) add the DTB file through debugfs (handles ext4 metadata_csum/htree)
        log("[5/7] debugfs: replace %s" % NEW_DTB_PATH)

        def dbg(cmd):
            r = run([debugfs, "-w", "-R", cmd, boot_img])
            out = (r.stdout or "") + (r.stderr or "")
            return r.returncode, out.strip()

        rc, out = dbg("rm %s" % NEW_DTB_PATH)
        log("      rm: %s" % (out.splitlines()[0] if out else "(ok)"))
        rc, out = dbg("write %s %s" % (dtb_path, NEW_DTB_PATH))
        low = out.lower()
        if rc != 0 or "file not found" in low or "no space" in low or "error" in low:
            die("debugfs write failed (rc=%d):\n%s" % (rc, out))
        log("      write: %s" % (out.splitlines()[-1] if out else "(ok)"))
        check = os.path.join(work, "dtb-check.bin")
        rc, out = dbg("dump %s %s" % (NEW_DTB_PATH, check))
        if rc != 0 or not os.path.isfile(check) or sha256_file(check) != dtb_sha:
            die("DTB verification failed after debugfs write: %s" % out)
        log("      verified %s sha256 %s" % (NEW_DTB_PATH, dtb_sha[:16]))

        # 6) sanity-check the patched ext4 and write it back
        log("[6/7] e2fsck -fn boot.ext4")
        if e2fsck:
            r = run([e2fsck, "-fn", boot_img])
            tail = ((r.stdout or "") + (r.stderr or "")).strip().splitlines()
            for line in tail[-4:]:
                log("      " + line)
            if r.returncode != 0:
                die("e2fsck reported errors (rc=%d)" % r.returncode)
        else:
            log("      e2fsck not found, skipped")
        with open(img, "r+b") as fi, open(boot_img, "rb") as fb:
            fi.seek(boot_off)
            shutil.copyfileobj(fb, fi, 8 << 20)

        # 7) replace idbloader + U-Boot (keep MBR/GPT area < 0x8000 untouched)
        log("[7/7] write idbloader @%#x and rkweb U-Boot @%#x" % (IDB_OFFSET, UBOOT_OFFSET))
        with open(img, "r+b") as f:
            f.seek(IDB_OFFSET)
            f.write(b"\x00" * (BOOTLOADER_AREA_END - IDB_OFFSET))
            f.seek(IDB_OFFSET)
            f.write(idb)
            f.seek(UBOOT_OFFSET)
            f.write(uboot)
            f.flush()

        # 8) recompress
        out_tmp = os.path.join(work, "out.img.gz")
        with open(img, "rb") as fi, open(out_tmp, "wb") as fo:
            with gzip.GzipFile(filename="", mode="wb", fileobj=fo, compresslevel=6, mtime=0) as gz:
                shutil.copyfileobj(fi, gz, 8 << 20)
        if out_path != image_gz and os.path.exists(out_path):
            os.remove(out_path)
        os.replace(out_tmp, out_path)
        log("done: %s (%d bytes, sha256 %s)"
            % (out_path, os.path.getsize(out_path), sha256_file(out_path)))
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
