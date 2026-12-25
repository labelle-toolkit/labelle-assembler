//! Versioned, backend-neutral JSON authoring contract. Shared by generate and build.
const std = @import("std");
pub const Target = enum { spv, glsl, essl, mtl, dx11 };
pub const Kind = enum { scalar, vec2, vec3, vec4, mat4 };
pub const Parameter = struct { name: []const u8, kind: Kind, count: u16 = 1, defaults: []const f32 = &.{} };
pub const Texture = struct { name: []const u8, sampler: enum { point, linear } = .point };
pub const Descriptor = struct {
    version: u32,
    label: ?[]const u8 = null,
    fragment: []const u8,
    targets: []const Target,
    parameters: []const Parameter = &.{},
    textures: []const Texture = &.{},
    blend: enum { alpha, additive, modulate2x } = .alpha,
};
/// The shaderc that compiles game materials, and the GLSL profile it takes.
///
/// Its shader container must be one the game's bgfx runtime reads. A
/// runtime reads its own container version and older ones down to a floor,
/// never a newer one:
///   - bgfx API 142 (labelle-bgfx < 0.24.0): container < v12. Later
///     runtimes reject it (`isShaderVerLess(magic, 12)`), and the 142 runtime
///     cannot read v12: the container and the GLSL dialect both changed at 161.
///   - bgfx API 161 (labelle-bgfx 0.24.0-0.45.x): container v12.
///   - bgfx API 175 and 178 (labelle-bgfx >= 0.46.0): container v14, which
///     widens the uniform count to 16 bits (`readUniformNum`). An API 161
///     runtime reads that count as 8 bits and misparses the shader.
///
/// There is ONE toolchain (`toolchain_api178`), at the zbgfx commit
/// labelle-bgfx >= 0.61.0 links (#938). Every labelle-bgfx this assembler
/// generates for is >= 0.52.0 (`version_floors.minimum_release_floors`), so
/// API 175 (0.52.0-0.59.x, the builtin default among them) or 178 (0.60.0+),
/// and both read v14. 178's shaderc only adds the opt-in
/// `--combined-samplers`, so without it the output is the same as 175's.
/// Until #938 the toolchain stayed on API 161 (zbgfx v0.13.0). That gave a
/// container the newer runtimes still read, but through a legacy path: on
/// Vulkan a container below v13 marks every sampler as MSAA-capable.
///
/// Assemblers up to 0.127.x also carried an API 142 toolchain. A project
/// that owns materials and pins an official labelle-bgfx below 0.46.0 is
/// rejected at generate time (`material_pipeline.toolchainViolation`)
/// instead of being handed shaders its runtime cannot read.
pub const Toolchain = struct {
    url: []const u8,
    hash: []const u8,
    /// `-p` for `.glsl`. The shaderc starts its GLSL profiles at 330 (since
    /// API 161), and the GL renderer loads `#version 430`.
    glsl_profile: []const u8,
    /// The bgfx API this shaderc belongs to, as `shaderc --version` reports it
    /// (`version 1.19.<api>.`). Used to reject a `-Dshaderc`/`LABELLE_SHADERC`
    /// override from the other API, which would otherwise get this profile
    /// and emit a container the linked runtime rejects.
    api: []const u8,
};
/// Does `shaderc --version` output belong to bgfx `api`? Matches the
/// `version <major>.<minor>.<api>` triple exactly, so 142 never matches 1142.
pub fn shadercReportsApi(version_output: []const u8, api: []const u8) bool {
    const reported = reportedApi(version_output) orelse return false;
    return std.mem.eql(u8, reported, api);
}
/// bgfx APIs whose shaderc writes the same container (v14) for the options
/// the material pipeline passes: 178 only adds the opt-in
/// `--combined-samplers` over 175 (#938).
pub const container_v14_apis = [_][]const u8{ "175", "178" };
/// Does a shaderc reporting `version_output` emit what the toolchain for
/// `api` does? The same API, or another API of the same container family
/// (`container_v14_apis`): a shaderc built from the game's own labelle-bgfx
/// zbgfx (API 175 on 0.52.0-0.59.x) is accepted for the 178 toolchain.
pub fn shadercCompatibleWithApi(version_output: []const u8, api: []const u8) bool {
    const reported = reportedApi(version_output) orelse return false;
    if (std.mem.eql(u8, reported, api)) return true;
    var reported_v14 = false;
    var wanted_v14 = false;
    for (container_v14_apis) |v| {
        if (std.mem.eql(u8, reported, v)) reported_v14 = true;
        if (std.mem.eql(u8, api, v)) wanted_v14 = true;
    }
    return reported_v14 and wanted_v14;
}
/// The `<api>` of `shaderc --version`'s `version <major>.<minor>.<api>`.
fn reportedApi(version_output: []const u8) ?[]const u8 {
    const key = "version ";
    const at = std.mem.indexOf(u8, version_output, key) orelse return null;
    var parts = std.mem.splitScalar(u8, version_output[at + key.len ..], '.');
    _ = parts.next() orelse return null; // major
    _ = parts.next() orelse return null; // minor
    const patch = parts.next() orelse return null;
    var end: usize = 0;
    while (end < patch.len and std.ascii.isDigit(patch[end])) end += 1;
    return if (end > 0) patch[0..end] else null;
}
test "shadercCompatibleWithApi: one container family (#938 review)" {
    try std.testing.expect(shadercCompatibleWithApi("shaderc, bgfx shader compiler tool, version 1.19.178.\n", "178"));
    try std.testing.expect(shadercCompatibleWithApi("shaderc, bgfx shader compiler tool, version 1.19.175.\n", "178"));
    try std.testing.expect(!shadercCompatibleWithApi("shaderc, bgfx shader compiler tool, version 1.19.161.\n", "178"));
    try std.testing.expect(!shadercCompatibleWithApi("version 1.19.1178.", "178"));
    try std.testing.expect(!shadercCompatibleWithApi("not a shaderc", "178"));
}
test "shadercReportsApi reads the API off shaderc --version" {
    try std.testing.expect(shadercReportsApi("shaderc, bgfx shader compiler tool, version 1.19.161.\n", "161"));
    try std.testing.expect(!shadercReportsApi("shaderc, bgfx shader compiler tool, version 1.19.161.\n", "142"));
    try std.testing.expect(shadercReportsApi("shaderc, bgfx shader compiler tool, version 1.18.142.", "142"));
    try std.testing.expect(!shadercReportsApi("version 1.19.1142.", "142"));
    try std.testing.expect(!shadercReportsApi("not a shaderc", "161"));
}
/// bgfx API 178, container v14: the zbgfx fork commit labelle-bgfx >= 0.61.0
/// links (42458e1, zbgfx 0.32.0, labelle-bgfx#300). Its output loads on every
/// labelle-bgfx >= 0.46.0 (API 175+), so on every release this assembler
/// generates for (#938).
pub const toolchain_api178: Toolchain = .{
    .url = "https://github.com/labelle-toolkit/zbgfx/archive/42458e11f14a0a917668e73f218da7a6c1ed3306.tar.gz",
    .hash = "zbgfx-0.32.0-Sm4IxFHOPweZ3yczfT1PYy6a3QtCYbB3fo4vObLgmRoQ",
    .glsl_profile = "330",
    .api = "178",
};
pub const varying =
    \\vec4 v_color0 : COLOR0 = vec4(1.0, 1.0, 1.0, 1.0);
    \\vec2 v_texcoord0 : TEXCOORD0 = vec2(0.0, 0.0);
    \\vec2 a_position : POSITION;
    \\vec4 a_color0 : COLOR0;
    \\vec2 a_texcoord0 : TEXCOORD0;
    \\
