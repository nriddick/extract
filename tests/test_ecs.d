/**
 * Correctness suite for Features 1 & 2 (`Apply`, `tryApply`, `hasApply`,
 * `ExtractAll`, `tryExtract`) and Data-Oriented ECS (`ecs.d`: `componentByteRange`,
 * `systemFootprint`, `fitsInCacheLine`, `SoA!Entity`, `ApplyEach`, `dispatchSystem`).
 *
 * Compatible with normal D, `-preview=dip1000`, AND `-betterC`!
 */
module test_ecs;

import extract;
import ecs;
import core.stdc.stdio : printf;

// ===========================================================================
// Shared ECS Components & Free System Functions
// ===========================================================================

struct Vec3
{
    float x = 0, y = 0, z = 0;
}

struct Position { Vec3 pos; }
struct Velocity { Vec3 vel; }
struct Health   { int hp = 100; int maxHp = 100; }
struct Shield   { int value = 50; }
struct Weapon   { int ammo = 10; int damage = 5; }

struct Inventory
{
    int[64] slots; // 256 bytes of cold data
    int gold = 0;
}

struct DialogueState
{
    ulong[16] flags; // 128 bytes of ice-cold data
}

struct Kinematics
{
    Position position;
    Velocity velocity;
}

// 1. Naive / bloated AoS entity (Inventory sits between Position and Velocity!)
struct BloatedEntity
{
    Position position;
    Inventory inventory;     // 260B cold wedge splitting Position & Velocity across 5 cache lines!
    Velocity velocity;
    Health health;
    DialogueState dialogue;
}

// 2. Proactively clustered AoS entity (hot Kinematics at offset 0, cold data behind pointer)
struct ColdBlob
{
    Inventory inventory;
    DialogueState dialogue;
}

struct HotClusteredEntity
{
    Kinematics kin;          // 24B at offset 0 -> fits in 1 single 64B cache line!
    Health health;           // 8B at offset 24
    ColdBlob* cold;          // 8B pointer to cold storage (Extract traverses transparently!)
}

// 3. Clustered SoA archetype (Kinematics stays clustered in col 0; Health in col 1; Inventory in col 2)
struct SoAEntity
{
    Kinematics kin;
    Health health;
    Inventory inventory;
}

// 4. Static prop (has Position, NO Velocity -> skipped by `integrate`)
struct StaticProp
{
    Position position;
    int meshId = 1;
}

// 5. Boss with multiple matching components & heterogeneous @NetSync tags
struct NetSync {}

struct Boss
{
    @NetSync Position position;
    Velocity velocity;
    @NetSync Health health;
    Weapon leftArm;
    Weapon rightArm;
    Shield shield;
    @NetSync float rage = 0.5f;
}

// --- Naked free functions (Systems / UFCS-style) ---

void integrate(ref Position p, in Velocity v, float dt) @safe pure nothrow @nogc
{
    p.pos.x += v.vel.x * dt;
    p.pos.y += v.vel.y * dt;
    p.pos.z += v.vel.z * dt;
}

void integrateDefault(ref Position p, in Velocity v, float dt = 1.0f) @safe pure nothrow @nogc
{
    integrate(p, v, dt);
}

void applyImpulse(ref Velocity v, Vec3 impulse) @safe pure nothrow @nogc
{
    v.vel.x += impulse.x;
    v.vel.y += impulse.y;
    v.vel.z += impulse.z;
}

void heal(ref Health h, int amount = 10) @safe pure nothrow @nogc
{
    h.hp += amount;
    if (h.hp > h.maxHp) h.hp = h.maxHp;
}

float speedSq(in Velocity v) @safe pure nothrow @nogc
{
    return v.vel.x * v.vel.x + v.vel.y * v.vel.y + v.vel.z * v.vel.z;
}

void movePosX(ref Position p, float dx) @safe pure nothrow @nogc
{
    p.pos.x += dx;
}

// Overloaded free functions
void bump(ref Health h, int d) @safe pure nothrow @nogc { h.hp += d; }
void bump(ref Position p, float dx) @safe pure nothrow @nogc { p.pos.x += dx; }

