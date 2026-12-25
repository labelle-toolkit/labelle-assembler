//! backend_registry — a backend's package layout, location and identity.
//!
//! A backend is a package the project names (`.backend_package`). Its zon dep
//! and link names are derived from the name the project gives it
//! (`labelle_{name}` / `labelle-{name}`), and it lives wherever a plugin can.
//! Nothing here knows a particular backend.

const std = @import("std");
const config = @import("config.zig");
const cache = @import("cache.zig");
const legacy_backends = @import("legacy_backends.zig");

/// Package-layout facts for a single backend, derived from its canonical name.
/// The `zon_name` / `link_name` fields are allocator-owned (built
/// by `lookup`); free them with `free`.
pub const BackendInfo = struct {
    /// Canonical backend name, e.g. "bgfx". Borrowed — points at the caller's
    /// input string, NOT allocator-owned (so `free` leaves it alone).
    name: []const u8,
    /// ZON dependency identifier: `labelle_{name}`. Allocator-owned.
    zon_name: []const u8,
    /// build.zig link/module name: `labelle-{name}`. Allocator-owned.
    link_name: []const u8,
};

/// The package-layout facts for a backend name. The
/// returned `BackendInfo`'s `zon_name` / `link_name` are
/// allocator-owned; free them with `free`. `name` borrows the caller's slice.
pub fn lookup(allocator: std.mem.Allocator, name: []const u8) !BackendInfo {
    // Allocate incrementally with errdefer so a mid-sequence OOM doesn't leak the
    // fields already allocated (the struct never returns, so callers never `free`).
    const zon_name = try allocator.print("labelle_{s}", .{name});
    errdefer allocator.free(zon_name);
    const link_name = try allocator.print("labelle-{s}", .{name});
    return .{ .name = name, .zon_name = zon_name, .link_name = link_name };
}

/// Free the allocator-owned fields of an `info` returned by `lookup`.
/// (`name` is borrowed and is left untouched.)
pub fn free(allocator: std.mem.Allocator, info: BackendInfo) void {
    allocator.free(info.zon_name);
    allocator.free(info.link_name);
}

/// The backend package's directory on disk: `local:`/`@libs/` checkouts and
/// fetched repos, exactly as a plugin resolves (`cache.resolvePlugin`). The
/// one place every consumer gets it from. Caller owns the returned path.
pub fn resolveBackendPackage(
    allocator: std.mem.Allocator,
    cfg: config.ProjectConfig,
    project_dir: ?[]const u8,
) ![]const u8 {
    return cache.resolvePlugin(allocator, cfg.backend_package, project_dir);
}

// ── Provider identity & collision (RFC §1616, ecosystem-hardening #453) ──
//
// Once `.backend_package = .{ .repo = "github:someone/labelle-vulkan" }` is
// legal, bare backend names collide across vendors. Each provider declares a
// canonical `<namespace>.<name>` ID in its manifest; the reserved `labelle.`
// namespace is the official-provider marker (the `labelle-toolkit` org owns
// it). These checks make that identity explicit and namespaced instead of
// assuming a closed enum — the provider-graph analog of the core-diamond
// unification check.
//
// The identity errors:
//   error.ReservedProviderNamespace — a third party claims a `labelle.*` ID
//                                       (namespace `labelle`, repo NOT under
//                                       github.com/labelle-toolkit/ and not a
//                                       trusted local dev checkout).
//   error.ProviderIdDrift           — an official labelle-<name> repo whose
//                                       manifest `.id` ≠ `labelle.<name>`.
//   error.MalformedProviderId       — an `.id` with no `.` (not `<ns>.<name>`).
//   error.ProviderIdCollision       — two resolved providers share one ID.

