#!/usr/bin/env python3
"""Convert the vendor rk3588-minipc-v11 DTB into a mainline-compatible DTB.

The vendor BSP device tree (rk3588-minipc-v11.dts, first compatible
"rockchip,rk3588-evb1-lp4-v10") cannot be used unchanged with the mainline /
ImmortalWrt RK3588 kernel. This script rewrites only what the mainline kernel
actually requires:

  1. CRU clock/reset IDs. The vendor CRU driver numbers its clocks/resets
     differently from the mainline rk3588-cru driver, so every clock/reset
     specifier pointing at the CRU node is translated by symbol name using
     rk3588_cru_map.py (SCMI clock/reset IDs are firmware ABI and untouched).
  2. GRF property names that use underscores in the vendor DTB
     (rockchip,php_grf -> rockchip,php-grf, ...).
  3. RK806 regulator child node names: vendor uses DCDC_REG1/PLDO_REG1/...,
     mainline rk808-regulator expects dcdc-reg1/pldo-reg1/...
  4. PCIe controller nodes: mainline pcie-dw-rockchip matches on
     "rockchip,rk3568-pcie" and expects reg = dbi+apb+config, standard
     "ranges" and reset-names pwr/pipe.
  5. AP6275P WiFi power enable (WL_REG_ON = GPIO3_B1, vendor wlan-platdata
     WIFI,poweren_gpio) is driven high at boot with a GPIO hog, because
     mainline has no wlan-platdata driver.
  6. the debug UART (serial@feb50000, ttyS2) is enabled and given the
     reg-io-width/reg-shift properties required by 8250_dw; the vendor DTB
     keeps it disabled and uses the non-mainline fiq-debugger console.

The output is re-serialised with 64 KiB of FDT free space, so U-Boot can fix
up /memory and /chosen (the vendor DTB has neither a /memory node nor a
usable bootargs) without relocating the blob.
"""

import os
import re
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from rk3588_cru_map import CLK_MAP, RST_MAP  # noqa: E402

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9

PAD_SIZE = 64 * 1024

PROP_RENAMES = {
    "rockchip,php_grf": "rockchip,php-grf",
    "rockchip,pmu_grf": "rockchip,pmu-grf",
    "rockchip,sys_grf": "rockchip,sys-grf",
    "rockchip,vo1_grf": "rockchip,vo1-grf",
}

REGULATOR_NODE_RE = re.compile(r"^(DCDC|PLDO|NLDO)_REG(\d+)$")

WIFI_POWER_GPIO = (3, 9)  # GPIO3_B1, WIFI,poweren_gpio in the vendor DTB


class Node:
    __slots__ = ("name", "props", "children", "parent")

    def __init__(self, name, props=None, children=None, parent=None):
        self.name = name
        self.props = props if props is not None else []  # list of [name, bytes]
        self.children = children if children is not None else []
        self.parent = parent

    def get(self, name):
        for k, v in self.props:
            if k == name:
                return v
        return None

    def set(self, name, value):
        for item in self.props:
            if item[0] == name:
                item[1] = value
                return
        self.props.append([name, value])

    def delete(self, name):
        self.props = [p for p in self.props if p[0] != name]

    def rename_prop(self, old, new):
        for item in self.props:
            if item[0] == old:
                item[0] = new
                return True
        return False

    def child(self, name):
        for c in self.children:
            if c.name == name:
                return c
        return None

    def path(self):
        parts = []
        n = self
        while n is not None and n.name:
            parts.append(n.name)
            n = n.parent
        return "/" + "/".join(reversed(parts))


