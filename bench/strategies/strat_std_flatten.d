/**
 * Strategy 1: Preliminary snippet from initial exploration (`std.traits` + naive recursive CTFE flatten).
 */
module strat_std_flatten;

import std.traits : Fields, FieldNameTuple;

struct Leaf { string name, path; int depth; }

Leaf[] flatten(T)(string prefix = "", int depth = 0)
if (is(T == struct))
{
    Leaf[] leaves;
    foreach (i, F; Fields!T)
    {
        enum fname = FieldNameTuple!T[i];
        leaves ~= Leaf(fname, prefix ~ "." ~ fname, depth);
        static if (is(F == struct))
            leaves ~= flatten!F(prefix ~ "." ~ fname, depth + 1);
    }
    return leaves;
}

enum Leaf[] Index(T) = flatten!T();

Leaf[] lookup(Leaf[] index, string name)
{
    Leaf[] best;
    foreach (l; index)
    {
        if (l.name != name) continue;
        if (best.length == 0 || l.depth < best[0].depth) best = [l];
        else if (l.depth == best[0].depth) best ~= l;
    }
    return best;
}

string list(Leaf[] hits)
{
    string s;
    foreach (h; hits) s ~= "\n  " ~ h.path;
    return s;
}

template PathOf(T, string name)
{
    enum hits = lookup(Index!T, name);
    static assert(hits.length != 0,
        T.stringof ~ " has no nested field named `" ~ name ~ "`");
    static assert(hits.length == 1,
        "`" ~ name ~ "` is ambiguous in " ~ T.stringof ~ ":" ~ list(hits));
    enum PathOf = hits[0].path;
}

pragma(inline, true)
auto ref Extract(string name, T)(auto ref T obj)
{
    return mixin("obj" ~ PathOf!(T, name));
}
