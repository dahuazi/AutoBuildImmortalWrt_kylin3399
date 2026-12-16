#!/usr/bin/env python3
"""Reorder root DT nodes so the switch CPU-port GMAC probes before the WAN GMAC.

Linux stmmac allocates netdev names ("eth%d") in probe order; the DT aliases
ethernet0/ethernet1 only select the MDIO bus id, not the interface name.
Platform devices are probed in DT structure order, so placing
ethernet@fe2a0000 (RTL8367S CPU port, fixed-link, no external PHY dependency)
before ethernet@fe010000 (RTL8211F WAN) makes the mapping deterministic:

    eth0 = ethernet@fe2a0000  (DSA conduit, lan1..lan4 are labelled by DSA)
    eth1 = ethernet@fe010000  (RTL8211F WAN)

This script only shuffles the two root-child node blocks inside the FDT
structure block; every property, phandle, the strings block and the
mem-reserve block stay byte-for-byte identical.
"""

import struct
import sys

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9

FIRST = "ethernet@fe2a0000"   # must become eth0 -> probe first
SECOND = "ethernet@fe010000"  # must become eth1 -> probe after


def parse_structure(blob, off_struct, size_struct):
    """Return (prefix_end_rel, suffix_start_rel, [(name, start, end), ...])."""
    pos = off_struct
    end = off_struct + size_struct
    rel = lambda p: p - off_struct
    depth = 0
    children = []
    cur = None

    while pos < end:
        tok = struct.unpack(">I", blob[pos:pos + 4])[0]
        tok_start = pos
        pos += 4
        if tok == FDT_BEGIN_NODE:
            nul = blob.index(b"\0", pos)
            name = blob[pos:nul].decode("ascii", "replace")
            pos = (nul + 4) & ~3
            depth += 1
            if depth == 2:
                cur = [name, rel(tok_start), None]
        elif tok == FDT_END_NODE:
            if depth == 2 and cur is not None:
                cur[2] = rel(pos)
                children.append(tuple(cur))
                cur = None
            depth -= 1
            if depth == 0:
                suffix_start = rel(tok_start)
                return children, suffix_start
        elif tok == FDT_PROP:
            length, _nameoff = struct.unpack(">II", blob[pos:pos + 8])
            pos = (pos + 8 + length + 3) & ~3
        elif tok == FDT_NOP:
            continue
        elif tok == FDT_END:
            break
        else:
            raise ValueError("unexpected FDT token %d at 0x%x" % (tok, tok_start))

    raise ValueError("malformed FDT structure block (root END_NODE not found)")


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: reorder_eth_dtb.py <in.dtb> <out.dtb>")
    src, dst = sys.argv[1:3]
    blob = bytearray(open(src, "rb").read())
    (magic, totalsize, off_struct, off_strings, off_rsvmap,
     version, last_comp, boot_cpuid, size_strings, size_struct) = \
        struct.unpack(">10I", blob[:40])
    if magic != FDT_MAGIC:
        sys.exit("ERROR: not a valid DTB: %s" % src)
    if totalsize != len(blob):
        sys.exit("ERROR: totalsize mismatch (%d != %d)" % (totalsize, len(blob)))

    children, suffix_start = parse_structure(blob, off_struct, size_struct)
    names = [c[0] for c in children]
    if FIRST not in names or SECOND not in names:
        sys.exit("ERROR: expected nodes not found; root children: %s" % ", ".join(names[:12]))
    if names.index(FIRST) < names.index(SECOND):
        print("already ordered: %s before %s" % (FIRST, SECOND))
        open(dst, "wb").write(blob)
        return

    first_block = children[names.index(FIRST)]
    rest = [c for c in children if c[0] != FIRST]
    second_idx = [c[0] for c in rest].index(SECOND)
    ordered = rest[:second_idx] + [first_block] + rest[second_idx:]

    # sanity: all blocks packed consecutively right after the root properties
    prefix_end = children[0][1]
    for a, b in zip(children, children[1:]):
        if a[2] != b[1]:
            sys.exit("ERROR: unexpected gap between root children")
    if children[-1][2] != suffix_start:
        sys.exit("ERROR: unexpected bytes before root END_NODE")

    s = off_struct
    suffix = bytes(blob[s + suffix_start:s + size_struct])
    struct_new = bytearray(blob[s + 0:s + prefix_end])
    for c in ordered:
        struct_new += blob[s + c[1]:s + c[2]]
    struct_new += suffix
    if len(struct_new) != size_struct:
        sys.exit("ERROR: structure block size changed (%d != %d)"
                 % (len(struct_new), size_struct))
    out = bytearray(blob[:s]) + struct_new + blob[s + size_struct:]
    if len(out) != len(blob):
        sys.exit("ERROR: output size changed (%d != %d)" % (len(out), len(blob)))

    # header / strings / memreserve untouched; structure block same length
    assert out[off_struct + size_struct:off_struct + size_struct + size_strings] == \
        blob[off_strings:off_strings + size_strings]
    open(dst, "wb").write(out)
    print("reordered root children: %s moved before %s (size %d bytes)"
          % (FIRST, SECOND, len(out)))
    print("new root child order: %s" % ", ".join(c[0] for c in ordered[:8]) + ", ...")


if __name__ == "__main__":
    main()
