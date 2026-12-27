"""Turn an ophub h88k box image into an rk3588-minipc-v11 box image.

The rk3588-minipc-v11 firmware reuses the ophub h88k box flow (flippy 6.18
kernel, GPT layout), but needs its own DTB and U-Boot:

    ImageBuilder (armsr-armv8 generic rootfs)
      -> ophub/amlogic-s9xxx-openwrt packaging
         (board h88k -> flippy 6.18 kernel, btrfs rootfs)
      -> GPT layout:
           raw  : idbloader @0x8000 + U-Boot FIT @0x800000
           p0   : ext4 boot partition @16MiB (boot.scr / armbianEnv.txt /
                  Image / uInitrd / dtb/rockchip/...)
           p1   : btrfs rootfs

Only two things are board specific and get replaced here:

  1. DTB     - install the mainline 6.18 compatible rk3588-minipc-v11 DTB
               (rk3588-minipc-v11-immortalwrt-618.dtb, with
               rkweb,iwrt-dtb-rev = "20261227-mainline618-3") in the ext4 boot
               partition as /dtb/rockchip/rk3588-minipc-v11.dtb and point
               armbianEnv.txt's fdtfile= at it.  It is already mainline 6.18
               style, so it is used as-is -- do NOT run fix_dtb.py on it
               (fix_dtb.py is only for converting the old vendor DTB for the
               ImageBuilder 6.6/6.12 flow).
  2. U-Boot  - replace the base board's idbloader / U-Boot FIT in the raw
               boot area with the board's rkweb U-Boot (minipc-v11-idbloader.img
               and minipc-v11-uboot.img).  The rkweb U-Boot also embeds the
               6.18/6.6/fnos DTBs and does its own DTB swap when it sees the
               h88k / rock-5b DTB.

The GPT, kernel, modules and rootfs stay untouched.  Runs on Linux: the ext4
boot partition is loop-mounted (via sudo when not root) so armbianEnv.txt can
be rewritten even though the new fdtfile= value is longer than the base
board's one.  Requires e2fsprogs (e2fsck).
"""

import argparse
import gzip
import hashlib
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

SECTOR = 512
IDB_OFFSET = 0x8000
UBOOT_OFFSET = 0x800000
BOOTLOADER_AREA_END = 0x1000000  # first GPT partition starts at 16 MiB

NEW_DTB_NAME = "rk3588-minipc-v11.dtb"
NEW_DTB_DIR = "/dtb/rockchip"
NEW_FDTFILE = "fdtfile=rockchip/" + NEW_DTB_NAME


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


def run_priv(args, **kw):
    """Run a command as root (GitHub runners have passwordless sudo)."""
    if not hasattr(os, "geteuid"):
        die("this script must run on Linux (requires loop mount + sudo)")
    if os.geteuid() == 0:
        return run(args, **kw)
    return run(["sudo", "-n"] + args, **kw)


def rewrite_fdtfile(text):
    """Set fdtfile= in armbianEnv.txt to the minipc DTB.

    Returns (new_text, old_line_or_None, number_of_replaced_lines).
    """
    pat = re.compile(r"(?m)^fdtfile=([^\r\n]*)")
    m = pat.search(text)
    if not m:
        return text, None, 0
    new_text, n = pat.subn(NEW_FDTFILE, text)
    return new_text, m.group(0), n


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--image-gz", required=True, help="input ophub box .img.gz (replaced in place unless --out)")
    ap.add_argument("--dtb", required=True, help="rk3588-minipc-v11-immortalwrt-618.dtb (mainline 6.18 DTB, used as-is)")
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

        # 4) + 5) mount the boot partition and patch armbianEnv.txt / DTB
        mnt = os.path.join(work, "bootmnt")
        os.makedirs(mnt, exist_ok=True)
        r = run_priv(["mount", "-o", "loop", boot_img, mnt])
        if r.returncode != 0:
            die("loop mount of boot partition failed: %s"
                % ((r.stdout or "") + (r.stderr or "")).strip())
        try:
            env_path = os.path.join(mnt, "armbianEnv.txt")
            if not os.path.isfile(env_path):
                die("armbianEnv.txt not found in boot partition")
            with open(env_path, "r", encoding="utf-8", errors="replace", newline="") as f:
                env_text = f.read()
            new_text, old_line, n = rewrite_fdtfile(env_text)
            if n == 0:
                die("no fdtfile= line found in armbianEnv.txt")
            log("[4/7] armbianEnv.txt: %s -> %s" % (old_line, NEW_FDTFILE))
            if new_text != env_text:
                env_tmp = os.path.join(work, "armbianEnv.txt")
                with open(env_tmp, "w", encoding="utf-8", newline="") as f:
                    f.write(new_text)
                r = run_priv(["cp", "--", env_tmp, env_path])
                if r.returncode != 0:
                    die("failed to write armbianEnv.txt: %s"
                        % ((r.stdout or "") + (r.stderr or "")).strip())

            dtb_dir = os.path.join(mnt, NEW_DTB_DIR.lstrip("/"))
            if not os.path.isdir(dtb_dir):
                die("unexpected boot layout: %s not found" % NEW_DTB_DIR)
            target = os.path.join(dtb_dir, NEW_DTB_NAME)
            log("[5/7] install %s/%s" % (NEW_DTB_DIR, NEW_DTB_NAME))
            r = run_priv(["cp", "-f", "--", dtb_path, target])
            if r.returncode != 0:
                die("failed to write DTB: %s" % ((r.stdout or "") + (r.stderr or "")).strip())
            run_priv(["sync"])

            # read back from the mounted partition and verify
            if sha256_file(target) != dtb_sha:
                die("DTB verification failed after write")
            with open(env_path, "r", encoding="utf-8", errors="replace", newline="") as f:
                after = f.read()
            if NEW_FDTFILE not in after:
                die("armbianEnv.txt verification failed after write")
            log("      verified %s sha256 %s" % (target, dtb_sha[:16]))
        finally:
            run_priv(["sync"])
            r = run_priv(["umount", mnt])
            if r.returncode != 0:
                log("WARNING: umount failed: %s" % ((r.stdout or "") + (r.stderr or "")).strip())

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
