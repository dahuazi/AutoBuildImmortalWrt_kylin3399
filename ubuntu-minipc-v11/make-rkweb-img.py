#!/usr/bin/env python3
"""Assemble the rkweb eMMC image for rk3588-minipc-v11.

Disk layout (512-byte sectors):
  LBA 0                    protective MBR
  LBA 1                    primary GPT header
  LBA 2 .. 33              GPT entries (128 x 128 bytes)
  0x8000  (LBA 64)         idbloader x5, stride 0x80000 (512 KiB)
  0x800000 (LBA 16384)     rkweb U-Boot FIT (4 MiB, two 2 MiB copies)
  LBA 65536 (32 MiB)       partition 1 "ubuntu-root" (ext4), attrs=LegacyBIOSBootable
  TOTAL-33 .. TOTAL-2      backup GPT entries
  TOTAL-1                  backup GPT header

The ext4 filesystem is expected to be already minimized (resize2fs -M) and is
placed exactly at the start of partition 1; the partition is sized to the
filesystem, and the first boot service `firstboot-grow` relocates the backup
GPT and grows partition + filesystem to fill the eMMC.
"""
import argparse
import os
import struct
import sys
import uuid
import zlib

SECTOR = 512
START_LBA = 65536                      # 32 MiB
IDB_OFF = 0x8000
IDB_COPIES = 5
IDB_STRIDE = 0x80000
UBOOT_OFF = 0x800000
UBOOT_LEN = 4 * 1024 * 1024
LINUX_DATA_GUID = uuid.UUID('0fc63daf-8483-4772-8e79-3d69d8477de4')


def read_ext4_geometry(path):
    with open(path, 'rb') as f:
        f.seek(1024)
        sb = f.read(1024)
    magic = struct.unpack('<H', sb[56:58])[0]
    if magic != 0xEF53:
        sys.exit('ERROR: %s has no ext4 superblock (magic=%#x)' % (path, magic))
    blocks = struct.unpack('<I', sb[4:8])[0]
    log_bs = struct.unpack('<I', sb[24:28])[0]
    bs = 1024 << log_bs
    return blocks, bs


def make_entry(type_le, start, end, name, attrs):
    e = bytearray(128)
    e[0:16] = type_le
    e[16:32] = uuid.uuid4().bytes_le
    e[32:40] = struct.pack('<Q', start)
    e[40:48] = struct.pack('<Q', end)
    e[48:56] = struct.pack('<Q', attrs)
    n = name.encode('utf-16le')
    e[56:56 + len(n)] = n
    return bytes(e)


