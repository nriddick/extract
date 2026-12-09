#!/usr/bin/env python3
"""
Compile-failure diagnostic regression test suite for `extract`.

`__traits(compiles, ...)` only proves that a call fails to compile—not that the
library's intended `static assert` message was printed instead of an internal
CTFE error (such as `cannot index null array 'null'`).

This script compiles targeted failing snippets with `-o-` on every available
compiler (`dmd`, `ldc2`) and asserts that:
  1. Compilation fails (non-zero exit code).
  2. Every expected diagnostic substring appears in stderr/stdout.
  3. No forbidden internal-error substring (`cannot index null array`,
     `array index`, `out of bounds`) appears.
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC_DIR = ROOT / "source"
TESTS_DIR = ROOT / "tests"

FORBIDDEN = [
    "cannot index null array",
    "array index",
    "out of bounds",
]

PREAMBLE = """\
import extract;
import fixtures;

struct Vec { float x = 1; }
struct One { Vec pos; int id = 7; }
struct TwoConst { const Vec a; const Vec b; }
struct TwoInts { int a = 1; int b = 2; }
struct OpDispBox {
    int realField = 1;
    int opDispatch(string s)() if (s == "dyn") { return 42; }
}
float len2(Vec v) { return v.x * v.x; }
template isBool(T) { enum isBool = is(T == bool); }
template isInt(T) { enum isInt = is(T == int); }
void onlyDouble(ref double d) { d += 1; }
void onlyShort(ref short s) { s += 1; }
void ovFn(ref double d) { d += 1; }
void ovFn(ref short s) { s += 1; }
void tplOnlyDouble(T)(ref T x) if (is(T == double)) { x += 1; }
"""

CASES: list[tuple[str, str, list[str]]] = [
    (
        "missing_name",
        'void f() { One x; auto v = x.Extract!"nope"; }',
        ["One has no member named `nope`"],
    ),
    (
        "ambiguous_name",
        'struct A { int k; } struct B { int k; } struct AB { A a; B b; } void f() { AB x; auto v = x.Extract!"k"; }',
        ["`k` is ambiguous in AB:", ".a.k", ".b.k"],
    ),
    (
        "missing_name_opdispatch",
        'void f() { OpDispBox x; auto v = x.Extract!"missing"; }',
        ["OpDispBox has no member named `missing`"],
    ),
    (
        "non_callable_named_member",
        'void f() { One x; x.Extract!"id"(3); }',
        ["hasAnyCallable!T"],
    ),
    (
        "non_callable_field_on_callable_type",
        'void f() { Player p; p.Extract!"hp"(3); }',
        ["mayBeCallableName!(T, name)"],
    ),
    (
        "wrong_args_to_callable_method",
        'void f() { Player p; p.Extract!"damage"("bad"); }',
        ["`damage` found in Player at:", ".health.damage", "but none are callable with argument types (string)"],
    ),
    (
        "missing_callable_member",
        'void f() { OpDispBox x; x.Extract!"noSuchFn"(3); }',
        ["OpDispBox has no callable member named `noSuchFn`"],
    ),
    (
        "missing_qualified_type",
        "void f() { One x; auto v = x.Extract!(const Vec); }",
        ["One has no nested member of type `const(Vec)`"],
    ),
    (
        "ambiguous_qualified_type",
        "void f() { TwoConst x; auto v = x.Extract!(const Vec); }",
        ["type `const(Vec)` is ambiguous in TwoConst:", ".a", ".b"],
    ),
    (
        "missing_predicate",
        "void f() { One x; auto v = x.Extract!isBool; }",
        ["One has no nested field matching predicate `isBool`"],
    ),
    (
        "ambiguous_predicate",
        "void f() { TwoInts x; auto v = x.Extract!isInt; }",
        ["predicate `isInt` is ambiguous in TwoInts:", ".a", ".b"],
    ),
    (
        "free_function_passed_to_extract",
        "void f() { One x; auto v = x.Extract!len2; }",
        ["expects a compile-time predicate template", "did you mean `Apply!len2`"],
    ),
    (
        "private_field_cross_module",
        'void f() { Vault v; auto s = v.Extract!"secret"; }',
        ["Vault has no member named `secret`"],
    ),
    (
        "apply_template_no_match",
        "void f() { One x; x.Apply!tplOnlyDouble(); }",
        ["cannot apply template `tplOnlyDouble` to any component of One"],
    ),
    (
        "apply_overload_no_match",
        "void f() { One x; x.Apply!ovFn(); }",
        ["no overload of `ovFn` matches One"],
    ),
]


def run_case(compiler: str, tmpdir: Path, name: str, snippet: str, expected: list[str]) -> str | None:
    src = tmpdir / f"diag_{name}.d"
    src.write_text(PREAMBLE + "\n" + snippet + "\n", encoding="utf-8")
    cmd = [compiler, "-o-", f"-I{SRC_DIR}", f"-I{TESTS_DIR}", str(src)]
    res = subprocess.run(cmd, capture_output=True, text=True)
    output = (res.stdout or "") + "\n" + (res.stderr or "")
    if res.returncode == 0:
        return f"[{compiler}] {name}: unexpectedly succeeded!"
    for bad in FORBIDDEN:
        if bad in output:
            return f"[{compiler}] {name}: found forbidden internal error {bad!r}\n--- output ---\n{output}"
    for want in expected:
        if want not in output:
            return f"[{compiler}] {name}: missing expected text {want!r}\n--- output ---\n{output}"
    return None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--compilers", nargs="*", default=["dmd", "ldc2"])
    args = ap.parse_args()

    compilers = [c for c in args.compilers if shutil.which(c)]
    if not compilers:
        print("No D compiler found on PATH.", file=sys.stderr)
        return 1

    failures: list[str] = []
    with tempfile.TemporaryDirectory(prefix="extract_diag_") as td:
        tmpdir = Path(td)
        for comp in compilers:
            for name, snippet, expected in CASES:
                err = run_case(comp, tmpdir, name, snippet, expected)
                if err:
                    failures.append(err)
                    print(f"FAIL [{comp}] {name}")
                else:
                    print(f"PASS [{comp}] {name}")

    if failures:
        print("\n=== DIAGNOSTIC TEST FAILURES ===", file=sys.stderr)
        for f in failures:
            print(f, file=sys.stderr)
        return 1

    print(f"\nALL {len(CASES) * len(compilers)} DIAGNOSTIC CHECKS PASSED ({', '.join(compilers)})!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
