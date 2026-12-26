//! `init` subcommand for the labelle-assembler binary.
//!
//! Issue #217, phase 3 — the `labelle` CLI used to scaffold new projects
//! in-process (`labelle-cli/src/cli/init.zig` imported the assembler's
//! `generator` module for the default version constants). Project
//! scaffolding is assembler knowledge: it writes a `project.labelle`
//! whose schema the assembler owns, and pins versions the assembler
//! defines. So the assembler now owns the `init` *command* too, and the
//! CLI shells out to `labelle-assembler init <name> [dir] [flags]`.
//!
//! Mirrors `cache_cmd.zig`: parses its own args, prints diagnostics, and
//! exits non-zero on failure so the CLI can propagate the exit code.
//!
//! Behavior is identical to the CLI's old `cmdInit` — same flags, same
//! files, same starter layout — including the #204 fix (scaffolds
//! `scenes/main.jsonc`, never `.zon`, since the generator only scans for
//! `.jsonc` scenes).

const std = @import("std");
const zon_owned = @import("zon_owned.zig");
const gen = @import("root.zig");
const config = @import("config.zig");
const escapeZonString = @import("zon_escape.zig").escapeZonString;
const version_floors = @import("version_floors.zig");
const removed_backends = @import("removed_backends.zig");
const latest_release = @import("latest_release.zig");

// The cross-package floors moved to `version_floors.zig` (#739) so
// `generate`/`check` and `upgrade` run the SAME tables `init` runs instead
// of growing a second copy. Re-exported under their original names — this
// is still the module that OWNS the `init` policy (refuse a compile break,
// warn on a curated floor); only the tables moved.
pub const FloorSeverity = version_floors.FloorSeverity;
pub const FloorViolation = version_floors.FloorViolation;
pub const TrioViolation = version_floors.TrioViolation;
pub const trioFloorViolation = version_floors.trioFloorViolation;

/// Write directly to stderr without a level prefix. Matches main.zig.
fn writeStderr(io: std.Io, msg: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
}

/// The backend a bare `labelle-assembler init <name>` scaffolds, and the one
/// its tests build on. Names only: the versions are looked up
/// (`resolveBackends`), so a new project starts on the latest release and
/// this assembler carries none (labelle-assembler#1052).
pub const DEFAULT_BACKEND = "bgfx";
pub const TESTS_BACKEND = "null";

/// Where the backend `--backend=<name>` names lives. `init` offers the
/// labelle-toolkit backends; any other is one edit in `project.labelle`.
fn officialRepo(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    return arena.print("github.com/labelle-toolkit/labelle-{s}", .{name});
}

const init_usage =
    \\labelle-assembler init — scaffold a new project directory
    \\
    \\Usage:
    \\  labelle-assembler init <name> [--backend=X] [--backend-version=X] [--ecs=X] [--gui=X] [--*-version=X] [dir]
    \\
    \\Creates <dir> (defaults to <name>) with a project.labelle plus the
    \\starter scripts/, scenes/, prefabs/, assets/, components/, hooks/
    \\layout, a scenes/main.jsonc, and a .gitignore.
    \\
    \\Flags:
    \\  --backend=X            Graphics backend: labelle-<X> (default bgfx)
    \\  --backend-version=X    Its version (default: the latest release,
    \\                         looked up online)
    \\  --tests-backend-version=X
    \\                         Version of labelle-null, which `labelle test`
    \\                         builds on (default: as above)
    \\  --ecs=X                ECS choice (default zig_ecs)
    \\  --gui=X                GUI plugin path (default none)
    \\  --core-version=X       Pin labelle-core version
    \\  --engine-version=X     Pin labelle-engine version
    \\  --gfx-version=X        Pin labelle-gfx version
    \\  --labelle-version=X    Pin labelle CLI version
    \\  --assembler-version=X  Pin assembler version
    \\
;

/// Fully resolved scaffolding parameters. Defaults match the CLI's former
/// in-process `cmdInit`; the version fields default to this assembler
/// build's pinned versions.
pub const InitOptions = struct {
    /// Project name — written into `.name` / `.title`. Required.
    name: []const u8,
    /// Target directory; defaults to `name` when the caller leaves it null.
    dir: ?[]const u8 = null,
    /// Desktop + bgfx is the default new project (2026-09-27). Desktop is
    /// the core CLI's own host, so the default proposes no provider
    /// (web/android).
    backend: []const u8 = DEFAULT_BACKEND,
    /// Null until `resolveBackends` looks the latest release up.
    backend_version: ?[]const u8 = null,
    tests_backend_version: ?[]const u8 = null,
    ecs: []const u8 = "zig_ecs",
    gui: ?[]const u8 = null,
    core_version: []const u8 = gen.CORE_VERSION,
    engine_version: []const u8 = gen.ENGINE_VERSION,
    gfx_version: []const u8 = gen.GFX_VERSION,
    labelle_version: []const u8 = gen.CLI_VERSION,
    /// Default to this binary's own version — a `labelle init` driven by
    /// this assembler pins the assembler that scaffolded it.
    assembler_version: []const u8 = gen.ASSEMBLER_VERSION,
};

