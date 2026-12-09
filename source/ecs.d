/**
 * Data-Oriented ECS Companion Module for `extract`.
 *
 * Zero Phobos imports (`@nogc`, `nothrow`, `-betterC` compatible).
 *
 * Enables seamless progression along the AoS -> Clustered AoS -> Clustered SoA ladder
 * with ZERO call-site churn:
 *   1. Compile-time layout diagnostics (`componentByteRange`, `systemFootprint`,
 *      `fitsInCacheLine`, `formatFootprint`) to detect cache-line bloat and enforce
 *      hot/cold clustering invariants via `static assert`.
 *   2. Clustered columnar storage (`SoA!Entity`): one contiguous buffer per top-level
 *      field (or hot cluster struct) of `Entity`, with `RowRef` handles compatible
 *      with `Extract`, `tryExtract`, `Apply`, and `tryApply`.
 *   3. Unified system execution (`ApplyEach!fn`, `dispatchSystem!fn`): runs identical
 *      system calls across AoS slices (`Entity[]`), single entities, AND `SoA!Entity`
 *      stores—automatically hoisting ONLY the touched columns on `SoA!Entity` and
 *      compile-time skipping non-matching archetypes in heterogeneous worlds.
 */
module ecs;

import extract;
import core.stdc.stdlib : malloc, realloc, free;
import core.stdc.string : memcpy;

// ---------------------------------------------------------------------------
// 1. Compile-Time Data-Oriented Layout Diagnostics
// ---------------------------------------------------------------------------

struct ByteRange
{
    size_t offset;
    size_t size;
    bool inlineInStruct; /// false if reached through a pointer/class indirection or property
}

struct LayoutFootprint
{
    size_t entityBytes;
    size_t componentCount;
    size_t usefulBytes;
    size_t minOffset;
    size_t maxEnd;
    size_t spanBytes;
    size_t cacheLinesTouched;
    size_t indirectCount;
    size_t lineUtilizationPct;
    size_t entityUtilizationPct;
}

/// Compute the compile-time byte offset and size of `Target` inside value struct `Entity`.
template componentByteRange(Entity, Target)
if (is(Entity == struct))
{
    enum string expr = extractTypeExpr!(Entity, Target);
    enum ByteRange componentByteRange = calcExprByteRange!(Entity, expr)();
}

private ByteRange calcExprByteRange(Entity, string expr)()
{
    if (__ctfe)
    {
        static if (expr == "obj")
            return ByteRange(0, Entity.sizeof, true);
        else static if (expr.length < 4 || expr[0 .. 4] != "obj.")
            return ByteRange(0, 0, false); // deref `(*obj...)` or upcast -> not inline
        else
            return walkStepsOffset!(Entity, expr[4 .. $])(0);
    }
    return ByteRange.init;
}

private ByteRange walkStepsOffset(CurT, string rest)(size_t accOffset)
{
    if (__ctfe)
    {
        enum size_t dot = () {
            foreach (i; 0 .. rest.length)
                if (rest[i] == '.') return i;
            return rest.length;
        }();
        enum string step = rest[0 .. dot];
        enum string tail = (dot < rest.length) ? rest[dot + 1 .. $] : "";

        // Resolve step field offset on CurT (works for named fields and `.tupleof[N]`)
        static if (step.length >= 9 && step[0 .. 8] == "tupleof[")
        {
            enum size_t idx = parseSizeCTFE(step[8 .. $ - 1]);
            alias NextT = typeof(CurT.tupleof[idx]);
            enum size_t stepOff = CurT.tupleof[idx].offsetof;
        }
        else static if (__traits(compiles, mixin("CurT." ~ step ~ ".offsetof")))
        {
            alias NextT = typeof(mixin("CurT.init." ~ step));
            enum size_t stepOff = mixin("CurT." ~ step ~ ".offsetof");
        }
        else
        {
            return ByteRange(0, 0, false); // property / method / non-field step
        }

        static if (tail.length == 0)
        {
            return ByteRange(accOffset + stepOff, NextT.sizeof, true);
        }
        else static if (is(NextT == struct) || is(NextT == union))
        {
            return walkStepsOffset!(NextT, tail)(accOffset + stepOff);
        }
        else
        {
            return ByteRange(0, 0, false); // crossed pointer or class indirection
        }
    }
    return ByteRange.init;
}

private size_t parseSizeCTFE(string s)
{
    if (__ctfe)
    {
        size_t v = 0;
        foreach (c; s)
            v = v * 10 + cast(size_t)(c - '0');
        return v;
    }
    return 0;
}

/// Compute the AoS cache-line footprint of running concrete system `fn` on `Entity`.
template systemFootprint(Entity, alias fn, ExtraArgs...)
if (is(Entity == struct))
{
    enum exprs = applyComponentExprs!(Entity, fn, ExtraArgs);
    enum LayoutFootprint systemFootprint = () {
        if (__ctfe)
        {
            LayoutFootprint fp;
            fp.entityBytes = Entity.sizeof;
            fp.componentCount = exprs.length;
            fp.minOffset = size_t.max;
            fp.maxEnd = 0;

            size_t[] touchedLines;

            static foreach (i; 0 .. exprs.length)
            {{
                enum br = calcExprByteRange!(Entity, exprs[i])();
                static if (!br.inlineInStruct)
                {
                    fp.indirectCount++;
                }
                else
                {
                    fp.usefulBytes += br.size;
                    if (br.offset < fp.minOffset) fp.minOffset = br.offset;
                    if (br.offset + br.size > fp.maxEnd) fp.maxEnd = br.offset + br.size;

                    if (br.size > 0)
                    {
                        size_t firstLine = br.offset / 64;
                        size_t lastLine = (br.offset + br.size - 1) / 64;
                        foreach (ln; firstLine .. lastLine + 1)
                        {
                            bool seen = false;
                            foreach (prev; touchedLines)
                                if (prev == ln) { seen = true; break; }
                            if (!seen)
                                touchedLines ~= ln;
                        }
                    }
                }
            }}

            if (fp.minOffset == size_t.max)
            {
                fp.minOffset = 0;
                fp.spanBytes = 0;
            }
            else
            {
                fp.spanBytes = fp.maxEnd - fp.minOffset;
            }

            fp.cacheLinesTouched = touchedLines.length;
            if (fp.cacheLinesTouched > 0)
                fp.lineUtilizationPct = (fp.usefulBytes * 100) / (fp.cacheLinesTouched * 64);
            if (fp.entityBytes > 0)
                fp.entityUtilizationPct = (fp.usefulBytes * 100) / fp.entityBytes;
            return fp;
        }
        return LayoutFootprint.init;
    }();
}

/// Compile-time DOD guard: true iff every component touched by `fn` is inline in `Entity`
/// and fits within a single 64-byte cache line (`static assert(fitsInCacheLine!(HotPlayer, integrate, float));`).
template fitsInCacheLine(Entity, alias fn, ExtraArgs...)
if (is(Entity == struct))
{
    enum fp = systemFootprint!(Entity, fn, ExtraArgs);
    enum bool fitsInCacheLine =
        fp.indirectCount == 0 && fp.spanBytes <= 64 && fp.cacheLinesTouched <= 1;
}

private string utoaCTFE(size_t n)
{
    if (__ctfe)
    {
        if (n == 0) return "0";
        char[24] buf = void;
        size_t i = buf.length;
        while (n > 0)
        {
            buf[--i] = cast(char)('0' + (n % 10));
            n /= 10;
        }
        return buf[i .. $].idup;
    }
    return null;
}

