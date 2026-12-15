/// Cache environment + directory-layout helpers.
///
/// This module owns:
///   * env-var resolution (`LABELLE_HOME`, `HOME` / `USERPROFILE`, `TEMP`/`TMP`)
///   * the `~/.labelle/packages/` layout constants
///   * the public `getCacheRoot` / `getPackagesDir` entry points used by the
///     resolve and fetch layers
///
/// The `HOME`-missing log is silenced under `builtin.is_test` so the test
/// runner doesn't fail when callers exercise `error.NoHomeDirectory` paths
/// (see #179 and the flow_catalog leak-injection test).
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../config.zig");

/// The default cache root directory name inside the user's home.
pub const DEFAULT_CACHE_DIR = ".labelle";
pub const PACKAGES_SUBDIR = "packages";

/// Look up an env var via the process Environ. Populated from main's
/// `Init.Minimal.environ` in production; in test builds, `config.globalEnviron()`
/// transparently returns `std.testing.environ` (populated by the test runner).
pub fn envLookup(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    const env = config.globalEnviron();
    if (env.getAlloc(allocator, name)) |v| return v else |_| {}
    return null;
}

/// Test seam: the cache root, bypassing the environment entirely. `null`
/// (the production value) means "read `$LABELLE_HOME`, else the home dir".
///
/// Needed because `std.testing.environ` cannot carry a synthetic environment
/// on Windows. `Environ.Block` is `GlobalBlock` there — std's own comment
/// explains why: "the memory pointed at by the PEB changes when the
/// environment is modified, so a long-lived pointer cannot be used" — so it
/// can only say *use the real process environment*, never *use this one*.
/// (`WindowsBlock` exists, but for building a CHILD process's environment,
/// not for overriding our own.)
///
/// Tests therefore set `$LABELLE_HOME` through a `PosixBlock` and opened
/// with `if (os.tag == .windows) return error.SkipZigTest`, which is why the
/// Windows CI job — the repo's only Windows job — executed 40 of the 123
/// tests it nominally ran and skipped 83 (#699). A run of Windows-specific
/// cache defects (#704, #706, #708, #710) all shipped green underneath it.
///
/// An explicit override needs no environment and works on every platform.
/// Mirrors `local.setProbeStartForTesting`.
var cache_root_override: ?[]const u8 = null;

/// Point the cache root at `dir` instead of the environment. Tests only —
/// pass `null` to restore.
pub fn setCacheRootForTesting(dir: ?[]const u8) void {
    cache_root_override = dir;
}

/// Resolve the cache root directory.
/// Priority: LABELLE_HOME env var > ~/.labelle/
pub fn getCacheRoot(allocator: std.mem.Allocator) ![]const u8 {
    if (cache_root_override) |dir| return allocator.dupe(u8, dir);
    if (envLookup(allocator, "LABELLE_HOME")) |home| return home;

    // Fall back to platform-appropriate home directory
    const home_env = if (builtin.target.os.tag == .windows) "USERPROFILE" else "HOME";
    const home_dir = envLookup(allocator, home_env) orelse {
        // Production callers (`main.zig`) re-log this with subcommand
        // context via `@errorName(err)`; the test runner treats every
        // `std.log.err` as a test failure even when the caller catches
        // the error (see flow_catalog leak-injection test, which walks
        // every alloc index and expects no log output).
        if (!builtin.is_test) {
            std.log.err("labelle: could not determine home directory ({s})", .{home_env});
        }
        return error.NoHomeDirectory;
    };
    defer allocator.free(home_dir);

    return try std.fs.path.join(allocator, &.{ home_dir, DEFAULT_CACHE_DIR });
}

/// Resolve the packages directory: ~/.labelle/packages/
pub fn getPackagesDir(allocator: std.mem.Allocator) ![]const u8 {
    const cache_root = try getCacheRoot(allocator);
    defer allocator.free(cache_root);
    return try std.fs.path.join(allocator, &.{ cache_root, PACKAGES_SUBDIR });
}