// Templated free function (UFCS-style)
void scaleVec(T)(ref T v, float k) @safe pure nothrow @nogc
if (is(T == Vec3))
{
    v.x *= k;
    v.y *= k;
    v.z *= k;
}

// ===========================================================================
// Test 1: `Apply`, `tryApply`, `hasApply`
// ===========================================================================

void testApply() @safe pure nothrow @nogc
{
    SoAEntity e;
    e.kin.position.pos = Vec3(1, 2, 3);
    e.kin.velocity.vel = Vec3(2, 4, 6);
    e.health.hp = 60;

    // Multi-component system dispatch
    static assert(hasApply!(SoAEntity, integrate, float));
    static assert(!hasApply!(StaticProp, integrate, float));
    e.Apply!integrate(0.5f);
    assert(e.kin.position.pos == Vec3(2, 4, 6));

    // Default arguments (0 extra args AND 1 extra arg)
    e.Apply!integrateDefault();
    assert(e.kin.position.pos == Vec3(4, 8, 12));
    e.Apply!integrateDefault(0.5f);
    assert(e.kin.position.pos == Vec3(5, 10, 15));

    e.Apply!heal();
    assert(e.health.hp == 70);
    e.Apply!heal(25);
    assert(e.health.hp == 95);

    // Single-component naked UFCS-style function + return value
    e.Apply!applyImpulse(Vec3(1, 0, -2));
    assert(e.kin.velocity.vel == Vec3(3, 4, 4));
    assert(e.Apply!speedSq() == 41.0f);

    // Works on bare component (<self> at depth 0) AND composed entity
    Position bare = Position(Vec3(10, 0, 0));
    bare.Apply!movePosX(5.0f);
    assert(bare.pos.x == 15.0f);
    e.Apply!movePosX(2.0f);
    assert(e.kin.position.pos.x == 7.0f);

    // Const-correctness
    const SoAEntity ce = e;
    assert(ce.Apply!speedSq() == 41.0f);
    static assert(!hasApply!(const SoAEntity, integrate, float));
    static assert(!__traits(compiles, ce.Apply!integrate(0.5f)));

    // Overloaded free functions
    e.Apply!bump(3);       // matches bump(ref Health, int)
    assert(e.health.hp == 98);
    e.Apply!bump(1.5f);    // matches bump(ref Position, float)
    assert(e.kin.position.pos.x == 8.5f);

    // Templated free function (on StaticProp which has a single Vec3)
    StaticProp sp = StaticProp(Position(Vec3(2, 3, 4)), 1);
    sp.Apply!scaleVec(2.0f);
    assert(sp.position.pos == Vec3(4, 6, 8));

    // Function pointer variable
    void function(ref Health, int) @safe pure nothrow @nogc fp = &heal;
    e.health.hp = 50;
    e.Apply!fp(15);
    assert(e.health.hp == 65);

    // tryApply (compile-time no-op when components missing)
    assert(e.tryApply!integrate(1.0f) == true);
    assert(sp.tryApply!integrate(1.0f) == false);
    assert(sp.position.pos == Vec3(4, 6, 8)); // untouched
}

// ===========================================================================
// Test 2: `tryExtract` & `ExtractAll`
// ===========================================================================

