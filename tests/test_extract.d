/**
 * Comprehensive correctness & valid-use mapping suite for `extract`.
 *
 * Run with both DMD and LDC, with and without `-preview=dip1000` and `-preview=bitfields`.
 */
module test_extract;

import extract;
import fixtures;
import core.stdc.stdio : printf;
import std.traits : isFloatingPoint, isIntegral, isStaticArray, isDynamicArray,
                    isSomeString, isPointer, hasUDA;
import std.typecons : Tuple, tuple;

// ===========================================================================
// 1. Value structs: basic, deep nesting, LHS/RHS, address, chaining
// ===========================================================================

struct Deep4 { int leaf = 77; }
struct Deep3 { Deep4 d4; }
struct Deep2 { Deep3 d3; }
struct Deep1 { Deep2 d2; }
struct Deep0 { Deep1 d1; }

struct EmptyStruct {}

struct NoDefaultCtor
{
    int value;
    @disable this();
    this(int v) @safe pure nothrow @nogc { value = v; }
}

struct HasNoDefault
{
    NoDefaultCtor ndc;
}

struct AnonAggregate
{
    struct
    {
        int anonA = 11;
    }
    union
    {
        int asInt = 0x3f800000;
        float asFloat;
    }
}

union NamedUnion
{
    int raw;
    Vec2 vec;
}

struct WithNamedUnion
{
    NamedUnion u;
}

struct WithArrays
{
    int[3] fixed = [1, 2, 3];
    double[] dyn;
}

void testValueStructs()
{
    Player p;
    p.transform.position.pos = Vec3(1, 2, 3);
    p.velocity.vel = Vec3(4, 5, 6);

    // Path inspection
    static assert(extractPath!(Player, "pos") == ".transform.position.pos");
    static assert(extractPath!(Player, "vel") == ".velocity.vel");
    static assert(extractPath!(Player, "hp") == ".health.hp");
    static assert(extractPath!(Player, "name") == ".name");

    // RHS read
    assert(p.Extract!"pos" == Vec3(1, 2, 3));
    assert(p.Extract!"vel" == Vec3(4, 5, 6));
    assert(p.Extract!"hp" == 100);
    assert(p.Extract!"scale" == 1.0f);

    // LHS assignment & compound assignment & address identity
    p.Extract!"pos" = Vec3(10, 20, 30);
    assert(p.transform.position.pos == Vec3(10, 20, 30));
    p.Extract!"pos".x += 5;
    assert(p.transform.position.pos.x == 15);
    assert(&p.Extract!"pos" == &p.transform.position.pos);
    p.Extract!"hp" -= 25;
    assert(p.health.hp == 75);

    // Chained extract
    p.Extract!"transform".Extract!"pos".z = 99;
    assert(p.transform.position.pos.z == 99);

    // Deep nesting (5 levels)
    Deep0 d0;
    static assert(extractPath!(Deep0, "leaf") == ".d1.d2.d3.d4.leaf");
    assert(d0.Extract!"leaf" == 77);
    d0.Extract!"leaf" = 88;
    assert(d0.d1.d2.d3.d4.leaf == 88);

    // Empty struct
    EmptyStruct empty;
    static assert(!hasExtract!(EmptyStruct, "anything"));
    static assert(!__traits(compiles, empty.Extract!"anything"));

    // @disable this()
    auto hnd = HasNoDefault(NoDefaultCtor(55));
    assert(hnd.Extract!"value" == 55);
    hnd.Extract!"value" = 66;
    assert(hnd.ndc.value == 66);

    // Nested struct with hidden context pointer ("this" in tupleof must be ignored!)
    int captured = 10;
    struct NestedWithCtx
    {
        int localVal = 33;
        int readCaptured() { return localVal + captured; }
    }
    struct OuterHoldingNested
    {
        NestedWithCtx n;
    }
    OuterHoldingNested ohn;
    assert(ohn.Extract!"localVal" == 33);
    ohn.Extract!"localVal" = 44;
    assert(ohn.n.readCaptured() == 54);
    // Must not accidentally extract hidden `void* this` context pointer!
    static assert(!hasExtract!(OuterHoldingNested, void*));
    static assert(!hasExtract!(OuterHoldingNested, "this"));

    // Anonymous struct & union members
    AnonAggregate aa;
    assert(aa.Extract!"anonA" == 11);
    aa.Extract!"anonA" = 22;
    assert(aa.anonA == 22);
    assert(aa.Extract!"asFloat" == 1.0f); // 0x3f800000 IEEE754
    aa.Extract!"asFloat" = 2.0f;
    assert(aa.asInt == 0x40000000);

    // Named union (root & nested)
    NamedUnion nu;
    nu.vec = Vec2(3.5f, 4.5f);
    assert(nu.Extract!"x" == 3.5f);
    nu.Extract!"y" = 9.5f;
    assert(nu.vec.y == 9.5f);

    WithNamedUnion wnu;
    wnu.u.vec = Vec2(7.0f, 8.0f);
    assert(wnu.Extract!"x" == 7.0f);
    assert(wnu.Extract!Vec2 == Vec2(7.0f, 8.0f));

    // Arrays (matched as leaf fields, never indexed into)
    WithArrays wa;
    wa.dyn = [1.5, 2.5];
    assert(wa.Extract!(int[3]) == [1, 2, 3]);
    assert(wa.Extract!(double[]) == [1.5, 2.5]);
    wa.Extract!"fixed"[1] = 20;
    assert(wa.fixed[1] == 20);
}

