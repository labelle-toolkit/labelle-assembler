//! Staged beside generated build.zig. Shader compilation belongs to Zig's graph.
const std = @import("std");
const schema = @import("material_schema.zig");
pub const Input = struct { name: []const u8, json: []const u8 };
/// `glsl_profile` is the toolchain's (`material_schema.Toolchain`), chosen at
/// generate time from the project's bgfx pin together with `material_shaderc`.
/// `bgfx_api` is that toolchain's API: an explicit shaderc override must
/// report it or an API with the same container
/// (`schema.shadercCompatibleWithApi`).
pub fn create(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, core: *std.Build.Module, inputs: []const Input, platform: []const u8, glsl_profile: []const u8, bgfx_api: []const u8) *std.Build.Module {
    // Validate the entire set before resolving shaderc or scheduling compilation.
    var uniforms = schema.UniformRegistry{ .allocator = b.allocator };
    defer uniforms.deinit();
    for (inputs) |input| {
        const parsed = schema.parse(b.allocator, input.json) catch |err| std.debug.panic("materials/{s}/material.json: {s}", .{ input.name, @errorName(err) });
        defer parsed.deinit();
        if (uniforms.check(input.name, parsed.value) catch @panic("OOM")) |msg| {
            std.debug.panic("{s}", .{msg});
        }
    }
    // Always a HOST executable, even for Android and Emscripten.
    const tool = b.dependency("material_shaderc", .{ .target = b.graph.host, .with_shaderc = true });
    // Zig 0.17 caches the configure phase, keyed on the `-D` options and the
    // inputs declared below. The environment is not part of that key, so a
    // build that may be steered by LABELLE_SHADERC cannot be cached: without
    // this, setting or clearing the variable would keep the previous graph.
    // `-Dshaderc` is part of the key and keeps the cache.
    const override = b.option([]const u8, "shaderc", "Override the pinned host shaderc executable") orelse env: {
        b.graph.poisonCache();
        break :env b.graph.environ_map.get("LABELLE_SHADERC");
    };
    if (override) |exe| {
        if (!std.fs.path.isAbsolute(exe)) std.debug.panic("shaderc override must be an absolute host executable path: {s}", .{exe});
        // Only when materials exist: `create` is emitted only then. The
        // answer is read at configure time, so the executable is an input.
        b.dependOnFileMetadata(b.graph.cwdRelativePath(exe));
        const version = b.run(&.{ exe, "--version" });
        if (!schema.shadercCompatibleWithApi(version, bgfx_api)) std.debug.panic(
            "shaderc override {s} is not for bgfx API {s} (it reports: {s}). This assembler's material toolchain is bgfx API {s}; a shaderc from an API with another shader container emits shaders the game's runtime may not read.",
            .{ exe, bgfx_api, std.mem.trim(u8, version, " \r\n"), bgfx_api },
        );
    }
    const files = b.addWriteFiles();
    const varying = b.addWriteFiles().add("sprite-varying.def.sc", schema.varying);
    var source = std.Io.Writer.Allocating.init(b.allocator);
    var missing_targets = std.Io.Writer.Allocating.init(b.allocator);
    source.writer.writeAll("comptime { if (!@hasDecl(@import(\"labelle-core\").backend_contract, \"MATERIAL_CONTRACT_VERSION\") or @import(\"labelle-core\").backend_contract.MATERIAL_CONTRACT_VERSION != 2) @compileError(\"game-owned materials require material contract v2\"); }\n") catch @panic("OOM");
    for (inputs) |input| {
        if (!schema.materialName(input.name)) std.debug.panic("materials/{s}: invalid or reserved material name", .{input.name});
        const parsed = schema.parse(b.allocator, input.json) catch |err| std.debug.panic("materials/{s}/material.json: {s}", .{ input.name, @errorName(err) });
        const d = parsed.value;
        // Android needs essl AND spv (#812); see `schema.requiredTargets`.
        // A build error, not a panic: it names every material and missing target.
        if (schema.missingTargetsMessage(b.allocator, input.name, platform, target.result.os.tag.isDarwin(), d.targets) catch @panic("OOM")) |msg| {
            missing_targets.writer.print("{s}{s}", .{ if (missing_targets.written().len == 0) "" else "\n", msg }) catch @panic("OOM");
        }
        schema.render(&source.writer, input.name, d) catch @panic("OOM");
        for (d.targets) |variant| {
            const run = if (override) |exe| b.addSystemCommand(&.{exe}) else b.addRunArtifact(tool.artifact("shaderc"));
            run.step.name = b.fmt("shader {s} ({s})", .{ input.name, @tagName(variant) });
            if (override) |exe| run.addFileInput(b.graph.cwdRelativePath(exe));
            run.addArgs(&.{ "--type", "fragment", "--platform", schema.platform(variant, platform), "-p", schema.profile(variant, glsl_profile), "-O", "3", "-f" });
            run.addFileArg2(b.path(b.fmt("materials/{s}/{s}", .{ input.name, d.fragment })), .{});
            run.addArg("--varyingdef");
            run.addFileArg2(varying, .{});
            run.addArg("-i");
            run.addDirectoryArg2(tool.path("shaders"), .{});
            run.addArg("-i");
            run.addDirectoryArg2(b.path(b.fmt("materials/{s}", .{input.name})), .{});
            run.addArg("-i");
            run.addDirectoryArg2(b.path("materials"), .{});
            // shaderc's include search must invalidate the cache as well as its -f input.
            trackTree(b, run, tool.path("shaders"), false);
            trackTree(b, run, b.path("materials"), true);
            run.addArg("-o");
            const out_name = b.fmt("{s}.{s}.bin", .{ input.name, @tagName(variant) });
            _ = files.addCopyFile(run.addOutputFileArg2(out_name, .{}), out_name);
        }
    }
    // Fails whatever consumes the materials module, with the message and no stack trace.
    if (missing_targets.written().len != 0) files.step.dependOn(&b.addFail(missing_targets.written()).step);
    return b.createModule(.{ .root_source_file = files.add("materials.zig", source.written()), .target = target, .optimize = optimize, .imports = &.{.{ .name = "labelle-core", .module = core }} });
}
/// Zig 0.17 split `zig build` into a configurer and a maker, and removed
/// `LazyPath.getPath`: a lazy path has no string form while build.zig runs.
/// A SOURCE path is still known then, as its package's root (`Build.root`)
/// plus the sub path; that is all this scan needs. A generated path is not,
/// and is refused.
fn configurePath(b: *std.Build, path: std.Build.LazyPath) std.Build.Cache.Path {
    const owner_root, const sub_path = switch (path) {
        .src_path => |p| .{ p.owner.root, p.sub_path },
        .dependency => |p| .{ p.dependency.builder.root, p.sub_path },
        else => std.debug.panic("shader include directory must be a source or dependency path, not {f}", .{path}),
    };
    return owner_root.join(b.graph.arena, sub_path) catch @panic("OOM");
}
/// Scans at configure time: the file list becomes the shaderc steps' inputs,
/// and (for the game's own tree) every source is checked for escaping
/// includes before anything compiles. The configurer's result is cached, so
/// everything read here is declared: each directory's entry list and, when
/// validating, each file's contents. Without that a new or edited include
/// would be invisible until something else forced a reconfigure.
fn trackTree(b: *std.Build, run: *std.Build.Step.Run, path: std.Build.LazyPath, validate: bool) void {
    const io = b.graph.io;
    const root = configurePath(b, path);
    var dir = root.root_dir.handle.openDir(io, root.subPathOrDot(), .{ .iterate = true }) catch |err| std.debug.panic("shader include directory {f}: {s}", .{ root, @errorName(err) });
    defer dir.close(io);
    b.dependOnDirectoryContents(path);
    var walker = dir.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    while (walker.next(io) catch |err| std.debug.panic("shader include scan: {s}", .{@errorName(err)})) |entry| {
        if (entry.kind == .sym_link) std.debug.panic("shader package cannot contain symlinks: {s}", .{entry.path});
        if (entry.kind == .directory) b.dependOnDirectoryContents(path.path(b, entry.path));
        if (entry.kind == .file) {
            const file = path.path(b, entry.path);
            run.addFileInput(file);
            if (validate) {
                b.dependOnFileContents(file);
                const bytes = dir.readFileAlloc(io, entry.path, b.allocator, .limited(1024 * 1024)) catch |err| std.debug.panic("shader source {s}: {s}", .{ entry.path, @errorName(err) });
                schema.validateIncludes(bytes) catch |err| std.debug.panic("shader source {s}: {s}; includes must be package-local literal paths", .{ entry.path, @errorName(err) });
            }
        }
    }
}