/// True when a repo string denotes an OFFICIAL (labelle-toolkit-owned) source
/// or a trusted LOCAL dev checkout. Local (`local:` / `@`) repos are exempt
/// from the reserved-namespace rule so a `local:backends/bgfx_v2` dev override
/// can legitimately be `labelle.bgfx`. A remote repo is official iff its URL
/// is under the `labelle-toolkit/` org.
pub fn repoIsOfficialOrLocal(repo: []const u8) bool {
    if (config.PluginDep.isLocal(.{ .name = "", .repo = repo })) return true;
    // A remote repo is official iff it is OWNED by the `labelle-toolkit` org —
    // i.e. its URL STARTS with one of the supported owner-prefixed forms. A bare
    // `indexOf("labelle-toolkit/")` was too loose: it also matched a hostile URL
    // that merely CONTAINS that path segment (e.g.
    // `https://evil.com/labelle-toolkit/x`), letting any repo claim the reserved
    // `labelle.*` namespace. Anchoring on the host+owner prefix closes that.
    const official_prefixes = [_][]const u8{
        "https://github.com/labelle-toolkit/",
        "git@github.com:labelle-toolkit/",
        "github:labelle-toolkit/",
        // Scheme-less form used by the enum-shorthand `builtinProvider` defaults.
        "github.com/labelle-toolkit/",
    };
    for (official_prefixes) |prefix| {
        if (std.mem.startsWith(u8, repo, prefix)) return true;
    }
    return false;
}

/// Validate the resolved backend provider's identity against `manifest_id`
/// (the `.id` from its `backend.manifest.zon`, or null when it ships none).
///
/// Rules (RFC §1629-1637):
///   - a third party claiming `labelle.*` → `error.ReservedProviderNamespace`.
///   - an official labelle-<name> repo whose `.id` ≠ `labelle.<name>` →
///     `error.ProviderIdDrift`.
///   - an `.id` that isn't `<namespace>.<name>` → `error.MalformedProviderId`.
///
/// Back-compat: `manifest_id == null` is NOT an error. An official repo
/// derives `labelle.<name>` silently; any other backend is WARNED.
pub fn validateProviderIdentity(cfg: config.ProjectConfig, manifest_id: ?[]const u8) !void {
    const name = cfg.backendName();

    const id = manifest_id orelse {
        if (legacy_backends.of(cfg.backend_package) == null) {
            std.log.warn(
                "labelle-assembler: external backend '{s}' (backend_package) ships no `.id` in its backend.manifest.zon; deriving '{s}' for now (a future release will require an explicit canonical `<namespace>.<name>` id).",
                .{ name, name },
            );
        }
        return;
    };

    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    checkProviderIdentity(cfg, id, &w) catch |err| {
        std.debug.print("{s}\n", .{w.buffered()});
        return err;
    };
}

pub const IdentityError = error{ MalformedProviderId, ReservedProviderNamespace, ProviderIdDrift };

/// The pure core of `validateProviderIdentity` for a present `id`: on a
/// violation, writes the diagnostic to `w` (no trailing newline) and returns
/// the error; writes nothing otherwise. Shared with `describe` (labelle-cli
/// #471 D1), which reports the diagnostic as its `reason` instead of printing.
pub fn checkProviderIdentity(cfg: config.ProjectConfig, id: []const u8, w: *std.Io.Writer) IdentityError!void {
    const bp = cfg.backend_package;

    const dot = std.mem.indexOfScalar(u8, id, '.') orelse {
        w.print(
            "labelle-assembler: backend provider id '{s}' is not a canonical '<namespace>.<name>' (e.g. 'labelle.bgfx', 'acme.vulkan').",
            .{id},
        ) catch {};
        return error.MalformedProviderId;
    };
    // A dot alone isn't enough: `.bgfx` (empty namespace, dot == 0) and
    // `labelle.` (empty name, dot is the last byte) are BOTH malformed —
    // `<namespace>.<name>` requires a non-empty half on each side.
    if (dot == 0 or dot + 1 == id.len) {
        w.print(
            "labelle-assembler: backend provider id '{s}' is not a canonical '<namespace>.<name>' — both the namespace and the name must be non-empty (e.g. 'labelle.bgfx').",
            .{id},
        ) catch {};
        return error.MalformedProviderId;
    }
    const namespace = id[0..dot];

    if (std.mem.eql(u8, namespace, "labelle") and !repoIsOfficialOrLocal(bp.repo)) {
        w.print(
            "labelle-assembler: backend provider '{s}' claims the reserved 'labelle.*' namespace but resolves from '{s}',\n  which is not an official labelle-toolkit repo. The 'labelle.' namespace is reserved for official\n  providers; use a '<vendor>.<name>' id instead.",
            .{ id, bp.repo },
        ) catch {};
        return error.ReservedProviderNamespace;
    }

    if (legacy_backends.of(bp)) |official| {
        const prefix = "labelle.";
        const matches = std.mem.startsWith(u8, id, prefix) and
            std.mem.eql(u8, id[prefix.len..], @tagName(official));
        if (!matches) {
            w.print(
                "labelle-assembler: the official package '{s}' declares id '{s}',\n  but it is 'labelle.{s}'. Fix the `.id` in its backend.manifest.v2.zon.",
                .{ bp.repo, id, @tagName(official) },
            ) catch {};
            return error.ProviderIdDrift;
        }
    }
}

