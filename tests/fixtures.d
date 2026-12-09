/**
 * Cross-module fixture types for testing `extract` across module boundaries
 * (public/private visibility, classes, interfaces, pointers, unions, cycles).
 */
module fixtures;

struct Vec2
{
    float x = 0;
    float y = 0;
    enum zero = Vec2(0, 0); // static/enum member must not confuse type extraction
}

struct Vec3
{
    float x = 0;
    float y = 0;
    float z = 0;
    static immutable Vec3 origin = Vec3(0, 0, 0);
}

struct Position
{
    Vec3 pos;
}

struct Velocity
{
    Vec3 vel;
}

struct Transform
{
    Position position;
    float scale = 1.0f;
}

struct Health
{
    int hp = 100;
    int maxHp = 100;

    void damage(int amount) @safe pure nothrow @nogc
    {
        hp -= amount;
        if (hp < 0) hp = 0;
    }

    void damage(int amount, int armor) @safe pure nothrow @nogc
    {
        int effective = amount > armor ? amount - armor : 0;
        damage(effective);
    }

    void heal(int amount = 10) @safe pure nothrow @nogc
    {
        hp += amount;
        if (hp > maxHp) hp = maxHp;
    }

    int readHp() const @safe pure nothrow @nogc
    {
        return hp;
    }

    void reset() @safe pure nothrow @nogc
    {
        hp = maxHp;
    }

    T scaledHp(T)(T factor) const @safe pure nothrow @nogc
    {
        return cast(T)(hp * factor);
    }
}

struct Player
{
    Transform transform;
    Velocity velocity;
    Health health;
    string name = "hero";
}

// Cross-module visibility fixtures
struct Encapsulated
{
    private int secret = 42;
    public int visible = 7;
    private Transform hiddenTransform;
}

struct ShadowedPrivate
{
    private Transform hiddenTransform; // depth 1: .hiddenTransform.position.pos
    public Vec3 pos = Vec3(9, 9, 9);   // depth 0: .pos (wins over deeper private path!)
}

// Issue #1 Item 2: private fields must not shadow or cause ambiguity with public members
struct Vault
{
    private int secret = 7;
    int open = 1;
    int peek() const @safe pure nothrow @nogc { return secret; }
}

struct Guarded
{
    private Vault locked;
    Vault shown;
    private int open = 5;
}

struct PrivateAliasThis
{
    private Vault _priv;
    alias _priv this;
    Vault shown;
}

// Class hierarchy with field shadowing
class EntityBase
{
    int id = 100;
    int shadowed = 111; // shadowed by Derived.shadowed (float)
    Transform baseTransform;

    int compute(int a) const { return id + a; }
}

class EntityDerived : EntityBase
{
    float shadowed = 2.5f; // shadows EntityBase.shadowed with different type!
    string label = "derived";

    alias compute = EntityBase.compute;
    int compute(int a, int b) const { return id + a + b; }
}

interface IUpdater
{
    int tick(int dt);
    @property int ticks() const;
}

class ConcreteUpdater : IUpdater
{
    int count = 0;
    override int tick(int dt) { count += dt; return count; }
    override @property int ticks() const { return count; }
}