/// What `parseArgs` made of argv. Split from `cmdInit` so the parsed
/// options (the defaults included) are testable without an
/// `Args.Iterator` or a process exit.
pub const ParseResult = union(enum) {
    opts: InitOptions,
    help,
    unknown_flag: []const u8,
    unexpected_argument: []const u8,
    missing_name,
};

/// Parse `init`'s argv (after the subcommand) from any iterator with a
/// `next() ?[]const u8`-shaped method. Pure: no I/O, no exit.
pub fn parseArgs(args: anytype) ParseResult {
    var name: ?[]const u8 = null;
    var opts: InitOptions = .{ .name = "" };

    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--backend=")) {
            opts.backend = arg["--backend=".len..];
        } else if (std.mem.startsWith(u8, arg, "--backend-version=")) {
            opts.backend_version = arg["--backend-version=".len..];
        } else if (std.mem.startsWith(u8, arg, "--tests-backend-version=")) {
            opts.tests_backend_version = arg["--tests-backend-version=".len..];
        } else if (std.mem.startsWith(u8, arg, "--ecs=")) {
            opts.ecs = arg["--ecs=".len..];
        } else if (std.mem.startsWith(u8, arg, "--gui=")) {
            opts.gui = arg["--gui=".len..];
        } else if (std.mem.startsWith(u8, arg, "--core-version=")) {
            opts.core_version = arg["--core-version=".len..];
        } else if (std.mem.startsWith(u8, arg, "--engine-version=")) {
            opts.engine_version = arg["--engine-version=".len..];
        } else if (std.mem.startsWith(u8, arg, "--gfx-version=")) {
            opts.gfx_version = arg["--gfx-version=".len..];
        } else if (std.mem.startsWith(u8, arg, "--labelle-version=")) {
            opts.labelle_version = arg["--labelle-version=".len..];
        } else if (std.mem.startsWith(u8, arg, "--assembler-version=")) {
            opts.assembler_version = arg["--assembler-version=".len..];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .help;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return .{ .unknown_flag = arg };
        } else if (name == null) {
            name = arg;
        } else if (opts.dir == null) {
            opts.dir = arg;
        } else {
            return .{ .unexpected_argument = arg };
        }
    }

    opts.name = name orelse return .missing_name;
    return .{ .opts = opts };
}

/// `init` subcommand entry point. Parses argv, then delegates to
/// `scaffold`. Exits non-zero on a bad invocation; `scaffold` exits
/// non-zero on a filesystem failure.
pub fn cmdInit(allocator: std.mem.Allocator, io: std.Io, args: *std.process.Args.Iterator) !void {
    var opts: InitOptions = switch (parseArgs(args)) {
        .opts => |o| o,
        .help => {
            writeStderr(io, init_usage);
            return;
        },
        .unknown_flag => |arg| {
            std.log.err("labelle-assembler init: unknown flag '{s}'", .{arg});
            std.process.exit(2);
        },
        .unexpected_argument => |arg| {
            std.log.err("labelle-assembler init: unexpected argument '{s}'", .{arg});
            writeStderr(io, "\n" ++ init_usage);
            std.process.exit(2);
        },
        .missing_name => {
            std.log.err("labelle-assembler init: missing project name", .{});
            writeStderr(io, "\n" ++ init_usage);
            std.process.exit(2);
        },
    };

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A removed backend is not a typo: say so, before any lookup.
    if (removed_backends.lookup(opts.backend)) |r| {
        std.log.err("labelle-assembler init: the {s} backend was removed from labelle ({s}); use another one, e.g. --backend={s}", .{ r.name, r.issue, r.replacement });
        std.process.exit(2);
    }
    switch (try resolveBackends(arena, &opts, latest_release.lookup)) {
        .ok => {},
        .problem => |message| {
            std.log.err("labelle-assembler init: {s}", .{message});
            std.process.exit(2);
        },
    }

    // #736 review: refuse a backend/core pairing that cannot compile BEFORE
    // a single file is written. The backend is not on disk yet, so only the
    // floors this assembler carries for older releases can be judged; a
    // newer one is judged by its own manifest at `generate`.
    const backends = [_]config.PluginDep{
        .{ .name = opts.backend, .repo = try officialRepo(arena, opts.backend), .version = opts.backend_version.? },
        .{ .name = TESTS_BACKEND, .repo = try officialRepo(arena, TESTS_BACKEND), .version = opts.tests_backend_version.? },
    };
    for (backends) |backend| {
        if (version_floors.packageCoreFloorViolation(backend, opts.core_version) catch |err| {
            std.log.err("labelle-assembler init: --core-version={s}: {s}", .{ opts.core_version, @errorName(err) });
            std.process.exit(2);
        }) |v| {
            var buf: [512]u8 = undefined;
            switch (v.severity) {
                .compile_break => {
                    std.log.err("labelle-assembler init: {s}", .{v.describe(&buf)});
                    std.process.exit(2);
                },
                .curated => std.log.warn("labelle-assembler init: {s}", .{v.describe(&buf)}),
            }
        }
        if (version_floors.backendMinimumViolation(backend) catch null) |v| {
            var buf: [512]u8 = undefined;
            std.log.err("labelle-assembler init: {s}", .{v.describe(&buf)});
            std.process.exit(2);
        }
    }

    // #733 review (round 3): the core/engine/gfx trio must be coherent too —
    // an explicit `--engine-version=`/`--gfx-version=`/`--core-version=`
    // against the other two defaults used to pass the backend/core check
    // above and scaffold a set the trio test declared incompatible. Same
    // policy: a compile break refuses, a curated floor warns and scaffolds.
    if (trioFloorViolation(opts.core_version, opts.engine_version, opts.gfx_version) catch |err| {
        std.log.err("labelle-assembler init: core/engine/gfx version pins: {s}", .{@errorName(err)});
        std.process.exit(2);
    }) |v| {
        var buf: [1024]u8 = undefined;
        switch (v.severity()) {
            .compile_break => {
                std.log.err("labelle-assembler init: {s}", .{v.describe(&buf)});
                std.process.exit(2);
            },
            .curated => std.log.warn("labelle-assembler init: {s}", .{v.describe(&buf)}),
        }
    }

    // #986: an engine below its minimum supported release cannot build
    // against this assembler.
    if (version_floors.engineMinimumViolation(opts.engine_version) catch |err| {
        std.log.err("labelle-assembler init: --engine-version={s}: {s}", .{ opts.engine_version, @errorName(err) });
        std.process.exit(2);
    }) |v| {
        var buf: [512]u8 = undefined;
        std.log.err("labelle-assembler init: {s}", .{v.describe(&buf)});
        std.process.exit(2);
    }

    try scaffold(allocator, io, opts);
}