// ===========================================================================
// 2. Value categories, rvalues, non-copyable, zero-copy guarantee
// ===========================================================================

struct CopyTracker
{
    int payload = 0;
    static int copies = 0;
    this(int p) { payload = p; }
    this(ref return scope const CopyTracker rhs)
    {
        payload = rhs.payload;
        copies++;
    }
}

struct CopyContainer
{
    CopyTracker ct;
}

struct NoCopy
{
    int x = 123;
    @disable this(this);
}

struct NoCopyHolder
{
    NoCopy nc;
}

struct HandleToPlayer
{
    Player* ptr;
}

Player makeRvalPlayer()
{
    Player p;
    p.transform.position.pos = Vec3(7, 8, 9);
    p.health.hp = 42;
    return p;
}

Player* makeRvalPlayerPtr(ref Player p) { return &p; }
HandleToPlayer makeRvalHandle(ref Player p) { return HandleToPlayer(&p); }
EntityDerived makeRvalClass(EntityDerived e) { return e; }

void testValueCategories()
{
    // Rvalue struct: RHS read works, LHS assign rejected
    assert(makeRvalPlayer().Extract!"pos" == Vec3(7, 8, 9));
    assert(makeRvalPlayer().Extract!"hp" == 42);
    static assert(!__traits(compiles, makeRvalPlayer().Extract!"hp" = 10));

    // Rvalue pointer: LHS assign WORKS (points to external storage!)
    Player p;
    makeRvalPlayerPtr(p).Extract!"hp" = 88;
    assert(p.health.hp == 88);

    // Rvalue struct containing pointer: LHS assign WORKS!
    makeRvalHandle(p).Extract!"pos" = Vec3(3, 4, 5);
    assert(p.transform.position.pos == Vec3(3, 4, 5));

    // Rvalue class reference: LHS assign WORKS!
    auto drv = new EntityDerived();
    makeRvalClass(drv).Extract!"scale" = 3.5f;
    assert(drv.baseTransform.scale == 3.5f);

    // Zero-copy guarantee on lvalue extract
    CopyTracker.copies = 0;
    CopyContainer cc = CopyContainer(CopyTracker(10));
    CopyTracker.copies = 0; // reset after construction
    ref CopyTracker r = cc.Extract!"ct";
    r.payload = 20;
    assert(cc.ct.payload == 20);
    assert(CopyTracker.copies == 0);
    cc.Extract!CopyTracker.payload = 30;
    assert(cc.ct.payload == 30);
    assert(CopyTracker.copies == 0);

    // Non-copyable field: lvalue works by ref, rvalue fails to copy
    NoCopyHolder nch;
    assert(nch.Extract!"nc".x == 123);
    nch.Extract!"nc".x = 456;
    assert(nch.nc.x == 456);
    assert(nch.Extract!NoCopy.x == 456);
    static assert(!__traits(compiles, NoCopyHolder().Extract!"nc"));
    // Accessing a copyable scalar inside an rvalue non-copyable holder still works!
    assert(NoCopyHolder().Extract!"x" == 123);
}

// ===========================================================================
// 3. Qualifiers (`const`, `immutable`, `shared`, `inout`) & attributes
// ===========================================================================

struct InoutBox
{
    Position position;
    int tag = 5;

    ref inout(Vec3) getPos() inout return @safe pure nothrow @nogc
    {
        return this.Extract!"pos";
    }

    ref inout(Position) getPositionByType() inout return @safe pure nothrow @nogc
    {
        return this.Extract!Position;
    }

    inout(int) getTag() inout @safe pure nothrow @nogc
    {
        return this.Extract!"tag";
    }
}

struct MixedQuals
{
    int mutVal = 1;
    const int constVal = 2;
    immutable int immVal = 3;
}

void testSafePureNothrowNogc() @safe pure nothrow @nogc
{
    Player p;
    p.Extract!"pos" = Vec3(1, 2, 3);
    assert(p.Extract!"pos".x == 1);
    p.Extract!Health.damage(30);
    assert(p.Extract!"hp" == 70);
    p.Extract!"heal"();
    assert(p.Extract!"hp" == 80);
    p.Extract!"damage"(20, 5);
    assert(p.Extract!"hp" == 65);
    assert(p.Extract!"readHp"() == 65);

    InoutBox ib;
    ib.position.pos = Vec3(4, 5, 6);
    ib.getPos().y = 50;
    assert(ib.position.pos.y == 50);

    const InoutBox cib = ib;
    assert(cib.getPos().y == 50);
    assert(cib.getPositionByType().pos.z == 6);
    assert(cib.getTag() == 5);
}

// Lifetime escape check: escaping ref to local struct via `Extract` MUST fail in @safe!
static assert(!__traits(compiles, {
    static ref Vec3 badEscape() @safe
    {
        Player local;
        return local.Extract!"pos";
    }
}));

