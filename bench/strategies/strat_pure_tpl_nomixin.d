/**
 * Strategy 5: Pure template recursion + ZERO string mixins (recursive `.tupleof[idx]` chain).
 * ZERO CTFE, ZERO string mixins, ZERO Phobos imports.
 */
module strat_pure_tpl_nomixin;

pragma(inline, true)
auto ref Extract(string name, T)(auto ref T obj)
{
    alias hit = ResolveName!(Unqual!T, name);
    return followPath!(hit.indices)(obj);
}

pragma(inline, true)
auto ref Extract(Target, T)(auto ref T obj)
{
    static if (is(Unqual!T == Unqual!Target))
        return obj;
    else
    {
        alias hit = ResolveType!(Unqual!T, Unqual!Target);
        return followPath!(hit.indices)(obj);
    }
}

private template followPath(size_t idx, Rest...)
{
    pragma(inline, true)
    auto ref followPath(T)(auto ref T obj)
    {
        static if (Rest.length == 0)
            return obj.tupleof[idx];
        else
            return .followPath!(Rest)(obj.tupleof[idx]);
    }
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

private enum bool isValueAggregate(T) =
    is(Unqual!T == struct) || is(Unqual!T == union);

private template Seq(T...) { alias Seq = T; }

private template IdxHit(int d, Idxs...)
{
    enum int depth = d;
    alias indices = Idxs;
}

private template PrependIdx(size_t idx, Hits...)
{
    static if (Hits.length == 0)
        alias PrependIdx = Seq!();
    else
        alias PrependIdx = Seq!(
            IdxHit!(Hits[0].depth + 1, idx, Hits[0].indices),
            PrependIdx!(idx, Hits[1 .. $])
        );
}

private template SearchNameIdx(U, string name, size_t i)
{
    static if (i == U.tupleof.length)
        alias SearchNameIdx = Seq!();
    else
    {
        enum fname = __traits(identifier, U.tupleof[i]);
        alias F = Unqual!(typeof(U.tupleof[i]));

        static if (fname == name)
            alias selfHit = Seq!(IdxHit!(0, i));
        else
            alias selfHit = Seq!();

        static if (isValueAggregate!F)
            alias childHits = PrependIdx!(i, SearchNameIdx!(F, name, 0));
        else
            alias childHits = Seq!();

        alias SearchNameIdx = Seq!(selfHit, childHits, SearchNameIdx!(U, name, i + 1));
    }
}

private template SearchTypeIdx(U, Target, size_t i)
{
    static if (i == U.tupleof.length)
        alias SearchTypeIdx = Seq!();
    else
    {
        alias F = Unqual!(typeof(U.tupleof[i]));

        static if (is(F == Target))
            alias selfHit = Seq!(IdxHit!(1, i));
        else
            alias selfHit = Seq!();

        static if (isValueAggregate!F)
            alias childHits = PrependIdx!(i, SearchTypeIdx!(F, Target, 0));
        else
            alias childHits = Seq!();

        alias SearchTypeIdx = Seq!(selfHit, childHits, SearchTypeIdx!(U, Target, i + 1));
    }
}

private template MinDepth(Hits...)
{
    static if (Hits.length == 1)
        enum int MinDepth = Hits[0].depth;
    else
    {
        enum int tailMin = MinDepth!(Hits[1 .. $]);
        enum int MinDepth = Hits[0].depth < tailMin ? Hits[0].depth : tailMin;
    }
}

private template FilterDepth(int d, Hits...)
{
    static if (Hits.length == 0)
        alias FilterDepth = Seq!();
    else static if (Hits[0].depth == d)
        alias FilterDepth = Seq!(Hits[0], FilterDepth!(d, Hits[1 .. $]));
    else
        alias FilterDepth = FilterDepth!(d, Hits[1 .. $]);
}

private template ResolveName(U, string name)
{
    alias all = SearchNameIdx!(U, name, 0);
    static assert(all.length > 0, U.stringof ~ " has no nested field named `" ~ name ~ "`");
    enum int bestD = MinDepth!all;
    alias best = FilterDepth!(bestD, all);
    static assert(best.length == 1, "`" ~ name ~ "` is ambiguous in " ~ U.stringof);
    alias ResolveName = best[0];
}

private template ResolveType(U, Target)
{
    alias all = SearchTypeIdx!(U, Target, 0);
    static assert(all.length > 0, U.stringof ~ " has no nested field of type `" ~ Target.stringof ~ "`");
    enum int bestD = MinDepth!all;
    alias best = FilterDepth!(bestD, all);
    static assert(best.length == 1, "type `" ~ Target.stringof ~ "` is ambiguous in " ~ U.stringof);
    alias ResolveType = best[0];
}