// ── backend versions ─────────────────────────────────────────────────

pub const LookupFn = *const fn (arena: std.mem.Allocator, repo: []const u8) latest_release.Error![]const u8;

const Resolved = union(enum) { ok, problem: []const u8 };

/// Fill in the backend versions the command line left out with the latest
/// published releases. A version that was given is used as is, so an offline
/// `init` gives both.
pub fn resolveBackends(arena: std.mem.Allocator, opts: *InitOptions, lookup: LookupFn) !Resolved {
    if (opts.backend.len == 0 or !isPlainName(opts.backend))
        return .{ .problem = try arena.print("--backend='{s}' is not a backend name (e.g. bgfx, for labelle-bgfx)", .{opts.backend}) };
    // A headless project's tests build on the same package, so on the same
    // version: `generate` refuses two.
    const headless = std.mem.eql(u8, opts.backend, TESTS_BACKEND);
    if (headless) {
        if (opts.backend_version) |b| if (opts.tests_backend_version) |t| if (!std.mem.eql(u8, b, t))
            return .{ .problem = try arena.print("--backend-version={s} and --tests-backend-version={s} name two versions of labelle-{s}; a project uses one", .{ b, t, TESTS_BACKEND }) };
        opts.backend_version = opts.backend_version orelse opts.tests_backend_version;
        opts.tests_backend_version = opts.backend_version;
    }
    const wanted = [_]struct { name: []const u8, flag: []const u8, slot: *?[]const u8 }{
        .{ .name = opts.backend, .flag = "--backend-version", .slot = &opts.backend_version },
        .{ .name = TESTS_BACKEND, .flag = "--tests-backend-version", .slot = &opts.tests_backend_version },
    };
    for (wanted) |w| {
        if (w.slot.*) |given| {
            if (!config.isTagVersion(given)) return .{ .problem = try arena.print("{s}={s} is not a version (want X.Y.Z)", .{ w.flag, given }) };
            continue;
        }
        const repo = try officialRepo(arena, w.name);
        w.slot.* = lookup(arena, repo) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LookupFailed => return .{ .problem = try arena.print(
                "could not look up the latest release of {s} (no such backend, or no network). Pass the version yourself: --backend-version=X.Y.Z --tests-backend-version=X.Y.Z",
                .{repo},
            ) },
        };
        if (headless) opts.tests_backend_version = opts.backend_version;
    }
    return .ok;
}

