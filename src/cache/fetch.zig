/// Cache fetch layer: pull dependencies into the cache from remote sources.
///
/// Dependencies are fetched as **HTTPS source archives** (`/archive/<ref>.tar.gz`,
/// served by github.com and codeberg.org for tags, branches, and commit SHAs),
/// downloaded with `curl` and extracted with the system `tar`. Both ship with
/// clean Windows 10 1803+/11, macOS, and Linux — unlike `git`, which a fresh
/// Windows box lacks (labelle-cli#296). Once the tree is in place, `disk.zig`
/// handles further file layout; pure path math stays in `resolve.zig`.
///
/// `.url`+`hash` GUI plugins write a `.labelle-ref` marker recording the ref
/// they were fetched at, so every later cache-hit resolution can re-run
/// `verifyGuiUrlHash` — a pinned config must never be silently satisfied by a
/// stale or unverified checkout. See `fetchGuiUrl` for the contract.
const std = @import("std");
const builtin = @import("builtin");
const config = @import("../config.zig");
const env = @import("env.zig");
const resolve = @import("resolve.zig");
const disk = @import("disk.zig");
const plugin_subdir = @import("plugin_subdir.zig");

/// Known GitHub repos for first-party framework packages.
const FRAMEWORK_REPOS = [_]struct { name: []const u8, repo: []const u8 }{
    .{ .name = "core", .repo = "github.com/labelle-toolkit/labelle-core" },
    .{ .name = "engine", .repo = "github.com/labelle-toolkit/labelle-engine" },
    .{ .name = "gfx", .repo = "github.com/labelle-toolkit/labelle-gfx" },
};

/// R2 base URL for CLI releases (binary + bundled packages).
pub const R2_BASE_URL = "https://releases.labelle.games/cli";

/// Filename of the per-checkout ref marker written into a `.url` cache slot;
/// records the ref/SHA the archive was fetched at so `.hash` can be
/// re-verified on cache hits without git. Version slots record their ref in
/// the same file (#792, `disk.purgePreTagBranchSlot`).
const MARKER_FILE = disk.REF_MARKER_FILE;

/// What to do when the cache slot already holds a complete fetch of the ref.
pub const SlotPolicy = enum {
    /// Keep it, drop our download. Implicit fetches (a cache miss during a
    /// build) and concurrent racers: the first complete slot wins.
    keep_complete,
    /// Replace it with our download. An explicit `install <pkg> <version>`
    /// must refresh a moving ref (`main`, a branch) and repair a damaged
    /// slot, as the pre-#903 `deleteTree` + extract did.
    replace,
};

/// Fetch a framework package from its source archive at a given version.
pub fn fetchFrameworkPackage(allocator: std.mem.Allocator, package: []const u8, version: []const u8, policy: SlotPolicy) !void {
    var repo: ?[]const u8 = null;
    for (FRAMEWORK_REPOS) |fw| {
        if (std.mem.eql(u8, fw.name, package)) {
            repo = fw.repo;
            break;
        }
    }

    if (repo == null) {
        std.log.err("labelle: unknown framework package '{s}'", .{package});
        return error.UnknownPackage;
    }

    // #688 review: the version-named slot, NOT the context-sensitive build
    // resolver — `archiveFetch` deletes its target, so resolving through an
    // active local slot would extract this one release over it.
    const target = try resolve.frameworkVersionPath(allocator, package, version);
    defer allocator.free(target);

    // Map version → ref: a semver version (`1.2.3`) becomes a `v`-prefixed
    // release tag; anything else (`dev`, `main`, a branch) is a ref name used
    // verbatim. See config.versionToGitRef / issue #159.
    const ref = try config.versionToGitRef(allocator, version);
    defer allocator.free(ref);

    try archiveFetchPolicy(allocator, repo.?, ref, target, policy);
}

