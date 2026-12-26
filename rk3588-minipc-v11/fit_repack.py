#!/usr/bin/env python3
"""Replace the board FDT inside an OpenWrt Rockchip FIT kernel (kernel.img).

The ImageBuilder builds the boot/kernel partition as:
    kernel.img = FIT { kernel-1 (lzma kernel) + fdt-1 (board dtb) }
For rk3588-minipc-v11 we keep the original kernel payload and swap fdt-1 for
the fixed rk3588-minipc-v11 DTB, then rebuild the FIT with mkimage (u-boot-tools).
"""

import os
import shutil
import struct
import subprocess
import sys

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9


def parse_fdt(blob):
    """Return {node_path: {prop_name: raw_value_bytes}} for an FDT blob."""
    if len(blob) < 40:
        raise ValueError("FDT blob too small")
    (magic, totalsize, off_struct, off_strings, _off_memrsv,
     _version, _last_comp, _boot_cpuid, size_strings, size_struct) = \
        struct.unpack(">10I", blob[:40])
    if magic != FDT_MAGIC:
        raise ValueError("not an FDT blob (magic=0x%08x)" % magic)
    if totalsize > len(blob):
        raise ValueError("truncated FDT blob (%d > %d)" % (totalsize, len(blob)))

    strings = blob[off_strings:off_strings + size_strings]
    pos = off_struct
    end = off_struct + size_struct
    path = []
    nodes = {}
    current = None

    while pos < end:
        (token,) = struct.unpack(">I", blob[pos:pos + 4])
        pos += 4
        if token == FDT_BEGIN_NODE:
            nul = blob.index(b"\0", pos)
            name = blob[pos:nul].decode("utf-8", "replace")
            pos = (nul + 4) & ~3
            path.append(name)
            current = {}
            nodes["/".join(path) or "/"] = current
        elif token == FDT_END_NODE:
            if not path:
                raise ValueError("unbalanced FDT_END_NODE")
            path.pop()
        elif token == FDT_PROP:
            length, nameoff = struct.unpack(">II", blob[pos:pos + 8])
            pos += 8
            value = blob[pos:pos + length]
            pos = (pos + length + 3) & ~3
            nul = strings.index(b"\0", nameoff)
            prop_name = strings[nameoff:nul].decode()
            if current is None:
                raise ValueError("property outside of a node")
            current[prop_name] = value
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            break
        else:
            raise ValueError("unexpected FDT token %d at offset %d" % (token, pos - 4))

    return nodes


def prop_str(node, name, default=""):
    return node.get(name, default.encode()).rstrip(b"\0").decode("utf-8", "replace")


def prop_addr(node, name):
    raw = node.get(name)
    if raw is None:
        return None
    if len(raw) == 4:
        return struct.unpack(">I", raw)[0]
    if len(raw) == 8:
        return struct.unpack(">Q", raw)[0]
    raise ValueError("unsupported %s property length %d" % (name, len(raw)))


def its_escape(text):
    return text.replace("\\", "\\\\").replace('"', '\\"')


def find_image_node(nodes, image_type):
    for path, props in nodes.items():
        parts = path.split("/")
        if len(parts) == 3 and parts[0] == "" and parts[1] == "images" \
                and prop_str(props, "type") == image_type:
            return parts[2], props
    raise ValueError("no FIT image node with type=%s" % image_type)