/// Letters, digits, `-` and `_`: the value becomes part of a repo URL and a
/// ZON string.
fn isPlainName(name: []const u8) bool {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

fn fakeLatest(arena: std.mem.Allocator, repo: []const u8) latest_release.Error![]const u8 {
    if (std.mem.endsWith(u8, repo, "/labelle-bgfx")) return arena.dupe(u8, "0.62.0");
    if (std.mem.endsWith(u8, repo, "/labelle-null")) return arena.dupe(u8, "0.6.0");
    return error.LookupFailed;
}

fn offline(_: std.mem.Allocator, _: []const u8) latest_release.Error![]const u8 {
    return error.LookupFailed;
}

test "resolveBackends: the latest releases, a given version kept, offline asks for both (#1052)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    var opts: InitOptions = .{ .name = "g" };
    try std.testing.expect((try resolveBackends(a, &opts, fakeLatest)) == .ok);
    try std.testing.expectEqualStrings("0.62.0", opts.backend_version.?);
    try std.testing.expectEqualStrings("0.6.0", opts.tests_backend_version.?);

    var given: InitOptions = .{ .name = "g", .backend_version = "0.61.1", .tests_backend_version = "0.5.0" };
    try std.testing.expect((try resolveBackends(a, &given, offline)) == .ok);
    try std.testing.expectEqualStrings("0.61.1", given.backend_version.?);

    // Headless: one package, so one version, and one flag is enough offline.
    for ([_]InitOptions{
        .{ .name = "g", .backend = "null", .backend_version = "0.5.0" },
        .{ .name = "g", .backend = "null", .tests_backend_version = "0.5.0" },
    }) |headless| {
        var o = headless;
        try std.testing.expect((try resolveBackends(a, &o, offline)) == .ok);
        try std.testing.expectEqualStrings("0.5.0", o.backend_version.?);
        try std.testing.expectEqualStrings("0.5.0", o.tests_backend_version.?);
    }
    var looked_up: InitOptions = .{ .name = "g", .backend = "null" };
    try std.testing.expect((try resolveBackends(a, &looked_up, fakeLatest)) == .ok);
    try std.testing.expectEqualStrings("0.6.0", looked_up.tests_backend_version.?);
    var apart: InitOptions = .{ .name = "g", .backend = "null", .backend_version = "0.6.0", .tests_backend_version = "0.5.0" };
    try std.testing.expect((try resolveBackends(a, &apart, offline)) == .problem);

    var no_net: InitOptions = .{ .name = "g" };
    const p = (try resolveBackends(a, &no_net, offline)).problem;
    try std.testing.expect(std.mem.indexOf(u8, p, "--backend-version=X.Y.Z --tests-backend-version=X.Y.Z") != null);

    // Neither a typo nor a path reaches the lookup or the file as written.
    var typo: InitOptions = .{ .name = "g", .backend = "bgxf" };
    try std.testing.expect(std.mem.indexOf(u8, (try resolveBackends(a, &typo, fakeLatest)).problem, "labelle-bgxf") != null);
    for ([_][]const u8{ "", "../x", "a\"b", "a b" }) |bad| {
        var o: InitOptions = .{ .name = "g", .backend = bad };
        try std.testing.expect((try resolveBackends(a, &o, fakeLatest)) == .problem);
    }
    var bad_version: InitOptions = .{ .name = "g", .backend_version = "latest" };
    try std.testing.expect((try resolveBackends(a, &bad_version, fakeLatest)) == .problem);
}

