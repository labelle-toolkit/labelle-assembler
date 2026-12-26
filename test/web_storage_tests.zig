//! Target-default persistent storage in the generated main.zig
//! (labelle-assembler#998, epic labelle-bgfx#301).
//!
//! `writeStorageBlock` emits `pub const DefaultStorage`. On wasm, the browser
//! bindings come from the project's platform provider (`platform_provider`),
//! never from the renderer. These tests check the emitted text per target,
//! then compile the emitted block (`zig test`) against stub engines, backends
//! and providers:
//!   - a substitute provider with the binding ABI is selected;
//!   - a provider without it leaves `web_bindings` null (optional capability);
//!   - a renderer with no `PersistentStorage` still compiles;
//!   - native targets import no `platform_provider` (the module is not even
//!     on the command line, so an import would fail to compile);
//!   - engines without `DefaultWith`, or without `storage`, still compile.
//! Store precedence (`options.store`) and lifetime are `DefaultWith`'s own
//! contract, tested in labelle-engine (`test/storage_test.zig`).

const std = @import("std");
const generate = @import("generator");
const test_options = @import("test_options");
const helpers = @import("helpers.zig");

const io = std.testing.io;

fn emit(a: std.mem.Allocator, platform: generate.Platform, provider_module: bool) ![]u8 {
    var c = helpers.emptyCodegen(a);
    c.cfg.platform = platform;
    c.platform_provider_module = provider_module;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try c.writeStorageBlock(&out.writer);
    return out.toOwnedSlice();
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "wasm with a provider module: the provider is offered as web bindings" {
    const a = std.testing.allocator;
    const s = try emit(a, .wasm, true);
    defer a.free(s);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, s, "@import(\"platform_provider\")"));
    try std.testing.expect(has(s, "pub const DefaultStorage = "));
    try std.testing.expect(has(s, ".web_bindings = labelle_storage_web_bindings, .backend = BackendGfx"));
    try std.testing.expect(!has(s, "web_storage"));
}

test "native targets and providerless wasm: no platform_provider import, null bindings" {
    const a = std.testing.allocator;
    const cases = [_]struct { generate.Platform, bool }{
        .{ .desktop, false },
        // The Android provider module is injected too, but it is not storage.
        .{ .android, true },
        .{ .wasm, false },
    };
    for (cases) |case| {
        const s = try emit(a, case[0], case[1]);
        defer a.free(s);
        try std.testing.expect(!has(s, "platform_provider"));
        try std.testing.expect(has(s, "const labelle_storage_web_bindings: ?type = null;"));
        try std.testing.expect(has(s, "pub const DefaultStorage = "));
    }
}

test "the block reaches the generated main.zig once, at file scope" {
    const a = std.testing.allocator;
    generate.main_template.platform_provider_module = true;
    defer generate.main_template.platform_provider_module = false;
    const main_zig = try generate.generateMainZigFromTemplate(a, helpers.engine_template, .{
        .y_axis = .up,
        .name = "test-game",
        .backend_package = generate.legacy_backends.lastDefault(.bgfx),
        .ecs = .mock,
        .platform = .wasm,
    }, helpers.loop_lifecycle, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{});
    defer a.free(main_zig);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, main_zig, "pub const DefaultStorage = "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, main_zig, "@import(\"platform_provider\")"));
    // After the engine and backend imports it names.
    const at = std.mem.indexOf(u8, main_zig, "pub const DefaultStorage = ").?;
    try std.testing.expect(std.mem.indexOf(u8, main_zig, "const BackendGfx = @import(\"backend_gfx\");").? < at);
}

// ── Compile the emitted block ────────────────────────────────────────────

/// An engine with `DefaultWith`: the type records its config.
const engine_with =
    \\const engine = struct {
    \\    pub const storage = struct {
    \\        pub const Config = struct { web_bindings: ?type = null, backend: type = struct {} };
    \\        pub fn DefaultWith(comptime config: Config) type {
    \\            return struct {
    \\                pub const web_bindings = config.web_bindings;
    \\                pub const backend = config.backend;
    \\            };
    \\        }
    \\        pub fn Default(comptime B: type) type {
    \\            return DefaultWith(.{ .backend = B });
    \\        }
    \\    };
    \\};
    \\
;

/// An engine before engine#977: only the legacy `Default(Backend)`.
const engine_legacy =
    \\const engine = struct {
    \\    pub const storage = struct {
    \\        pub fn Default(comptime B: type) type {
    \\            return struct {
    \\                pub const legacy_backend = B;
    \\            };
    \\        }
    \\    };
    \\};
    \\
;

const engine_without_storage = "const engine = struct {};\n";

/// A renderer with no `PersistentStorage` (labelle-bgfx after #304).
const backend_plain = "const BackendGfx = struct {};\n";
/// A renderer that still ships bindings (labelle-bgfx before #304).
const backend_legacy = "const BackendGfx = struct { pub const PersistentStorage = struct {}; };\n";