void testQualifiers()
{
    testSafePureNothrowNogc();

    // const
    Player mutP;
    mutP.transform.position.pos = Vec3(2, 3, 4);
    const Player cp = mutP;
    assert(cp.Extract!"pos" == Vec3(2, 3, 4));
    assert(cp.Extract!Position.pos == Vec3(2, 3, 4));
    assert(cp.Extract!(const Position).pos == Vec3(2, 3, 4));
    static assert(is(typeof(cp.Extract!"pos") == const(Vec3)));
    static assert(!__traits(compiles, cp.Extract!"pos" = Vec3(0, 0, 0)));

    // immutable
    immutable Player ip = Player(Transform(Position(Vec3(5, 6, 7)), 2.0f));
    assert(ip.Extract!"pos" == Vec3(5, 6, 7));
    assert(ip.Extract!Position.pos == Vec3(5, 6, 7));
    assert(ip.Extract!(immutable Position).pos == Vec3(5, 6, 7));
    static assert(is(typeof(ip.Extract!"pos") == immutable(Vec3)));
    static assert(!__traits(compiles, ip.Extract!"scale" = 3.0f));

    // shared
    shared Player sp;
    static assert(is(typeof(sp.Extract!"hp") == shared(int)));
    assert(&sp.Extract!"hp" == &sp.health.hp);

    // inout
    InoutBox mutIb = InoutBox(Position(Vec3(1, 2, 3)), 9);
    const InoutBox constIb = mutIb;
    immutable InoutBox immIb = InoutBox(Position(Vec3(7, 8, 9)), 10);
    static assert(is(typeof(mutIb.getPos()) == Vec3));
    static assert(is(typeof(constIb.getPos()) == const(Vec3)));
    static assert(is(typeof(immIb.getPos()) == immutable(Vec3)));
    assert(immIb.getPos() == Vec3(7, 8, 9));

    // Inner qualifier discrimination in extract!Target
    MixedQuals mq;
    assert(mq.Extract!(const int) == 2);
    assert(mq.Extract!(immutable int) == 3);
    // Unqualified `int` matches all 3 at depth 1 -> ambiguous!
    static assert(!hasExtract!(MixedQuals, int));
    static assert(!__traits(compiles, mq.Extract!int));
}

// ===========================================================================
// 4. Pointers, classes, interfaces, `alias this`, `std.typecons.Tuple`
// ===========================================================================

struct PtrContainer
{
    Transform* tr;
    const(Health)* ch;
}

struct FieldAliasThis
{
    Position inner;
    alias inner this;
}

struct PropAliasThis
{
    private Position _inner;
    @property ref Position getInner() return { return _inner; }
    alias getInner this;
}

struct NoCopyAliasThis
{
    NoCopy _nc;
    @property ref NoCopy getNc() return { return _nc; }
    alias getNc this;
}

struct HoldsInterface
{
    IUpdater updater;
}

void testNonStructContainers()
{
    // Root pointer & nested pointers
    Transform tr = Transform(Position(Vec3(1, 2, 3)), 4.0f);
    Health hl = Health(50, 100);
    PtrContainer pc = PtrContainer(&tr, &hl);

    assert(pc.Extract!"pos" == Vec3(1, 2, 3));
    pc.Extract!"pos".x = 11;
    assert(tr.position.pos.x == 11);
    assert(pc.Extract!"hp" == 50);
    static assert(!__traits(compiles, pc.Extract!"hp" = 99)); // through const(Health)*

    // Pointer vs pointee type extraction
    assert(pc.Extract!(Transform*) == &tr);
    assert(pc.Extract!Transform.scale == 4.0f);
    pc.Extract!Transform.scale = 8.0f;
    assert(tr.scale == 8.0f);

    // Root pointer
    Transform* trPtr = &tr;
    assert(trPtr.Extract!(Transform*) == &tr);
    assert(trPtr.Extract!Transform.scale == 8.0f);
    assert(trPtr.Extract!"pos".x == 11);
    trPtr.Extract!"pos".y = 22;
    assert(tr.position.pos.y == 22);

    // const(Transform*) and const(Transform)*
    const(Transform*) cTrPtr = &tr;
    assert(cTrPtr.Extract!"scale" == 8.0f);
    static assert(!__traits(compiles, cTrPtr.Extract!"scale" = 1.0f));

    // Class hierarchy + shadowed base field
    auto drv = new EntityDerived();
    drv.baseTransform.position.pos = Vec3(9, 8, 7);
    assert(drv.Extract!"id" == 100);
    assert(drv.Extract!"label" == "derived");
    assert(drv.Extract!"pos" == Vec3(9, 8, 7));
    drv.Extract!"pos".z = 70;
    assert(drv.baseTransform.position.pos.z == 70);

    // Shadowing: Derived.shadowed (float) vs EntityBase.shadowed (int)
    assert(drv.Extract!"shadowed" == 2.5f); // name -> Derived.shadowed
    assert(drv.Extract!float == 2.5f);      // float -> Derived.shadowed (depth 1 beats baseTransform.scale depth 2!)
    // int: EntityDerived has EntityBase.id (int, depth 1) AND EntityBase.shadowed (int, depth 1) -> ambiguous!
    static assert(!hasExtract!(EntityDerived, int));

    // Isolated shadowed base field test (no sibling int in Base)
    static class ShadowBase { int onlyInt = 123; }
    static class ShadowSub : ShadowBase { float onlyInt = 4.5f; }
    auto ss = new ShadowSub();
    assert(ss.Extract!"onlyInt" == 4.5f);
    assert(ss.Extract!float == 4.5f);
    assert(ss.Extract!int == 123); // resolves to upcastBase!1(obj).onlyInt!
    ss.Extract!int = 999;
    assert((cast(ShadowBase) ss).onlyInt == 999);
    const ShadowSub css = ss;
    assert(css.Extract!int == 999);

    // Class methods (inherited + overloaded)
    assert(drv.Extract!"compute"(5) == 105);
    assert(drv.Extract!"compute"(5, 6) == 111);

    // Interface (root & nested)
    IUpdater upd = new ConcreteUpdater();
    assert(upd.Extract!"tick"(3) == 3);
    assert(upd.Extract!"ticks" == 3);
    auto hi = HoldsInterface(upd);
    assert(hi.Extract!"tick"(4) == 7);
    assert(hi.Extract!"ticks" == 7);

    // alias this: field-backed (must NOT double count!)
    FieldAliasThis fat = FieldAliasThis(Position(Vec3(1, 2, 3)));
    assert(fat.Extract!"pos" == Vec3(1, 2, 3));
    assert(fat.Extract!Position.pos == Vec3(1, 2, 3));
    fat.Extract!"pos".x = 10;
    assert(fat.inner.pos.x == 10);

    // alias this: property-backed (must traverse through property!)
    PropAliasThis pat;
    pat._inner.pos = Vec3(4, 5, 6);
    assert(pat.Extract!"pos" == Vec3(4, 5, 6));
    pat.Extract!"pos".y = 50;
    assert(pat._inner.pos.y == 50);
    assert(pat.Extract!Position.pos.y == 50);

    // alias this: non-copyable target
    NoCopyAliasThis ncat;
    assert(ncat.Extract!"x" == 123);
    ncat.Extract!"x" = 321;
    assert(ncat._nc.x == 321);

    // std.typecons.Tuple (uses synthetic __expand_field_N via AliasSeq expansion!)
    auto tup = tuple!("age", "score")(25, 98.5);
    assert(tup.Extract!"age" == 25);
    assert(tup.Extract!"score" == 98.5);
    tup.Extract!"age" = 26;
    assert(tup.age == 26);
    assert(tup.Extract!double == 98.5);
    assert(tup.Extract!int == 26);
    tup.Extract!double = 99.5;
    assert(tup.score == 99.5);

    // Variadic ECS archetype struct (`Components components;` AliasSeq expansion!)
    static struct Archetype(Components...)
    {
        Components components;
    }
    alias DynamicEntity = Archetype!(Transform, Velocity, Health);
    DynamicEntity de;
    de.Extract!"pos" = Vec3(3, 4, 5);
    assert(de.Extract!Position.pos == Vec3(3, 4, 5));
    de.Extract!"damage"(25);
    assert(de.Extract!Health.hp == 75);
    assert(de.Extract!"hp" == 75);
}

