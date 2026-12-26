//! Moves every new entity one unit to the right, through the game itself.
//!
//! `game_ptr` points at the project's own `Game` type. `@import("game").Game`
//! has to be that same type: with any other one the reads below land on the
//! wrong offsets and crash (labelle-assembler#1025).

const std = @import("std");
const engine = @import("labelle-engine");
const game_mod = @import("game");

const Created = @FieldType(game_mod.PluginEvents, "engine__entity_created");

pub const Nudge = struct {
    game_ptr: *anyopaque = undefined,

    pub fn engine__entity_created(self: *Nudge, ev: Created) void {
        const game: *game_mod.Game = @ptrCast(@alignCast(self.game_ptr));
        const pos = game.getComponent(ev.entity, engine.Position) orelse return;
        pos.x += 1;
        std.log.info("[game-module] nudged to x={d} timers={d}", .{ pos.x, game.scheduler.pendingCount() });
    }
};
