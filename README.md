# extract

Zero-import recursive member extraction, alias-based system dispatch, and data-oriented ECS layout tools for D (tested on DMD 2.112–2.114+ and LDC 1.42–1.43+, `@safe`, `pure`, `nothrow`, `@nogc`, `-preview=dip1000`, `-preview=bitfields`, and `-betterC`).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/compilation_performance_dark.png">
  <source media="(prefers-color-scheme: light)" srcset="assets/compilation_performance_light.png">
  <img alt="Compilation performance: manual vs. Extract across DMD 2.114 and LDC 1.43" src="assets/compilation_performance_dark.png" width="760">
</picture>

---

## Overview

`extract` resolves nested members, components, properties, and methods across arbitrary aggregate hierarchies at compile time—compiling down to identical machine instructions as direct field access.

Given a set of components, UDAs, and entity layouts:

```d
import extract;
import ecs;

// UDAs matched by byUDA!Attr
struct PrimarySpawn {}
struct NetSync {}

struct Vec3     { float x = 0, y = 0, z = 0; }
struct Position { @NetSync Vec3 pos; }
struct Velocity { Vec3 vel; }
struct Shield   { int value = 50; }
struct Weapon   { int ammo = 10; }

struct Health
{
    @NetSync int hp = 100;
    private int _cap = 100;

    void damage(int amount, int pierce = 0) { hp -= (amount + pierce); }
    @property int maxHp() const { return _cap; }
    @property void maxHp(int v) { _cap = v; if (hp > v) hp = v; }
}

struct Player
{
    Position position;
    Velocity velocity;
    Health health;
    Shield* shield;                   // nullable hot/cold hop
    @PrimarySpawn Vec3 spawnPoint;
}

struct Enemy      { Position position; Velocity velocity; Health health; }
struct Bullet     { Position position; Velocity velocity; }
struct StaticProp { Position position; } // lacks Velocity -> skipped by integrate
struct Boss
{
    Position position;
    Velocity velocity;
    Health health;
    Weapon leftArm, rightArm;         // two Weapons -> matched by ExtractAll!Weapon
    @NetSync ubyte phase = 1;
}
```

Extraction, method forwarding, multi-match iteration, and heterogeneous system dispatch compile down to direct member accesses:

