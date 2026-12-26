//! labelle-assembler#1025: compiles the `game` module `labelle test` uses
//! against the engine this example is built with, so a drift in
//! `engine.GameConfig`'s parameters (or in the stubs passed to it) fails here
//! instead of in a game's tests.

const std = @import("std");
const testing = std.testing;
const engine = @import("labelle-engine");
const game_mod = @import("game");
const Game = game_mod.Game;
const Nudge = @import("../hooks/nudge.zig").Nudge;

test "the tests game module instantiates against the current engine" {
    var g = Game.init(testing.allocator);
    defer g.deinit();
    const e = g.createEntity();
    try testing.expect(g.ecs_backend.entityExists(e));
    try testing.expectEqual(game_mod.EntityId, @TypeOf(e));
}

test "a hook reaches the game through game_ptr" {
    var g = Game.init(testing.allocator);
    defer g.deinit();
    const e = g.createEntity();
    g.addComponent(e, engine.Position{ .x = 1, .y = 2 });
    var hook: Nudge = .{ .game_ptr = @ptrCast(&g) };
    hook.engine__entity_created(.{ .entity = e });
    try testing.expectEqual(@as(f32, 2), g.getComponent(e, engine.Position).?.x);
}
