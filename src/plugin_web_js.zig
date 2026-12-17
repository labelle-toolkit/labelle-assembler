//! Plugin JavaScript for wasm builds (labelle-assembler#1024, labelle-web#55,
//! contract in labelle-web#61).
//!
//! A plugin declares JavaScript for the Emscripten link in its
//! `plugin.labelle`:
//!
//!     .web_js = .{
//!         .library = "web/gamepad.lib.js", // emcc --js-library
//!         .pre = .{ "web/a.pre.js", "web/b.pre.js" }, // emcc --pre-js
//!     },
//!
//! Both keys are optional; each takes one path or a list. Paths are relative
//! to the plugin root and must name an existing file inside it. Unknown keys
//! are refused.
//!
//! For a wasm generate, `collect` gathers the files of every declared plugin
//! in `project.labelle` order, then each plugin's own order, and drops a file
//! that resolves to one already collected. The generated build.zig hands them
//! to the platform provider's `link` stage after the backend's `post_wire`
//! (`emitLinkCall`). Other targets ignore `.web_js` without a word.
//!
//! Naming rule (documented, not enforced): a plugin's `--js-library` symbols
//! carry its prefix (`labelle_gamepad_*`), since every plugin shares one
//! `LibraryManager.library`.

const std = @import("std");
const config = @import("config.zig");
const cache = @import("cache.zig");

const Zoir = std.zig.Zoir;
const Ast = std.zig.Ast;
const ZonGen = std.zig.ZonGen;

pub const KEY = "web_js";

pub const Kind = enum {
    /// emcc `--js-library`: functions the plugin's Zig calls as `extern`.
    library,
    /// emcc `--pre-js`: runs before the runtime starts.
    pre,
};

pub const Error = error{
    PluginWebJsInvalid,
    PluginWebJsFileMissing,
    PluginWebJsNeedsPlatformProvider,
};

/// One parsed `.web_js` block. Paths are owned, as written in the manifest.
pub const Declaration = struct {
    library: []const []const u8 = &.{},
    pre: []const []const u8 = &.{},

    pub fn deinit(self: Declaration, gpa: std.mem.Allocator) void {
        for (self.library) |p| gpa.free(p);
        gpa.free(self.library);
        for (self.pre) |p| gpa.free(p);
        gpa.free(self.pre);
    }

    pub fn isEmpty(self: Declaration) bool {
        return self.library.len == 0 and self.pre.len == 0;
    }
};

/// A collected file: which plugin ships it, and its path relative to that
/// plugin's root with `/` separators (what `plugin_<name>_dep.path` takes).
pub const Entry = struct {
    /// Borrowed from `cfg.plugins[i].name`.
    plugin_name: []const u8,
    /// Owned.
    path: []const u8,
    kind: Kind,
};

pub fn freeEntries(gpa: std.mem.Allocator, entries: []const Entry) void {
    for (entries) |e| gpa.free(e.path);
    gpa.free(entries);
}

/// Parse the `.web_js` block of a plugin.labelle. Null when absent. Strict:
/// only `library` and `pre`, each a string or a list of strings.
pub fn parse(gpa: std.mem.Allocator, source: [:0]const u8, plugin_name: []const u8) !?Declaration {
    if (std.mem.indexOf(u8, source, KEY) == null) return null;
    var ast = try Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    // A manifest that does not parse fails in the manifest loader, with its
    // own diagnostics.
    if (ast.errors.len != 0) return null;
    var zoir = try ZonGen.generate(gpa, ast, .{});
    defer zoir.deinit(gpa);
    if (zoir.hasCompileErrors()) return null;

    const block = structField(zoir, .root, KEY) orelse return null;
    const fields = switch (block.get(&zoir)) {
        .struct_literal => |s| s,
        .empty_literal => return .{},
        else => {
            std.debug.print(
                "labelle-assembler: plugin '{s}': `.web_js` must be a struct, e.g.\n" ++
                    "    .web_js = .{{ .library = \"web/{s}.lib.js\", .pre = \"web/{s}.pre.js\" }},\n",
                .{ plugin_name, plugin_name, plugin_name },
            );
            return error.PluginWebJsInvalid;
        },
    };

    var decl: Declaration = .{};
    errdefer decl.deinit(gpa);
    var seen_library = false;
    var seen_pre = false;
    for (fields.names, 0..) |n, i| {
        const key = n.get(&zoir);
        const val = fields.vals.at(@intCast(i));
        if (std.mem.eql(u8, key, "library")) {
            if (seen_library) return duplicateKey(plugin_name, key);
            seen_library = true;
            decl.library = try pathList(gpa, zoir, val, plugin_name, key);
        } else if (std.mem.eql(u8, key, "pre")) {
            if (seen_pre) return duplicateKey(plugin_name, key);
            seen_pre = true;
            decl.pre = try pathList(gpa, zoir, val, plugin_name, key);
        } else {
            std.debug.print(
                "labelle-assembler: plugin '{s}': unknown key `.web_js.{s}`; the keys are `.library` (emcc --js-library) and `.pre` (emcc --pre-js).\n",
                .{ plugin_name, key },
            );
            return error.PluginWebJsInvalid;
        }
    }
    return decl;
}