```d
// Name, exact-type, and UDA extraction (LHS, RHS, &addr, rvalues, qualifiers)
player.Extract!"pos" = Vec3(1, 2, 3);              // -> player.position.pos
player.Extract!Position.pos.x += 5.0f;             // -> player.position.pos.x
player.Extract!(byUDA!PrimarySpawn) = Vec3(0,1,0); // -> player.spawnPoint

// Member function & @property forwarding (overloads, templates, default args)
player.Extract!"damage"(20, 5);                    // -> player.health.damage(20, 5)
player.Extract!"damage"(10);                       // -> player.health.damage(10) (default pierce = 0)
player.Extract!"maxHp" = 150;                      // -> player.health.maxHp(150) (@property setter)

// Optional extraction (null-safe on pointer/class hops; returns null if absent)
if (auto s = player.tryExtract!Shield)             // checks player.shield !is null automatically
    s.value -= 10;

// Multi-match: homogeneous foreach + heterogeneous compile-time unroll via .each!
foreach (ref w; boss.ExtractAll!Weapon)            // visits boss.leftArm, boss.rightArm
    w.ammo += 5;

ubyte[64] packet;
size_t cursor = 0;
boss.ExtractAll!(byUDA!NetSync).each!((ref field) {
    // Unrolled via static foreach (shallowest-first): ubyte phase, Vec3 pos, int hp
    enum n = typeof(field).sizeof;
    packet[cursor .. cursor + n] = (cast(const(ubyte)*) &field)[0 .. n];
    cursor += n;
});

// Alias-based UFCS & multi-component system dispatch
void integrate(ref Position p, in Velocity v, float dt)
{
    p.pos.x += v.vel.x * dt;
    p.pos.y += v.vel.y * dt;
    p.pos.z += v.vel.z * dt;
}

player.Apply!integrate(dt);                        // -> integrate(player.position, player.velocity, dt)
prop.tryApply!integrate(dt);                       // StaticProp lacks Velocity -> compile-time no-op (false)

// Unified dispatch across mixed storage layouts (unrolled per pool at compile time)
Player[]               aosPlayers;                 // AoS slice     -> ApplyEach loops elements in place
SoA!Enemy              soaEnemies;                 // Clustered SoA -> ApplyEach hoists only Position/Velocity columns
ChunkedSoA!(Bullet, 8) simdBullets;                // AoSoA chunks  -> ApplyEach runs 8-lane SIMD chunk loops
StaticProp[]           staticProps;                // no Velocity   -> hasApply is false, skipped (0 code emitted)
Boss                   boss;                       // single struct -> invokes boss.Apply!integrate(dt) once

aosPlayers.ApplyEach!integrate(dt);
dispatchSystem!integrate(aosPlayers, soaEnemies, simdBullets, staticProps, boss)(dt);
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

## Compilation Performance

Single-TU object compilation (`-c -Isource`, header-only) sweeping `manual` direct field paths (`e.tr.position.pos.px`) against `Extract` on **DMD 2.114.0** and **LDC 1.43.0** (LLVM 22.1.8) across fast/debug (`-c`, unoptimized with assertions & bounds checks enabled) and optimized (`dmd -c -O -inline -release`, `ldc2 -c -O2 -release`, and `ldc2 -c -O2 -release --linkonce-templates`) profiles:

| Workload | Compiler & Profile | Wall Time (`manual → Extract`) | Peak Memory (`manual → Extract`) | Object Size (`manual → Extract`) |
|---|---|---:|---:|---:|
| **`ecs_25`** *(25 arch × 10 name R/W)* | DMD fast (`-c`) | 41 → 132 ms *(3.2×)* | 30 → 94 MB *(+65 MB)* | 168 → 281 KB *(+68%)* |
| | DMD opt (`-O -inline -release`) | 51 → 162 ms *(3.2×)* | 32 → 98 MB *(+66 MB)* | 163 → 272 KB *(+67%)* |
| | LDC fast (`-c`) | 71 → 182 ms *(2.6×)* | 99 → 177 MB *(+78 MB)* | 171 → 257 KB *(+51%)* |
| | LDC opt (`-O2 -release`) | 243 → 394 ms *(1.6×)* | 113 → 190 MB *(+77 MB)* | 130 → 212 KB *(+63%)* |
| | LDC opt + `--linkonce-templates` | 243 → 344 ms *(1.4×)* | 113 → 189 MB *(+76 MB)* | 130 → **130 KB** *(0%)* |
| **`ecs_100`** *(100 arch × 10 name R/W)* | DMD fast (`-c`) | 81 → 414 ms *(5.1×)* | 56 → 280 MB *(+224 MB)* | 551 → 1,005 KB *(+82%)* |
| | DMD opt (`-O -inline -release`) | 212 → 738 ms *(3.5×)* | 65 → 301 MB *(+236 MB)* | 533 → 967 KB *(+81%)* |
| | LDC fast (`-c`) | 173 → 557 ms *(3.2×)* | 134 → 396 MB *(+262 MB)* | 577 → 923 KB *(+60%)* |
| | LDC opt (`-O2 -release`) | 799 → 1,366 ms *(1.7×)* | 150 → 407 MB *(+258 MB)* | 422 → 751 KB *(+78%)* |
| | LDC opt + `--linkonce-templates` | 809 → 1,173 ms *(1.5×)* | 150 → 406 MB *(+256 MB)* | 422 → **422 KB** *(0%)* |
| **`ecs_250`** *(250 arch × 10 name R/W)* | DMD fast (`-c`) | 182 → 1,052 ms *(5.8×)* | 108 → 648 MB *(+540 MB)* | 1,321 → 2,462 KB *(+86%)* |
| | DMD opt (`-O -inline -release`) | 889 → 3,126 ms *(3.5×)* | 142 → 776 MB *(+634 MB)* | 1,276 → 2,367 KB *(+85%)* |
| | LDC fast (`-c`) | 395 → 1,315 ms *(3.3×)* | 202 → 831 MB *(+628 MB)* | 1,391 → 2,260 KB *(+63%)* |
| | LDC opt (`-O2 -release`) | 2,013 → 3,419 ms *(1.7×)* | 220 → 840 MB *(+620 MB)* | 1,008 → 1,834 KB *(+82%)* |
| | LDC opt + `--linkonce-templates` | 2,013 → 2,913 ms *(1.4×)* | 219 → 836 MB *(+617 MB)* | 1,008 → **1,008 KB** *(0%)* |
| **`type_100`** *(100 arch × 6 exact-type)* | DMD fast (`-c`) | 61 → 333 ms *(5.5×)* | 42 → 211 MB *(+169 MB)* | 407 → 675 KB *(+66%)* |
| | DMD opt (`-O -inline -release`) | 121 → 455 ms *(3.7×)* | 48 → 223 MB *(+175 MB)* | 392 → 652 KB *(+66%)* |
| | LDC fast (`-c`) | 132 → 435 ms *(3.3×)* | 119 → 317 MB *(+198 MB)* | 436 → 642 KB *(+47%)* |
| | LDC opt (`-O2 -release`) | 586 → 1,002 ms *(1.7×)* | 132 → 329 MB *(+197 MB)* | 316 → 513 KB *(+62%)* |
| | LDC opt + `--linkonce-templates` | 586 → 890 ms *(1.5×)* | 131 → 331 MB *(+200 MB)* | 316 → **316 KB** *(0%)* |
| **`sparse_wide`** *(60 wide depth-5 × 2)* | DMD fast (`-c`) | 71 → 222 ms *(3.1×)* | 35 → 119 MB *(+84 MB)* | 257 → 314 KB *(+22%)* |
| | DMD opt (`-O -inline -release`) | 263 → 415 ms *(1.6×)* | 41 → 125 MB *(+84 MB)* | 252 → 305 KB *(+21%)* |
| | LDC fast (`-c`) | 132 → 294 ms *(2.2×)* | 116 → 217 MB *(+101 MB)* | 339 → 381 KB *(+13%)* |
| | LDC opt (`-O2 -release`) | 879 → 1,062 ms *(1.2×)* | 131 → 231 MB *(+100 MB)* | 216 → 256 KB *(+19%)* |
| | LDC opt + `--linkonce-templates` | 879 → 1,041 ms *(1.2×)* | 131 → 231 MB *(+100 MB)* | 216 → **216 KB** *(0%)* |
| **`ecs256_48`** *(256 arch × 48 name reads)* | DMD fast (`-c`) | 202 → 2,195 ms *(10.9×)* | 112 → 999 MB *(+887 MB)* | 1,182 → 6,584 KB *(+457%)* |
| | DMD opt (`-O -inline -release`) | 2,103 → 4,247 ms *(2.0×)* | 166 → 1,059 MB *(+893 MB)* | 1,264 → 6,597 KB *(+422%)* |
| | LDC fast (`-c`) | 465 → 2,316 ms *(5.0×)* | 227 → 1,247 MB *(+1,020 MB)* | 1,340 → 5,663 KB *(+323%)* |
| | LDC opt (`-O2 -release`) | 2,894 → 7,202 ms *(2.5×)* | 254 → 1,239 MB *(+985 MB)* | 996 → 5,043 KB *(+406%)* |
| | LDC opt + `--linkonce-templates` | 2,903 → 4,522 ms *(1.6×)* | 254 → 1,213 MB *(+959 MB)* | 996 → **996 KB** *(0%)* |

- **Zero `.o` bloat on LDC with `--linkonce-templates`:** Every `LDC opt + --linkonce-templates` row matches `manual` `.o` size **byte-for-byte** (`0` emitted `Extract` symbols) while cutting `-O2` wall time by 14–37% on heavy fan-out (`ecs256_48`: `7.20 s → 4.52 s`, `5,043 KB → 996 KB`). Passing `--linkonce-templates` on unoptimized `ldc2 -c` has the same effect (`ecs_100`: `923 → 577 KB`, matching `manual`; with `-g` DWARF debug info: `1,752 → 920 KB` vs. `manual`'s `917 KB`).
- **Deep nesting & standalone module footprint:** On 16 chains of 32 nested structs (`chain16_32`, 2,048 lookups), backend optimization dominates so `Extract` adds only **1.1×** wall time on both DMD opt (`10.02 → 10.70 s`) and LDC opt `--linkonce-templates` (`6.51 → 7.24 s`, `0%` `.o` delta). Compiling `source/extract.d` standalone produces a `44.3 KB` `.o` on DMD `-c` (`42.8 KB` opt) and `38.8 KB` on LDC `-c` (`32.6 KB` opt).
- **Zero runtime overhead & competing strategies:** In a 20.5M-update hot loop, `Extract` matches `manual` identically on LDC `-O2` (`20.39 ms` vs. `20.40 ms`) and DMD `-O -inline` (`30.53 ms` vs. `30.48 ms`). Alternative implementation strategies (`std_flatten`, `indexed_zero_leak`, `pure_tpl_mixin`, `pure_tpl_nomixin`) remain in `bench/strategies/` for side-by-side comparison via `bench/run_bench.py`.

---

## Key Compiler Lessons

1. **Immediately-invoked `enum` lambdas (`enum X = () { ... }();`) eliminate CTFE symbol bloat:** Unlike CTFE function templates (which DMD and LDC emit into `.o` files), `enum` lambdas produce zero object-file symbols and work cleanly under `-betterC`.
2. **Pre-ranked `NameScope!U` / `TypeScope!U` structs eliminate per-lookup CTFE:** Ranking `RelIndex!U` once per unqualified root using a single unified O(1)-sampled open-addressing hash table (identical in normal D and `-betterC`, zero `core.internal.newaa` dependency) into `enum n_<name> = "obj.path";` / `enum t_<mangle> = "obj.path";` lets `__traits(hasMember)` / `__traits(getMember)` resolve every successful lookup in O(1) via the compiler's own symbol table—zero `resolveName` templates and zero CTFE per lookup.
3. **Split 0-arg and constrained N-arg `Extract` overloads for fast assignments:** D's property-assignment rewrite speculatively probes `Extract!"f"(e, v)` on every `e.Extract!"f" = v`. Constraining the N-arg call-forwarding overload on `hasAnyCallable!T && mayBeCallableName!(T, name)` short-circuits plain data fields without instantiating the N-arg overload or running `resolveCall`, making writes as fast as reads while preserving `@property` setter rewrites (`co.Extract!"doubled" = 100`) and rejecting invalid `x.Extract!"id"(3)` calls.
4. **Iterate `static foreach (i, alias f; T.tupleof)` instead of `T.tupleof[i]`:** Indexing `T.tupleof[i]` rebuilds the field tuple on every access (O(fields²)); switching to `alias f` plus preallocated CTFE arrays cut 2,048-field compile RAM overhead by ~10×.
5. **Never put `Visited...` on acyclic value structs:** Value structs/unions cannot form cycles in D. Keeping `Visited` empty until crossing a pointer/class/interface preserves 100% index sharing for shared components (`Transform`, `Position`, `Vec3`) across all archetypes.
6. **Single-line string mixins beat recursive no-mixin accessors:** `mixin("obj" ~ path)` produces half the symbols, ~33% smaller `.o` files, and 3.7× faster DMD compiles at N=250 than recursive `followPath!(i0, i1, i2)`.
7. **Use `ldc2 --linkonce-templates` on LDC builds:** Without it, LDC emits every instantiated `Extract` wrapper into `.o` even when fully inlined (`ecs256_48` with 12,288 lookups: `5,043 KB` `.o`, `7.20 s`). Passing `--linkonce-templates` eliminates all 12,288 wrappers before writing `.o`—matching `manual`'s exact `995.8 KB` `.o` (`0` `Extract` symbols) and cutting `-O2` build time to `4.52 s` (and works identically on unoptimized `-c` builds).
8. **Runtime overhead is 0% when optimized:** A 20.5M-update hot loop matches `manual` identically on LDC `-O2` (`20.39 ms` vs. `20.40 ms`) and DMD `-O -inline` (`30.53 ms` vs. `30.48 ms`), and LDC `-O0` honors `pragma(inline, true)` (`alwaysinline`).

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