/// Human-readable compile-time report suitable for `pragma(msg, formatFootprint!(...))`.
template formatFootprint(Entity, alias fn, ExtraArgs...)
if (is(Entity == struct))
{
    enum fp = systemFootprint!(Entity, fn, ExtraArgs);
    enum string formatFootprint =
        Entity.stringof ~ " x " ~ __traits(identifier, fn) ~ ": " ~
        utoaCTFE(fp.usefulBytes) ~ "B useful / " ~ utoaCTFE(fp.entityBytes) ~ "B entity (" ~
        utoaCTFE(fp.entityUtilizationPct) ~ "%), span=" ~ utoaCTFE(fp.spanBytes) ~ "B [" ~
        utoaCTFE(fp.minOffset) ~ ".." ~ utoaCTFE(fp.maxEnd) ~ "], " ~
        utoaCTFE(fp.cacheLinesTouched) ~ " cache line(s) (" ~
        utoaCTFE(fp.lineUtilizationPct) ~ "% line util), indirect=" ~
        utoaCTFE(fp.indirectCount);
}

// ---------------------------------------------------------------------------
// 2. Clustered Columnar Store (`SoA!Entity`)
// ---------------------------------------------------------------------------

private template isSoAStore(T)
{
    static if (__traits(hasMember, T, "__isSoAStore"))
        enum bool isSoAStore = T.__isSoAStore;
    else
        enum bool isSoAStore = false;
}

/// Clustered Structure-of-Arrays container derived automatically from `Entity`'s
/// top-level fields (each top-level field or cluster struct gets one contiguous column).
///
/// Example:
///   struct Kinematics { Position pos; Velocity vel; } // hot cluster!
///   struct Player     { Kinematics kin; Health hp; Inventory inv; }
///   SoA!Player players; // 3 contiguous columns: Kinematics*, Health*, Inventory*
///
///   players.ApplyEach!integrate(dt); // hoists ONLY `Kinematics*` (1 linear stream!)
///   players[i].Extract!Inventory;    // cold ad-hoc access via RowRef works unchanged!
struct SoA(Entity)
if (is(Entity == struct))
{
    enum bool __isSoAStore = true;
    alias RowType = Entity;

    private enum size_t numCols = Entity.tupleof.length;

    // One contiguous typed pointer per top-level field (cluster) of Entity
    static foreach (c; 0 .. numCols)
    {
        mixin("private typeof(Entity.tupleof[" ~ utoaCTFE(c) ~ "])* _col_" ~ utoaCTFE(c) ~ " = null;");
    }

    private size_t _len = 0;
    private size_t _cap = 0;

    @disable this(this);

    ~this() nothrow @nogc
    {
        static foreach (c; 0 .. numCols)
        {
            if (mixin("_col_" ~ utoaCTFE(c)) !is null)
            {
                free(mixin("_col_" ~ utoaCTFE(c)));
                mixin("_col_" ~ utoaCTFE(c)) = null;
            }
        }
        _len = 0;
        _cap = 0;
    }

    pragma(inline, true)
    size_t length() const @safe pure nothrow @nogc { return _len; }

    pragma(inline, true)
    size_t capacity() const @safe pure nothrow @nogc { return _cap; }

    void reserve(size_t newCap) nothrow @nogc
    {
        if (newCap <= _cap) return;
        size_t allocCap = _cap == 0 ? 16 : _cap;
        while (allocCap < newCap) allocCap *= 2;

        static foreach (c; 0 .. numCols)
        {{
            alias ColT = typeof(Entity.tupleof[c]);
            auto p = cast(ColT*) realloc(mixin("_col_" ~ utoaCTFE(c)), allocCap * ColT.sizeof);
            assert(p !is null, "SoA column allocation failed");
            mixin("_col_" ~ utoaCTFE(c)) = p;
        }}
        _cap = allocCap;
    }

    /// Append an entity, splitting its top-level fields/clusters into contiguous columns.
    size_t push(Entity e) nothrow @nogc
    {
        if (_len == _cap)
            reserve(_cap == 0 ? 16 : _cap * 2);
        size_t idx = _len++;
        static foreach (c; 0 .. numCols)
        {
            mixin("_col_" ~ utoaCTFE(c))[idx] = e.tupleof[c];
        }
        return idx;
    }

    /// Append a default-initialized entity and return its row index.
    size_t emplaceDefault() nothrow @nogc
    {
        return push(Entity.init);
    }

    /// O(1) dense ECS removal: swaps the last row into `idx` across every column.
    void swapRemove(size_t idx) nothrow @nogc
    {
        assert(idx < _len, "SoA swapRemove index out of bounds");
        size_t last = _len - 1;
        if (idx != last)
        {
            static foreach (c; 0 .. numCols)
            {
                mixin("_col_" ~ utoaCTFE(c))[idx] = mixin("_col_" ~ utoaCTFE(c))[last];
            }
        }
        _len = last;
    }

    void clear() @safe pure nothrow @nogc
    {
        _len = 0;
    }

    /// Direct pointer to column `c` (used by `ApplyEach` to hoist only touched columns).
    pragma(inline, true)
    inout(typeof(Entity.tupleof[c]))* colPtr(size_t c)() inout @safe pure nothrow @nogc
    if (c < numCols)
    {
        return mixin("_col_" ~ utoaCTFE(c));
    }

    /// Contiguous slice over column `c`.
    pragma(inline, true)
    inout(typeof(Entity.tupleof[c]))[] col(size_t c)() inout pure nothrow @nogc
    if (c < numCols)
    {
        return mixin("_col_" ~ utoaCTFE(c))[0 .. _len];
    }

    /// Contiguous slice for the top-level column matching exact type `ColTarget`.
    pragma(inline, true)
    auto column(ColTarget)() inout pure nothrow @nogc
    {
        enum int found = () {
            int idx = -1;
            int count = 0;
            static foreach (c; 0 .. numCols)
            {
                static if (is(typeof(Entity.tupleof[c]) == ColTarget))
                {
                    idx = cast(int) c;
                    count++;
                }
            }
            return count == 1 ? idx : (count == 0 ? -1 : -2);
        }();
        static assert(found != -1,
            Entity.stringof ~ " has no direct top-level column of type `" ~ ColTarget.stringof ~ "`");
        static assert(found != -2,
            "top-level column of type `" ~ ColTarget.stringof ~ "` is ambiguous in " ~ Entity.stringof);
        return col!(cast(size_t) found)();
    }

    /// Reconstruct a full AoS `Entity` value from row `idx` (qualifier-preserving via `inout`).
    inout(Entity) toStruct(size_t idx) inout nothrow @nogc
    {
        assert(idx < _len, "SoA toStruct index out of bounds");
        enum string ctorArgs = () {
            if (__ctfe)
            {
                string s;
                foreach (c; 0 .. numCols)
                {
                    if (c > 0) s ~= ", ";
                    s ~= "_col_" ~ utoaCTFE(c) ~ "[idx]";
                }
                return s;
            }
            return null;
        }();
        return mixin("inout(Entity)(" ~ ctorArgs ~ ")");
    }

    /// Lightweight row handle compatible with `Extract`, `tryExtract`, `Apply`, and `tryApply`.
    struct RowRef
    {
        enum bool __isExtractRowRef = true;
        alias __ExtractRowType = Entity;

        private SoA* _store;
        private size_t _idx;

        pragma(inline, true)
        ref typeof(Entity.tupleof[c]) __colAt(size_t c)() @trusted pure nothrow @nogc
        if (c < numCols)
        {
            return _store.colPtr!c()[_idx];
        }

        pragma(inline, true)
        ref const(typeof(Entity.tupleof[c])) __colAt(size_t c)() const @trusted pure nothrow @nogc
        if (c < numCols)
        {
            return _store.colPtr!c()[_idx];
        }

        inout(Entity) toStruct() inout nothrow @nogc
        {
            return _store.toStruct(_idx);
        }
    }

    pragma(inline, true)
    RowRef opIndex(size_t idx) return @safe pure nothrow @nogc
    {
        assert(idx < _len, "SoA index out of bounds");
        return RowRef(&this, idx);
    }

    pragma(inline, true)
    const(RowRef) opIndex(size_t idx) const return nothrow @nogc
    {
        assert(idx < _len, "SoA index out of bounds");
        return const(RowRef)(cast(SoA*) &this, idx);
    }
}

