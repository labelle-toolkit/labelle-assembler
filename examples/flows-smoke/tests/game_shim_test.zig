//! labelle-assembler#1025: compiles the generated `.labelle/tests/`
//! `game` shim against the engine this fixture is built with, so a drift
//! in `engine.GameConfig`'s parameter list (or in the stubs the shim
//! passes) fails here instead of in a game's `labelle test`. Importing a
//! generated flow module also compiles its `@import("game")` uses.

const std = @import("std");
const testing = std.testing;

const game_mod = @import("game");
const Game = game_mod.Game;
const tick_flow = @import("../scripts/flows/tick.zig");

test "the tests-target game shim instantiates against the current engine" {
    var g = Game.init(testing.allocator);
    defer g.deinit();

    const e = g.createEntity();
    try testing.expect(g.ecs_backend.entityExists(e));
    try testing.expectEqual(game_mod.EntityId, @TypeOf(e));
}

test "a generated flow module compiles against the tests-target shim" {
    try testing.expect(@hasDecl(tick_flow, "FlowEventHandler"));
}
