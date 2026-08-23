#!/usr/bin/env python3
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
"""Generate the CoralNPU SoC architecture diagram from the Chisel config.

The SoC topology is declared, not drawn: `CrossbarConfig.scala` enumerates every
host, every device (with its address ranges, data width and clock domain) and
the host->device connection matrix, and `SoCChiselConfig.scala` names the Chisel
module behind each port. This script reads those two files and emits a Mermaid
block diagram plus the memory map and connectivity matrix, so the picture is
derived from the same source the RTL is elaborated from and cannot drift.

Optionally annotates each block with measured resource usage, read from a Vivado
`report_utilization -hierarchical` report (see --util).

Usage:
    doc/arch/gen_soc_diagram.py -o doc/arch/coralnpu_soc_arch.md
    doc/arch/gen_soc_diagram.py --util hier_util.rpt -o doc/arch/...
"""

import argparse
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
XBAR_CFG = os.path.join(REPO, "hdl/chisel/src/soc/CrossbarConfig.scala")
SOC_CFG = os.path.join(REPO, "hdl/chisel/src/soc/SoCChiselConfig.scala")

# Not every crossbar port is backed by a Chisel module: some are wired out of
# the generated subsystem to hand-written RTL in `fpga/rtl/coralnpu_soc.sv`.
# Those cannot be resolved from the Scala, so name their instances here. A port
# may map to several instances (the ROM is a macro plus its TL-UL adapter).
RTL_INSTANCES = {
    "rom": ["i_rom", "i_rom_adapter"],
    "uart0": ["i_uart0"],
    "uart1": ["i_uart1"],
    "i2c_master": ["i_i2c_master"],
    "clk_table": ["i_clk_table"],
    "ispyocto_ctrl": ["u_isp"],
    "ispyocto_m1": ["u_isp"],
    "ispyocto_m2": ["u_isp"],
    # The DDR ports leave the SoC as AXI; on an FPGA target the memory
    # controller is external, so only the protocol bridge is on-die.
    "ddr_ctrl": ["ddr_ctrl_axi_conv"],
    "ddr_mem": ["ddr_mem_axi_conv"],
}


# --------------------------------------------------------------------------
# Scala config parsing
# --------------------------------------------------------------------------

def _int(tok):
    """Parse a Scala integer literal: 0x1000, 4096, or BigInt("80000000", 16)."""
    tok = tok.strip()
    m = re.match(r'BigInt\("([0-9a-fA-F]+)"\s*,\s*(\d+)\)', tok)
    if m:
        return int(m.group(1), int(m.group(2)))
    return int(tok, 0)


def _split_args(s):
    """Split a Scala argument list on top-level commas only."""
    args, depth, cur = [], 0, ""
    for ch in s:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            args.append(cur)
            cur = ""
        else:
            cur += ch
    if cur.strip():
        args.append(cur)
    return args


def parse_ranges(text):
    """Extract every AddressRange(base, size) pair from a fragment of Scala.

    Scans balanced parentheses rather than matching with a regex, because the
    arguments may themselves be calls containing commas, e.g.
    `AddressRange(BigInt("80000000", 16), BigInt("80000000", 16))`.
    """
    text = re.sub(r"//.*", "", text)
    out = []
    for m in re.finditer(r"AddressRange\(", text):
        i, depth = m.end(), 1
        while i < len(text) and depth:
            depth += (text[i] == "(") - (text[i] == ")")
            i += 1
        args = _split_args(text[m.end():i - 1])
        if len(args) != 2:
            continue
        try:
            out.append((_int(args[0]), _int(args[1])))
        except ValueError:
            continue
    return out


