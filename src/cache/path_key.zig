//! The ONE builder for `packages/plugins/<repo>/<version>` cache paths (#782).
//!
//! A plugin / external backend / GUI `.package` lands in a cache slot named
//! after the user-written `repo` and `version` strings, verbatim. Those
//! strings are unconstrained: `git+https://github.com/x/y` is a spelling the
//! fetcher accepts, and it carries a `:`. On Windows a `:` (or any of
//! `< > " | ? *`, or a control byte) makes the path an invalid object name,
//! and Zig 0.16's std answers `OBJECT_NAME_INVALID` from `Dir.access` & co.
//! with `statusBug` — a PANIC in Debug, `error.Unexpected` in release —
//! instead of an error the caller can handle.
//!
//! So a path is never built from a string the host cannot name: every
//! builder here checks each user-written segment against the host's
//! file-name rules FIRST and returns `error.UnusableCachePath` without
//! touching the filesystem. The layout is unchanged — a string that is
//! valid today maps to the same path it always did (labelle-cli mirrors it
//! in `asm_cache.zig`) — so the check can only turn a crash into an error,
//! never move a working cache.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../config.zig");

pub const Error = error{UnusableCachePath};

/// Characters Win32 forbids in a file or directory name. Path separators are
/// not listed: a `/` in a repo is the intended nesting (`github.com/o/r`).
const windows_forbidden = "<>:\"|?*";

/// The first byte of `segment` that `os` cannot put in a path, or null when
/// the whole segment is nameable. Only the bytes are judged — emptiness,
/// `..` and nesting are the callers' existing concerns, left unchanged.
pub fn firstBadByte(segment: []const u8, os: std.Target.Os.Tag) ?u8 {
    for (segment) |c| {
        if (c == 0) return c;
        if (os == .windows and (c < 0x20 or std.mem.indexOfScalar(u8, windows_forbidden, c) != null)) return c;
    }
    return null;
}

/// Device names Win32 reserves in every directory, matched case-insensitively
/// against a component's stem (the part before its first `.`, trailing
/// spaces dropped): `nul.txt` and `Con .tar.gz` are the devices too.
/// `COM`/`LPT` plus one digit 1-9 (or a superscript ¹²³) are checked in
/// code; `COM0`/`LPT0` are ordinary names (Microsoft's "Naming Files,
/// Paths, and Namespaces" lists only 1-9).
const windows_reserved = [_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" };

fn isWindowsReservedStem(stem: []const u8) bool {
    for (windows_reserved) |r| {
        if (std.ascii.eqlIgnoreCase(stem, r)) return true;
    }
    if (stem.len < 4) return false;
    if (!std.ascii.eqlIgnoreCase(stem[0..3], "COM") and !std.ascii.eqlIgnoreCase(stem[0..3], "LPT")) return false;
    const n = stem[3..];
    if (n.len == 1 and n[0] >= '1' and n[0] <= '9') return true;
    return std.mem.eql(u8, n, "¹") or std.mem.eql(u8, n, "²") or std.mem.eql(u8, n, "³");
}

/// The first `/`- or `\`-separated component of `segment` that `os` cannot
/// use as a file name although every byte is allowed, or null. Windows
/// only (#843): a reserved device name (`CON`, `NUL.txt`, `COM1`, …) names
/// the device instead of a directory, and a trailing `.` or space is
/// stripped, so `x.` and `x ` both land in `x`. Neither panics (`Dir.access`
/// answers `FileNotFound`), but neither is a cache slot of its own. Empty,
/// `.` and `..` components are the callers' concern, as in `firstBadByte`.
pub fn firstBadComponent(segment: []const u8, os: std.Target.Os.Tag) ?[]const u8 {
    if (os != .windows) return null;
    var parts = std.mem.tokenizeAny(u8, segment, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) continue;
        const last = part[part.len - 1];
        if (last == '.' or last == ' ') return part;
        const stem = part[0 .. std.mem.indexOfScalar(u8, part, '.') orelse part.len];
        if (isWindowsReservedStem(std.mem.trimEnd(u8, stem, " "))) return part;
    }
    return null;
}

