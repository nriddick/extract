/**
 * Data-Oriented Design Progression Benchmark (1,000,000 entities):
 *   1. Naive Bloated AoS       (488 B/entity; Position & Velocity split across 2 cache lines)
 *   2. Reordered AoS           (488 B/entity; Kinematics clustered at offset 0 -> 1 cache line)
 *   3. Hot/Cold Split AoS      (40 B/entity hot + `ColdBlob*` -> 40 MB hot set)
 *   4. Clustered SoA           (`SoA!ClusteredEntity`: `Kinematics[]` 24 B single stream)
 *   5. Pure Per-Component SoA  (`SoA!PureSoAEntity`: `Position[]` 12 B + `Velocity[]` 12 B)
 *   6. Scalar-Column SIMD SoA  (`SoA!SimdSoAEntity`: 6 x `float[]` -> 8-wide AVX2 vectorization)
 *   7. AoSoA 8-Wide SIMD       (`ChunkedSoA!(SimdKin, 8)`: 192 B aligned chunks -> AVX2 + local random)
 *
 * Plus:
 *   - Compile-time co-access cluster report (`suggestClustersReport`)
 *   - Sparse Side-Table (`SparseColumn!PoisonEffect` + `joinSparse`) vs Dense branch scan
 *     at 1%, 5%, and 20% active densities on 1,000,000 dense entities.
 *
 * Tests BOTH sequential streaming (20M updates) and random indexed access (4M updates).
 * Levels 1-5 invoke the EXACT SAME `integrate` function and `ApplyEach`/`Apply` call sites!
 */
module bench_dod;

import extract;
import ecs;
import core.stdc.stdio : printf;
import core.stdc.stdlib : malloc, free;
import core.time : MonoTime;

struct Vec3 { float x = 0, y = 0, z = 0; }
struct Position { Vec3 pos; }
struct Velocity { Vec3 vel; }
struct Health   { int hp = 10000, maxHp = 10000; }

struct RenderMesh    { ulong[8] handles; }         // 64 B
struct Inventory     { int[64] slots; int gold; }  // 260 B
struct DialogueState { ulong[16] flags; }          // 128 B

struct Kinematics
{
    Position position;
    Velocity velocity;
}

struct NaiveAoS     { Position position; Inventory inventory; Velocity velocity; RenderMesh mesh; Health health; DialogueState dialogue; }
struct ReorderedAoS { Kinematics kin; Health health; RenderMesh mesh; Inventory inventory; DialogueState dialogue; }
struct ColdBlob     { RenderMesh mesh; Inventory inventory; DialogueState dialogue; }
struct HotColdAoS   { Kinematics kin; Health health; ColdBlob* cold; }
struct ClusteredEnt { Kinematics kin; Health health; RenderMesh mesh; Inventory inventory; DialogueState dialogue; }
struct PureSoAEnt   { Position position; Velocity velocity; Health health; RenderMesh mesh; Inventory inventory; DialogueState dialogue; }

// Distinct scalar newtypes for full 8-wide AVX2 SoA / AoSoA (zero runtime overhead!)
struct PosX { float v = 0; } struct PosY { float v = 0; } struct PosZ { float v = 0; }
struct VelX { float v = 0; } struct VelY { float v = 0; } struct VelZ { float v = 0; }
struct SimdKin      { PosX px; PosY py; PosZ pz; VelX vx; VelY vy; VelZ vz; } // 24 B hot cluster -> 192 B/chunk (W=8)
struct SimdSoAEnt   { PosX px; PosY py; PosZ pz; VelX vx; VelY vy; VelZ vz; Health health; Inventory inventory; }

// Rare/optional status effect for SparseColumn benchmark
struct PoisonEffect { float dps = 125.0f; float accum = 0.0f; float remaining = 10.0f; }
struct DensePoisonSlot { bool active = false; PoisonEffect effect; }

void integrate(ref Position p, in Velocity v, float dt) @safe pure nothrow @nogc
{
    p.pos.x += v.vel.x * dt;
    p.pos.y += v.vel.y * dt;
    p.pos.z += v.vel.z * dt;
}

void integrateSimd(ref PosX px, ref PosY py, ref PosZ pz, in VelX vx, in VelY vy, in VelZ vz, float dt) @safe pure nothrow @nogc
{
    px.v += vx.v * dt;
    py.v += vy.v * dt;
    pz.v += vz.v * dt;
}

void sysCombat(ref Health h, int dmg) @safe pure nothrow @nogc { h.hp -= dmg; }
void sysRender(in Position p, in RenderMesh m) @safe pure nothrow @nogc { auto _ = p.pos.x + cast(float) m.handles[0]; }