/// Materialize a new project directory from `opts`. Exits the process
/// non-zero on a filesystem failure (the CLI propagates the exit code).
/// Split out from `cmdInit` so it can be unit-tested without building an
/// `Args.Iterator`.
pub fn scaffold(allocator: std.mem.Allocator, io: std.Io, opts: InitOptions) !void {
    const dir = opts.dir orelse opts.name;
    const cwd = std.Io.Dir.cwd();

    cwd.createDirPath(io, dir) catch |err| {
        std.log.err("labelle-assembler init: could not create '{s}': {s}", .{ dir, @errorName(err) });
        std.process.exit(1);
    };

    // Write project.labelle
    {
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        const w = &aw.writer;

        // Escape every value that lands inside a `"..."` ZON literal — a
        // name/path/version containing a quote or backslash would
        // otherwise produce an unparseable project.labelle. The backend
        // name and versions are checked by `resolveBackends`; `ecs` is an
        // enum tag, validated downstream.
        const name_z = try escapeZonString(allocator, opts.name);
        defer allocator.free(name_z);
        const core_z = try escapeZonString(allocator, opts.core_version);
        defer allocator.free(core_z);
        const engine_z = try escapeZonString(allocator, opts.engine_version);
        defer allocator.free(engine_z);
        const gfx_z = try escapeZonString(allocator, opts.gfx_version);
        defer allocator.free(gfx_z);
        const labelle_z = try escapeZonString(allocator, opts.labelle_version);
        defer allocator.free(labelle_z);
        const assembler_z = try escapeZonString(allocator, opts.assembler_version);
        defer allocator.free(assembler_z);

        try w.print(
            \\.{{
            \\    .name = "{s}",
            \\    .title = "{s}",
            \\    .width = 800,
            \\    .height = 600,
            \\    .target_fps = 60,
            \\    // The graphics backend, and the one `labelle test` builds on (a
            \\    // stub, so tests need no graphics libraries).
            \\    .backend_package = .{{ .name = "{s}", .repo = "github.com/labelle-toolkit/labelle-{s}", .version = "{s}" }},
            \\    .tests_backend_package = .{{ .name = "{s}", .repo = "github.com/labelle-toolkit/labelle-{s}", .version = "{s}" }},
            \\    // Logical Y-axis convention (RFC-Y-AXIS-CONVENTION). `.down` is
            \\    // the screen-native default for new projects (y=0 at the top,
            \\    // +Y down); use `.up` for the math-/platformer-natural bottom
            \\    // origin. This key is REQUIRED — an absent `.y_axis` is a hard
            \\    // build error during the convention transition.
            \\    .y_axis = .down,
            \\    .ecs = .{s},
            \\
        , .{ name_z, name_z, opts.backend, opts.backend, opts.backend_version.?, TESTS_BACKEND, TESTS_BACKEND, opts.tests_backend_version.?, opts.ecs });

        // GUI plugin reference (null = no GUI, or a plugin ref)
        if (opts.gui) |gui_path| {
            const gui_z = try escapeZonString(allocator, gui_path);
            defer allocator.free(gui_z);
            try w.print(
                \\    .gui = .{{ .path = "{s}" }},
                \\
            , .{gui_z});
        }

        try w.print(
            \\    .plugins = .{{}},
            \\    .layers = .{{
            \\        .{{ .name = "background", .order = 0, .space = .screen }},
            \\        .{{ .name = "world", .order = 1, .space = .world }},
            \\        .{{ .name = "ui", .order = 2, .space = .screen }},
            \\    }},
            \\    .core_version = "{s}",
            \\    .engine_version = "{s}",
            \\    .gfx_version = "{s}",
            \\    .labelle_version = "{s}",
            \\    .assembler_version = "{s}",
            \\}}
            \\
        , .{ core_z, engine_z, gfx_z, labelle_z, assembler_z });

        const path = try std.fs.path.join(allocator, &.{ dir, "project.labelle" });
        defer allocator.free(path);
        cwd.writeFile(io, .{
            .sub_path = path,
            .data = aw.written(),
            .flags = .{ .exclusive = true },
        }) catch |err| {
            std.log.err("labelle-assembler init: could not write '{s}': {s}", .{ path, @errorName(err) });
            std.process.exit(1);
        };
    }

    // Create starter directories
    const dirs = [_][]const u8{ "scripts", "scenes", "prefabs", "assets", "components", "hooks" };
    for (dirs) |subdir| {
        const path = try std.fs.path.join(allocator, &.{ dir, subdir });
        defer allocator.free(path);
        cwd.createDirPath(io, path) catch {};
    }

    // Write a starter scene.
    //
    // NOTE: The assembler scans `scenes/` for `.jsonc` files only — the
    // legacy `.zon` extension is silently ignored, so a freshly scaffolded
    // project with `main.zon` would build but render nothing (see #204).
    // Keep this in JSONC to match what the assembler actually loads.
    //
    // FORMAT: emit flat-form unified shape from day one (RFC #594 / engine
    // #592). Top-level `"children"` — no `"root":` wrapper, no legacy
    // `"entities"` key, no `"components"` on prefab refs (use
    // `"overrides"`). The loader still dual-accepts the old shape, but new
    // projects scaffold clean so `labelle audit unification` reports zero
    // findings out of the box.
    {
        const path = try std.fs.path.join(allocator, &.{ dir, "scenes", "main.jsonc" });
        defer allocator.free(path);
        cwd.writeFile(io, .{
            .sub_path = path,
            .data =
            \\{
            \\    "name": "main",
            \\    "children": []
            \\}
            \\
            ,
            .flags = .{ .exclusive = true },
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                std.log.err("labelle-assembler init: could not write '{s}': {s}", .{ path, @errorName(err) });
                std.process.exit(1);
            },
        };
    }

    // Write .gitignore
    {
        const path = try std.fs.path.join(allocator, &.{ dir, ".gitignore" });
        defer allocator.free(path);
        cwd.writeFile(io, .{
            .sub_path = path,
            .data = ".labelle/\n",
            .flags = .{ .exclusive = true },
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                std.log.err("labelle-assembler init: could not write '{s}': {s}", .{ path, @errorName(err) });
                std.process.exit(1);
            },
        };
    }

    std.log.info("labelle-assembler: created project '{s}' in {s}/", .{ opts.name, dir });
    std.log.info("  next: cd {s} && labelle run", .{dir});
}

// ─── Tests ─────────────────────────────────────────────────────────────
//
// Regression guard for #204: the assembler scans `scenes/` for `.jsonc`
// only, so scaffolding a `.zon` scene produced an empty game. The CLI's
// old test for this moved here with the command itself.

