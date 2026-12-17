//! labelle-assembler — standalone binary entry point.
//!
//! Phase 1 of the assembler split (RFC #122 / PR #123). This binary
//! coexists with the in-process generator that the `labelle` CLI imports
//! as a Zig module via `b.dependency("generator", .{})`. Adding it here
//! is purely additive — no existing code path changes.
//!
//! The binary exposes a subprocess protocol the CLI launcher will adopt
//! in Phase 2 (opt-in via `LABELLE_ASSEMBLER` env var) and Phase 3
//! (project-pinned `assembler_version` in `project.labelle`).
//!
//! Cache: `generate` reads the local package cache (engine/core/gfx
//! packages where the generator expects them). The binary now owns cache
//! management itself via the `install`/`clean`/`upgrade` subcommands —
//! run `install` before `generate`, or let the `labelle` CLI orchestrate
//! it. Running the binary directly is intended for testing the
//! CLI ↔ assembler boundary and for power users who manage their own
//! cache.

const std = @import("std");
const gen = @import("root.zig");
const cache_cmd = @import("cache_cmd.zig");
const init_cmd = @import("init_cmd.zig");
const check_cmd = @import("check_cmd.zig");
const add_cmd = @import("add_cmd.zig");
const routes_cmd = @import("routes_cmd.zig");
const describe_cmd = @import("describe_cmd.zig");

/// Wire protocol version for CLI ↔ assembler subprocess communication.
/// Bump when the command surface or output format changes in a way the
/// CLI launcher needs to detect. The launcher reads this via
/// `labelle-assembler --protocol-version` before invoking any subcommand.
///
/// v2 (#217 phase 1): added the `install`, `clean`, `upgrade` cache
/// subcommands. The CLI delegates cache management to the binary instead
/// of running the in-process generator's cache helpers.
///
/// v3 (#217 phase 3): added the `init` subcommand. The CLI delegates
/// new-project scaffolding to the binary instead of its in-process
/// `cmdInit`.
///
/// v5 (labelle-cli#270): added the `check` subcommand — the Packs
/// enforcement lint (RFC §6). Additive; the CLI's `labelle check` delegates
/// to it. The CLI still only *requires* protocol >= 3 (older binaries just
/// lack `check`), so this bump is informational.
/// v4 (Packs #271): added the `add` subcommand (`add pack <name>` /
/// `add feature <kind> <name>`). The CLI delegates pack/feature-unit
/// scaffolding to the binary.
///
/// v6 (labelle-assembler#724): added the `routes` subcommand — the hook
/// event-route inspector, human-readable and `labelle.hook-routes/v1`
/// JSON. Additive: it reads the `.labelle/hook_routes.json` sidecar that
/// the same bump makes `generate` write, so an older CLI driving a newer
/// binary is unaffected and a newer CLI can probe for the subcommand by
/// requiring protocol >= 6.
///
/// v7 (labelle-cli#471 D1): added the `describe` subcommand — the
/// backend/target facts of a project (target dir, resolved backend package,
/// asset format, support), human-readable and `labelle.describe/v1` JSON —
/// and `generate --target <name>`, an alias for `--platform`. Additive: an
/// older CLI never calls either, and a newer CLI probes for them by
/// requiring protocol >= 7 and falls back to its own tables below that.
/// Same (still unreleased) protocol, RFC #471 D2: `upgrade backend
/// [version]` bumps the backend provider pin against the version floors.
/// The CLI's `upgrade all` delegates to it at protocol >= 7.
///
/// v8 (labelle-assembler#984): `generate --astc-block <atlas>=<block>`, and
/// the ASTC swap looks for `<stem>.<block>.astc` before `<stem>.astc`.
/// Additive: an older CLI never passes the flag and writes `<stem>.astc`,
/// which is still found. A CLI that writes per-block names (labelle-cli#401)
/// or passes the flag requires protocol >= 8.
///
/// v9 (labelle-assembler#992): the ASTC block rule reads `.texture_caps` from
/// `backend.manifest.v2.zon` when that file declares the section, else from
/// `backend.manifest.zon`. Additive for every backend released so far (none
/// declares the section in its v2 manifest). A CLI that reads the v2 section
/// (labelle-cli#592) requires protocol >= 9 to do so, or it would encode a
/// block this assembler does not look for.
pub const PROTOCOL_VERSION: u32 = 9;