/// Fetch a plugin from its source archive at a given version.
///
/// A `.subdir` pin (#771) still downloads the whole archive — a forge only
/// serves whole-repo tarballs — into the same slot; the subdir must then
/// exist inside it, or the pin names a directory the release never had.
pub fn fetchPlugin(allocator: std.mem.Allocator, plugin: config.PluginDep) !void {
    try plugin_subdir.validate(plugin);

    // #688 review: version-named slot only — see fetchFrameworkPackage.
    const target = try resolve.pluginVersionPath(allocator, plugin);
    defer allocator.free(target);

    const ref = try config.versionToGitRef(allocator, plugin.version);
    defer allocator.free(ref);

    try archiveFetch(allocator, plugin.repo, ref, target);

    const root = try plugin_subdir.pluginRoot(allocator, target, plugin);
    defer allocator.free(root);
    if (!disk.isDirectory(root)) {
        std.log.err(
            "labelle: plugin '{s}': '{s}' at {s} has no directory '{s}' — check the pin's '.subdir' and '.version'",
            .{ plugin.name, plugin.repo, ref, plugin.subdir },
        );
        return error.PluginSubdirNotFound;
    }
}

// ── GUI plugin (`.package` / `.url`) resolution ──────────────────────
//
// A GUI plugin declared as `.gui = .{ .package = "..." }` or
// `.gui = .{ .url = "..." }` (see config.GuiPlugin) lands in the same
// `~/.labelle/packages/...` cache tree the rest of the assembler uses:
//
//   .package  → ~/.labelle/packages/plugins/{package}/{version}
//               (identical layout to a regular declared plugin — see
//                resolve.resolvePlugin — so cache_cmd / lockfile tooling
//                can mirror the path)
//   .url      → ~/.labelle/packages/gui-url/{url-hash}/{ref}
//               (a deterministic per-URL slot; the URL is hashed because
//                it isn't a filesystem-safe key)
//
// `.package` is treated exactly like a regular plugin's `repo` field: a
// host/path string such as `github.com/labelle-toolkit/labelle-imgui`.

/// Fetch a GUI `.package` from its source archive at a given version.
/// Mirrors fetchPlugin.
pub fn fetchGuiPackage(allocator: std.mem.Allocator, package: []const u8, version: []const u8) !void {
    const target = try resolve.resolveGuiPackage(allocator, package, version, null);
    defer allocator.free(target);

    const ref = try config.versionToGitRef(allocator, version);
    defer allocator.free(ref);

    try archiveFetch(allocator, package, ref, target);
}

/// Fetch a GUI `.url` repo into its deterministic cache slot.
///
/// `.url`+`hash` contract: when `.hash` (a commit SHA) is set, the commit's
/// source archive is fetched directly (`/archive/<sha>.tar.gz`) — so the
/// checkout is **pinned by construction** — and a `.labelle-ref` marker
/// recording that SHA is written. Every later resolution re-runs
/// `verifyGuiUrlHash`, which compares the marker to the configured `.hash`, so
/// a pinned config can never be silently satisfied by a stale slot. This
/// differs from the Zig-package-manager `.url`+`hash` (build.zig.zon), where
/// `hash` is a tarball *content* hash. When `.hash` is null the plugin is
/// fetched at the ref (or the default branch) unpinned, and a warning is
/// emitted.
pub fn fetchGuiUrl(
    allocator: std.mem.Allocator,
    url: []const u8,
    slot: []const u8,
    git_ref: ?[]const u8,
    expected_sha: ?[]const u8,
) !void {
    const target = try resolve.resolveGuiUrl(allocator, url, slot);
    defer allocator.free(target);

    if (expected_sha) |sha| {
        // Pin by construction: fetch the commit's archive; `archiveFetch`
        // records the SHA in the slot's marker.
        try archiveFetch(allocator, url, sha, target);
    } else if (git_ref) |r| {
        try archiveFetch(allocator, url, r, target);
        warnUnpinned(url);
    } else {
        try fetchDefaultBranch(allocator, url, target);
        warnUnpinned(url);
    }
}

fn warnUnpinned(url: []const u8) void {
    std.log.warn(
        "labelle: GUI plugin url '{s}' fetched without a '.hash' — " ++
            "the checkout is unpinned and unverified; add '.hash = \"<commit-sha>\"' to pin it",
        .{url},
    );
}

/// No ref and no hash: fetch the repo's default branch. github/codeberg don't
/// expose a stable "default branch" archive alias, so try the common names.
fn fetchDefaultBranch(allocator: std.mem.Allocator, url: []const u8, target: []const u8) !void {
    archiveFetch(allocator, url, "main", target) catch {
        try archiveFetch(allocator, url, "master", target);
    };
}

