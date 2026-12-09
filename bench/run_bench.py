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
import json
import os
import re
import statistics
import subprocess
import sys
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


import tempfile

def run_measured(cmd: list[str], cwd: Path | None = None) -> dict:
    """Run subprocess and measure exact wall time (ms) and child Peak RSS (MB) via os.wait4.
    Uses temporary files (not pipes) to avoid 64KB pipe-buffer deadlocks on large -vtemplates output.
    """
    with tempfile.TemporaryFile() as out_f, tempfile.TemporaryFile() as err_f:
        t0 = time.perf_counter()
        proc = subprocess.Popen(
            cmd,
            cwd=str(cwd) if cwd else None,
            stdout=out_f,
            stderr=err_f,
        )
        _, status, rusage = os.wait4(proc.pid, 0)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        out_f.seek(0)
        err_f.seek(0)
        stdout = out_f.read().decode("utf-8", errors="replace")
        stderr = err_f.read().decode("utf-8", errors="replace")
    rc = os.waitstatus_to_exitcode(status)
    max_rss_mb = rusage.ru_maxrss / 1024.0  # Linux ru_maxrss is in KB
    return {
        "rc": rc,
        "ms": elapsed_ms,
        "rss_mb": max_rss_mb,
        "stdout": stdout,
        "stderr": stderr,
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


def count_symbols(path: Path, pattern: str | None) -> dict:
    res = subprocess.run(["nm", str(path)], capture_output=True, text=True)
    lines = res.stdout.splitlines()
    total = len(lines)
    strat = sum(1 for ln in lines if pattern and pattern in ln)
    return {"total_syms": total, "strat_syms": strat}


def get_text_size(path: Path) -> int:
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
) -> dict:
    tag = f"{workload_name}_{strategy}_{compiler}"
    obj_path = work_dir / f"{tag}.o"
    bin_path = work_dir / f"{tag}.bin"

    if compiler == "dmd":
        base_flags = ["dmd", "-i", "-O", "-inline", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]
        obj_cmd = base_flags + ["-c", f"-of={obj_path}", str(src_path)]
        bin_cmd = base_flags + [f"-of={bin_path}", str(src_path)]
        vtpl_cmd = base_flags + ["-c", "-vtemplates", f"-of={obj_path}", str(src_path)]
    else:
        base_flags = ["ldc2", "-i", "-O2", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]
        obj_cmd = base_flags + ["-c", f"-of={obj_path}", str(src_path)]
        bin_cmd = base_flags + [f"-of={bin_path}", str(src_path)]
        vtpl_cmd = base_flags + ["-c", "--vtemplates", f"-of={obj_path}", str(src_path)]

    # 1. Timed object-compile runs (isolates pure compilation without linker noise)
    obj_times = []
    obj_rss = []
    for _ in range(runs):
        r = run_measured(obj_cmd)
        if r["rc"] != 0:
            raise RuntimeError(f"Compile failed ({tag}):\n{r['stderr']}")
        obj_times.append(r["ms"])
        obj_rss.append(r["rss_mb"])

    # 2. Full link compile (for binary size, .text size, linked symbols, and runtime checksum)
    r_bin = run_measured(bin_cmd)
    if r_bin["rc"] != 0:
        raise RuntimeError(f"Link failed ({tag}):\n{r_bin['stderr']}")

    # 3. Verify runtime checksum
    r_run = run_measured([str(bin_path)])
    if r_run["rc"] != 0:
        raise RuntimeError(f"Runtime failed ({tag}):\n{r_run['stderr']}")
    checksum = r_run["stdout"].strip()

    # 4. Template instantiation count via -vtemplates
    r_vtpl = run_measured(vtpl_cmd)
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
        run_measured(tcmd)
        trace_info = parse_ftime_trace(trace_path)

    return {
        "workload": workload_name,
        "strategy": strategy,
        "compiler": compiler,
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


def bench_hotloop(work_dir: Path, runs: int = 3, strategies=None) -> list[dict]:
    results = []
    for strat, mod_name, _ in (strategies or STRATEGIES):
        src_path = work_dir / f"hotloop_{strat}.d"
        src_path.write_text(gen_hotloop_workload(strat, mod_name))

        for compiler, opt_label, flags in [
            ("dmd", "O0",  ["dmd", "-i", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]),
            ("dmd", "opt", ["dmd", "-i", "-O", "-inline", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]),
            ("ldc", "O0",  ["ldc2", "-i", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]),
            ("ldc", "opt", ["ldc2", "-i", "-O2", f"-I{SRC_DIR}", f"-I{STRAT_DIR}"]),
        ]:
            bin_path = work_dir / f"hotloop_{strat}_{compiler}_{opt_label}.bin"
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
    args = parser.parse_args()

    args.work_dir.mkdir(parents=True, exist_ok=True)
    only_set = {s.strip() for s in args.only.split(",") if s.strip()}
    active_strategies = [s for s in STRATEGIES if (not only_set or s[0] in only_set)]

    workloads = [
        ("ecs_25",      lambda s, m: gen_ecs_name_workload(25, s, m),      False),
        ("ecs_100",     lambda s, m: gen_ecs_name_workload(100, s, m),     False),
        ("ecs_250",     lambda s, m: gen_ecs_name_workload(250, s, m),     False),
        ("sparse_wide", lambda s, m: gen_sparse_wide_workload(60, s, m),   False),
        ("type_100",    lambda s, m: gen_type_workload(100, s, m),         True),
    ]

    compile_results = []
    for wl_name, gen_fn, requires_type in workloads:
        expected_checksum = None
        for strat, mod_name, sym_pat in active_strategies:
            if requires_type and strat == "std_flatten":
                continue
            src_path = args.work_dir / f"{wl_name}_{strat}.d"
            src_path.write_text(gen_fn(strat, mod_name))

            for compiler in ("dmd", "ldc"):
                collect_trace = (wl_name == "ecs_100")
                res = bench_compile_cell(
                    compiler=compiler,
                    workload_name=wl_name,
                    strategy=strat,
                    sym_pat=sym_pat,
                    src_path=src_path,
                    work_dir=args.work_dir,
                    runs=args.runs,
                    collect_trace=collect_trace,
                )
                if expected_checksum is None:
                    expected_checksum = res["checksum"]
                elif res["checksum"] != expected_checksum:
                    raise AssertionError(
                        f"Checksum mismatch on {wl_name}/{strat}/{compiler}: "
                        f"got {res['checksum']}, expected {expected_checksum}"
                    )
                compile_results.append(res)
                print(
                    f"[{wl_name:11s}] [{compiler:3s}] {strat:18s} | "
                    f"{res['compile_ms_median']:6.1f} ms | {res['peak_rss_mb']:5.1f} MB | "
                    f"tpl={res['vtpl_unique']:5d} | .o={res['obj_kb']:6.1f} KB | "
                    f"syms(o/b)={res['obj_strat_syms']:4d}/{res['bin_strat_syms']:4d}",
                    flush=True,
                )

    print("\n--- Running runtime hot-loop benchmark (O0 vs opt) ---", flush=True)
    hotloop_results = bench_hotloop(args.work_dir, runs=args.runs, strategies=active_strategies)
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