// ===========================================================================
// 5. Cycles & Diamond DAGs
// ===========================================================================

struct SelfNode
{
    SelfNode* next;
    int val;
}

struct MutualA
{
    MutualB* b;
    int aVal;
}

struct MutualB
{
    MutualA* a;
    int bVal;
}

class CyclicClassA
{
    CyclicClassB b;
    int ca = 1;
}

class CyclicClassB
{
    CyclicClassA a;
    int cb = 2;
}

struct BoxDiamond
{
    Vec2 min;
    Vec2 max;
}

struct SkewedDiamond
{
    Vec2 direct;
    struct Inner { Vec2 nested; }
    Inner inner;
}

void testCyclesAndDiamonds()
{
    // Self-referential struct pointer
    SelfNode n2 = SelfNode(null, 20);
    SelfNode n1 = SelfNode(&n2, 10);
    assert(n1.Extract!"val" == 10);
    assert(n1.Extract!(SelfNode*) == &n2);
    assert(&n1.Extract!SelfNode == &n1); // self at depth 0
    static assert(!hasExtract!(SelfNode, "nonexistent"));
    static assert(!hasExtract!(SelfNode, double));

    // Mutually recursive structs
    MutualB mb = MutualB(null, 200);
    MutualA ma = MutualA(&mb, 100);
    mb.a = &ma;
    assert(ma.Extract!"aVal" == 100);
    assert(ma.Extract!"bVal" == 200);
    ma.Extract!"bVal" = 250;
    assert(mb.bVal == 250);
    static assert(!hasExtract!(MutualA, "missing"));
    static assert(!hasExtract!(MutualA, string));

    // Cyclic classes
    auto ca = new CyclicClassA();
    auto cb = new CyclicClassB();
    ca.b = cb;
    cb.a = ca;
    assert(ca.Extract!"ca" == 1);
    assert(ca.Extract!"cb" == 2);
    static assert(!hasExtract!(CyclicClassA, "missing"));

    // Diamond DAG: MUST detect ambiguity (per-path visited, NOT global!)
    BoxDiamond bd = BoxDiamond(Vec2(1, 2), Vec2(3, 4));
    assert(bd.Extract!"min" == Vec2(1, 2));
    assert(bd.Extract!"max" == Vec2(3, 4));
    static assert(!hasExtract!(BoxDiamond, "x"));
    static assert(!hasExtract!(BoxDiamond, Vec2));
    static assert(!hasExtract!(BoxDiamond, isFloatingPoint));
    static assert(!__traits(compiles, bd.Extract!"x"));

    // Asymmetric diamond: shallower depth wins!
    SkewedDiamond sd;
    sd.direct = Vec2(1, 2);
    sd.inner.nested = Vec2(9, 9);
    static assert(extractPath!(SkewedDiamond, "x") == ".direct.x");
    static assert(extractPath!(SkewedDiamond, Vec2) == ".direct");
    assert(sd.Extract!"x" == 1);
    assert(sd.Extract!Vec2 == Vec2(1, 2));
}

// ===========================================================================
// 6. Member functions, overloads, templates, ref/out/rval args, properties, functors
// ===========================================================================

struct CallableInner
{
    int value = 10;
    int lastArg = 0;

    void incRef(ref int x) { x += value; }
    void writeOut(out int dst) { dst = value * 3; }
    int consumeNoCopy(NoCopy nc) { return nc.x + value; }
    int overloadByRef(ref int x) { return 1; }
    int overloadByRef(int x) { return 2; }