/// Caller-facing `.hash` verification for a `.url` GUI checkout.
///
/// Compares the `.labelle-ref` marker written at fetch time against the
/// configured `.hash` and, on any failure, emits the appropriate
/// human-readable diagnostic before re-raising the typed error. This is the
/// single place `.hash` verification is logged — `verifyRefMarker` itself
/// stays silent so tests can exercise its reject paths without tripping the
/// test runner (Zig's test runner fails any test that emits a `std.log.err`).
///
/// Used both right after a fresh fetch and on every cache-hit resolution (see
/// gui_resolve's `.url` branch), so a pinned config can never silently run
/// against a stale or unverified checkout.
pub fn verifyGuiUrlHash(allocator: std.mem.Allocator, repo_dir: []const u8, expected_sha: []const u8) !void {
    verifyRefMarker(allocator, repo_dir, expected_sha) catch |err| {
        switch (err) {
            error.GuiUrlHashInvalid => std.log.err(
                "labelle: GUI plugin '.hash' must be a git commit SHA (7-40 hex chars), got '{s}'",
                .{expected_sha},
            ),
            error.GuiUrlHashUnverifiable => std.log.err(
                "labelle: could not verify GUI plugin '.hash' — missing '{s}' marker in '{s}' " ++
                    "(re-fetch the plugin to repopulate it)",
                .{ MARKER_FILE, repo_dir },
            ),
            error.GuiUrlHashMismatch => std.log.err(
                "labelle: GUI plugin url checkout in '{s}' does not match expected '.hash' '{s}'",
                .{ repo_dir, expected_sha },
            ),
        }
        return err;
    };
}

/// Verify the `.labelle-ref` marker at `repo_dir` matches `expected_sha`.
/// Accepts a full 40-char SHA or an abbreviated prefix (>=7 chars).
///
/// Intentionally **silent**: returns a typed error and never calls
/// `std.log.err` — logging is the caller's job (see `verifyGuiUrlHash`).
///
/// Errors:
///   error.GuiUrlHashInvalid       — `.hash` is not a 7-40 char hex string.
///   error.GuiUrlHashUnverifiable  — the marker is missing / unreadable.
///   error.GuiUrlHashMismatch      — the marker does not match `expected_sha`.
fn verifyRefMarker(allocator: std.mem.Allocator, repo_dir: []const u8, expected_sha: []const u8) !void {
    if (expected_sha.len < 7 or expected_sha.len > 40) {
        return error.GuiUrlHashInvalid;
    }
    for (expected_sha) |c| {
        if (!std.ascii.isHex(c)) {
            return error.GuiUrlHashInvalid;
        }
    }

    const io = config.globalIo();
    const marker_path = std.fs.path.join(allocator, &.{ repo_dir, MARKER_FILE }) catch
        return error.GuiUrlHashUnverifiable;
    defer allocator.free(marker_path);

    const content = std.Io.Dir.cwd().readFileAlloc(io, marker_path, allocator, .limited(128)) catch
        return error.GuiUrlHashUnverifiable;
    defer allocator.free(content);

    const marker = std.mem.trim(u8, content, " \t\r\n");
    // Case-insensitive prefix match: a full SHA matches exactly, an
    // abbreviated `.hash` matches the leading hex of the recorded ref.
    const matches = marker.len >= expected_sha.len and
        std.ascii.eqlIgnoreCase(marker[0..expected_sha.len], expected_sha);
    if (!matches) {
        return error.GuiUrlHashMismatch;
    }
}