/// Get a platform-aware temporary directory path.
/// Uses TEMP/TMP on Windows, /tmp on Unix.
pub fn getTempPath(allocator: std.mem.Allocator, prefix: []const u8, suffix: []const u8) ![]const u8 {
    const env = config.globalEnviron();
    const tmp_base = if (builtin.target.os.tag == .windows)
        env.getAlloc(allocator, "TEMP") catch
            env.getAlloc(allocator, "TMP") catch
            try allocator.dupe(u8, "C:\\Windows\\Temp")
    else
        try allocator.dupe(u8, "/tmp");
    defer allocator.free(tmp_base);

    return try allocator.print("{s}" ++ std.fs.path.sep_str ++ "{s}-{s}", .{ tmp_base, prefix, suffix });
}

/// Create a fresh, empty temp file unique to this call and return its path:
/// `<tmp>/<prefix>-<suffix>-<16 random hex>`. The file is created with
/// `exclusive`, so the name is reserved before anyone writes to it; a name
/// clash (vanishingly rare with 64 random bits) just draws a new suffix.
///
/// Use this, not `getTempPath`, for anything a parallel run could also be
/// writing: two `install`s of the same version used to share
/// `/tmp/labelle-archive-<version>` and delete each other's download (#894).
/// The caller owns the file and must delete it.
pub fn createUniqueTempFile(allocator: std.mem.Allocator, prefix: []const u8, suffix: []const u8) ![]const u8 {
    const base = try tempBase(allocator, prefix, suffix);
    defer allocator.free(base);
    return createUnique(allocator, base, .file);
}

/// Directory twin of `createUniqueTempFile`: create a fresh, empty directory
/// `<tmp>/<prefix>-<suffix>-<16 random hex>` unique to this call and return
/// its path. `createDir` fails on an existing path, so the name is reserved
/// exclusively. Two `install`s taking the remote assembler-packages fallback
/// used to share `/tmp/labelle-assembler-fetch-<version>` and wipe each
/// other's half-extracted tree (#901). The caller owns the directory and must
/// `deleteTree` it.
pub fn createUniqueTempDir(allocator: std.mem.Allocator, prefix: []const u8, suffix: []const u8) ![]const u8 {
    const base = try tempBase(allocator, prefix, suffix);
    defer allocator.free(base);
    return createUnique(allocator, base, .dir);
}

/// Create a fresh, empty directory `<path>.tmp-<16 random hex>` BESIDE
/// `path` (same parent, so same filesystem) and return its path. For
/// staging a tree that is then published onto `path` with one atomic
/// `rename` (#903). The parent must exist. The caller owns the directory
/// and must rename it away or `deleteTree` it.
pub fn createUniqueSiblingDir(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const base = try allocator.print("{s}.tmp", .{path});
    defer allocator.free(base);
    return createUnique(allocator, base, .dir);
}

/// `getTempPath` with the suffix made filename-safe. The suffix is often a
/// version, and a branch pin such as `feature/packages` is a legal one: a raw
/// `/` (or `\\` on Windows) would name a subdirectory of tmp that nothing
/// creates, so the exclusive create fails. Anything outside `[A-Za-z0-9._-]`
/// becomes `-`.
fn tempBase(allocator: std.mem.Allocator, prefix: []const u8, suffix: []const u8) ![]const u8 {
    const safe = try allocator.dupe(u8, suffix);
    defer allocator.free(safe);
    for (safe) |*c| {
        if (!(std.ascii.isAlphanumeric(c.*) or c.* == '.' or c.* == '_' or c.* == '-')) c.* = '-';
    }
    return getTempPath(allocator, prefix, safe);
}

/// Reserve `<base>-<16 random hex>` exclusively as a file or a directory.
fn createUnique(allocator: std.mem.Allocator, base: []const u8, kind: enum { file, dir }) ![]const u8 {
    const io = config.globalIo();
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        var rnd: [8]u8 = undefined;
        io.random(&rnd);
        const path = try allocator.print("{s}-{x}", .{ base, &rnd });
        const created = switch (kind) {
            .file => if (std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true })) |file| file.close(io) else |err| err,
            .dir => std.Io.Dir.cwd().createDir(io, path, .default_dir),
        };
        created catch |err| {
            allocator.free(path);
            if (err == error.PathAlreadyExists and attempts < 16) continue;
            return err;
        };
        return path;
    }
}

