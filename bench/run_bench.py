#!/usr/bin/env python3
"""
Systematic benchmark harness for competing D `Extract` implementation strategies.

Measures across both DMD and LDC:
  - Compile wall time (ms, median of N runs)
  - Peak compiler memory (Max RSS MB via os.wait4 rusage)
  - Template instantiations (unique & total via -vtemplates)
  - Object file (.o) size, linked .text size, and emitted strategy symbol counts
  - Compiler phase breakdown via -ftime-trace
  - Runtime checksum equivalence & hot-loop execution time (O0 vs O2/-O -inline)
"""

import argparse
import ctypes
import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "source"
STRAT_DIR = ROOT / "bench" / "strategies"

STRATEGIES = [
    ("manual",            None,                     None),
    ("std_flatten",       "strat_std_flatten",      "strat_std_flatten"),
    ("extract_hybrid",    "extract",                "7extract"),
    ("indexed_zero_leak", "strat_indexed_zero_leak","strat_indexed_zero_leak"),
    ("pure_tpl_mixin",    "strat_pure_tpl_mixin",   "strat_pure_tpl_mixin"),
    ("pure_tpl_nomixin",  "strat_pure_tpl_nomixin", "strat_pure_tpl_nomixin"),
]

ECS_COMPONENTS_D = """\
struct Vec3Pos { float px = 1.0f, py = 2.0f, pz = 3.0f; }
struct Vec3Vel { float vx = 0.5f, vy = 0.25f, vz = 0.125f; }
struct Quat    { float qx = 0.0f, qy = 0.0f, qz = 0.0f, qw = 1.0f; }
struct Color   { ubyte r = 255, g = 128, b = 64, a = 255; }
struct AABB    { float minX = -1.0f, maxX = 1.0f, minY = -1.0f, maxY = 1.0f; }

struct Position   { Vec3Pos pos; }
struct Velocity   { Vec3Vel vel; }
struct Rotation   { Quat rot; }
struct Material   { Color tint; float roughness = 0.5f; }
struct Bounds     { AABB box; float radius = 1.0f; }

struct Transform  { Position position; Rotation rotation; float scale = 1.0f; }
struct Physics    { Velocity velocity; Bounds bounds; float mass = 10.0f; float drag = 0.05f; }
struct Renderable { Material material; uint meshId = 7; uint shaderId = 3; }
struct Health     { int hp = 100; int maxHp = 100; int shield = 50; }
struct Inventory  { int gold = 10; int weight = 5; int capacity = 50; }
struct AIState    { int aggro = 1; int patrolIdx = 2; float thinkTimer = 0.25f; }
struct TagComp    { ulong entityId = 1; uint layerMask = 1; }
"""


def gen_ecs_name_workload(n_archetypes: int, strategy: str, mod_name: str | None) -> str:
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    lines.append(ECS_COMPONENTS_D)

    # Distinct per-archetype extra components and varied field order
    for k in range(n_archetypes):
        lines.append(f"struct Aux_{k} {{ int auxId_{k} = {k + 1}; float auxBias_{k} = 0.25f; }}")
        fields = [
            "Transform tr;",
            "Physics phys;",
            "Renderable ren;",
            "Health hlth;",
            "Inventory inv;",
            "AIState ai;",
            "TagComp tag;",
            f"Aux_{k} aux;",
            f"int directTag = {k + 1};",
        ]
        # Rotate field order so layouts vary genuinely across archetypes
        rot = k % len(fields)
        fields = fields[rot:] + fields[:rot]
        lines.append(f"struct Entity_{k} {{ " + " ".join(fields) + " }")

    # 10 queries per archetype spanning depths 0..3 (both LHS writes and RHS reads)
    def acc(var: str, name: str, manual_path: str) -> str:
        if strategy == "manual":
            return f"{var}.{manual_path}"
        return f'{var}.Extract!"{name}"'

    lines.append("double runAll() {")
    lines.append("    double sum = 0.0;")
    for k in range(n_archetypes):
        v = f"e{k}"
        lines.append(f"    Entity_{k} {v};")
        lines.append(f"    {acc(v, 'directTag', 'directTag')} += 1;")
        lines.append(f"    {acc(v, 'scale', 'tr.scale')} += 0.5f;")
        lines.append(f"    {acc(v, 'mass', 'phys.mass')} += 1.0f;")
        lines.append(f"    {acc(v, 'hp', 'hlth.hp')} -= 5;")
        lines.append(f"    {acc(v, 'gold', 'inv.gold')} += 3;")
        lines.append(f"    {acc(v, 'px', 'tr.position.pos.px')} += {acc(v, 'vx', 'phys.velocity.vel.vx')};")
        lines.append(f"    {acc(v, 'roughness', 'ren.material.roughness')} += 0.1f;")
        lines.append(f"    {acc(v, 'minX', 'phys.bounds.box.minX')} -= 0.5f;")
        lines.append(f"    sum += {acc(v, 'directTag', 'directTag')} + {acc(v, 'scale', 'tr.scale')} "
                     f"+ {acc(v, 'mass', 'phys.mass')} + {acc(v, 'hp', 'hlth.hp')} "
                     f"+ {acc(v, 'gold', 'inv.gold')} + {acc(v, 'px', 'tr.position.pos.px')} "
                     f"+ {acc(v, 'roughness', 'ren.material.roughness')} + {acc(v, 'minX', 'phys.bounds.box.minX')} "
                     f"+ {acc(v, 'aggro', 'ai.aggro')};")
    lines.append("    return sum;")
    lines.append("}")
    lines.append('void main() { printf("%.4f\\n", runAll()); }')
    return "\n".join(lines) + "\n"