fn duplicateKey(plugin_name: []const u8, key: []const u8) Error {
    std.debug.print("labelle-assembler: plugin '{s}': `.web_js.{s}` is given twice.\n", .{ plugin_name, key });
    return error.PluginWebJsInvalid;
}

/// A string or a list of strings, as owned paths. Each must be a relative
/// path that stays inside the plugin root.
fn pathList(gpa: std.mem.Allocator, zoir: Zoir, node: Zoir.Node.Index, plugin_name: []const u8, key: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |p| gpa.free(p);
        list.deinit(gpa);
    }
    switch (node.get(&zoir)) {
        .string_literal => |s| try list.append(gpa, try checkedPath(gpa, s, plugin_name, key)),
        .empty_literal => {},
        .array_literal => |r| for (0..r.len) |i| switch (r.at(@intCast(i)).get(&zoir)) {
            .string_literal => |s| try list.append(gpa, try checkedPath(gpa, s, plugin_name, key)),
            else => return notPath(plugin_name, key),
        },
        else => return notPath(plugin_name, key),
    }
    return list.toOwnedSlice(gpa);
}

fn notPath(plugin_name: []const u8, key: []const u8) Error {
    std.debug.print(
        "labelle-assembler: plugin '{s}': `.web_js.{s}` must be a path or a list of paths (strings), relative to the plugin root.\n",
        .{ plugin_name, key },
    );
    return error.PluginWebJsInvalid;
}

fn checkedPath(gpa: std.mem.Allocator, path: []const u8, plugin_name: []const u8, key: []const u8) ![]const u8 {
    if (!isContainedRelative(path)) {
        std.debug.print(
            "labelle-assembler: plugin '{s}': `.web_js.{s}` path \"{s}\" must be relative to the plugin root and stay inside it.\n",
            .{ plugin_name, key, path },
        );
        return error.PluginWebJsInvalid;
    }
    // `/` separators: the form `std.Build.Dependency.path` takes.
    const owned = try gpa.dupe(u8, path);
    std.mem.replaceScalar(u8, owned, '\\', '/');
    return owned;
}

