//! JSON string escaping for the hand-written sidecar writers.

const std = @import("std");

/// Write a JSON string literal: wraps in double quotes, escapes the bytes JSON
/// requires (`"`, `\`, control chars below 0x20) and passes the rest through
/// (JSON is UTF-8 itself).
pub fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    try writeJsonStringBody(w, s);
    try w.writeByte('"');
}

/// The escaped body of a string, without the quotes, for a string built from
/// several pieces.
pub fn writeJsonStringBody(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
}

test "writeJsonString escapes what JSON requires" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try writeJsonString(&aw.writer, "a\"b\\c\n\x01é");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u0001é\"", aw.written());
}