def gen_sparse_wide_workload(n_archetypes: int, strategy: str, mod_name: str | None) -> str:
    """
    Wide/deep diamond-heavy structs (~80+ nested leaves per struct, depth 5)
    with only 2 field queries per struct. Exposes eager-flattening vs lazy-search tradeoffs.
    """
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")

    lines.append("""\
struct LeafBlock { float a = 1, b = 2, c = 3, d = 4; }
struct MidBlock  { LeafBlock lb0, lb1; int m0 = 1, m1 = 2; }
struct BigBlock  { MidBlock mb0, mb1; float w0 = 1, w1 = 2; }

struct DeepL5 { float deepTarget = 3.5f; int deepInt = 7; }
struct DeepL4 { DeepL5 l5; LeafBlock pad4; }
struct DeepL3 { DeepL4 l4; LeafBlock pad3; }
struct DeepL2 { DeepL3 l3; LeafBlock pad2; }
struct DeepL1 { DeepL2 l2; LeafBlock pad1; }
""")

    for k in range(n_archetypes):
        lines.append(f"struct Wide_{k} {{ BigBlock b0; BigBlock b1; BigBlock b2; DeepL1 deep; int id_{k} = {k + 1}; }}")

    def acc(var: str, name: str, manual_path: str) -> str:
        if strategy == "manual":
            return f"{var}.{manual_path}"
        return f'{var}.Extract!"{name}"'

    lines.append("double runAll() {")
    lines.append("    double sum = 0.0;")
    for k in range(n_archetypes):
        v = f"w{k}"
        lines.append(f"    Wide_{k} {v};")
        lines.append(f"    {acc(v, 'deepTarget', 'deep.l2.l3.l4.l5.deepTarget')} += 1.0f;")
        lines.append(f"    sum += {acc(v, 'deepTarget', 'deep.l2.l3.l4.l5.deepTarget')} + {acc(v, 'deepInt', 'deep.l2.l3.l4.l5.deepInt')};")
    lines.append("    return sum;")
    lines.append("}")
    lines.append('void main() { printf("%.4f\\n", runAll()); }')
    return "\n".join(lines) + "\n"


def gen_type_workload(n_archetypes: int, strategy: str, mod_name: str | None) -> str:
    """100 ECS archetypes x 6 exact-type queries (Extract!Position, Extract!Velocity, ...)."""
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    lines.append(ECS_COMPONENTS_D)

    for k in range(n_archetypes):
        lines.append(f"struct Aux_{k} {{ int auxId_{k} = {k + 1}; }}")
        fields = [
            "Transform tr;",
            "Physics phys;",
            "Renderable ren;",
            "Health hlth;",
            "Inventory inv;",
            "AIState ai;",
            f"Aux_{k} aux;",
        ]
        rot = k % len(fields)
        fields = fields[rot:] + fields[:rot]
        lines.append(f"struct Entity_{k} {{ " + " ".join(fields) + " }")

    def acc_type(var: str, typ: str, manual_path: str) -> str:
        if strategy == "manual":
            return f"{var}.{manual_path}"
        return f"{var}.Extract!{typ}"

    lines.append("double runAll() {")
    lines.append("    double sum = 0.0;")
    for k in range(n_archetypes):
        v = f"e{k}"
        lines.append(f"    Entity_{k} {v};")
        lines.append(f"    {acc_type(v, 'Position', 'tr.position')}.pos.px += {acc_type(v, 'Velocity', 'phys.velocity')}.vel.vx;")
        lines.append(f"    {acc_type(v, 'Health', 'hlth')}.hp -= 3;")
        lines.append(f"    {acc_type(v, 'Inventory', 'inv')}.gold += 2;")
        lines.append(f"    {acc_type(v, 'Material', 'ren.material')}.roughness += 0.1f;")
        lines.append(f"    sum += {acc_type(v, 'Position', 'tr.position')}.pos.px "
                     f"+ {acc_type(v, 'Health', 'hlth')}.hp "
                     f"+ {acc_type(v, 'Inventory', 'inv')}.gold "
                     f"+ {acc_type(v, 'Material', 'ren.material')}.roughness "
                     f"+ {acc_type(v, 'Bounds', 'phys.bounds')}.radius;")
    lines.append("    return sum;")
    lines.append("}")
    lines.append('void main() { printf("%.4f\\n", runAll()); }')
    return "\n".join(lines) + "\n"