/// True when `os` can name `segment`: no bad byte and no bad component.
pub fn usable(segment: []const u8, os: std.Target.Os.Tag) bool {
    return firstBadByte(segment, os) == null and firstBadComponent(segment, os) == null;
}

/// What is wrong with `segment` on `os`, phrased to follow "it ", or null
/// when it is usable. Allocated in `allocator`.
fn defect(allocator: std.mem.Allocator, segment: []const u8, os: std.Target.Os.Tag) !?[]const u8 {
    if (firstBadByte(segment, os)) |bad| {
        if (bad < 0x20 or bad == 0x7f) return try allocator.print("contains control byte 0x{x:0>2}", .{bad});
        return try allocator.print("contains '{c}', which {s} does not allow in a file name", .{ bad, @tagName(os) });
    }
    if (firstBadComponent(segment, os)) |part| {
        const last = part[part.len - 1];
        if (last == '.' or last == ' ')
            return try allocator.print("has the component '{s}', which ends in {s} that {s} strips from a file name", .{ part, if (last == '.') "a '.'" else "a space", @tagName(os) });
        return try allocator.print("has the component '{s}', a device name {s} reserves", .{ part, @tagName(os) });
    }
    return null;
}

/// `<packages_dir>/plugins/<repo>/<version>`, or `error.UnusableCachePath`
/// when `repo` or `version` cannot be named on `os`. Silent: callers that
/// face the user report through `report`.
pub fn pluginCachePathFor(
    allocator: std.mem.Allocator,
    os: std.Target.Os.Tag,
    packages_dir: []const u8,
    repo: []const u8,
    version: []const u8,
) (Error || std.mem.Allocator.Error)![]const u8 {
    if (!usable(repo, os) or !usable(version, os)) return error.UnusableCachePath;
    return std.fs.path.join(allocator, &.{ packages_dir, "plugins", repo, version });
}

/// `pluginCachePathFor` on the host OS.
pub fn pluginCachePath(
    allocator: std.mem.Allocator,
    packages_dir: []const u8,
    repo: []const u8,
    version: []const u8,
) (Error || std.mem.Allocator.Error)![]const u8 {
    return pluginCachePathFor(allocator, builtin.target.os.tag, packages_dir, repo, version);
}

/// One line naming what is wrong with `repo`/`version` on `os` and how to
/// fix it, or null when both are usable. Allocated in `allocator`.
pub fn problem(allocator: std.mem.Allocator, os: std.Target.Os.Tag, repo: []const u8, version: []const u8) !?[]const u8 {
    const which: []const u8, const value: []const u8, const what: []const u8 = if (try defect(allocator, repo, os)) |w|
        .{ "repo", repo, w }
    else if (try defect(allocator, version, os)) |w|
        .{ "version", version, w }
    else
        return null;
    defer allocator.free(what);

    // For the repo, the fetcher's own identity (`config.normalizeRemote`)
    // names the same remote without the scheme/query — suggest it when it
    // is itself usable, so the fix is one copy-paste.
    const canonical = if (std.mem.eql(u8, which, "repo")) config.normalizeRemote(repo) else "";
    if (canonical.len > 0 and usable(canonical, os) and !std.mem.eql(u8, canonical, repo)) {
        return try allocator.print("package {s} '{s}' cannot be used as a cache path: it {s}. Spell it '{s}' — the same remote", .{ which, value, what, canonical });
    }
    return try allocator.print("package {s} '{s}' cannot be used as a cache path: it {s}", .{ which, value, what });
}

/// Print `problem` for the host (stderr), for the user-facing resolvers. A
/// no-op when the pair is usable. This line is the only explanation the user
/// gets (the resolvers just return `error.UnusableCachePath`), so it must
/// not be dropped: the message is built in a page-backed arena, which a long
/// repo/version (plus the `normalizeRemote` suggestion) cannot outgrow the
/// way it outgrew the old 1 KiB fixed buffer (#797), and `writeReport` falls
/// back to a plain line if allocation fails anyway.
pub fn report(repo: []const u8, version: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    // Same locking `std.debug.print` does, so the line is not interleaved.
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [64]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    writeReport(&stderr.file_writer.interface, arena.allocator(), builtin.target.os.tag, repo, version) catch {};
}