/// Fetch assembler-bundled packages (backends, ecs, gui) into the cache.
/// Downloads the labelle-assembler source archive at the matching ref and
/// copies the bundled subdirs. These packages ship with the assembler and are
/// normally populated from the companion directory in dev; this is the remote
/// fallback.
pub fn fetchAssemblerPackages(allocator: std.mem.Allocator, assembler_version: []const u8) !void {
    const packages_dir = try env.getPackagesDir(allocator);
    defer allocator.free(packages_dir);

    const target = try std.fs.path.join(allocator, &.{ packages_dir, "assembler", assembler_version });
    defer allocator.free(target);

    const ref = try config.versionToGitRef(allocator, assembler_version);
    defer allocator.free(ref);

    // Unique per call (#901): a fixed `/tmp/labelle-assembler-fetch-<version>`
    // let two concurrent installs wipe each other's half-extracted tree.
    // Removed on every exit, including a failed fetch or copy. The archive is
    // extracted into a `src` subdir because `archiveFetch` publishes its
    // target by renaming a staging dir onto it; the reserved parent stays
    // ours throughout.
    const io = config.globalIo();
    const fetch_dir = try env.createUniqueTempDir(allocator, "labelle-assembler-fetch", assembler_version);
    defer allocator.free(fetch_dir);
    defer std.Io.Dir.cwd().deleteTree(io, fetch_dir) catch {};

    const tmp_dir = try std.fs.path.join(allocator, &.{ fetch_dir, "src" });
    defer allocator.free(tmp_dir);

    archiveFetch(allocator, "github.com/labelle-toolkit/labelle-assembler", ref, tmp_dir) catch {
        std.log.err("labelle: could not fetch assembler packages at {s}\n" ++
            "  assembler-bundled packages (backends, ecs, gui) ship with the assembler binary.", .{ref});
        return error.FetchFailed;
    };

    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, target) catch {};

    const subdirs = [_][]const u8{ "backends", "ecs", "gui" };
    for (subdirs) |subdir| {
        const src = try std.fs.path.join(allocator, &.{ tmp_dir, subdir });
        defer allocator.free(src);

        if (!disk.dirExists(src)) continue;

        const dst = try std.fs.path.join(allocator, &.{ target, subdir });
        defer allocator.free(dst);

        disk.copyDirRecursive(allocator, src, dst) catch |err| {
            std.log.warn("labelle: could not copy {s}: {any}", .{ subdir, err });
        };
    }

    disk.writeSlotRef(allocator, target, ref);
}

// ── HTTPS source-archive fetch (curl + tar, no git) ──────────────────

/// Download `<repo>/archive/<ref>.tar.gz` and extract it into `target` with the
/// archive's top-level `<repo>-<ref>/` wrapper stripped. `repo` may be a bare
/// `host/owner/repo` (framework/plugin form) or a full clone URL (a GUI
/// `.url`); it is normalized either way. The slot's `.labelle-ref` marker
/// records `ref` (see `extractIntoSlot` for how the slot is published).
fn archiveFetch(allocator: std.mem.Allocator, repo: []const u8, ref: []const u8, target: []const u8) !void {
    return archiveFetchPolicy(allocator, repo, ref, target, .keep_complete);
}

fn archiveFetchPolicy(allocator: std.mem.Allocator, repo: []const u8, ref: []const u8, target: []const u8, policy: SlotPolicy) !void {
    const hostpath = try repoHostPath(allocator, repo);
    defer allocator.free(hostpath);

    const url = try allocator.print("https://{s}/archive/{s}.tar.gz", .{ hostpath, ref });
    defer allocator.free(url);

    const slug = try slugify(allocator, ref);
    defer allocator.free(slug);
    // Unique per call (#894): a fixed `/tmp/labelle-archive-<ref>` let two
    // concurrent installs of the same version delete each other's download.
    // Removed on every exit, including a failed download or extract.
    const io = config.globalIo();
    const archive = try env.createUniqueTempFile(allocator, "labelle-archive", slug);
    defer allocator.free(archive);
    defer std.Io.Dir.cwd().deleteFile(io, archive) catch {};

    try downloadFile(allocator, url, archive);
    try extractIntoSlotWith(allocator, archive, ref, target, extractTarGz, policy);
}

/// Extract `archive` into the cache slot `target` so the slot only ever
/// appears complete or not at all (#903). Two `install`s of the same
/// version used to `deleteTree` the shared slot and extract straight into
/// it, so one could delete or interleave with the other's half-written tree.
///
/// The archive is extracted into a per-call staging dir BESIDE `target`
/// (`<target>.tmp-<hex>`, same filesystem), the `.labelle-ref` marker naming
/// `ref` is written into it, and only then is it renamed onto `target`.
/// A slot holding that marker is therefore a complete fetch of `ref`; see
/// `publishSlot` for how an existing slot is handled. The staging dir is
/// gone on every return: renamed into place, or deleted.
fn extractIntoSlot(allocator: std.mem.Allocator, archive: []const u8, ref: []const u8, target: []const u8) !void {
    return extractIntoSlotWith(allocator, archive, ref, target, extractTarGz, .keep_complete);
}

