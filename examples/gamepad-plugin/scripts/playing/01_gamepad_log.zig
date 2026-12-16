//! Logs what the labelle-gamepad plugin reports through its public API, and
//! what the engine's own gamepad input reports, so CI can assert both
//! (labelle-assembler#953):
//!
//!   [gamepad] connected id=<id>                    the plugin
//!   [gamepad] pressed id=<id> button=right_face_down
//!   [gamepad] disconnected id=<id>
//!   [engine] connected id=<id>                     the backend's own path
//!   [engine] pressed id=<id> button=right_face_down
//!
//! The `[engine]` lines are what proves coexistence on bgfx: the backend
//! (GLFW joysticks) and labelle-core's evdev fallback keep reading the same
//! pad while the plugin has it open. On the null backend the engine has no
//! gamepad input, so only `[gamepad]` lines appear there.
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
        plugin_seen: [WATCHED]bool = @splat(false),
        engine_seen: [WATCHED]bool = @splat(false),
    };
}

pub fn tick(game: anytype, state: anytype, _: anytype, dt: f32) void {
    if (state.done) return;
    state.frame += 1;
    state.elapsed += dt;

    for (0..WATCHED) |i| {
        const id: u32 = @intCast(i);

        const plugin_now = gamepad.isAvailable(id);
        if (plugin_now != state.plugin_seen[i]) {
            game.log.info("[gamepad] {s} id={d}", .{ if (plugin_now) "connected" else "disconnected", id });
            state.plugin_seen[i] = plugin_now;
        }
        if (plugin_now and gamepad.isButtonPressed(id, .right_face_down)) {
            game.log.info("[gamepad] pressed id={d} button=right_face_down", .{id});
        }

        const engine_now = game.isGamepadAvailable(id);
        if (engine_now != state.engine_seen[i]) {
            game.log.info("[engine] {s} id={d}", .{ if (engine_now) "connected" else "disconnected", id });
            state.engine_seen[i] = engine_now;
        }
        if (engine_now and game.isGamepadButtonPressed(id, .right_face_down)) {
            game.log.info("[engine] pressed id={d} button=right_face_down", .{id});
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