def parse_crossbar(path):
    src = open(path).read()

    # The CoralNPU core's own ranges are a named val, referenced by the device
    # entry rather than inlined. Take the default-configuration branch.
    core_ranges = []
    m = re.search(r"if \(itcmSize == defaultItcmSize.*?Seq\((.*?)\)\s*\n\s*\}", src, re.S)
    if m:
        core_ranges = parse_ranges(m.group(1))

    # Only the base host set. The extra `test_host_32` exists solely when the
    # test harness is elaborated and is not part of the shipped SoC.
    hosts_block = re.search(r"val baseHosts = Seq\((.*?)\n    \)", src, re.S)
    hosts_src = hosts_block.group(1) if hosts_block else src

    hosts = []
    for m in re.finditer(r'HostConfig\("(\w+)"(.*?)\)\s*(?:,|\n|$)', hosts_src):
        args = m.group(2)
        w = re.search(r"width\s*=\s*(\d+)", args)
        c = re.search(r'clockDomain\s*=\s*"(\w+)"', args)
        hosts.append({
            "name": m.group(1),
            "width": int(w.group(1)) if w else 32,
            "clock": c.group(1) if c else "main",
        })

    devices = []
    for line in src.splitlines():
        m = re.search(r'DeviceConfig\("(\w+)"\s*,\s*(.*)', line)
        if not m:
            continue
        name, rest = m.group(1), m.group(2)
        ranges = core_ranges if "coralnpu_ranges" in rest else parse_ranges(rest)
        w = re.search(r"width\s*=\s*(\d+)", rest)
        c = re.search(r'clockDomain\s*=\s*"(\w+)"', rest)
        devices.append({
            "name": name,
            "ranges": ranges,
            "width": int(w.group(1)) if w else 32,
            "clock": c.group(1) if c else "main",
        })

    # Host -> devices matrix. Only the base (non-test-harness) map is emitted.
    conns = {}
    block = re.search(r"val baseConnections = Map\((.*?)\n    \)", src, re.S)
    if block:
        for m in re.finditer(r'"(\w+)"\s*->\s*Seq\(([^)]*)\)', block.group(1)):
            conns[m.group(1)] = re.findall(r'"(\w+)"', m.group(2))

    return hosts, devices, conns


def parse_modules(path):
    """Resolve crossbar ports to the Chisel modules that drive them.

    A module declares which crossbar ports it attaches to via `hostConnections`
    and `deviceConnections`, so the mapping runs port -> (instance, class). The
    instance name is what the synthesised netlist is keyed on; note several
    ports can resolve to the same instance (the core owns both `coralnpu_core`
    and `coralnpu_device`).
    """
    src = open(path).read()
    ports = {}
    for m in re.finditer(r"ChiselModuleConfig\(", src):
        i, depth = m.end(), 1
        while i < len(src) and depth:
            depth += (src[i] == "(") - (src[i] == ")")
            i += 1
        body = src[m.end():i - 1]
        name = re.search(r'name\s*=\s*"(\w+)"', body)
        cls = re.search(r'moduleClass\s*=\s*"([\w.]+)"', body)
        if not name or not cls:
            continue
        for conn in re.finditer(
            r"(?:host|device)Connections\s*=\s*Map\(([^)]*)\)", body
        ):
            for p in re.finditer(r'->\s*"(\w+)"', conn.group(1)):
                ports[p.group(1)] = (name.group(1), cls.group(1))
    return ports


# --------------------------------------------------------------------------
# Vivado hierarchical utilization
# --------------------------------------------------------------------------

def parse_utilization(path):
    """Parse `report_utilization -hierarchical` into {instance_path: metrics}.

    Indentation in the Instance column encodes hierarchy at two spaces per
    level. Rows whose instance is parenthesised are a module's own logic
    (excluding children) and are skipped.
    """
    util, stack, by_name = {}, [], {}
    for line in open(path):
        if not line.startswith("|"):
            continue
        cells = line.split("|")
        if len(cells) < 11:
            continue
        raw = cells[1].rstrip()
        name = raw.strip()
        if not name or name == "Instance" or set(name) <= set("-+ "):
            continue
        depth = (len(raw) - len(raw.lstrip())) // 2
        if name.startswith("("):
            continue
        try:
            nums = [int(c.strip()) for c in cells[3:11]]
        except ValueError:
            continue
        stack[depth:] = [name]
        path_key = "/".join(stack)
        metrics = dict(
            zip(("luts", "logic_luts", "lutrams", "srls", "ffs",
                 "ramb36", "ramb18", "dsp"), nums)
        )
        util[path_key] = metrics
        # Index by leaf name, shallowest instance first. Instance names repeat
        # across the tree (every `u_reg`, every `uart_core`), so depth is the
        # tiebreak: the block a crossbar port names is the outermost one.
        by_name.setdefault(name, []).append((depth, path_key, metrics))
    for entries in by_name.values():
        entries.sort()
    util["__by_name__"] = by_name
    return util


METRIC_KEYS = ("luts", "logic_luts", "lutrams", "srls", "ffs",
               "ramb36", "ramb18", "dsp")


