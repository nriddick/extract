/**
 * Strategy 4: Pure template recursion (relative, cached per `(SubStruct, name, depth)`)
 * + dot-path string mixin.
 * ZERO CTFE functions, ZERO CTFE allocations, ZERO Phobos imports.
 */
module strat_pure_tpl_mixin;

pragma(inline, true)
auto ref Extract(string name, T)(auto ref T obj)
{
    return mixin("obj" ~ PathByName!(Unqual!T, name));
}

pragma(inline, true)
auto ref Extract(Target, T)(auto ref T obj)
{
    return mixin(PathByType!(Unqual!T, Unqual!Target));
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

private template Hit(string p, int d)
{
    enum string path = p;
    enum int depth = d;
}

private template PrependPath(string step, Hits...)
{
    static if (Hits.length == 0)
        alias PrependPath = Seq!();
    else
        alias PrependPath = Seq!(
            Hit!(step ~ Hits[0].path, Hits[0].depth + 1),
            PrependPath!(step, Hits[1 .. $])
        );
}

private template SearchNameFields(U, string name, size_t i)
{
    static if (i == U.tupleof.length)
        alias SearchNameFields = Seq!();
    else
    {
        enum fname = __traits(identifier, U.tupleof[i]);
        alias F = Unqual!(typeof(U.tupleof[i]));
        enum step = "." ~ fname;

        static if (fname == name)
            alias selfHit = Seq!(Hit!(step, 0));
        else
            alias selfHit = Seq!();

        static if (isValueAggregate!F)
            alias childHits = PrependPath!(step, SearchNameFields!(F, name, 0));
        else
            alias childHits = Seq!();

        alias SearchNameFields = Seq!(selfHit, childHits, SearchNameFields!(U, name, i + 1));
    }
}

private template SearchTypeFields(U, Target, size_t i)
{
    static if (i == U.tupleof.length)
        alias SearchTypeFields = Seq!();
    else
    {
        enum fname = __traits(identifier, U.tupleof[i]);
        alias F = Unqual!(typeof(U.tupleof[i]));
        enum step = "." ~ fname;

        static if (is(F == Target))
            alias selfHit = Seq!(Hit!(step, 1));
        else
            alias selfHit = Seq!();

        static if (isValueAggregate!F)
            alias childHits = PrependPath!(step, SearchTypeFields!(F, Target, 0));
        else
            alias childHits = Seq!();

        alias SearchTypeFields = Seq!(selfHit, childHits, SearchTypeFields!(U, Target, i + 1));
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

private template PathByName(U, string name)
{
    alias all = SearchNameFields!(U, name, 0);
    static assert(all.length > 0, U.stringof ~ " has no nested field named `" ~ name ~ "`");
    enum int bestD = MinDepth!all;
    alias best = FilterDepth!(bestD, all);
    static assert(best.length == 1, "`" ~ name ~ "` is ambiguous in " ~ U.stringof);
    enum string PathByName = best[0].path;
}

private template PathByType(U, Target)
{
    static if (is(U == Target))
        enum string PathByType = "obj";
    else
    {
        alias all = SearchTypeFields!(U, Target, 0);
        static assert(all.length > 0, U.stringof ~ " has no nested field of type `" ~ Target.stringof ~ "`");
        enum int bestD = MinDepth!all;
        alias best = FilterDepth!(bestD, all);
        static assert(best.length == 1, "type `" ~ Target.stringof ~ "` is ambiguous in " ~ U.stringof);
        enum string PathByType = "obj" ~ best[0].path;
    }
}
