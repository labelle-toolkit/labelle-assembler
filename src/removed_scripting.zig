//! Script-language support this assembler used to offer and no longer does
//! (the `removed_backends.zig` pattern).
//!
//! labelle-scripting (the Lua / Ruby / TypeScript / Rust / Crystal / Go / C#
//! language plugin) was removed from labelle (labelle-assembler#915, Epic
//! #913). A project that still attaches it would otherwise generate without
//! any of the scripting codegen and silently drop every script it ships, or
//! fail later on a param the plugin no longer gets. This pre-pass names the
//! plugin entry, says the support was removed, and says what to do instead.
//!
//! Detected by the plugin entry itself: its `.name` or the last segment of
//! its `.repo` is `labelle-scripting` (the GitHub pin and a `local:` sibling
//! checkout both end that way). A schema-less plugin that still sets
//! `.params.language` gets the same hint from `plugin_params`.

const std = @import("std");
const config = @import("config.zig");

/// The removed plugin's package name.
pub const plugin_package = "labelle-scripting";

pub const Error = error{ScriptingRemoved};

/// True when a `.plugins` entry with this `name` / `repo` attaches
/// labelle-scripting. The repo goes through `config.normalizeRemote`
/// first, so scheme, `git+`, `.git`, `?ref=` / `#sha` and trailing-slash
/// spellings of the same repository all match.
pub fn isScriptingPlugin(name: []const u8, repo: []const u8) bool {
    if (std.mem.eql(u8, name, plugin_package)) return true;
    const trimmed = std.mem.trimEnd(u8, config.normalizeRemote(repo), "/\\");
    const sep = std.mem.lastIndexOfAny(u8, trimmed, "/\\:");
    const last = if (sep) |i| trimmed[i + 1 ..] else trimmed;
    return std.mem.eql(u8, last, plugin_package);
}

/// The `.name` of the first `.plugins` entry that attaches
/// labelle-scripting, if any. The returned slice points into `source`. A
/// source that does not parse returns null: the strict typed parse owns
/// that diagnostic.
pub fn findScriptingPlugin(gpa: std.mem.Allocator, source: [:0]const u8) !?[]const u8 {
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    if (ast.errors.len != 0) return null;
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{});
    defer zoir.deinit(gpa);
    if (zoir.hasCompileErrors()) return null;

    const root = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |fields| fields,
        else => return null,
    };
    const plugins = for (root.names, 0..) |name, i| {
        if (std.mem.eql(u8, name.get(&zoir), "plugins")) break root.vals.at(@intCast(i));
    } else return null;
    const entries = switch (plugins.get(&zoir)) {
        .array_literal => |list| list,
        else => return null, // empty / a type error: the typed parse's call
    };
    for (0..entries.len) |i| {
        const entry = switch (entries.at(@intCast(i)).get(&zoir)) {
            .struct_literal => |fields| fields,
            else => continue,
        };
        var name: []const u8 = "";
        var repo: []const u8 = "";
        for (entry.names, 0..) |field, j| {
            const value = switch (entry.vals.at(@intCast(j)).get(&zoir)) {
                .string_literal => |s| s,
                else => continue,
            };
            const key = field.get(&zoir);
            if (std.mem.eql(u8, key, "name")) name = value;
            if (std.mem.eql(u8, key, "repo")) repo = value;
        }
        if (isScriptingPlugin(name, repo)) {
            // Point into `source`, not the Zoir string table, which dies on
            // return. Fall back to the package name when the entry has no
            // usable `.name` of its own.
            if (name.len != 0) {
                if (std.mem.indexOf(u8, source, name)) |at| return source[at .. at + name.len];
            }
            return plugin_package;
        }
    }
    return null;
}

/// Write the user-facing hint for a project that still attaches the removed
/// scripting plugin as `.plugins` entry `entry_name`.
pub fn writeHint(w: *std.Io.Writer, entry_name: []const u8) std.Io.Writer.Error!void {
    try w.print(
        "plugin '{s}': script-language support (labelle-scripting) was removed from labelle " ++
            "(labelle-assembler#915); remove the entry from `.plugins` and write the game's scripts in Zig",
        .{entry_name},
    );
}

/// Fail with `error.ScriptingRemoved` (logging the hint) when the source
/// still attaches labelle-scripting.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    const entry_name = (try findScriptingPlugin(gpa, source)) orelse return;
    const hint = try hintAlloc(gpa, entry_name);
    defer gpa.free(hint);
    // `warn`, not `err`: like the typed parse's diagnostic, this is the
    // DETAIL of a failure the command layer reports as an error.
    std.log.warn("project.labelle: {s}", .{hint});
    return error.ScriptingRemoved;
}