// ---------------------------------------------------------------------------
// 3. Column-Path Splitting for Hoisted SoA Loops
// ---------------------------------------------------------------------------

private struct ColSplit
{
    int colIdx;    // top-level column index in Entity (-1 if whole struct)
    string subExpr; // suffix after the column element, e.g. `""` or `".position"`
    bool derefWrap; // true if the original expression was `(*obj.col...)`
}

private ColSplit splitRowExpr(Entity)(string expr)
{
    if (__ctfe)
    {
        if (expr == "obj")
            return ColSplit(-1, "", false);

        if (expr.length >= 2 && expr[0] == '(' && expr[1] == '*' && expr[$ - 1] == ')')
        {
            auto inner = splitRowExpr!Entity(expr[2 .. $ - 1]);
            inner.derefWrap = true;
            return inner;
        }

        if (expr.length > 4 && expr[0 .. 4] == "obj.")
        {
            string afterObj = expr[4 .. $];
            if (afterObj.length >= 9 && afterObj[0 .. 8] == "tupleof[")
            {
                size_t close = 8;
                while (close < afterObj.length && afterObj[close] != ']')
                    close++;
                int ci = cast(int) parseSizeCTFE(afterObj[8 .. close]);
                string rest = (close + 1 < afterObj.length) ? afterObj[close + 1 .. $] : "";
                return ColSplit(ci, rest, false);
            }

            size_t dot = 0;
            while (dot < afterObj.length && afterObj[dot] != '.')
                dot++;
            string firstName = afterObj[0 .. dot];
            string rest = (dot < afterObj.length) ? afterObj[dot .. $] : "";
            static foreach (ci, alias _ef; Entity.tupleof)
            {
                if (__traits(identifier, _ef) == firstName)
                    return ColSplit(cast(int) ci, rest, false);
            }
        }
    }
    return ColSplit(-1, "", false);
}

// ---------------------------------------------------------------------------
// 4. Unified System Execution (`ApplyEach` & Heterogeneous `dispatchSystem`)
// ---------------------------------------------------------------------------

/// Apply system `fn` across every element of an AoS slice (`Entity[]`), static array,
/// or `SoA!Entity` store.
///
/// - On AoS (`Entity[]`): monomorphized `foreach (ref e; pool) e.Apply!fn(extraArgs);`.
/// - On `SoA!Entity`: resolves each component parameter of `fn` to its `(colIdx, subExpr)`,
///   hoists ONLY the touched column pointers outside the loop (sharing one pointer when
///   co-clustered components live in the same column struct!), and runs a flat indexed loop.
pragma(inline, true)
void ApplyEach(alias fn, Pool, ExtraArgs...)(auto ref Pool pool, auto ref ExtraArgs extraArgs)
{
    static if (isSoAStore!Pool)
    {
        alias Entity = Pool.RowType;
        static if (__traits(compiles, applyComponentExprs!(Entity, fn, ExtraArgs)))
        {
            enum exprs = applyComponentExprs!(Entity, fn, ExtraArgs);
            enum ColSplit[exprs.length] splits = () {
                ColSplit[exprs.length] arr;
                static foreach (i; 0 .. exprs.length)
                    arr[i] = splitRowExpr!Entity(exprs[i]);
                return arr;
            }();

            // Check if all extracted components map cleanly to columns (not whole Entity `<self>`)
            enum bool allColumnar = () {
                foreach (sp; splits)
                    if (sp.colIdx < 0) return false;
                return true;
            }();

            // Deduplicate touched column indices and hoist ONLY those column pointers
            static if (allColumnar)
            {
                enum int[] uniqueCols = () {
                    if (__ctfe)
                    {
                        int[] cols;
                        foreach (sp; splits)
                        {
                            bool seen = false;
                            foreach (prev; cols)
                                if (prev == sp.colIdx) { seen = true; break; }
                            if (!seen)
                                cols ~= sp.colIdx;
                        }
                        return cols;
                    }
                    return null;
                }();

                static foreach (uc; uniqueCols)
                {
                    mixin("auto _c" ~ utoaCTFE(cast(size_t) uc) ~ " = pool.colPtr!" ~ utoaCTFE(cast(size_t) uc) ~ "();");
                }

                enum string callExpr = () {
                    if (__ctfe)
                    {
                        string s = "fn(";
                        foreach (i, sp; splits)
                        {
                            if (i > 0) s ~= ", ";
                            string elem = "_c" ~ utoaCTFE(cast(size_t) sp.colIdx) ~ "[_i]" ~ sp.subExpr;
                            s ~= sp.derefWrap ? ("(*" ~ elem ~ ")") : elem;
                        }
                        static foreach (j; 0 .. ExtraArgs.length)
                        {
                            s ~= ", extraArgs[" ~ utoaCTFE(j) ~ "]";
                        }
                        s ~= ");";
                        return s;
                    }
                    return null;
                }();

                immutable size_t n = pool.length;
                foreach (_i; 0 .. n)
                {
                    mixin(callExpr);
                }
            }
            else
            {
                // Fallback when `fn` takes the whole `Entity` struct by value
                foreach (_i; 0 .. pool.length)
                {
                    auto row = pool[_i];
                    row.Apply!fn(extraArgs);
                }
            }
        }
        else
        {
            // Template or overloaded free function fallback via RowRef
            foreach (_i; 0 .. pool.length)
            {
                auto row = pool[_i];
                row.Apply!fn(extraArgs);
            }
        }
    }
    else static if (isChunkedSoA!Pool)
    {
        alias Entity = Pool.RowType;
        enum size_t W = Pool.laneWidth;
        static if (__traits(compiles, applyComponentExprs!(Entity, fn, ExtraArgs)))
        {
            enum exprs = applyComponentExprs!(Entity, fn, ExtraArgs);
            enum ColSplit[exprs.length] splits = () {
                if (__ctfe)
                {
                    ColSplit[exprs.length] arr;
                    static foreach (i; 0 .. exprs.length)
                        arr[i] = splitRowExpr!Entity(exprs[i]);
                    return arr;
                }
                return (ColSplit[exprs.length]).init;
            }();

            enum bool allColumnar = () {
                if (__ctfe)
                {
                    foreach (sp; splits)
                        if (sp.colIdx < 0) return false;
                    return true;
                }
                return false;
            }();

            static if (allColumnar)
            {
                enum string laneCallExpr = () {
                    if (__ctfe)
                    {
                        string s = "fn(";
                        foreach (i, sp; splits)
                        {
                            if (i > 0) s ~= ", ";
                            string elem = "_ch._col_" ~ utoaCTFE(cast(size_t) sp.colIdx) ~ "[_lane]" ~ sp.subExpr;
                            s ~= sp.derefWrap ? ("(*" ~ elem ~ ")") : elem;
                        }
                        static foreach (j; 0 .. ExtraArgs.length)
                            s ~= ", extraArgs[" ~ utoaCTFE(j) ~ "]";
                        s ~= ");";
                        return s;
                    }
                    return null;
                }();

                immutable size_t n = pool.length;
                immutable size_t fullChunks = n / W;
                immutable size_t rem = n % W;
                auto chunks = pool.chunksPtr();

                // Constant-trip-count full SIMD chunks (aligned to 32 bytes, zero remainder checks)
                foreach (_ci; 0 .. fullChunks)
                {
                    auto _ch = &chunks[_ci];
                    foreach (_lane; 0 .. W)
                    {
                        mixin(laneCallExpr);
                    }
                }
                if (rem > 0)
                {
                    auto _ch = &chunks[fullChunks];
                    foreach (_lane; 0 .. rem)
                    {
                        mixin(laneCallExpr);
                    }
                }
            }
            else
            {
                foreach (_i; 0 .. pool.length)
                {
                    auto row = pool[_i];
                    row.Apply!fn(extraArgs);
                }
            }
        }
        else
        {
            foreach (_i; 0 .. pool.length)
            {
                auto row = pool[_i];
                row.Apply!fn(extraArgs);
            }
        }
    }
    else static if (isSparseColumn!Pool)
    {
        foreach (ref c; pool.dense())
            c.Apply!fn(extraArgs);
    }
    else static if (is(Pool : E[], E))
    {
        foreach (ref e; pool)
            e.Apply!fn(extraArgs);
    }
    else
    {
        // Single entity
        pool.Apply!fn(extraArgs);
    }
}