/// Pure: a non-empty relative path with no `..` component, no drive or
/// leading separator.
pub fn isContainedRelative(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return false;
    if (path.len >= 2 and path[1] == ':') return false;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn structField(zoir: Zoir, node: Zoir.Node.Index, name: []const u8) ?Zoir.Node.Index {
    switch (node.get(&zoir)) {
        .struct_literal => |s| {
            for (s.names, 0..) |n, i| {
                if (std.mem.eql(u8, n.get(&zoir), name)) return s.vals.at(@intCast(i));
            }
            return null;
        },
        else => return null,
    }
}

/// One plugin's parsed declaration and its resolved root, for `order`.
pub const PluginJs = struct {
    plugin_name: []const u8,
    /// The plugin root; absolute paths are compared to drop duplicates.
    root: []const u8,
    decl: Declaration,
};

/// Pure: the entries of `plugins`, in plugin order then declaration order,
/// libraries and pre files each keeping that order. A file whose joined path
/// was already collected (same kind or not) is passed once, at its first
/// place. Paths are duplicated into `gpa`.
pub fn order(gpa: std.mem.Allocator, plugins: []const PluginJs) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    errdefer {
        for (out.items) |e| gpa.free(e.path);
        out.deinit(gpa);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen.deinit(gpa);
    }
    for (plugins) |p| {
        for ([_]Kind{ .library, .pre }) |kind| {
            const paths = switch (kind) {
                .library => p.decl.library,
                .pre => p.decl.pre,
            };
            for (paths) |rel| {
                const joined = try std.fs.path.resolveAlloc(gpa, &.{ p.root, rel });
                if (seen.contains(joined)) {
                    gpa.free(joined);
                    continue;
                }
                try seen.put(gpa, joined, {});
                const path = try gpa.dupe(u8, rel);
                errdefer gpa.free(path);
                try out.append(gpa, .{ .plugin_name = p.plugin_name, .path = path, .kind = kind });
            }
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Collect the JavaScript every declared plugin ships for a wasm generate.
/// Empty on other targets (they ignore `.web_js`) and when no plugin
/// declares any. Fails on an invalid block or a file that does not exist.
/// Free with `freeEntries`.
pub fn collect(gpa: std.mem.Allocator, cfg: config.ProjectConfig, project_dir: []const u8) ![]const Entry {
    if (cfg.platform != .wasm) return &.{};
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    var plugins: std.ArrayList(PluginJs) = .empty;
    defer {
        for (plugins.items) |p| {
            gpa.free(p.root);
            p.decl.deinit(gpa);
        }
        plugins.deinit(gpa);
    }
    for (cfg.plugins) |plugin| {
        // A plugin that cannot be resolved fails elsewhere in the pipeline.
        const root = cache.resolvePlugin(gpa, plugin, project_dir) catch continue;
        var keep_root = false;
        defer if (!keep_root) gpa.free(root);

        const manifest_path = try std.fs.path.join(gpa, &.{ root, "plugin.labelle" });
        defer gpa.free(manifest_path);
        const source = cwd.readFileAllocOptions(io, manifest_path, gpa, .limited(1024 * 1024), .of(u8), 0) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer gpa.free(source);
        const decl = (try parse(gpa, source, plugin.name)) orelse continue;
        errdefer decl.deinit(gpa);
        for ([_][]const []const u8{ decl.library, decl.pre }) |paths| for (paths) |rel| {
            const abs = try std.fs.path.join(gpa, &.{ root, rel });
            defer gpa.free(abs);
            const stat = cwd.statFile(io, abs, .{}) catch |err| switch (err) {
                error.FileNotFound => return missingFile(plugin.name, rel, abs),
                else => return err,
            };
            if (stat.kind != .file) return missingFile(plugin.name, rel, abs);
        };
        try plugins.append(gpa, .{ .plugin_name = plugin.name, .root = root, .decl = decl });
        keep_root = true;
    }
    return order(gpa, plugins.items);
}

fn missingFile(plugin_name: []const u8, rel: []const u8, abs: []const u8) Error {
    std.debug.print(
        "labelle-assembler: plugin '{s}': `.web_js` names \"{s}\", which is not a file ({s}).\n",
        .{ plugin_name, rel, abs },
    );
    return error.PluginWebJsFileMissing;
}

/// The platform provider hook's import name in the generated build.zig.
/// MUST agree with `build_zig.zig`'s `emitPlatformConfigure`.
const provider_hook = "platform_provider_build_hook";

/// Emit the provider's `link` stage call, after the backend's `post_wire`.
/// Nothing without entries, so a project without plugin JavaScript keeps a
/// byte-identical build.zig. A provider whose hook has no `link` stage stops
/// the build with a compile error that names the fix.
pub fn emitLinkCall(w: anytype, entries: []const Entry) !void {
    if (entries.len == 0) return;
    try w.writeAll(
        \\
        \\    // Plugin JavaScript (labelle-assembler#1024): the platform provider's
        \\    // `link` stage adds it to the emcc link step post_wire created
        \\    // (labelle-web#61).
        \\    if (!@hasDecl(
    ++ provider_hook ++
        \\, "link")) @compileError("plugins declare JavaScript (`.web_js`) for this web build, but the platform provider's platform.hook.zig has no `link` stage: use a labelle-web release with plugin JavaScript support (labelle-web#61)");
        \\
    );
    try w.writeAll("    " ++ provider_hook ++ ".link(b, .{ .platform = .wasm, .web_js = .{\n");
    for ([_]Kind{ .library, .pre }) |kind| {
        try w.print("        .{s} = &[_]std.Build.LazyPath{{", .{@tagName(kind)});
        var any = false;
        for (entries) |e| {
            if (e.kind != kind) continue;
            try w.print("\n            plugin_{s}_dep.path(\"{f}\"),", .{ e.plugin_name, std.zig.fmtString(e.path) });
            any = true;
        }
        try w.writeAll(if (any) "\n        },\n" else "},\n");
    }
    try w.writeAll("    } });\n");
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn parseFor(source: [:0]const u8) !?Declaration {
    return parse(testing.allocator, source, "p");
}

test "parse: absent, empty, single path and lists" {
    try testing.expect((try parseFor(".{ .name = \"p\" }")) == null);
    const empty = (try parseFor(".{ .web_js = .{} }")).?;
    defer empty.deinit(testing.allocator);
    try testing.expect(empty.isEmpty());

    const one = (try parseFor(".{ .web_js = .{ .library = \"web/a.lib.js\" } }")).?;
    defer one.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), one.library.len);
    try testing.expectEqualStrings("web/a.lib.js", one.library[0]);
    try testing.expectEqual(@as(usize, 0), one.pre.len);

    const lists = (try parseFor(".{ .web_js = .{ .library = .{ \"a.js\", \"b.js\" }, .pre = .{\"web\\\\c.js\"} } }")).?;
    defer lists.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), lists.library.len);
    try testing.expectEqualStrings("b.js", lists.library[1]);
    try testing.expectEqualStrings("web/c.js", lists.pre[0]); // `/` separators
}