def lookup(util, port, ports):
    """Resolve a crossbar port to measured usage.

    Returns (metrics, instance_path) or (None, None). Tries the Chisel instance
    that owns the port, then hand-written RTL instances, then the port name
    itself.
    """
    if not util:
        return None, None
    by_name = util["__by_name__"]

    # Candidate groups, in preference order. Each group is a set of instances
    # whose usage sums to the port's cost. The Chisel instance is tried first,
    # but a module can be declared in Scala while its RTL lives outside the
    # generated subsystem (the ISP), so fall through rather than give up.
    groups = []
    if port in ports:
        groups.append([ports[port][0]])
    if port in RTL_INSTANCES:
        groups.append(RTL_INSTANCES[port])
    groups.append([port])

    hits = []
    for group in groups:
        hits = [by_name[n][0] for n in group if n in by_name]
        if hits:
            break
    if not hits:
        return None, None
    if len(hits) == 1:
        return hits[0][2], hits[0][1]
    total = {k: sum(h[2][k] for h in hits) for k in METRIC_KEYS}
    return total, " + ".join(h[1] for h in hits)


# --------------------------------------------------------------------------
# Rendering
# --------------------------------------------------------------------------

def fmt_size(n):
    for unit, div in (("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)):
        if n >= div and n % div == 0:
            return f"{n // div} {unit}"
    return f"{n} B"


def node_id(prefix, name):
    return f"{prefix}_{name}"


def render_mermaid(hosts, devices, ports, util):
    """Hosts on the left, crossbar in the middle, devices on the right."""
    out = ["```mermaid", "flowchart LR"]

    out.append("  subgraph HOSTS[Hosts / bus masters]")
    out.append("    direction TB")
    for h in hosts:
        label = h["name"]
        if h["name"] in ports:
            label += f"<br/><i>{ports[h['name']][0]}</i>"
        label += f"<br/>{h['width']}-bit"
        if h["clock"] != "main":
            label += f"<br/>@{h['clock']}"
        u, _ = lookup(util, h["name"], ports)
        if u:
            label += f"<br/>{u['luts']:,} LUT"
        out.append(f"    {node_id('H', h['name'])}[\"{label}\"]")
    out.append("  end")

    xlabel = "CoralNPUXbar<br/>TileLink crossbar"
    ux, _ = lookup(util, "xbar", ports)
    if ux:
        xlabel += f"<br/>{ux['luts']:,} LUT / {ux['ffs']:,} FF"
    out.append(f"  XBAR{{{{\"{xlabel}\"}}}}")

    # Devices grouped by clock domain so the CDC boundaries are visible.
    domains = []
    for d in devices:
        if d["clock"] not in domains:
            domains.append(d["clock"])
    for dom in domains:
        title = "Devices (main clock)" if dom == "main" else f"Devices @ {dom}"
        out.append(f"  subgraph DEV_{dom}[\"{title}\"]")
        out.append("    direction TB")
        for d in (x for x in devices if x["clock"] == dom):
            label = d["name"]
            if d["name"] in ports:
                label += f"<br/><i>{ports[d['name']][0]}</i>"
            for base, size in d["ranges"]:
                label += f"<br/>0x{base:08X} · {fmt_size(size)}"
            label += f"<br/>{d['width']}-bit"
            u, _ = lookup(util, d["name"], ports)
            if u:
                label += f"<br/>{u['luts']:,} LUT"
                if u["ramb36"]:
                    label += f" / {u['ramb36']} BRAM"
                if u["dsp"]:
                    label += f" / {u['dsp']} DSP"
            out.append(f"    {node_id('D', d['name'])}[\"{label}\"]")
        out.append("  end")

    for h in hosts:
        out.append(f"  {node_id('H', h['name'])} --> XBAR")
    for d in devices:
        out.append(f"  XBAR --> {node_id('D', d['name'])}")

    out.append("```")
    return "\n".join(out)


def render_memory_map(devices):
    rows = []
    for d in devices:
        for base, size in d["ranges"]:
            rows.append((base, size, d))
    rows.sort(key=lambda r: r[0])
    out = ["| Base | End | Size | Device | Width | Clock domain |",
           "| --- | --- | ---: | --- | ---: | --- |"]
    for base, size, d in rows:
        out.append(
            f"| `0x{base:08X}` | `0x{base + size - 1:08X}` | {fmt_size(size)} "
            f"| {d['name']} | {d['width']} | {d['clock']} |"
        )
    return "\n".join(out)


def render_matrix(hosts, devices, conns):
    names = [d["name"] for d in devices]
    out = ["| Host \\ Device | " + " | ".join(names) + " |",
           "| --- |" + " :-: |" * len(names)]
    for h in hosts:
        allowed = set(conns.get(h["name"], []))
        cells = ["●" if n in allowed else "" for n in names]
        out.append(f"| **{h['name']}** | " + " | ".join(cells) + " |")
    return "\n".join(out)


def render_util_table(hosts, devices, ports, util, total_luts):
    """One row per distinct hardware block, deduplicated by instance path.

    Ports sharing an instance (the core's host and device ports, the ISP's
    three) must be collapsed, or the totals would double-count.
    """
    if not util:
        return None
    seen, rows = {}, []
    for cfg in hosts + devices:
        name = cfg["name"]
        u, inst = lookup(util, name, ports)
        if not u:
            continue
        if inst in seen:
            if name not in seen[inst]:
                seen[inst].append(name)
            continue
        seen[inst] = [name]
        rows.append([inst, ports.get(name, ("", "—"))[1], u])
    ux, uxi = lookup(util, "xbar", ports)
    if ux:
        seen[uxi] = ["(all)"]
        rows.append([uxi, "soc.CoralNPUXbar", ux])
    rows.sort(key=lambda r: -r[2]["luts"])

    out = ["| Block | Ports | Module | Total LUT | Logic LUT | LUTRAM | FF | RAMB36 | DSP | % dev LUT |",
           "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"]
    for inst, cls, u in rows:
        leaf = " + ".join(p.split("/")[-1] for p in inst.split(" + "))
        pct = f"{100.0 * u['luts'] / total_luts:.1f} %" if total_luts else "—"
        cls = f"`{cls}`" if cls != "—" else "— *(RTL)*"
        out.append(
            f"| `{leaf}` | {', '.join(seen[inst])} | {cls} | {u['luts']:,} "
            f"| {u['logic_luts']:,} | {u['lutrams']:,} | {u['ffs']:,} "
            f"| {u['ramb36']} | {u['dsp']} | {pct} |"
        )

    acc = {k: sum(r[2][k] for r in rows) for k in METRIC_KEYS}
    top = util.get(next(k for k in util if "/" not in k and k != "__by_name__"))
    pct = f"{100.0 * top['luts'] / total_luts:.1f} %" if total_luts else "—"
    out.append(
        f"| **accounted for above** | | | **{acc['luts']:,}** | {acc['logic_luts']:,} "
        f"| {acc['lutrams']:,} | {acc['ffs']:,} | {acc['ramb36']} | {acc['dsp']} | |"
    )
    out.append(
        f"| **whole design** | | | **{top['luts']:,}** | {top['logic_luts']:,} "
        f"| {top['lutrams']:,} | {top['ffs']:,} | {top['ramb36']} | {top['dsp']} | {pct} |"
    )
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("-o", "--output", help="output Markdown file (default: stdout)")
    ap.add_argument("--util", help="Vivado report_utilization -hierarchical report")
    ap.add_argument("--util-label", default="", help="context for the utilization numbers")
    ap.add_argument("--device-luts", type=int, default=0,
                    help="LUTs on the target device, for the %% column")
    args = ap.parse_args()

    hosts, devices, conns = parse_crossbar(XBAR_CFG)
    ports = parse_modules(SOC_CFG)
    util = parse_utilization(args.util) if args.util else {}

    gen = os.path.relpath(os.path.abspath(__file__), REPO)
    doc = [
        "# CoralNPU SoC architecture",
        "",
        f"<!-- GENERATED by {gen} — do not edit by hand. -->",
        "",
        "Generated from the Chisel configuration, which is the single source of",
        "truth for the SoC topology:",
        "",
        "* `hdl/chisel/src/soc/CrossbarConfig.scala` — hosts, devices, address",
        "  ranges, data widths, clock domains, and the connection matrix.",
        "* `hdl/chisel/src/soc/SoCChiselConfig.scala` — the Chisel module behind",
        "  each crossbar port.",
        "",
        f"Regenerate with `{gen}`. Do not hand-edit: the point of this file is",
        "that it cannot disagree with the RTL.",
        "",
        "## Block diagram",
        "",
        render_mermaid(hosts, devices, ports, util),
        "",
        "## Memory map",
        "",
        render_memory_map(devices),
        "",
        "## Host / device connectivity",
        "",
        "Which master is permitted to reach which slave. Blank means the",
        "crossbar has no path at all — not merely that software avoids it.",
        "",
        render_matrix(hosts, devices, conns),
    ]

    ut = render_util_table(hosts, devices, ports, util, args.device_luts)
    if ut:
        doc += ["", "## Measured resource usage", ""]
        if args.util_label:
            doc += [args.util_label, ""]
        doc += [ut]

    text = "\n".join(doc) + "\n"
    if args.output:
        with open(args.output, "w") as f:
            f.write(text)
        print(f"wrote {args.output}", file=sys.stderr)
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()