;
pub fn identifier(name: []const u8) bool {
    if (name.len == 0 or name.len > 63) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}
pub fn materialName(name: []const u8) bool {
    if (!identifier(name)) return false;
    for ([_][]const u8{ "_", "core", "sm", "parameters", "textures", "shaders", "label", "blend", "descriptor", "bindings" }) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return false;
    }
    return true;
}
pub fn relativePath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    // Portable project paths, including on Windows; reject drive/UNC paths.
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    return true;
}
/// bgfx shares uniforms globally. Own names because parsed JSON is temporary.
pub const UniformRegistry = struct {
    const Shape = enum { vec4, mat4, sampler };
    const Binding = struct { name: []const u8, material: []const u8, shape: Shape, count: u16 };
    allocator: std.mem.Allocator,
    bindings: std.ArrayList(Binding) = .empty,

    pub fn deinit(self: *UniformRegistry) void {
        for (self.bindings.items) |b| {
            self.allocator.free(b.name);
            self.allocator.free(b.material);
        }
        self.bindings.deinit(self.allocator);
    }

    fn add(self: *UniformRegistry, material: []const u8, name: []const u8, shape: Shape, count: u16) !?[]const u8 {
        // Backend-owned uniforms outside the schema's unconditionally reserved set.
        const reserved = [_]struct { name: []const u8, shape: Shape }{
            .{ .name = "s_lut", .shape = .sampler },
            .{ .name = "s_texY", .shape = .sampler },
            .{ .name = "s_texU", .shape = .sampler },
            .{ .name = "s_texV", .shape = .sampler },
            .{ .name = "u_yuvOffsetGain", .shape = .vec4 },
            .{ .name = "u_yuvCoeffs", .shape = .vec4 },
            .{ .name = "u_material_color", .shape = .vec4 },
            .{ .name = "u_material_params", .shape = .vec4 },
            .{ .name = "u_material_texel", .shape = .vec4 },
            .{ .name = "u_postfx_params", .shape = .vec4 },
            .{ .name = "u_postfx_color", .shape = .vec4 },
            .{ .name = "u_postfx_texel", .shape = .vec4 },
        };
        for (reserved) |r| {
            if (std.mem.eql(u8, name, r.name) and (shape != r.shape or count != 1))
                return try self.message(material, name, shape, count, "<bgfx backend>", r.shape, 1);
        }
        for (self.bindings.items) |old| {
            if (!std.mem.eql(u8, name, old.name)) continue;
            if (shape != old.shape or count != old.count)
                return try self.message(material, name, shape, count, old.material, old.shape, old.count);
            return null;
        }
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_material = try self.allocator.dupe(u8, material);
        errdefer self.allocator.free(owned_material);
        try self.bindings.append(self.allocator, .{ .name = owned_name, .material = owned_material, .shape = shape, .count = count });
        return null;
    }

    fn message(self: *UniformRegistry, material: []const u8, name: []const u8, shape: Shape, count: u16, old: []const u8, old_shape: Shape, old_count: u16) ![]const u8 {
        return self.allocator.print("materials/{s}: uniform '{s}' is {s}[{d}], but {s}{s} declares it {s}[{d}]; bgfx uniforms are global by name (ParameterShapeMismatch)", .{ material, name, @tagName(shape), count, if (std.mem.startsWith(u8, old, "<")) "" else "materials/", old, @tagName(old_shape), old_count });
    }

    /// Returns an owned diagnostic on conflict; caller frees it.
    pub fn check(self: *UniformRegistry, material: []const u8, d: Descriptor) !?[]const u8 {
        for (d.parameters) |p| {
            if (try self.add(material, p.name, if (p.kind == .mat4) .mat4 else .vec4, p.count)) |msg| return msg;
        }
        for (d.textures) |t| {
            if (try self.add(material, t.name, .sampler, 1)) |msg| return msg;
        }
        return null;
    }
};