    @property int doubled() const { return value * 2; }
    @property void doubled(int v) { value = v / 2; }
    @property ref int refValue() return { return value; }

    void ping(int n) { lastArg = n; }
}

struct Functor
{
    int bias = 5;
    int opCall(int x) const { return x + bias; }
}

struct CallableOuter
{
    CallableInner inner;
    int pingCount = 0;
    void delegate(int) onHit;
    Functor addBias;

    // 0-arg ping at depth 0; inner has 1-arg ping(int) at depth 1!
    void ping() { pingCount++; }

    // Nested type must NOT match name lookup
    struct NestedType { int z; }
}

void testCallablesAndProperties()
{
    Player p;
    p.Extract!"damage"(15);
    assert(p.health.hp == 85);
    p.Extract!"damage"(20, 5); // overloaded 2-arg
    assert(p.health.hp == 70);
    p.Extract!"heal"();        // default argument (0 args)
    assert(p.health.hp == 80);
    p.Extract!"heal"(5);       // explicit argument
    assert(p.health.hp == 85);
    p.Extract!"reset"();       // void 0-arg
    assert(p.health.hp == 100);
    assert(p.Extract!"scaledHp"(0.5) == 50.0); // template member function!

    // Const method on const object succeeds; mutable method rejected
    const Player cp = p;
    assert(cp.Extract!"readHp"() == 100);
    assert(cp.Extract!"scaledHp"(2) == 200);
    static assert(!__traits(compiles, cp.Extract!"damage"(10)));
    static assert(!__traits(compiles, cp.Extract!"reset"()));

    // ref / out / rvalue forwarding fidelity
    CallableOuter co;
    int v = 5;
    co.Extract!"incRef"(v);
    assert(v == 15);
    // Passing an rvalue to `ref int` MUST be rejected!
    static assert(!__traits(compiles, co.Extract!"incRef"(5)));

    int outDst = 0;
    co.Extract!"writeOut"(outDst);
    assert(outDst == 30);

    // Non-copyable rvalue argument moved without copying!
    assert(co.Extract!"consumeNoCopy"(NoCopy(7)) == 17);

    // Overload resolution distinguishes lvalue vs rvalue args!
    assert(co.Extract!"overloadByRef"(v) == 1);
    assert(co.Extract!"overloadByRef"(42) == 2);

    // Cross-depth overload resolution: ping() at depth 0, ping(int) at depth 1
    co.Extract!"ping"();
    assert(co.pingCount == 1);
    co.Extract!"ping"(99);
    assert(co.inner.lastArg == 99);

    // @property getter, setter (call syntax AND UFCS property-assign `=`!), ref property (LHS)
    assert(co.Extract!"doubled" == 20);
    co.Extract!"doubled"(80);
    assert(co.inner.value == 40);
    // D's UFCS property-assign rewrites `co.Extract!"doubled" = 100` to `Extract!"doubled"(co, 100)`,
    // which invokes the non-ref @property setter automatically with zero proxy structs!
    co.Extract!"doubled" = 100;
    assert(co.inner.value == 50);
    // Ref @property ALSO works on LHS (and supports compound assignment `+=` and `&addr`)!
    co.Extract!"refValue" = 55;
    co.Extract!"refValue" += 5;
    assert(co.inner.value == 60);
    assert(&co.Extract!"refValue" == &co.inner.value);
    // Non-ref @property setter does NOT support compound assignment or taking address:
    static assert(!__traits(compiles, co.Extract!"doubled" += 10));
    static assert(!__traits(compiles, &co.Extract!"doubled"));

    // Delegate field: extract as value AND call directly
    int hitSum = 0;
    co.onHit = (int dmg) { hitSum += dmg; };
    auto cb = co.Extract!"onHit";
    cb(3);
    co.Extract!"onHit"(7);
    assert(hitSum == 10);

    // Functor field with opCall
    assert(co.Extract!"addBias"(10) == 15);
    assert(co.Extract!"addBias".bias == 5);

    // Nested type & wrong argument types must fail cleanly
    static assert(!hasExtract!(CallableOuter, "NestedType"));
    static assert(!__traits(compiles, co.Extract!"NestedType"));
    static assert(!__traits(compiles, co.Extract!"ping"("bad-arg")));
    static assert(!__traits(compiles, co.Extract!"pingCount"(123)));
}

// ===========================================================================
// 7. Exact Type & Predicate / Filter Extraction
// ===========================================================================

struct PrimaryTag {}
struct Slot { int id; }

enum bool isVec3(T) = is(T == Vec3);

template HasPrimaryUDA(alias sym)
{
    enum bool HasPrimaryUDA = hasUDA!(sym, PrimaryTag);
}

struct TaggedEntity
{
    Transform transform;
    @PrimaryTag Vec3 anchor = Vec3(1, 2, 3);
    @Slot(2) int slotTwo = 202;
    @Slot(3) int slotThree = 303;
    string title = "boss";
    double[2] bounds = [0.0, 10.0];
}

// Generic ECS-style function working on BOTH a bare component AND a composed entity!
void nudgeX(T)(ref T entity, float dx)
{
    entity.Extract!Position.pos.x += dx;
}

