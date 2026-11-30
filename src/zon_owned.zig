//! ZON parsing whose result is owned by a general-purpose allocator.
//!
//! Zig 0.17 made `std.zon.parse` arena-only: `fromSlice` takes a `gpa` for
//! scratch and an `arena` for the result and the diagnostics, and both
//! `fromSliceAlloc` and `free` are gone. The assembler hands parsed configs
//! and manifests around by value and frees them field by field (many callers
//! also merge parsed values with ones they built themselves), so it keeps the
//! 0.16 ownership model here instead of threading an arena through every
//! owner:
//!
//!   * `fromSliceAlloc` / `fromZoirNodeAlloc` return a value in which every
//!     slice and pointer is its own `gpa` allocation;
//!   * `free` releases such a value;
//!   * `Diagnostics` owns its messages and is released with `deinit`.
//!
//! The parse runs twice. The first pass goes into a scratch arena: it
//! validates the source and produces the diagnostics, and whatever a failed
//! parse had half-built dies with the arena. Only a source that parsed cleanly
//! is parsed again with `gpa` as the result allocator, where the std parser
//! makes exactly one allocation per slice, string and pointer in the result.
//! That second pass can only fail on OOM.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Zoir = std.zig.Zoir;
const ZonGen = std.zig.ZonGen;

pub const Options = struct {
    /// If true, unknown fields do not error.
    ignore_unknown_fields: bool = false,
};

/// Why a parse returned `error.ParseZon`. Initialize to `.{}`.
pub const Diagnostics = struct {
    arena: ?std.heap.ArenaAllocator = null,
    errors: []const Error = &.{},

    pub const Error = std.zon.parse.Diagnostics.Error;

    pub fn deinit(self: *Diagnostics, gpa: Allocator) void {
        _ = gpa;
        if (self.arena) |arena| arena.deinit();
        self.* = .{};
    }

    /// One `line:col: error: message` line per error, each followed by its
    /// `line:col: note: message` lines.
    pub fn format(self: *const Diagnostics, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.errors) |e| {
            try w.print("{d}:{d}: error: {s}\n", .{ e.loc.line + 1, e.loc.column + 1, e.msg });
            for (e.notes) |note| {
                try w.print("{d}:{d}: note: {s}\n", .{ note.loc.line + 1, note.loc.column + 1, note.msg });
            }
        }
    }
};

/// Parses `source` into a `T` owned by `gpa`. Release it with `free`.
///
/// On `error.ParseZon` the explanation is stored in `diag` when it is not
/// null; the caller releases it with `Diagnostics.deinit`.
pub fn fromSliceAlloc(
    T: type,
    gpa: Allocator,
    source: [:0]const u8,
    diag: ?*Diagnostics,
    options: Options,
) error{ OutOfMemory, ParseZon }!T {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    var keep_scratch = false;
    defer if (!keep_scratch) scratch.deinit();

    var std_diag: std.zon.parse.Diagnostics = undefined;
    _ = std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = scratch.allocator(),
        .source = source,
        .diagnostics = &std_diag,
        .ignore_unknown_fields = options.ignore_unknown_fields,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (diag) |d| {
                d.* = .{ .arena = scratch, .errors = std_diag.errors };
                keep_scratch = true;
            }
            return error.ParseZon;
        },
    };

    return std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = gpa,
        .source = source,
        .diagnostics = &std_diag,
        .ignore_unknown_fields = options.ignore_unknown_fields,
    });
}

/// Like `fromSliceAlloc`, for one node of an already generated `Zoir`.
pub fn fromZoirNodeAlloc(
    T: type,
    gpa: Allocator,
    ast: Ast,
    zoir: Zoir,
    node: Zoir.Node.Index,
    diag: ?*Diagnostics,
    options: Options,
) error{ OutOfMemory, ParseZon }!T {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    var keep_scratch = false;
    defer if (!keep_scratch) scratch.deinit();

    var std_diag: std.zon.parse.Diagnostics = undefined;
    _ = std.zon.parse.fromZoir(T, .{
        .arena = scratch.allocator(),
        .ast = &ast,
        .zoir = &zoir,
        .node = node,
        .diagnostics = &std_diag,
        .ignore_unknown_fields = options.ignore_unknown_fields,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (diag) |d| {
                d.* = .{ .arena = scratch, .errors = std_diag.errors };
                keep_scratch = true;
            }
            return error.ParseZon;
        },
    };

    return std.zon.parse.fromZoir(T, .{
        .arena = gpa,
        .ast = &ast,
        .zoir = &zoir,
        .node = node,
        .diagnostics = &std_diag,
        .ignore_unknown_fields = options.ignore_unknown_fields,
    });
}