pub fn parse(a: std.mem.Allocator, json: []const u8) !std.json.Parsed(Descriptor) {
    const parsed = try std.json.parseFromSlice(Descriptor, a, json, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const d = parsed.value;
    if (d.version != 1) return error.UnsupportedMaterialVersion;
    if (!relativePath(d.fragment) or !std.mem.endsWith(u8, d.fragment, ".sc")) return error.InvalidFragmentPath;
    if (d.targets.len == 0) return error.MissingShaderTargets;
    for (d.targets, 0..) |t, i| for (d.targets[0..i]) |prev| {
        if (t == prev) return error.DuplicateShaderTarget;
    };
    if (d.parameters.len > 16 or d.textures.len > 4) return error.TooManyMaterialBindings;
    var registers: usize = 1; // automatic u_material_rect
    for (d.parameters, 0..) |p, i| {
        try bindingName(p.name);
        if (p.count == 0) return error.InvalidParameterCount;
        registers += @as(usize, p.count) * (if (p.kind == .mat4) @as(usize, 4) else 1);
        if (registers > 64) return error.TooManyMaterialRegisters;
        const channels: usize = switch (p.kind) {
            .scalar => 1,
            .vec2 => 2,
            .vec3 => 3,
            .vec4 => 4,
            .mat4 => 16,
        };
        if (p.defaults.len != 0 and p.defaults.len != channels * p.count) return error.InvalidParameterDefaults;
        for (p.defaults) |v| if (!std.math.isFinite(v)) return error.NonFiniteParameterDefault;
        for (d.parameters[0..i]) |prev| if (std.mem.eql(u8, prev.name, p.name)) return error.DuplicateMaterialBinding;
        for (d.textures) |t| if (std.mem.eql(u8, t.name, p.name)) return error.DuplicateMaterialBinding;
    }
    for (d.textures, 0..) |t, i| {
        try bindingName(t.name);
        for (d.textures[0..i]) |prev| if (std.mem.eql(u8, prev.name, t.name)) return error.DuplicateMaterialBinding;
    }
    return parsed;
}
fn bindingName(name: []const u8) !void {
    if (!identifier(name)) return error.InvalidMaterialBindingName;
    for ([_][]const u8{ "s_tex", "u_material_rect", "u_viewRect", "u_viewTexel", "u_view", "u_invView", "u_proj", "u_invProj", "u_viewProj", "u_invViewProj", "u_model", "u_modelView", "u_modelViewProj", "u_alphaRef4" }) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return error.ReservedMaterialBinding;
    }
}
/// Includes are literal paths within the tracked materials/header trees.
pub fn validateIncludes(source: []const u8) !void {
    // C preprocessing splices escaped newlines before removing comments. Do
    // likewise so comments/continuations cannot hide an escaping include.
    const clean = try std.heap.page_allocator.alloc(u8, source.len);
    defer std.heap.page_allocator.free(clean);
    var n: usize = 0;
    var i: usize = 0;
    while (i < source.len) {
        if (source[i] == '\\' and i + 1 < source.len) {
            if (source[i + 1] == '\n') {
                i += 2;
                continue;
            }
            if (i + 2 < source.len and source[i + 1] == '\r' and source[i + 2] == '\n') {
                i += 3;
                continue;
            }
        }
        clean[n] = source[i];
        n += 1;
        i += 1;
    }
    i = 0;
    var quote_char: u8 = 0;
    while (i < n) : (i += 1) {
        if (quote_char != 0) {
            if (clean[i] == '\\' and i + 1 < n) {
                i += 1;
                continue;
            }
            if (clean[i] == quote_char) quote_char = 0;
            continue;
        }
        if (clean[i] == '"' or clean[i] == '\'') {
            quote_char = clean[i];
            continue;
        }
        if (clean[i] != '/' or i + 1 >= n) continue;
        if (clean[i + 1] == '/') {
            while (i < n and clean[i] != '\n') : (i += 1) clean[i] = ' ';
        } else if (clean[i + 1] == '*') {
            clean[i] = ' ';
            clean[i + 1] = ' ';
            i += 2;
            while (i < n) : (i += 1) {
                if (clean[i] == '*' and i + 1 < n and clean[i + 1] == '/') {
                    clean[i] = ' ';
                    clean[i + 1] = ' ';
                    i += 1;
                    break;
                }
                if (clean[i] != '\n') clean[i] = ' ';
            }
        }
    }
    var lines = std.mem.splitScalar(u8, clean[0..n], '\n');
    while (lines.next()) |line| {
        var rest = std.mem.trimStart(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, rest, "#")) continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t");
        if (!std.mem.startsWith(u8, rest, "include")) continue;
        rest = std.mem.trimStart(u8, rest[7..], " \t");
        if (rest.len < 3 or (rest[0] != '"' and rest[0] != '<')) return error.NonLiteralShaderInclude;
        const close: u8 = if (rest[0] == '"') '"' else '>';
        const end = std.mem.indexOfScalar(u8, rest[1..], close) orelse return error.InvalidShaderInclude;
        if (!relativePath(rest[1 .. end + 1])) return error.EscapingShaderInclude;
    }
}
pub fn profile(target: Target, glsl_profile: []const u8) []const u8 {
    return switch (target) {
        .spv => "spirv",
        .glsl => glsl_profile,
        .essl => "300_es",
        .mtl => "metal",
        .dx11 => "s_5_0",
    };
}
/// shaderc's `--platform` for a shader language, given the project's target
/// platform (`config.Platform`'s tag name, or `"tests"`).
///
/// `--platform` selects which `BX_PLATFORM_*` macro shaderc defines, so it has
/// to follow the REAL target, not the language: ESSL is Android *and*
/// WebGL2-on-Emscripten. Compiling both halves of that pair against one fixed
/// platform silently takes the wrong branch of any `#if BX_PLATFORM_*` in the
/// shader (labelle-assembler#740). (Metal was the other pair, macOS and iOS,
/// until the ios target was removed, labelle-assembler#951.)
///
/// Names are shaderc's own spelling, read off `shaderc --help` for the pinned
/// toolchain build (android, asm.js, ios, linux, orbis, osx, windows) — note
/// Emscripten is spelled `asm.js`, not `emscripten` or `wasm`.
///
/// Only the ambiguous pair is platform-keyed; every other
/// language/platform combination keeps the pre-#740 mapping, so desktop and
/// Android output stay byte-identical.
pub fn platform(target: Target, project_platform: []const u8) []const u8 {
    if (target == .essl and std.mem.eql(u8, project_platform, "wasm")) return "asm.js";
    return switch (target) {
        .spv, .glsl => "linux",
        .essl => "android",
        .mtl => "osx",
        .dx11 => "windows",
    };
}
/// The shader targets a material must list to build for `project_platform`
/// (`config.Platform`'s tag name, or `"tests"`).
///
/// Android needs BOTH `essl` (GLES) and `spv` (Vulkan): any Android build can
/// end up on either renderer (the Vulkan default, `auto`, a runtime override,
/// or a GLES fallback/crash guard), so a missing variant must fail the build,
/// not the device (labelle-bgfx#172 D6, labelle-assembler#812). wasm is
/// WebGL2 only (`essl`). Desktop depends on the Zig
/// target: `mtl` on Darwin, `spv` elsewhere.
///
/// `darwin` is whether the Zig target OS is Darwin, or null when it isn't
/// known yet (at `labelle generate`, before `-Dtarget` is chosen). Returns null
/// when the requirement can't be decided (desktop without a target) or
/// doesn't apply (`"tests"` builds no renderer).
pub fn requiredTargets(project_platform: []const u8, darwin: ?bool) ?[]const Target {
    if (std.mem.eql(u8, project_platform, "tests")) return null;
    if (std.mem.eql(u8, project_platform, "android")) return &.{ .essl, .spv };
    if (std.mem.eql(u8, project_platform, "wasm")) return &.{.essl};
    const is_darwin = darwin orelse return null;
    return if (is_darwin) &.{.mtl} else &.{.spv};
}
/// Why material `name` can't build for `project_platform`, naming every
/// missing target, or null when its `targets` cover `requiredTargets` (or
/// the requirement can't be decided yet). Caller owns the message. Shared by
/// `labelle generate` (`material_pipeline.stage`, for the platforms it can
/// decide) and the generated build graph (`material_build.create`, with the
/// real target), so both report the same text.
pub fn missingTargetsMessage(a: std.mem.Allocator, name: []const u8, project_platform: []const u8, darwin: ?bool, targets: []const Target) !?[]u8 {
    const required = requiredTargets(project_platform, darwin) orelse return null;
    var missing: [@typeInfo(Target).@"enum".field_names.len]Target = undefined;
    var n: usize = 0;
    for (required) |r| {
        if (std.mem.indexOfScalar(Target, targets, r) == null) {
            missing[n] = r;
            n += 1;
        }
    }
    if (n == 0) return null;
    var out = std.Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("material '{s}': {s}", .{ name, project_platform });
    if (std.mem.eql(u8, project_platform, "desktop")) try w.writeAll(if (darwin.?) " (Darwin)" else " (non-Darwin)");
    try w.writeAll(if (required.len == 1) " builds need target " else " builds need targets ");
    try writeTargetList(w, required);
    try w.writeAll(" (missing: ");
    try writeTargetList(w, missing[0..n]);
    try w.print("); add {s} to \"targets\" in materials/{s}/material.json", .{ if (n == 1) "it" else "them", name });
    return try out.toOwnedSlice();
}
fn writeTargetList(w: *std.Io.Writer, list: []const Target) !void {
    for (list, 0..) |t, i| {
        if (i != 0) try w.writeAll(if (i + 1 == list.len) " and " else ", ");
        try w.writeAll(@tagName(t));
    }
}
// Zig string escaping is shared by descriptors and build-file generation.
pub fn quote(w: *std.Io.Writer, s: []const u8) !void {
    try w.print("\"{f}\"", .{std.zig.fmtString(s)});
}
pub fn render(w: *std.Io.Writer, name: []const u8, d: Descriptor) !void {
    try w.print("pub const @\"{s}\" = struct {{\n", .{name});
    try w.writeAll("const sm = @import(\"labelle-core\").shader_material;\npub const label = ");
    try quote(w, d.label orelse name);
    try w.print(";\npub const blend: sm.Blend = .{s};\n", .{@tagName(d.blend)});
    try w.writeAll("pub const parameters = [_]sm.Parameter{\n");
    for (d.parameters) |p| {
        try w.writeAll(".{ .name = ");
        try quote(w, p.name);
        try w.print(", .kind = .{s}, .count = {d}, .defaults = &.{{", .{ @tagName(p.kind), p.count });
        for (p.defaults) |v| try w.print("{e},", .{v});
        try w.writeAll("} },\n");
    }
    try w.writeAll("};\npub const textures = [_]sm.TextureBinding{\n");
    for (d.textures) |t| {
        try w.writeAll(".{ .name = ");
        try quote(w, t.name);
        try w.print(", .sampler = .{s} }},\n", .{@tagName(t.sampler)});
    }
    try w.writeAll("};\npub const shaders = sm.ShaderVariants{\n");
    for (d.targets) |t| try w.print(".{s} = @embedFile(\"{s}.{s}.bin\"),\n", .{ @tagName(t), name, @tagName(t) });
    try w.writeAll("};\n/// Bindings are borrowed until create returns; keep the caller's array alive.\npub fn descriptor(bindings: *const [textures.len]sm.TextureBinding) sm.Descriptor {\nreturn .{ .label = ");
    try quote(w, d.label orelse name);
    try w.print(", .blend = .{s}, .parameters = &parameters, .textures = bindings, .shaders = shaders }};\n}}\n}};\n", .{@tagName(d.blend)});
}

