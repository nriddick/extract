/**
 * Zero-import recursive member extractor for D — Hybrid Zero-Leak Engine.
 *
 * Architecture:
 *   - Per-type memoized structural index (`RelIndex!U`) built ONCE per distinct
 *     unqualified aggregate inside an immediately-invoked `enum` lambda (zero
 *     emitted per-type CTFE symbols in DMD and LDC, `-betterC` clean).
 *   - Acyclic value structs/unions omit `Visited...` so shared sub-components
 *     (`Transform`, `Position`, `Vec3`, ...) are indexed ONCE across all parent
 *     archetypes; pointers, classes, interfaces, and non-field `alias this`
 *     automatically engage per-path cycle tracking.
 *   - Name (`Extract!"pos"`) and exact-type (`Extract!Position`) queries resolve
 *     via single shared CTFE lookup functions (O(1) per-type index reuse).
 *   - Call forwarding (`Extract!"move"(dx, dy)`) and compile-time predicates
 *     (`Extract!isFloatingPoint`, `Extract!(byUDA!Tag)`) iterate the cached
 *     containers/fields flatly inside `enum` lambdas (zero recursive traversal
 *     templates, zero dead CTFE symbols).
 *
 * Supports:
 *   - Value structs (deep nesting, nested structs with context pointers, anonymous
 *     structs/unions, bitfields, `@disable this()`, `@disable this(this)`,
 *     variadic AliasSeq archetypes, `std.typecons.Tuple`)
 *   - Named unions, pointers (`S*`), classes (inheritance & shadowed base fields),
 *     interfaces, and `alias this` (field-backed and property/method-backed)
 *   - `const`, `immutable`, `shared`, `inout`, `@safe`, `pure`, `nothrow`,
 *     `@nogc`, `-preview=dip1000`, `-preview=bitfields`, and `-betterC`
 */
module extract;

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Extract a member by name (field, property, 0-arg method, alias, enum).
/// Returns by `ref` when the resolved target is an lvalue (supporting LHS assignment,
/// compound assignment, `&addr`, etc.).
pragma(inline, true)
auto ref Extract(string name, T)(auto ref T obj)
{
    static if (isRowRef!T)
    {
        alias RowT = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
        enum expr = resolveNameExpr!(RowT, name);
        return mixin(rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(expr));
    }
    else
    {
        alias Root = TargetRoot!T;
        static if (!is(Root == void) && !RelIndex!Root.anyOpDispatch &&
                   __traits(hasMember, NameScope!Root, "n_" ~ name))
        {
            return mixin(__traits(getMember, NameScope!Root, "n_" ~ name));
        }
        else
        {
            enum hit = resolveName!(T, name);
            return mixin(hit.expr);
        }
    }
}

/// Invoke a callable member (method, template method, `@property` setter, delegate/function
/// pointer field, or functor with `opCall`) by name, forwarding `args`.
///
/// Constrained on `hasAnyCallable!T && mayBeCallableName!(T, name)` so D's property-assignment
/// rewrite on plain data fields (`e.Extract!"pos" = v`) short-circuits without instantiating
/// this overload or running `resolveCall`.
pragma(inline, true)
auto ref Extract(string name, T, Args...)(auto ref T obj, auto ref Args args)
if (Args.length > 0 && hasAnyCallable!T && mayBeCallableName!(T, name))
{
    static if (isRowRef!T)
    {
        alias RowT = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
        enum bool[Args.length] argIsRef = collectIsRef!args;
        enum hit = resolveCall!(RowT, name, argIsRef, Args);
        return mixin(rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(hit.expr) ~ "(" ~ forwardArgList!(argIsRef) ~ ")");
    }
    else
    {
        enum bool[Args.length] argIsRef = collectIsRef!args;
        enum hit = resolveCall!(T, name, argIsRef, Args);
        return mixin(hit.expr ~ "(" ~ forwardArgList!(argIsRef) ~ ")");
    }
}

/// Extract a member (or `obj` itself at depth 0) by exact type `Target`.
/// Unqualified `Target` matches ignoring field qualifiers; qualified `Target`
/// (e.g. `const int`, `immutable Vec3`) requires an exact qualifier match.
pragma(inline, true)
auto ref Extract(Target, T)(auto ref T obj)
{
    static if (isRowRef!T)
    {
        alias RowT = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
        enum expr = resolveTypeExpr!(RowT, Target);
        return mixin(rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(expr));
    }
    else static if (is(Target == FastUnqual!Target))
    {
        static if (is(FastUnqual!T == Target))
        {
            return obj;
        }
        else
        {
            alias Root = TargetRoot!T;
            static if (!is(Root == void) && !isAggregate!(FastUnqual!T) && is(Root == Target))
            {
                static if (__traits(compiles, __traits(getAliasThis, Root)) && __traits(getAliasThis, Root).length > 0)
                {
                    enum hit = resolveType!(T, Target);
                    return mixin(hit.expr);
                }
                else
                    return *obj;
            }
            else static if (!is(Root == void) && __traits(hasMember, TypeScope!Root, "t_" ~ Target.mangleof))
            {
                return mixin(__traits(getMember, TypeScope!Root, "t_" ~ Target.mangleof));
            }
            else
            {
                enum hit = resolveType!(T, Target);
                return mixin(hit.expr);
            }
        }
    }
    else
    {
        enum hit = resolveType!(T, Target);
        return mixin(hit.expr);
    }
}

/// Extract a field matching compile-time predicate `Pred` (either a symbol
/// predicate `Pred!(fieldSym)` or a type predicate `Pred!(FieldType)`).
pragma(inline, true)
auto ref Extract(alias Pred, T)(auto ref T obj)
if (!is(Pred) && !is(typeof(Pred) : string))
{
    static if (isRowRef!T)
    {
        alias RowT = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
        enum hit = resolvePred!(RowT, Pred);
        return mixin(rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(hit.expr));
    }
    else
    {
        enum hit = resolvePred!(T, Pred);
        return mixin(hit.expr);
    }
}

// ---------------------------------------------------------------------------
// Optional / Nullable Extraction (`tryExtract`)
// ---------------------------------------------------------------------------

private template isNullableHop(U)
{
    alias UU = FastUnqual!U;
    enum bool isNullableHop = is(UU == class) || is(UU == interface) || is(UU == P*, P);
}

private void appendUniqueStr()(ref string[] arr, string val)
{
    if (__ctfe)
    {
        if (val.length == 0) return;
        foreach (existing; arr)
            if (existing == val) return;
        arr ~= val;
    }
}

/// Extract every strictly dereferenced prefix of `expr` in evaluation order
/// (e.g. `"obj.p.deep"` -> `["obj", "obj.p"]`, `"(*obj.p)"` -> `["obj", "obj.p"]`).
private string[] extractDerefedPrefixes()(string expr)
{
    if (__ctfe)
    {
        string[] prefs;

        // Peel outer `(*inner)` if matching closing paren is at the very end
        if (expr.length >= 4 && expr[0] == '(' && expr[1] == '*' && expr[$ - 1] == ')')
        {
            int depth = 0;
            bool outerMatch = true;
            foreach (i; 0 .. expr.length - 1)
            {
                if (expr[i] == '(') depth++;
                else if (expr[i] == ')') depth--;
                if (depth == 0) { outerMatch = false; break; }
            }
            if (outerMatch)
            {
                string inner = expr[2 .. $ - 1];
                foreach (sub; extractDerefedPrefixes(inner))
                    appendUniqueStr(prefs, sub);
                appendUniqueStr(prefs, inner);
                return prefs;
            }
        }

        int pDepth = 0;
        int bDepth = 0;
        foreach (i; 0 .. expr.length)
        {
            char c = expr[i];
            if (c == '(') pDepth++;
            else if (c == ')') pDepth--;
            else if (c == '[') bDepth++;
            else if (c == ']') bDepth--;
            else if (c == '.' && pDepth == 0 && bDepth == 0)
            {
                string pref = expr[0 .. i];
                if (pref.length >= 4 && pref[0] == '(' && pref[1] == '*' && pref[$ - 1] == ')')
                {
                    foreach (sub; extractDerefedPrefixes(pref))
                        appendUniqueStr(prefs, sub);
                }
                appendUniqueStr(prefs, pref);
            }
        }
        return prefs;
    }
    return null;
}

/// Build a runtime null-check boolean expression for every nullable pointer/class/interface
/// hop dereferenced along `expr` on `T`. Returns `""` when no nullable hop exists (zero cost).
private template nullGuardExpr(T, string expr)
{
    enum string[] _prefs = extractDerefedPrefixes(expr);
    enum string nullGuardExpr = () {
        if (__ctfe)
        {
            string guard;
            static foreach (p; _prefs)
            {
                static if (__traits(compiles, ExprType!(T, p)))
                {
                    static if (isNullableHop!(ExprType!(T, p)))
                    {
                        if (guard.length > 0) guard ~= " && ";
                        guard ~= "((" ~ p ~ ") !is null)";
                    }
                }
            }
            return guard;
        }
        return null;
    }();
}

/// Return a pointer to the unambiguously matched component of type `Target`,
/// or a typed `null` (`CopyQuals!(T, Target)*`) if absent, ambiguous, non-addressable,
/// or if any intermediate pointer/class/interface hop on the path is `null` at runtime.
pragma(inline, true)
auto tryExtract(Target, T)(return ref T obj)
if (!isRowRef!T)
{
    static if (hasExtract!(T, Target))
    {
        enum expr = resolveTypeExpr!(T, Target);
        static if (__traits(compiles, &mixin(expr)))
        {
            enum guard = nullGuardExpr!(T, expr);
            static if (guard.length > 0)
                return mixin(guard) ? &mixin(expr) : null;
            else
                return &mixin(expr);
        }
        else
            return cast(CopyQuals!(T, Target)*) null;
    }
    else
    {
        return cast(CopyQuals!(T, Target)*) null;
    }
}

/// Ditto, for SoA `RowRef` handles (safe to accept by value because columns live in store storage).
pragma(inline, true)
auto tryExtract(Target, T)(T obj)
if (isRowRef!T)
{
    alias RowT = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
    static if (hasExtract!(RowT, Target) && resolveTypeExpr!(RowT, Target) != "obj")
    {
        enum expr = rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(resolveTypeExpr!(RowT, Target));
        static if (__traits(compiles, &mixin(expr)))
        {
            enum guard = nullGuardExpr!(T, expr);
            static if (guard.length > 0)
                return mixin(guard) ? &mixin(expr) : null;
            else
                return &mixin(expr);
        }
        else
            return cast(CopyQuals!(T, Target)*) null;
    }
    else
        return cast(CopyQuals!(T, Target)*) null;
}

/// Return a pointer to the unambiguously matched lvalue member named `name`,
/// or `null` if absent, ambiguous, non-addressable (e.g. bitfield / rvalue property),
/// or if any intermediate pointer/class/interface hop on the path is `null` at runtime.
pragma(inline, true)
auto tryExtract(string name, T)(return ref T obj)
if (!isRowRef!T)
{
    static if (hasExtract!(T, name))
    {
        enum expr = resolveNameExpr!(T, name);
        static if (__traits(compiles, &mixin(expr)))
        {
            enum guard = nullGuardExpr!(T, expr);
            static if (guard.length > 0)
                return mixin(guard) ? &mixin(expr) : null;
            else
                return &mixin(expr);
        }
        else
            return null;
    }
    else
    {
        return null;
    }
}

/// Ditto, for SoA `RowRef` handles.
pragma(inline, true)
auto tryExtract(string name, T)(T obj)
if (isRowRef!T)
{
    alias RowT = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
    static if (hasExtract!(RowT, name))
    {
        enum expr = rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(resolveNameExpr!(RowT, name));
        static if (__traits(compiles, &mixin(expr)))
        {
            enum guard = nullGuardExpr!(T, expr);
            static if (guard.length > 0)
                return mixin(guard) ? &mixin(expr) : null;
            else
                return &mixin(expr);
        }
        else
            return null;
    }
    else
        return null;
}

/// Ditto, for compile-time predicate `Pred`.
pragma(inline, true)
auto tryExtract(alias Pred, T)(return ref T obj)
if (!is(Pred) && !is(typeof(Pred) : string) && !isRowRef!T)
{
    static if (hasExtract!(T, Pred))
    {
        enum hit = resolvePred!(T, Pred);
        static if (__traits(compiles, &mixin(hit.expr)))
        {
            enum guard = nullGuardExpr!(T, hit.expr);
            static if (guard.length > 0)
                return mixin(guard) ? &mixin(hit.expr) : null;
            else
                return &mixin(hit.expr);
        }
        else
            return null;
    }
    else
    {
        return null;
    }
}