void testTryAndExtractAll() @safe pure nothrow @nogc
{
    Boss boss;
    boss.position.pos = Vec3(1, 2, 3);
    boss.health.hp = 200;
    boss.leftArm = Weapon(10, 5);
    boss.rightArm = Weapon(20, 8);
    boss.shield.value = 75;

    StaticProp prop;

    // tryExtract by type: present vs absent vs ambiguous vs const
    if (auto s = boss.tryExtract!Shield)
        s.value -= 25;
    else
        assert(false);
    assert(boss.shield.value == 50);

    // Absent component -> typed null pointer (compiles cleanly!)
    if (auto s = prop.tryExtract!Shield)
        assert(false);

    // Ambiguous component (Boss has 2 Weapons) -> null!
    assert(boss.tryExtract!Weapon is null);

    // tryExtract by name & predicate
    assert(boss.tryExtract!"rage" !is null);
    *boss.tryExtract!"rage" = 1.0f;
    assert(boss.rage == 1.0f);
    assert(prop.tryExtract!"rage" is null);

    const Boss cboss = boss;
    auto cs = cboss.tryExtract!Shield;
    static assert(is(typeof(cs) == const(Shield)*));
    assert(cs !is null && cs.value == 50);

    // ExtractAll: homogeneous ref iteration (`foreach` + `.get!i` + `.length`)
    auto weapons = boss.ExtractAll!Weapon;
    static assert(weapons.length == 2);
    foreach (ref w; weapons)
        w.ammo += 5;
    assert(boss.leftArm.ammo == 15);
    assert(boss.rightArm.ammo == 25);

    // Random-access `view[i]` by ref
    auto wView = boss.ExtractAll!Weapon;
    foreach (i; 0 .. wView.length)
        wView[i].damage += 1;
    assert(boss.leftArm.damage == 6 && boss.rightArm.damage == 9);

    // ExtractAll by name across diamond fields
    auto ammos = boss.ExtractAll!"ammo";
    static assert(ammos.length == 2);
    assert(ammos.get!0 == 15 && ammos.get!1 == 25);
    ammos.get!0 = 99;
    assert(boss.leftArm.ammo == 99);

    // ExtractAll: heterogeneous @NetSync fields via `.each!fn`!
    auto syncView = boss.ExtractAll!(byUDA!NetSync);
    static assert(syncView.length == 3); // Position, Health, float
    size_t totalBytes = 0;
    syncView.each!((ref field) {
        totalBytes += typeof(field).sizeof;
    });
    assert(totalBytes == Position.sizeof + Health.sizeof + float.sizeof);

    // Zero matches: completely safe no-op
    auto noWeapons = prop.ExtractAll!Weapon;
    static assert(noWeapons.length == 0);
    size_t visited = 0;
    foreach (_; noWeapons) visited++;
    noWeapons.each!((ref _) { visited++; });
    assert(visited == 0);
}

// ===========================================================================
// Test 3: Compile-Time DOD Layout Diagnostics
// ===========================================================================

void testLayoutDiagnostics() @safe pure nothrow @nogc
{
    // BloatedEntity: Inventory (260B) sits between Position (0..12) and Velocity (272..284)
    enum bloatedPos = componentByteRange!(BloatedEntity, Position);
    enum bloatedVel = componentByteRange!(BloatedEntity, Velocity);
    static assert(bloatedPos.inlineInStruct && bloatedPos.offset == 0 && bloatedPos.size == 12);
    static assert(bloatedVel.inlineInStruct && bloatedVel.offset >= 260 && bloatedVel.size == 12);

    enum bloatedFp = systemFootprint!(BloatedEntity, integrate, float);
    static assert(bloatedFp.usefulBytes == 24);
    static assert(bloatedFp.spanBytes > 256);
    static assert(bloatedFp.cacheLinesTouched == 2);
    static assert(!fitsInCacheLine!(BloatedEntity, integrate, float));

    // HotClusteredEntity: Kinematics (Position + Velocity = 24B) sits contiguously at offset 0!
    enum hotFp = systemFootprint!(HotClusteredEntity, integrate, float);
    static assert(hotFp.usefulBytes == 24);
    static assert(hotFp.spanBytes == 24);
    static assert(hotFp.cacheLinesTouched == 1);
    static assert(fitsInCacheLine!(HotClusteredEntity, integrate, float));

    // Cold data behind pointer is flagged as indirect (inlineInStruct == false)
    enum coldInv = componentByteRange!(HotClusteredEntity, Inventory);
    static assert(!coldInv.inlineInStruct);

    // Verify human-readable report compiles at CTFE
    enum string report = formatFootprint!(HotClusteredEntity, integrate, float);
    static assert(report.length > 0);
}

// ===========================================================================
// Test 4: Clustered `SoA!Entity`, `RowRef`, `ApplyEach`, `dispatchSystem`
// ===========================================================================