void testTypeAndPredicates()
{
    // Exact type on composed entity AND on bare component (depth 0 <self>)
    Player p;
    nudgeX(p, 2.5f);
    assert(p.transform.position.pos.x == 2.5f);

    Position barePos = Position(Vec3(1, 0, 0));
    static assert(extractPath!(Position, Position) == "<self>");
    nudgeX(barePos, 3.5f);
    assert(barePos.pos.x == 4.5f);

    // Static/enum members (`Vec2.zero`, `Vec3.origin`) do NOT cause ambiguity!
    Vec2 v2 = Vec2(1, 2);
    assert(v2.Extract!Vec2 == Vec2(1, 2));
    assert(p.Extract!Position.pos.x == 2.5f);
    // Player has BOTH transform.position.pos (Vec3, depth 3) and velocity.vel (Vec3, depth 2):
    // velocity.vel is shallower (depth 2 < depth 3) so it wins!
    static assert(extractPath!(Player, Vec3) == ".velocity.vel");
    p.Extract!Vec3 = Vec3(9, 8, 7);
    assert(p.velocity.vel == Vec3(9, 8, 7));

    // std.traits predicates
    TaggedEntity te;
    assert(te.Extract!isSomeString == "boss");
    te.Extract!isSomeString = "mini-boss";
    assert(te.title == "mini-boss");

    assert(te.Extract!isStaticArray == [0.0, 10.0]);
    // On Player: .transform.scale (depth 1) uniquely beats .velocity.vel.{x,y,z} (depth 2)
    static assert(extractPath!(Player, isFloatingPoint) == ".transform.scale");
    assert(p.Extract!isFloatingPoint == 1.0f);
    // On TaggedEntity: .transform.scale and .anchor.{x,y,z} are all depth 1 -> ambiguous!
    static assert(!hasExtract!(TaggedEntity, isFloatingPoint));

    // Custom type predicate (including on const container!)
    const TaggedEntity cte = te;
    assert(cte.Extract!isVec3 == Vec3(1, 2, 3)); // anchor at depth 0 beats transform.position.pos!

    // Zero-import byUDA (type UDA and value UDA) + std.traits.hasUDA wrapper
    assert(te.Extract!(byUDA!PrimaryTag) == Vec3(1, 2, 3));
    assert(te.Extract!HasPrimaryUDA == Vec3(1, 2, 3));
    assert(te.Extract!(byUDA!(Slot(2))) == 202);
    te.Extract!(byUDA!(Slot(3))) = 999;
    assert(te.slotThree == 999);

    // Ambiguous predicate
    static assert(!hasExtract!(TaggedEntity, isIntegral)); // slotTwo & slotThree both depth 0!
    static assert(!__traits(compiles, te.Extract!isIntegral));
}

// ===========================================================================
// 7b. Adversarial D Edge Cases (inout calls, opDispatch, alias chains, copies, **)
// ===========================================================================

struct InoutCaller
{
    Health health;
    int checkRead() inout { return this.Extract!"readHp"(); }
    int checkScaled() inout { return this.Extract!"scaledHp"(2); }
}

struct DynDispatch
{
    int realField = 7;
    int opDispatch(string s)() { return 999; }
}

struct WithOpDispatch
{
    DynDispatch dyn;
    int target = 42;
}

struct ChainC { int leaf = 123; }
struct ChainB { ChainC c; alias c this; }
struct ChainA { ChainB b; alias b this; }

struct CyclicAliasThis
{
    CyclicAliasThis* next;
    int v = 5;
    alias next this;
}

struct AliasedField
{
    int actual = 88;
    alias legacyName = actual;
}

struct DoublePtr
{
    Transform** pp;
}

struct ArgCopyCount
{
    int v;
    static int copies = 0;
    this(int x) { v = x; }
    this(ref return scope const ArgCopyCount rhs) { v = rhs.v; copies++; }
}

struct ArgReceiver
{
    int takeByVal(ArgCopyCount a) { return a.v; }
    int takeByRef(ref ArgCopyCount a) { return a.v; }
}

struct ArgOuter { ArgReceiver r; }

void testAdversarialCases()
{
    // inout method call forwarding
    InoutCaller ic;
    const InoutCaller cic = ic;
    assert(ic.checkRead() == 100);
    assert(cic.checkRead() == 100);
    assert(cic.checkScaled() == 200);

    // opDispatch interaction:
    // Depth-0 real fields beat depth-1 opDispatch; unknown names DO match opDispatch!
    WithOpDispatch wod;
    assert(wod.Extract!"target" == 42);
    assert(wod.Extract!"realField" == 7);
    assert(wod.Extract!"synthesizedByOpDispatch" == 999);

    // Multi-level alias this chain
    ChainA ca;
    assert(ca.Extract!"leaf" == 123);
    assert(ca.Extract!ChainC.leaf == 123);
    ca.Extract!ChainC.leaf = 456;
    assert(ca.b.c.leaf == 456);

    // Cyclic alias this: direct call `Extract!"v"(cat)` works cleanly (no infinite recursion);
    // note UFCS `cat.Extract!"v"` hits D's own cyclic-alias-this identifier resolution limit.
    CyclicAliasThis cat;
    assert(Extract!"v"(cat) == 5);
    static assert(!hasExtract!(CyclicAliasThis, "missing"));

    // Member alias (`alias legacyName = actual`) works on RHS and LHS!
    AliasedField af;
    assert(af.Extract!"legacyName" == 88);
    af.Extract!"legacyName" = 99;
    assert(af.actual == 99);

    // Enum & static immutable fields by name (RHS works, LHS rejected)
    Vec2 v2;
    assert(v2.Extract!"zero" == Vec2(0, 0));
    assert(Vec3().Extract!"origin" == Vec3(0, 0, 0));
    static assert(!__traits(compiles, v2.Extract!"zero" = Vec2(1, 1)));
    static assert(!__traits(compiles, Vec3().Extract!"origin" = Vec3(1, 1, 1)));

    // Double pointer `Transform**`: does NOT over-deref (matches D `.`), matches `Transform**` directly
    static assert(!hasExtract!(DoublePtr, "pos"));
    static assert(hasExtract!(DoublePtr, Transform**));

    // Zero extra copies when forwarding rvalue AND lvalue copy-ctor args to member functions!
    ArgOuter ao;
    ArgCopyCount.copies = 0;
    assert(ao.Extract!"takeByVal"(ArgCopyCount(11)) == 11);
    assert(ArgCopyCount.copies == 0);

    auto lval = ArgCopyCount(22);
    ArgCopyCount.copies = 0;
    assert(ao.Extract!"takeByRef"(lval) == 22);
    assert(ArgCopyCount.copies == 0);
}