/// Detect a canonical-ID collision across the full resolved provider set
/// (RFC §1634): two providers claiming the same `<namespace>.<name>` is a hard
/// error, not a silent last-wins. Today the provider set is effectively the
/// single render backend, so this is future-proofing for when plugins/audio
/// providers also carry identities — but it is the one place the whole set is
/// cross-checked, mirroring the core-diamond unification check.
/// Gate the PRIVILEGED callback-lifecycle blocks (#461). `android_register =
/// .bgfx_shell` emits assembler-owned Zig that references backend-PRIVATE
/// symbols (the bgfx NativeActivity-shell register). Selecting it moved from
/// the `cfg.backend` enum to manifest data (#461), so this restores the safety
/// the enum implicitly provided: only a reserved `labelle.*` provider may
/// declare them. `validateProviderIdentity` separately enforces `labelle.*` ⟹
/// official/local repo, so a namespace check here suffices — a hostile
/// `labelle.evil` from a non-official repo is rejected there, an `acme.*`
/// declaring a privileged block is rejected here. An unprivileged third-party
/// callback backend keeps the empty-preview / no-register / stub-dispatch
/// defaults and never trips this.
pub fn assertLifecyclePrivilege(
    cfg: config.ProjectConfig,
    declares_privileged: bool,
    manifest_id: ?[]const u8,
) !void {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    checkLifecyclePrivilege(cfg, declares_privileged, manifest_id, &w) catch |err| {
        std.debug.print("{s}\n", .{w.buffered()});
        return err;
    };
}

/// The pure core of `assertLifecyclePrivilege`: on a violation, writes the
/// diagnostic to `w` (no trailing newline) and returns the error. Shared with
/// `describe` through `provider_contracts.checkProvider`.
pub fn checkLifecyclePrivilege(
    cfg: config.ProjectConfig,
    declares_privileged: bool,
    manifest_id: ?[]const u8,
    w: *std.Io.Writer,
) error{PrivilegedLifecycleRequiresReservedNamespace}!void {
    if (!declares_privileged) return;
    _ = cfg;
    const id = manifest_id orelse {
        w.writeAll(
            "labelle-assembler: a backend provider declares a PRIVILEGED lifecycle block " ++
                "(bgfx shell) but ships no canonical `.id`. Those blocks emit " ++
                "backend-private Zig and are reserved to the official `labelle.*` namespace.",
        ) catch {};
        return error.PrivilegedLifecycleRequiresReservedNamespace;
    };
    const dot = std.mem.indexOfScalar(u8, id, '.') orelse id.len;
    if (!std.mem.eql(u8, id[0..dot], "labelle")) {
        w.print(
            "labelle-assembler: backend provider '{s}' declares a PRIVILEGED lifecycle block " ++
                "(`android_register = .bgfx_shell`), but those emit " ++
                "backend-private Zig and are reserved to the official `labelle.*` namespace. A " ++
                "third-party callback backend uses the unprivileged defaults (empty preview, no " ++
                "Android register, input-dispatch stub).",
            .{id},
        ) catch {};
        return error.PrivilegedLifecycleRequiresReservedNamespace;
    }
}

pub fn checkProviderIdCollisions(ids: []const []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    findProviderIdCollision(ids, &w) catch |err| {
        std.debug.print("{s}\n", .{w.buffered()});
        return err;
    };
}

/// The pure core of `checkProviderIdCollisions` (writes the diagnostic to `w`).
pub fn findProviderIdCollision(ids: []const []const u8, w: *std.Io.Writer) error{ProviderIdCollision}!void {
    for (ids, 0..) |a, i| {
        for (ids[i + 1 ..]) |b| {
            if (std.mem.eql(u8, a, b)) {
                w.print(
                    "labelle-assembler: two resolved providers claim the same canonical id '{s}'. Provider ids must be globally unique.",
                    .{a},
                ) catch {};
                return error.ProviderIdCollision;
            }
        }
    }
}

// ── Tests ────────────────────────────────────────────────────────────