const usage =
    \\labelle-assembler — code generator for the labelle game toolkit
    \\
    \\Usage:
    \\  labelle-assembler --protocol-version
    \\  labelle-assembler --help
    \\  labelle-assembler generate --project-root <path> [options]
    \\  labelle-assembler install [--project-root <path>] [pkg [version]]
    \\  labelle-assembler clean [--dry-run] [--force] [--project-root <path>]
    \\  labelle-assembler upgrade --project-root <path> [pkg [version]]
    \\  labelle-assembler init <name> [dir] [options]
    \\  labelle-assembler check --project-root <path>
    \\  labelle-assembler add pack <name>
    \\  labelle-assembler add feature <kind> <name>
    \\  labelle-assembler routes --project-root <path> [--json] [--event <tag>] [--receiver <id>]
    \\  labelle-assembler describe --project-root <path> --target <name> [--json]
    \\
    \\Subcommands:
    \\  generate    Materialize .labelle/<target>/ from project.labelle
    \\  install     Fetch packages into the local cache
    \\  clean       Prune unused cached package versions
    \\  upgrade     Bump version fields in project.labelle (`upgrade backend
    \\              [version]` bumps the backend provider pin)
    \\  init        Scaffold a new project directory
    \\  check       Lint packs for §6 convention violations (Packs RFC)
    \\  add         Scaffold a pack or a feature-unit (need/role/status)
    \\  routes      Inspect generated hook event routes (reads the sidecar
    \\              `generate` writes; run `generate` first)
    \\  describe    Backend/target facts: target dir, backend package, asset
    \\              format, support (offline; nothing fetched or generated)
    \\
    \\Generate options:
    \\  --project-root <path>   Path to game project (containing project.labelle)
    \\  --scene <name>          Override the initial prefab from project.labelle
    \\  --platform <name>       Override target platform (desktop, wasm, android)
    \\  --target <name>         Alias for --platform (the CLI's target name)
    \\  --backend <name>        Override graphics backend (sdl, bgfx, wgpu)
    \\  --astc-block <atlas>=<block>
    \\                          The ASTC block size `labelle astc` encoded <atlas>
    \\                          at, when it differs from the backend's choice
    \\                          (4x4, 5x5, 6x6, 8x8, 10x10, 12x12). Repeatable.
    \\  --wasm-threads          Threaded wasm build (Emscripten pthreads, labelle-web#24);
    \\                          equivalent to LABELLE_WASM_THREADS=1. Wasm-only —
    \\                          ignored on every other platform. Serve the result
    \\                          cross-origin isolated (COOP/COEP).
    \\
    \\Notes:
    \\  `generate` reads the local package cache; run `install` first (or
    \\  let the `labelle` CLI do it) to populate it. The `install`, `clean`,
    \\  and `upgrade` subcommands manage that cache directly.
    \\
    \\See: https://github.com/labelle-toolkit/labelle-assembler
    \\
;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    gen.initGlobalIo(init.minimal);

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.skip(); // program name

    const first = args.next() orelse {
        writeStderr(io, usage);
        std.process.exit(2);
    };

    if (std.mem.eql(u8, first, "--protocol-version")) {
        // Protocol version goes to stdout so callers can capture it via
        // a normal pipe. Everything else goes to stderr.
        const stdout = std.Io.File.stdout();
        var buf: [16]u8 = undefined;
        const msg = try std.mem.print(&buf, "{d}\n", .{PROTOCOL_VERSION});
        try stdout.writeStreamingAll(io, msg);
        return;
    }

    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "help")) {
        writeStderr(io, usage);
        return;
    }

    if (std.mem.eql(u8, first, "generate")) {
        try cmdGenerate(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "install")) {
        try cache_cmd.cmdInstall(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "clean")) {
        try cache_cmd.cmdClean(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "upgrade")) {
        try cache_cmd.cmdUpgrade(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "init")) {
        try init_cmd.cmdInit(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "check")) {
        try check_cmd.cmdCheck(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "add")) {
        try add_cmd.cmdAdd(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "routes")) {
        try routes_cmd.cmdRoutes(allocator, io, &args);
        return;
    }

    if (std.mem.eql(u8, first, "describe")) {
        try describe_cmd.cmdDescribe(allocator, io, &args);
        return;
    }

    std.log.err("labelle-assembler: unknown subcommand '{s}'", .{first});
    writeStderr(io, "\n" ++ usage);
    std.process.exit(2);
}

/// Write directly to stderr without a level prefix. Used for the usage
/// banner — `std.log.*` would prepend `info:`/`error:`, and `std.debug.print`
/// is intended for development-time printf debugging, not production output.
fn writeStderr(io: std.Io, msg: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
}

