//! Logs what the labelle-gamepad plugin reports through its public API, so
//! CI can assert it (labelle-assembler#953):
//!
//!   [gamepad] connected id=<id>
//!   [gamepad] pressed id=<id> button=right_face_down
//!   [gamepad] disconnected id=<id>
//!
//! Gamepads are the plugin's alone: the backends dropped their own gamepad
//! paths (labelle-gamepad#1 Phase D) and engine v7 drops its gamepad API
//! (labelle-assembler#1001), so there is no engine-side reading to compare.
//!
//! The run ends by itself after `RUN_SECONDS` of game time (`game.quit()`),
//! which a windowed backend needs. The null backend's loop never sleeps, so
//! this script paces every frame to about 60 Hz: game time then tracks wall
//! time, long enough for the uinput feeder to plug a pad, press and unplug
//! it. The null loop also stops at `LABELLE_NULL_FRAMES`, so CI sets that
//! above `RUN_SECONDS * 60`. `[gamepad] done frames=<n>` marks a clean end.

const std = @import("std");
const gamepad = @import("gamepad");

pub const game_states = .{"playing"};

/// Controller ids the script watches. A new pad takes the lowest free id,
/// so the single CI pad is 0.
const WATCHED: u32 = 4;

/// Game time the run lasts. The feeder (`tools/uinput_pad.py`) is done
/// well before this.
const RUN_SECONDS: f32 = 12;

pub fn State(comptime EcsBackend: type) type {
    _ = EcsBackend;
    return struct {
        frame: u32 = 0,
        elapsed: f32 = 0,
        done: bool = false,
        seen: [WATCHED]bool = @splat(false),
    };
}

pub fn tick(game: anytype, state: anytype, _: anytype, dt: f32) void {
    if (state.done) return;
    state.frame += 1;
    state.elapsed += dt;

    for (0..WATCHED) |i| {
        const id: u32 = @intCast(i);

        const now = gamepad.isAvailable(id);
        if (now != state.seen[i]) {
            game.log.info("[gamepad] {s} id={d}", .{ if (now) "connected" else "disconnected", id });
            state.seen[i] = now;
        }
        if (now and gamepad.isButtonPressed(id, .right_face_down)) {
            game.log.info("[gamepad] pressed id={d} button=right_face_down", .{id});
        }
    }

    if (state.elapsed >= RUN_SECONDS) {
        game.log.info("[gamepad] done frames={d}", .{state.frame});
        state.done = true;
        game.quit();
        return;
    }

    // ~60 Hz pacing for the headless loop (see the file comment). On a
    // windowed backend it only lowers the frame rate a little.
    const ts: std.c.timespec = .{ .sec = 0, .nsec = 16 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&ts, null);
}