test "scaffold writes scenes/main.jsonc (not .zon) — #204 regression" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = config.globalIo();

    // scaffold resolves paths relative to cwd, so we pass an absolute path
    // as the target dir. Materialize a subdir first so we can realpath it.
    try tmp.dir.createDirPath(io, "init-204");
    const project_dir = try tmp.dir.realPathFileAlloc(io, "init-204", alloc);
    defer alloc.free(project_dir);

    try scaffold(alloc, io, .{ .backend_version = "0.62.0", .tests_backend_version = "0.6.0", .name = "init-204", .dir = project_dir });

    // Confirm scenes/main.jsonc exists and starts with `{` (JSONC, not ZON).
    const scene_bytes = try tmp.dir.readFileAlloc(
        io,
        "init-204/scenes/main.jsonc",
        alloc,
        .limited(4096),
    );
    defer alloc.free(scene_bytes);
    try std.testing.expect(scene_bytes.len > 0);
    try std.testing.expectEqual(@as(u8, '{'), scene_bytes[0]);

    // And scenes/main.zon must NOT exist (would silently shadow the real scene).
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "init-204/scenes/main.zon", .{}),
    );
}

test "scaffold writes a project.labelle with the requested fields" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = config.globalIo();

    try tmp.dir.createDirPath(io, "init-fields");
    const project_dir = try tmp.dir.realPathFileAlloc(io, "init-fields", alloc);
    defer alloc.free(project_dir);

    try scaffold(alloc, io, .{
        .name = "init-fields",
        .dir = project_dir,
        .backend = "bgfx",
        .backend_version = "0.62.0",
        .tests_backend_version = "0.6.0",
        .ecs = "zflecs",
    });

    const labelle = try tmp.dir.readFileAlloc(
        io,
        "init-fields/project.labelle",
        alloc,
        .limited(4096),
    );
    defer alloc.free(labelle);

    try std.testing.expect(std.mem.indexOf(u8, labelle, ".name = \"init-fields\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, labelle, ".backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.62.0\" }") != null);
    try std.testing.expect(std.mem.indexOf(u8, labelle, ".ecs = .zflecs") != null);
    try std.testing.expect(std.mem.indexOf(u8, labelle, ".assembler_version = ") != null);
    // RFC-Y-AXIS-CONVENTION (#370): a scaffolded project pins the explicit
    // screen-native default so it satisfies the unset-`.y_axis` build guard.
    try std.testing.expect(std.mem.indexOf(u8, labelle, ".y_axis = .down,") != null);
}

test "scaffold pins real fetchable framework versions — #159 regression" {
    // A freshly scaffolded project.labelle must pin semver-shaped, fetchable
    // versions. Scaffolding "dev" (or any non-numeric string) made the fetch
    // synthesize a bogus `vdev` git ref and fail. Guard against a regression
    // back to "dev" defaults.
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = config.globalIo();

    try tmp.dir.createDirPath(io, "init-159");
    const project_dir = try tmp.dir.realPathFileAlloc(io, "init-159", alloc);
    defer alloc.free(project_dir);

    try scaffold(alloc, io, .{ .backend_version = "0.62.0", .tests_backend_version = "0.6.0", .name = "init-159", .dir = project_dir });

    const labelle = try tmp.dir.readFileAlloc(
        io,
        "init-159/project.labelle",
        alloc,
        .limited(4096),
    );
    defer alloc.free(labelle);

    // Parse it back and confirm each scaffolded framework version satisfies
    // the proper semver shape via config.isSemverVersion (digits-and-dots
    // with at least one dot) — i.e. it maps to a real `v<x.y.z>` release tag
    // rather than a bogus ref like `vdev`. Asserting the full semver shape
    // (not merely "starts with a digit") stops a stale non-semver default
    // from slipping through.
    const src = try alloc.dupeSentinel(u8, labelle, 0);
    defer alloc.free(src);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const cfg = try zon_owned.fromSliceAlloc(config.ProjectConfig, arena.allocator(), src, null, .{});
    try std.testing.expect(config.isSemverVersion(cfg.core_version));
    try std.testing.expect(config.isSemverVersion(cfg.engine_version));
    try std.testing.expect(config.isSemverVersion(cfg.gfx_version));
}