// ===========================================================================
// 8. Visibility (Cross-Module & Same-Module)
// ===========================================================================

struct SameModulePriv
{
    private int localSecret = 123;
    public int localPub = 456;
}

void testVisibility()
{
    // Cross-module public works
    Encapsulated enc;
    assert(enc.Extract!"visible" == 7);
    enc.Extract!"visible" = 70;
    assert(enc.visible == 70);

    // Cross-module private direct field & private intermediate container fail at instantiation
    static assert(!__traits(compiles, enc.Extract!"secret"));
    static assert(!__traits(compiles, enc.Extract!"pos")); // looks through private `hiddenTransform`, fails on access

    // Shallower public field beats deeper private field cleanly!
    ShadowedPrivate sp;
    assert(sp.Extract!"pos" == Vec3(9, 9, 9));

    // Same-module private field:
    // Non-public/export fields are skipped by `RelIndex`, so they neither match nor shadow.
    SameModulePriv smp;
    assert(smp.Extract!"localPub" == 456);
    static assert(!hasExtract!(SameModulePriv, "localSecret"));
    static assert(!__traits(compiles, smp.Extract!"localSecret"));

    // Issue #1 Item 2: cross-module private fields must not hide or tie with public members
    Vault v;
    assert(v.Extract!"open" == 1);
    assert(v.Extract!"peek"() == 7);
    static assert(!hasExtract!(Vault, "secret"));
    static assert(!__traits(compiles, v.Extract!"secret"));

    Guarded g;
    g.shown.open = 42;
    assert(g.Extract!"open" == 42);
    static assert(extractPath!(Guarded, "open") == ".shown.open");
    assert(g.Extract!"peek"() == 7);
    static assert(hasExtract!(Guarded, "open"));

    PrivateAliasThis pat;
    pat.shown.open = 88;
    assert(pat.Extract!"open" == 88);
    static assert(extractPath!(PrivateAliasThis, "open") == ".shown.open");
}

// ===========================================================================
// 8b. Issue #1 Tests: Null-Safe `tryExtract`/`tryApply`, Callable Hint, Ptr Ranking
// ===========================================================================

struct DeepTag {}

struct PtrInner
{
    int pad = 111;
    @DeepTag int deep = 222;
    int onlyInPtr = 333;
}

struct ViaPtr
{
    PtrInner* p;
    int id = 10;
}

struct PtrLink
{
    PtrInner* leaf;
}

struct PtrHead
{
    PtrLink* link;
}

struct HoldsClass
{
    EntityDerived cls;
    int tag = 5;
}

struct WrapVal
{
    int deep = 444;
}

struct TwoDeepWrap
{
    WrapVal wrap;
}

struct PtrTie
{
    PtrInner* p;
    WrapVal w;
}

struct PtrBeatsTwoDeep
{
    PtrInner* p;
    TwoDeepWrap td;
}

struct TwoPtrsTie
{
    PtrInner* a;
    PtrInner* b;
}

struct WrapId
{
    int id = 999;
}

struct ClassTie
{
    EntityDerived c;
    WrapId w;
}

float freeLenFn(Vec3 v) @safe pure nothrow @nogc { return v.x + v.y + v.z; }
void bumpDeep(ref PtrInner inner, int delta) @safe pure nothrow @nogc { inner.deep += delta; }