def gen_hotloop_workload(strategy: str, mod_name: str | None) -> str:
    """Tight runtime hot-loop benchmark (20M iterations over 1024 entities) to verify zero overhead in opt vs O0."""
    lines = ["module bench_hotloop;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    lines.append(ECS_COMPONENTS_D)
    lines.append("struct Entity { Transform tr; Physics phys; Health hlth; }")

    def acc(var: str, name: str, manual_path: str) -> str:
        if strategy == "manual":
            return f"{var}.{manual_path}"
        return f'{var}.Extract!"{name}"'

    lines.append("""\
void step(Entity[] ents, float dt)
{
    foreach (ref e; ents)
    {""")
    lines.append(f"        {acc('e', 'px', 'tr.position.pos.px')} += {acc('e', 'vx', 'phys.velocity.vel.vx')} * dt;")
    lines.append(f"        {acc('e', 'py', 'tr.position.pos.py')} += {acc('e', 'vy', 'phys.velocity.vel.vy')} * dt;")
    lines.append(f"        {acc('e', 'pz', 'tr.position.pos.pz')} += {acc('e', 'vz', 'phys.velocity.vel.vz')} * dt;")
    lines.append(f"        {acc('e', 'hp', 'hlth.hp')} += 1;")
    lines.append("""\
    }
}

void main()
{
    Entity[1024] ents;
    foreach (iter; 0 .. 20_000)
        step(ents[], 0.016f);
    double sum = 0;
    foreach (ref e; ents)
        sum += e.tr.position.pos.px + e.tr.position.pos.py + e.tr.position.pos.pz + e.hlth.hp;
    printf("%.2f\\n", sum);
}
""")
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# Issue #1 Front-End Separation Sweeps (roots, chains, wide flat, shared tree, 256-arch ECS)
# ---------------------------------------------------------------------------

def _gen_13_tree(prefix: str) -> tuple[str, str, list[tuple[str, str]]]:
    """Generate a 13-struct tree (52 unique float fields) with (name, manual_rel_path) pairs."""
    lines: list[str] = []
    entries: list[tuple[str, str]] = []
    for li in range(9):
        fs = [f"{prefix}_l{li}_f{k}" for k in range(4)]
        lines.append(f"struct {prefix}_Leaf{li} {{ " + " ".join(f"float {f} = 1;" for f in fs) + " }")
    for mi in range(3):
        fs = [f"{prefix}_m{mi}_f{k}" for k in range(4)]
        sub = " ".join(f"{prefix}_Leaf{mi * 3 + j} leaf{j};" for j in range(3))
        own = " ".join(f"float {f} = 1;" for f in fs)
        lines.append(f"struct {prefix}_Mid{mi} {{ {sub} {own} }}")
        for j in range(3):
            li = mi * 3 + j
            for k in range(4):
                entries.append((f"{prefix}_l{li}_f{k}", f"mid{mi}.leaf{j}.{prefix}_l{li}_f{k}"))
        for f in fs:
            entries.append((f, f"mid{mi}.{f}"))
    top_fs = [f"{prefix}_t_f{k}" for k in range(4)]
    sub = " ".join(f"{prefix}_Mid{mi} mid{mi};" for mi in range(3))
    own = " ".join(f"float {f} = 1;" for f in top_fs)
    lines.append(f"struct {prefix}_Root {{ {sub} {own} }}")
    for f in top_fs:
        entries.append((f, f))
    return "\n".join(lines), f"{prefix}_Root", entries


def gen_sweep_roots(n_roots: int, n_queries: int, strategy: str, mod_name: str | None) -> str:
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    calls = []
    for r in range(n_roots):
        decls, rtype, entries = _gen_13_tree(f"R{r}")
        lines.append(decls)
        qs = entries[:n_queries]
        if strategy == "manual":
            body = " + ".join(f"x.{path}" for _, path in qs)
        else:
            body = " + ".join(f'x.Extract!"{nm}"' for nm, _ in qs)
        lines.append(f"float use_R{r}(ref {rtype} x) {{ return {body}; }}")
        calls.append(f"{rtype} v{r}; acc += use_R{r}(v{r});")
    lines.append('void main() { double acc = 0; ' + " ".join(calls) + ' printf("%.2f\\n", acc); }')
    return "\n".join(lines) + "\n"


def gen_sweep_chain(n_chains: int, depth: int, strategy: str, mod_name: str | None) -> str:
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    calls = []
    for c in range(n_chains):
        entries: list[tuple[str, str]] = []
        for d in range(depth):
            fs = [f"c{c}_d{d}_f{k}" for k in range(4)]
            prev = f"C{c}_L{d - 1} child; " if d > 0 else ""
            own = " ".join(f"float {f} = 1;" for f in fs)
            lines.append(f"struct C{c}_L{d} {{ {prev}{own} }}")
            hops = "child." * (depth - 1 - d)
            for f in fs:
                entries.append((f, f"{hops}{f}"))
        rtype = f"C{c}_L{depth - 1}"
        if strategy == "manual":
            body = " + ".join(f"x.{path}" for _, path in entries)
        else:
            body = " + ".join(f'x.Extract!"{nm}"' for nm, _ in entries)
        lines.append(f"float use_C{c}(ref {rtype} x) {{ return {body}; }}")
        calls.append(f"{rtype} v{c}; acc += use_C{c}(v{c});")
    lines.append('void main() { double acc = 0; ' + " ".join(calls) + ' printf("%.2f\\n", acc); }')
    return "\n".join(lines) + "\n"


def gen_sweep_flat(n_structs: int, n_fields: int, n_queries: int, strategy: str, mod_name: str | None) -> str:
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    calls = []
    step = max(1, n_fields // n_queries)
    for s in range(n_structs):
        fields = "\n".join(f"    float f_{s}_{i} = 1;" for i in range(n_fields))
        lines.append(f"struct Flat{s} {{\n{fields}\n}}")
        qs = [f"f_{s}_{(k * step) % n_fields}" for k in range(n_queries)]
        if strategy == "manual":
            body = " + ".join(f"x.{nm}" for nm in qs)
        else:
            body = " + ".join(f'x.Extract!"{nm}"' for nm in qs)
        lines.append(f"float use_F{s}(ref Flat{s} x) {{ return {body}; }}")
        calls.append(f"Flat{s} v{s}; acc += use_F{s}(v{s});")
    lines.append('void main() { double acc = 0; ' + " ".join(calls) + ' printf("%.2f\\n", acc); }')
    return "\n".join(lines) + "\n"


def gen_sweep_shared_tree(n_roots: int, n_queries: int, strategy: str, mod_name: str | None) -> str:
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    decls, shared_type, entries = _gen_13_tree("Sh")
    lines.append(decls)
    qs = entries[:n_queries]
    calls = []
    for r in range(n_roots):
        lines.append(f"struct ThinRoot{r} {{ {shared_type} core; int tag{r}; }}")
        if strategy == "manual":
            body = " + ".join(f"x.core.{path}" for _, path in qs)
        else:
            body = " + ".join(f'x.Extract!"{nm}"' for nm, _ in qs)
        lines.append(f"float use_T{r}(ref ThinRoot{r} x) {{ return {body}; }}")
        calls.append(f"ThinRoot{r} v{r}; acc += use_T{r}(v{r});")
    lines.append('void main() { double acc = 0; ' + " ".join(calls) + ' printf("%.2f\\n", acc); }')
    return "\n".join(lines) + "\n"


def gen_sweep_ecs256(
    n_arch: int,
    n_comps: int,
    comps_per_arch: int,
    mode: str,
    strategy: str,
    mod_name: str | None,
) -> str:
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    for c in range(n_comps):
        fs = " ".join(f"float c{c}_f{k} = 1;" for k in range(4))
        lines.append(f"struct Comp{c} {{ {fs} }}")
    calls = []
    for a in range(n_arch):
        chosen: list[int] = []
        x = (a * 17 + 3) % n_comps
        stride = ((a % 7) * 2) + 5  # odd -> coprime to power-of-2 n_comps
        while len(chosen) < comps_per_arch:
            if x not in chosen:
                chosen.append(x)
            x = (x + stride) % n_comps
        fields = " ".join(f"Comp{c} m{idx};" for idx, c in enumerate(chosen))
        lines.append(f"struct Arch{a} {{ {fields} }}")
        if mode == "name":
            if strategy == "manual":
                terms = [f"x.m{idx}.c{c}_f{k}" for idx, c in enumerate(chosen) for k in range(4)]
            else:
                terms = [f'x.Extract!"c{c}_f{k}"' for c in chosen for k in range(4)]
        else:
            if strategy == "manual":
                terms = [f"x.m{idx}.c{c}_f0" for idx, c in enumerate(chosen)]
            else:
                terms = [f"x.Extract!(Comp{c}).c{c}_f0" for c in chosen]
        lines.append(f"float use_A{a}(ref Arch{a} x) {{ return " + " + ".join(terms) + "; }")
        calls.append(f"Arch{a} v{a}; acc += use_A{a}(v{a});")
    lines.append('void main() { double acc = 0; ' + " ".join(calls) + ' printf("%.2f\\n", acc); }')
    return "\n".join(lines) + "\n"


def gen_sweep_ecs256_rw(strategy: str, mod_name: str | None) -> str:
    """256 archetypes x 12 functions (8 reads + 1 write each = 3,072 distinct written lookups)."""
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    n_comps = 64
    for c in range(n_comps):
        fs = " ".join(f"float c{c}_f{k} = 1;" for k in range(4))
        lines.append(f"struct Comp{c} {{ {fs} }}")
    calls = []
    for a in range(256):
        chosen: list[int] = []
        x = (a * 17 + 3) % n_comps
        stride = ((a % 7) * 2) + 5
        while len(chosen) < 12:
            if x not in chosen:
                chosen.append(x)
            x = (x + stride) % n_comps
        fields = " ".join(f"Comp{c} m{idx};" for idx, c in enumerate(chosen))
        lines.append(f"struct Arch{a} {{ {fields} }}")
        fnames = [(f"c{c}_f{k}", f"m{idx}.c{c}_f{k}") for idx, c in enumerate(chosen) for k in range(4)]
        for fi in range(12):
            base = fi * 4
            rd_idx = [(base + j) % 48 for j in range(8)]
            wr_idx = (base + 3) % 48
            if strategy == "manual":
                rhs = " + ".join(f"x.{fnames[j][1]}" for j in rd_idx)
                lhs = f"x.{fnames[wr_idx][1]}"
            else:
                rhs = " + ".join(f'x.Extract!"{fnames[j][0]}"' for j in rd_idx)
                lhs = f'x.Extract!"{fnames[wr_idx][0]}"'
            lines.append(f"float fn_{a}_{fi}(ref Arch{a} x) {{ float s = {rhs}; {lhs} = s; return s; }}")
        calls.append(f"Arch{a} v{a}; " + " ".join(f"acc += fn_{a}_{fi}(v{a});" for fi in range(12)))
    lines.append('void main() { double acc = 0; ' + " ".join(calls) + ' printf("%.2f\\n", acc); }')
    return "\n".join(lines) + "\n"


def gen_sweep_shared_rw(strategy: str, mod_name: str | None) -> str:
    """256 thin roots over 1 shared tree x 13 functions (8 reads + 1 write each = 3,328 writes)."""
    lines = ["module bench_workload;", "import core.stdc.stdio : printf;"]
    if mod_name:
        lines.append(f"import {mod_name};")
    decls, shared_type, entries = _gen_13_tree("Sh")
    lines.append(decls)
    calls = []
    for r in range(256):
        lines.append(f"struct ThinRoot{r} {{ {shared_type} core; int tag{r}; }}")
        for fi in range(13):
            base = fi * 4
            rd_idx = [(base + j) % 52 for j in range(8)]
            wr_idx = (base + 3) % 52
            if strategy == "manual":
                rhs = " + ".join(f"x.core.{entries[j][1]}" for j in rd_idx)
                lhs = f"x.core.{entries[wr_idx][1]}"
            else:
                rhs = " + ".join(f'x.Extract!"{entries[j][0]}"' for j in rd_idx)
                lhs = f'x.Extract!"{entries[wr_idx][0]}"'
            lines.append(f"float fn_{r}_{fi}(ref ThinRoot{r} x) {{ float s = {rhs}; {lhs} = s; return s; }}")
        calls.append(f"ThinRoot{r} v{r}; " + " ".join(f"acc += fn_{r}_{fi}(v{r});" for fi in range(13)))
    lines.append('void main() { double acc = 0; ' + " ".join(calls) + ' printf("%.2f\\n", acc); }')
    return "\n".join(lines) + "\n"


def _read_linux_rss_mb(pid: int) -> float:
    """Read live VmHWM (peak RSS) from /proc/<pid>/status on Linux, or 0.0 if unavailable."""
    try:
        with open(f"/proc/{pid}/status", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("VmHWM:") or line.startswith("VmRSS:"):
                    parts = line.split()
                    if len(parts) >= 2 and parts[1].isdigit():
                        return int(parts[1]) / 1024.0
    except OSError:
        pass
    return 0.0


def _read_windows_peak_ws_mb(handle: int) -> float:
    """Read PeakWorkingSetSize via Win32 GetProcessMemoryInfo (ctypes, no third-party deps)."""
    class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
        _fields_ = [
            ("cb", ctypes.c_ulong),
            ("PageFaultCount", ctypes.c_ulong),
            ("PeakWorkingSetSize", ctypes.c_size_t),
            ("WorkingSetSize", ctypes.c_size_t),
            ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPagedPoolUsage", ctypes.c_size_t),
            ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
            ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
            ("PagefileUsage", ctypes.c_size_t),
            ("PeakPagefileUsage", ctypes.c_size_t),
        ]

    pmc = PROCESS_MEMORY_COUNTERS()
    pmc.cb = ctypes.sizeof(PROCESS_MEMORY_COUNTERS)
    psapi = ctypes.WinDLL("psapi", use_last_error=True)
    if psapi.GetProcessMemoryInfo(ctypes.c_void_p(handle), ctypes.byref(pmc), pmc.cb):
        return pmc.PeakWorkingSetSize / (1024.0 * 1024.0)
    return 0.0


def run_measured(
    cmd: list[str],
    cwd: Path | None = None,
    timeout_s: float = 90.0,
    max_rss_mb: float | None = 16384.0,
) -> dict:
    """
    Run subprocess and measure wall time (ms) and peak memory (MB) cross-platform:
      - POSIX: exact peak RSS via `os.wait4` (`ru_maxrss`), with live timeout & RSS watchdog.
      - Windows: polled `PeakWorkingSetSize` via Win32 `GetProcessMemoryInfo` (`ctypes`).
    Uses temporary files (not pipes) to avoid 64KB pipe-buffer deadlocks on large `-vtemplates`.
    """
    killed_reason: str | None = None
    max_rss_mb_obs = 0.0

    with tempfile.TemporaryFile() as out_f, tempfile.TemporaryFile() as err_f:
        t0 = time.perf_counter()
        proc = subprocess.Popen(
            cmd,
            cwd=str(cwd) if cwd else None,
            stdout=out_f,
            stderr=err_f,
        )

        if sys.platform == "win32":
            handle = int(proc._handle)  # type: ignore[attr-defined]
            while proc.poll() is None:
                rss = _read_windows_peak_ws_mb(handle)
                if rss > max_rss_mb_obs:
                    max_rss_mb_obs = rss
                elapsed = time.perf_counter() - t0
                if timeout_s and elapsed > timeout_s:
                    killed_reason = f"timeout ({timeout_s:.0f}s)"
                    proc.kill()
                    break
                if max_rss_mb and max_rss_mb_obs > max_rss_mb:
                    killed_reason = f"memory limit ({max_rss_mb:.0f} MB)"
                    proc.kill()
                    break
                time.sleep(0.02)
            rss = _read_windows_peak_ws_mb(handle)
            if rss > max_rss_mb_obs:
                max_rss_mb_obs = rss
            rc = proc.wait()
        else:
            rusage = None
            status = 0
            while True:
                wpid, status, rusage = os.wait4(proc.pid, os.WNOHANG)
                if wpid != 0:
                    break
                elapsed = time.perf_counter() - t0
                if timeout_s and elapsed > timeout_s:
                    killed_reason = f"timeout ({timeout_s:.0f}s)"
                    proc.kill()
                    _, status, rusage = os.wait4(proc.pid, 0)
                    break
                if max_rss_mb and sys.platform.startswith("linux"):
                    live_rss = _read_linux_rss_mb(proc.pid)
                    if live_rss > max_rss_mb_obs:
                        max_rss_mb_obs = live_rss
                    if live_rss > max_rss_mb:
                        killed_reason = f"memory limit ({max_rss_mb:.0f} MB)"
                        proc.kill()
                        _, status, rusage = os.wait4(proc.pid, 0)
                        break
                time.sleep(0.01)
            rc = os.waitstatus_to_exitcode(status)
            if rusage is not None:
                # macOS reports ru_maxrss in bytes; Linux/BSD report KB
                ru_mb = (rusage.ru_maxrss / (1024.0 * 1024.0)) if sys.platform == "darwin" else (rusage.ru_maxrss / 1024.0)
                if ru_mb > max_rss_mb_obs:
                    max_rss_mb_obs = ru_mb

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        out_f.seek(0)
        err_f.seek(0)
        stdout = out_f.read().decode("utf-8", errors="replace")
        stderr = err_f.read().decode("utf-8", errors="replace")

    if killed_reason:
        rc = -9
        stderr = f"[KILLED: {killed_reason}]\n" + stderr

    return {
        "rc": rc,
        "ms": elapsed_ms,
        "rss_mb": max_rss_mb_obs,
        "stdout": stdout,
        "stderr": stderr,
        "killed": killed_reason,
    }


def parse_vtemplates(text: str) -> dict:
    """Parse `-vtemplates` lines from DMD (`distinct`) or LDC (`unique`/`distinct`)."""
    total_inst = 0
    unique_inst = 0
    pat = re.compile(r"vtemplate:\s+(\d+)\s+\((\d+)\s+(?:unique|distinct)\)\s+instantiation\(s\) of template\s+`([^`]+)`")
    for line in text.splitlines():
        m = pat.search(line)
        if m:
            total_inst += int(m.group(1))
            unique_inst += int(m.group(2))
    return {"total": total_inst, "unique": unique_inst}


import shutil


def count_symbols(path: Path, pattern: str | None) -> dict:
    if not shutil.which("nm"):
        return {"total_syms": 0, "strat_syms": 0}
    res = subprocess.run(["nm", str(path)], capture_output=True, text=True)
    lines = res.stdout.splitlines()
    total = len(lines)
    strat = sum(1 for ln in lines if pattern and pattern in ln)
    return {"total_syms": total, "strat_syms": strat}


def get_text_size(path: Path) -> int:
    if not shutil.which("size"):
        return 0
    res = subprocess.run(["size", str(path)], capture_output=True, text=True)
    for ln in res.stdout.splitlines()[1:]:
        parts = ln.split()
        if parts and parts[0].isdigit():
            return int(parts[0])
    return 0


def parse_ftime_trace(trace_path: Path) -> dict:
    """Aggregate Chrome-trace JSON from DMD/LDC `-ftime-trace` into top-level phases (ms)."""
    if not trace_path.exists():
        return {}
    data = json.loads(trace_path.read_text())
    events = data.get("traceEvents", [])
    totals = {}
    for ev in events:
        if ev.get("ph") != "X":
            continue
        name = ev.get("name", "")
        dur_ms = ev.get("dur", 0) / 1000.0
        # Bucket high-level compiler phases
        if name.startswith("Import") or name.startswith("Parse"):
            bucket = "Parse/Import"
        elif "CTFE" in name or "ctfe" in name:
            bucket = "CTFE"
        elif "Template" in name or "Sema" in name or "Semantic" in name:
            bucket = "Sema/Templates"
        elif "Codegen" in name or "Backend" in name or "LLVM" in name or "Opt" in name or "Emit" in name:
            bucket = "Codegen/Opt"
        else:
            continue
        totals[bucket] = totals.get(bucket, 0.0) + dur_ms
    # Also grab exact named DMD/LDC top-level spans if present
    raw_names = {}
    for ev in events:
        if ev.get("ph") == "X":
            n = ev.get("name", "")
            raw_names[n] = raw_names.get(n, 0.0) + ev.get("dur", 0) / 1000.0
    top = sorted(raw_names.items(), key=lambda kv: -kv[1])[:8]
    return {"buckets": {k: round(v, 2) for k, v in totals.items()}, "top_events": [(k, round(v, 2)) for k, v in top]}


def bench_compile_cell(
    compiler: str,
    workload_name: str,
    strategy: str,
    sym_pat: str | None,
    src_path: Path,
    work_dir: Path,
    runs: int = 3,
    collect_trace: bool = False,
    frontend_only: bool = False,
    timeout_s: float = 90.0,
    max_rss_mb: float = 16384.0,
) -> dict:
    tag = f"{workload_name}_{strategy}_{compiler}"
    obj_ext = ".obj" if sys.platform == "win32" else ".o"
    bin_ext = ".exe" if sys.platform == "win32" else ".bin"
    obj_path = work_dir / f"{tag}{obj_ext}"
    bin_path = work_dir / f"{tag}{bin_ext}"

    if compiler == "dmd":
        fe_cmd = ["dmd", "-o-", f"-I{SRC_DIR}", f"-I{STRAT_DIR}", str(src_path)]
        base_flags = ["dmd", "-i", "-O", "-inline", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]
        obj_cmd = base_flags + ["-c", f"-of={obj_path}", str(src_path)]
        bin_cmd = base_flags + [f"-of={bin_path}", str(src_path)]
        vtpl_cmd = base_flags + ["-c", "-vtemplates", f"-of={obj_path}", str(src_path)]
    else:
        fe_cmd = ["ldc2", "-o-", f"-I{SRC_DIR}", f"-I{STRAT_DIR}", str(src_path)]
        base_flags = ["ldc2", "-i", "-O2", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]
        obj_cmd = base_flags + ["-c", f"-of={obj_path}", str(src_path)]
        bin_cmd = base_flags + [f"-of={bin_path}", str(src_path)]
        vtpl_cmd = base_flags + ["-c", "--vtemplates", f"-of={obj_path}", str(src_path)]

    # 0. Front-end only (`-o-`) runs: isolates semantic/template/CTFE cost without back-end noise
    fe_times = []
    fe_rss = []
    for _ in range(runs):
        r = run_measured(fe_cmd, timeout_s=timeout_s, max_rss_mb=max_rss_mb)
        if r["rc"] != 0:
            raise RuntimeError(f"Front-end compile failed ({tag}):\n{r['stderr']}")
        fe_times.append(r["ms"])
        fe_rss.append(r["rss_mb"])

    if frontend_only:
        return {
            "workload": workload_name,
            "strategy": strategy,
            "compiler": compiler,
            "frontend_ms_median": round(statistics.median(fe_times), 1),
            "frontend_ms_all": [round(x, 1) for x in fe_times],
            "frontend_rss_mb": round(max(fe_rss), 1),
            "compile_ms_median": None,
            "peak_rss_mb": round(max(fe_rss), 1),
            "vtpl_total": 0,
            "vtpl_unique": 0,
            "obj_kb": 0.0,
            "obj_text_kb": 0.0,
            "bin_kb": 0.0,
            "bin_text_kb": 0.0,
            "obj_strat_syms": 0,
            "bin_strat_syms": 0,
            "checksum": None,
            "trace": {},
        }

    # 1. Timed object-compile runs (isolates pure compilation without linker noise)
    obj_times = []
    obj_rss = []
    for _ in range(runs):
        r = run_measured(obj_cmd, timeout_s=timeout_s, max_rss_mb=max_rss_mb)
        if r["rc"] != 0:
            raise RuntimeError(f"Compile failed ({tag}):\n{r['stderr']}")
        obj_times.append(r["ms"])
        obj_rss.append(r["rss_mb"])

    # 2. Full link compile (for binary size, .text size, linked symbols, and runtime checksum)
    r_bin = run_measured(bin_cmd, timeout_s=timeout_s, max_rss_mb=max_rss_mb)
    if r_bin["rc"] != 0:
        raise RuntimeError(f"Link failed ({tag}):\n{r_bin['stderr']}")

    # 3. Verify runtime checksum
    r_run = run_measured([str(bin_path)], timeout_s=timeout_s, max_rss_mb=max_rss_mb)
    if r_run["rc"] != 0:
        raise RuntimeError(f"Runtime failed ({tag}):\n{r_run['stderr']}")
    checksum = r_run["stdout"].strip()

    # 4. Template instantiation count via -vtemplates
    r_vtpl = run_measured(vtpl_cmd, timeout_s=timeout_s, max_rss_mb=max_rss_mb)
    vtpl = parse_vtemplates(r_vtpl["stdout"] + "\n" + r_vtpl["stderr"])

    # 5. Sizes & symbol counts
    obj_bytes = obj_path.stat().st_size
    bin_bytes = bin_path.stat().st_size
    obj_text = get_text_size(obj_path)
    bin_text = get_text_size(bin_path)
    obj_syms = count_symbols(obj_path, sym_pat)
    bin_syms = count_symbols(bin_path, sym_pat)

    # 6. Optional -ftime-trace
    trace_info = {}
    if collect_trace:
        trace_path = work_dir / f"{tag}.trace.json"
        if compiler == "dmd":
            tcmd = base_flags + ["-c", "-ftime-trace", f"-ftime-trace-file={trace_path}", f"-of={obj_path}", str(src_path)]
        else:
            tcmd = base_flags + ["-c", "--ftime-trace", f"--ftime-trace-file={trace_path}", f"-of={obj_path}", str(src_path)]
        run_measured(tcmd, timeout_s=timeout_s, max_rss_mb=max_rss_mb)
        trace_info = parse_ftime_trace(trace_path)

    return {
        "workload": workload_name,
        "strategy": strategy,
        "compiler": compiler,
        "frontend_ms_median": round(statistics.median(fe_times), 1),
        "frontend_rss_mb": round(max(fe_rss), 1),
        "compile_ms_median": round(statistics.median(obj_times), 1),
        "compile_ms_all": [round(x, 1) for x in obj_times],
        "link_ms": round(r_bin["ms"], 1),
        "peak_rss_mb": round(max(obj_rss), 1),
        "vtpl_total": vtpl["total"],
        "vtpl_unique": vtpl["unique"],
        "obj_kb": round(obj_bytes / 1024.0, 1),
        "obj_text_kb": round(obj_text / 1024.0, 1),
        "bin_kb": round(bin_bytes / 1024.0, 1),
        "bin_text_kb": round(bin_text / 1024.0, 1),
        "obj_strat_syms": obj_syms["strat_syms"],
        "bin_strat_syms": bin_syms["strat_syms"],
        "checksum": checksum,
        "trace": trace_info,
    }


def bench_hotloop(work_dir: Path, runs: int = 3, strategies=None, compilers=("dmd", "ldc")) -> list[dict]:
    results = []
    bin_ext = ".exe" if sys.platform == "win32" else ".bin"
    for strat, mod_name, _ in (strategies or STRATEGIES):
        src_path = work_dir / f"hotloop_{strat}.d"
        src_path.write_text(gen_hotloop_workload(strat, mod_name))

        configs = []
        if "dmd" in compilers:
            configs.append(("dmd", "O0",  ["dmd", "-i", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]))
            configs.append(("dmd", "opt", ["dmd", "-i", "-O", "-inline", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]))
        if "ldc" in compilers:
            configs.append(("ldc", "O0",  ["ldc2", "-i", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]))
            configs.append(("ldc", "opt", ["ldc2", "-i", "-O2", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]))

        for compiler, opt_label, flags in configs:
            bin_path = work_dir / f"hotloop_{strat}_{compiler}_{opt_label}{bin_ext}"
            r = run_measured(flags + [f"-of={bin_path}", str(src_path)])
            if r["rc"] != 0:
                raise RuntimeError(f"Hotloop compile failed ({strat}/{compiler}/{opt_label}):\n{r['stderr']}")
            times = []
            checksum = ""
            for _ in range(runs):
                rr = run_measured([str(bin_path)])
                if rr["rc"] != 0:
                    raise RuntimeError(f"Hotloop run failed: {rr['stderr']}")
                times.append(rr["ms"])
                checksum = rr["stdout"].strip()
            results.append({
                "strategy": strat,
                "compiler": compiler,
                "opt": opt_label,
                "runtime_ms_median": round(statistics.median(times), 2),
                "checksum": checksum,
            })
    return results


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--out-json", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--only", type=str, default="", help="Comma-separated strategy names to run")
    parser.add_argument("--suite", choices=("core", "sweeps", "all"), default="core",
                        help="Benchmark suite: 'core' (ECS 25/100/250 + sparse + type + hotloop), "
                             "'sweeps' (Issue #1 front-end separation sweeps), or 'all'")
    parser.add_argument("--frontend-only", action="store_true",
                        help="Measure `-o-` front-end compiles only (skip object/link/hotloop)")
    parser.add_argument("--compilers", type=str, default="dmd,ldc",
                        help="Comma-separated compilers to test (dmd,ldc)")
    parser.add_argument("--timeout-s", type=float, default=90.0,
                        help="Per-compile timeout cap in seconds (default: 90)")
    parser.add_argument("--max-rss-mb", type=float, default=16384.0,
                        help="Per-compile peak memory cap in MB (default: 16384)")
    args = parser.parse_args()

    args.work_dir.mkdir(parents=True, exist_ok=True)
    only_set = {s.strip() for s in args.only.split(",") if s.strip()}
    active_strategies = [s for s in STRATEGIES if (not only_set or s[0] in only_set)]
    compilers = tuple(c.strip() for c in args.compilers.split(",") if c.strip() in ("dmd", "ldc"))

    core_workloads = [
        ("ecs_25",      lambda s, m: gen_ecs_name_workload(25, s, m),      False),
        ("ecs_100",     lambda s, m: gen_ecs_name_workload(100, s, m),     False),
        ("ecs_250",     lambda s, m: gen_ecs_name_workload(250, s, m),     False),
        ("sparse_wide", lambda s, m: gen_sparse_wide_workload(60, s, m),   False),
        ("type_100",    lambda s, m: gen_type_workload(100, s, m),         True),
    ]
    sweep_workloads = [
        ("roots16_1",    lambda s, m: gen_sweep_roots(16, 1, s, m),              False),
        ("roots16_52",   lambda s, m: gen_sweep_roots(16, 52, s, m),             False),
        ("roots64_52",   lambda s, m: gen_sweep_roots(64, 52, s, m),             False),
        ("chain16_32",   lambda s, m: gen_sweep_chain(16, 32, s, m),             False),
        ("flat4_2048",   lambda s, m: gen_sweep_flat(4, 2048, 64, s, m),         False),
        ("shared256_52", lambda s, m: gen_sweep_shared_tree(256, 52, s, m),      False),
        ("shared256_rw", lambda s, m: gen_sweep_shared_rw(s, m),                 False),
        ("ecs256_48",    lambda s, m: gen_sweep_ecs256(256, 64, 12, "name", s, m), False),
        ("ecs256_rw",    lambda s, m: gen_sweep_ecs256_rw(s, m),                 False),
        ("ecs256_type",  lambda s, m: gen_sweep_ecs256(256, 64, 12, "type", s, m), True),
    ]

    workloads = []
    if args.suite in ("core", "all"):
        workloads.extend(core_workloads)
    if args.suite in ("sweeps", "all"):
        workloads.extend(sweep_workloads)

    compile_results = []
    for wl_name, gen_fn, requires_type in workloads:
        expected_checksum = None
        for strat, mod_name, sym_pat in active_strategies:
            if requires_type and strat == "std_flatten":
                continue
            src_path = args.work_dir / f"{wl_name}_{strat}.d"
            src_path.write_text(gen_fn(strat, mod_name))

            for compiler in compilers:
                collect_trace = (wl_name == "ecs_100") and not args.frontend_only
                res = bench_compile_cell(
                    compiler=compiler,
                    workload_name=wl_name,
                    strategy=strat,
                    sym_pat=sym_pat,
                    src_path=src_path,
                    work_dir=args.work_dir,
                    runs=args.runs,
                    collect_trace=collect_trace,
                    frontend_only=args.frontend_only,
                    timeout_s=args.timeout_s,
                    max_rss_mb=args.max_rss_mb,
                )
                if not args.frontend_only:
                    if expected_checksum is None:
                        expected_checksum = res["checksum"]
                    elif res["checksum"] != expected_checksum:
                        raise AssertionError(
                            f"Checksum mismatch on {wl_name}/{strat}/{compiler}: "
                            f"got {res['checksum']}, expected {expected_checksum}"
                        )
                compile_results.append(res)
                if args.frontend_only:
                    print(
                        f"[{wl_name:12s}] [{compiler:3s}] {strat:18s} | "
                        f"fe={res['frontend_ms_median']:7.1f} ms | {res['frontend_rss_mb']:6.1f} MB",
                        flush=True,
                    )
                else:
                    print(
                        f"[{wl_name:12s}] [{compiler:3s}] {strat:18s} | "
                        f"fe={res['frontend_ms_median']:6.1f} ms | obj={res['compile_ms_median']:6.1f} ms | "
                        f"{res['peak_rss_mb']:6.1f} MB | tpl={res['vtpl_unique']:5d} | "
                        f".o={res['obj_kb']:6.1f} KB | syms(o/b)={res['obj_strat_syms']:4d}/{res['bin_strat_syms']:4d}",
                        flush=True,
                    )

    hotloop_results = []
    if not args.frontend_only and args.suite in ("core", "all"):
        print("\n--- Running runtime hot-loop benchmark (O0 vs opt) ---", flush=True)
        hotloop_results = bench_hotloop(args.work_dir, runs=args.runs, strategies=active_strategies, compilers=compilers)
        if hotloop_results:
            hl_expected = hotloop_results[0]["checksum"]
            for hr in hotloop_results:
                assert hr["checksum"] == hl_expected, f"Hotloop checksum mismatch: {hr}"
                print(
                    f"[hotloop] [{hr['compiler']:3s}/{hr['opt']:3s}] {hr['strategy']:18s} | "
                    f"{hr['runtime_ms_median']:6.2f} ms",
                    flush=True,
                )

    payload = {
        "compile": compile_results,
        "hotloop": hotloop_results,
    }
    args.out_json.write_text(json.dumps(payload, indent=2))
    print(f"\nSaved full results to {args.out_json}", flush=True)


if __name__ == "__main__":
    main()