def parse_fdt(blob):
    if len(blob) < 40:
        raise ValueError("FDT blob too small")
    (magic, totalsize, off_struct, off_strings, off_memrsv, version, last_comp,
     boot_cpuid, size_strings, size_struct) = struct.unpack(">10I", blob[:40])
    if magic != FDT_MAGIC:
        raise ValueError("not an FDT blob (magic=0x%08x)" % magic)
    if totalsize > len(blob):
        raise ValueError("truncated FDT blob (%d > %d)" % (totalsize, len(blob)))

    strings = blob[off_strings:off_strings + size_strings]
    if len(strings) < size_strings:
        raise ValueError("bad strings block")

    def prop_name(off):
        end = strings.index(b"\0", off)
        return strings[off:end].decode("utf-8")

    root = Node("")
    stack = [root]
    seen_root = False
    pos = off_struct
    end = off_struct + size_struct
    while pos < end:
        (token,) = struct.unpack(">I", blob[pos:pos + 4])
        pos += 4
        if token == FDT_BEGIN_NODE:
            nul = blob.index(b"\0", pos)
            name = blob[pos:nul].decode("utf-8", "replace")
            pos = (nul + 4) & ~3
            if not seen_root:
                # the first node in the struct block is the root node itself
                root.name = name
                seen_root = True
                continue
            node = Node(name, parent=stack[-1])
            stack[-1].children.append(node)
            stack.append(node)
        elif token == FDT_END_NODE:
            if len(stack) == 1:
                # END_NODE of the root node
                seen_root = False
                break
            stack.pop()
        elif token == FDT_PROP:
            length, nameoff = struct.unpack(">II", blob[pos:pos + 8])
            pos += 8
            value = blob[pos:pos + length]
            pos = (pos + length + 3) & ~3
            stack[-1].props.append([prop_name(nameoff), value])
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            break
        else:
            raise ValueError("unexpected FDT token %d at offset %d" % (token, pos - 4))
    if len(stack) != 1:
        raise ValueError("unterminated FDT node")
    return root, boot_cpuid


def serialize_fdt(root, boot_cpuid=0, pad=PAD_SIZE):
    strings = bytearray()
    string_offsets = {}

    def string_off(name):
        if name not in string_offsets:
            string_offsets[name] = len(strings)
            strings.extend(name.encode("utf-8") + b"\0")
        return string_offsets[name]

    out = bytearray()

    def emit_node(node):
        out.extend(struct.pack(">I", FDT_BEGIN_NODE))
        nm = node.name.encode("utf-8") + b"\0"
        out.extend(nm)
        while len(out) & 3:
            out.append(0)
        for name, value in node.props:
            out.extend(struct.pack(">III", FDT_PROP, len(value), string_off(name)))
            out.extend(value)
            while len(out) & 3:
                out.append(0)
        for c in node.children:
            emit_node(c)
        out.extend(struct.pack(">I", FDT_END_NODE))

    emit_node(root)
    out.extend(struct.pack(">I", FDT_END))

    off_memrsv = 40
    memrsv = b"\0" * 16
    off_struct = off_memrsv + len(memrsv)
    off_strings = off_struct + len(out)
    size_strings = len(strings)
    size_struct = len(out)
    totalsize = off_strings + size_strings + pad
    header = struct.pack(
        ">10I", FDT_MAGIC, totalsize, off_struct, off_strings, off_memrsv,
        17, 16, boot_cpuid, size_strings, size_struct)
    blob = header + memrsv + bytes(out) + bytes(strings) + b"\0" * pad
    assert len(blob) == totalsize
    return blob


def u32(raw):
    return struct.unpack(">I", raw)[0]


def prop_str(node, name, default=""):
    raw = node.get(name)
    if raw is None:
        return default
    return raw.rstrip(b"\0").decode("utf-8", "replace")


def iter_nodes(node):
    yield node
    for c in node.children:
        yield from iter_nodes(c)


def node_is_available(node):
    st = prop_str(node, "status", "okay").strip()
    return st not in ("disabled", "fail")