fn cmdGenerate(allocator: std.mem.Allocator, io: std.Io, args: *std.process.Args.Iterator) !void {
    var project_root: ?[]const u8 = null;
    var scene_override: ?[]const u8 = null;
    var platform_override: ?gen.Platform = null;
    var backend_override: ?gen.Backend = null;
    // `--target` (RFC labelle-cli#471 §3) is a string: it is mapped onto the
    // internal Platform enum only after the project is read, so an unknown
    // name can be reported against the backend it resolved to.
    var target_override: ?[]const u8 = null;
    var wasm_threads = false;
    // `--astc-block <atlas>=<block>`, repeatable (labelle-assembler#984).
    var astc_overrides: std.ArrayList(gen.astc_block.Override) = .empty;
    defer astc_overrides.deinit(allocator);

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--project-root")) {
            project_root = args.next() orelse {
                std.log.err("labelle-assembler: --project-root requires a value", .{});
                std.process.exit(2);
            };
        } else if (std.mem.startsWith(u8, arg, "--project-root=")) {
            project_root = arg["--project-root=".len..];
        } else if (std.mem.eql(u8, arg, "--astc-block") or std.mem.startsWith(u8, arg, "--astc-block=")) {
            const val = if (arg.len > "--astc-block".len) arg["--astc-block=".len..] else args.next() orelse {
                std.log.err("labelle-assembler: --astc-block requires a value (<atlas>=<block>)", .{});
                std.process.exit(2);
            };
            const o = gen.astc_block.parseOverride(val) orelse {
                std.log.err("labelle-assembler: --astc-block '{s}': expected <atlas>=<block>, with <block> one of 4x4, 5x5, 6x6, 8x8, 10x10, 12x12", .{val});
                std.process.exit(2);
            };
            try astc_overrides.append(allocator, o);
        } else if (std.mem.eql(u8, arg, "--scene")) {
            scene_override = args.next() orelse {
                std.log.err("labelle-assembler: --scene requires a value", .{});
                std.process.exit(2);
            };
        } else if (std.mem.startsWith(u8, arg, "--scene=")) {
            scene_override = arg["--scene=".len..];
        } else if (std.mem.eql(u8, arg, "--platform")) {
            const val = args.next() orelse {
                std.log.err("labelle-assembler: --platform requires a value", .{});
                std.process.exit(2);
            };
            platform_override = parsePlatform(val) orelse std.process.exit(2);
        } else if (std.mem.startsWith(u8, arg, "--platform=")) {
            platform_override = parsePlatform(arg["--platform=".len..]) orelse std.process.exit(2);
        } else if (std.mem.eql(u8, arg, "--target")) {
            target_override = args.next() orelse {
                std.log.err("labelle-assembler: --target requires a value", .{});
                std.process.exit(2);
            };
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            target_override = arg["--target=".len..];
        } else if (std.mem.eql(u8, arg, "--backend")) {
            const val = args.next() orelse {
                std.log.err("labelle-assembler: --backend requires a value", .{});
                std.process.exit(2);
            };
            backend_override = parseBackend(val) orelse std.process.exit(2);
        } else if (std.mem.startsWith(u8, arg, "--backend=")) {
            backend_override = parseBackend(arg["--backend=".len..]) orelse std.process.exit(2);
        } else if (std.mem.eql(u8, arg, gen.removed_studio.flag)) {
            // labelle-studio's Play mode build, removed (labelle-assembler#916).
            std.log.err("labelle-assembler generate: {s}: {s}", .{ arg, gen.removed_studio.hint });
            std.process.exit(2);
        } else if (std.mem.eql(u8, arg, "--wasm-threads")) {
            // Threaded web build (labelle-web#24). The provider's activation
            // path is LABELLE_WASM_THREADS=1; this is the direct spelling.
            // `generate` normalizes it off for non-wasm platforms.
            wasm_threads = true;
        } else {
            std.log.err("labelle-assembler generate: unknown flag '{s}'", .{arg});
            std.process.exit(2);
        }
    }

    const root = project_root orelse {
        std.log.err("labelle-assembler generate: --project-root is required", .{});
        std.process.exit(2);
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var cfg = readProjectConfig(arena_alloc, io, root, .{ .target_from_command_line = targetFromCommandLine(platform_override, target_override) }) catch |err| {
        std.log.err("labelle-assembler: failed to read project.labelle in '{s}': {s}", .{ root, @errorName(err) });
        std.process.exit(1);
    };

    cfg.normalizeInitialPrefab();
    if (scene_override) |s| cfg.initial_prefab = s;
    if (platform_override) |p| cfg.platform = p;
    if (backend_override) |b| cfg.backend = b;
    if (target_override) |t| {
        const p = targetToPlatform(cfg, t) orelse std.process.exit(2);
        if (platform_override) |explicit| {
            if (explicit != p) {
                std.log.err("labelle-assembler: --target '{s}' contradicts --platform '{s}'", .{ t, @tagName(explicit) });
                std.process.exit(2);
            }
        }
        cfg.platform = p;
    }
    if (wasm_threads) cfg.wasm_threads = true;

    // Resolve GUI plugin (reads gui.labelle manifest from plugin directory)
    // and populates cfg.resolved_gui. Must run before gen.generate so the
    // generated build.zig/zon and main.zig include the GUI module wiring.
    gen.resolveGuiPlugin(arena_alloc, &cfg, root) catch |err| {
        std.log.err("labelle-assembler: failed to resolve GUI plugin: {s}", .{@errorName(err)});
        std.process.exit(1);
    };

    const output_dir = try std.fs.path.join(allocator, &.{ root, ".labelle" });
    defer allocator.free(output_dir);

    gen.generate(allocator, cfg, output_dir, root, .{ .astc_block_overrides = astc_overrides.items }) catch |err| {
        std.log.err("labelle-assembler: generate failed: {s}", .{@errorName(err)});
        std.process.exit(1);
    };

    const target_name = try allocator.print("{s}_{s}", .{ cfg.backendName(), @tagName(cfg.platform) });
    defer allocator.free(target_name);
    std.log.info("labelle-assembler: generated .labelle/{s}/", .{target_name});

    // Issue #83: also emit a backend-agnostic test target at .labelle/tests/.
    // Uses the null backend so `zig build test` works on any host without
    // pulling in the chosen backend's native libs (X11/GL/Cocoa/etc.).
    gen.generateTestsTarget(allocator, cfg, output_dir, root) catch |err| {
        std.log.err("labelle-assembler: tests target generate failed: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
    std.log.info("labelle-assembler: generated .labelle/tests/", .{});

    // NOTE: build.zig.zon's `.fingerprint` field is left at the placeholder
    // value emitted by the generator template. The CLI patches it via a
    // post-generate `runner.fixFingerprint` pass that runs `zig build`,
    // parses Zig's "use this value: 0x..." error from stderr, and rewrites
    // the field. Until Phase 2 wires the launcher to do that post-step
    // around the subprocess invocation, callers of this binary must run
    // an equivalent fixFingerprint pass before `zig build` will succeed
    // against the generated tree. Tracked for follow-up.
}

/// Comptime-built " name1 name2 ..." string for an enum's fields. Folds
/// to a single string literal in the binary; the `comptime blk:` form
/// (rather than a comptime-only function body) is what lets a runtime
/// caller obtain the value as if it were a string literal.
fn enumFieldList(comptime E: type) []const u8 {
    return comptime blk: {
        var out: []const u8 = "";
        for (@typeInfo(E).@"enum".field_names) |name| out = out ++ " " ++ name;
        break :blk out;
    };
}

/// Parse a --platform value into the Platform enum, or log an error
/// listing accepted values and return null. Caller is expected to exit
/// with code 2 on null.
fn parsePlatform(val: []const u8) ?gen.Platform {
    if (std.meta.stringToEnum(gen.Platform, val)) |p| return p;
    if (logRemovedTarget(val)) return null;
    std.log.err("labelle-assembler: unknown platform '{s}'\n  expected one of:{s}", .{ val, enumFieldList(gen.Platform) });
    return null;
}

/// Whether the command line named the target, by either spelling. This is
/// what makes a `.platform` key in project.labelle "overridden for this run",
/// the one case `target_keys` warns about it (RFC labelle-cli#471 P1).
fn targetFromCommandLine(platform_override: ?gen.Platform, target_override: ?[]const u8) bool {
    return platform_override != null or target_override != null;
}

test "targetFromCommandLine: --platform or --target (either, or both) counts; neither does not" {
    try std.testing.expect(!targetFromCommandLine(null, null));
    try std.testing.expect(targetFromCommandLine(.android, null));
    try std.testing.expect(targetFromCommandLine(null, "android"));
    try std.testing.expect(targetFromCommandLine(.wasm, "wasm"));
    // And that flag is what turns the `.platform` warning on.
    const src: [:0]const u8 = ".{ .name = \"g\", .platform = .android }";
    const off = try gen.target_keys.findings(std.testing.allocator, src, .{ .target_from_command_line = targetFromCommandLine(null, null) });
    defer gen.target_keys.freeFindings(std.testing.allocator, off);
    try std.testing.expectEqual(@as(usize, 0), off.len);
    const on = try gen.target_keys.findings(std.testing.allocator, src, .{ .target_from_command_line = targetFromCommandLine(null, "android") });
    defer gen.target_keys.freeFindings(std.testing.allocator, on);
    try std.testing.expectEqual(@as(usize, 1), on.len);
}

/// Map a `--target` name onto the internal Platform enum (the only targets
/// the codegen knows today; string-keyed targets are AS5). On an unknown
/// name, log an error naming the resolved backend and the target, and
/// return null. Caller is expected to exit with code 2 on null.
fn targetToPlatform(cfg: gen.ProjectConfig, target: []const u8) ?gen.Platform {
    if (gen.describe.parseTarget(target)) |p| return p;
    if (logRemovedTarget(target)) return null;
    std.log.err("labelle-assembler: backend '{s}' has no target '{s}'\n  this assembler generates for:{s}", .{ cfg.backendName(), target, gen.describe.target_list });
    return null;
}

/// Log the "removed" error for a `--platform` / `--target` value that names
/// a removed target (`ios`, labelle-assembler#951) and return true; false
/// when `name` names none.
fn logRemovedTarget(name: []const u8) bool {
    const r = gen.removed_targets.lookup(name) orelse return false;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    gen.removed_targets.writeReason(&w, r) catch {};
    std.log.err("labelle-assembler: {s}", .{w.buffered()});
    return true;
}

/// Parse a --backend value into the Backend enum, or log an error
/// listing accepted values and return null. Caller is expected to exit
/// with code 2 on null.
fn parseBackend(val: []const u8) ?gen.Backend {
    if (std.meta.stringToEnum(gen.Backend, val)) |b| return b;
    if (gen.removed_backends.lookup(val)) |r| {
        std.log.err("labelle-assembler: the {s} backend was removed from labelle ({s}); use another backend, e.g. --backend {s}", .{ r.name, r.issue, r.replacement });
        return null;
    }
    std.log.err("labelle-assembler: unknown backend '{s}'\n  expected one of:{s}", .{ val, enumFieldList(gen.Backend) });
    return null;
}

/// Inline copy of `cli/config.zig:readProjectConfig`. Lives here so the
/// assembler binary doesn't pull in CLI-side modules. The CLI's version
/// will route through this binary in Phase 2; this duplication is
/// intentional and temporary.
fn readProjectConfig(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8, warn_opts: gen.target_keys.Options) !gen.ProjectConfig {
    @setEvalBranchQuota(10000);
    const labelle_path = try std.fs.path.join(allocator, &.{ project_dir, "project.labelle" });
    defer allocator.free(labelle_path);

    const source_raw = try std.Io.Dir.cwd().readFileAlloc(io, labelle_path, allocator, .limited(1024 * 1024));
    defer allocator.free(source_raw);

    const source = try allocator.dupeSentinel(u8, source_raw, 0);
    // Deprecated / ignored target keys (labelle-cli#471 P1): `.platform`
    // (only when the command line overrode it), the `.asset_compression.web`
    // alias, and `.asset_compression` keys that name no target of this
    // assembler. Warned here, once per `generate`; the parse itself strips the
    // unknown keys silently.
    gen.target_keys.logWarnings(allocator, source, warn_opts);
    // The params-tolerant parse (#591): identical to the plain typed parse
    // for every source without a `.params` bag; extracts plugin-declared
    // heterogeneous params into `PluginDep.params_bag` otherwise.
    return try gen.plugin_params.parseProjectConfig(allocator, source);
}

// Pull in the subcommand modules' tests when this file is the test root.
test {
    std.testing.refAllDecls(@import("init_cmd.zig"));
    std.testing.refAllDecls(@import("cache_cmd.zig"));
    std.testing.refAllDecls(@import("check_cmd.zig"));
    std.testing.refAllDecls(@import("add_cmd.zig"));
    std.testing.refAllDecls(@import("routes_cmd.zig"));
    std.testing.refAllDecls(@import("describe_cmd.zig"));
}
