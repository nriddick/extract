/**
 * `-betterC` verification suite for `extract` (zero DRuntime, zero GC, zero Phobos).
 */
module test_betterc;

import extract;

struct Vec3 { float x, y, z; }
struct Position { Vec3 pos; }
struct Transform { Position position; float scale; }

struct Health
{
    int hp;
    void damage(int amount) @safe pure nothrow @nogc
    {
        hp -= amount;
    }
}

struct Tag {}

struct Entity
{
    Transform transform;
    @Tag Health health;
}

extern(C) int main() @nogc nothrow
{
    Entity e;
    e.Extract!"pos" = Vec3(1.0f, 2.0f, 3.0f);
    e.Extract!Health.hp = 100;
    e.Extract!"damage"(30);

    if (e.Extract!"hp" != 70) return 1;
    if (e.Extract!Position.pos.y != 2.0f) return 2;
    if (e.Extract!(byUDA!Tag).hp != 70) return 3;

    // Rvalue read in -betterC
    if (Entity(Transform(Position(Vec3(4, 5, 6)), 2.0f), Health(50)).Extract!"scale" != 2.0f)
        return 4;

    return 0;
}