/// Curried heterogeneous system runner across any mix of AoS slices, `SoA!Entity` stores,
/// `ChunkedSoA!(Entity, W)` AoSoA stores, `SparseColumn!Component` side-tables, and single entities.
/// Archetypes that do not satisfy `fn` are skipped at compile time (zero instructions emitted).
///
/// Example:
///   dispatchSystem!integrate(players, enemies, chunkedParticles, staticProps, boss)(dt);
template dispatchSystem(alias fn)
{
    auto dispatchSystem(Pools...)(auto ref Pools pools)
    {
        struct Runner
        {
            private template PtrType(P)
            {
                static if (is(P == E[], E))
                    alias PtrType = P; // slices copied as (ptr, len) by value
                else
                    alias PtrType = P*; // SoA / ChunkedSoA / SparseColumn / single structs held by pointer
            }

            static foreach (i; 0 .. Pools.length)
                mixin("PtrType!(Pools[" ~ utoaCTFE(i) ~ "]) _p" ~ utoaCTFE(i) ~ ";");

            void opCall(ExtraArgs...)(auto ref ExtraArgs extraArgs)
            {
                static foreach (i; 0 .. Pools.length)
                {{
                    alias P = Pools[i];
                    static if (isSoAStore!P || isChunkedSoA!P)
                    {
                        static if (hasApply!(P.RowType, fn, ExtraArgs))
                            (*mixin("_p" ~ utoaCTFE(i))).ApplyEach!fn(extraArgs);
                    }
                    else static if (isSparseColumn!P)
                    {
                        static if (hasApply!(P.ComponentType, fn, ExtraArgs))
                            (*mixin("_p" ~ utoaCTFE(i))).ApplyEach!fn(extraArgs);
                    }
                    else static if (is(P == E[], E))
                    {
                        static if (hasApply!(E, fn, ExtraArgs))
                            mixin("_p" ~ utoaCTFE(i)).ApplyEach!fn(extraArgs);
                    }
                    else static if (is(P == E[N], E, size_t N))
                    {
                        static if (hasApply!(E, fn, ExtraArgs))
                            ((*mixin("_p" ~ utoaCTFE(i)))[]).ApplyEach!fn(extraArgs);
                    }
                    else
                    {
                        static if (hasApply!(P, fn, ExtraArgs))
                            (*mixin("_p" ~ utoaCTFE(i))).Apply!fn(extraArgs);
                    }
                }}
            }
        }

        Runner r;
        static foreach (i; 0 .. Pools.length)
        {{
            static if (is(Pools[i] == E[], E))
                mixin("r._p" ~ utoaCTFE(i)) = pools[i];
            else
                mixin("r._p" ~ utoaCTFE(i)) = &pools[i];
        }}
        return r;
    }
}

// ---------------------------------------------------------------------------
// 5. AoSoA — Chunked SIMD Store (`ChunkedSoA!(Entity, W)`)
// ---------------------------------------------------------------------------

private template isChunkedSoA(T)
{
    static if (__traits(hasMember, T, "__isChunkedSoA"))
        enum bool isChunkedSoA = T.__isChunkedSoA;
    else
        enum bool isChunkedSoA = false;
}

/// Portable 32-byte aligned allocation (AVX2-friendly, zero platform imports, `-betterC` clean).
private void* alignedMalloc32()(size_t bytes) nothrow @nogc
{
    if (bytes == 0) return null;
    void* raw = malloc(bytes + 32 + (void*).sizeof);
    if (raw is null) return null;
    size_t addr = cast(size_t) raw + (void*).sizeof;
    size_t aligned = (addr + 31) & ~cast(size_t) 31;
    *(cast(void**) aligned - 1) = raw;
    return cast(void*) aligned;
}

private void alignedFree32()(void* p) nothrow @nogc
{
    if (p !is null)
        free(*(cast(void**) p - 1));
}