/// Ditto, for SoA `RowRef` handles.
pragma(inline, true)
auto tryExtract(alias Pred, T)(T obj)
if (!is(Pred) && !is(typeof(Pred) : string) && isRowRef!T)
{
    alias RowT = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
    static if (hasExtract!(RowT, Pred))
    {
        enum expr = rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(resolvePred!(RowT, Pred).expr);
        static if (__traits(compiles, &mixin(expr)))
        {
            enum guard = nullGuardExpr!(T, expr);
            static if (guard.length > 0)
                return mixin(guard) ? &mixin(expr) : null;
            else
                return &mixin(expr);
        }
        else
            return null;
    }
    else
        return null;
}

// ---------------------------------------------------------------------------
// Multi-Match Extraction (`ExtractAll`)
// ---------------------------------------------------------------------------

/// Return a stack-only, ref-preserving view (`ExtractView`) over ALL matching members
/// of type `Target` across `obj` (ordered shallowest-first, deduplicated).
/// Supports `.length`, `.get!i`, `.each!fn`, and `foreach (ref x; view)` when homogeneous.
pragma(inline, true)
auto ExtractAll(Target, T)(return ref T obj)
{
    enum exprs = sortedUniqueExprs(queryTypeHits!(T, Target));
    return ExtractView!(T, exprs)(() @trusted { return &obj; }());
}

/// Ditto, matching all members named `name`.
pragma(inline, true)
auto ExtractAll(string name, T)(return ref T obj)
{
    enum exprs = sortedUniqueExprs(queryNameHits!(T, name));
    return ExtractView!(T, exprs)(() @trusted { return &obj; }());
}

/// Ditto, matching all fields satisfying compile-time predicate `Pred`.
pragma(inline, true)
auto ExtractAll(alias Pred, T)(return ref T obj)
if (!is(Pred) && !is(typeof(Pred) : string))
{
    enum exprs = sortedUniqueExprs(queryPredHits!(T, Pred));
    return ExtractView!(T, exprs)(() @trusted { return &obj; }());
}

/// Invoke `fn` on each matched member in an `ExtractView` (free UFCS function to avoid
/// D dual-context deprecations and GC closure allocations on capturing lambdas!).
pragma(inline, true)
void each(alias fn, T, alias exprs)(scope ExtractView!(T, exprs) view)
{
    static foreach (i; 0 .. exprs.length)
        fn(view.get!i());
}

// ---------------------------------------------------------------------------
// Alias-Based UFCS & Multi-Component System Dispatch (`Apply`, `tryApply`, `hasApply`)
// ---------------------------------------------------------------------------

/// Invoke free function, delegate, function pointer, or template function `fn`
/// by automatically extracting its leading component parameters from `obj` by type
/// and forwarding any trailing `args`.
///
/// Examples:
///   entity.Apply!applyImpulse(Vec3(0, 10, 0));   // single-component UFCS-style
///   entity.Apply!integrate(dt);                  // multi-component (ref Position, in Velocity, float)
///   entity.Apply!heal();                         // respects trailing default args (ref Health, int = 10)
pragma(inline, true)
auto ref Apply(alias fn, T, Args...)(auto ref T obj, auto ref Args args)
{
    enum bool[Args.length] argIsRef = collectIsRef!args;
    return applyDispatch!(fn, T, argIsRef, false, Args)(obj, args);
}

/// Conditional `Apply`: invokes `Apply!fn(obj, args)` and returns `true` if `T`
/// satisfies `fn`'s required components and all traversed pointer/class/interface
/// hops are non-null at runtime; otherwise returns `false` (zero runtime check when
/// no nullable hops are traversed).
pragma(inline, true)
bool tryApply(alias fn, T, Args...)(auto ref T obj, auto ref Args args)
{
    static if (hasApply!(T, fn, Args))
    {
        enum bool[Args.length] argIsRef = collectIsRef!args;
        return applyDispatch!(fn, T, argIsRef, true, Args)(obj, args);
    }
    else
    {
        return false;
    }
}

/// Compile-time check: can `Apply!fn(obj, args)` resolve unambiguously for `T`?
template hasApply(T, alias fn, Args...)
{
    private enum bool[Args.length] _noRef = false;
    enum bool hasApply = checkApply!(T, fn, _noRef, Args);
}

/// Zero-import UDA predicate adapter: `entity.Extract!(byUDA!MyTag)`.
/// Matches either a type UDA `@MyTag` or a value UDA `@MyTag(...)`.
template byUDA(alias Attr)
{
    template byUDA(alias sym)
    {
        private static bool _check()
        {
            static foreach (a; __traits(getAttributes, sym))
            {
                static if (is(Attr))
                {
                    static if (is(a == Attr) || is(typeof(a) == Attr))
                        return true;
                }
                else
                {
                    static if (__traits(compiles, a == Attr))
                    {
                        static if (a == Attr)
                            return true;
                    }
                }
            }
            return false;
        }
        enum bool byUDA = _check();
    }
}

/// Compile-time check: does `Extract` resolve unambiguously for `T`?
template hasExtract(T, string name, Args...)
{
    static if (Args.length == 0)
    {
        alias Root = TargetRoot!T;
        static if (is(Root == void))
            enum bool hasExtract = false;
        else static if (!RelIndex!Root.anyOpDispatch && isIdentStr(name))
            enum bool hasExtract = __traits(hasMember, NameScope!Root, "n_" ~ name);
        else
            enum bool hasExtract = bestHits(queryNameHits!(T, name)).length == 1;
    }
    else
    {
        static if (!hasAnyCallable!T || !mayBeCallableName!(T, name))
            enum bool hasExtract = false;
        else
        {
            private enum bool[Args.length] _noRef = false;
            enum bool hasExtract = bestHits(queryCallResult!(T, name, _noRef, Args).callable).length == 1;
        }
    }
}

/// Ditto, for exact type queries.
template hasExtract(T, Target)
{
    static if (is(Target == FastUnqual!Target))
    {
        static if (is(FastUnqual!T == Target))
            enum bool hasExtract = true;
        else
        {
            alias Root = TargetRoot!T;
            static if (is(Root == void))
                enum bool hasExtract = false;
            else static if (!isAggregate!(FastUnqual!T) && is(Root == Target))
            {
                static if (__traits(compiles, __traits(getAliasThis, Root)) && __traits(getAliasThis, Root).length > 0)
                    enum bool hasExtract = bestHits(queryTypeHits!(T, Target)).length == 1;
                else
                    enum bool hasExtract = true;
            }
            else static if (isIdentStr(Target.mangleof))
                enum bool hasExtract = __traits(hasMember, TypeScope!Root, "t_" ~ Target.mangleof);
            else
                enum bool hasExtract = bestHits(queryTypeHits!(T, Target)).length == 1;
        }
    }
    else
        enum bool hasExtract = bestHits(queryTypeHits!(T, Target)).length == 1;
}

/// Ditto, for predicate queries.
template hasExtract(T, alias Pred)
if (!is(Pred) && !is(typeof(Pred) : string))
{
    enum bool hasExtract = bestHits(queryPredHits!(T, Pred)).length == 1;
}

/// Returns the resolved human-readable path (e.g. `".transform.pos"` or `"<self>"`)
/// for debugging, introspection, and tests.
enum string extractPath(T, string name) = resolveName!(T, name).display;

/// Ditto, for exact type queries.
enum string extractPath(T, Target) = resolveType!(T, Target).display;

/// Ditto, for predicate queries.
template extractPath(T, alias Pred)
if (!is(Pred) && !is(typeof(Pred) : string))
{
    enum string extractPath = resolvePred!(T, Pred).display;
}

// ---------------------------------------------------------------------------
// Zero-import Type & Qualifier Utilities
// ---------------------------------------------------------------------------

private template Unqual(T)
{
    static if (is(T U == immutable U))                alias Unqual = U;
    else static if (is(T U == shared inout const U))  alias Unqual = U;
    else static if (is(T U == shared inout U))        alias Unqual = U;
    else static if (is(T U == shared const U))        alias Unqual = U;
    else static if (is(T U == shared U))              alias Unqual = U;
    else static if (is(T U == inout const U))         alias Unqual = U;
    else static if (is(T U == inout U))               alias Unqual = U;
    else static if (is(T U == const U))               alias Unqual = U;
    else                                              alias Unqual = T;
}

/// Avoid instantiating `Unqual` on already-unqualified mutable types (hot ECS path).
private template FastUnqual(T)
{
    static if (is(T == const) || is(T == immutable) || is(T == shared) || is(T == inout))
        alias FastUnqual = Unqual!T;
    else
        alias FastUnqual = T;
}

private template CopyQuals(From, To)
{
    static if (is(From U == immutable U))               alias CopyQuals = immutable(To);
    else static if (is(From U == shared inout const U)) alias CopyQuals = shared(inout(const(To)));
    else static if (is(From U == shared inout U))       alias CopyQuals = shared(inout(To));
    else static if (is(From U == shared const U))       alias CopyQuals = shared(const(To));
    else static if (is(From U == shared U))             alias CopyQuals = shared(To);
    else static if (is(From U == inout const U))        alias CopyQuals = inout(const(To));
    else static if (is(From U == inout U))              alias CopyQuals = inout(To);
    else static if (is(From U == const U))              alias CopyQuals = const(To);
    else                                                alias CopyQuals = To;
}

private enum bool isAggregate(T) =
    is(T == struct) || is(T == union) || is(T == class) || is(T == interface);

private template PointerTarget(T)
{
    static if (is(FastUnqual!T == U*, U))
        alias PointerTarget = FastUnqual!U;
    else
        alias PointerTarget = void;
}

private template QualifiedPointee(T)
{
    static if (is(FastUnqual!T == U*, U))
        alias QualifiedPointee = U;
    else
        alias QualifiedPointee = void;
}

private template BaseClassOf(C)
{
    static if (is(C == class) && is(C B == super) && B.length > 0 && is(B[0] == class) && !is(B[0] == Object))
        alias BaseClassOf = FastUnqual!(B[0]);
    else
        alias BaseClassOf = void;
}

private template containsType(Needle, Haystack...)
{
    private static bool _check()
    {
        bool found = false;
        static foreach (H; Haystack)
            static if (is(Needle == H))
                found = true;
        return found;
    }
    enum bool containsType = _check();
}

/// Safely upcasts a class reference `steps` base classes while preserving qualifiers.
/// Used only when a derived class shadows a base class field with a different type.
pragma(inline, true)
private auto ref upcastBase(size_t steps, T)(auto ref T obj)
{
    static if (steps == 0)
        return obj;
    else
    {
        alias B = BaseClassOf!(FastUnqual!T);
        return upcastBase!(steps - 1)(cast(CopyQuals!(T, B)) obj);
    }
}

/// Evaluate the exact type of `mixin(expr)` rooted at `ref T obj` without copying
/// and without emitting any probe function symbols (declaration-only `@property obj`).
private template ExprType(T, string expr)
{
    static if (is(T U == shared inout const U))      alias ExprType = shared(inout(const(ExprType!(U, expr))));
    else static if (is(T U == shared inout U))       alias ExprType = shared(inout(ExprType!(U, expr)));
    else static if (is(T U == inout const U))        alias ExprType = inout(const(ExprType!(U, expr)));
    else static if (is(T U == inout U))              alias ExprType = inout(ExprType!(U, expr));
    else
    {
        private static @property ref T obj();
        alias ExprType = typeof(mixin(expr));
    }
}

private template Seq(T...) { alias Seq = T; }

/// Class inheritance chain `[U, Base1, Base2, ...]` stopping before `Object` (just `[U]` for structs/unions/interfaces).
private template ClassChain(U)
{
    alias B = BaseClassOf!U;
    static if (is(B == void))
        alias ClassChain = Seq!(U);
    else
        alias ClassChain = Seq!(U, ClassChain!B);
}

private enum bool isSingleType(T...) = T.length == 1 && is(T[0]);