void testSoAAndDispatch() nothrow @nogc
{
    SoA!SoAEntity store;
    store.reserve(8);
    foreach (i; 0 .. 4)
    {
        SoAEntity e;
        e.kin.position.pos = Vec3(cast(float) i, 0, 0);
        e.kin.velocity.vel = Vec3(1.0f, 2.0f, 3.0f);
        e.health.hp = 50 + cast(int) i * 10;
        e.inventory.gold = cast(int) i * 100;
        store.push(e);
    }
    assert(store.length == 4);

    // Direct column access (`column!Kinematics` is one contiguous 24B-per-entity slice!)
    assert(store.column!Kinematics.length == 4);
    assert(store.column!Health.length == 4);

    // RowRef: Extract, tryExtract, Apply, tryApply work seamlessly on rows!
    assert(store[2].Extract!"hp" == 70);
    store[2].Extract!"hp" = 75;
    assert(store.column!Health[2].hp == 75);

    assert(store[1].Extract!Position.pos.x == 1.0f);
    store[1].Extract!Position.pos.x = 10.0f;
    assert(store.column!Kinematics[1].position.pos.x == 10.0f);

    if (auto hpPtr = store[0].tryExtract!Health)
        hpPtr.hp += 5;
    else
        assert(false);
    assert(store.column!Health[0].hp == 55);
    assert(store[0].tryExtract!Shield is null);

    store[0].Apply!heal(15);
    assert(store.column!Health[0].hp == 70);
    assert(store[0].tryApply!integrate(1.0f) == true);
    assert(store.column!Kinematics[0].position.pos == Vec3(1.0f, 2.0f, 3.0f));

    // Hoisted columnar `ApplyEach!integrate` touches ONLY col 0 (`Kinematics*`)!
    store.ApplyEach!integrate(0.5f);
    assert(store.column!Kinematics[0].position.pos == Vec3(1.5f, 3.0f, 4.5f));
    assert(store.column!Kinematics[1].position.pos == Vec3(10.5f, 1.0f, 1.5f));

    // O(1) swapRemove
    store.swapRemove(1);
    assert(store.length == 3);
    assert(store[1].Extract!"gold" == 300); // row 3 swapped into slot 1

    // Heterogeneous `dispatchSystem!integrate` across AoS + SoA + non-matching StaticProp + single Boss!
    BloatedEntity[2] aosPool = [BloatedEntity.init, BloatedEntity.init];
    aosPool[0].velocity.vel = Vec3(2, 0, 0);
    aosPool[1].velocity.vel = Vec3(4, 0, 0);

    StaticProp[2] props = [StaticProp.init, StaticProp.init];
    props[0].position.pos = Vec3(99, 99, 99);

    Boss boss;
    boss.velocity.vel = Vec3(0, 10, 0);

    dispatchSystem!integrate(aosPool[], store, props[], boss)(2.0f);

    assert(aosPool[0].position.pos.x == 4.0f);
    assert(aosPool[1].position.pos.x == 8.0f);
    assert(store[0].Extract!Position.pos.x == 3.5f); // 1.5 + 1.0 * 2.0
    assert(boss.position.pos.y == 20.0f);
    assert(props[0].position.pos.x == 99.0f); // skipped at compile time!

    // Transparent pointer-cold access on HotClusteredEntity
    ColdBlob cold;
    cold.inventory.gold = 777;
    HotClusteredEntity hot;
    hot.kin.velocity.vel = Vec3(3, 0, 0);
    hot.cold = &cold;
    hot.Apply!integrate(2.0f);
    assert(hot.Extract!Position.pos.x == 6.0f);
    assert(hot.Extract!Inventory.gold == 777);
    hot.Extract!Inventory.gold = 888;
    assert(cold.inventory.gold == 888);
}

// ===========================================================================
// Test 5: `ChunkedSoA!(Entity, W)` (AoSoA aligned SIMD chunks + tail + RowRef)
// ===========================================================================

struct PosX { float v = 0; }
struct PosY { float v = 0; }
struct PosZ { float v = 0; }
struct VelX { float v = 0; }
struct VelY { float v = 0; }
struct VelZ { float v = 0; }

struct SimdKin
{
    PosX px; PosY py; PosZ pz;
    VelX vx; VelY vy; VelZ vz;
}

void integrateSimd(ref PosX px, ref PosY py, ref PosZ pz, in VelX vx, in VelY vy, in VelZ vz, float dt) @safe pure nothrow @nogc
{
    px.v += vx.v * dt;
    py.v += vy.v * dt;
    pz.v += vz.v * dt;
}