test "lookup derives the package convention for a built-in name" {
    const alloc = std.testing.allocator;
    const info = try lookup(alloc, "bgfx");
    defer free(alloc, info);

    try std.testing.expectEqualStrings("bgfx", info.name);
    try std.testing.expectEqualStrings("labelle_bgfx", info.zon_name);
    try std.testing.expectEqualStrings("labelle-bgfx", info.link_name);
}

test "lookup works for any name" {
    const alloc = std.testing.allocator;
    const info = try lookup(alloc, "fictional");
    defer free(alloc, info);

    try std.testing.expectEqualStrings("fictional", info.name);
    try std.testing.expectEqualStrings("labelle_fictional", info.zon_name);
    try std.testing.expectEqualStrings("labelle-fictional", info.link_name);
}

// ── External-backend (open-config) tests ─────────────────────────────
// The open-config seam (epic #386 Phase 5): a backend named by string +
// package (PluginDep) instead of the closed `config.Backend` enum.

test "open-config: resolveBackendPackage routes an external backend to its local checkout" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A project dir with a sibling external-backend checkout next to it:
    //   tmp/project/      (project_dir)
    //   tmp/stubbackend/  (the external backend package)
    try tmp.dir.createDirPath(std.testing.io, "project");
    try tmp.dir.createDirPath(std.testing.io, "stubbackend");

    const project_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "project", alloc);
    defer alloc.free(project_abs);
    const stub_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "stubbackend", alloc);
    defer alloc.free(stub_abs);

    const cfg = config.ProjectConfig{
        .name = "stubgame",
        .backend_package = .{ .name = "stubbackend", .repo = "local:../stubbackend" },
    };

    const resolved = try resolveBackendPackage(alloc, cfg, project_abs);
    defer alloc.free(resolved);

    try std.testing.expectEqualStrings(stub_abs, resolved);
    try std.testing.expect(std.mem.indexOf(u8, resolved, "/backends/") == null);
}

// ── Provider identity & collision tests (RFC §1616, #453) ────────────

test "identity: a third party claiming labelle.* is rejected" {
    // External backend_package resolving from a NON-labelle-toolkit remote repo
    // may not claim the reserved `labelle.` namespace.
    const cfg = config.ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "vulkan", .repo = "github:someone/labelle-vulkan" },
    };
    try std.testing.expectError(
        error.ReservedProviderNamespace,
        validateProviderIdentity(cfg, "labelle.vulkan"),
    );
}

test "identity: a local dev checkout may legitimately be labelle.*" {
    // The in-tree bgfx_v2 fixture (`local:backends/bgfx_v2`) is
    // labelle.bgfx — local repos are trusted dev overrides, exempt from the
    // reserved-namespace rule.
    const cfg = config.ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "bgfx_v2", .repo = "local:backends/bgfx_v2" },
    };
    try validateProviderIdentity(cfg, "labelle.bgfx");
}

test "identity: a third-party vendor namespace is accepted" {
    const cfg = config.ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "vulkan", .repo = "github:someone/labelle-vulkan" },
    };
    try validateProviderIdentity(cfg, "someone.vulkan");
}

test "identity: an official package whose id drifts from its tag errors" {
    const cfg = config.ProjectConfig{ .name = "g", .backend_package = legacy_backends.lastDefault(.sdl) };
    try std.testing.expectError(
        error.ProviderIdDrift,
        validateProviderIdentity(cfg, "labelle.bgfx"),
    );
}

test "identity: an official package with the matching id is accepted" {
    const cfg = config.ProjectConfig{ .name = "g", .backend_package = legacy_backends.lastDefault(.sdl) };
    try validateProviderIdentity(cfg, "labelle.sdl");
    inline for (@typeInfo(legacy_backends.Backend).@"enum".field_names) |f_name| {
        const c = config.ProjectConfig{ .name = "g", .backend_package = legacy_backends.lastDefault(@field(legacy_backends.Backend, f_name)) };
        const expected = "labelle." ++ f_name;
        try validateProviderIdentity(c, expected);
    }
}

test "identity: a malformed id (no namespace) errors" {
    const cfg = config.ProjectConfig{ .name = "g", .backend_package = legacy_backends.lastDefault(.sdl) };
    try std.testing.expectError(
        error.MalformedProviderId,
        validateProviderIdentity(cfg, "sdlonly"),
    );
}