test "parse: unknown keys, wrong shapes and escaping paths are refused" {
    try testing.expectError(error.PluginWebJsInvalid, parseFor(".{ .web_js = .{ .libary = \"a.js\" } }"));
    try testing.expectError(error.PluginWebJsInvalid, parseFor(".{ .web_js = \"a.js\" }"));
    try testing.expectError(error.PluginWebJsInvalid, parseFor(".{ .web_js = .{ .pre = 3 } }"));
    try testing.expectError(error.PluginWebJsInvalid, parseFor(".{ .web_js = .{ .pre = .{ \"a.js\", 3 } } }"));
    try testing.expectError(error.PluginWebJsInvalid, parseFor(".{ .web_js = .{ .pre = \"../x.js\" } }"));
    try testing.expectError(error.PluginWebJsInvalid, parseFor(".{ .web_js = .{ .pre = \"/abs/x.js\" } }"));
    try testing.expectError(error.PluginWebJsInvalid, parseFor(".{ .web_js = .{ .pre = \"C:/x.js\" } }"));
}

test "isContainedRelative" {
    try testing.expect(isContainedRelative("web/a.js"));
    try testing.expect(isContainedRelative("a..b.js"));
    try testing.expect(!isContainedRelative(""));
    try testing.expect(!isContainedRelative("web/../../a.js"));
    try testing.expect(!isContainedRelative("\\a.js"));
}

test "order: plugin order, then declaration order; a repeated file once" {
    const a: PluginJs = .{ .plugin_name = "a", .root = "/p/a", .decl = .{
        .library = &.{ "web/a1.lib.js", "web/a2.lib.js" },
        .pre = &.{"web/a.pre.js"},
    } };
    const b: PluginJs = .{ .plugin_name = "b", .root = "/p/b", .decl = .{
        .library = &.{ "web/b.lib.js", "web/./b.lib.js" },
        .pre = &.{},
    } };
    const entries = try order(testing.allocator, &.{ a, b });
    defer freeEntries(testing.allocator, entries);
    const want = [_]struct { []const u8, []const u8, Kind }{
        .{ "a", "web/a1.lib.js", .library },
        .{ "a", "web/a2.lib.js", .library },
        .{ "a", "web/a.pre.js", .pre },
        .{ "b", "web/b.lib.js", .library },
    };
    try testing.expectEqual(want.len, entries.len);
    for (want, entries) |wnt, e| {
        try testing.expectEqualStrings(wnt[0], e.plugin_name);
        try testing.expectEqualStrings(wnt[1], e.path);
        try testing.expectEqual(wnt[2], e.kind);
    }
}