/// A substitute provider with the binding ABI (docs/persistent-blobs.md in
/// labelle-engine). Bodies are never called.
const provider_with_abi =
    \\pub const substitute = true;
    \\pub fn begin(namespace: []const u8, kind: u32, name: []const u8, bytes: []const u8, max_bytes: usize) u32 {
    \\    _ = .{ namespace, kind, name, bytes, max_bytes };
    \\    return 0;
    \\}
    \\pub fn status(id: u32) i32 {
    \\    _ = id;
    \\    return 0;
    \\}
    \\pub fn length(id: u32) usize {
    \\    _ = id;
    \\    return 0;
    \\}
    \\pub fn copy(id: u32, destination: []u8) bool {
    \\    _ = .{ id, destination };
    \\    return false;
    \\}
    \\pub fn release(id: u32) void {
    \\    _ = id;
    \\}
    \\
;

/// A provider module with no storage capability.
const provider_without_abi = "pub const runtime = struct {};\n";

const Case = struct {
    engine: []const u8,
    backend: []const u8,
    /// Null: the `platform_provider` module is not passed to the compiler.
    provider: ?[]const u8,
    platform: generate.Platform,
    /// The body of a `test` in the root, run against `DefaultStorage`.
    check: []const u8,
};

fn compileCase(case: Case) !void {
    const a = std.testing.allocator;
    const block = try emit(a, case.platform, case.provider != null);
    defer a.free(block);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: std.Io.Writer.Allocating = .init(a);
    defer root.deinit();
    try root.writer.print("const std = @import(\"std\");\n{s}{s}{s}\ntest {{\n{s}\n}}\n", .{ case.engine, case.backend, block, case.check });
    try tmp.dir.writeFile(io, .{ .sub_path = "root.zig", .data = root.written() });
    if (case.provider) |p| try tmp.dir.writeFile(io, .{ .sub_path = "provider.zig", .data = p });

    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const cache = try std.fs.path.join(a, &.{ dir, ".zig-cache" });
    defer a.free(cache);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ test_options.zig_exe, "test", "--cache-dir", cache, "--global-cache-dir", cache });
    if (case.provider != null) {
        try argv.appendSlice(a, &.{ "--dep", "platform_provider", "-Mroot=root.zig", "-Mplatform_provider=provider.zig" });
    } else {
        try argv.append(a, "root.zig");
    }
    const result = try std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = dir } });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!(result.term == .exited and result.term.exited == 0)) {
        std.debug.print("generated storage block failed:\n{s}\n--- root.zig ---\n{s}\n", .{ result.stderr, root.written() });
        return error.GeneratedStorageFailed;
    }
}

test "compiles: a substitute provider with the ABI is the web bindings, over a legacy renderer" {
    try compileCase(.{
        .engine = engine_with,
        .backend = backend_legacy,
        .provider = provider_with_abi,
        .platform = .wasm,
        .check =
        \\    const B = DefaultStorage.web_bindings.?;
        \\    try std.testing.expect(B == @import("platform_provider"));
        \\    try std.testing.expect(B.substitute);
        \\    try std.testing.expect(DefaultStorage.backend == BackendGfx);
        ,
    });
}

test "compiles: a renderer without PersistentStorage, with the provider" {
    try compileCase(.{
        .engine = engine_with,
        .backend = backend_plain,
        .provider = provider_with_abi,
        .platform = .wasm,
        .check =
        \\    try std.testing.expect(DefaultStorage.web_bindings.? == @import("platform_provider"));
        \\    try std.testing.expect(!@hasDecl(DefaultStorage.backend, "PersistentStorage"));
        ,
    });
}

test "compiles: a provider without the storage capability leaves the bindings null" {
    try compileCase(.{
        .engine = engine_with,
        .backend = backend_plain,
        .provider = provider_without_abi,
        .platform = .wasm,
        .check =
        \\    try std.testing.expect(DefaultStorage.web_bindings == null);
        ,
    });
}

test "compiles: desktop without platform_provider on the command line" {
    try compileCase(.{
        .engine = engine_with,
        .backend = backend_plain,
        .provider = null,
        .platform = .desktop,
        .check =
        \\    try std.testing.expect(DefaultStorage.web_bindings == null);
        \\    try std.testing.expect(DefaultStorage.backend == BackendGfx);
        ,
    });
}

test "compiles: wasm without a provider keeps the legacy renderer lookup" {
    try compileCase(.{
        .engine = engine_with,
        .backend = backend_legacy,
        .provider = null,
        .platform = .wasm,
        .check =
        \\    try std.testing.expect(DefaultStorage.web_bindings == null);
        \\    try std.testing.expect(@hasDecl(DefaultStorage.backend, "PersistentStorage"));
        ,
    });
}

test "compiles: an engine before DefaultWith falls back to Default(BackendGfx)" {
    try compileCase(.{
        .engine = engine_legacy,
        .backend = backend_legacy,
        .provider = provider_with_abi,
        .platform = .wasm,
        .check =
        \\    try std.testing.expect(DefaultStorage.legacy_backend == BackendGfx);
        ,
    });
}

test "compiles: an engine without storage gets an empty struct" {
    try compileCase(.{
        .engine = engine_without_storage,
        .backend = backend_plain,
        .provider = null,
        .platform = .desktop,
        .check =
        \\    try std.testing.expect(@typeInfo(DefaultStorage) == .@"struct" and !@hasDecl(DefaultStorage, "init"));
        \\    try std.testing.expect(@sizeOf(DefaultStorage) == 0);
        ,
    });
}