void testChunkedSoA() nothrow @nogc
{
    // 19 entities = 2 full 8-wide chunks + 3 remainder tail lanes!
    ChunkedSoA!(SimdKin, 8) csoa;
    csoa.reserve(19);
    assert((cast(size_t) csoa.chunksPtr() & 31) == 0); // 32-byte AVX2 aligned!

    foreach (i; 0 .. 19)
    {
        SimdKin k = SimdKin(
            PosX(cast(float) i), PosY(1.0f), PosZ(2.0f),
            VelX(2.0f), VelY(4.0f), VelZ(6.0f)
        );
        csoa.push(k);
    }
    assert(csoa.length == 19);
    assert(csoa.chunkCount == 3);

    // RowRef Extract / tryExtract / Apply on both chunk 0 and tail chunk 2!
    assert(csoa[0].Extract!PosX.v == 0.0f);
    assert(csoa[18].Extract!PosX.v == 18.0f);
    csoa[18].Extract!PosX.v = 100.0f;
    assert(csoa.toStruct(18).px.v == 100.0f);
    assert(csoa[5].tryExtract!VelY !is null && csoa[5].tryExtract!VelY.v == 4.0f);
    assert(csoa[5].tryExtract!Shield is null);

    // Full-chunk + tail SIMD ApplyEach!
    csoa.ApplyEach!integrateSimd(0.5f);
    assert(csoa[0].Extract!PosX.v == 1.0f);
    assert(csoa[7].Extract!PosY.v == 3.0f);
    assert(csoa[8].Extract!PosZ.v == 5.0f);
    assert(csoa[18].Extract!PosX.v == 101.0f); // tail lane updated!
    assert(csoa[18].Extract!PosZ.v == 5.0f);

    // swapRemove across chunk boundaries (swaps lane 18 into lane 2)
    csoa.swapRemove(2);
    assert(csoa.length == 18);
    assert(csoa[2].Extract!PosX.v == 101.0f);

    // Also test ChunkedSoA with nested struct + dispatchSystem!
    ChunkedSoA!(Kinematics, 8) ckin;
    foreach (i; 0 .. 10)
    {
        Kinematics k;
        k.position.pos = Vec3(cast(float) i, 0, 0);
        k.velocity.vel = Vec3(1, 2, 3);
        ckin.push(k);
    }
    dispatchSystem!integrate(ckin)(2.0f);
    assert(ckin[0].Extract!Position.pos == Vec3(2, 4, 6));
    assert(ckin[9].Extract!Position.pos == Vec3(11, 4, 6)); // tail lane!
}

// ===========================================================================
// Test 6: Compile-Time Co-Access Analyzer (`SuggestClusters`)
// ===========================================================================

struct Acceleration { Vec3 acc; }
struct RenderMesh   { ulong[8] handles; }

struct AnalyzedEntity
{
    Position pos;
    Velocity vel;
    Acceleration acc;
    Health hp;
    Shield shield;
    RenderMesh mesh;
    Inventory inv;
    DialogueState dlg;
}

void sysPhysics(ref Position p, ref Velocity v, in Acceleration a, float dt) @safe pure nothrow @nogc
{
    v.vel.x += a.acc.x * dt;
    p.pos.x += v.vel.x * dt;
}

void sysCombat(ref Health h, ref Shield s, int dmg) @safe pure nothrow @nogc
{
    if (s.value >= dmg) s.value -= dmg;
    else { h.hp -= (dmg - s.value); s.value = 0; }
}

void sysRender(in Position p, in RenderMesh m) @safe pure nothrow @nogc
{
    auto _ = p.pos.x + cast(float) m.handles[0];
}