/// Array-of-Structures-of-Arrays (AoSoA) container packing `W` entities per 32-byte-aligned
/// SIMD chunk (`W = 8` matches 256-bit AVX2 `float[8]` lanes).
///
/// Combines aligned full-width SIMD streaming (`ApplyEach!fn` runs constant-trip-count `0 .. W`
/// chunk loops) with localized random lookups (all fields of entity `i` live in one chunk).
struct ChunkedSoA(Entity, size_t W = 8)
if (is(Entity == struct) && W >= 1)
{
    enum bool __isChunkedSoA = true;
    enum size_t laneWidth = W;
    alias RowType = Entity;

    private enum size_t numCols = Entity.tupleof.length;

    align(32) struct Chunk
    {
        static foreach (c; 0 .. numCols)
        {
            mixin("typeof(Entity.tupleof[" ~ utoaCTFE(c) ~ "])[W] _col_" ~ utoaCTFE(c) ~ ";");
        }
    }

    private Chunk* _chunks = null;
    private size_t _len = 0;
    private size_t _chunkCap = 0;

    @disable this(this);

    ~this() nothrow @nogc
    {
        alignedFree32(_chunks);
        _chunks = null;
        _len = 0;
        _chunkCap = 0;
    }

    pragma(inline, true)
    size_t length() const @safe pure nothrow @nogc { return _len; }

    pragma(inline, true)
    size_t chunkCount() const @safe pure nothrow @nogc { return (_len + W - 1) / W; }

    pragma(inline, true)
    size_t capacity() const @safe pure nothrow @nogc { return _chunkCap * W; }

    void reserve(size_t newEntityCap) nothrow @nogc
    {
        size_t needChunks = (newEntityCap + W - 1) / W;
        if (needChunks <= _chunkCap) return;
        size_t allocChunks = _chunkCap == 0 ? 4 : _chunkCap;
        while (allocChunks < needChunks) allocChunks *= 2;

        auto next = cast(Chunk*) alignedMalloc32(allocChunks * Chunk.sizeof);
        assert(next !is null, "ChunkedSoA allocation failed");
        size_t usedChunks = chunkCount();
        if (_chunks !is null && usedChunks > 0)
            memcpy(next, _chunks, usedChunks * Chunk.sizeof);
        alignedFree32(_chunks);
        _chunks = next;
        _chunkCap = allocChunks;
    }

    size_t push(Entity e) nothrow @nogc
    {
        if (_len == _chunkCap * W)
            reserve((_chunkCap == 0 ? 4 : _chunkCap * 2) * W);
        size_t idx = _len++;
        size_t ci = idx / W;
        size_t lane = idx % W;
        auto ch = &_chunks[ci];
        static foreach (c; 0 .. numCols)
        {
            mixin("ch._col_" ~ utoaCTFE(c))[lane] = e.tupleof[c];
        }
        return idx;
    }

    void swapRemove(size_t idx) nothrow @nogc
    {
        assert(idx < _len, "ChunkedSoA swapRemove index out of bounds");
        size_t last = _len - 1;
        if (idx != last)
        {
            auto dstCh = &_chunks[idx / W];
            auto srcCh = &_chunks[last / W];
            size_t dl = idx % W;
            size_t sl = last % W;
            static foreach (c; 0 .. numCols)
            {
                mixin("dstCh._col_" ~ utoaCTFE(c))[dl] = mixin("srcCh._col_" ~ utoaCTFE(c))[sl];
            }
        }
        _len = last;
    }

    void clear() @safe pure nothrow @nogc { _len = 0; }

    pragma(inline, true)
    inout(Chunk)* chunksPtr() inout @safe pure nothrow @nogc { return _chunks; }

    inout(Entity) toStruct(size_t idx) inout nothrow @nogc
    {
        assert(idx < _len, "ChunkedSoA toStruct index out of bounds");
        auto ch = &_chunks[idx / W];
        size_t lane = idx % W;
        enum string ctorArgs = () {
            if (__ctfe)
            {
                string s;
                foreach (c; 0 .. numCols)
                {
                    if (c > 0) s ~= ", ";
                    s ~= "ch._col_" ~ utoaCTFE(c) ~ "[lane]";
                }
                return s;
            }
            return null;
        }();
        return mixin("inout(Entity)(" ~ ctorArgs ~ ")");
    }

    /// Lightweight row handle compatible with `Extract`, `tryExtract`, `Apply`, and `tryApply`.
    struct RowRef
    {
        enum bool __isExtractRowRef = true;
        alias __ExtractRowType = Entity;

        private Chunk* _chunk;
        private size_t _lane;

        pragma(inline, true)
        ref typeof(Entity.tupleof[c]) __colAt(size_t c)() @trusted pure nothrow @nogc
        if (c < numCols)
        {
            return mixin("_chunk._col_" ~ utoaCTFE(c))[_lane];
        }

        pragma(inline, true)
        ref const(typeof(Entity.tupleof[c])) __colAt(size_t c)() const @trusted pure nothrow @nogc
        if (c < numCols)
        {
            return mixin("_chunk._col_" ~ utoaCTFE(c))[_lane];
        }

        inout(Entity) toStruct() inout nothrow @nogc
        {
            enum string ctorArgs = () {
                if (__ctfe)
                {
                    string s;
                    foreach (c; 0 .. numCols)
                    {
                        if (c > 0) s ~= ", ";
                        s ~= "_chunk._col_" ~ utoaCTFE(c) ~ "[_lane]";
                    }
                    return s;
                }
                return null;
            }();
            return mixin("inout(Entity)(" ~ ctorArgs ~ ")");
        }
    }

    pragma(inline, true)
    RowRef opIndex(size_t idx) return @trusted pure nothrow @nogc
    {
        assert(idx < _len, "ChunkedSoA index out of bounds");
        return RowRef(&_chunks[idx / W], idx % W);
    }

    pragma(inline, true)
    const(RowRef) opIndex(size_t idx) const return @trusted pure nothrow @nogc
    {
        assert(idx < _len, "ChunkedSoA index out of bounds");
        return const(RowRef)(cast(Chunk*) &_chunks[idx / W], idx % W);
    }
}

// ---------------------------------------------------------------------------
// 6. Compile-Time Co-Access Cluster Analyzer (`SuggestClusters`)
// ---------------------------------------------------------------------------

private template EcsUnqual(T)
{
    static if (is(T U == immutable U))                alias EcsUnqual = U;
    else static if (is(T U == shared inout const U))  alias EcsUnqual = U;
    else static if (is(T U == shared inout U))        alias EcsUnqual = U;
    else static if (is(T U == shared const U))        alias EcsUnqual = U;
    else static if (is(T U == shared U))              alias EcsUnqual = U;
    else static if (is(T U == inout const U))         alias EcsUnqual = U;
    else static if (is(T U == inout U))               alias EcsUnqual = U;
    else static if (is(T U == const U))               alias EcsUnqual = U;
    else                                              alias EcsUnqual = T;
}

private template EcsFnParams(alias fn)
{
    static if (is(typeof(fn) P == __parameters))
        alias EcsFnParams = P;
    else static if (is(typeof(*fn) P == __parameters))
        alias EcsFnParams = P;
    else static if (is(typeof(fn) F == delegate) && is(F P == __parameters))
        alias EcsFnParams = P;
    else
        alias EcsFnParams = void;
}

private template isDirectFieldType(Entity, T)
{
    private static bool _check()
    {
        bool found = false;
        static foreach (alias _ef; Entity.tupleof)
            static if (is(EcsUnqual!(typeof(_ef)) == T))
                found = true;
        return found;
    }
    enum bool isDirectFieldType = _check();
}

struct FieldUsage
{
    size_t colIdx;
    string name;
    string typeName;
    size_t sizeBytes;
    ulong accessMask;   /// bit s = 1 iff system s accesses this top-level field
    ulong writeMask;    /// bit s = 1 iff system s takes a `ref`/`out` param inside this field
}

struct ClusterGroup
{
    ulong accessMask;   /// 0 for cold (untouched) fields; non-zero for exact co-access cluster
    size_t[] colIndices;
    string[] fieldNames;
    size_t totalBytes;
    bool isCold;
}

struct ClusterPlan
{
    string entityName;
    size_t entityBytes;
    size_t hotBytes;
    size_t coldBytes;
    bool hasOrthogonalHotSystems;
    bool suggestHotColdSplit;
    bool suggestSoA;
    FieldUsage[] fields;
    ClusterGroup[] clusters;
    string[] systemNames;
}