class Converter:
    def __init__(self, root):
        self.root = root
        self.nodes = list(iter_nodes(root))
        self.phandles = {}
        self.clock_providers = {}
        self.reset_providers = {}
        self.stats = {
            "clk_rewritten": 0,
            "rst_rewritten": 0,
            "props_renamed": 0,
            "regulators_renamed": 0,
            "pcie_fixed": 0,
            "wifi_hog_added": 0,
            "uart_enabled": 0,
            "unmapped_skipped": 0,
        }

    def build_provider_maps(self):
        for n in self.nodes:
            ph = n.get("phandle") or n.get("linux,phandle")
            if ph is None:
                continue
            ph = u32(ph)
            self.phandles[ph] = n
            if n.get("#clock-cells") is not None:
                self.clock_providers[ph] = u32(n.get("#clock-cells"))
            if n.get("#reset-cells") is not None:
                self.reset_providers[ph] = u32(n.get("#reset-cells"))
        # locate CRU node (mainline compatible: rockchip,rk3588-cru)
        cru = None
        for n in self.nodes:
            if "rockchip,rk3588-cru" in prop_str(n, "compatible"):
                cru = n
                break
        if cru is None:
            raise SystemExit("CRU node (rockchip,rk3588-cru) not found")
        self.cru_phandle = u32(cru.get("phandle"))
        if self.cru_phandle not in self.clock_providers:
            raise SystemExit("CRU node has no #clock-cells")
        self.cru_node = cru

    def rewrite_specifiers(self, node, prop_name, providers, id_map, kind):
        raw = node.get(prop_name)
        if raw is None:
            return
        if len(raw) % 4:
            raise SystemExit("%s/%s: length %d not multiple of 4" % (node.path(), prop_name, len(raw)))
        arr = list(struct.unpack(">%dI" % (len(raw) // 4), raw))
        changed = False
        i = 0
        while i < len(arr):
            ph = arr[i]
            if ph not in providers:
                raise SystemExit("%s/%s: unknown provider phandle 0x%x" % (node.path(), prop_name, ph))
            cells = providers[ph]
            args = arr[i + 1:i + 1 + cells]
            if len(args) != cells:
                raise SystemExit("%s/%s: truncated specifier" % (node.path(), prop_name))
            if ph == self.cru_phandle and cells == 1:
                vid = args[0]
                mid = id_map.get(vid)
                if mid is None:
                    # Only tolerated on disabled nodes (e.g. SRST_A_HDMIRX_BIU on
                    # the disabled hdmirx node, added to mainline only in 6.12).
                    if not node_is_available(node):
                        print("WARN: %s/%s: unmapped %s id 0x%x on disabled node, kept"
                              % (node.path(), prop_name, kind, vid))
                        self.stats["unmapped_skipped"] += 1
                    else:
                        raise SystemExit("%s/%s: unmapped %s id 0x%x"
                                         % (node.path(), prop_name, kind, vid))
                elif mid != vid:
                    args[0] = mid
                    arr[i + 1] = mid
                    changed = True
                    self.stats["clk_rewritten" if kind == "clock" else "rst_rewritten"] += 1
            i += 1 + cells
        if changed:
            node.set(prop_name, struct.pack(">%dI" % len(arr), *arr))

    def rewrite_clock_reset(self):
        for n in self.nodes:
            for prop in ("clocks", "assigned-clocks", "assigned-clock-parents"):
                self.rewrite_specifiers(n, prop, self.clock_providers, CLK_MAP, "clock")
            self.rewrite_specifiers(n, "resets", self.reset_providers, RST_MAP, "reset")

    def rename_props(self):
        for n in self.nodes:
            for old, new in PROP_RENAMES.items():
                if n.rename_prop(old, new):
                    self.stats["props_renamed"] += 1

    def rename_regulators(self):
        for n in self.nodes:
            if "rockchip,rk806" not in prop_str(n, "compatible"):
                continue
            # vendor-only PMIC pin function states (pinctrl_rk806); mainline
            # rk8xx-spi has no such binding and pinctrl core cannot resolve them
            for prop in ("pinctrl-names", "pinctrl-0", "pinctrl-1"):
                n.delete(prop)
            regs = n.child("regulators")
            if regs is None:
                print("WARN: rk806 node %s has no regulators child" % n.path())
                continue
            for c in regs.children:
                m = REGULATOR_NODE_RE.match(c.name)
                if not m:
                    continue
                new_name = "%s-reg%s" % (m.group(1).lower(), m.group(2))
                if new_name != c.name:
                    c.name = new_name
                    self.stats["regulators_renamed"] += 1

    def fix_pcie(self):
        for n in self.nodes:
            raw_compat = n.get("compatible") or b""
            compats = [c.decode("utf-8", "replace") for c in raw_compat.split(b"\0") if c]
            if "rockchip,rk3588-pcie" not in compats:
                continue
            base = n.name.split("@", 1)[1]
            node_addr = int(base, 16)

            reg_raw = n.get("reg")
            if reg_raw is None or len(reg_raw) % 16:
                raise SystemExit("%s: unexpected reg layout" % n.path())
            reg = list(struct.unpack(">%dI" % (len(reg_raw) // 4), reg_raw))
            entries = [reg[i:i + 4] for i in range(0, len(reg), 4)]  # addr(2) size(2)
            apb = None
            dbi = None
            for e in entries:
                addr = (e[0] << 32) | e[1]
                if addr == node_addr:
                    apb = e
                else:
                    dbi = e
            if apb is None or dbi is None:
                raise SystemExit("%s: cannot identify apb/dbi reg entries" % n.path())

            ranges_raw = n.get("ranges")
            if ranges_raw is None or len(ranges_raw) % 28:
                raise SystemExit("%s: unexpected ranges layout" % n.path())
            ranges = list(struct.unpack(">%dI" % (len(ranges_raw) // 4), ranges_raw))
            rentries = [ranges[i:i + 7] for i in range(0, len(ranges), 7)]

            cfg = None
            io_range = None
            mem_range = None
            pref_range = None
            for e in rentries:
                flags = e[0]
                if flags == 0x800:
                    cfg = [e[3], e[4], e[5], e[6]]
                elif flags == 0x81000000:
                    io_range = [0x01000000] + e[1:]
                elif flags == 0x82000000:
                    mem_range = [0x02000000] + e[1:]
                elif flags == 0xc3000000:
                    # mainline: PCI bus address 0x40000000 -> CPU address e[3]:e[4]
                    pref_range = [0x03000000, 0, 0x40000000, e[3], e[4], e[5], e[6]]
                else:
                    raise SystemExit("%s: unexpected ranges flags 0x%x" % (n.path(), flags))
            if cfg is None or io_range is None or mem_range is None:
                raise SystemExit("%s: missing config/io/mem ranges" % n.path())

            new_reg = dbi + apb + cfg
            new_ranges = io_range + mem_range + (pref_range or [])
            n.set("compatible", b"rockchip,rk3588-pcie\0rockchip,rk3568-pcie")
            n.set("reg", struct.pack(">%dI" % len(new_reg), *new_reg))
            n.set("reg-names", b"dbi\0apb\0config")
            n.set("ranges", struct.pack(">%dI" % len(new_ranges), *new_ranges))
            if n.get("reset-names") is not None:
                n.set("reset-names", b"pwr\0pipe")
            self.stats["pcie_fixed"] += 1

    def add_wifi_power_hog(self):
        bank, pin = WIFI_POWER_GPIO
        gpio_node = None
        for n in self.nodes:
            if "rockchip,gpio-bank" in prop_str(n, "compatible") and n.name == "gpio@fec40000":
                gpio_node = n
                break
        if gpio_node is None:
            raise SystemExit("GPIO3 bank node (gpio@fec40000) not found")
        if gpio_node.child("wifi-power-hog") is not None:
            return
        hog = Node("wifi-power-hog", parent=gpio_node)
        hog.set("gpio-hog", b"")
        hog.set("gpios", struct.pack(">II", pin, 0))  # active high
        hog.set("output-high", b"")
        hog.set("line-name", b"wifi-power")
        gpio_node.children.append(hog)
        self.stats["wifi_hog_added"] += 1
        print("WiFi power hog: gpio%d pin %d (GPIO3_B1) output-high" % (bank, pin))

    def enable_debug_uart(self):
        for n in self.nodes:
            if n.name != "serial@feb50000":
                continue
            n.set("status", b"okay")
            if n.get("reg-io-width") is None:
                n.set("reg-io-width", struct.pack(">I", 4))
            if n.get("reg-shift") is None:
                n.set("reg-shift", struct.pack(">I", 2))
            self.stats["uart_enabled"] += 1
            print("debug UART serial@feb50000 enabled (reg-io-width=4, reg-shift=2)")
            return
        raise SystemExit("debug UART node serial@feb50000 not found")

    def run(self):
        self.build_provider_maps()
        self.rewrite_clock_reset()
        self.rename_props()
        self.rename_regulators()
        self.fix_pcie()
        self.add_wifi_power_hog()
        self.enable_debug_uart()
        return self.stats


def verify_output(blob, orig_root):
    root, _ = parse_fdt(blob)
    nodes = list(iter_nodes(root))
    # no vendor CRU reset ids should be left on enabled nodes (spot check by
    # re-running the specifier scan against the output)
    cv = Converter(root)
    cv.build_provider_maps()
    before = dict(cv.stats)
    bad = []
    for n in nodes:
        for prop in ("clocks", "assigned-clocks", "assigned-clock-parents"):
            raw = n.get(prop)
            if raw is None or len(raw) % 4:
                continue
            arr = struct.unpack(">%dI" % (len(raw) // 4), raw)
            i = 0
            while i < len(arr):
                ph = arr[i]
                if ph not in cv.clock_providers:
                    raise SystemExit("verify: %s/%s unknown clock phandle 0x%x" % (n.path(), prop, ph))
                cells = cv.clock_providers[ph]
                args = arr[i + 1:i + 1 + cells]
                if ph == cv.cru_phandle and cells == 1:
                    if args[0] not in CLK_MAP.values():
                        bad.append((n.path(), prop, hex(args[0])))
                i += 1 + cells
        raw = n.get("resets")
        if raw is None or len(raw) % 4:
            continue
        arr = struct.unpack(">%dI" % (len(raw) // 4), raw)
        i = 0
        while i < len(arr):
            ph = arr[i]
            if ph not in cv.reset_providers:
                raise SystemExit("verify: %s/resets unknown reset phandle 0x%x" % (n.path(), ph))
            cells = cv.reset_providers[ph]
            args = arr[i + 1:i + 1 + cells]
            if ph == cv.cru_phandle and cells == 1:
                if args[0] not in RST_MAP.values() and node_is_available(n):
                    bad.append((n.path(), "resets", hex(args[0])))
            i += 1 + cells
    if bad:
        raise SystemExit("verify failed, unmapped mainline IDs remain: %r" % bad[:10])
    orig_nodes = list(iter_nodes(orig_root))
    # wifi hog adds exactly one node
    if len(nodes) != len(orig_nodes) + 1:
        raise SystemExit("verify failed: unexpected node count %d vs %d" % (len(nodes), len(orig_nodes)))
    return len(nodes)


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: fix_dtb.py <vendor rk3588-minipc-v11.dtb> <out.dtb>")
    src, dst = sys.argv[1:3]
    with open(src, "rb") as fh:
        blob = fh.read()
    root, boot_cpuid = parse_fdt(blob)
    conv = Converter(root)
    stats = conv.run()
    out = serialize_fdt(root, boot_cpuid=boot_cpuid, pad=PAD_SIZE)
    node_count = verify_output(out, parse_fdt(blob)[0])
    with open(dst, "wb") as fh:
        fh.write(out)
    print("fixed DTB written: %s (%d bytes, %d nodes)" % (dst, len(out), node_count))
    print("  clock IDs rewritten : %d" % stats["clk_rewritten"])
    print("  reset IDs rewritten : %d" % stats["rst_rewritten"])
    print("  properties renamed  : %d" % stats["props_renamed"])
    print("  regulators renamed  : %d" % stats["regulators_renamed"])
    print("  PCIe nodes fixed    : %d" % stats["pcie_fixed"])
    print("  WiFi hog added      : %d" % stats["wifi_hog_added"])
    print("  debug UART enabled  : %d" % stats["uart_enabled"])
    print("  unmapped kept (off) : %d" % stats["unmapped_skipped"])


if __name__ == "__main__":
    main()