/// Releases a value returned by `fromSliceAlloc` / `fromZoirNodeAlloc`, or one
/// built the same way (every slice and pointer its own `gpa` allocation).
pub fn free(gpa: Allocator, value: anytype) void {
    const Value = @TypeOf(value);
    switch (@typeInfo(Value)) {
        .bool, .int, .float, .@"enum", .void => {},
        .pointer => |pointer| switch (pointer.size) {
            .one => {
                free(gpa, value.*);
                gpa.destroy(value);
            },
            .slice => {
                for (value) |item| free(gpa, item);
                gpa.free(value);
            },
            .many, .c => comptime unreachable,
        },
        .array => for (value) |elem| free(gpa, elem),
        .vector => |vector| {
            const array: [vector.len]vector.child = value;
            for (array) |elem| free(gpa, elem);
        },
        .@"struct" => |info| inline for (info.field_names) |name| {
            free(gpa, @field(value, name));
        },
        .@"union" => |info| if (info.tag_type == null) {
            if (comptime requiresAllocator(Value)) unreachable;
        } else switch (value) {
            inline else => |_, tag| free(gpa, @field(value, @tagName(tag))),
        },
        .optional => if (value) |some| free(gpa, some),
        else => comptime unreachable,
    }
}

fn requiresAllocator(T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .array => |array| array.len > 0 and requiresAllocator(array.child),
        .@"struct" => |info| inline for (info.field_types) |F| {
            if (requiresAllocator(F)) break true;
        } else false,
        .@"union" => |info| inline for (info.field_types) |F| {
            if (requiresAllocator(F)) break true;
        } else false,
        .optional => |optional| requiresAllocator(optional.child),
        .vector => |vector| vector.len > 0 and requiresAllocator(vector.child),
        else => false,
    };
}

test "fromSliceAlloc: the result is gpa-owned and `free` releases all of it" {
    const gpa = std.testing.allocator;
    const Inner = struct { name: []const u8, tags: []const []const u8 = &.{} };
    const T = struct { title: [:0]const u8, items: []const Inner, extra: ?*const Inner = null };
    const parsed = try fromSliceAlloc(T, gpa,
        \\.{ .title = "t", .items = .{ .{ .name = "a", .tags = .{ "x", "y" } }, .{ .name = "b" } }, .extra = .{ .name = "e" } }
    , null, .{});
    defer free(gpa, parsed);
    try std.testing.expectEqualStrings("t", parsed.title);
    try std.testing.expectEqualStrings("y", parsed.items[0].tags[1]);
    try std.testing.expectEqualStrings("e", parsed.extra.?.name);
}

test "fromSliceAlloc: a failed parse leaks nothing and renders line:col diagnostics" {
    const gpa = std.testing.allocator;
    const T = struct { name: []const u8, items: []const []const u8 = &.{} };
    // Without diagnostics: the half-built result must not leak.
    try std.testing.expectError(error.ParseZon, fromSliceAlloc(T, gpa, ".{ .name = \"n\", .items = .{ \"a\", 1 } }", null, .{}));
    var diag: Diagnostics = .{};
    defer diag.deinit(gpa);
    try std.testing.expectError(error.ParseZon, fromSliceAlloc(T, gpa, ".{ .name = \"n\",\n  .typo = 1 }", &diag, .{}));
    const rendered = try gpa.print("{f}", .{&diag});
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.startsWith(u8, rendered, "2:4: error: unexpected field 'typo'\n"));
    try std.testing.expect(std.mem.indexOf(u8, rendered, ": note: ") != null);
}