/// `extractIntoSlot` with the extractor as a seam, so tests can fail an
/// extraction part-way without `extractTarGz`'s error log.
fn extractIntoSlotWith(
    allocator: std.mem.Allocator,
    archive: []const u8,
    ref: []const u8,
    target: []const u8,
    comptime extract: fn (std.mem.Allocator, []const u8, []const u8) anyerror!void,
    policy: SlotPolicy,
) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(target)) |parent| cwd.createDirPath(io, parent) catch {};

    const staging = try env.createUniqueSiblingDir(allocator, target);
    defer allocator.free(staging);
    // After a successful publish the path no longer exists and this is a
    // no-op; on a lost race or any error it drops our tree.
    defer cwd.deleteTree(io, staging) catch {};

    try extract(allocator, archive, staging);
    disk.writeSlotRef(allocator, staging, ref);
    try publishSlot(allocator, staging, target, ref, policy);
}

/// Whether `path` is a real directory holding a complete fetch of `ref`.
/// A symlink is never one: it is a local-override slot an older assembler
/// left, which a fetch replaces (as the old `deleteTree` did).
fn slotComplete(allocator: std.mem.Allocator, path: []const u8, ref: []const u8) bool {
    return !disk.isSymlink(path) and disk.isDirectory(path) and disk.slotRefIs(allocator, path, ref);
}

/// Atomically rename the finished `staging` tree onto `target`.
///
///   1. `rename(staging, target)` — the normal case (on POSIX it also
///      replaces an EMPTY leftover dir).
///   2. It failed and `target` is a complete fetch of `ref` → another
///      process won the race; keep its slot, the caller drops ours.
///   3. It failed and `target` exists but is not a complete fetch of `ref`
///      (a tree from before this staging, another ref, a legacy symlink):
///      the old code always replaced the slot, so replace it — but by
///      renaming it aside first, never deleting in place, then retry. Should
///      what we moved aside turn out to be a concurrent winner's complete
///      slot, it is put back.
///   With `.replace` steps 2 and the put-back are skipped: even a complete
///   slot is renamed aside and ours published.
///   4. It failed and `target` is absent (another process moved a stale
///      slot aside meanwhile) → retry the publish.
///   5. Still failing after a few rounds → the error.
fn publishSlot(allocator: std.mem.Allocator, staging: []const u8, target: []const u8, ref: []const u8, policy: SlotPolicy) !void {
    const keep = policy == .keep_complete;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        cwd.rename(staging, cwd, target, io) catch |err| {
            if (keep and slotComplete(allocator, target, ref)) return;
            if (attempts >= 8) return err;
            // A concurrent publisher moved a stale slot aside between our
            // rename and this check: the path is free now, so retry the
            // publish instead of failing a complete staging tree.
            if (!pathExists(target)) continue;

            var rnd: [8]u8 = undefined;
            io.random(&rnd);
            const aside = try allocator.print("{s}.old-{x}", .{ target, &rnd });
            defer allocator.free(aside);
            // Someone else moved or replaced it first: look again.
            cwd.rename(target, cwd, aside, io) catch continue;
            if (keep and slotComplete(allocator, aside, ref)) {
                // A winner published between our check and the move. If the
                // put-back fails a third process has published; either way
                // the next round finds a complete slot.
                cwd.rename(aside, cwd, target, io) catch {};
            }
            cwd.deleteTree(io, aside) catch {};
            continue;
        };
        return;
    }
}