test "material schema rejects invalid paths versions reserved bindings and duplicate targets" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedMaterialVersion, parse(a, "{\"version\":2,\"fragment\":\"f.sc\",\"targets\":[\"spv\"]}"));
    try std.testing.expectError(error.InvalidFragmentPath, parse(a, "{\"version\":1,\"fragment\":\"../f.sc\",\"targets\":[\"spv\"]}"));
    try std.testing.expectError(error.DuplicateShaderTarget, parse(a, "{\"version\":1,\"fragment\":\"f.sc\",\"targets\":[\"spv\",\"spv\"]}"));
    try std.testing.expectError(error.ReservedMaterialBinding, parse(a, "{\"version\":1,\"fragment\":\"f.sc\",\"targets\":[\"spv\"],\"parameters\":[{\"name\":\"u_material_rect\",\"kind\":\"vec4\"}]}"));
    try std.testing.expect(!relativePath("C:/f.sc"));
    try std.testing.expect(!relativePath("a\\f.sc"));
    try std.testing.expect(!materialName("sm"));
    try std.testing.expect(!materialName("core"));
    try std.testing.expect(!materialName("textures"));
    try std.testing.expectError(error.ReservedMaterialBinding, bindingName("u_viewProj"));
    try std.testing.expectError(error.EscapingShaderInclude, validateIncludes("#include \"../shared/f.sc\""));
    try std.testing.expectError(error.NonLiteralShaderInclude, validateIncludes("#include HEADER"));
    try std.testing.expectError(error.EscapingShaderInclude, validateIncludes("/* prefix */ #/**/include \"../outside.sc\""));
    try std.testing.expectError(error.EscapingShaderInclude, validateIncludes("#inc\\\nlude \"../outside.sc\""));
    try validateIncludes("#include <bgfx_shader.sh>\n#include \"lib/color.sh\"");
}
test "material schema validates shapes and generates caller-owned textures and explicit variants" {
    const a = std.testing.allocator;
    const p = try parse(a, "{\"version\":1,\"fragment\":\"fog.sc\",\"targets\":[\"spv\",\"essl\"],\"parameters\":[{\"name\":\"u_density\",\"kind\":\"scalar\",\"defaults\":[0.5]}],\"textures\":[{\"name\":\"s_noise\",\"sampler\":\"linear\"}]}");
    defer p.deinit();
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    try render(&out.writer, "fog", p.value);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "*const [textures.len]sm.TextureBinding") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fog.spv.bin") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fog.essl.bin") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fog.mtl.bin") == null);
    try std.testing.expectError(error.InvalidParameterDefaults, parse(a, "{\"version\":1,\"fragment\":\"f.sc\",\"targets\":[\"spv\"],\"parameters\":[{\"name\":\"u_x\",\"kind\":\"vec4\",\"defaults\":[1]}]}"));
}
test "material schema accepts the modulate2x blend and emits it" {
    const a = std.testing.allocator;
    const p = try parse(a, "{\"version\":1,\"fragment\":\"light.sc\",\"targets\":[\"essl\"],\"blend\":\"modulate2x\"}");
    defer p.deinit();
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    try render(&out.writer, "light", p.value);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), ".blend = .modulate2x") != null);
}
test "shaderc platform follows the real target for the ambiguous essl pair (#740)" {
    // The pair the fixed mapping got wrong; Metal is always osx now that the
    // ios target is gone (#951).
    try std.testing.expectEqualStrings("osx", platform(.mtl, "desktop"));
    try std.testing.expectEqualStrings("android", platform(.essl, "android"));
    try std.testing.expectEqualStrings("asm.js", platform(.essl, "wasm"));
    // Everything else is unchanged on every platform, so desktop/Android
    // binaries stay byte-identical to the pre-#740 pipeline.
    inline for (.{ "desktop", "android", "wasm", "tests" }) |p| {
        try std.testing.expectEqualStrings("linux", platform(.spv, p));
        try std.testing.expectEqualStrings("linux", platform(.glsl, p));
        try std.testing.expectEqualStrings("windows", platform(.dx11, p));
    }
    // A platform string the pipeline never emits falls back to the language map.
    try std.testing.expectEqualStrings("osx", platform(.mtl, "tests"));
    try std.testing.expectEqualStrings("android", platform(.essl, "tests"));
}