/// Analyze how `Systems...` access the top-level fields of `Entity` at compile time.
/// Groups fields with identical co-access bitmasks into cluster candidates, identifies cold
/// fields, and detects orthogonal hot systems where `SoA!Entity` eliminates cross-system waste.
template SuggestClusters(Entity, Systems...)
if (is(Entity == struct) && Systems.length <= 64)
{
    enum ClusterPlan SuggestClusters = () {
        if (__ctfe)
        {
            ClusterPlan plan;
            plan.entityName = Entity.stringof;
            plan.entityBytes = Entity.sizeof;

            enum size_t nCols = Entity.tupleof.length;
            FieldUsage[nCols] usages;
            static foreach (c, alias _cf; Entity.tupleof)
            {
                usages[c] = FieldUsage(
                    c,
                    __traits(identifier, _cf),
                    typeof(_cf).stringof,
                    typeof(_cf).sizeof,
                    0,
                    0
                );
            }

            ulong[Systems.length] sysMasks = 0;

            static foreach (s; 0 .. Systems.length)
            {{
                alias Sys = Systems[s];
                plan.systemNames ~= __traits(identifier, Sys);
                alias Params = EcsFnParams!Sys;
                static if (!is(Params == void))
                {
                    static foreach (p; 0 .. Params.length)
                    {{
                        alias UP = EcsUnqual!(Params[p]);
                        static if ((is(UP == struct) || is(UP == union) || isDirectFieldType!(Entity, UP)) &&
                                   hasExtract!(Entity, UP))
                        {
                            enum expr = extractTypeExpr!(Entity, UP);
                            enum sp = splitRowExpr!Entity(expr);
                            static if (sp.colIdx >= 0)
                            {
                                usages[sp.colIdx].accessMask |= (cast(ulong) 1 << s);
                                sysMasks[s] |= (cast(ulong) 1 << sp.colIdx);

                                static if (__traits(compiles, __traits(getParameterStorageClasses, Sys, p)))
                                {
                                    static foreach (sc; __traits(getParameterStorageClasses, Sys, p))
                                    {
                                        static if (sc == "ref" || sc == "out")
                                            usages[sp.colIdx].writeMask |= (cast(ulong) 1 << s);
                                    }
                                }
                            }
                        }
                    }}
                }
            }}

            // Aggregate hot/cold bytes & store FieldUsage[]
            foreach (c; 0 .. nCols)
            {
                plan.fields ~= usages[c];
                if (usages[c].accessMask == 0)
                    plan.coldBytes += usages[c].sizeBytes;
                else
                    plan.hotBytes += usages[c].sizeBytes;
            }

            // Detect orthogonal hot systems (two systems touching disjoint non-empty field sets)
            foreach (s1; 0 .. Systems.length)
            {
                if (sysMasks[s1] == 0) continue;
                foreach (s2; s1 + 1 .. Systems.length)
                {
                    if (sysMasks[s2] == 0) continue;
                    if ((sysMasks[s1] & sysMasks[s2]) == 0)
                        plan.hasOrthogonalHotSystems = true;
                }
            }

            // Partition fields by exact co-access signature (`accessMask`), hot clusters first
            ulong[] seenMasks;
            foreach (pass; 0 .. 2) // pass 0: hot (mask != 0), pass 1: cold (mask == 0)
            {
                foreach (c; 0 .. nCols)
                {
                    ulong m = usages[c].accessMask;
                    if ((pass == 0 && m == 0) || (pass == 1 && m != 0))
                        continue;
                    bool already = false;
                    foreach (sm; seenMasks)
                        if (sm == m) { already = true; break; }
                    if (already) continue;
                    seenMasks ~= m;

                    ClusterGroup grp;
                    grp.accessMask = m;
                    grp.isCold = (m == 0);
                    foreach (c2; 0 .. nCols)
                    {
                        if (usages[c2].accessMask == m)
                        {
                            grp.colIndices ~= c2;
                            grp.fieldNames ~= usages[c2].name;
                            grp.totalBytes += usages[c2].sizeBytes;
                        }
                    }
                    plan.clusters ~= grp;
                }
            }

            plan.suggestHotColdSplit = (plan.coldBytes >= 64) || (plan.coldBytes > plan.hotBytes);
            plan.suggestSoA = plan.hasOrthogonalHotSystems || (plan.coldBytes >= 128 && plan.hotBytes > 0);
            return plan;
        }
        return ClusterPlan.init;
    }();
}

/// Human-readable compile-time clustering recommendation for `pragma(msg, suggestClustersReport!(...))`.
template suggestClustersReport(Entity, Systems...)
if (is(Entity == struct) && Systems.length <= 64)
{
    enum plan = SuggestClusters!(Entity, Systems);
    enum string suggestClustersReport = () {
        if (__ctfe)
        {
            string s = "Cluster analysis for " ~ plan.entityName ~ " (" ~
                utoaCTFE(plan.entityBytes) ~ "B total: " ~ utoaCTFE(plan.hotBytes) ~
                "B hot, " ~ utoaCTFE(plan.coldBytes) ~ "B cold):\n";
            foreach (gi, g; plan.clusters)
            {
                if (g.isCold)
                    s ~= "  [COLD] ";
                else
                    s ~= "  [HOT Cluster #" ~ utoaCTFE(gi + 1) ~ "] ";
                s ~= "{";
                foreach (fi, fn; g.fieldNames)
                {
                    if (fi > 0) s ~= ", ";
                    s ~= fn;
                }
                s ~= "} (" ~ utoaCTFE(g.totalBytes) ~ "B)";
                if (!g.isCold)
                {
                    s ~= " <- systems: [";
                    bool first = true;
                    foreach (si, sn; plan.systemNames)
                    {
                        if ((g.accessMask & (cast(ulong) 1 << si)) != 0)
                        {
                            if (!first) s ~= ", ";
                            first = false;
                            s ~= sn;
                        }
                    }
                    s ~= "]";
                }
                s ~= "\n";
            }
            s ~= "  Recommendation: ";
            if (plan.suggestSoA)
                s ~= "Use SoA!" ~ plan.entityName ~ " grouped by the HOT clusters above" ~
                     (plan.hasOrthogonalHotSystems ? " (orthogonal hot systems detected)." : " (large cold payload).");
            else if (plan.suggestHotColdSplit)
                s ~= "Cluster HOT fields at offset 0 and move COLD fields behind ColdBlob*.";
            else
                s ~= "Keep compact AoS with HOT fields ordered at offset 0.";
            return s;
        }
        return null;
    }();
}

// ---------------------------------------------------------------------------
// 7. Sparse Side-Table (`SparseColumn!Component`) & `joinSparse`
// ---------------------------------------------------------------------------

private template isSparseColumn(T)
{
    static if (__traits(hasMember, T, "__isSparseColumn"))
        enum bool isSparseColumn = T.__isSparseColumn;
    else
        enum bool isSparseColumn = false;
}

/// Packed sparse-set side-table for rare/optional ECS components (e.g., `PoisonEffect`,
/// `BossShield`, `Selected`) present on only a small fraction of entities.
///
/// - O(1) `attach`, `remove` (swap-and-pop), `has`, `tryGet`, `opIndex`
/// - Dense packed `dense[]` array with zero holes for tight iteration
/// - `@nogc`, `nothrow`, `-betterC` compatible
struct SparseColumn(Component)
{
    enum bool __isSparseColumn = true;
    alias ComponentType = Component;
    enum uint EMPTY = uint.max;

    private Component* _dense = null;
    private uint* _entities = null;   // dense index -> entity ID
    private uint* _sparse = null;     // entity ID -> dense index (or EMPTY)
    private size_t _len = 0;
    private size_t _denseCap = 0;
    private size_t _sparseCap = 0;

    @disable this(this);

