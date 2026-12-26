//! Node flows (`scripts/flows/**/*.flow.jsonc`), which this assembler used to
//! compile to Zig and no longer does (labelle-assembler#1065, Epic #1066; the
//! `removed_gamepad.zig` pattern).
//!
//! Without this check a project that still has them would build and silently
//! lose the behaviour. `generate` refuses it and lists the files.

const std = @import("std");
const config = @import("config.zig");
const scanner = @import("scanner.zig");

pub const extension = ".flow.jsonc";

/// Where flows lived, under the game dir.
const flows_dir = "scripts/flows";

/// The project's flow files, relative to the game dir with `/` separators,
/// sorted. A repository checked out inside is not the project's. Owned by
/// `arena`.
pub fn find(arena: std.mem.Allocator, game_dir: []const u8) ![]const []const u8 {
    const io = config.globalIo();
    const root = try std.fs.path.join(arena, &.{ game_dir, "scripts", "flows" });
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var found: std.ArrayList([]u8) = .empty;
    try scanner.collectFilesRecursive(arena, dir, "", extension, &found);
    var out: std.ArrayList([]const u8) = .empty;
    for (found.items) |rel| {
        std.mem.replaceScalar(u8, rel, '\\', '/');
        try out.append(arena, try arena.print("{s}/{s}", .{ flows_dir, rel }));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return out.items;
}

/// Fail with `error.NodeFlowsRemoved`, saying what to do, when the project
/// has a flow file.
pub fn check(allocator: std.mem.Allocator, game_dir: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = try find(arena, game_dir);
    if (files.len == 0) return;
    const list = try std.mem.join(arena, "\n  ", files);
    std.log.warn(
        \\labelle-assembler: this project has node flows, which were removed (labelle-assembler#1065):
        \\  {s}
        \\Move what each one does to Zig, then delete it: a handler for an event goes in hooks/ (a method named after the event, such as `box2d__collision_begin`), per-frame code in scripts/. `game.scheduler.after` replaces the Delay node.
        \\Delete the .zig files generated beside them too. To keep the flows, pin `.assembler_version = "0.156.1"`.
    , .{list});
    return error.NodeFlowsRemoved;
}

test "find: flow files at any depth, sorted; nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // No scripts/ at all.
    try std.testing.expectEqual(@as(usize, 0), (try find(a, root)).len);
    try check(std.testing.allocator, root);

    // `flows` is also a valid state name, so its scripts are fine.
    try tmp.dir.createDirPath(io, "scripts/flows/ui");
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/flows/plain.zig", .data = "" });
    // A worktree of an older branch parked there does not count.
    try tmp.dir.createDirPath(io, "scripts/flows/wt");
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/flows/wt/.git", .data = "gitdir: /elsewhere" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/flows/wt/theirs.flow.jsonc", .data = "{}" });
    try check(std.testing.allocator, root);

    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/flows/ui/open.flow.jsonc", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/flows/hit.flow.jsonc", .data = "{}" });
    const files = try find(a, root);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("scripts/flows/hit.flow.jsonc", files[0]);
    try std.testing.expectEqualStrings("scripts/flows/ui/open.flow.jsonc", files[1]);
    try std.testing.expectError(error.NodeFlowsRemoved, check(std.testing.allocator, root));
}