test "required targets: android needs essl AND spv, wasm essl, desktop by target (#812)" {
    const a = std.testing.allocator;
    // Android with only essl fails and names spv.
    const msg = (try missingTargetsMessage(a, "room_lamp", "android", false, &.{.essl})) orelse return error.TestExpectedFailure;
    defer a.free(msg);
    try std.testing.expectEqualStrings("material 'room_lamp': android builds need targets essl and spv (missing: spv); add it to \"targets\" in materials/room_lamp/material.json", msg);
    // Android with neither names both.
    const both = (try missingTargetsMessage(a, "fog", "android", null, &.{.mtl})) orelse return error.TestExpectedFailure;
    defer a.free(both);
    try std.testing.expect(std.mem.indexOf(u8, both, "(missing: essl and spv)") != null);
    // essl + spv passes on Android, whatever else is listed.
    try std.testing.expect((try missingTargetsMessage(a, "room_lamp", "android", false, &.{ .essl, .spv })) == null);
    try std.testing.expect((try missingTargetsMessage(a, "room_lamp", "android", null, &.{ .mtl, .essl, .glsl, .spv })) == null);
    // wasm with only essl still passes; without essl it fails.
    try std.testing.expect((try missingTargetsMessage(a, "fog", "wasm", false, &.{.essl})) == null);
    const web = (try missingTargetsMessage(a, "fog", "wasm", null, &.{.spv})) orelse return error.TestExpectedFailure;
    defer a.free(web);
    try std.testing.expect(std.mem.indexOf(u8, web, "wasm builds need target essl (missing: essl)") != null);
    // Darwin desktop needs mtl; other desktops spv.
    try std.testing.expect((try missingTargetsMessage(a, "fog", "desktop", true, &.{.mtl})) == null);
    try std.testing.expect((try missingTargetsMessage(a, "fog", "desktop", false, &.{.spv})) == null);
    const mac = (try missingTargetsMessage(a, "fog", "desktop", true, &.{.spv})) orelse return error.TestExpectedFailure;
    defer a.free(mac);
    try std.testing.expect(std.mem.indexOf(u8, mac, "desktop (Darwin) builds need target mtl (missing: mtl)") != null);
    // Undecidable (desktop at generate time) or inapplicable (tests): no verdict.
    try std.testing.expect(requiredTargets("desktop", null) == null);
    try std.testing.expect((try missingTargetsMessage(a, "fog", "tests", true, &.{.essl})) == null);
    try std.testing.expectEqualSlices(Target, &.{ .essl, .spv }, requiredTargets("android", null).?);
}

