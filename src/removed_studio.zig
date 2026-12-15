//! labelle-studio support this assembler used to offer and no longer does
//! (the `removed_backends.zig` / `removed_scripting.zig` pattern).
//!
//! labelle-studio was removed from labelle (labelle-assembler#916, Epic
//! #913). Its Play mode asked for an "editor-preview" wasm build in three
//! ways, and each one now fails with a hint that names the removal instead of
//! quietly building a game the studio cannot drive:
//!
//!   - `.editor_preview = true` in `project.labelle` (a pre-pass here, ahead
//!     of the typed parse's bare "unexpected field");
//!   - `LABELLE_EDITOR_PREVIEW=1` (or `true`) on a wasm generation (the env
//!     the studio set when it spawned `labelle build --platform=wasm`; it was
//!     always ignored on other platforms, and still is);
//!   - the assembler's own `--editor-preview` flag (`main.zig`).
//!
//! The socket preview (`LABELLE_PREVIEW`, `codegen/preview/loop.zig` /
//! `callback.zig`) is unrelated and stays: labelle-gui drives it.

const std = @import("std");

/// The env var the studio set to request an editor-preview build.
pub const env_var = "LABELLE_EDITOR_PREVIEW";

/// The project key / CLI flag spelling, for the hints.
pub const project_key = "editor_preview";
pub const flag = "--editor-preview";

pub const Error = error{StudioRemoved};

/// The hint every door prints, after naming what asked for the build.
pub const hint = "labelle-studio support (the editor-preview wasm build for its Play mode) was removed from labelle " ++
    "(labelle-assembler#916); build without it";

/// What `generate` prints, and `describe` reports as its `reason`, when a
/// wasm target still carries `LABELLE_EDITOR_PREVIEW=1`.
pub const env_message = "labelle-assembler: " ++ env_var ++ " is set, but " ++ hint;

/// True when an `LABELLE_EDITOR_PREVIEW` value asks for the build: `1` or
/// `true`, the spellings the old switch accepted. Anything else (`0`,
/// `false`, empty) was already "off".
pub fn envRequests(value: ?[]const u8) bool {
    const v = value orelse return false;
    return std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
}

/// Fail with `error.StudioRemoved` (logging the hint) when a wasm generation
/// still carries `LABELLE_EDITOR_PREVIEW=1`. `env_value` is the variable's
/// value, or null when unset. Pure, so tests can supply the value.
pub fn checkEnv(is_wasm: bool, env_value: ?[]const u8) Error!void {
    if (!is_wasm or !envRequests(env_value)) return;
    // Silenced under test: the Zig test runner fails any test that logs an
    // error, even when the error is the asserted outcome.
    if (!@import("builtin").is_test) {
        std.log.err("{s}", .{env_message});
    }
    return error.StudioRemoved;
}

/// True when the source's top level still sets `.editor_preview`. A source
/// that does not parse returns false: the strict typed parse owns that
/// diagnostic.
pub fn hasEditorPreviewKey(gpa: std.mem.Allocator, source: [:0]const u8) !bool {
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    if (ast.errors.len != 0) return false;
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{});
    defer zoir.deinit(gpa);
    if (zoir.hasCompileErrors()) return false;

    const root = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |fields| fields,
        else => return false,
    };
    for (root.names) |name| {
        if (std.mem.eql(u8, name.get(&zoir), project_key)) return true;
    }
    return false;
}

/// Fail with `error.StudioRemoved` (logging the hint) when `project.labelle`
/// still sets `.editor_preview`.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    if (!try hasEditorPreviewKey(gpa, source)) return;
    // `warn`, not `err`: like the typed parse's diagnostic, this is the
    // DETAIL of a failure the command layer reports as an error.
    std.log.warn("project.labelle: `.{s}`: {s}; remove the key", .{ project_key, hint });
    return error.StudioRemoved;
}

const testing = std.testing;

test "envRequests: only the old 'on' spellings ask for the removed build" {
    try testing.expect(envRequests("1"));
    try testing.expect(envRequests("true"));
    try testing.expect(!envRequests("0"));
    try testing.expect(!envRequests("false"));
    try testing.expect(!envRequests(""));
    try testing.expect(!envRequests("TRUE"));
    try testing.expect(!envRequests(null));
}

test "checkEnv: LABELLE_EDITOR_PREVIEW=1 fails a wasm generation and is ignored elsewhere" {
    try testing.expectError(error.StudioRemoved, checkEnv(true, "1"));
    try testing.expectError(error.StudioRemoved, checkEnv(true, "true"));
    try checkEnv(true, "0");
    try checkEnv(true, null);
    try checkEnv(false, "1");
}

test "check: a project that still sets .editor_preview fails with StudioRemoved" {
    try testing.expectError(error.StudioRemoved, check(testing.allocator,
        \\.{ .name = "game", .editor_preview = true }
    ));
    try testing.expectError(error.StudioRemoved, check(testing.allocator,
        \\.{ .name = "game", .editor_preview = false }
    ));
    try check(testing.allocator, ".{ .name = \"game\" }");
    // Malformed ZON is the typed parse's call.
    try check(testing.allocator, ".{ .name = ");
}

test "env_message: names the variable and the removal" {
    try testing.expect(std.mem.startsWith(u8, env_message, "labelle-assembler: LABELLE_EDITOR_PREVIEW is set"));
    try testing.expect(std.mem.endsWith(u8, env_message, hint));
}

test "hint: names labelle-studio, the removal and the ticket" {
    try testing.expect(std.mem.indexOf(u8, hint, "labelle-studio") != null);
    try testing.expect(std.mem.indexOf(u8, hint, "was removed") != null);
    try testing.expect(std.mem.indexOf(u8, hint, "labelle-assembler#916") != null);
}
