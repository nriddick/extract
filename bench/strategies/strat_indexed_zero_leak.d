/**
 * Strategy 3: Zero-import, memoized relative per-type CTFE index tuned from
 * `-vtemplates` and `-ftime-trace` profiling:
 *   - Zero Phobos imports (`T.tupleof` + `__traits(identifier, ...)`, `-betterC` clean)
 *   - Memoized `RelIndex!U` computed ONCE per distinct unqualified type inside an
 *     immediately-invoked `enum` lambda (ZERO emitted CTFE functions per type!)
 *   - Zero helper-template spam per field (inlined `is(F == struct)` & `__traits(isNested, U)`)
 *   - ONE shared CTFE `findPath` function (avoids semantic analysis of N*Q per-query lambdas!)
 *   - Supports both by-name (`Extract!"pos"`) and by-exact-type (`Extract!Position` via `mangleof`)
 */
module strat_indexed_zero_leak;

pragma(inline, true)
auto ref Extract(string name, T)(auto ref T obj)
{
    return mixin("obj" ~ PathByName!(T, name));
}

pragma(inline, true)
auto ref Extract(Target, T)(auto ref T obj)
{
    return mixin(PathByType!(T, Target));
}

private template Unqual(T)
{
    static if (is(T U == immutable U))               alias Unqual = U;
    else static if (is(T U == shared inout const U)) alias Unqual = U;
    else static if (is(T U == shared inout U))       alias Unqual = U;
    else static if (is(T U == shared const U))       alias Unqual = U;
    else static if (is(T U == shared U))             alias Unqual = U;
    else static if (is(T U == inout const U))        alias Unqual = U;
    else static if (is(T U == inout U))              alias Unqual = U;
    else static if (is(T U == const U))              alias Unqual = U;
    else                                             alias Unqual = T;
}

private struct Leaf
{
    string name;
    string typeMangle;
    string path;
    int depth;
}

private struct LookupRes
{
    string path;
    string err;
}

/// Shared CTFE-only lookup (analyzed ONCE for the entire compilation, not per query!).
private LookupRes lookupByName(const(Leaf)[] index, string typeName, string name)
{
    if (__ctfe)
    {
        string bestPath;
        int bestDepth = int.max;
        int count = 0;
        foreach (l; index)
        {
            if (l.name != name) continue;
            if (count == 0 || l.depth < bestDepth)
            {
                bestPath = l.path;
                bestDepth = l.depth;
                count = 1;
            }
            else if (l.depth == bestDepth)
            {
                count++;
            }
        }
        if (count == 0)
            return LookupRes(null, typeName ~ " has no nested field named `" ~ name ~ "`");
        if (count > 1)
        {
            string msg = "`" ~ name ~ "` is ambiguous in " ~ typeName ~ ":";
            foreach (l; index)
                if (l.name == name && l.depth == bestDepth)
                    msg ~= "\n  " ~ l.path;
            return LookupRes(null, msg);
        }
        return LookupRes(bestPath, null);
    }
    return LookupRes.init;
}

private LookupRes lookupByType(const(Leaf)[] index, string typeName, string targetName, string wantMangle)
{
    if (__ctfe)
    {
        string bestPath;
        int bestDepth = int.max;
        int count = 0;
        foreach (l; index)
        {
            if (l.typeMangle != wantMangle) continue;
            if (count == 0 || l.depth < bestDepth)
            {
                bestPath = l.path;
                bestDepth = l.depth;
                count = 1;
            }
            else if (l.depth == bestDepth)
            {
                count++;
            }
        }
        if (count == 0)
            return LookupRes(null, typeName ~ " has no nested field of type `" ~ targetName ~ "`");
        if (count > 1)
        {
            string msg = "type `" ~ targetName ~ "` is ambiguous in " ~ typeName ~ ":";
            foreach (l; index)
                if (l.typeMangle == wantMangle && l.depth == bestDepth)
                    msg ~= "\n  " ~ l.path;
            return LookupRes(null, msg);
        }
        return LookupRes(bestPath, null);
    }
    return LookupRes.init;
}

/// Memoized relative index computed ONCE per distinct unqualified aggregate `U`.
/// Uses a single-pass tuple foreach inside an immediately-invoked enum lambda
/// (zero emitted per-type CTFE functions!).
private template RelIndex(U)
{
    enum Leaf[] RelIndex = () {
        Leaf[] leaves;
        enum bool nested = __traits(isNested, U);
        enum size_t limit = nested ? (U.tupleof.length - 1) : U.tupleof.length;
        foreach (i, F; typeof(U.tupleof))
        {
            static if (i < limit)
            {
                enum fname = __traits(identifier, U.tupleof[i]);
                static if (__traits(hasMember, U, fname))
                    enum step = "." ~ fname;
                else
                    enum step = ".tupleof[" ~ i.stringof ~ "]";

                static if (is(F == struct) || is(F == union))
                {
                    alias UF = Unqual!F;
                    leaves ~= Leaf(fname, UF.mangleof, step, 0);
                    foreach (sub; RelIndex!UF)
                        leaves ~= Leaf(sub.name, sub.typeMangle, step ~ sub.path, sub.depth + 1);
                }
                else
                {
                    leaves ~= Leaf(fname, Unqual!F.mangleof, step, 0);
                }
            }
        }
        return leaves;
    }();
}

private template TargetRoot(T)
{
    static if (is(T == struct) || is(T == union))
        alias TargetRoot = Unqual!T;
    else static if (is(Unqual!T == U*, U) && (is(U == struct) || is(U == union)))
        alias TargetRoot = Unqual!U;
    else
        alias TargetRoot = void;
}

private template PathByName(T, string name)
{
    alias Root = TargetRoot!T;
    static if (is(Root == void))
        static assert(false, T.stringof ~ " is not a struct/union or pointer to one");
    else
    {
        enum res = lookupByName(RelIndex!Root, T.stringof, name);
        static assert(res.err is null, res.err);
        enum string PathByName = res.path;
    }
}

private template PathByType(T, Target)
{
    static if (is(Unqual!T == Unqual!Target))
        enum string PathByType = "obj";
    else
    {
        alias Root = TargetRoot!T;
        static if (is(Root == void))
            static assert(false, T.stringof ~ " is not a struct/union or pointer to one");
        else
        {
            enum res = lookupByType(RelIndex!Root, T.stringof, Target.stringof, Unqual!Target.mangleof);
            static assert(res.err is null, res.err);
            enum string PathByType = "obj" ~ res.path;
        }
    }
}