void testSuggestClusters() @safe pure nothrow @nogc
{
    enum plan = SuggestClusters!(AnalyzedEntity, sysPhysics, sysCombat, sysRender);

    // Cold fields = inv + dlg
    static assert(plan.coldBytes == Inventory.sizeof + DialogueState.sizeof);
    static assert(plan.hotBytes == Position.sizeof + Velocity.sizeof + Acceleration.sizeof +
                                   Health.sizeof + Shield.sizeof + RenderMesh.sizeof);

    // sysPhysics & sysCombat are disjoint -> orthogonal hot systems detected!
    static assert(plan.hasOrthogonalHotSystems);
    static assert(plan.suggestSoA);
    static assert(plan.suggestHotColdSplit);

    // Verify exact co-access signatures:
    //   pos (col 0): sysPhysics (bit 0) | sysRender (bit 2) = 0b101, writeMask = 0b001
    //   vel (col 1) & acc (col 2): both ONLY sysPhysics (0b001) -> clustered together!
    //   hp (col 3) & shield (col 4): both ONLY sysCombat (0b010) -> clustered together!
    //   mesh (col 5): ONLY sysRender (0b100), writeMask = 0 (read-only!)
    //   inv (col 6) & dlg (col 7): 0 (cold!)
    static assert(plan.fields[0].accessMask == 0b101 && plan.fields[0].writeMask == 0b001);
    static assert(plan.fields[1].accessMask == 0b001 && plan.fields[2].accessMask == 0b001);
    static assert(plan.fields[1].writeMask == 0b001 && plan.fields[2].writeMask == 0);
    static assert(plan.fields[3].accessMask == 0b010 && plan.fields[4].accessMask == 0b010);
    static assert(plan.fields[5].accessMask == 0b100 && plan.fields[5].writeMask == 0);
    static assert(plan.fields[6].accessMask == 0 && plan.fields[7].accessMask == 0);

    // 5 total clusters: {pos}, {vel, acc}, {hp, shield}, {mesh}, [COLD]{inv, dlg}
    static assert(plan.clusters.length == 5);
    static assert(plan.clusters[$ - 1].isCold && plan.clusters[$ - 1].colIndices.length == 2);

    enum string rep = suggestClustersReport!(AnalyzedEntity, sysPhysics, sysCombat, sysRender);
    static assert(rep.length > 0);
}

// ===========================================================================
// Test 7: `SparseColumn!Component` & `joinSparse` (Single & Multi-Sparse)
// ===========================================================================

struct PoisonEffect
{
    int dps = 5;
    float remaining = 3.0f;
}

void decayPoison(ref PoisonEffect p, float dt) @safe pure nothrow @nogc
{
    p.remaining -= dt;
}

void applyPoison(ref Health hp, ref PoisonEffect p, float dt) @safe pure nothrow @nogc
{
    hp.hp -= cast(int)(p.dps * dt);
    p.remaining -= dt;
}

void applyPoisonShield(ref Health hp, ref Shield sh, in PoisonEffect p, float dt) @safe pure nothrow @nogc
{
    int dmg = cast(int)(p.dps * dt);
    if (sh.value >= dmg) sh.value -= dmg;
    else { hp.hp -= (dmg - sh.value); sh.value = 0; }
}