/// `report`'s line for `os`, written to `w`: `problem` built in `allocator`,
/// or — when that allocation fails — a plain line that still names both
/// values, so the user is never left with a bare `UnusableCachePath`. Writes
/// nothing when the pair is usable.
pub fn writeReport(
    w: *std.Io.Writer,
    allocator: std.mem.Allocator,
    os: std.Target.Os.Tag,
    repo: []const u8,
    version: []const u8,
) std.Io.Writer.Error!void {
    const msg = problem(allocator, os, repo, version) catch {
        try w.print("labelle: package repo '{s}' / version '{s}' cannot be used as a cache path on this OS\n", .{ repo, version });
        return w.flush();
    } orelse return;
    try w.print("labelle: {s}\n", .{msg});
    try w.flush();
}

// ── tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

test "path_key: firstBadByte — table over Windows and POSIX rules (#782)" {
    const Case = struct { s: []const u8, windows: ?u8, linux: ?u8 };
    const cases = [_]Case{
        .{ .s = "github.com/labelle-toolkit/labelle-sokol", .windows = null, .linux = null },
        .{ .s = "1.2.3", .windows = null, .linux = null },
        .{ .s = "1.2.3-rc.1+build.5", .windows = null, .linux = null },
        .{ .s = "feature/foo", .windows = null, .linux = null },
        .{ .s = "git+https://github.com/labelle-toolkit/labelle-sokol", .windows = ':', .linux = null },
        .{ .s = "github.com/x/y?ref=main", .windows = '?', .linux = null },
        .{ .s = "a\"b", .windows = '"', .linux = null },
        .{ .s = "a|b", .windows = '|', .linux = null },
        .{ .s = "a*b", .windows = '*', .linux = null },
        .{ .s = "a<b>", .windows = '<', .linux = null },
        .{ .s = "tab\there", .windows = '\t', .linux = null },
        .{ .s = "nul\x00here", .windows = 0, .linux = 0 },
        .{ .s = "", .windows = null, .linux = null },
    };
    for (cases) |c| {
        try testing.expectEqual(c.windows, firstBadByte(c.s, .windows));
        try testing.expectEqual(c.linux, firstBadByte(c.s, .linux));
        try testing.expectEqual(c.linux, firstBadByte(c.s, .macos));
    }
}

test "path_key: pluginCachePathFor refuses before joining, keeps the layout otherwise (#782)" {
    const a = testing.allocator;
    const repo = "git+https://github.com/labelle-toolkit/labelle-sokol";

    // Windows: refused — no path is ever produced for the filesystem to choke on.
    try testing.expectError(error.UnusableCachePath, pluginCachePathFor(a, .windows, "P", repo, "1.0.0"));
    try testing.expectError(error.UnusableCachePath, pluginCachePathFor(a, .windows, "P", "github.com/x/y", "a:b"));
    try testing.expectError(error.UnusableCachePath, pluginCachePathFor(a, .linux, "P", "github.com/x/y", "a\x00b"));

    // POSIX names it fine: the layout is exactly the verbatim join it always was.
    const p = try pluginCachePathFor(a, .linux, "P", repo, "1.0.0");
    defer a.free(p);
    const want = try std.fs.path.join(a, &.{ "P", "plugins", repo, "1.0.0" });
    defer a.free(want);
    try testing.expectEqualStrings(want, p);

    // A canonical repo is unchanged on every OS.
    inline for (.{ std.Target.Os.Tag.windows, .linux, .macos }) |os| {
        const q = try pluginCachePathFor(a, os, "P", "github.com/x/y", "1.2.3-rc.1");
        defer a.free(q);
        const w = try std.fs.path.join(a, &.{ "P", "plugins", "github.com/x/y", "1.2.3-rc.1" });
        defer a.free(w);
        try testing.expectEqualStrings(w, q);
    }
}