void testIssue1Behaviors()
{
    // --- Item 1: `tryExtract` & `tryApply` through null pointers / classes ---
    ViaPtr vp; // vp.p is null
    assert(vp.tryExtract!"deep" is null);
    assert(vp.tryExtract!PtrInner is null);
    assert(vp.tryExtract!(byUDA!DeepTag) is null);
    // Asking for the pointer field itself returns a valid PtrInner** (non-null!)
    auto pp = vp.tryExtract!"p";
    assert(pp !is null && *pp is null);
    // `tryApply` through a null pointer returns false safely instead of faulting
    assert(!vp.tryApply!bumpDeep(5));

    PtrInner inner;
    vp.p = &inner;
    auto q = vp.tryExtract!"deep";
    assert(q !is null && *q == 222);
    *q = 555;
    assert(inner.deep == 555);
    assert(vp.tryExtract!PtrInner is &inner);
    auto uq = vp.tryExtract!(byUDA!DeepTag);
    assert(uq !is null && *uq == 555);
    assert(vp.tryApply!bumpDeep(10));
    assert(inner.deep == 565);

    // Const qualifier preservation on null-guarded `tryExtract`
    const(ViaPtr) cvpNull;
    static assert(is(typeof(cvpNull.tryExtract!"deep") == const(int)*));
    assert(cvpNull.tryExtract!"deep" is null);
    const(ViaPtr) cvpValid = ViaPtr(&inner, 10);
    auto cq = cvpValid.tryExtract!"deep";
    assert(cq !is null && *cq == 565);

    // Top-level null pointer
    ViaPtr* topNull = null;
    assert(topNull.tryExtract!"id" is null);
    assert(topNull.tryExtract!"deep" is null);
    assert(topNull.tryExtract!ViaPtr is null);
    assert(topNull.tryExtract!PtrInner is null);
    ViaPtr* topValid = &vp;
    assert(topValid.tryExtract!"deep" is &inner.deep);

    // Chained null pointers (hop 1 null -> null; hop 1 valid & hop 2 null -> null; both valid -> non-null)
    PtrHead n1;
    assert(n1.tryExtract!"deep" is null);
    PtrLink n2;
    n1.link = &n2;
    assert(n1.tryExtract!"deep" is null);
    n2.leaf = &inner;
    assert(n1.tryExtract!"deep" is &inner.deep);

    // Null class field & top-level null class
    HoldsClass hc; // hc.cls is null
    assert(hc.tryExtract!"id" is null);
    assert(hc.tryExtract!Transform is null);
    hc.cls = new EntityDerived();
    assert(hc.tryExtract!"id" !is null && *hc.tryExtract!"id" == 100);
    assert(hc.tryExtract!Transform !is null);

    EntityDerived nullCls = null;
    assert(nullCls.tryExtract!"id" is null);
    assert(nullCls.tryExtract!Transform is null);

    // --- Item 4: Non-template free function rejected as predicate ---
    static assert(!hasExtract!(Player, freeLenFn));
    static assert(!__traits(compiles, Player.init.Extract!freeLenFn));

    // --- Item 5: Pointer/class indirection ranks behind value-struct hops ---
    PtrTie pt = PtrTie(&inner, WrapVal(444));
    assert(pt.Extract!"deep" == 444);
    static assert(extractPath!(PtrTie, "deep") == ".w.deep");
    assert(pt.Extract!"onlyInPtr" == 333);
    static assert(extractPath!(PtrTie, "onlyInPtr") == ".p.onlyInPtr");

    // 1 pointer hop (depth 3) still beats 2 value-struct hops (depth 4)
    PtrBeatsTwoDeep p2d = PtrBeatsTwoDeep(&inner, TwoDeepWrap(WrapVal(444)));
    assert(p2d.Extract!"deep" == 565);
    static assert(extractPath!(PtrBeatsTwoDeep, "deep") == ".p.deep");

    // Two sibling pointers still tie (ambiguous)
    static assert(!hasExtract!(TwoPtrsTie, "deep"));

    // Class field (depth 3) ranks behind value-struct field (depth 2)
    ClassTie ct = ClassTie(new EntityDerived(), WrapId(999));
    assert(ct.Extract!"id" == 999);
    static assert(extractPath!(ClassTie, "id") == ".w.id");

    // --- Follow-up Item 1: Callable data fields (fn ptr, delegate, opCall functor) + field writes ---
    static int dblFn(int x) @safe pure nothrow @nogc { return x * 2; }
    static struct Adder { int bias = 10; int opCall(int x) const @safe pure nothrow @nogc { return bias + x; } }
    static struct CallableHolder
    {
        int function(int) @safe pure nothrow @nogc fp;
        int delegate(int) @safe pure nothrow @nogc dg;
        Adder adder;
        int plainField = 5;
    }
    static struct OuterCallable { CallableHolder ch; }

    int factor = 3;
    OuterCallable oc;
    oc.ch.fp = &dblFn;
    oc.ch.dg = (int x) @safe pure nothrow @nogc => x * factor;
    assert(oc.Extract!"fp"(7) == 14);
    assert(oc.Extract!"dg"(7) == 21);
    assert(oc.Extract!"adder"(7) == 17);
    // Plain data field on a struct that also has callables: LHS write works, call syntax rejected!
    oc.Extract!"plainField" = 99;
    assert(oc.ch.plainField == 99);
    static assert(!__traits(compiles, oc.Extract!"plainField"(123)));
    static assert(!hasExtract!(OuterCallable, "plainField", int));
    static assert(hasExtract!(OuterCallable, "fp", int));
    static assert(hasExtract!(OuterCallable, "dg", int));
    static assert(hasExtract!(OuterCallable, "adder", int));
}

// ===========================================================================
// 9. Optional Bitfields Test (enabled when compiled with `-version=TestBitfields -preview=bitfields`)
// ===========================================================================

version (TestBitfields)
{
    struct Flags
    {
        uint kind : 4;
        uint level : 4;
    }

    struct WithFlags
    {
        Flags flags;
    }

    void testBitfields()
    {
        WithFlags wf;
        wf.flags.kind = 5;
        wf.flags.level = 11;
        // RHS read works (auto ref degrades cleanly to by-value return)
        assert(wf.Extract!"kind" == 5);
        assert(wf.Extract!"level" == 11);
        // LHS assignment cannot bind `ref` to a bitfield -> cleanly rejected!
        static assert(!__traits(compiles, wf.Extract!"kind" = 2));
    }
}

void main()
{
    testValueStructs();
    testValueCategories();
    testQualifiers();
    testNonStructContainers();
    testCyclesAndDiamonds();
    testCallablesAndProperties();
    testTypeAndPredicates();
    testAdversarialCases();
    testVisibility();
    testIssue1Behaviors();

    version (TestBitfields)
        testBitfields();

    printf("ALL EXTRACT TESTS PASSED!\n");
}
