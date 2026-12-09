<img src="assets/icon.svg" width="64" height="64" alt="">

# extract

Zero-import recursive member extraction, alias-based system dispatch, and data-oriented ECS layout tools for D (tested on DMD 2.112–2.114+ and LDC 1.42–1.43+, `@safe`, `pure`, `nothrow`, `@nogc`, `-preview=dip1000`, `-preview=bitfields`, and `-betterC`).

---

## Overview

`extract` resolves nested members, components, properties, and methods across arbitrary aggregate hierarchies at compile time—compiling down to identical machine instructions as direct field access.

```d
import extract;
import ecs;

// Name, exact-type, and predicate extraction (LHS, RHS, &addr, rvalues, qualifiers)
entity.Extract!"pos" = Vec3(1, 2, 3);
entity.Extract!Position.pos.x += 5.0f;
entity.Extract!(byUDA!PrimaryTag) = Vec3(0, 0, 0);

// Member function forwarding (overloads, templates, default args, @property setters)
entity.Extract!"damage"(20, 5);
entity.Extract!"doubled" = 100;

// Optional / multi-match extraction
if (auto s = entity.tryExtract!Shield) s.value -= 10;
foreach (ref w; boss.ExtractAll!Weapon) w.ammo += 5;
boss.ExtractAll!(byUDA!NetSync).each!((ref f) { /* heterogeneous types */ });

// Alias-based UFCS & multi-component system dispatch
void integrate(ref Position p, in Velocity v, float dt) { p.pos += v.vel * dt; }
entity.Apply!integrate(dt);
entity.tryApply!integrate(dt); // compile-time no-op if components missing

// Unified execution across AoS slices, Clustered SoA, AoSoA chunks, and mixed worlds
players.ApplyEach!integrate(dt);
dispatchSystem!integrate(aosPlayers[], soaEnemies, staticProps[], boss)(dt);
```

### Repository Layout

- `source/extract.d` — Core zero-import hybrid engine (`Extract`, `tryExtract`, `ExtractAll`, `each`, `Apply`, `tryApply`, `hasExtract`, `hasApply`, `extractPath`, `byUDA`)
- `source/ecs.d` — Data-oriented ECS companion (`componentByteRange`, `systemFootprint`, `fitsInCacheLine`, `formatFootprint`, `SuggestClusters`, `SoA`, `ChunkedSoA`, `SparseColumn`, `ApplyEach`, `dispatchSystem`, `joinSparse`)
- `tests/` — Correctness, visibility, null-safety, and compile-failure diagnostic suites (`test_extract.d`, `test_ecs.d`, `test_betterc.d`, `test_diagnostics.py`, `fixtures.d`)
- `bench/` — Cross-platform (POSIX & Windows) compile-time/RAM/bloat bake-off & front-end sweeps (`run_bench.py`, `strategies/`) and runtime DOD progression benchmark (`bench_dod.d`)

---

## Search, Ranking & Safety Rules