def main():
    if len(sys.argv) < 4:
        sys.exit("usage: fit_repack.py <old kernel.img> <new board.dtb> <out kernel.img> [workdir]")
    old_fit, dtb_path, out_fit = sys.argv[1:4]
    workdir = sys.argv[4] if len(sys.argv) > 4 else os.path.join(os.path.dirname(os.path.abspath(out_fit)), "fit-work")

    with open(old_fit, "rb") as fh:
        old_blob = fh.read()
    with open(dtb_path, "rb") as fh:
        dtb_blob = fh.read()
    if dtb_blob[:4] != struct.pack(">I", FDT_MAGIC):
        raise SystemExit("invalid board DTB: %s" % dtb_path)

    nodes = parse_fdt(old_blob)
    configurations = nodes.get("/configurations", {})
    default_cfg = prop_str(configurations, "default", "config-1")
    cfg_path = "/configurations/" + default_cfg
    if cfg_path not in nodes:
        raise SystemExit("FIT default configuration %s not found" % default_cfg)
    cfg = nodes[cfg_path]

    kernel_ref = prop_str(cfg, "kernel")
    fdt_ref = prop_str(cfg, "fdt")
    if not kernel_ref or not fdt_ref:
        raise SystemExit("FIT configuration is missing kernel/fdt reference")

    kernel_path = "/images/" + kernel_ref
    if kernel_path not in nodes:
        raise SystemExit("FIT kernel node %s not found" % kernel_path)
    kernel = nodes[kernel_path]
    kernel_data = kernel.get("data")
    if not kernel_data:
        raise SystemExit("FIT kernel node has no data (external data FIT is not supported)")
    if prop_str(kernel, "type") != "kernel":
        raise SystemExit("FIT node %s is not a kernel" % kernel_ref)

    # sanity check the fdt node we are replacing
    _fdt_name, _fdt_props = find_image_node(nodes, "flat_dt")

    compression = prop_str(kernel, "compression", "none")
    arch = prop_str(kernel, "arch", "arm64")
    os_name = prop_str(kernel, "os", "linux")
    description = prop_str(kernel, "description", "ARM64 OpenWrt Linux kernel")
    load = prop_addr(kernel, "load")
    entry = prop_addr(kernel, "entry")

    if os.path.isdir(workdir):
        shutil.rmtree(workdir)
    os.makedirs(workdir)
    old_dir = os.getcwd()
    try:
        os.chdir(workdir)
        with open("kernel.raw", "wb") as fh:
            fh.write(kernel_data)
        with open("board.dtb", "wb") as fh:
            fh.write(dtb_blob)

        lines = [
            "/dts-v1/;",
            "",
            "/ {",
            '\tdescription = "ARM64 OpenWrt FIT (Flattened Image Tree)";',
            "\t#address-cells = <1>;",
            "",
            "\timages {",
            "\t\t%s {" % kernel_ref,
            '\t\t\tdescription = "%s";' % its_escape(description),
            '\t\t\tdata = /incbin/("kernel.raw");',
            '\t\t\ttype = "kernel";',
            '\t\t\tarch = "%s";' % its_escape(arch),
            '\t\t\tos = "%s";' % its_escape(os_name),
            '\t\t\tcompression = "%s";' % its_escape(compression),
        ]
        if load is not None:
            lines.append("\t\t\tload = <0x%08x>;" % load)
        if entry is not None:
            lines.append("\t\t\tentry = <0x%08x>;" % entry)
        lines += [
            '\t\t\thash-1 { algo = "crc32"; };',
            '\t\t\thash-2 { algo = "sha1"; };',
            "\t\t};",
            "\t\t%s {" % fdt_ref,
            '\t\t\tdescription = "ARM64 OpenWrt rk3588-minipc-v11 device tree blob";',
            '\t\t\tdata = /incbin/("board.dtb");',
            '\t\t\ttype = "flat_dt";',
            '\t\t\tarch = "arm64";',
            '\t\t\tcompression = "none";',
            '\t\t\thash-1 { algo = "crc32"; };',
            '\t\t\thash-2 { algo = "sha1"; };',
            "\t\t};",
            "\t};",
            "",
            "\tconfigurations {",
            '\t\tdefault = "%s";' % default_cfg,
            "\t\t%s {" % default_cfg,
            '\t\t\tdescription = "OpenWrt rk3588-minipc-v11";',
            '\t\t\tkernel = "%s";' % kernel_ref,
            '\t\t\tfdt = "%s";' % fdt_ref,
            "\t\t};",
            "\t};",
            "};",
            "",
        ]
        with open("minipc-v11.its", "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines))

        out_name = "kernel-new.img"
        subprocess.run(["mkimage", "-f", "minipc-v11.its", out_name], check=True)
        shutil.copyfile(out_name, out_fit)
    finally:
        os.chdir(old_dir)

    # verify the rebuilt FIT
    with open(out_fit, "rb") as fh:
        new_blob = fh.read()
    new_nodes = parse_fdt(new_blob)
    new_kernel = new_nodes.get(kernel_path, {})
    new_fdt = new_nodes.get("/images/" + fdt_ref, {})
    if new_kernel.get("data") != kernel_data:
        raise SystemExit("verification failed: kernel payload changed")
    if new_fdt.get("data") != dtb_blob:
        raise SystemExit("verification failed: DTB payload mismatch")

    print("FIT repacked: kernel %s (%d bytes, %s, load=0x%08x), dtb %s (%d bytes), fit=%d bytes"
          % (kernel_ref, len(kernel_data), compression, load or 0, fdt_ref, len(dtb_blob), len(new_blob)))


if __name__ == "__main__":
    main()