/// Safely obtain the target type of an `alias this` member `atName` on `U`
/// (handles both fields and 0-arg methods/`@property`, ignores AliasSeq like Tuple.expand).
private template AliasThisType(U, string atName)
{
    private static @property ref U _u();
    static if (__traits(compiles, isSingleType!(typeof(__traits(getMember, _u, atName)))) &&
               isSingleType!(typeof(__traits(getMember, _u, atName))))
        alias AliasThisType = typeof(__traits(getMember, _u, atName));
    else static if (__traits(compiles, isSingleType!(typeof(__traits(getMember, _u, atName)()))) &&
                    isSingleType!(typeof(__traits(getMember, _u, atName)())))
        alias AliasThisType = typeof(__traits(getMember, _u, atName)());
    else
        alias AliasThisType = void;
}

private enum bool isZeroArgMember(U, string name) =
    __traits(hasMember, U, name) &&
    !is(__traits(getMember, U, name)) &&
    (
        __traits(compiles, (ref U _u) { ((auto ref x) {})(__traits(getMember, _u, name)); }) ||
        __traits(compiles, (ref U _u) { __traits(getMember, _u, name)(); })
    );

/// Compile-time check: is non-field member `mname` on `U` publicly callable
/// (method, overloaded method, `@property` setter/getter, template method, or static callable)?
private template isCallableMember(U, string mname)
{
    static if (__traits(hasMember, U, mname) && !is(__traits(getMember, U, mname)))
    {
        static if (__traits(compiles, __traits(getOverloads, U, mname, true)) &&
                   __traits(getOverloads, U, mname, true).length > 0)
        {
            enum bool isCallableMember = () {
                static foreach (ov; __traits(getOverloads, U, mname, true))
                {
                    static if (__traits(compiles, __traits(getVisibility, ov)))
                    {
                        static if (__traits(getVisibility, ov) == "public" ||
                                   __traits(getVisibility, ov) == "export")
                            return true;
                    }
                    else
                        return true;
                }
                return false;
            }();
        }
        else static if (__traits(compiles, __traits(getVisibility, __traits(getMember, U, mname))) &&
                        __traits(getVisibility, __traits(getMember, U, mname)) != "public" &&
                        __traits(getVisibility, __traits(getMember, U, mname)) != "export")
        {
            enum bool isCallableMember = false;
        }
        else static if (__traits(compiles, __traits(isTemplate, __traits(getMember, U, mname))) &&
                        __traits(isTemplate, __traits(getMember, U, mname)))
        {
            enum bool isCallableMember = true;
        }
        else static if (__traits(compiles, isSingleType!(typeof(__traits(getMember, U, mname)))) &&
                        isSingleType!(typeof(__traits(getMember, U, mname))))
        {
            alias MT = FastUnqual!(typeof(__traits(getMember, U, mname)));
            enum bool isCallableMember = is(MT == delegate) ||
                                         (is(MT == _FP*, _FP) && is(_FP == function)) ||
                                         (isAggregate!MT && __traits(hasMember, MT, "opCall"));
        }
        else
            enum bool isCallableMember = false;
    }
    else
        enum bool isCallableMember = false;
}

// ---------------------------------------------------------------------------
// Shared CTFE Helpers (single copy for whole compilation; `-betterC` guarded)
// ---------------------------------------------------------------------------

private bool containsName()(const(string)[] list, string name)
{
    if (__ctfe)
    {
        foreach (item; list)
            if (item == name)
                return true;
    }
    return false;
}

private string sizeToStr()(size_t n)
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
        char[] res;
        res.length = buf.length - i;
        res[] = buf[i .. $];
        return cast(string) res;
    }
    return null;
}

/// Splice `parentExpr` into a relative expression template `rel`.
/// Fast path: `rel` begins with `.` (e.g. `".pos"`) -> `parentExpr ~ rel`.
/// General path: `rel` uses `$` placeholder (e.g. `"(*$.ptr)"` or `"upcastBase!1($).x"`).
private string combineExpr(string parentExpr, string rel)
{
    if (__ctfe)
    {
        if (rel.length == 0)
            return parentExpr;
        if (rel[0] == '.')
            return parentExpr ~ rel;
        foreach (i; 0 .. rel.length)
        {
            if (rel[i] == '$')
                return rel[0 .. i] ~ parentExpr ~ rel[i + 1 .. $];
        }
        return parentExpr ~ rel;
    }
    return null;
}

