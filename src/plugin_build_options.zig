//! Assembler-provided plugin build options (labelle-assembler#776).
//!
//! A plugin's `plugin.labelle` may list, in `.build_options`, options that
//! only the assembler knows the value of and hands to the plugin's
//! `b.dependency("labelle_<name>", .{ ... })` in the generated build.zig.
//! The vocabulary is closed and validated at manifest load: an unknown name
//! fails loudly, so a typo never silently drops an option.
//!
//! Today the assembler supplies NO option. The only one it ever supplied,
//! `ios_sdk_path` (the iOS SDK root for a plugin that compiles C), went
//! with the `ios` target (labelle-assembler#951). It is listed in `retired`:
//! a manifest that still names it keeps loading, with a warning that the
//! option is ignored (`warnRetired`), so a released plugin does not break.

const std = @import("std");
const removed_targets = @import("removed_targets.zig");

/// Every option the assembler can supply to a plugin dependency.
pub const provided = [_][]const u8{};

/// Options the assembler used to supply and no longer does. A manifest that
/// lists one still loads; the option is ignored, with a warning.
pub const retired = [_][]const u8{"ios_sdk_path"};

/// `provided`, comma-separated, for diagnostics ("none" when empty).
pub const provided_list = blk: {
    if (provided.len == 0) break :blk "none";
    var out: []const u8 = "";
    for (provided, 0..) |p, i| out = out ++ (if (i == 0) "" else ", ") ++ p;
    break :blk out;
};

pub fn isProvided(name: []const u8) bool {
    for (provided) |p| if (std.mem.eql(u8, p, name)) return true;
    return false;
}

pub fn isRetired(name: []const u8) bool {
    for (retired) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}

/// Write the warning for a retired option a plugin manifest still lists.
pub fn writeRetiredWarning(w: *std.Io.Writer, plugin_name: []const u8, option: []const u8) std.Io.Writer.Error!void {
    try w.print("plugin '{s}' lists `.build_options` entry \"{s}\", which is ignored: ", .{ plugin_name, option });
    try removed_targets.writeReason(w, removed_targets.lookup("ios").?);
    try w.print(" Remove \"{s}\" from the plugin's `.build_options`.", .{option});
}

/// Log the warning for a retired option a plugin manifest still lists,
/// once per plugin and option per process (`generate` loads the same
/// `plugin.labelle` many times).
pub fn warnRetired(plugin_name: []const u8, option: []const u8) void {
    if (!removed_targets.firstTime(&.{ "build_option", plugin_name, option })) return;
    var buf: [384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    writeRetiredWarning(&w, plugin_name, option) catch {};
    std.log.warn("labelle: {s}", .{w.buffered()});
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const plugin_manifest = @import("plugin_manifest.zig");

test "plugin build options: ios_sdk_path is retired, not provided (#951)" {
    try testing.expect(!isProvided("ios_sdk_path"));
    try testing.expect(isRetired("ios_sdk_path"));
    try testing.expectEqualStrings("none", provided_list);

    var buf: [384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeRetiredWarning(&w, "box2d", "ios_sdk_path");
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "plugin 'box2d' lists `.build_options` entry \"ios_sdk_path\", which is ignored: the 'ios' target was removed from labelle"));
}

test "plugin.labelle: a retired .build_options entry still loads, with a warning (#951)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = testing.allocator;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugin.labelle", .data = ".{ .name = \"p\", .manifest_version = 1, .build_options = .{ \"ios_sdk_path\" } }" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(root);
    var m = (try plugin_manifest.loadFromDir(a, root, "p")) orelse return error.TestExpectedManifest;
    defer m.deinit();
    try testing.expectEqualStrings("p", m.name);
}

test "plugin.labelle: an unknown .build_options entry fails the manifest load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = testing.allocator;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugin.labelle", .data = ".{ .name = \"p\", .manifest_version = 1, .build_options = .{ \"ios_sdk_pth\" } }" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    defer a.free(root);
    try testing.expectError(error.PluginManifestUnknownBuildOption, plugin_manifest.loadFromDir(a, root, "p"));
}