def make_header(my_lba, alt_lba, ent_lba, total_lba, disk_guid, entries, ents_crc):
    h = bytearray(92)
    h[0:8] = b'EFI PART'
    struct.pack_into('<I', h, 8, 0x00010000)   # revision 1.0
    struct.pack_into('<I', h, 12, 92)          # header size
    struct.pack_into('<Q', h, 24, my_lba)
    struct.pack_into('<Q', h, 32, alt_lba)
    struct.pack_into('<Q', h, 40, 34)          # first usable LBA
    struct.pack_into('<Q', h, 48, total_lba - 34)  # last usable LBA
    h[56:72] = disk_guid
    struct.pack_into('<Q', h, 72, ent_lba)
    struct.pack_into('<I', h, 80, 128)         # number of entries
    struct.pack_into('<I', h, 84, 128)         # entry size
    struct.pack_into('<I', h, 88, ents_crc)
    struct.pack_into('<I', h, 16, zlib.crc32(bytes(h)) & 0xFFFFFFFF)
    return bytes(h) + b'\0' * (SECTOR - 92)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--ext4', required=True)
    ap.add_argument('--idbloader', required=True)
    ap.add_argument('--uboot', required=True)
    ap.add_argument('--out', required=True)
    ap.add_argument('--name', default='ubuntu-root')
    args = ap.parse_args()

    fs_blocks, fs_bs = read_ext4_geometry(args.ext4)
    fs_bytes = fs_blocks * fs_bs
    if fs_bytes % SECTOR:
        sys.exit('ERROR: ext4 size is not sector aligned')
    p_sectors = fs_bytes // SECTOR
    total_lba = START_LBA + p_sectors + 33
    total_bytes = total_lba * SECTOR
    if total_bytes % (1024 * 1024):
        pass  # not required to be MiB aligned

    idb = open(args.idbloader, 'rb').read()
    uboot = open(args.uboot, 'rb').read()
    if len(idb) != 389120 or idb[:4] != b'RKNS':
        sys.exit('ERROR: %s is not the rk3588-minipc-v11 idbloader (RKNS)' % args.idbloader)
    if len(uboot) != UBOOT_LEN or uboot[:4] != b'\xd0\x0d\xfe\xed':
        sys.exit('ERROR: %s is not the rkweb U-Boot FIT (4 MiB)' % args.uboot)
    if b'rk3588-minipc-v11' not in uboot[:0x1000]:
        sys.exit('ERROR: U-Boot FIT is not configured for rk3588-minipc-v11')

    print('ext4: %d blocks x %d = %d bytes (%d sectors)' % (fs_blocks, fs_bs, fs_bytes, p_sectors))
    print('image: start=%d sectors, partition=%d sectors, total=%d sectors = %d bytes'
          % (START_LBA, p_sectors, total_lba, total_bytes))

    with open(args.out, 'wb') as out:
        out.truncate(total_bytes)
        # 16 MiB bootloader header: idbloader x5 + rkweb U-Boot FIT (4 MiB)
        for n in range(IDB_COPIES):
            out.seek(IDB_OFF + n * IDB_STRIDE)
            out.write(idb)
        out.seek(UBOOT_OFF)
        out.write(uboot)
        # ensure 16..32 MiB is zero (file is sparse anyway)
        # copy ext4 image to LBA 65536 (skip all-zero 4 MiB chunks to stay sparse)
        chunk = 4 * 1024 * 1024
        zero = bytes(chunk)
        with open(args.ext4, 'rb') as src:
            out.seek(START_LBA * SECTOR)
            remaining = fs_bytes
            while remaining > 0:
                want = min(chunk, remaining)
                buf = src.read(want)
                if len(buf) != want:
                    sys.exit('ERROR: short read from ext4 image')
                if buf == zero[:want]:
                    out.seek(want, os.SEEK_CUR)
                else:
                    out.write(buf)
                remaining -= want
        # GPT
        root_ent = make_entry(LINUX_DATA_GUID.bytes_le,
                              START_LBA, total_lba - 34, args.name, 4)
        entries = root_ent + b'\0' * (128 * 128 - 128)
        ents_crc = zlib.crc32(entries) & 0xFFFFFFFF
        disk_guid = uuid.uuid4().bytes_le

        mbr = bytearray(512)
        mbr[447:450] = b'\x00\x02\x00'
        mbr[450] = 0xEE
        mbr[451:454] = b'\xff\xff\xff'
        struct.pack_into('<I', mbr, 454, 1)
        struct.pack_into('<I', mbr, 458, min(total_lba - 1, 0xFFFFFFFF))
        mbr[510:512] = b'\x55\xaa'

        out.seek(0); out.write(mbr)
        out.seek(512); out.write(make_header(1, total_lba - 1, 2, total_lba,
                                              disk_guid, entries, ents_crc))
        out.seek(1024); out.write(entries)
        out.seek((total_lba - 33) * SECTOR); out.write(entries)
        out.seek((total_lba - 1) * SECTOR); out.write(
            make_header(total_lba - 1, 1, total_lba - 33, total_lba,
                        disk_guid, entries, ents_crc))
        out.flush()

    sz = os.path.getsize(args.out)
    if sz != total_bytes:
        sys.exit('ERROR: output size mismatch (%d != %d)' % (sz, total_bytes))
    print('wrote %s (%d bytes)' % (args.out, sz))


if __name__ == '__main__':
    main()