    ~this() nothrow @nogc
    {
        if (_dense !is null) free(_dense);
        if (_entities !is null) free(_entities);
        if (_sparse !is null) free(_sparse);
        _dense = null;
        _entities = null;
        _sparse = null;
        _len = 0;
        _denseCap = 0;
        _sparseCap = 0;
    }

    pragma(inline, true)
    size_t length() const @safe pure nothrow @nogc { return _len; }

    void reserveDense(size_t newCap) nothrow @nogc
    {
        if (newCap <= _denseCap) return;
        size_t allocCap = _denseCap == 0 ? 16 : _denseCap;
        while (allocCap < newCap) allocCap *= 2;
        auto nd = cast(Component*) realloc(_dense, allocCap * Component.sizeof);
        auto ne = cast(uint*) realloc(_entities, allocCap * uint.sizeof);
        assert(nd !is null && ne !is null, "SparseColumn dense allocation failed");
        _dense = nd;
        _entities = ne;
        _denseCap = allocCap;
    }

    void reserveEntities(size_t maxEntityCount) nothrow @nogc
    {
        if (maxEntityCount <= _sparseCap) return;
        size_t allocCap = _sparseCap == 0 ? 64 : _sparseCap;
        while (allocCap < maxEntityCount) allocCap *= 2;
        auto ns = cast(uint*) realloc(_sparse, allocCap * uint.sizeof);
        assert(ns !is null, "SparseColumn sparse allocation failed");
        foreach (i; _sparseCap .. allocCap)
            ns[i] = EMPTY;
        _sparse = ns;
        _sparseCap = allocCap;
    }

    /// Attach or overwrite `Component` on `entityId` in O(1).
    void attach(uint entityId, Component value) nothrow @nogc
    {
        if (entityId >= _sparseCap)
            reserveEntities(cast(size_t) entityId + 1);
        uint existing = _sparse[entityId];
        if (existing != EMPTY)
        {
            _dense[existing] = value;
            return;
        }
        if (_len == _denseCap)
            reserveDense(_denseCap == 0 ? 16 : _denseCap * 2);
        uint di = cast(uint) _len++;
        _dense[di] = value;
        _entities[di] = entityId;
        _sparse[entityId] = di;
    }

    /// Remove `Component` from `entityId` in O(1) via dense swap-and-pop.
    bool remove(uint entityId) nothrow @nogc
    {
        if (entityId >= _sparseCap) return false;
        uint di = _sparse[entityId];
        if (di == EMPTY) return false;
        uint lastDi = cast(uint)(_len - 1);
        if (di != lastDi)
        {
            uint movedEnt = _entities[lastDi];
            _dense[di] = _dense[lastDi];
            _entities[di] = movedEnt;
            _sparse[movedEnt] = di;
        }
        _sparse[entityId] = EMPTY;
        _len = lastDi;
        return true;
    }

    /// Keep sparse indices synchronized when a dense `SoA`/`ChunkedSoA` pool executes
    /// `swapRemove(removedId)` moving the last entity (`movedFromId`) into slot `removedId`.
    void onDenseSwapRemove(uint removedId, uint movedFromId) nothrow @nogc
    {
        remove(removedId);
        if (removedId == movedFromId || movedFromId >= _sparseCap)
            return;
        uint di = _sparse[movedFromId];
        if (di != EMPTY)
        {
            if (removedId >= _sparseCap)
                reserveEntities(cast(size_t) removedId + 1);
            _entities[di] = removedId;
            _sparse[removedId] = di;
            _sparse[movedFromId] = EMPTY;
        }
    }

    void clear() nothrow @nogc
    {
        foreach (di; 0 .. _len)
            _sparse[_entities[di]] = EMPTY;
        _len = 0;
    }

    pragma(inline, true)
    bool has(uint entityId) const @trusted pure nothrow @nogc
    {
        return entityId < _sparseCap && _sparse[entityId] != EMPTY;
    }

    pragma(inline, true)
    inout(Component)* tryGet(uint entityId) inout @trusted pure nothrow @nogc
    {
        if (entityId >= _sparseCap) return null;
        uint di = _sparse[entityId];
        return di == EMPTY ? null : &_dense[di];
    }

    pragma(inline, true)
    ref inout(Component) opIndex(uint entityId) inout @trusted pure nothrow @nogc
    {
        assert(has(entityId), "SparseColumn entity does not have component");
        return _dense[_sparse[entityId]];
    }

    pragma(inline, true) inout(Component)[] dense() inout pure nothrow @nogc { return _dense[0 .. _len]; }
    pragma(inline, true) const(uint)[] entities() const pure nothrow @nogc { return _entities[0 .. _len]; }
    pragma(inline, true) inout(Component)* densePtr() inout @safe pure nothrow @nogc { return _dense; }
    pragma(inline, true) const(uint)* entitiesPtr() const @safe pure nothrow @nogc { return _entities; }
}

private template PoolEntityType(Pool)
{
    static if (isSoAStore!Pool || isChunkedSoA!Pool)
        alias PoolEntityType = Pool.RowType;
    else static if (is(Pool == E[], E))
        alias PoolEntityType = E;
    else static if (is(Pool == E[N], E, size_t N))
        alias PoolEntityType = E;
    else
        alias PoolEntityType = void;
}