test "global uniforms compare backend shapes, counts, textures and reserved names" {
    const a = std.testing.allocator;
    var registry = UniformRegistry{ .allocator = a };
    defer registry.deinit();
    var d = Descriptor{ .version = 1, .fragment = "f.sc", .targets = &.{.spv}, .parameters = &.{.{ .name = "u_fire", .kind = .vec4 }} };
    try std.testing.expect((try registry.check("fire", d)) == null);
    inline for (.{ Kind.scalar, Kind.vec2, Kind.vec3, Kind.vec4 }) |kind| {
        d.parameters = &.{.{ .name = "u_fire", .kind = kind }};
        try std.testing.expect((try registry.check("shared", d)) == null);
    }
    inline for (.{ Kind.vec4, Kind.mat4 }) |kind| {
        d.parameters = &.{.{ .name = "u_fire", .kind = kind, .count = 8 }};
        const msg = (try registry.check("burn", d)).?;
        defer a.free(msg);
        try std.testing.expect(std.mem.indexOf(u8, msg, "materials/burn") != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "materials/fire") != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "vec4[1]") != null);
        try std.testing.expect(std.mem.indexOf(u8, msg, "[8]") != null);
    }
    d.parameters = &.{.{ .name = "u_fire", .kind = .mat4 }};
    const matrix = (try registry.check("matrix", d)).?;
    defer a.free(matrix);
    d.parameters = &.{};
    d.textures = &.{.{ .name = "u_fire" }};
    const texture = (try registry.check("texture", d)).?;
    defer a.free(texture);
    d.textures = &.{.{ .name = "s_noise" }};
    try std.testing.expect((try registry.check("noise", d)) == null);
    try std.testing.expect((try registry.check("shared_noise", d)) == null);
    d.textures = &.{};
    d.parameters = &.{.{ .name = "s_noise", .kind = .vec4 }};
    const reverse = (try registry.check("parameter", d)).?;
    defer a.free(reverse);
    d.parameters = &.{.{ .name = "u_postfx_params", .kind = .vec4, .count = 2 }};
    const reserved = (try registry.check("reserved", d)).?;
    defer a.free(reserved);
}