- **Candidates**: `public` / `export` instance fields (including `std.typecons.Tuple` / variadic `AliasSeq` fields via `.tupleof[i]`), `alias this` projections (field or `@property`/method), 0-argument non-field members (`@property`, 0-arg methods, aliases, enums, static variables), `opDispatch` fallbacks, and callable member functions when arguments are passed (`Extract!"fn"(args...)`).
- **Traversed containers**: value `struct`s and `union`s, single pointers (`T*` to aggregates), `class` hierarchies (including base classes and shadowed base fields), and `interface` references. Cycle tracking engages automatically on pointer, class, interface, and non-field `alias this` hops.
- **Not traversed**: arrays, slices, associative arrays, and double pointers (`T**`).
- **Visibility**: non-`public` / non-`export` fields (`private`, `package`, `protected`) are skipped during indexing—they are neither candidates nor searched through, and never shadow or tie with accessible `public` members.
- **Ranking & ties** (same shallowest-wins tie rule as Go's promoted fields on embedded structs):
  - **By name**: direct member (`0`) < value `alias this` (`+1`) < value `struct`/`union` hop (`+2`) < nullable pointer/class/interface hop (`+3`) < two value-struct hops (`+4`). Moving a component behind a hot/cold pointer (`ColdBlob*`) therefore never creates a tie with an inline value field.
  - **By type**: `<self>` (`0`) < `(*obj)` / `alias this` (`1`) < direct field (`2`) < dereferenced pointee `(*obj.p)` (`3`) < value-struct child (`+2`) < pointer/class/interface child (`+3`). Unqualified `Target` matches ignoring field qualifiers; qualified `Target` (`const Vec3`) requires an exact qualifier match.
  - **Ambiguity**: any tie at the nearest depth is a compile-time error listing all tied candidate paths.
- **Null pointers & class references**: plain `Extract` dereferences pointer/class hops directly (faulting if `null`, identical to writing `obj.cold.gold`). `tryExtract` and `tryApply` automatically guard every dereferenced pointer/class/interface hop along the path—returning `null` / `false` safely when any intermediate hop is `null`, with **zero runtime checks emitted** for value-only paths.

---

## Implementation Strategy Evaluation

We benchmarked 6 strategies across DMD 2.114 (`-O -inline`) and LDC 1.43 (`-O2`) on synthetic ECS workloads (25 / 100 / 250 archetypes × 10 queries, wide diamond structs, and type-based extraction):

| Strategy | Mechanism | `ecs_100` DMD (ms / MB / tpl / `.o`) | `ecs_100` LDC (ms / MB / linked syms) | Verdict |
|---|---|---:|---:|---|
| `manual` | Direct `e.a.b.pos` | 213 ms / 65 MB / 226 / 533 KB | 809 ms / 150 MB / 0 | Baseline floor |
| `direct_ctfe` *(v1)* | Per-`(T, name, Visited)` CTFE fn templates | 6,135 ms / 3,966 MB / 49,473 / 22.7 MB | 15,682 ms / 4,145 MB / 2 *(42k in `.o`)* | **Avoid:** breaks sharing & leaks dead CTFE functions |
| `pure_tpl_nomixin` | Pure recursive templates + `.tupleof[i]` `followPath` | 2,043 ms / 519 MB / 17,499 / 1.48 MB | 1,743 ms / 624 MB / 2 | **Avoid:** nested calls hit 5× DMD codegen cliff (10.9s at N=250) |
| `pure_tpl_mixin` | Memoized relative templates + dot string mixin | 848 ms / 466 MB / 16,284 / 994 KB | 1,494 ms / 609 MB / 2 | **Best only for sparse queries on huge (~80+ leaf) diamond structs** |
| `std_flatten` | `std.traits` + recursive CTFE `flatten` | 641 ms / 212 MB / 4,837 / 1.00 MB | 1,271 ms / 300 MB / 2 | Fast, but Phobos dep, +71% templates vs zero-leak, no `-betterC`/types |
| `indexed_zero_leak` | Zero-import memoized `RelIndex` in `enum` lambda | 640 ms / 198 MB / 2,829 / 1.02 MB | 1,282 ms / 292 MB / 2 | Fastest struct-only reference floor |
| **`extract.d` *(v3 scoped hybrid)*** | Memoized `RelIndex` + pre-ranked `NameScope`/`TypeScope` + full D support | **738 ms / 293 MB / 2,336 / 1.04 MB** | **1,477 ms / 399 MB / 2** | **Winner:** O(1) zero-CTFE happy-path lookups; full feature set |

### Front-End Scaling Sweeps (DMD 2.114 `-o-`, Before vs. After Issue #1 Optimizations)

| Workload | `manual` | Before (`b26b0dd` / `dc8a8c7` rw) | **Current `extract.d`** | Improvement |
|---|---:|---:|---:|---:|
| 16 roots (13 structs ea.), 52 names/root (832 lookups) | 0.05 s / 35 MB | 0.31 s / 218 MB | **0.23 s / 182 MB** | 1.4× faster · −17% RAM |
| 16 chains of 32 nested structs, all 128 names/root | 0.14 s / 80 MB | 1.36 s / 864 MB | **0.77 s / 552 MB** | **1.8× faster · −36% RAM** |
| 4 flat structs of 2,048 `float` fields, 64 lookups/root | 3.14 s / 4,184 MB | 6.90 s / 9,251 MB | **4.15 s / 4,685 MB** | **1.7× faster · −49% RAM (−4.6 GB)** |
| 256 thin roots over 1 shared tree, 52 names/root (13,312 reads) | 0.08 s / 47 MB | 2.92 s / 1,704 MB | **1.18 s / 709 MB** | **2.5× faster · −58% RAM (−995 MB)** |
| 256 thin roots, 8 reads + 1 write/fn (3,328 writes) | 0.12 s / 71 MB | 4.00 s / 2,248 MB | **1.56 s / 997 MB** | **2.6× faster · −56% RAM (−1.25 GB)** |
| 256 archetypes × 12 of 64 components, 48 names/root (12,288 reads) | 0.12 s / 92 MB | 2.76 s / 1,675 MB | **1.33 s / 860 MB** | **2.1× faster · −49% RAM (−815 MB)** |
| 256 archetypes × 12 fns, 8 reads + 1 write/fn (3,072 writes) | 0.16 s / 111 MB | 3.76 s / 2,204 MB | **1.69 s / 1,126 MB** | **2.2× faster · −49% RAM (−1.08 GB)** |
| 256 archetypes × 12 component types (`Extract!Comp`) | 0.12 s / 88 MB | 1.02 s / 668 MB | **0.82 s / 538 MB** | **1.2× faster · −19% RAM** |

### Key Compiler Lessons
1. **Immediately-invoked `enum` lambdas (`enum X = () { ... }();`) eliminate CTFE symbol bloat:** Unlike CTFE function templates (which DMD and LDC emit into `.o` files), `enum` lambdas produce zero object-file symbols and work cleanly under `-betterC`.
2. **Pre-ranked `NameScope!U` / `TypeScope!U` structs eliminate per-lookup CTFE:** Ranking `RelIndex!U` once per unqualified root using a single unified O(1)-sampled open-addressing hash table (identical in normal D and `-betterC`, zero `core.internal.newaa` dependency) into `enum n_<name> = "obj.path";` / `enum t_<mangle> = "obj.path";` lets `__traits(hasMember)` / `__traits(getMember)` resolve every successful lookup in O(1) via the compiler's own symbol table—zero `resolveName` templates and zero CTFE per lookup.
3. **Split 0-arg and constrained N-arg `Extract` overloads for fast assignments:** D's property-assignment rewrite speculatively probes `Extract!"f"(e, v)` on every `e.Extract!"f" = v`. Constraining the N-arg call-forwarding overload on `hasAnyCallable!T && mayBeCallableName!(T, name)` short-circuits plain data fields without instantiating the N-arg overload or running `resolveCall`, making writes as fast as reads while preserving `@property` setter rewrites (`co.Extract!"doubled" = 100`) and rejecting invalid `x.Extract!"id"(3)` calls.
4. **Iterate `static foreach (i, alias f; T.tupleof)` instead of `T.tupleof[i]`:** Indexing `T.tupleof[i]` rebuilds the field tuple on every access (O(fields²)); switching to `alias f` plus preallocated CTFE arrays cut 2,048-field compile RAM overhead by ~10×.
5. **Never put `Visited...` on acyclic value structs:** Value structs/unions cannot form cycles in D. Keeping `Visited` empty until crossing a pointer/class/interface preserves 100% index sharing for shared components (`Transform`, `Position`, `Vec3`) across all archetypes.
6. **Single-line string mixins beat recursive no-mixin accessors:** `mixin("obj" ~ path)` produces half the symbols, 33% smaller `.o` files, and 3.7× faster DMD compiles at N=250 than recursive `followPath!(i0, i1, i2)`.
7. **Use `ldc2 --linkonce-templates` on large LDC builds:** Without it, LDC emits every instantiated `Extract` wrapper into `.o` even when fully inlined (`ecs256_48` with 12,288 lookups: `5,043 KB` `.o`, `7.14 s`). Passing `--linkonce-templates` eliminates all 12,288 wrappers before writing `.o`—matching `manual`'s exact `995.8 KB` `.o` (`0` `Extract` symbols) and cutting build time to `4.47 s`.
8. **Runtime overhead is 0% when optimized:** A 20.5M-update hot loop matches `manual` identically on LDC `-O2` (`20.39 ms` vs `20.40 ms`) and DMD `-O -inline` (`30.53 ms` vs `30.48 ms`), and LDC `-O0` honors `pragma(inline, true)` (`alwaysinline`).

---

## Data-Oriented Refactoring Ladder (AoS → Clustered → SoA → AoSoA & Sparse)

Naively using `Extract` encourages **Array of Structs (AoS)** entities (`Entity[]`). That is ideal while prototyping, and becomes memory-bandwidth bound once entities grow to hundreds of bytes while hot systems only read 16–32 bytes per tick.

Because call sites express **component requirements** (`e.Extract!Position`, `e.Apply!integrate(dt)`, `pool.ApplyEach!integrate(dt)`) rather than hardcoded field paths, **you can refactor memory layout incrementally with virtually zero call-site churn**:

### Step 1: Proactive Hot/Cold Clustering Inside AoS
Group fields by **co-access frequency**, not OOP hierarchy. Place frequently co-accessed components in a contiguous hot prefix struct (e.g. `struct Kinematics { Position; Velocity; }` at offset `0`) and push cold fields (`Inventory`, `DialogueState`, debug metadata) to the tail.
- **Module support:** Moving fields between nested structs requires no call-site edits. Guard against layout regressions at compile time:
  ```d
  static assert(fitsInCacheLine!(Player, integrate, float));
  pragma(msg, formatFootprint!(Player, integrate, float));
  ```
- **Proactive clustering tool:** Use `SuggestClusters!(Entity, sys1, sys2, ...)` / `suggestClustersReport` to inspect all system parameter sets at compile time and see exact co-access groups, cold fields, and orthogonal hot systems.

### Step 2: Hot / Cold Split AoS
Even after clustering at offset `0`, a 488 B struct still has a 488 B stride across DRAM. Move cold components into `struct ColdBlob` behind a pointer (`ColdBlob* cold;`) or a parallel cold array.
- **Module support:** `Extract` dereferences single pointers transparently, so cold-path code (`e.Extract!Inventory`, `e.Apply!openLoot`) keeps compiling unchanged while hot sweeps shrink from ~488 B/entity to ~40 B/entity.

### Step 3: Clustered `SoA!Entity` (Swap Container, Keep Systems)
When *multiple* hot systems touch *different* subsets of an entity (physics touches `Kinematics`, rendering touches `Transform + RenderMesh`, combat touches `Health + Shield`), no single AoS layout keeps every pass dense. Replace `Entity[]` with `SoA!Entity`:
- **Struct composition becomes your clustering knob:** Each top-level field of `Entity` becomes one contiguous column.
  - Group `Position` + `Velocity` in a top-level `Kinematics` cluster → **1 contiguous 24 B column** (1 pointer hoisted, 1 cache line on random lookup).
  - Put `Position` and `Velocity` directly at top level → **2 separate 12 B columns**.
- **Module support:** `players.ApplyEach!integrate(dt)` automatically hoists *only* the touched column pointers outside the loop (sharing one pointer when co-clustered), while cold/ad-hoc code (`players[i].Extract!Inventory`, `players[i].Apply!heal()`) keeps working via `RowRef`.

### Step 4: AoSoA (`ChunkedSoA!(HotCluster, 8)`) vs. Full Scalar SIMD SoA
- **Full scalar-column `SoA`** (`6 × float[]`) unlocks 8-wide AVX2 (`vmulps`/`vaddps %ymm`), **but** streams 6 separate arrays concurrently (competing for hardware prefetch streams and TLB entries) and faults 6 distant cache lines on random lookup.
- **`ChunkedSoA!(HotCluster, W)` (AoSoA)** packs `W` entities (e.g. `W = 8` for 256-bit AVX2) of a **hot cluster** (`SimdKin`: 24 B/entity → 192 B per 32-byte-aligned chunk) into one contiguous stream of `float[8]` lanes. Keep cold fields in a separate `SoA` or `ColdBlob[]` so chunks stay tight. LLVM unrolls the constant-trip-count `0 .. W` lane loop into pure aligned AVX2 with **zero runtime alias checks**—outperforming 6-column SIMD `SoA` by **2.3×** sequentially while cutting random lookup latency by **34%**.

### Step 5: Sparse Side-Tables (`SparseColumn!Component`) for Rare Components
For optional/rare components (e.g., `PoisonEffect`, `BossShield`, `Selected`), avoid paying a full N-element dense slot and branch-scanning inactive entities. Store them in `SparseColumn!Component` (packed `dense[]` + `entities[]` + O(1) `uint` sparse index) and join against any dense pool (`Entity[]`, `SoA!Entity`, or `ChunkedSoA`) via curried `joinSparse`:
```d
joinSparse!tickPoison(players, poisons)(dt);
joinSparse!tickPoisonShield(players, poisons, shields)(dt); // drives from smallest sparse column
```

### Measured Progression (1,000,000 Entities, LDC 1.43 `-O3 -mcpu=native`, 3-run median)

| Step | Hot Layout | Sequential 20M Updates | Random 4M Lookups |
|---|---|---:|---:|
| 1. Naive Bloated AoS | 488 B/entity, 2 cache lines/entity | 223.3 ms *(1.0×)* | 41.4 ms *(1.0×)* |
| 2. Reordered AoS | 488 B/entity, 1 cache line/entity | 99.5 ms *(2.2×)* | 31.8 ms *(1.3×)* |
| 3. Hot/Cold Split AoS | 40 B hot + `ColdBlob*` | 35.2 ms *(6.3×)* | 21.5 ms *(1.9×)* |
| 4. Clustered `SoA!Entity` | `Kinematics[]` 24 B (1 stream) | 16.7 ms *(13.4×)* | **6.8 ms *(6.1×)*** |
| 5. Pure Component `SoA` | `Position[]` 12 B + `Velocity[]` 12 B | 13.3 ms *(16.8×)* | 8.1 ms *(5.1×)* |
| 6. 6-Col Scalar SIMD `SoA` | `6 × float[]` (8-wide AVX2, 6 streams) | 9.8 ms *(22.8×)* | 15.6 ms *(2.7× — 6 lines)* |
| 7. **AoSoA 8-Wide (`ChunkedSoA!(SimdKin, 8)`)** | **192 B aligned chunks (1 AVX2 stream)** | **4.3 ms *(51.9×)*** | 10.3 ms *(4.0× — 3 adj. lines)* |

### Sparse Side-Table vs. Dense Branch-Guarded Scan (1,000,000 Entities × 40 Ticks)

Comparing a dense `bool active + PoisonEffect` column scanned across all 1M entities vs. `SparseColumn!PoisonEffect` joined with `SoA!ClusteredEnt` via `joinSparse!tickPoison` (pseudo-random active entity IDs, exact checksum verified):

| Active Density | Active Entities | Dense Scan | `SparseColumn` + `joinSparse` | Speedup | Poison Storage (Dense → Sparse) |
|---:|---:|---:|---:|---:|---:|
| **1%** | 10,000 | 13.30 ms | **0.56 ms** | **23.8×** | 16.0 MB → **4.2 MB** |
| **5%** | 50,000 | 20.60 ms | **3.00 ms** | **6.9×** | 16.0 MB → **4.8 MB** |
| **20%** | 200,000 | 51.25 ms | **11.91 ms** | **4.3×** | 16.0 MB → **7.2 MB** |
| **50%** | 500,000 | 111.97 ms | **27.69 ms** | **4.0×** | 16.0 MB → **12.0 MB** |

Even at 20–50% random density, `SparseColumn` avoids the unpredictable `if (active)` branch mispredictions that stall the dense scan while keeping `Health[]` (8 MB) resident in L3. Use dense storage once components are near-universal (>75% or branchless/unconditional).

### Compile-Time Co-Access Cluster Analysis (`suggestClustersReport`)

```text
Cluster analysis for NaiveAoS (488B total: 96B hot, 388B cold):
  [HOT Cluster #1] {position} (12B) <- systems: [integrate, sysRender]
  [HOT Cluster #2] {velocity} (12B) <- systems: [integrate]
  [HOT Cluster #3] {mesh} (64B) <- systems: [sysRender]
  [HOT Cluster #4] {health} (8B) <- systems: [sysCombat]
  [COLD] {inventory, dialogue} (388B)
  Recommendation: Use SoA!NaiveAoS grouped by the HOT clusters above (orthogonal hot systems detected).
```

*(Run `bench/bench_dod.d` to reproduce all numbers and reports locally.)*

---

## Running Tests & Benchmarks

```bash
# Core correctness suite (DMD / LDC + dip1000 + bitfields)
dmd -i -Isource -Itests -preview=dip1000 -preview=bitfields -version=TestBitfields -O -inline -run tests/test_extract.d
ldc2 -i -Isource -Itests --preview=dip1000 --preview=bitfields --d-version=TestBitfields -O2 -run tests/test_extract.d

# ECS, Apply, ExtractAll, SoA, ChunkedSoA, SparseColumn, SuggestClusters (incl. -betterC)
dmd -i -Isource -preview=dip1000 -O -inline -run tests/test_ecs.d
dmd -betterC -O -inline -Isource -run tests/test_ecs.d
ldc2 --betterC -O2 -Isource -run tests/test_ecs.d

# Compile-failure diagnostic message suite (verifies exact error text on DMD & LDC)
python3 tests/test_diagnostics.py

# Compile-time strategy bake-off, front-end sweeps & DOD runtime progression benchmark
python3 bench/run_bench.py --work-dir /tmp/extract_bench --out-json /tmp/extract_bench/results.json
python3 bench/run_bench.py --suite sweeps --only manual,extract_hybrid --frontend-only --work-dir /tmp/extract_sweeps --out-json /tmp/extract_sweeps/results.json
ldc2 -i -O3 -mcpu=native -Isource -run bench/bench_dod.d
```

---

## License

Distributed under the [Boost Software License 1.0](LICENSE) (`BSL-1.0`).