/// Curried sparse-to-dense ECS join:
///   joinSparse!applyPoison(players, poisons)(dt);
///   joinSparse!applyPoisonShield(players, poisons, shields)(dt);
///
/// Iterates ONLY the smallest `SparseColumn` (O(active_sparse), NOT O(total_entities)),
/// binds sparse parameters directly from the sparse columns (zero lookup on the driver),
/// and hoists dense column pointers when `densePool` is `SoA!Entity` (also works on
/// `ChunkedSoA!(Entity, W)` and AoS `Entity[]`!).
template joinSparse(alias fn)
{
    auto joinSparse(DensePool, SparseCols...)(auto ref DensePool densePool, ref SparseCols sparseCols)
    if (SparseCols.length >= 1 && !is(PoolEntityType!DensePool == void))
    {
        static foreach (s; 0 .. SparseCols.length)
            static assert(isSparseColumn!(SparseCols[s]),
                "joinSparse argument " ~ utoaCTFE(s + 1) ~ " must be a SparseColumn");

        alias Entity = PoolEntityType!DensePool;

        struct JoinRunner
        {
            static if (is(DensePool == E[], E))
                DensePool _dense;
            else
                DensePool* _dense;

            static foreach (s; 0 .. SparseCols.length)
                mixin("SparseCols[" ~ utoaCTFE(s) ~ "]* _sp" ~ utoaCTFE(s) ~ ";");

            void opCall(ExtraArgs...)(auto ref ExtraArgs extraArgs)
            {
                alias Params = EcsFnParams!fn;
                enum size_t nExt = applyExtractCount!(fn, ExtraArgs);
                static assert(nExt != size_t.max && nExt > 0,
                    "joinSparse: invalid parameter count for `" ~ __traits(identifier, fn) ~ "`");

                // Map each leading parameter i of `fn` to either sparse column `s` (>= 0) or dense pool (-1)
                enum int[nExt] paramSparseIdx = () {
                    if (__ctfe)
                    {
                        int[nExt] map;
                        static foreach (i; 0 .. nExt)
                        {{
                            alias UP = EcsUnqual!(Params[i]);
                            int found = -1;
                            static foreach (s; 0 .. SparseCols.length)
                            {
                                static if (is(EcsUnqual!(SparseCols[s].ComponentType) == UP))
                                    found = cast(int) s;
                            }
                            map[i] = found;
                        }}
                        return map;
                    }
                    return (int[nExt]).init;
                }();

                // Resolve dense expressions & optional SoA/ChunkedSoA column splits for dense params
                enum string[nExt] denseExprs = () {
                    if (__ctfe)
                    {
                        string[nExt] arr;
                        static foreach (i; 0 .. nExt)
                        {
                            static if (paramSparseIdx[i] < 0)
                                arr[i] = extractTypeExpr!(Entity, EcsUnqual!(Params[i]));
                        }
                        return arr;
                    }
                    return (string[nExt]).init;
                }();

                enum ColSplit[nExt] denseSplits = () {
                    if (__ctfe)
                    {
                        ColSplit[nExt] arr;
                        static foreach (i; 0 .. nExt)
                        {
                            static if (paramSparseIdx[i] < 0)
                                arr[i] = splitRowExpr!Entity(denseExprs[i]);
                            else
                                arr[i] = ColSplit(-1, "", false);
                        }
                        return arr;
                    }
                    return (ColSplit[nExt]).init;
                }();

                // Hoist touched dense pointers once outside the loop
                static if (isSoAStore!DensePool)
                {
                    enum int[] uniqueDenseCols = () {
                        if (__ctfe)
                        {
                            int[] cols;
                            foreach (i; 0 .. nExt)
                            {
                                if (paramSparseIdx[i] < 0 && denseSplits[i].colIdx >= 0)
                                {
                                    bool seen = false;
                                    foreach (prev; cols)
                                        if (prev == denseSplits[i].colIdx) { seen = true; break; }
                                    if (!seen) cols ~= denseSplits[i].colIdx;
                                }
                            }
                            return cols;
                        }
                        return null;
                    }();
                    static foreach (uc; uniqueDenseCols)
                        mixin("auto _dc" ~ utoaCTFE(cast(size_t) uc) ~ " = (*_dense).colPtr!" ~ utoaCTFE(cast(size_t) uc) ~ "();");
                }
                else static if (isChunkedSoA!DensePool)
                {
                    auto _chunks = (*_dense).chunksPtr();
                }

                // Helper to build argument list for a chosen driving sparse column `drv`
                static string buildCallArgs(size_t drv)()
                {
                    if (__ctfe)
                    {
                        string s = "fn(";
                        foreach (i; 0 .. nExt)
                        {
                            if (i > 0) s ~= ", ";
                            if (paramSparseIdx[i] == cast(int) drv)
                            {
                                s ~= "_drvDense[_di]";
                            }
                            else if (paramSparseIdx[i] >= 0)
                            {
                                s ~= "(*_spPtr" ~ utoaCTFE(cast(size_t) paramSparseIdx[i]) ~ ")";
                            }
                            else
                            {
                                static if (isSoAStore!DensePool)
                                {
                                    auto sp = denseSplits[i];
                                    string elem = "_dc" ~ utoaCTFE(cast(size_t) sp.colIdx) ~ "[_eid]" ~ sp.subExpr;
                                    s ~= sp.derefWrap ? ("(*" ~ elem ~ ")") : elem;
                                }
                                else static if (isChunkedSoA!DensePool)
                                {
                                    auto sp = denseSplits[i];
                                    enum wStr = utoaCTFE(DensePool.laneWidth);
                                    string elem = "_chunks[_eid / " ~ wStr ~ "]._col_" ~ utoaCTFE(cast(size_t) sp.colIdx) ~ "[_eid % " ~ wStr ~ "]" ~ sp.subExpr;
                                    s ~= sp.derefWrap ? ("(*" ~ elem ~ ")") : elem;
                                }
                                else
                                {
                                    // Replace root identifier `obj` in `denseExprs[i]` (handles `obj.x`, `(*obj.cold).x`, etc.)
                                    string ex = denseExprs[i];
                                    enum string rowExpr = is(DensePool == E[], E) ? "_dense[_eid]" : "(*_dense)[_eid]";
                                    size_t pos = ex.length;
                                    foreach (k; 0 .. ex.length)
                                    {
                                        if (k + 3 <= ex.length && ex[k .. k + 3] == "obj")
                                        {
                                            bool leftOk = (k == 0) ||
                                                !((ex[k - 1] >= 'a' && ex[k - 1] <= 'z') ||
                                                  (ex[k - 1] >= 'A' && ex[k - 1] <= 'Z') ||
                                                  (ex[k - 1] >= '0' && ex[k - 1] <= '9') ||
                                                  ex[k - 1] == '_');
                                            bool rightOk = (k + 3 == ex.length) ||
                                                !((ex[k + 3] >= 'a' && ex[k + 3] <= 'z') ||
                                                  (ex[k + 3] >= 'A' && ex[k + 3] <= 'Z') ||
                                                  (ex[k + 3] >= '0' && ex[k + 3] <= '9') ||
                                                  ex[k + 3] == '_');
                                            if (leftOk && rightOk)
                                            {
                                                pos = k;
                                                break;
                                            }
                                        }
                                    }
                                    s ~= (pos < ex.length) ? (ex[0 .. pos] ~ rowExpr ~ ex[pos + 3 .. $]) : rowExpr;
                                }
                            }
                        }
                        static foreach (j; 0 .. ExtraArgs.length)
                            s ~= ", extraArgs[" ~ utoaCTFE(j) ~ "]";
                        s ~= ");";
                        return s;
                    }
                    return null;
                }

                // Pick the smallest sparse column at runtime to minimize iterations!
                size_t bestDrv = 0;
                static if (SparseCols.length > 1)
                {
                    size_t bestLen = (*_sp0).length;
                    static foreach (s; 1 .. SparseCols.length)
                    {
                        if ((*mixin("_sp" ~ utoaCTFE(s))).length < bestLen)
                        {
                            bestLen = (*mixin("_sp" ~ utoaCTFE(s))).length;
                            bestDrv = s;
                        }
                    }
                }

                _drvSwitch: final switch (bestDrv)
                {
                    static foreach (drv; 0 .. SparseCols.length)
                    {
                        case drv:
                        {
                            auto _drvCol = mixin("_sp" ~ utoaCTFE(drv));
                            auto _drvDense = _drvCol.densePtr();
                            auto _drvEnts = _drvCol.entitiesPtr();
                            immutable size_t _n = _drvCol.length;
                            foreach (_di; 0 .. _n)
                            {
                                immutable uint _eid = _drvEnts[_di];
                                bool _ok = true;
                                static foreach (s; 0 .. SparseCols.length)
                                {
                                    static if (s != drv)
                                    {
                                        mixin("auto _spPtr" ~ utoaCTFE(s) ~ " = (*_sp" ~ utoaCTFE(s) ~ ").tryGet(_eid);");
                                        if (mixin("_spPtr" ~ utoaCTFE(s)) is null)
                                            _ok = false;
                                    }
                                }
                                if (_ok)
                                {
                                    mixin(buildCallArgs!drv());
                                }
                            }
                            break _drvSwitch;
                        }
                    }
                }
            }
        }

        JoinRunner jr;
        static if (is(DensePool == E[], E))
            jr._dense = densePool;
        else
            jr._dense = &densePool;
        static foreach (s; 0 .. SparseCols.length)
            mixin("jr._sp" ~ utoaCTFE(s)) = &sparseCols[s];
        return jr;
    }
}