/// The full hint, allocated: no fixed buffer, so a longer hint is never cut
/// off (labelle-assembler#976, as #950 did for removed_backends). Caller owns the result.
fn hintAlloc(gpa: std.mem.Allocator, arg: []const u8) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    writeHint(&aw.writer, arg) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

const testing = std.testing;

test "isScriptingPlugin: the GitHub pin, a local sibling and the package name match; others do not" {
    try testing.expect(isScriptingPlugin("scripting", "github.com/labelle-toolkit/labelle-scripting"));
    try testing.expect(isScriptingPlugin("scripting", "local:../../../labelle-scripting"));
    try testing.expect(isScriptingPlugin("scripting", "local:../labelle-scripting/"));
    try testing.expect(isScriptingPlugin("labelle-scripting", ""));
    // URL spellings of the same repository (normalizeRemote).
    try testing.expect(isScriptingPlugin("scripting", "https://github.com/labelle-toolkit/labelle-scripting.git"));
    try testing.expect(isScriptingPlugin("scripting", "git+https://github.com/labelle-toolkit/labelle-scripting?ref=v0.2.1"));
    try testing.expect(isScriptingPlugin("scripting", "git+https://github.com/labelle-toolkit/labelle-scripting.git#0123abcd"));
    try testing.expect(isScriptingPlugin("scripting", "https://github.com/labelle-toolkit/labelle-scripting/"));
    try testing.expect(!isScriptingPlugin("scripting", "local:plugins/scripting"));
    try testing.expect(!isScriptingPlugin("box2d", "github.com/labelle-toolkit/labelle-box2d"));
    try testing.expect(!isScriptingPlugin("x", "github.com/acme/labelle-scripting-extras"));
}

test "findScriptingPlugin: names the entry that attaches labelle-scripting" {
    const src =
        \\.{
        \\    .name = "game",
        \\    .plugins = .{
        \\        .{ .name = "box2d", .repo = "github.com/labelle-toolkit/labelle-box2d", .version = "0.1.0" },
        \\        .{ .name = "scripting", .repo = "github.com/labelle-toolkit/labelle-scripting", .version = "0.2.1", .params = .{ .language = "lua" } },
        \\    },
        \\}
    ;
    try testing.expectEqualStrings("scripting", (try findScriptingPlugin(testing.allocator, src)).?);
}

test "findScriptingPlugin: a project without it, without plugins, or that does not parse is null" {
    try testing.expect((try findScriptingPlugin(testing.allocator,
        \\.{ .name = "game", .plugins = .{ .{ .name = "box2d", .repo = "github.com/labelle-toolkit/labelle-box2d" } } }
    )) == null);
    try testing.expect((try findScriptingPlugin(testing.allocator, ".{ .name = \"game\" }")) == null);
    try testing.expect((try findScriptingPlugin(testing.allocator, ".{ .name = \"game\", .plugins = .{} }")) == null);
    try testing.expect((try findScriptingPlugin(testing.allocator, ".{ .name = ")) == null);
}

test "check: a project that still attaches labelle-scripting fails with ScriptingRemoved" {
    try testing.expectError(error.ScriptingRemoved, check(testing.allocator,
        \\.{ .name = "game", .plugins = .{ .{ .name = "scripting", .repo = "local:../labelle-scripting" } } }
    ));
    try testing.expectError(error.ScriptingRemoved, check(testing.allocator,
        \\.{ .name = "game", .plugins = .{ .{ .name = "scripting", .repo = "https://github.com/labelle-toolkit/labelle-scripting.git" } } }
    ));
    try testing.expectError(error.ScriptingRemoved, check(testing.allocator,
        \\.{ .name = "game", .plugins = .{ .{ .name = "scripting", .repo = "git+https://github.com/labelle-toolkit/labelle-scripting?ref=v0.2.1" } } }
    ));
    try check(testing.allocator, ".{ .name = \"game\" }");
}

test "writeHint: names the entry, the removal and the replacement" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHint(&w, "scripting");
    const msg = w.buffered();
    try testing.expect(std.mem.indexOf(u8, msg, "plugin 'scripting'") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "labelle-scripting") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "was removed") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "labelle-assembler#915") != null);
}

test "removed scripting: a hint longer than the old 512-byte buffer is not cut off (#976)" {
    const long_name = &@as([600]u8, @splat('s'));
    const hint = try hintAlloc(testing.allocator, long_name);
    defer testing.allocator.free(hint);
    try testing.expect(hint.len > 700);
    try testing.expect(std.mem.endsWith(u8, hint, "write the game's scripts in Zig"));
}