void testSparseColumn() nothrow @nogc
{
    // 10 dense entities in SoA, only 2 poisoned!
    SoA!SoAEntity players;
    players.reserve(10);
    foreach (i; 0 .. 10)
    {
        SoAEntity e;
        e.health.hp = 100;
        players.push(e);
    }

    SparseColumn!PoisonEffect poisons;
    poisons.attach(2, PoisonEffect(10, 5.0f));
    poisons.attach(7, PoisonEffect(20, 4.0f));
    assert(poisons.length == 2);
    assert(poisons.has(2) && poisons.has(7) && !poisons.has(3));
    assert(poisons[7].dps == 20);
    assert(poisons.tryGet(3) is null);

    // Overwrite existing attachment
    poisons.attach(7, PoisonEffect(25, 4.0f));
    assert(poisons.length == 2 && poisons[7].dps == 25);

    // Single-component sparse iteration (visits ONLY 2 active entries!)
    poisons.ApplyEach!decayPoison(1.0f);
    assert(poisons[2].remaining == 4.0f && poisons[7].remaining == 3.0f);

    // Single-sparse join against SoA!SoAEntity
    joinSparse!applyPoison(players, poisons)(1.0f);
    assert(players[2].Extract!"hp" == 90);
    assert(players[7].Extract!"hp" == 75);
    assert(players[0].Extract!"hp" == 100); // untouched!
    assert(players[5].Extract!"hp" == 100); // untouched!

    // Multi-sparse join (poisons has 2 entries, shields has 3 entries -> auto-drives from poisons!)
    SparseColumn!Shield shields;
    shields.attach(2, Shield(30));
    shields.attach(5, Shield(30));
    shields.attach(7, Shield(10));

    joinSparse!applyPoisonShield(players, poisons, shields)(1.0f);
    // Entity 2: shield 30 - 10 = 20, hp stays 90
    assert(shields[2].value == 20 && players[2].Extract!"hp" == 90);
    // Entity 7: shield 10 absorbs 10, remaining 15 hits hp (75 - 15 = 60)
    assert(shields[7].value == 0 && players[7].Extract!"hp" == 60);
    // Entity 5 has shield but NO poison -> untouched!
    assert(shields[5].value == 30 && players[5].Extract!"hp" == 100);

    // Now make shields SMALLER than poisons (remove 2 & 5 -> shields.length == 1 < poisons.length == 2)
    assert(shields.remove(2) && shields.remove(5));
    assert(shields.length == 1 && !shields.has(2));
    joinSparse!applyPoisonShield(players, poisons, shields)(1.0f);
    assert(players[7].Extract!"hp" == 35); // 60 - 25
    assert(players[2].Extract!"hp" == 90); // no shield anymore -> skipped!

    // Dense swapRemove sync (`players.swapRemove(2)` moves entity 9 into slot 2;
    // then `players.swapRemove(2)` with entity 7 -> test moving poisoned entity 7 into slot 1!)
    uint lastBefore = cast(uint)(players.length - 1); // 9
    poisons.attach(lastBefore, PoisonEffect(99, 2.0f));
    players.swapRemove(2);
    poisons.onDenseSwapRemove(2, lastBefore);
    assert(poisons.has(2) && poisons[2].dps == 99 && !poisons.has(lastBefore));

    // Also verify joinSparse works identically on AoS slice AND ChunkedSoA!
    Health[4] aosHealth = [Health(100, 100), Health(100, 100), Health(100, 100), Health(100, 100)];
    SparseColumn!PoisonEffect p2;
    p2.attach(1, PoisonEffect(15, 2.0f));
    joinSparse!applyPoison(aosHealth[], p2)(2.0f);
    assert(aosHealth[0].hp == 100 && aosHealth[1].hp == 70 && aosHealth[2].hp == 100);

    ChunkedSoA!(SoAEntity, 8) chunked;
    foreach (i; 0 .. 10)
    {
        SoAEntity e;
        e.health.hp = 100;
        chunked.push(e);
    }
    SparseColumn!PoisonEffect p3;
    p3.attach(9, PoisonEffect(12, 2.0f)); // entity 9 is in tail chunk!
    joinSparse!applyPoison(chunked, p3)(1.0f);
    assert(chunked[9].Extract!"hp" == 88 && chunked[0].Extract!"hp" == 100);

    // Null-safe `tryExtract` & `tryApply` on `SoA!HotColdEntity` `RowRef`
    static struct ColdBag { int pad = 1; int gold = 50; }
    static struct HotColdRow { Health health; ColdBag* cold; }
    static void addGold(ref ColdBag b, int delta) @safe pure nothrow @nogc { b.gold += delta; }

    SoA!HotColdRow hcStore;
    ColdBag bag = ColdBag(1, 50);
    hcStore.push(HotColdRow(Health(100, 100), null));
    hcStore.push(HotColdRow(Health(100, 100), &bag));
    assert(hcStore[0].tryExtract!"gold" is null);
    assert(hcStore[0].tryExtract!ColdBag is null);
    assert(!hcStore[0].tryApply!addGold(25));
    auto gp = hcStore[1].tryExtract!"gold";
    assert(gp !is null && *gp == 50);
    *gp = 75;
    assert(bag.gold == 75);
    assert(hcStore[1].tryApply!addGold(25));
    assert(bag.gold == 100);
}

extern(C) int main() nothrow @nogc
{
    testApply();
    testTryAndExtractAll();
    testLayoutDiagnostics();
    testSoAAndDispatch();
    testChunkedSoA();
    testSuggestClusters();
    testSparseColumn();
    printf("ALL ECS & SOA TESTS PASSED!\n");
    return 0;
}