test "privilege: a third-party declaring a privileged lifecycle block is rejected (#461)" {
    // A non-`labelle.*` backend that declares `android_register = .bgfx_shell`
    // (declares_privileged = true) would emit
    // backend-private Zig it can't satisfy — rejected at validation.
    const cfg = config.ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "vulkan", .repo = "github:someone/labelle-vulkan" },
    };
    try std.testing.expectError(
        error.PrivilegedLifecycleRequiresReservedNamespace,
        assertLifecyclePrivilege(cfg, true, "someone.vulkan"),
    );
    // ...and a privileged declaration with NO canonical id can't prove entitlement.
    try std.testing.expectError(
        error.PrivilegedLifecycleRequiresReservedNamespace,
        assertLifecyclePrivilege(cfg, true, null),
    );
    // An UNprivileged callback backend (declares_privileged = false) is always fine.
    try assertLifecyclePrivilege(cfg, false, "someone.vulkan");
}

test "privilege: a labelle.* provider may declare the privileged blocks (#461)" {
    // The built-in bgfx path: a reserved-namespace id (validated official/
    // local by `validateProviderIdentity`) is entitled to the privileged blocks.
    const cfg = config.ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "bgfx_v2", .repo = "local:backends/bgfx_v2" },
    };
    try assertLifecyclePrivilege(cfg, true, "labelle.bgfx");
}

test "identity: a spoof repo merely CONTAINING labelle-toolkit/ is rejected (#453 security)" {
    // `https://evil.com/labelle-toolkit/x` is NOT owned by the labelle-toolkit
    // org — it just embeds that path segment. It must not be able to claim the
    // reserved `labelle.*` namespace (the old `indexOf` let it through).
    const spoofs = [_][]const u8{
        "https://evil.com/labelle-toolkit/vulkan",
        "git@evil.com:labelle-toolkit/vulkan",
        "https://gitlab.com/notlabelle-toolkit/x", // owner isn't labelle-toolkit
    };
    inline for (spoofs) |repo| {
        const cfg = config.ProjectConfig{
            .name = "g",
            .backend_package = .{ .name = "vulkan", .repo = repo },
        };
        try std.testing.expectError(
            error.ReservedProviderNamespace,
            validateProviderIdentity(cfg, "labelle.vulkan"),
        );
    }
}

test "identity: the real labelle-toolkit owner forms may claim labelle.* (#453 security)" {
    // Every supported OWNER-prefixed remote form is accepted (so the official
    // providers and the scheme-less enum-shorthand defaults still pass).
    const official = [_][]const u8{
        "https://github.com/labelle-toolkit/labelle-vulkan",
        "git@github.com:labelle-toolkit/labelle-vulkan",
        "github:labelle-toolkit/labelle-vulkan",
        "github.com/labelle-toolkit/labelle-vulkan",
    };
    inline for (official) |repo| {
        const cfg = config.ProjectConfig{
            .name = "g",
            .backend_package = .{ .name = "vulkan", .repo = repo },
        };
        try validateProviderIdentity(cfg, "labelle.vulkan");
    }
}

test "identity: an id with an empty namespace or name is malformed (#453)" {
    const cfg = config.ProjectConfig{ .name = "g", .backend_package = legacy_backends.lastDefault(.sdl) };
    // Empty namespace (`.sdl`, dot == 0) and empty name (`labelle.`, dot is
    // the last byte) are both rejected — a lone dot is not `<ns>.<name>`.
    try std.testing.expectError(
        error.MalformedProviderId,
        validateProviderIdentity(cfg, ".sdl"),
    );
    try std.testing.expectError(
        error.MalformedProviderId,
        validateProviderIdentity(cfg, "labelle."),
    );
}

test "identity: back-compat — an official package with no id derives silently (no error)" {
    const cfg = config.ProjectConfig{ .name = "g", .backend_package = legacy_backends.lastDefault(.sdl) };
    try validateProviderIdentity(cfg, null);
}

test "identity: back-compat — an external with no id warns but does not error" {
    const cfg = config.ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "vulkan", .repo = "github:someone/labelle-vulkan" },
    };
    try validateProviderIdentity(cfg, null);
}

test "collision: duplicate provider ids are a hard error, unique ids pass" {
    try checkProviderIdCollisions(&.{ "labelle.sdl", "labelle.miniaudio" });
    try std.testing.expectError(
        error.ProviderIdCollision,
        checkProviderIdCollisions(&.{ "labelle.sdl", "acme.thing", "labelle.sdl" }),
    );
    // Empty / single sets never collide.
    try checkProviderIdCollisions(&.{});
    try checkProviderIdCollisions(&.{"labelle.sdl"});
}