private string combineDisp(string parentDisp, string rel)
{
    if (__ctfe)
    {
        if (rel.length == 0)
            return parentDisp;
        if (rel[0] == '.')
            return parentDisp ~ rel;
        foreach (i; 0 .. rel.length)
        {
            if (rel[i] == '$')
                return rel[0 .. i] ~ parentDisp ~ rel[i + 1 .. $];
        }
        return parentDisp ~ rel;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Argument Forwarding Helpers (for Member Function Call Mode)
// ---------------------------------------------------------------------------

private template collectIsRef(args...)
{
    static if (args.length == 0)
        enum bool[] collectIsRef = [];
    else
        enum bool[args.length] collectIsRef = [__traits(isRef, args[0])] ~ collectIsRef!(args[1 .. $]);
}

private A probeRval(A)();
private ref A probeLval(A)();

pragma(inline, true)
private A forwardRval(A)(ref A val)
{
    static if (__traits(isCopyable, A) && !__traits(hasPostblit, A) && !__traits(hasCopyConstructor, A))
    {
        return val;
    }
    else
    {
        A result = void;
        auto dst = (cast(ubyte*) &result)[0 .. A.sizeof];
        auto src = (cast(ubyte*) &val)[0 .. A.sizeof];
        dst[] = src[];
        static if (__traits(isZeroInit, A))
        {
            src[] = 0;
        }
        else static if (__traits(compiles, { union U { A v = A.init; } U u; }))
        {
            union U { A v = A.init; }
            U u;
            src[] = (cast(const(ubyte)*) &u)[0 .. A.sizeof];
        }
        else
        {
            src[] = 0;
        }
        return result;
    }
}

private string probeArgList(alias argIsRef)()
{
    if (__ctfe)
    {
        string s;
        foreach (i; 0 .. argIsRef.length)
        {
            if (i > 0) s ~= ", ";
            if (argIsRef[i])
                s ~= "probeLval!(Args[" ~ sizeToStr(i) ~ "])()";
            else
                s ~= "probeRval!(Args[" ~ sizeToStr(i) ~ "])()";
        }
        return s;
    }
    return null;
}

private string forwardArgList(alias argIsRef)()
{
    if (__ctfe)
    {
        string s;
        foreach (i; 0 .. argIsRef.length)
        {
            if (i > 0) s ~= ", ";
            if (argIsRef[i])
                s ~= "args[" ~ sizeToStr(i) ~ "]";
            else
                s ~= "forwardRval(args[" ~ sizeToStr(i) ~ "])";
        }
        return s;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Unified Per-Type Cached Structural Index (Zero-Leak Enum Lambda)
// ---------------------------------------------------------------------------

private struct Hit
{
    string expr;     // D expression string rooted at `obj`
    string display;  // Human-readable path for diagnostics
    int depth;
}

private enum EntryKind : ubyte
{
    field,         // direct or nested instance data field (`tupleof[tupleIdx]` on `ownerExpr`)
    aliasThisVal,  // non-field `alias this` projection (type/pred target, not a tupleof field)
    ptrDeref,      // dereferenced pointee `(*expr)` (type/pred target, not a named member)
    extraZeroArg,  // non-field 0-arg member (method, @property, alias, enum, static var)
}

private struct IndexEntry
{
    string name;         // member name (empty for ptrDeref)
    string unqualMangle; // Unqual!FieldType.mangleof (empty for extraZeroArg)
    string expr;         // relative expression (starts with `.` or uses `$`)
    string display;      // null => identical to `expr` (populated only when display differs, e.g. shadowed base)
    int tupleIdx;        // index in `owner.tupleof` (>= 0 only for `EntryKind.field`, else -1)
    int nameDepth;       // depth for name lookup (-1 if not eligible for name lookup)
    int typeDepth;       // depth for type/pred lookup (-1 if not eligible for type/pred lookup)
    EntryKind kind;
}

private struct ContainerEntry
{
    string expr;      // relative expression of container (`""` for self, `".transform"`, etc.)
    string display;   // null => identical to `expr`
    int depth;        // nameDepth of members directly on this container
    bool hasOpDispatch;
}

private struct TypeIndex
{
    IndexEntry[] entries;
    ContainerEntry[] containers;
    string[] callableNames;
    bool anyOpDispatch;
    bool anyCallable;
}

private struct IndexBuilder
{
    IndexEntry[] entries;
    size_t entryLen;
    ContainerEntry[] containers;
    size_t contLen;
    string[] callableNames;
    size_t callLen;
    bool anyOpDispatch;
    bool anyCallable;
}

private void pushEntry(ref IndexBuilder b, IndexEntry e)
{
    if (__ctfe)
    {
        if (b.entryLen == b.entries.length)
            b.entries.length = b.entries.length == 0 ? 16 : b.entries.length * 2;
        b.entries[b.entryLen++] = e;
    }
}

private void pushContainer(ref IndexBuilder b, ContainerEntry c)
{
    if (__ctfe)
    {
        if (b.contLen == b.containers.length)
            b.containers.length = b.containers.length == 0 ? 8 : b.containers.length * 2;
        b.containers[b.contLen++] = c;
    }
}

private void pushCallableName()(ref IndexBuilder b, string name)
{
    if (__ctfe)
    {
        b.anyCallable = true;
        foreach (i; 0 .. b.callLen)
            if (b.callableNames[i] == name) return;
        if (b.callLen == b.callableNames.length)
            b.callableNames.length = b.callableNames.length == 0 ? 8 : b.callableNames.length * 2;
        b.callableNames[b.callLen++] = name;
    }
}

private string entryDisplay(const(IndexEntry) e)
{
    return e.display.length > 0 ? e.display : e.expr;
}

private string containerDisplay(const(ContainerEntry) c)
{
    return c.display.length > 0 ? c.display : c.expr;
}

/// Derive the owning container relative expression for an `EntryKind.field` entry
/// on demand (e.g. `".a.b.pos"` -> `".a.b"`, `".pos"` -> `""`, `"upcastBase!1($).x"` -> `"upcastBase!1($)"`).
private string entryOwnerExpr()(string relExpr)
{
    if (__ctfe)
    {
        for (size_t i = relExpr.length; i > 0; i--)
        {
            if (relExpr[i - 1] == '.')
                return relExpr[0 .. i - 1];
        }
        return "";
    }
    return null;
}

/// Merge a child aggregate's cached `TypeIndex` into `b` using pre-sized geometric buffers
/// (eliminates quadratic CTFE array reallocation and redundant display/owner string copies).
private void mergeChildIndex(
    ref IndexBuilder b,
    const(TypeIndex) sub,
    string stepExpr,
    string stepDisp,
    int nameDelta,
    int typeDelta)
{
    if (__ctfe)
    {
        if (sub.anyOpDispatch) { b.anyOpDispatch = true; b.anyCallable = true; }
        if (sub.anyCallable)
        {
            b.anyCallable = true;
            foreach (cn; sub.callableNames)
                pushCallableName(b, cn);
        }
        immutable bool customDisp = (stepDisp.length > 0);
        string effStepDisp = customDisp ? stepDisp : stepExpr;

        if (sub.containers.length > 0)
        {
            size_t needC = b.contLen + sub.containers.length;
            if (needC > b.containers.length)
            {
                size_t capC = b.containers.length == 0 ? 8 : b.containers.length;
                while (capC < needC) capC *= 2;
                b.containers.length = capC;
            }
            foreach (c; sub.containers)
            {
                string ce = (c.expr.length == 0) ? stepExpr
                    : (c.expr[0] == '.' ? (stepExpr ~ c.expr) : combineExpr(stepExpr, c.expr));
                string cd = null;
                if (customDisp || c.display.length > 0)
                {
                    string cdisp = c.display.length > 0 ? c.display : c.expr;
                    cd = (cdisp.length == 0) ? effStepDisp
                        : (cdisp[0] == '.' ? (effStepDisp ~ cdisp) : combineDisp(effStepDisp, cdisp));
                }
                b.containers[b.contLen++] = ContainerEntry(ce, cd, c.depth + nameDelta, c.hasOpDispatch);
            }
        }

        if (sub.entries.length > 0)
        {
            size_t needE = b.entryLen + sub.entries.length;
            if (needE > b.entries.length)
            {
                size_t capE = b.entries.length == 0 ? 16 : b.entries.length;
                while (capE < needE) capE *= 2;
                b.entries.length = capE;
            }
            foreach (e; sub.entries)
            {
                string ee = (e.expr.length > 0 && e.expr[0] == '.') ? (stepExpr ~ e.expr) : combineExpr(stepExpr, e.expr);
                string ed = null;
                if (customDisp || e.display.length > 0)
                {
                    string edisp = e.display.length > 0 ? e.display : e.expr;
                    ed = (edisp.length > 0 && edisp[0] == '.') ? (effStepDisp ~ edisp) : combineDisp(effStepDisp, edisp);
                }
                b.entries[b.entryLen++] = IndexEntry(
                    e.name,
                    e.unqualMangle,
                    ee,
                    ed,
                    e.tupleIdx,
                    e.nameDepth >= 0 ? (e.nameDepth + nameDelta) : -1,
                    e.typeDepth >= 0 ? (e.typeDepth + typeDelta) : -1,
                    e.kind
                );
            }
        }
    }
}

/// Memoized relative structural index for unqualified aggregate `U`.
/// Computed ONCE per distinct `(U, Visited...)` inside an immediately-invoked `enum` lambda:
///   - ZERO emitted per-type CTFE function symbols in DMD and LDC!
///   - Value structs/unions pass empty `Visited` when `Visited.length == 0`, so shared
///     component types (`Transform`, `Position`, ...) are cached once across all archetypes.
///   - Crossing a pointer, class, interface, or non-field `alias this` engages cycle tracking.
private template RelIndex(U, Visited...)
{
    enum TypeIndex RelIndex = () {
        if (__ctfe)
        {
            IndexBuilder b;
            enum bool selfOpDisp = __traits(hasMember, U, "opDispatch");
            pushContainer(b, ContainerEntry("", null, 0, selfOpDisp));
            b.anyOpDispatch = selfOpDisp;
            b.anyCallable = selfOpDisp;

            enum bool isClassU = is(U == class);
            enum bool _hasAliasThisU = __traits(compiles, __traits(getAliasThis, U)) &&
                                       __traits(getAliasThis, U).length > 0;
            string[] seenFields;
            string[] aliasThisNames;
            string[] hiddenNames; // non-public/export fields: not candidates, not traversed, hide nothing

            // 1. Direct `alias this` on U (subtype projection: nameDelta = 1, typeDepth = 1)
            static if (_hasAliasThisU)
            {
                static foreach (atName; __traits(getAliasThis, U))
                {{
                    static if (__traits(compiles, __traits(getVisibility, __traits(getMember, U, atName))))
                        enum bool atVisible = __traits(getVisibility, __traits(getMember, U, atName)) == "public" ||
                                              __traits(getVisibility, __traits(getMember, U, atName)) == "export";
                    else
                        enum bool atVisible = true;

                    static if (atVisible)
                    {
                        alias AT = AliasThisType!(U, atName);
                        static if (!is(AT == void))
                        {
                            alias UAT = FastUnqual!AT;
                            enum string stepExpr = "." ~ atName;
                            aliasThisNames ~= atName;

                            int foundIdx = -1;
                            enum bool nestedSelf = __traits(isNested, U);
                            enum size_t selfLimit = nestedSelf ? (U.tupleof.length - 1) : U.tupleof.length;
                            static foreach (ti, alias atField; U.tupleof)
                            {
                                static if (ti < selfLimit && __traits(identifier, atField) == atName)
                                    foundIdx = cast(int) ti;
                            }

                            pushEntry(b, IndexEntry(
                                atName,
                                UAT.mangleof,
                                stepExpr,
                                null,
                                foundIdx,
                                0, // direct member of U
                                1, // subtype projection beats ordinary fields (depth 2)
                                foundIdx >= 0 ? EntryKind.field : EntryKind.aliasThisVal
                            ));
                            static if (isCallableMember!(U, atName))
                                pushCallableName(b, atName);

                            static if (is(UAT == struct) || is(UAT == union))
                            {
                                static if (Visited.length == 0 && __traits(hasMember, U, atName) &&
                                           is(typeof(__traits(getMember, U.init, atName))))
                                {
                                    static if (!is(UAT == U))
                                        mergeChildIndex(b, RelIndex!UAT, stepExpr, null, 1, 2);
                                }
                                else static if (!containsType!(UAT, U, Visited))
                                    mergeChildIndex(b, RelIndex!(UAT, U, Visited), stepExpr, null, 1, 2);
                            }
                            else static if (is(UAT == class) || is(UAT == interface))
                            {
                                static if (!containsType!(UAT, U, Visited))
                                    mergeChildIndex(b, RelIndex!(UAT, U, Visited), stepExpr, null, 2, 3);
                            }
                            else static if (is(UAT == _AP*, _AP) && (is(_AP == struct) || is(_AP == union) || is(_AP == class) || is(_AP == interface)))
                            {
                                alias PT = FastUnqual!_AP;
                                static if (!containsType!(PT, U, Visited))
                                {
                                    pushEntry(b, IndexEntry(
                                        "",
                                        PT.mangleof,
                                        "(*$" ~ stepExpr ~ ")",
                                        null,
                                        -1,
                                        -1,
                                        3,
                                        EntryKind.ptrDeref
                                    ));
                                    mergeChildIndex(b, RelIndex!(PT, U, Visited), stepExpr, null, 2, 3);
                                }
                            }
                        }
                    }
                    else
                    {
                        hiddenNames ~= atName;
                    }
                }}
            }

            // 2. Walk U and its class base hierarchy (avoid instantiating ClassChain/BaseClassOf for structs/unions)
            static if (isClassU)
                alias _chain = ClassChain!U;
            else
                alias _chain = Seq!(U);

            enum bool _hasExtraMembersU = () {
                enum size_t uLim = __traits(isNested, U) ? (U.tupleof.length - 1) : U.tupleof.length;
                static if (__traits(allMembers, U).length > uLim || is(U == class) || is(U == interface))
                    return true;
                else
                {
                    static foreach (_si, alias _sf; U.tupleof)
                        static if (_si < uLim && !__traits(hasMember, U, __traits(identifier, _sf)))
                            return true;
                    return false;
                }
            }();
            enum bool _trackSeen = isClassU || _hasExtraMembersU;

            static foreach (baseSteps, CurC; _chain)
            {{
                enum bool isNestedCur = __traits(isNested, CurC);
                enum size_t limit = isNestedCur ? (CurC.tupleof.length - 1) : CurC.tupleof.length;
                if (b.entryLen + limit > b.entries.length)
                    b.entries.length = b.entryLen + limit + 8;

                static foreach (i, alias curField; CurC.tupleof)
                {{
                    static if (i < limit && (__traits(getVisibility, curField) == "public" ||
                                             __traits(getVisibility, curField) == "export"))
                    {
                        alias F = typeof(curField);
                        enum fname = __traits(identifier, curField);
                        alias UF = FastUnqual!F;
                        enum bool addressable = __traits(hasMember, CurC, fname);

                        static if (isClassU && baseSteps > 0)
                            bool shadowed = containsName(seenFields, fname);
                        else
                            enum bool shadowed = false;

                        static if (_hasAliasThisU && baseSteps == 0)
                            bool viaAliasThis = !shadowed && (aliasThisNames.length > 0) && containsName(aliasThisNames, fname);
                        else
                            enum bool viaAliasThis = false;

                        static if (_trackSeen)
                        {
                            if (!shadowed)
                                seenFields ~= fname;
                        }

                        static if (isClassU && baseSteps > 0)
                        {
                            string stepExpr;
                            string stepDisp;
                            static if (addressable)
                            {
                                stepExpr = shadowed ? ("upcastBase!" ~ sizeToStr(baseSteps) ~ "($)." ~ fname) : ("." ~ fname);
                                stepDisp = shadowed ? (".(" ~ CurC.stringof ~ ")." ~ fname) : null;
                            }
                            else
                            {
                                enum idxStr = i.stringof;
                                stepExpr = shadowed ? ("upcastBase!" ~ sizeToStr(baseSteps) ~ "($).tupleof[" ~ idxStr ~ "]") : (".tupleof[" ~ idxStr ~ "]");
                                stepDisp = shadowed ? (".(" ~ CurC.stringof ~ ").tupleof[" ~ idxStr ~ "]") : null;
                            }
                        }
                        else
                        {
                            enum string stepDisp = null;
                            static if (addressable)
                                enum string stepExpr = "." ~ fname;
                            else
                                enum string stepExpr = ".tupleof[" ~ i.stringof ~ "]";
                        }

                        static if (!(_hasAliasThisU && baseSteps == 0))
                        {
                            pushEntry(b, IndexEntry(
                                fname,
                                UF.mangleof,
                                stepExpr,
                                stepDisp,
                                cast(int) i,
                                shadowed ? -1 : 0,
                                2,
                                EntryKind.field
                            ));

                            static if (is(UF == struct) || is(UF == union))
                            {
                                static if (__traits(hasMember, UF, "opCall"))
                                    pushCallableName(b, fname);
                                static if (Visited.length == 0)
                                    mergeChildIndex(b, RelIndex!UF, stepExpr, stepDisp, 2, 2);
                                else static if (!containsType!(UF, U, Visited))
                                    mergeChildIndex(b, RelIndex!(UF, U, Visited), stepExpr, stepDisp, 2, 2);
                            }
                            else static if (is(UF == class) || is(UF == interface))
                            {
                                static if (__traits(hasMember, UF, "opCall"))
                                    pushCallableName(b, fname);
                                static if (!containsType!(UF, U, Visited))
                                    mergeChildIndex(b, RelIndex!(UF, U, Visited), stepExpr, stepDisp, 3, 3);
                            }
                            else static if (is(UF == _P*, _P))
                            {
                                static if (is(_P == function))
                                    pushCallableName(b, fname);
                                else static if (is(_P == struct) || is(_P == union) || is(_P == class) || is(_P == interface))
                                {
                                    alias PT = FastUnqual!_P;
                                    static if (!containsType!(PT, U, Visited))
                                    {
                                        pushEntry(b, IndexEntry(
                                            "",
                                            PT.mangleof,
                                            "(*" ~ combineExpr("$", stepExpr) ~ ")",
                                            stepDisp.length > 0 ? ("(*" ~ combineDisp("$", stepDisp) ~ ")") : null,
                                            -1,
                                            -1,
                                            3,
                                            EntryKind.ptrDeref
                                        ));
                                        mergeChildIndex(b, RelIndex!(PT, U, Visited), stepExpr, stepDisp, 3, 3);
                                    }
                                }
                            }
                            else static if (is(UF == delegate))
                            {
                                pushCallableName(b, fname);
                            }
                        }
                        else if (!viaAliasThis)
                        {
                            pushEntry(b, IndexEntry(
                                fname,
                                UF.mangleof,
                                stepExpr,
                                stepDisp,
                                cast(int) i,
                                shadowed ? -1 : 0,
                                2,
                                EntryKind.field
                            ));

                            static if (is(UF == struct) || is(UF == union))
                            {
                                static if (__traits(hasMember, UF, "opCall"))
                                    pushCallableName(b, fname);
                                static if (Visited.length == 0)
                                    mergeChildIndex(b, RelIndex!UF, stepExpr, stepDisp, 2, 2);
                                else static if (!containsType!(UF, U, Visited))
                                    mergeChildIndex(b, RelIndex!(UF, U, Visited), stepExpr, stepDisp, 2, 2);
                            }
                            else static if (is(UF == class) || is(UF == interface))
                            {
                                static if (__traits(hasMember, UF, "opCall"))
                                    pushCallableName(b, fname);
                                static if (!containsType!(UF, U, Visited))
                                    mergeChildIndex(b, RelIndex!(UF, U, Visited), stepExpr, stepDisp, 3, 3);
                            }
                            else static if (is(UF == _P*, _P))
                            {
                                static if (is(_P == function))
                                    pushCallableName(b, fname);
                                else static if (is(_P == struct) || is(_P == union) || is(_P == class) || is(_P == interface))
                                {
                                    alias PT = FastUnqual!_P;
                                    static if (!containsType!(PT, U, Visited))
                                    {
                                        pushEntry(b, IndexEntry(
                                            "",
                                            PT.mangleof,
                                            "(*" ~ combineExpr("$", stepExpr) ~ ")",
                                            stepDisp.length > 0 ? ("(*" ~ combineDisp("$", stepDisp) ~ ")") : null,
                                            -1,
                                            -1,
                                            3,
                                            EntryKind.ptrDeref
                                        ));
                                        mergeChildIndex(b, RelIndex!(PT, U, Visited), stepExpr, stepDisp, 3, 3);
                                    }
                                }
                            }
                            else static if (is(UF == delegate))
                            {
                                pushCallableName(b, fname);
                            }
                        }
                    }
                    else static if (i < limit)
                    {
                        hiddenNames ~= __traits(identifier, curField);
                    }
                }}

                // 3. Extra 0-arg non-field members on U (methods, @property, aliases, enums, static vars)
                //    plus callable member tracking for `CallScope!U`.
                // Pure compile-time gate: ZERO instantiations on pure-data ECS structs!
                static if (baseSteps == 0 && _hasExtraMembersU)
                {
                    static foreach (mname; __traits(allMembers, U))
                    {{
                        static if (mname != "this" && mname != "__ctor" && mname != "__dtor" &&
                                   mname != "__xdtor" && mname != "__postblit" && mname != "__xpostblit" &&
                                   mname != "opAssign" && mname != "Monitor" && mname != "factory")
                        {
                            if (!containsName(seenFields, mname) && !containsName(aliasThisNames, mname) &&
                                !containsName(hiddenNames, mname))
                            {
                                static if (isCallableMember!(U, mname))
                                    pushCallableName(b, mname);
                                static if (isZeroArgMember!(U, mname))
                                {
                                    pushEntry(b, IndexEntry(
                                        mname,
                                        "",
                                        "." ~ mname,
                                        null,
                                        -1,
                                        0,
                                        -1,
                                        EntryKind.extraZeroArg
                                    ));
                                }
                            }
                        }
                    }}
                }
            }}

            return TypeIndex(
                b.entries[0 .. b.entryLen],
                b.containers[0 .. b.contLen],
                b.callLen > 0 ? b.callableNames[0 .. b.callLen] : null,
                b.anyOpDispatch,
                b.anyCallable
            );
        }
        return TypeIndex.init;
    }();
}

// ---------------------------------------------------------------------------
// Pre-Ranked Compiler-Table Scopes (`NameScope!U`, `TypeScope!U`, `CallScope!U`)
// ---------------------------------------------------------------------------

private bool isIdentStr()(string s)
{
    if (__ctfe)
    {
        if (s.length == 0) return false;
        foreach (char c; s)
        {
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '_'))
                return false;
        }
        return true;
    }
    return false;
}

/// Rank all entries in `entries` once per type using one unified O(N) open-addressing
/// table (identical in normal D and `-betterC`, zero `core.internal.newaa` dependency,
/// O(1) sampled key hash with zero per-char CTFE loops) and emit `enum n_<key>="...";` /
/// `enum t_<mangle>="...";` declarations into a single pre-sized buffer.
private string buildScopeCode()(const(IndexEntry)[] entries, bool byType)
{
    if (__ctfe)
    {
        if (entries.length == 0) return "";

        struct RankSlot
        {
            string key;
            string bestRel;
            int bestDepth;
            int count;
        }

        RankSlot[] slots;
        slots.length = entries.length;
        size_t nSlots = 0;

        size_t cap = 16;
        while (cap < entries.length * 2) cap *= 2;
        size_t mask = cap - 1;
        int[] table;
        table.length = cap; // 0 = empty, stored as (slotIdx + 1)

        foreach (e; entries)
        {
            int d = byType ? e.typeDepth : e.nameDepth;
            if (d < 0) continue;
            string key = byType ? e.unqualMangle : e.name;
            size_t klen = key.length;
            if (klen == 0) continue;

            // O(1) sampled key hash + fmix32 finalizer (zero per-character CTFE loop!)
            uint h = cast(uint) klen;
            h ^= (cast(uint) cast(ubyte) key[0]) << 5;
            h ^= (cast(uint) cast(ubyte) key[klen - 1]) << 11;
            h ^= (cast(uint) cast(ubyte) key[klen >> 1]) << 17;
            h ^= (cast(uint) cast(ubyte) key[klen >> 2]) << 23;
            h ^= h >> 16;
            h *= 0x85ebca6bu;
            h ^= h >> 13;
            h *= 0xc2b2ae35u;
            h ^= h >> 16;

            size_t bi = h & mask;
            int found = -1;
            while (table[bi] != 0)
            {
                int si = table[bi] - 1;
                if (slots[si].key == key) { found = si; break; }
                bi = (bi + 1) & mask;
            }
            if (found < 0)
            {
                slots[nSlots] = RankSlot(key, e.expr, d, 1);
                table[bi] = cast(int)(nSlots + 1);
                nSlots++;
            }
            else
            {
                if (d < slots[found].bestDepth)
                {
                    slots[found].bestDepth = d;
                    slots[found].bestRel = e.expr;
                    slots[found].count = 1;
                }
                else if (d == slots[found].bestDepth && e.expr != slots[found].bestRel)
                {
                    slots[found].count++;
                }
            }
        }

        immutable string prefix = byType ? "enum t_" : "enum n_";
        size_t totalChars = 0;
        size_t nw = 0;
        foreach (si; 0 .. nSlots)
        {
            if (slots[si].count != 1) continue;
            string key = slots[si].key;
            if (byType && !isIdentStr(key)) continue;
            string rel = slots[si].bestRel;
            if (rel.length > 0 && rel[0] == '.')
            {
                // Avoid intermediate `"obj" ~ rel` allocation: write `"=\"obj"` + rel directly!
                slots[nw] = RankSlot(key, rel, 1, 1);
                totalChars += prefix.length + key.length + 5 + rel.length + 3;
            }
            else
            {
                string fullExpr = combineExpr("obj", rel);
                slots[nw] = RankSlot(key, fullExpr, 0, 1);
                totalChars += prefix.length + key.length + 2 + fullExpr.length + 3;
            }
            nw++;
        }

        if (nw == 0) return "";
        char[] buf;
        buf.length = totalChars;
        size_t pos = 0;
        foreach (wi; 0 .. nw)
        {
            auto w = slots[wi];
            buf[pos .. pos + prefix.length] = prefix[]; pos += prefix.length;
            buf[pos .. pos + w.key.length] = w.key[]; pos += w.key.length;
            if (w.bestDepth == 1)
            {
                buf[pos .. pos + 5] = "=\"obj"; pos += 5;
            }
            else
            {
                buf[pos .. pos + 2] = "=\""; pos += 2;
            }
            buf[pos .. pos + w.bestRel.length] = w.bestRel[]; pos += w.bestRel.length;
            buf[pos .. pos + 3] = "\";\n"; pos += 3;
        }
        return cast(string) buf;
    }
    return "";
}

private string buildCallScopeCode()(const(string)[] names)
{
    if (__ctfe)
    {
        if (names.length == 0) return "";
        size_t totalChars = 0;
        foreach (nm; names)
            if (isIdentStr(nm))
                totalChars += 7 + nm.length + 4; // "enum c_" ~ nm ~ "=1;\n"
        if (totalChars == 0) return "";
        char[] buf;
        buf.length = totalChars;
        size_t pos = 0;
        foreach (nm; names)
        {
            if (!isIdentStr(nm)) continue;
            buf[pos .. pos + 7] = "enum c_"; pos += 7;
            buf[pos .. pos + nm.length] = nm[]; pos += nm.length;
            buf[pos .. pos + 4] = "=1;\n"; pos += 4;
        }
        return cast(string) buf;
    }
    return "";
}

private struct NameScope(U)
{
    mixin(buildScopeCode(RelIndex!U.entries, false));
}

private struct TypeScope(U)
{
    mixin(buildScopeCode(RelIndex!U.entries, true));
}

private struct CallScope(U)
{
    mixin(buildCallScopeCode(RelIndex!U.callableNames));
}

/// Fast per-type short-circuit: `false` on pure-data structs (zero `CallScope` instantiation!).
private template hasAnyCallable(T)
{
    static if (isRowRef!T)
        alias Root = TargetRoot!(FastUnqual!T.__ExtractRowType);
    else
        alias Root = TargetRoot!T;

    static if (is(Root == void))
        enum bool hasAnyCallable = false;
    else
        enum bool hasAnyCallable = RelIndex!Root.anyCallable;
}

/// O(1) callable-name check (only evaluated when `hasAnyCallable!T` is `true`).
private template mayBeCallableName(T, string name)
{
    static if (isRowRef!T)
        alias Root = TargetRoot!(FastUnqual!T.__ExtractRowType);
    else
        alias Root = TargetRoot!T;

    static if (is(Root == void))
        enum bool mayBeCallableName = false;
    else static if (RelIndex!Root.anyOpDispatch)
        enum bool mayBeCallableName = true;
    else static if (isIdentStr(name))
        enum bool mayBeCallableName = __traits(hasMember, CallScope!Root, "c_" ~ name);
    else
        enum bool mayBeCallableName = false;
}

private template TargetRoot(T)
{
    alias UT = FastUnqual!T;
    static if (isAggregate!UT)
        alias TargetRoot = UT;
    else static if (isAggregate!(PointerTarget!UT))
        alias TargetRoot = PointerTarget!UT;
    else
        alias TargetRoot = void;
}

// ---------------------------------------------------------------------------
// Shared Hit Ranking & Diagnostics (single copy for whole compilation)
// ---------------------------------------------------------------------------

private Hit[] bestHits(const(Hit)[] all)
{
    if (__ctfe)
    {
        Hit[] best;
        foreach (h; all)
        {
            if (best.length == 0 || h.depth < best[0].depth)
            {
                best = null;
                best ~= h;
            }
            else if (h.depth == best[0].depth)
            {
                bool dup = false;
                foreach (b; best)
                {
                    if (b.expr == h.expr)
                    {
                        dup = true;
                        break;
                    }
                }
                if (!dup)
                    best ~= h;
            }
        }
        return best;
    }
    return null;
}

private string formatHits()(const(Hit)[] hits)
{
    if (__ctfe)
    {
        string s;
        foreach (h; hits)
            s ~= "\n  " ~ h.display;
        return s;
    }
    return null;
}

private Hit[] lookupNameEntries(const(IndexEntry)[] entries, string name)
{
    if (__ctfe)
    {
        Hit[] hits;
        foreach (e; entries)
        {
            if (e.nameDepth >= 0 && e.name == name)
                hits ~= Hit(combineExpr("obj", e.expr), combineDisp("", entryDisplay(e)), e.nameDepth);
        }
        return hits;
    }
    return null;
}

private Hit[] lookupTypeEntries(const(IndexEntry)[] entries, string wantMangle)
{
    if (__ctfe)
    {
        Hit[] hits;
        foreach (e; entries)
        {
            if (e.typeDepth >= 0 && e.unqualMangle == wantMangle)
                hits ~= Hit(combineExpr("obj", e.expr), combineDisp("", entryDisplay(e)), e.typeDepth);
        }
        return hits;
    }
    return null;
}

private struct FastLookup
{
    Hit hit;
    string err;
}

/// Zero-allocation fast-path lookup for non-opDispatch name queries (eliminates intermediate Hit[] arrays!).
private FastLookup fastResolveName()(const(IndexEntry)[] entries, string typeName, string name)
{
    if (__ctfe)
    {
        string bestExpr;
        string bestDisp;
        int bestDepth = int.max;
        int count = 0;
        foreach (e; entries)
        {
            if (e.nameDepth < 0 || e.name != name) continue;
            if (count == 0 || e.nameDepth < bestDepth)
            {
                bestExpr = combineExpr("obj", e.expr);
                bestDisp = combineDisp("", entryDisplay(e));
                bestDepth = e.nameDepth;
                count = 1;
            }
            else if (e.nameDepth == bestDepth)
            {
                string candExpr = combineExpr("obj", e.expr);
                if (candExpr != bestExpr)
                    count++;
            }
        }
        if (count == 0)
            return FastLookup(Hit.init, typeName ~ " has no member named `" ~ name ~ "`");
        if (count > 1)
        {
            string msg = "`" ~ name ~ "` is ambiguous in " ~ typeName ~ ":";
            foreach (e; entries)
                if (e.nameDepth == bestDepth && e.name == name)
                    msg ~= "\n  " ~ combineDisp("", entryDisplay(e));
            return FastLookup(Hit.init, msg);
        }
        return FastLookup(Hit(bestExpr, bestDisp, bestDepth), null);
    }
    return FastLookup.init;
}

/// Zero-allocation fast-path lookup for unqualified exact-type queries.
private FastLookup fastResolveType()(const(IndexEntry)[] entries, string typeName, string targetName, string wantMangle, bool selfMatch, bool derefMatch)
{
    if (__ctfe)
    {
        if (selfMatch)
            return FastLookup(Hit("obj", "<self>", 0), null);
        string bestExpr;
        string bestDisp;
        int bestDepth = int.max;
        int count = 0;
        if (derefMatch)
        {
            bestExpr = "(*obj)";
            bestDisp = "(*)";
            bestDepth = 1;
            count = 1;
        }
        foreach (e; entries)
        {
            if (e.typeDepth < 0 || e.unqualMangle != wantMangle) continue;
            if (count == 0 || e.typeDepth < bestDepth)
            {
                bestExpr = combineExpr("obj", e.expr);
                bestDisp = combineDisp("", entryDisplay(e));
                bestDepth = e.typeDepth;
                count = 1;
            }
            else if (e.typeDepth == bestDepth)
            {
                string candExpr = combineExpr("obj", e.expr);
                if (candExpr != bestExpr)
                    count++;
            }
        }
        if (count == 0)
            return FastLookup(Hit.init, typeName ~ " has no nested member of type `" ~ targetName ~ "`");
        if (count > 1)
        {
            string msg = "type `" ~ targetName ~ "` is ambiguous in " ~ typeName ~ ":";
            if (derefMatch && bestDepth == 1)
                msg ~= "\n  (*)";
            foreach (e; entries)
                if (e.typeDepth == bestDepth && e.unqualMangle == wantMangle)
                    msg ~= "\n  " ~ combineDisp("", entryDisplay(e));
            return FastLookup(Hit.init, msg);
        }
        return FastLookup(Hit(bestExpr, bestDisp, bestDepth), null);
    }
    return FastLookup.init;
}

/// Fast zero-CTFE expression resolution for name queries via `NameScope!Root`.
private template resolveNameExpr(T, string name)
{
    alias Root = TargetRoot!T;
    static if (!is(Root == void) && !RelIndex!Root.anyOpDispatch &&
               __traits(hasMember, NameScope!Root, "n_" ~ name))
        enum string resolveNameExpr = __traits(getMember, NameScope!Root, "n_" ~ name);
    else
        enum string resolveNameExpr = resolveName!(T, name).expr;
}

/// Fast zero-CTFE expression resolution for unqualified type queries via `TypeScope!Root`.
private template resolveTypeExpr(T, Target)
{
    static if (is(Target == FastUnqual!Target))
    {
        static if (is(FastUnqual!T == Target))
            enum string resolveTypeExpr = "obj";
        else
        {
            alias Root = TargetRoot!T;
            static if (!is(Root == void) && !isAggregate!(FastUnqual!T) && is(Root == Target))
            {
                static if (__traits(compiles, __traits(getAliasThis, Root)) && __traits(getAliasThis, Root).length > 0)
                    enum string resolveTypeExpr = resolveType!(T, Target).expr;
                else
                    enum string resolveTypeExpr = "(*obj)";
            }
            else static if (!is(Root == void) && __traits(hasMember, TypeScope!Root, "t_" ~ Target.mangleof))
                enum string resolveTypeExpr = __traits(getMember, TypeScope!Root, "t_" ~ Target.mangleof);
            else
                enum string resolveTypeExpr = resolveType!(T, Target).expr;
        }
    }
    else
        enum string resolveTypeExpr = resolveType!(T, Target).expr;
}

// ---------------------------------------------------------------------------
// Engine 1A: Name Lookup (0 args) — O(1) Cached RelIndex Lookup
// ---------------------------------------------------------------------------

private template resolveName(T, string name)
{
    alias Root = TargetRoot!T;
    static if (is(Root == void))
    {
        static assert(false, T.stringof ~ " has no member named `" ~ name ~ "`");
    }
    else
    {
        static if (!RelIndex!Root.anyOpDispatch)
        {
            enum res = fastResolveName(RelIndex!Root.entries, T.stringof, name);
            static assert(res.err is null, res.err);
            enum Hit resolveName = res.hit;
        }
        else
        {
            enum hits = bestHits(queryNameHits!(T, name));
            static assert(hits.length != 0,
                T.stringof ~ " has no member named `" ~ name ~ "`");
            static assert(hits.length == 1,
                "`" ~ name ~ "` is ambiguous in " ~ T.stringof ~ ":" ~ formatHits(hits));
            enum Hit resolveName = hits.length == 1 ? hits[0] : Hit.init;
        }
    }
}

private template queryNameHits(T, string name)
{
    alias Root = TargetRoot!T;
    static if (is(Root == void))
    {
        enum Hit[] queryNameHits = null;
    }
    else
    {
        enum TypeIndex idx = RelIndex!Root;
        static if (!idx.anyOpDispatch)
        {
            enum Hit[] queryNameHits = lookupNameEntries(idx.entries, name);
        }
        else
        {
            enum Hit[] queryNameHits = () {
                if (__ctfe)
                {
                    Hit[] hits = lookupNameEntries(idx.entries, name);
                    static foreach (c; idx.containers)
                    {
                        static if (c.hasOpDispatch)
                        {{
                            enum cExpr = combineExpr("obj", c.expr);
                            enum cDisp = combineDisp("", containerDisplay(c));
                            static if (__traits(compiles, (ref T obj) {
                                ((auto ref x) {})(mixin(cExpr ~ "." ~ name));
                            }))
                            {
                                hits ~= Hit(cExpr ~ "." ~ name, cDisp ~ "." ~ name, c.depth);
                            }
                        }}
                    }
                    return hits;
                }
                return null;
            }();
        }
    }
}

// ---------------------------------------------------------------------------
// Engine 1B: Name Call Forwarding (Args.length > 0) — Flat Over Cached Containers
// ---------------------------------------------------------------------------

private struct CallSearchResult
{
    Hit[] callable;
    Hit[] named;
}

private template queryCallResult(T, string name, alias argIsRef, Args...)
{
    alias Root = TargetRoot!T;
    static if (is(Root == void))
    {
        enum CallSearchResult queryCallResult = CallSearchResult.init;
    }
    else
    {
        enum TypeIndex idx = RelIndex!Root;
        enum CallSearchResult queryCallResult = () {
            if (__ctfe)
            {
                CallSearchResult res;
                static foreach (c; idx.containers)
                {{
                    enum cExpr = combineExpr("obj", c.expr);
                    enum cDisp = combineDisp("", containerDisplay(c));
                    alias ContainerT = ExprType!(T, cExpr);
                    alias UC = FastUnqual!ContainerT;
                    static if (__traits(hasMember, UC, name) && !is(__traits(getMember, UC, name)))
                    {
                        res.named ~= Hit(cExpr ~ "." ~ name, cDisp ~ "." ~ name, c.depth);
                        static if (__traits(compiles, (ref ContainerT _u) {
                            mixin("__traits(getMember, _u, name)(" ~ probeArgList!(argIsRef)() ~ ");");
                        }))
                        {
                            res.callable ~= Hit(cExpr ~ "." ~ name, cDisp ~ "." ~ name, c.depth);
                        }
                    }
                }}
                return res;
            }
            return CallSearchResult.init;
        }();
    }
}

private template resolveCall(T, string name, alias argIsRef, Args...)
{
    enum res = queryCallResult!(T, name, argIsRef, Args);
    enum hits = bestHits(res.callable);
    static assert(hits.length != 0 || res.named.length == 0,
        "`" ~ name ~ "` found in " ~ T.stringof ~ " at:" ~ formatHits(res.named) ~
        "\n  but none are callable with argument types " ~ Args.stringof);
    static assert(hits.length != 0,
        T.stringof ~ " has no callable member named `" ~ name ~ "`");
    static assert(hits.length == 1,
        "call to `" ~ name ~ "` with " ~ Args.stringof ~ " is ambiguous in " ~
        T.stringof ~ ":" ~ formatHits(hits));
    enum Hit resolveCall = hits.length == 1 ? hits[0] : Hit.init;
}

// ---------------------------------------------------------------------------
// Engine 2: Exact Type Lookup — O(1) Cached RelIndex via `mangleof`
// ---------------------------------------------------------------------------

private template matchesType(FieldT, Target)
{
    static if (is(Target == FastUnqual!Target))
        enum bool matchesType = is(FastUnqual!FieldT == Target);
    else
        enum bool matchesType = is(FieldT == Target);
}

private template queryTypeHits(T, Target)
{
    alias Root = TargetRoot!T;
    enum bool exactQual = !is(Target == FastUnqual!Target);
    enum string wantMangle = FastUnqual!Target.mangleof;

    static if (!exactQual)
    {
        // Fast unqualified path: pure CTFE lookup in shared RelIndex!Root
        enum Hit[] queryTypeHits = () {
            if (__ctfe)
            {
                Hit[] hits;
                static if (is(FastUnqual!T == Target))
                    hits ~= Hit("obj", "<self>", 0);
                static if (!is(Root == void))
                {
                    static if (!isAggregate!(FastUnqual!T) && is(Root == Target))
                        hits ~= Hit("(*obj)", "(*)", 1);
                    hits ~= lookupTypeEntries(RelIndex!Root.entries, wantMangle);
                }
                return hits;
            }
            return null;
        }();
    }
    else
    {
        // Exact-qualifier path: pre-filter by Unqual!Target.mangleof, then verify exact `typeof` on `T`
        enum Hit[] queryTypeHits = () {
            if (__ctfe)
            {
                Hit[] hits;
                static if (is(T == Target))
                    hits ~= Hit("obj", "<self>", 0);
                static if (!is(Root == void))
                {
                    static if (!isAggregate!(FastUnqual!T) && is(QualifiedPointee!T == Target))
                        hits ~= Hit("(*obj)", "(*)", 1);
                    enum Hit[] cands = lookupTypeEntries(RelIndex!Root.entries, wantMangle);
                    static foreach (h; cands)
                    {
                        static if (is(ExprType!(T, h.expr) == Target))
                            hits ~= h;
                    }
                }
                return hits;
            }
            return null;
        }();
    }
}

private template resolveType(T, Target)
{
    enum bool exactQual = !is(Target == FastUnqual!Target);
    static if (!exactQual)
    {
        alias Root = TargetRoot!T;
        static if (is(FastUnqual!T == Target))
        {
            enum Hit resolveType = Hit("obj", "<self>", 0);
        }
        else static if (is(Root == void))
        {
            static assert(false, T.stringof ~ " has no nested member of type `" ~ Target.stringof ~ "`");
        }
        else
        {
            enum bool derefMatch = !isAggregate!(FastUnqual!T) && is(Root == Target);
            enum res = fastResolveType(RelIndex!Root.entries, T.stringof, Target.stringof, Target.mangleof, false, derefMatch);
            static assert(res.err is null, res.err);
            enum Hit resolveType = res.hit;
        }
    }
    else
    {
        enum hits = bestHits(queryTypeHits!(T, Target));
        static assert(hits.length != 0,
            T.stringof ~ " has no nested member of type `" ~ Target.stringof ~ "`");
        static assert(hits.length == 1,
            "type `" ~ Target.stringof ~ "` is ambiguous in " ~ T.stringof ~ ":" ~ formatHits(hits));
        enum Hit resolveType = hits.length == 1 ? hits[0] : Hit.init;
    }
}

// ---------------------------------------------------------------------------
// Engine 3: Predicate Lookup — Flat Over Cached RelIndex Fields
// ---------------------------------------------------------------------------

private template evalFieldPred(alias Pred, alias sym, DeclF)
{
    static if (__traits(compiles, { enum bool _ = cast(bool) Pred!(sym); }))
        enum bool evalFieldPred = cast(bool) Pred!(sym);
    else static if (__traits(compiles, { enum bool _ = cast(bool) Pred!(DeclF); }))
        enum bool evalFieldPred = cast(bool) Pred!(DeclF);
    else
        enum bool evalFieldPred = false;
}

private template evalTypePred(alias Pred, FieldT)
{
    static if (__traits(compiles, { enum bool _ = cast(bool) Pred!(FieldT); }))
        enum bool evalTypePred = cast(bool) Pred!(FieldT);
    else
        enum bool evalTypePred = false;
}

private enum bool isNonTemplateCallable(alias sym) =
    !__traits(isTemplate, sym) && isConcreteCallable!sym;

private template queryPredHits(T, alias Pred)
{
    alias Root = TargetRoot!T;
    static if (is(Root == void) || isNonTemplateCallable!Pred)
    {
        enum Hit[] queryPredHits = null;
    }
    else
    {
        enum TypeIndex idx = RelIndex!Root;
        enum Hit[] queryPredHits = () {
            if (__ctfe)
            {
                Hit[] hits;
                static foreach (e; idx.entries)
                {
                    static if (e.typeDepth >= 0)
                    {{
                        enum fullExpr = combineExpr("obj", e.expr);
                        enum fullDisp = combineDisp("", entryDisplay(e));
                        static if (e.kind == EntryKind.field && e.tupleIdx >= 0)
                        {
                            enum oExpr = combineExpr("obj", entryOwnerExpr(e.expr));
                            alias OwnerT = FastUnqual!(ExprType!(Root, oExpr));
                            static if (isAggregate!(PointerTarget!OwnerT))
                                alias OwnerAgg = PointerTarget!OwnerT;
                            else
                                alias OwnerAgg = OwnerT;
                            alias DeclF = typeof(OwnerAgg.tupleof[e.tupleIdx]);
                            static if (evalFieldPred!(Pred, OwnerAgg.tupleof[e.tupleIdx], DeclF))
                                hits ~= Hit(fullExpr, fullDisp, e.typeDepth);
                        }
                        else
                        {
                            alias FieldT = ExprType!(Root, fullExpr);
                            static if (evalTypePred!(Pred, FieldT))
                                hits ~= Hit(fullExpr, fullDisp, e.typeDepth);
                        }
                    }}
                }
                return hits;
            }
            return null;
        }();
    }
}

private template resolvePred(T, alias Pred)
{
    static if (isNonTemplateCallable!Pred)
    {
        static assert(false,
            "`Extract!" ~ __traits(identifier, Pred) ~ "` expects a compile-time predicate template, " ~
            "not a callable function; did you mean `Apply!" ~ __traits(identifier, Pred) ~ "`?");
        enum Hit resolvePred = Hit.init;
    }
    else
    {
        enum hits = bestHits(queryPredHits!(T, Pred));
        static assert(hits.length != 0,
            T.stringof ~ " has no nested field matching predicate `" ~ __traits(identifier, Pred) ~ "`");
        static assert(hits.length == 1,
            "predicate `" ~ __traits(identifier, Pred) ~ "` is ambiguous in " ~
            T.stringof ~ ":" ~ formatHits(hits));
        enum Hit resolvePred = hits.length == 1 ? hits[0] : Hit.init;
    }
}

// ---------------------------------------------------------------------------
// SoA RowRef Support & Public Reflection Hooks (for companion modules like `ecs.d`)
// ---------------------------------------------------------------------------

private template isRowRef(T)
{
    alias UT = FastUnqual!T;
    static if (__traits(hasMember, UT, "__isExtractRowRef"))
        enum bool isRowRef = UT.__isExtractRowRef;
    else
        enum bool isRowRef = false;
}

/// Rewrite an expression rooted at `"obj"` on `RowT` (e.g. `"obj.kin.position.pos"` or
/// `"obj.tupleof[0].pos"`) into a column-indexed access on a `RowRef` (`"obj.__colAt!0().position.pos"`).
private string rewriteRowExpr(RowT)(string expr)
{
    if (__ctfe)
    {
        if (expr == "obj")
            return "obj.toStruct()";

        // Handle wrapped deref `(*obj.field...)`
        if (expr.length >= 2 && expr[0] == '(' && expr[1] == '*' && expr[$ - 1] == ')')
            return "(*" ~ rewriteRowExpr!RowT(expr[2 .. $ - 1]) ~ ")";

        // Expect `"obj." ~ firstField ~ rest`
        if (expr.length > 4 && expr[0 .. 4] == "obj.")
        {
            string afterObj = expr[4 .. $];
            // Check synthetic `.tupleof[N]...`
            if (afterObj.length >= 9 && afterObj[0 .. 8] == "tupleof[")
            {
                size_t close = 8;
                while (close < afterObj.length && afterObj[close] != ']')
                    close++;
                string colIdxStr = afterObj[8 .. close];
                string rest = (close + 1 < afterObj.length) ? afterObj[close + 1 .. $] : "";
                return "obj.__colAt!" ~ colIdxStr ~ "()" ~ rest;
            }

            // Normal field name `.fname...`
            size_t dot = 0;
            while (dot < afterObj.length && afterObj[dot] != '.')
                dot++;
            string firstName = afterObj[0 .. dot];
            string rest = (dot < afterObj.length) ? afterObj[dot .. $] : "";

            static foreach (ci, alias _rf; RowT.tupleof)
            {
                if (__traits(identifier, _rf) == firstName)
                    return "obj.__colAt!" ~ sizeToStr(ci) ~ "()" ~ rest;
            }
        }
        return expr;
    }
    return null;
}

/// Public compile-time hook: resolve the D expression rooted at `"obj"` for `Target` on `T`.
enum string extractTypeExpr(T, Target) = resolveTypeExpr!(T, Target);

/// Public compile-time hook: resolve the D expression rooted at `"obj"` for `name` on `T`.
enum string extractNameExpr(T, string name) = resolveNameExpr!(T, name);

// ---------------------------------------------------------------------------
// Multi-Match View (`ExtractView`)
// ---------------------------------------------------------------------------

private string[] sortedUniqueExprs(const(Hit)[] hits)
{
    if (__ctfe)
    {
        // Copy and insertion-sort by depth (shallowest first), preserving declaration order on ties
        Hit[] sorted;
        foreach (h; hits)
        {
            bool dup = false;
            foreach (s; sorted)
            {
                if (s.expr == h.expr)
                {
                    dup = true;
                    break;
                }
            }
            if (!dup)
                sorted ~= h;
        }
        foreach (i; 1 .. sorted.length)
        {
            auto key = sorted[i];
            size_t j = i;
            while (j > 0 && sorted[j - 1].depth > key.depth)
            {
                sorted[j] = sorted[j - 1];
                j--;
            }
            sorted[j] = key;
        }
        string[] res;
        foreach (h; sorted)
            res ~= h.expr;
        return res;
    }
    return null;
}

/// Replace leading `"obj"` token in an expression with `"(*_ptr)"` for `ExtractView`.
private string replaceObjWithDerefPtr()(string expr)
{
    if (__ctfe)
    {
        if (expr == "obj")
            return "(*_ptr)";
        // Replace all occurrences of identifier `obj` preceded by start/`(`/`*` and followed by `.`/`)`/end
        string out_;
        size_t i = 0;
        while (i < expr.length)
        {
            if (i + 3 <= expr.length && expr[i .. i + 3] == "obj")
            {
                bool leftOk = (i == 0 || expr[i - 1] == '(' || expr[i - 1] == '*');
                bool rightOk = (i + 3 == expr.length || expr[i + 3] == '.' || expr[i + 3] == ')');
                if (leftOk && rightOk)
                {
                    out_ ~= "(*_ptr)";
                    i += 3;
                    continue;
                }
            }
            out_ ~= expr[i];
            i++;
        }
        return out_;
    }
    return null;
}

private template AllSameExprType(T, alias exprs)
{
    static if (exprs.length == 0)
        enum bool AllSameExprType = false;
    else
    {
        alias FirstT = ExprType!(T, exprs[0]);
        private static bool _check()
        {
            bool ok = true;
            static foreach (i; 1 .. exprs.length)
                static if (!is(ExprType!(T, exprs[i]) == FirstT))
                    ok = false;
            return ok;
        }
        enum bool AllSameExprType = _check();
    }
}

/// Stack-only, ref-preserving view over all matching members of `T`.
struct ExtractView(T, alias exprs)
{
    private T* _ptr;
    private size_t _cur = 0;

    enum size_t length = exprs.length;

    pragma(inline, true)
    this(return scope T* p) @safe pure nothrow @nogc
    {
        _ptr = p;
    }

    /// Access the `i`-th matched member by `ref` (works for both homogeneous and heterogeneous matches).
    pragma(inline, true)
    auto ref get(size_t i)() return scope
    if (i < exprs.length)
    {
        enum e = replaceObjWithDerefPtr(exprs[i]);
        return mixin(e);
    }

    // Homogeneous range & random-access interface (`foreach (ref elem; view)` & `view[i]`)
    // Works across @safe/@system, pure/impure, @nogc/GC, nothrow/throwing, -preview=dip1000, and -betterC!
    static if (exprs.length == 0)
    {
        pragma(inline, true) bool empty() const scope @safe pure nothrow @nogc { return true; }
        pragma(inline, true) void popFront() scope @safe pure nothrow @nogc {}
        pragma(inline, true) int front() const scope @safe pure nothrow @nogc { assert(0); }
    }
    else static if (AllSameExprType!(T, exprs))
    {
        alias ElemT = ExprType!(T, exprs[0]);

        pragma(inline, true) bool empty() const scope @safe pure nothrow @nogc { return _cur >= exprs.length; }
        pragma(inline, true) void popFront() scope @safe pure nothrow @nogc { _cur++; }

        pragma(inline, true)
        auto ref ElemT opIndex(size_t idx) return scope
        {
            assert(idx < exprs.length);
            switch (idx)
            {
                static foreach (i; 0 .. exprs.length)
                {
                    case i: return get!i();
                }
                default: assert(0);
            }
        }

        pragma(inline, true)
        auto ref ElemT front() return scope
        {
            return opIndex(_cur);
        }
    }
}

// ---------------------------------------------------------------------------
// Engine 4: Alias-Based UFCS & Multi-Component System Dispatch (`Apply`)
// ---------------------------------------------------------------------------

private template FnParamsOf(alias fn)
{
    static if (is(typeof(fn) P == __parameters))
        alias FnParamsOf = P;
    else static if (is(typeof(*fn) P == __parameters))
        alias FnParamsOf = P;
    else static if (is(typeof(fn) F == delegate) && is(F P == __parameters))
        alias FnParamsOf = P;
    else
        alias FnParamsOf = void;
}

private enum bool isConcreteCallable(alias fn) = !is(FnParamsOf!fn == void);

private string probePrefixArgs(size_t k)()
{
    if (__ctfe)
    {
        string s;
        foreach (i; 0 .. k)
        {
            if (i > 0) s ~= ", ";
            s ~= "probeLval!(Params[" ~ sizeToStr(i) ~ "])()";
        }
        return s;
    }
    return null;
}

/// Count minimum required leading arguments for concrete callable `fn` (excludes trailing default params).
private template CountRequiredParams(alias fn)
{
    alias Params = FnParamsOf!fn;
    private static size_t _calc()
    {
        static foreach (k; 0 .. Params.length + 1)
        {
            static if (__traits(compiles, () {
                mixin("fn(" ~ probePrefixArgs!k() ~ ");");
            }))
                return k;
        }
        return Params.length;
    }
    enum size_t CountRequiredParams = _calc();
}

/// Number of leading component parameters `Apply!fn(obj, extraArgs)` will extract from `obj`.
template applyExtractCount(alias fn, ExtraArgs...)
if (isConcreteCallable!fn)
{
    alias Params = FnParamsOf!fn;
    enum size_t req = CountRequiredParams!fn;
    static if (ExtraArgs.length > Params.length)
        enum size_t applyExtractCount = size_t.max; // too many args
    else
    {
        enum size_t rem = Params.length - ExtraArgs.length;
        enum size_t applyExtractCount = (rem < req) ? rem : req;
    }
}

/// Public compile-time hook: returns the extracted expression strings (rooted at `"obj"`)
/// for each leading component parameter of concrete callable `fn` on `T`.
template applyComponentExprs(T, alias fn, ExtraArgs...)
if (isConcreteCallable!fn)
{
    alias Params = FnParamsOf!fn;
    enum size_t nExt = applyExtractCount!(fn, ExtraArgs);
    static assert(nExt != size_t.max,
        "too many arguments (" ~ sizeToStr(ExtraArgs.length) ~ ") for `" ~ __traits(identifier, fn) ~ "`");

    static if (nExt == size_t.max)
    {
        enum string[] applyComponentExprs = null;
    }
    else
    {
        enum string[nExt] applyComponentExprs = () {
            if (__ctfe)
            {
                string[nExt] exprs;
                static foreach (i; 0 .. nExt)
                    exprs[i] = resolveTypeExpr!(T, FastUnqual!(Params[i]));
                return exprs;
            }
            return (string[nExt]).init;
        }();
    }
}

/// Resolve all overloads of `fn` if it is a module/aggregate overload set; otherwise just `Seq!(fn)`.
private template OverloadsOf(alias fn)
{
    static if (__traits(compiles, __traits(getOverloads, __traits(parent, fn), __traits(identifier, fn), true)))
    {
        alias _ov = __traits(getOverloads, __traits(parent, fn), __traits(identifier, fn), true);
        static if (_ov.length > 0)
            alias OverloadsOf = _ov;
        else
            alias OverloadsOf = Seq!(fn);
    }
    else
    {
        alias OverloadsOf = Seq!(fn);
    }
}

/// Check if a single concrete overload `ov` can be applied to `T` with trailing `(Args, argIsRef)`.
private template canApplyConcrete(T, alias ov, alias argIsRef, Args...)
{
    alias EffT = SelectRowOrSelf!T;
    alias Params = FnParamsOf!ov;
    enum size_t nExt = applyExtractCount!(ov, Args);
    static if (nExt == size_t.max || nExt == 0)
    {
        // Note: if nExt == 0, caller passed all args explicitly -> not component extraction
        enum bool canApplyConcrete = false;
    }
    else
    {
        private static bool _allFound()
        {
            bool ok = true;
            static foreach (i; 0 .. nExt)
                static if (!hasExtract!(EffT, FastUnqual!(Params[i])))
                    ok = false;
            return ok;
        }
        static if (!_allFound())
        {
            enum bool canApplyConcrete = false;
        }
        else
        {
            enum string callProbe = () {
                if (__ctfe)
                {
                    string s;
                    static foreach (i; 0 .. nExt)
                    {
                        if (i > 0) s ~= ", ";
                        static if (isRowRef!T)
                            s ~= rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(resolveTypeExpr!(EffT, FastUnqual!(Params[i])));
                        else
                            s ~= resolveTypeExpr!(EffT, FastUnqual!(Params[i]));
                    }
                    static if (Args.length > 0)
                    {
                        if (nExt > 0) s ~= ", ";
                        s ~= probeArgList!(argIsRef)();
                    }
                    return s;
                }
                return null;
            }();
            enum bool canApplyConcrete = __traits(compiles, (ref T obj) {
                mixin("ov(" ~ callProbe ~ ");");
            });
        }
    }
}

private template SelectRowOrSelf(T)
{
    static if (isRowRef!T)
        alias SelectRowOrSelf = CopyQuals!(T, FastUnqual!T.__ExtractRowType);
    else
        alias SelectRowOrSelf = T;
}

/// Probe a template free function `tplFn` against `<self>` and all fields in `RelIndex!Root`.
private template queryTemplateApplyHits(T, alias tplFn, alias argIsRef, Args...)
{
    alias EffT = SelectRowOrSelf!T;
    alias Root = TargetRoot!EffT;
    enum Hit[] queryTemplateApplyHits = () {
        if (__ctfe)
        {
            Hit[] hits;
            // Depth 0: <self>
            static if (!isRowRef!T)
            {
                static if (__traits(compiles, (ref T obj) {
                    static if (Args.length == 0)
                        tplFn(obj);
                    else
                        mixin("tplFn(obj, " ~ probeArgList!(argIsRef)() ~ ");");
                }))
                {
                    hits ~= Hit("obj", "<self>", 0);
                }
            }
            static if (!is(Root == void))
            {
                enum TypeIndex idx = RelIndex!Root;
                static foreach (e; idx.entries)
                {
                    static if (e.typeDepth >= 0)
                    {{
                        enum rawExpr = combineExpr("obj", e.expr);
                        static if (isRowRef!T)
                            enum effExpr = rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(rawExpr);
                        else
                            enum effExpr = rawExpr;
                        enum disp = combineDisp("", entryDisplay(e));
                        static if (__traits(compiles, (ref T obj) {
                            static if (Args.length == 0)
                                mixin("tplFn(" ~ effExpr ~ ");");
                            else
                                mixin("tplFn(" ~ effExpr ~ ", " ~ probeArgList!(argIsRef)() ~ ");");
                        }))
                        {
                            hits ~= Hit(effExpr, disp, e.typeDepth);
                        }
                    }}
                }
            }
            return hits;
        }
        return null;
    }();
}

private template overloadExactScore(alias ov, Args...)
{
    static if (isConcreteCallable!ov)
    {
        alias Params = FnParamsOf!ov;
        enum size_t nExt = applyExtractCount!(ov, Args);
        private static int _score()
        {
            int sc = 0;
            static if (nExt != size_t.max && nExt + Args.length <= Params.length)
            {
                static foreach (j; 0 .. Args.length)
                {
                    static if (is(FastUnqual!(Args[j]) == FastUnqual!(Params[nExt + j])))
                        sc++;
                }
            }
            return sc;
        }
        enum int overloadExactScore = _score();
    }
    else
        enum int overloadExactScore = -1;
}

/// Select the unique best matching overload index (`>= 0`), or `-1` (none), or `-2` (ambiguous).
/// Prefers higher exact-type match count on trailing `Args` (mirrors D's exact-vs-conversion ranking).
private template selectBestOverload(T, alias fn, alias argIsRef, Args...)
{
    alias Ovs = OverloadsOf!fn;
    enum int selectBestOverload = () {
        int bestIdx = -1;
        int bestScore = int.min;
        int count = 0;
        static foreach (i; 0 .. Ovs.length)
        {{
            static if (isConcreteCallable!(Ovs[i]))
            {
                static if (canApplyConcrete!(T, Ovs[i], argIsRef, Args))
                {
                    enum int sc = overloadExactScore!(Ovs[i], Args);
                    if (count == 0 || sc > bestScore)
                    {
                        bestIdx = cast(int) i;
                        bestScore = sc;
                        count = 1;
                    }
                    else if (sc == bestScore)
                    {
                        count++;
                    }
                }
            }
            else
            {
                static if (bestHits(queryTemplateApplyHits!(T, Ovs[i], argIsRef, Args)).length == 1)
                {
                    enum int sc = -1;
                    if (count == 0 || sc > bestScore)
                    {
                        bestIdx = cast(int) i;
                        bestScore = sc;
                        count = 1;
                    }
                    else if (sc == bestScore)
                    {
                        count++;
                    }
                }
            }
        }}
        return count == 1 ? bestIdx : (count == 0 ? -1 : -2);
    }();
}

private template checkApply(T, alias fn, alias argIsRef, Args...)
{
    alias Ovs = OverloadsOf!fn;
    static if (Ovs.length == 1)
    {
        static if (isConcreteCallable!(Ovs[0]))
            enum bool checkApply = canApplyConcrete!(T, Ovs[0], argIsRef, Args);
        else
            enum bool checkApply = bestHits(queryTemplateApplyHits!(T, Ovs[0], argIsRef, Args)).length == 1;
    }
    else
    {
        enum bool checkApply = selectBestOverload!(T, fn, argIsRef, Args) >= 0;
    }
}

pragma(inline, true)
private auto ref invokeConcrete(alias ov, T, alias argIsRef, bool checkNulls, Args...)(auto ref T obj, auto ref Args args)
{
    alias EffT = SelectRowOrSelf!T;
    alias Params = FnParamsOf!ov;
    enum size_t nExt = applyExtractCount!(ov, Args);
    static assert(nExt != size_t.max && nExt > 0,
        "cannot apply `" ~ __traits(identifier, ov) ~ "` to " ~ T.stringof ~
        " with extra argument types " ~ Args.stringof);

    static if (nExt != size_t.max && nExt > 0)
    {
        enum string[nExt] extExprs = () {
            if (__ctfe)
            {
                string[nExt] arr;
                static foreach (i; 0 .. nExt)
                {
                    static if (isRowRef!T)
                        arr[i] = rewriteRowExpr!(FastUnqual!T.__ExtractRowType)(resolveTypeExpr!(EffT, FastUnqual!(Params[i])));
                    else
                        arr[i] = resolveTypeExpr!(EffT, FastUnqual!(Params[i]));
                }
                return arr;
            }
            return (string[nExt]).init;
        }();

        enum string callArgs = () {
            if (__ctfe)
            {
                string s;
                foreach (i; 0 .. nExt)
                {
                    if (i > 0) s ~= ", ";
                    s ~= extExprs[i];
                }
                static if (Args.length > 0)
                    s ~= ", " ~ forwardArgList!(argIsRef)();
                return s;
            }
            return null;
        }();

        static if (checkNulls)
        {
            enum string combinedGuard = () {
                if (__ctfe)
                {
                    string g;
                    static foreach (i; 0 .. nExt)
                    {{
                        enum string gi = nullGuardExpr!(T, extExprs[i]);
                        static if (gi.length > 0)
                        {
                            if (g.length > 0) g ~= " && ";
                            g ~= gi;
                        }
                    }}
                    return g;
                }
                return null;
            }();
            static if (combinedGuard.length > 0)
            {
                if (!mixin(combinedGuard))
                    return false;
            }
            mixin("ov(" ~ callArgs ~ ");");
            return true;
        }
        else
        {
            return mixin("ov(" ~ callArgs ~ ")");
        }
    }
}

pragma(inline, true)
private auto ref invokeTemplate(alias tplFn, T, alias argIsRef, bool checkNulls, Args...)(auto ref T obj, auto ref Args args)
{
    enum hits = bestHits(queryTemplateApplyHits!(T, tplFn, argIsRef, Args));
    static assert(hits.length != 0,
        "cannot apply template `" ~ __traits(identifier, tplFn) ~ "` to any component of " ~
        T.stringof ~ " with extra arguments " ~ Args.stringof);
    static assert(hits.length == 1,
        "application of template `" ~ __traits(identifier, tplFn) ~ "` to " ~ T.stringof ~
        " is ambiguous:" ~ formatHits(hits));
    static if (hits.length == 1)
    {
        static if (checkNulls)
        {
            enum string guard = nullGuardExpr!(T, hits[0].expr);
            static if (guard.length > 0)
            {
                if (!mixin(guard))
                    return false;
            }
            static if (Args.length == 0)
                mixin("tplFn(" ~ hits[0].expr ~ ");");
            else
                mixin("tplFn(" ~ hits[0].expr ~ ", " ~ forwardArgList!(argIsRef)() ~ ");");
            return true;
        }
        else
        {
            static if (Args.length == 0)
                return mixin("tplFn(" ~ hits[0].expr ~ ")");
            else
                return mixin("tplFn(" ~ hits[0].expr ~ ", " ~ forwardArgList!(argIsRef)() ~ ")");
        }
    }
}

pragma(inline, true)
private auto ref applyDispatch(alias fn, T, alias argIsRef, bool checkNulls, Args...)(auto ref T obj, auto ref Args args)
{
    alias Ovs = OverloadsOf!fn;
    static if (Ovs.length == 1)
    {
        static if (isConcreteCallable!(Ovs[0]))
            return invokeConcrete!(Ovs[0], T, argIsRef, checkNulls, Args)(obj, args);
        else
            return invokeTemplate!(Ovs[0], T, argIsRef, checkNulls, Args)(obj, args);
    }
    else
    {
        enum int matchedIdx = selectBestOverload!(T, fn, argIsRef, Args);
        static assert(matchedIdx != -1,
            "no overload of `" ~ __traits(identifier, fn) ~ "` matches " ~ T.stringof ~
            " with extra argument types " ~ Args.stringof);
        static assert(matchedIdx != -2,
            "multiple overloads of `" ~ __traits(identifier, fn) ~ "` match " ~ T.stringof ~
            " with extra argument types " ~ Args.stringof);

        static if (matchedIdx >= 0)
        {
            alias Chosen = Ovs[matchedIdx];
            static if (isConcreteCallable!Chosen)
                return invokeConcrete!(Chosen, T, argIsRef, checkNulls, Args)(obj, args);
            else
                return invokeTemplate!(Chosen, T, argIsRef, checkNulls, Args)(obj, args);
        }
    }
}