void tickPoison(ref Health h, ref PoisonEffect p, float dt) @safe pure nothrow @nogc
{
    p.remaining -= dt;
    p.accum += p.dps * dt;
    int dmg = cast(int) p.accum;
    h.hp -= dmg;
    p.accum -= cast(float) dmg;
}

// Compile-time DOD guards
static assert(!fitsInCacheLine!(NaiveAoS, integrate, float));
static assert(fitsInCacheLine!(ReorderedAoS, integrate, float));
static assert(fitsInCacheLine!(HotColdAoS, integrate, float));
static assert(SuggestClusters!(NaiveAoS, integrate, sysCombat, sysRender).suggestSoA);

void blackHole(double v) @nogc nothrow { static double s = 0; s += v; }
double msSince(MonoTime t0) nothrow @nogc { return (MonoTime.currTime - t0).total!"usecs" / 1000.0; }

void main()
{
    enum size_t N = 1_000_000;
    enum size_t TICKS = 20;
    enum size_t RAND_OPS = 4_000_000;
    enum float DT = 0.016f;

    printf("FOOTPRINT_1: %s\n", formatFootprint!(NaiveAoS, integrate, float).ptr);
    printf("FOOTPRINT_2: %s\n", formatFootprint!(ReorderedAoS, integrate, float).ptr);
    printf("FOOTPRINT_3: %s\n", formatFootprint!(HotColdAoS, integrate, float).ptr);
    printf("\n%s\n\n", suggestClustersReport!(NaiveAoS, integrate, sysCombat, sysRender).ptr);

    auto ridx = (cast(uint*) malloc(RAND_OPS * uint.sizeof))[0 .. RAND_OPS];
    scope(exit) free(ridx.ptr);
    uint rng = 0x1234_5678;
    foreach (i; 0 .. RAND_OPS) { rng = rng * 1664525u + 1013904223u; ridx[i] = rng % N; }

    // 1. Naive Bloated AoS (488 MB)
    {
        auto arr = (cast(NaiveAoS*) malloc(N * NaiveAoS.sizeof))[0 .. N];
        scope(exit) free(arr.ptr);
        foreach (i; 0 .. N) { arr[i] = NaiveAoS.init; arr[i].position.pos = Vec3(cast(float)(i & 15), 1, 2); arr[i].velocity.vel = Vec3(0.5f, 0.25f, 0.125f); }
        auto t0 = MonoTime.currTime;
        foreach (_; 0 .. TICKS) arr.ApplyEach!integrate(DT);
        double seqMs = msSince(t0);
        auto t1 = MonoTime.currTime;
        foreach (idx; ridx) arr[idx].Apply!integrate(DT);
        double rndMs = msSince(t1);
        double chk = 0; foreach (ref e; arr) chk += e.position.pos.x + e.position.pos.y + e.position.pos.z;
        blackHole(chk);
        printf("RESULT naive_aos     hot_mb=%5.1f seq_ms=%6.2f rnd_ms=%6.2f chk=%.1f\n", N * NaiveAoS.sizeof / 1e6, seqMs, rndMs, chk);
    }

    // 2. Reordered AoS (488 MB, 1 cache line touched per entity)
    {
        auto arr = (cast(ReorderedAoS*) malloc(N * ReorderedAoS.sizeof))[0 .. N];
        scope(exit) free(arr.ptr);
        foreach (i; 0 .. N) { arr[i] = ReorderedAoS.init; arr[i].kin.position.pos = Vec3(cast(float)(i & 15), 1, 2); arr[i].kin.velocity.vel = Vec3(0.5f, 0.25f, 0.125f); }
        auto t0 = MonoTime.currTime;
        foreach (_; 0 .. TICKS) arr.ApplyEach!integrate(DT);
        double seqMs = msSince(t0);
        auto t1 = MonoTime.currTime;
        foreach (idx; ridx) arr[idx].Apply!integrate(DT);
        double rndMs = msSince(t1);
        double chk = 0; foreach (ref e; arr) chk += e.kin.position.pos.x + e.kin.position.pos.y + e.kin.position.pos.z;
        blackHole(chk);
        printf("RESULT reordered_aos hot_mb=%5.1f seq_ms=%6.2f rnd_ms=%6.2f chk=%.1f\n", N * ReorderedAoS.sizeof / 1e6, seqMs, rndMs, chk);
    }

    // 3. Hot/Cold Split AoS (40 MB)
    {
        auto arr = (cast(HotColdAoS*) malloc(N * HotColdAoS.sizeof))[0 .. N];
        scope(exit) free(arr.ptr);
        foreach (i; 0 .. N) { arr[i] = HotColdAoS.init; arr[i].kin.position.pos = Vec3(cast(float)(i & 15), 1, 2); arr[i].kin.velocity.vel = Vec3(0.5f, 0.25f, 0.125f); }
        auto t0 = MonoTime.currTime;
        foreach (_; 0 .. TICKS) arr.ApplyEach!integrate(DT);
        double seqMs = msSince(t0);
        auto t1 = MonoTime.currTime;
        foreach (idx; ridx) arr[idx].Apply!integrate(DT);
        double rndMs = msSince(t1);
        double chk = 0; foreach (ref e; arr) chk += e.kin.position.pos.x + e.kin.position.pos.y + e.kin.position.pos.z;
        blackHole(chk);
        printf("RESULT hot_cold_aos  hot_mb=%5.1f seq_ms=%6.2f rnd_ms=%6.2f chk=%.1f\n", N * HotColdAoS.sizeof / 1e6, seqMs, rndMs, chk);
    }

    // 4. Clustered SoA (`Kinematics[]` 24 MB single stream)
    {
        SoA!ClusteredEnt store;
        store.reserve(N);
        foreach (i; 0 .. N) { ClusteredEnt e; e.kin.position.pos = Vec3(cast(float)(i & 15), 1, 2); e.kin.velocity.vel = Vec3(0.5f, 0.25f, 0.125f); store.push(e); }
        auto t0 = MonoTime.currTime;
        foreach (_; 0 .. TICKS) store.ApplyEach!integrate(DT);
        double seqMs = msSince(t0);
        auto t1 = MonoTime.currTime;
        foreach (idx; ridx) store[idx].Apply!integrate(DT);
        double rndMs = msSince(t1);
        double chk = 0; foreach (ref k; store.column!Kinematics) chk += k.position.pos.x + k.position.pos.y + k.position.pos.z;
        blackHole(chk);
        printf("RESULT clustered_soa hot_mb=%5.1f seq_ms=%6.2f rnd_ms=%6.2f chk=%.1f\n", N * Kinematics.sizeof / 1e6, seqMs, rndMs, chk);
    }

    // 5. Pure Component SoA (`Position[]` 12 MB + `Velocity[]` 12 MB)
    {
        SoA!PureSoAEnt store;
        store.reserve(N);
        foreach (i; 0 .. N) { PureSoAEnt e; e.position.pos = Vec3(cast(float)(i & 15), 1, 2); e.velocity.vel = Vec3(0.5f, 0.25f, 0.125f); store.push(e); }
        auto t0 = MonoTime.currTime;
        foreach (_; 0 .. TICKS) store.ApplyEach!integrate(DT);
        double seqMs = msSince(t0);
        auto t1 = MonoTime.currTime;
        foreach (idx; ridx) store[idx].Apply!integrate(DT);
        double rndMs = msSince(t1);
        double chk = 0; foreach (ref p; store.column!Position) chk += p.pos.x + p.pos.y + p.pos.z;
        blackHole(chk);
        printf("RESULT pure_soa      hot_mb=%5.1f seq_ms=%6.2f rnd_ms=%6.2f chk=%.1f\n", N * (Position.sizeof + Velocity.sizeof) / 1e6, seqMs, rndMs, chk);
    }

    // 6. Scalar-Column SIMD SoA (6 x 4 MB -> 8-wide AVX2)
    {
        SoA!SimdSoAEnt store;
        store.reserve(N);
        foreach (i; 0 .. N) { SimdSoAEnt e; e.px = PosX(cast(float)(i & 15)); e.py = PosY(1); e.pz = PosZ(2); e.vx = VelX(0.5f); e.vy = VelY(0.25f); e.vz = VelZ(0.125f); store.push(e); }
        auto t0 = MonoTime.currTime;
        foreach (_; 0 .. TICKS) store.ApplyEach!integrateSimd(DT);
        double seqMs = msSince(t0);
        auto t1 = MonoTime.currTime;
        foreach (idx; ridx) store[idx].Apply!integrateSimd(DT);
        double rndMs = msSince(t1);
        double chk = 0;
        auto xs = store.column!PosX; auto ys = store.column!PosY; auto zs = store.column!PosZ;
        foreach (i; 0 .. N) chk += xs[i].v + ys[i].v + zs[i].v;
        blackHole(chk);
        printf("RESULT simd_soa      hot_mb=%5.1f seq_ms=%6.2f rnd_ms=%6.2f chk=%.1f\n", N * 24.0 / 1e6, seqMs, rndMs, chk);
    }

    // 7. AoSoA 8-Wide SIMD (`ChunkedSoA!(SimdKin, 8)`: 192 B aligned chunks, 24 MB hot)
    {
        ChunkedSoA!(SimdKin, 8) store;
        store.reserve(N);
        foreach (i; 0 .. N) { SimdKin e; e.px = PosX(cast(float)(i & 15)); e.py = PosY(1); e.pz = PosZ(2); e.vx = VelX(0.5f); e.vy = VelY(0.25f); e.vz = VelZ(0.125f); store.push(e); }
        auto t0 = MonoTime.currTime;
        foreach (_; 0 .. TICKS) store.ApplyEach!integrateSimd(DT);
        double seqMs = msSince(t0);
        auto t1 = MonoTime.currTime;
        foreach (idx; ridx) store[idx].Apply!integrateSimd(DT);
        double rndMs = msSince(t1);
        double chk = 0;
        foreach (i; 0 .. N) { auto s = store.toStruct(i); chk += s.px.v + s.py.v + s.pz.v; }
        blackHole(chk);
        printf("RESULT chunked_aosoa hot_mb=%5.1f seq_ms=%6.2f rnd_ms=%6.2f chk=%.1f\n", store.chunkCount * ChunkedSoA!(SimdKin, 8).Chunk.sizeof / 1e6, seqMs, rndMs, chk);
    }

    // -----------------------------------------------------------------------
    // Part 2: Sparse Side-Table (`SparseColumn!PoisonEffect` + `joinSparse`)
    //         vs Dense Branch-Guarded Scan on 1,000,000 entities x 40 ticks
    // -----------------------------------------------------------------------
    printf("\n--- Sparse Side-Table vs Dense Branch Scan (N=%zu, 40 ticks) ---\n", N);
    enum size_t SPARSE_TICKS = 40;
    immutable uint[4] densities = [1, 5, 20, 50];

    foreach (pct; densities)
    {
        // Build identical dense `SoA!ClusteredEnt` pools for Dense Scan vs Sparse Join
        SoA!ClusteredEnt densePool;
        SoA!ClusteredEnt sparseTarget;
        densePool.reserve(N);
        sparseTarget.reserve(N);
        foreach (i; 0 .. N)
        {
            ClusteredEnt e;
            e.health = Health(10_000, 10_000);
            densePool.push(e);
            sparseTarget.push(e);
        }

        auto denseFlags = (cast(DensePoisonSlot*) malloc(N * DensePoisonSlot.sizeof))[0 .. N];
        scope(exit) free(denseFlags.ptr);
        foreach (i; 0 .. N) denseFlags[i] = DensePoisonSlot.init;

        SparseColumn!PoisonEffect poisons;
        poisons.reserveEntities(N);
        poisons.reserveDense(N * pct / 100 + 16);

        // Realistic pseudo-random selection of `pct%` entities (strided/hashed IDs, unsorted order!)
        uint sRng = 0x9E37_79B9u ^ (pct * 2654435761u);
        size_t targetCount = N * pct / 100;
        size_t attached = 0;
        while (attached < targetCount)
        {
            sRng = sRng * 1664525u + 1013904223u;
            uint eid = sRng % N;
            if (!denseFlags[eid].active)
            {
                auto eff = PoisonEffect(125.0f + cast(float)(eid & 7) * 5.0f, 0.0f, 10.0f);
                denseFlags[eid] = DensePoisonSlot(true, eff);
                poisons.attach(eid, eff);
                attached++;
            }
        }

        // Dense branch-guarded scan over all N=1,000,000 entities
        auto hCol = densePool.column!Health;
        auto td0 = MonoTime.currTime;
        foreach (_; 0 .. SPARSE_TICKS)
        {
            foreach (i; 0 .. N)
            {
                if (denseFlags[i].active)
                    tickPoison(hCol[i], denseFlags[i].effect, DT);
            }
        }
        double denseMs = msSince(td0);

        // Sparse side-table join: iterates ONLY `poisons.length` active entries
        auto ts0 = MonoTime.currTime;
        foreach (_; 0 .. SPARSE_TICKS)
            joinSparse!tickPoison(sparseTarget, poisons)(DT);
        double sparseMs = msSince(ts0);

        long chkDense = 0, chkSparse = 0;
        auto hSparse = sparseTarget.column!Health;
        foreach (i; 0 .. N)
        {
            chkDense += hCol[i].hp;
            chkSparse += hSparse[i].hp;
        }
        assert(chkDense == chkSparse, "Dense vs Sparse checksum mismatch!");
        blackHole(cast(double) chkSparse);

        double sparseMb = (poisons.length * (PoisonEffect.sizeof + uint.sizeof) + N * uint.sizeof) / 1e6;
        double denseMb  = (N * DensePoisonSlot.sizeof) / 1e6;
        printf("SPARSE pct=%2u%% active=%6zu dense_ms=%6.2f sparse_ms=%6.2f speedup=%5.2fx dense_mb=%4.1f sparse_mb=%4.1f chk=%lld\n",
            pct, poisons.length, denseMs, sparseMs, denseMs / sparseMs, denseMb, sparseMb, chkSparse);
    }
}