/// Whether anything — file, dir, or symlink (dangling included) — is at `path`.
fn pathExists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(config.globalIo(), path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// Normalize a clone URL / host-path to a bare `host/owner/repo`: strip a
/// `git+` prefix, the scheme, any `?query`/`#fragment`, a trailing `.git`, and
/// trailing slashes. Idempotent for values already in host-path form.
///
/// Delegates to `config.normalizeRemote` so the identity used to CLONE and
/// the identity the version-floor / official-provider gates COMPARE are the
/// same function (#746 review). They used to be two copies that had drifted:
/// this one stripped `git+` and `?query`/`#fragment`, the gate's did not, so
/// `git+https://github.com/labelle-toolkit/labelle-bgfx?ref=main` fetched the
/// official backend and was then judged a custom provider.
fn repoHostPath(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    return allocator.dupe(u8, config.normalizeRemote(url));
}

/// Filesystem-safe slug for a temp filename: non-alphanumerics → `-`.
fn slugify(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = if (std.ascii.isAlphanumeric(c)) c else '-';
    return out;
}

/// `curl` the archive at `url` to `dest`. Fails closed with a diagnostic.
/// Pub (via the cache.zig façade): the typescript transpile phase fetches
/// the pinned tsc-native tarball with the same mechanics.
pub fn downloadFile(allocator: std.mem.Allocator, url: []const u8, dest: []const u8) !void {
    const io = config.globalIo();
    const result = std.process.run(allocator, io, .{
        .argv = &.{ "curl", "-fSL", "--retry", "3", "-o", dest, url },
    }) catch |err| {
        std.log.err("labelle: download failed (is curl available?): {any}", .{err});
        return error.FetchFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.log.err("labelle: download of {s} failed:\n{s}", .{ url, result.stderr });
            return error.FetchFailed;
        },
        else => {
            std.log.err("labelle: download terminated abnormally", .{});
            return error.FetchFailed;
        },
    }
}

/// Extract a `.tar.gz` into `target`, stripping the top-level wrapper dir.
/// Windows uses the system bsdtar (`%SystemRoot%\System32\tar.exe`, Win10
/// 1803+) by full path — NOT a bare `tar`, which on a dev box's PATH is often
/// GNU tar. macOS/Linux use their native `tar`. Both auto-detect gzip.
/// Pub (via the cache.zig façade): npm platform tarballs carry the same
/// one-wrapper-dir shape (`package/`), so the tsc fetch strips it here too.
pub fn extractTarGz(allocator: std.mem.Allocator, archive: []const u8, target: []const u8) !void {
    const io = config.globalIo();

    var tar_exe: ?[]u8 = null;
    defer if (tar_exe) |t| allocator.free(t);

    var argv_buf: [6][]const u8 = undefined;
    if (builtin.target.os.tag == .windows) {
        const environ = config.globalEnviron();
        const sysroot = environ.getAlloc(allocator, "SystemRoot") catch
            try allocator.dupe(u8, "C:\\Windows");
        defer allocator.free(sysroot);
        tar_exe = try std.fs.path.join(allocator, &.{ sysroot, "System32", "tar.exe" });
        argv_buf = .{ tar_exe.?, "-xf", archive, "-C", target, "--strip-components=1" };
    } else {
        argv_buf = .{ "tar", "-xf", archive, "-C", target, "--strip-components=1" };
    }

    const result = std.process.run(allocator, io, .{ .argv = &argv_buf }) catch |err| {
        std.log.err("labelle: extract failed (is tar available?): {any}", .{err});
        return error.FetchFailed;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.log.err("labelle: extract of {s} failed:\n{s}", .{ archive, result.stderr });
            return error.FetchFailed;
        },
        else => {
            std.log.err("labelle: extract terminated abnormally", .{});
            return error.FetchFailed;
        },
    }
}

// ── Tests ────────────────────────────────────────────────────────────

test "repoHostPath: normalizes clone URLs and host-paths" {
    const alloc = std.testing.allocator;
    inline for (.{
        .{ "github.com/labelle-toolkit/labelle-core", "github.com/labelle-toolkit/labelle-core" },
        .{ "https://github.com/labelle-toolkit/labelle-core", "github.com/labelle-toolkit/labelle-core" },
        .{ "https://github.com/labelle-toolkit/labelle-core.git", "github.com/labelle-toolkit/labelle-core" },
        .{ "git+https://github.com/x/y?ref=v1.0#abc", "github.com/x/y" },
        .{ "https://codeberg.org/a/b/", "codeberg.org/a/b" },
        // Now shared with `config.normalizeRemote` (#746 review): the extra
        // spellings that helper already folded must survive the delegation.
        .{ "git://GitHub.com/x/y.git", "GitHub.com/x/y" },
        .{ "github.com/x/y/?ref=main#frag", "github.com/x/y" },
    }) |case| {
        const got = try repoHostPath(alloc, case[0]);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
}

test "slugify: non-alphanumerics become dashes" {
    const alloc = std.testing.allocator;
    const got = try slugify(alloc, "v1.2.3");
    defer alloc.free(got);
    try std.testing.expectEqualStrings("v1-2-3", got);
}

test "verifyRefMarker: rejects a non-hex / wrong-length `.hash`" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(
        error.GuiUrlHashInvalid,
        verifyRefMarker(alloc, "/tmp/does-not-matter", "abc"),
    );
    try std.testing.expectError(
        error.GuiUrlHashInvalid,
        verifyRefMarker(alloc, "/tmp/does-not-matter", "zzzzzzzz"),
    );
}