test "scaffold emits flat-form scenes — RFC #594 / engine #592 regression" {
    // Lock in "new projects start clean" for the v2.0 unified-format
    // foundation. The four legacy patterns `labelle audit unification`
    // flags are:
    //   1. top-level `"entities"` key   (legacy_entities)
    //   2. top-level `"root":` wrapper  (legacy_root_wrapper)
    //   3. `"components"` on a prefab ref (legacy_components_on_ref)
    //   4. legacy `"assets":` array      (legacy_assets)
    //
    // None of these may appear in a freshly scaffolded scene. This is the
    // load-bearing guard for the assertion in PR engine#594 phase 2: a
    // fresh `labelle init` produces an audit-clean tree.
    //
    // Detection here mirrors audit.zig's surface checks — top-level key
    // names parsed out of the scaffolded JSONC. The audit binary itself
    // lives in labelle-cli; we can't link it in here, but the shape it
    // looks for is small enough to assert directly.
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = config.globalIo();

    try tmp.dir.createDirPath(io, "init-flat");
    const project_dir = try tmp.dir.realPathFileAlloc(io, "init-flat", alloc);
    defer alloc.free(project_dir);

    try scaffold(alloc, io, .{ .backend_version = "0.62.0", .tests_backend_version = "0.6.0", .name = "init-flat", .dir = project_dir });

    const scene = try tmp.dir.readFileAlloc(
        io,
        "init-flat/scenes/main.jsonc",
        alloc,
        .limited(4096),
    );
    defer alloc.free(scene);

    // Positive: flat-form must use top-level "children".
    try std.testing.expect(std.mem.indexOf(u8, scene, "\"children\"") != null);

    // Negative: none of the four legacy patterns may appear.
    try std.testing.expect(std.mem.indexOf(u8, scene, "\"entities\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, scene, "\"root\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, scene, "\"components\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, scene, "\"assets\"") == null);
}

test "scaffold writes a parseable project.labelle for a name with a quote" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = config.globalIo();

    try tmp.dir.createDirPath(io, "init-escape");
    const project_dir = try tmp.dir.realPathFileAlloc(io, "init-escape", alloc);
    defer alloc.free(project_dir);

    // A name containing both a double quote and a backslash — verbatim
    // interpolation would produce an unparseable project.labelle.
    try scaffold(alloc, io, .{
        .backend_version = "0.62.0",
        .tests_backend_version = "0.6.0",
        .name = "ev\"il\\game",
        .dir = project_dir,
        .core_version = "1.0\"0",
    });

    const labelle = try tmp.dir.readFileAlloc(
        io,
        "init-escape/project.labelle",
        alloc,
        .limited(4096),
    );
    defer alloc.free(labelle);

    // The escaped form must be present...
    try std.testing.expect(std.mem.indexOf(u8, labelle, "ev\\\"il\\\\game") != null);
    try std.testing.expect(std.mem.indexOf(u8, labelle, "1.0\\\"0") != null);

    // ...and the file must still parse as ZON.
    const src = try alloc.dupeSentinel(u8, labelle, 0);
    defer alloc.free(src);
    // Parse into an arena: ProjectConfig carries comptime-default slice
    // fields (e.g. `.layers`) that zon_owned.free would choke on.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const cfg = try zon_owned.fromSliceAlloc(config.ProjectConfig, arena.allocator(), src, null, .{});
    try std.testing.expectEqualStrings("ev\"il\\game", cfg.name);
    try std.testing.expectEqualStrings("1.0\"0", cfg.core_version);
}

// ── default backend: desktop + bgfx (2026-09-27) ─────────────────────

/// A `parseArgs` iterator over a fixed argv slice.
const SliceArgs = struct {
    items: []const []const u8,
    i: usize = 0,
    fn next(self: *SliceArgs) ?[]const u8 {
        if (self.i >= self.items.len) return null;
        defer self.i += 1;
        return self.items[self.i];
    }
};

fn parseSlice(argv: []const []const u8) ParseResult {
    var it: SliceArgs = .{ .items = argv };
    return parseArgs(&it);
}

test "init with no --backend parses to bgfx; --backend=sdl parses to sdl" {
    // The mechanism: the PARSED options carry the backend, through the same
    // `parseArgs` `cmdInit` runs — not just the struct field default.
    const bare = parseSlice(&.{"foo"});
    try std.testing.expect(bare == .opts);
    try std.testing.expectEqualStrings("bgfx", bare.opts.backend);
    try std.testing.expectEqualStrings("foo", bare.opts.name);
    try std.testing.expect(bare.opts.dir == null);

    const explicit = parseSlice(&.{ "foo", "--backend=sdl", "dir" });
    try std.testing.expect(explicit == .opts);
    try std.testing.expectEqualStrings("sdl", explicit.opts.backend);
    try std.testing.expectEqualStrings("dir", explicit.opts.dir.?);

    // The help text advertises the same default.
    try std.testing.expect(std.mem.indexOf(u8, init_usage, "(default " ++ DEFAULT_BACKEND ++ ")") != null);
}

test "parseArgs reports help, unknown flags, stray args and a missing name" {
    try std.testing.expect(parseSlice(&.{"--help"}) == .help);
    try std.testing.expect(parseSlice(&.{ "foo", "-h" }) == .help);
    try std.testing.expectEqualStrings("--bogus", parseSlice(&.{ "foo", "--bogus" }).unknown_flag);
    try std.testing.expectEqualStrings("c", parseSlice(&.{ "a", "b", "c" }).unexpected_argument);
    try std.testing.expect(parseSlice(&.{}) == .missing_name);
    try std.testing.expect(parseSlice(&.{"--backend=bgfx"}) == .missing_name);
}