test "path_key: problem names the field and byte, and suggests the canonical spelling (#782)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = (try problem(a, .windows, "git+https://github.com/labelle-toolkit/labelle-sokol?ref=main", "1.0.0")).?;
    try testing.expect(std.mem.indexOf(u8, m, "package repo 'git+https://github.com/labelle-toolkit/labelle-sokol?ref=main'") != null);
    try testing.expect(std.mem.indexOf(u8, m, "contains ':', which windows does not allow") != null);
    try testing.expect(std.mem.indexOf(u8, m, "Spell it 'github.com/labelle-toolkit/labelle-sokol'") != null);

    // A version problem names the version, with no repo suggestion.
    const v = (try problem(a, .windows, "github.com/x/y", "a|b")).?;
    try testing.expect(std.mem.indexOf(u8, v, "package version 'a|b'") != null);
    try testing.expect(std.mem.indexOf(u8, v, "Spell it") == null);

    // No suggestion when the canonical form is itself unusable (a port).
    const port = (try problem(a, .windows, "https://host:8080/x/y", "1.0.0")).?;
    try testing.expect(std.mem.indexOf(u8, port, "Spell it") == null);

    try testing.expect(std.mem.indexOf(u8, (try problem(a, .linux, "x\x00y", "1.0.0")).?, "control byte 0x00") != null);
    try testing.expect((try problem(a, .linux, "git+https://github.com/x/y", "1.0.0")) == null);
    try testing.expect((try problem(a, .windows, "github.com/x/y", "1.0.0")) == null);
}

test "path_key: firstBadComponent — reserved device names and trailing '.'/space on Windows only (#843)" {
    const Case = struct { s: []const u8, bad: ?[]const u8 };
    const cases = [_]Case{
        .{ .s = "github.com/labelle-toolkit/labelle-example", .bad = null },
        .{ .s = "1.2.3-rc.1+build.5", .bad = null },
        .{ .s = "github.com/acme/CON/x", .bad = "CON" },
        .{ .s = "github.com/acme/con", .bad = "con" },
        .{ .s = "NUL.txt", .bad = "NUL.txt" },
        .{ .s = "x/Con .tar.gz", .bad = "Con .tar.gz" },
        .{ .s = "prn", .bad = "prn" },
        .{ .s = "AUX.", .bad = "AUX." },
        .{ .s = "COM1", .bad = "COM1" },
        .{ .s = "lpt9.log", .bad = "lpt9.log" },
        .{ .s = "COM¹", .bad = "COM¹" },
        .{ .s = "conin$", .bad = "conin$" },
        .{ .s = "github.com/acme/x./y", .bad = "x." },
        .{ .s = "github.com/acme/x /y", .bad = "x " },
        .{ .s = "1.0.", .bad = "1.0." },
        .{ .s = "a\\NUL", .bad = "NUL" },
        // Lookalikes Win32 accepts.
        .{ .s = "CONSOLE", .bad = null },
        .{ .s = "github.com/acme/console.log", .bad = null },
        .{ .s = "COM10", .bad = null },
        .{ .s = "COM0", .bad = null },
        .{ .s = "lpt0", .bad = null },
        .{ .s = "github.com/acme/LPT0.txt", .bad = null },
        .{ .s = "com0.tar.gz/x", .bad = null },
        .{ .s = "COM", .bad = null },
        .{ .s = "LPTX", .bad = null },
        .{ .s = "acme/nullable", .bad = null },
        .{ .s = ".hidden/x", .bad = null },
        // Traversal and emptiness stay the callers' concern.
        .{ .s = "plugins/../x", .bad = null },
        .{ .s = "./x", .bad = null },
        .{ .s = "a//b", .bad = null },
        .{ .s = "", .bad = null },
    };
    for (cases) |c| {
        const got = firstBadComponent(c.s, .windows);
        if (c.bad) |want| {
            try testing.expectEqualStrings(want, got orelse return error.TestExpectedBadComponent);
            try testing.expect(!usable(c.s, .windows));
        } else {
            try testing.expectEqual(@as(?[]const u8, null), got);
        }
        try testing.expectEqual(@as(?[]const u8, null), firstBadComponent(c.s, .linux));
        try testing.expectEqual(@as(?[]const u8, null), firstBadComponent(c.s, .macos));
    }
}