test "verifyRefMarker: matches the ref recorded in the marker" {
    const alloc = std.testing.allocator;
    const io = config.globalIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "slot");
    const slot_abs = try tmp.dir.realPathFileAlloc(io, "slot", alloc);
    defer alloc.free(slot_abs);

    const sha = "467c099457be307acefad5f0703bc5baadd68313";
    disk.writeSlotRef(alloc, slot_abs, sha);

    // Full SHA verifies.
    try verifyRefMarker(alloc, slot_abs, sha);
    // Abbreviated (10-char) prefix verifies.
    try verifyRefMarker(alloc, slot_abs, sha[0..10]);
    // A wrong SHA is rejected.
    try std.testing.expectError(
        error.GuiUrlHashMismatch,
        verifyRefMarker(alloc, slot_abs, "0123456789abcdef0123456789abcdef01234567"),
    );
    // A missing marker is unverifiable.
    const empty_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(empty_abs);
    try std.testing.expectError(
        error.GuiUrlHashUnverifiable,
        verifyRefMarker(alloc, empty_abs, sha),
    );
}

/// Make `<dir>/archive.tar.gz` holding `wrapper/` with `files` files (and a
/// nested one), the shape a forge `/archive/<ref>.tar.gz` has. Returns its
/// absolute path.
fn makeTestArchive(alloc: std.mem.Allocator, tmp: std.testing.TmpDir, files: usize) ![]u8 {
    const io = config.globalIo();
    try tmp.dir.createDirPath(io, "src/wrapper/sub");
    var i: usize = 0;
    while (i < files) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "src/wrapper/f{d}.txt", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/wrapper/sub/nested.txt", .data = "nested" });

    const src_abs = try tmp.dir.realPathFileAlloc(io, "src", alloc);
    defer alloc.free(src_abs);
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root_abs);
    const archive = try std.fs.path.join(alloc, &.{ root_abs, "archive.tar.gz" });
    errdefer alloc.free(archive);

    var tar_exe: ?[]u8 = null;
    defer if (tar_exe) |t| alloc.free(t);
    if (builtin.target.os.tag == .windows) {
        const sysroot = config.globalEnviron().getAlloc(alloc, "SystemRoot") catch
            try alloc.dupe(u8, "C:\\Windows");
        defer alloc.free(sysroot);
        tar_exe = try std.fs.path.join(alloc, &.{ sysroot, "System32", "tar.exe" });
    }
    const result = try std.process.run(alloc, io, .{
        .argv = &.{ tar_exe orelse "tar", "-czf", archive, "-C", src_abs, "wrapper" },
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
    return archive;
}

/// Names in `dir` other than `keep` — leftover staging / aside dirs.
fn countOthers(dir_path: []const u8, keep: []const u8) !usize {
    const io = config.globalIo();
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.eql(u8, entry.name, keep)) n += 1;
    }
    return n;
}

test "extractIntoSlot: concurrent extractions leave one complete slot (#903)" {
    const alloc = std.testing.allocator;
    const io = config.globalIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const files = 64;
    const archive = try makeTestArchive(alloc, tmp, files);
    defer alloc.free(archive);

    try tmp.dir.createDirPath(io, "cache/pkg");
    const parent = try tmp.dir.realPathFileAlloc(io, "cache/pkg", alloc);
    defer alloc.free(parent);
    const target = try std.fs.path.join(alloc, &.{ parent, "1.0.0" });
    defer alloc.free(target);

    const n = 8;
    const Worker = struct {
        fn run(a: []const u8, t: []const u8, out: *?anyerror) void {
            extractIntoSlot(std.testing.allocator, a, "v1.0.0", t) catch |err| {
                out.* = err;
            };
        }
    };
    var errs: [n]?anyerror = @splat(null);
    var threads: [n]std.Thread = undefined;
    for (&threads, &errs) |*t, *e| t.* = try std.Thread.spawn(.{}, Worker.run, .{ archive, target, e });
    for (threads) |t| t.join();
    for (errs) |e| if (e) |err| return err;

    // One intact slot: every file, the marker, and nothing left beside it.
    try std.testing.expect(slotComplete(alloc, target, "v1.0.0"));
    var i: usize = 0;
    while (i < files) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "cache/pkg/1.0.0/f{d}.txt", .{i});
        const got = try tmp.dir.readFileAlloc(io, name, alloc, .limited(64));
        defer alloc.free(got);
        var want_buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "src/wrapper/f{d}.txt", .{i}), got);
    }
    const nested = try tmp.dir.readFileAlloc(io, "cache/pkg/1.0.0/sub/nested.txt", alloc, .limited(64));
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("nested", nested);
    try std.testing.expectEqual(@as(usize, 0), try countOthers(parent, "1.0.0"));
}