test "parseArgs: --backend-version and --tests-backend-version (#1052)" {
    const o = parseSlice(&.{ "foo", "--backend-version=0.61.1", "--tests-backend-version=0.5.0" }).opts;
    try std.testing.expectEqualStrings("0.61.1", o.backend_version.?);
    try std.testing.expectEqualStrings("0.5.0", o.tests_backend_version.?);
    try std.testing.expect(parseSlice(&.{"foo"}).opts.backend_version == null);
}

test "the default core/engine/gfx pins are coherent" {
    const bare = parseSlice(&.{"foo"}).opts;
    try std.testing.expectEqual(@as(?TrioViolation, null), try trioFloorViolation(bare.core_version, bare.engine_version, bare.gfx_version));
}

test "scaffold with the default options names both backends (golden)" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = config.globalIo();

    try tmp.dir.createDirPath(io, "init-default");
    const project_dir = try tmp.dir.realPathFileAlloc(io, "init-default", alloc);
    defer alloc.free(project_dir);

    var opts = parseSlice(&.{ "init-default", "--backend-version=0.62.0", "--tests-backend-version=0.6.0" }).opts;
    opts.dir = project_dir;
    try scaffold(alloc, io, opts);

    const labelle = try tmp.dir.readFileAlloc(io, "init-default/project.labelle", alloc, .limited(4096));
    defer alloc.free(labelle);

    // Golden: the whole scaffolded project.labelle. Versions come from this
    // build's pins so a release stamp does not break it; everything else is
    // byte-exact. Desktop + bgfx: no provider (web/android).
    const expected = try alloc.print(
        \\.{{
        \\    .name = "init-default",
        \\    .title = "init-default",
        \\    .width = 800,
        \\    .height = 600,
        \\    .target_fps = 60,
        \\    // The graphics backend, and the one `labelle test` builds on (a
        \\    // stub, so tests need no graphics libraries).
        \\    .backend_package = .{{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.62.0" }},
        \\    .tests_backend_package = .{{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.6.0" }},
        \\    // Logical Y-axis convention (RFC-Y-AXIS-CONVENTION). `.down` is
        \\    // the screen-native default for new projects (y=0 at the top,
        \\    // +Y down); use `.up` for the math-/platformer-natural bottom
        \\    // origin. This key is REQUIRED — an absent `.y_axis` is a hard
        \\    // build error during the convention transition.
        \\    .y_axis = .down,
        \\    .ecs = .zig_ecs,
        \\    .plugins = .{{}},
        \\    .layers = .{{
        \\        .{{ .name = "background", .order = 0, .space = .screen }},
        \\        .{{ .name = "world", .order = 1, .space = .world }},
        \\        .{{ .name = "ui", .order = 2, .space = .screen }},
        \\    }},
        \\    .core_version = "{s}",
        \\    .engine_version = "{s}",
        \\    .gfx_version = "{s}",
        \\    .labelle_version = "{s}",
        \\    .assembler_version = "{s}",
        \\}}
        \\
    , .{ gen.CORE_VERSION, gen.ENGINE_VERSION, gen.GFX_VERSION, gen.CLI_VERSION, gen.ASSEMBLER_VERSION });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, labelle);

    // And it parses back, through the same checks every command runs.
    const src = try alloc.dupeSentinel(u8, labelle, 0);
    defer alloc.free(src);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const cfg = try zon_owned.fromSliceAlloc(config.ProjectConfig, arena.allocator(), src, null, .{});
    try std.testing.expectEqualStrings("bgfx", cfg.backendName());
    try std.testing.expectEqualStrings("null", cfg.tests_backend_package.?.name);
    try @import("removed_backend_key.zig").check(alloc, src);
}

test "scaffold with --backend=sdl names labelle-sdl" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = config.globalIo();

    try tmp.dir.createDirPath(io, "init-sdl");
    const project_dir = try tmp.dir.realPathFileAlloc(io, "init-sdl", alloc);
    defer alloc.free(project_dir);

    var opts = parseSlice(&.{ "init-sdl", "--backend=sdl", "--backend-version=9.9.9", "--tests-backend-version=0.6.0" }).opts;
    opts.dir = project_dir;
    try scaffold(alloc, io, opts);

    const labelle = try tmp.dir.readFileAlloc(io, "init-sdl/project.labelle", alloc, .limited(4096));
    defer alloc.free(labelle);

    const src = try alloc.dupeSentinel(u8, labelle, 0);
    defer alloc.free(src);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const cfg = try zon_owned.fromSliceAlloc(config.ProjectConfig, arena.allocator(), src, null, .{});
    try std.testing.expectEqualStrings("github.com/labelle-toolkit/labelle-sdl", cfg.backend_package.repo);
    try std.testing.expect(std.mem.indexOf(u8, labelle, ".backend_package = .{ .name = \"sdl\", .repo = \"github.com/labelle-toolkit/labelle-sdl\", .version = \"9.9.9\" },") != null);
}