test "createUniqueTempFile: two calls get distinct, existing paths (#894)" {
    const allocator = std.testing.allocator;
    const io = config.globalIo();

    const a = try createUniqueTempFile(allocator, "labelle-archive", "v5-2-0");
    defer allocator.free(a);
    defer std.Io.Dir.cwd().deleteFile(io, a) catch {};
    const b = try createUniqueTempFile(allocator, "labelle-archive", "v5-2-0");
    defer allocator.free(b);
    defer std.Io.Dir.cwd().deleteFile(io, b) catch {};

    try std.testing.expect(!std.mem.eql(u8, a, b));
    const base = try getTempPath(allocator, "labelle-archive", "v5-2-0");
    defer allocator.free(base);
    try std.testing.expect(std.mem.startsWith(u8, a, base));
    try std.testing.expect(std.mem.startsWith(u8, b, base));

    // Both reserved on disk, so neither caller can be handed the other's name.
    (try std.Io.Dir.cwd().openFile(io, a, .{})).close(io);
    (try std.Io.Dir.cwd().openFile(io, b, .{})).close(io);
}

test "createUniqueTempFile: concurrent callers never share a path (#894)" {
    const allocator = std.testing.allocator;
    const io = config.globalIo();
    const n = 8;

    const Worker = struct {
        fn run(out: *?[]const u8) void {
            out.* = createUniqueTempFile(std.testing.allocator, "labelle-archive", "v5-2-0") catch null;
        }
    };

    var paths: [n]?[]const u8 = @splat(null);
    var threads: [n]std.Thread = undefined;
    for (&threads, &paths) |*t, *p| t.* = try std.Thread.spawn(.{}, Worker.run, .{p});
    for (threads) |t| t.join();
    defer for (paths) |p| if (p) |path| {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        allocator.free(path);
    };

    for (paths, 0..) |p, i| {
        const a = p orelse return error.TestUnexpectedResult;
        for (paths[i + 1 ..]) |q| {
            const b = q orelse return error.TestUnexpectedResult;
            try std.testing.expect(!std.mem.eql(u8, a, b));
        }
    }
}

test "createUniqueTempDir: concurrent callers get distinct, existing dirs (#901)" {
    const allocator = std.testing.allocator;
    const io = config.globalIo();
    const n = 8;

    const Worker = struct {
        fn run(out: *?[]const u8) void {
            out.* = createUniqueTempDir(std.testing.allocator, "labelle-assembler-fetch", "0.137.0") catch null;
        }
    };

    var paths: [n]?[]const u8 = @splat(null);
    // Registered first so it runs last: after every started worker is joined,
    // even when a later spawn fails part-way.
    defer for (paths) |p| if (p) |path| {
        std.Io.Dir.cwd().deleteTree(io, path) catch {};
        allocator.free(path);
    };
    {
        var threads: [n]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |t| t.join();
        while (started < n) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, Worker.run, .{&paths[started]});
        }
    }

    const base = try getTempPath(allocator, "labelle-assembler-fetch", "0.137.0");
    defer allocator.free(base);

    for (paths, 0..) |p, i| {
        const a = p orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.startsWith(u8, a, base));
        // Each one exists on disk as a directory, so it is reserved.
        var dir = try std.Io.Dir.cwd().openDir(io, a, .{});
        dir.close(io);
        for (paths[i + 1 ..]) |q| {
            const b = q orelse return error.TestUnexpectedResult;
            try std.testing.expect(!std.mem.eql(u8, a, b));
        }
    }
}

test "createUniqueTempDir: a slash in the suffix stays inside tmp (#901 review)" {
    const allocator = std.testing.allocator;
    const io = config.globalIo();
    const path = try createUniqueTempDir(allocator, "labelle-assembler-fetch", "feature/packages");
    defer allocator.free(path);
    defer std.Io.Dir.cwd().deleteTree(io, path) catch {};

    const base = try getTempPath(allocator, "labelle-assembler-fetch", "feature-packages");
    defer allocator.free(base);
    try std.testing.expect(std.mem.startsWith(u8, path, base));
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    dir.close(io);
}