test "extractIntoSlot: keeps a complete slot, replaces a stale one (#903)" {
    const alloc = std.testing.allocator;
    const io = config.globalIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const archive = try makeTestArchive(alloc, tmp, 1);
    defer alloc.free(archive);

    try tmp.dir.createDirPath(io, "cache/1.0.0");
    const parent = try tmp.dir.realPathFileAlloc(io, "cache", alloc);
    defer alloc.free(parent);
    const target = try std.fs.path.join(alloc, &.{ parent, "1.0.0" });
    defer alloc.free(target);

    // No marker: a half tree from before staging. Replaced.
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/1.0.0/stale.txt", .data = "stale" });
    try extractIntoSlot(alloc, archive, "v1.0.0", target);
    try std.testing.expect(slotComplete(alloc, target, "v1.0.0"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "cache/1.0.0/stale.txt", .{}));
    try std.testing.expectEqual(@as(usize, 0), try countOthers(parent, "1.0.0"));

    // Complete for this ref: kept as is, our staging dropped.
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/1.0.0/winner.txt", .data = "winner" });
    try extractIntoSlot(alloc, archive, "v1.0.0", target);
    _ = try tmp.dir.statFile(io, "cache/1.0.0/winner.txt", .{});
    try std.testing.expectEqual(@as(usize, 0), try countOthers(parent, "1.0.0"));

    // `.replace` (explicit `install`): even a complete slot is refreshed.
    try extractIntoSlotWith(alloc, archive, "v1.0.0", target, extractTarGz, .replace);
    try std.testing.expect(slotComplete(alloc, target, "v1.0.0"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "cache/1.0.0/winner.txt", .{}));
    try std.testing.expectEqual(@as(usize, 0), try countOthers(parent, "1.0.0"));
}

test "extractIntoSlot: a failed extraction leaves no staging and the slot untouched (#903)" {
    const alloc = std.testing.allocator;
    const io = config.globalIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const Failing = struct {
        /// Writes part of a tree, then fails — like a truncated download.
        fn extract(a: std.mem.Allocator, _: []const u8, staging: []const u8) anyerror!void {
            const half = try std.fs.path.join(a, &.{ staging, "half.txt" });
            defer a.free(half);
            try std.Io.Dir.cwd().writeFile(config.globalIo(), .{ .sub_path = half, .data = "half" });
            return error.FetchFailed;
        }
    };

    try tmp.dir.createDirPath(io, "cache");
    const parent = try tmp.dir.realPathFileAlloc(io, "cache", alloc);
    defer alloc.free(parent);
    const target = try std.fs.path.join(alloc, &.{ parent, "1.0.0" });
    defer alloc.free(target);

    // No slot yet: none appears, and no staging dir is left.
    try std.testing.expectError(error.FetchFailed, extractIntoSlotWith(alloc, "unused", "v1.0.0", target, Failing.extract, .keep_complete));
    try std.testing.expect(!pathExists(target));
    try std.testing.expectEqual(@as(usize, 0), try countOthers(parent, "1.0.0"));

    // An existing slot survives a failed re-fetch untouched.
    try tmp.dir.createDirPath(io, "cache/1.0.0");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/1.0.0/keep.txt", .data = "keep" });
    try std.testing.expectError(error.FetchFailed, extractIntoSlotWith(alloc, "unused", "v1.0.0", target, Failing.extract, .keep_complete));
    _ = try tmp.dir.statFile(io, "cache/1.0.0/keep.txt", .{});
    try std.testing.expectEqual(@as(usize, 0), try countOthers(parent, "1.0.0"));
}
