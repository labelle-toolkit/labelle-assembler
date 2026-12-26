//! The latest PUBLISHED release of a package, looked up over the network
//! (labelle-assembler#1052): what `init` pins a new project's backend to and
//! what `upgrade backend` with no version moves to. The assembler carries no
//! backend version of its own, so there is nothing to fall back to offline:
//! the caller asks for an explicit version instead.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");

pub const Error = error{ OutOfMemory, LookupFailed };

/// `MAJOR.MINOR.PATCH` of `repo`'s latest release. GitHub answers
/// `<repo>/releases/latest` with a redirect to that release's tag page, and
/// never picks a draft or a pre-release. `curl`, as for the archives
/// (`cache/fetch.zig`).
pub fn lookup(arena: std.mem.Allocator, repo: []const u8) Error![]const u8 {
    const url = try arena.print("https://{s}/releases/latest", .{config.normalizeRemote(repo)});
    const null_device = if (builtin.os.tag == .windows) "NUL" else "/dev/null";
    const result = std.process.run(arena, config.globalIo(), .{
        .argv = &.{ "curl", "-sSfI", "--max-time", "20", "--retry", "2", "-o", null_device, "-w", "%{redirect_url}", url },
    }) catch return error.LookupFailed;
    switch (result.term) {
        .exited => |code| if (code != 0) return error.LookupFailed,
        else => return error.LookupFailed,
    }
    return versionFromRedirect(result.stdout) orelse error.LookupFailed;
}

/// `https://github.com/o/r/releases/tag/v1.2.3` → `1.2.3`; null for anything
/// that is not a plain release tag (a repo with no release redirects to
/// `/releases`).
fn versionFromRedirect(location: []const u8) ?[]const u8 {
    const marker = "/releases/tag/v";
    const trimmed = std.mem.trim(u8, location, " \t\r\n");
    const at = std.mem.indexOf(u8, trimmed, marker) orelse return null;
    const version = trimmed[at + marker.len ..];
    const v = std.SemanticVersion.parse(version) catch return null;
    if (v.pre != null or v.build != null or !config.isTagVersion(version)) return null;
    return version;
}

test "versionFromRedirect: a release tag, nothing else" {
    try std.testing.expectEqualStrings("0.62.0", versionFromRedirect("https://github.com/labelle-toolkit/labelle-bgfx/releases/tag/v0.62.0\n").?);
    for ([_][]const u8{
        "",
        "https://github.com/o/r/releases",
        "https://github.com/o/r/releases/tag/nightly",
        "https://github.com/o/r/releases/tag/v1.2",
        "https://github.com/o/r/releases/tag/v1.2.3-rc.1",
        "https://github.com/login?return_to=x",
    }) |bad| try std.testing.expect(versionFromRedirect(bad) == null);
}
