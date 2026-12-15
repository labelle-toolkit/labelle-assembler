//! `std.fs.path.relativeAlloc` resolved against the REAL cwd (#895, #904).
//!
//! Zig 0.17.1's `relative` treats an empty `cwd` as "no cwd": a "." path stays
//! the literal component ".". `--project-root .` hands the assembler exactly
//! that — `game_dir` "." and derived paths like "./.labelle/…" — and
//! `relative(".", "./x")` then emits a bogus `../` and overruns its buffer
//! (index out of bounds). A relative path against an absolute one (a cached
//! package, a `realPath`'d target) gives a wrong path without panicking.
//! Resolving both against the absolute cwd fixes both.

const std = @import("std");

/// The relative path from `from` to `to`, both resolved against `cwd`, which
/// must be ABSOLUTE. Pure (no filesystem access) — the hermetic form the
/// tests drive. Host separators are kept; callers normalize. Caller owns the
/// result.
pub fn relativeAgainst(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    from: []const u8,
    to: []const u8,
) ![]u8 {
    std.debug.assert(std.fs.path.isAbsolute(cwd));
    return std.fs.path.relativeAlloc(allocator, cwd, null, from, to);
}

/// `relativeAgainst` with the process's real cwd. When both inputs are
/// already absolute the cwd plays no part, so it is not looked up. Caller
/// owns the result.
pub fn relativeFromCwd(
    allocator: std.mem.Allocator,
    io: std.Io,
    from: []const u8,
    to: []const u8,
) ![]u8 {
    if (std.fs.path.isAbsolute(from) and std.fs.path.isAbsolute(to)) {
        return std.fs.path.relativeAlloc(allocator, "", null, from, to);
    }
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd);
    return relativeAgainst(allocator, cwd, from, to);
}

const testing = std.testing;

test "relativeAgainst: `--project-root .` shapes (#904)" {
    // POSIX literals.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const cases = [_]struct { from: []const u8, to: []const u8, want: []const u8 }{
        // The #895 panic shape: from "." to a "./"-prefixed path.
        .{ .from = ".", .to = "./packs/foo/scripts", .want = "packs/foo/scripts" },
        .{ .from = ".", .to = "./.labelle/deps/x", .want = ".labelle/deps/x" },
        // Both "./"-relative.
        .{ .from = "./.labelle/raylib_desktop", .to = "./scripts", .want = "../../scripts" },
        // Absolute from, relative to (and the other way round).
        .{ .from = "/work/repo/.labelle/t", .to = "gui", .want = "../../gui" },
        .{ .from = "game", .to = "/work/plugin/src", .want = "../../plugin/src" },
        // Both absolute: unchanged.
        .{ .from = "/a/b", .to = "/a/c", .want = "../c" },
    };
    for (cases) |c| {
        const rel = try relativeAgainst(testing.allocator, "/work/repo", c.from, c.to);
        defer testing.allocator.free(rel);
        try testing.expectEqualStrings(c.want, rel);
    }
}

test "relativeFromCwd: \".\" against a \"./\" path does not panic (#904)" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = @import("config.zig").globalIo();
    const rel = try relativeFromCwd(testing.allocator, io, ".", "./.labelle/deps/x");
    defer testing.allocator.free(rel);
    try testing.expectEqualStrings(".labelle/deps/x", rel);
}