test "emitLinkCall: nothing without entries; libraries then pre files, in order" {
    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    try emitLinkCall(&buf.writer, &.{});
    try testing.expectEqualStrings("", buf.written());

    try emitLinkCall(&buf.writer, &.{
        .{ .plugin_name = "gamepad", .path = "web/gamepad.pre.js", .kind = .pre },
        .{ .plugin_name = "gamepad", .path = "web/gamepad.lib.js", .kind = .library },
        .{ .plugin_name = "other", .path = "web/other.lib.js", .kind = .library },
    });
    const out = buf.written();
    try testing.expect(std.mem.indexOf(u8, out, "@hasDecl(platform_provider_build_hook, \"link\")") != null);
    try testing.expect(std.mem.indexOf(u8, out,
        \\    platform_provider_build_hook.link(b, .{ .platform = .wasm, .web_js = .{
        \\        .library = &[_]std.Build.LazyPath{
        \\            plugin_gamepad_dep.path("web/gamepad.lib.js"),
        \\            plugin_other_dep.path("web/other.lib.js"),
        \\        },
        \\        .pre = &[_]std.Build.LazyPath{
        \\            plugin_gamepad_dep.path("web/gamepad.pre.js"),
        \\        },
        \\    } });
        \\
    ) != null);
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "collect: wasm only, project order, a missing file names the plugin and path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "pad/web");
    try tmp.dir.createDirPath(io, "audio/web");
    try tmp.dir.createDirPath(io, "plain");
    try writeTestFile(tmp.dir, "pad/plugin.labelle", ".{ .name = \"pad\", .web_js = .{ .library = \"web/pad.lib.js\", .pre = \"web/pad.pre.js\" } }");
    try writeTestFile(tmp.dir, "pad/web/pad.lib.js", "");
    try writeTestFile(tmp.dir, "pad/web/pad.pre.js", "");
    try writeTestFile(tmp.dir, "audio/plugin.labelle", ".{ .name = \"audio\", .web_js = .{ .library = .{\"web/audio.lib.js\"} } }");
    try writeTestFile(tmp.dir, "audio/web/audio.lib.js", "");
    try writeTestFile(tmp.dir, "plain/plugin.labelle", ".{ .name = \"plain\", .manifest_version = 1 }");

    const project_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(project_dir);
    const plugins = [_]config.PluginDep{
        .{ .name = "audio", .repo = "@audio" },
        .{ .name = "plain", .repo = "@plain" },
        .{ .name = "pad", .repo = "@pad" },
    };

    // Desktop ignores `.web_js`, silently.
    const none = try collect(testing.allocator, .{ .name = "t", .platform = .desktop, .plugins = &plugins }, project_dir);
    defer freeEntries(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);

    const entries = try collect(testing.allocator, .{ .name = "t", .platform = .wasm, .plugins = &plugins }, project_dir);
    defer freeEntries(testing.allocator, entries);
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("audio", entries[0].plugin_name);
    try testing.expectEqualStrings("web/audio.lib.js", entries[0].path);
    try testing.expectEqualStrings("pad", entries[1].plugin_name);
    try testing.expectEqual(Kind.library, entries[1].kind);
    try testing.expectEqual(Kind.pre, entries[2].kind);

    // A declared file that does not exist.
    try tmp.dir.deleteFile(io, "pad/web/pad.pre.js");
    try testing.expectError(error.PluginWebJsFileMissing, collect(testing.allocator, .{ .name = "t", .platform = .wasm, .plugins = &plugins }, project_dir));
    // A directory is not a file either.
    try tmp.dir.createDirPath(io, "pad/web/pad.pre.js");
    try testing.expectError(error.PluginWebJsFileMissing, collect(testing.allocator, .{ .name = "t", .platform = .wasm, .plugins = &plugins }, project_dir));
}