test "path_key: a device name or trailing '.'/space is refused and named on Windows, kept verbatim on POSIX (#843)" {
    const a = testing.allocator;
    try testing.expectError(error.UnusableCachePath, pluginCachePathFor(a, .windows, "P", "github.com/acme/CON", "1.0.0"));
    try testing.expectError(error.UnusableCachePath, pluginCachePathFor(a, .windows, "P", "github.com/acme/x", "1.0."));
    try testing.expectError(error.UnusableCachePath, pluginCachePathFor(a, .windows, "P", "github.com/acme/x ", "1.0.0"));
    const p = try pluginCachePathFor(a, .linux, "P", "github.com/acme/CON", "1.0.");
    defer a.free(p);
    const want = try std.fs.path.join(a, &.{ "P", "plugins", "github.com/acme/CON", "1.0." });
    defer a.free(want);
    try testing.expectEqualStrings(want, p);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const dev = (try problem(ar, .windows, "github.com/acme/nul.txt", "1.0.0")).?;
    try testing.expectEqualStrings("package repo 'github.com/acme/nul.txt' cannot be used as a cache path: it has the component 'nul.txt', a device name windows reserves", dev);
    const dot = (try problem(ar, .windows, "github.com/acme/x", "1.0.")).?;
    try testing.expectEqualStrings("package version '1.0.' cannot be used as a cache path: it has the component '1.0.', which ends in a '.' that windows strips from a file name", dot);
    const space = (try problem(ar, .windows, "github.com/acme/x /y", "1.0.0")).?;
    try testing.expect(std.mem.indexOf(u8, space, "'x ', which ends in a space") != null);
    // The canonical spelling keeps the device name, so it is not suggested.
    const no_hint = (try problem(ar, .windows, "git+https://github.com/acme/CON", "1.0.0")).?;
    try testing.expect(std.mem.indexOf(u8, no_hint, "contains ':'") != null);
    try testing.expect(std.mem.indexOf(u8, no_hint, "Spell it") == null);
    try testing.expect((try problem(ar, .linux, "github.com/acme/CON", "1.0.")) == null);
}

test "path_key: writeReport keeps a long diagnostic whole, and falls back on OOM (#797)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A repo far past the old 1 KiB buffer, with the canonical suggestion
    // quoted too: the whole line comes out, suggestion included.
    const tail: [1500]u8 = @splat('x');
    const repo = "git+https://github.com/labelle-toolkit/" ++ tail;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeReport(&out.writer, a, .windows, repo, "1.0.0");
    const line = out.written();
    try testing.expect(line.len > 3000);
    try testing.expect(std.mem.startsWith(u8, line, "labelle: package repo '" ++ repo ++ "'"));
    try testing.expect(std.mem.endsWith(u8, line, "Spell it 'github.com/labelle-toolkit/" ++ tail ++ "' — the same remote\n"));

    // Allocation failure still prints a line naming both values.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var fb: std.Io.Writer.Allocating = .init(testing.allocator);
    defer fb.deinit();
    try writeReport(&fb.writer, failing.allocator(), .windows, "a:b", "1.0.0");
    try testing.expectEqualStrings("labelle: package repo 'a:b' / version '1.0.0' cannot be used as a cache path on this OS\n", fb.written());

    // A usable pair writes nothing.
    var none: std.Io.Writer.Allocating = .init(testing.allocator);
    defer none.deinit();
    try writeReport(&none.writer, a, .windows, "github.com/x/y", "1.0.0");
    try testing.expectEqual(@as(usize, 0), none.written().len);
}
