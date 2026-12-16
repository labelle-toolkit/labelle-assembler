//! `labelle check` — bare pack-component name lint for game-root scenes
//! (labelle-assembler#490).
//!
//! A game-root scene/prefab must reference a pack component by its
//! **namespaced** registry key (`citizens__Worker`), NOT the bare local
//! name (`Worker`). A bare name silently **no-ops** as an unknown
//! component (RFC #596 accepts any PascalCase key at authoring time and
//! the engine warn-once-drops an unknown one at load): the entity loads
//! with the component missing and no error — a nasty debugging trap (it
//! cost real time in the pack-colony demo, where workers/workstations
//! silently didn't exist until the keys were namespaced).
//!
//! This lint is the counterpart to the pack-local component-key rewrite
//! (`scan.rewritePackLocalRefs`), which namespaces a *pack's own*
//! scene/prefab references at copy time. The game root's scenes are never
//! rewritten, so a game author who writes the bare pack-component name
//! gets no signal today. Rather than auto-rewrite the game root (riskier —
//! it mutates authored source and can't disambiguate when two packs export
//! the same un-prefixed name; tracked as a follow-up), we LINT: when a
//! game-root scene references a bare PascalCase name that is NOT a known
//! game-owned component but WOULD match a known pack component's
//! un-prefixed name, we emit an actionable "did you mean 'citizens__Worker'?"
//! finding.
//!
//! Precision over recall (mirrors `check.zig`): the lint fires ONLY when a
//! bare reference collides with a real pack component's un-prefixed name.
//! A name the game root itself owns (its own `components/*.zig`, or an
//! engine builtin like `Position`) is left alone, and a genuinely-unknown
//! name with no pack match keeps today's silent behavior — the engine's
//! own warn-once path is the backstop there.
//!
//! Everything here is `std`-only and pure over its inputs so the rule logic
//! is unit-testable with in-memory sources; `check_cmd.zig` builds the pack
//! component set + game-owned name set from the discovered packs and game
//! root, and drives the directory walk.
//!
//! The same reference walk also backs the #516 generate-time net over a
//! pack's COPIED prefabs (`findBareLocalRefs`, driven from root.zig after
//! the pack-local rewrite) — see that function for the survivor semantics.

const std = @import("std");
const check = @import("check.zig");
const scanner = @import("scanner.zig");
const scene_keys = @import("scene_keys.zig");
const pack_refs_common = @import("codegen/scan/pack_refs/common.zig");

// ── Inputs ────────────────────────────────────────────────────────────────

/// A pack-contributed component: its bare un-prefixed Pascal name as an
/// author writes it (`Worker`) and the namespaced registry key the engine
/// actually registers it under (`citizens__Worker`, #440). Built by
/// `check_cmd` from the discovered packs.
pub const PackComponent = struct {
    /// The un-prefixed Pascal name, e.g. `Worker`.
    bare: []const u8,
    /// The emitted `<prefix>__<Pascal>` registry key, e.g. `citizens__Worker`.
    namespaced: []const u8,
};

/// Engine/gfx built-in component names that the assembler's codegen ALWAYS
/// registers into every project's component registry
/// (`writeComponentRegistryBlock` in `codegen/blocks/registries.zig`),
/// independent of the game's own `components/` and of any pack. A game
/// scene/prefab may reference one of these by its bare name legitimately, so
/// they are exempt from this lint even when a pack happens to ship a
/// same-named component (labelle-assembler#494, codex review). Keep in sync
/// with the hard-coded `engine.core.*` registrations in
/// `writeComponentRegistryBlock`.
pub const builtin_component_names = [_][]const u8{
    // #549 — `{ "VideoComponent": { "path": "intro", … } }` in any scene/prefab.
    "VideoComponent",
};

// ── `@` target-override usage detection (labelle-engine#801) ──────────────

/// True iff `src` uses `@` target-override syntax (labelle-engine#801): a
/// `"@<ref>"` object KEY at an entity or component-map scope. The
/// JSON-escaped `"\u0040<ref>"` spelling does NOT count: the engine's JSONC
/// parser rejects `\u` escapes and fails the whole file on every version, so
/// there is no silent drop for the gate to catch (labelle-assembler#651,
/// `scene_keys.zig`). Scope-tracked with the same `childScope` model as
/// `collectComponentRefs`, so `@`-keys inside opaque component PAYLOAD
/// (`{ "Config": { "@id": "x" } }`) never count — payload keys are ordinary
/// data, and a false positive here would spuriously hard-fail the
/// assembler's engine-version gate (codex P2 on #650). `@ref` VALUES
/// (`"target": "@storage"`) never count either (colon lookahead).
///
/// Allocation-free: the scope stack is a fixed 256-frame buffer. Deeper
/// nesting fails CLOSED (`true`): the caller is a version gate, and
/// returning `false` on an unscannable file would let an unexamined
/// `@` key slip past onto an engine that silently drops it — the exact
/// bypass the gate exists to prevent (codex round 3 on #650). A false
/// positive here costs one loud generate error naming the file; 256
/// levels of nesting is not a real scene either way.
pub fn sourceUsesTargetKeys(src: []const u8) bool {
    return sourceUsesKeyFeature(src, .target);
}

/// Key syntaxes that an older engine silently drops, so the version gate
/// looks for them. Both arrived in engine v2.11.0.
pub const KeyFeature = enum {
    /// `@<ref>` target keys at entity / component-map scope (engine#801).
    target,
    /// Flat pack-namespaced `<prefix>__<Pascal>` component keys at ENTITY
    /// scope (engine#806, labelle-assembler#652). Inside a
    /// `components`/`overrides` map they were always accepted, so only the
    /// flat position counts.
    flat_namespaced,
};

/// True iff `src` uses `feature` in a position where the engine gives it
/// meaning. Same scope walk and fail-closed depth rule as
/// `sourceUsesTargetKeys`.
///
/// A legacy root-wrapped file (`{ "root": { ... }, ... }`) is classified
/// first, with the pack rewrite's first-match probe
/// (`pack_refs/common.rootWrapperValueOpen`, the engine's `rootObject`):
/// the document object walks as `.file_container` and only the FIRST
/// `"root"` value as the entity. A sibling key beside the wrapper
/// (`"rooms__Room": {}`) is dead data the loader never reads on any
/// engine, so it must not trip the version gate (labelle-assembler#805).
pub fn sourceUsesKeyFeature(src: []const u8, comptime feature: KeyFeature) bool {
    var stack_buf: [256]Scope = undefined;
    var sp: usize = 0;
    var pending_key: ?[]const u8 = null;
    const root_open = pack_refs_common.rootWrapperValueOpen(src);

    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (close) |q| q + 2 else src.len;
            continue;
        }
        if (c == '{') {
            if (sp >= stack_buf.len) return true; // fail closed — see doc
            stack_buf[sp] = blk: {
                if (root_open) |ro| {
                    // THE root binding (first match); a later duplicate
                    // `"root"` falls through to `.payload` below.
                    if (i == ro) break :blk .entity;
                    if (sp == 0) break :blk .file_container;
                }
                break :blk childScope(if (sp > 0) stack_buf[sp - 1] else null, pending_key);
            };
            sp += 1;
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == '[') {
            if (sp >= stack_buf.len) return true; // fail closed — see doc
            stack_buf[sp] = childArrayScope(if (sp > 0) stack_buf[sp - 1] else null, pending_key);
            sp += 1;
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == '}' or c == ']') {
            if (sp > 0) sp -= 1;
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == ',') {
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == '"') {
            const content_start = i + 1;
            var j = content_start;
            while (j < src.len) : (j += 1) {
                if (src[j] == '\\' and j + 1 < src.len) {
                    j += 1;
                    continue;
                }
                if (src[j] == '"') break;
            }
            if (j >= src.len) return false; // unterminated — stop
            const content = src[content_start..j];
            const is_key = nextSignificantIsColon(src, j + 1);
            if (is_key) {
                const scope = if (sp > 0) stack_buf[sp - 1] else .entity;
                switch (feature) {
                    .target => if (scope == .entity or scope == .component_map) {
                        if (isTargetKey(content)) return true;
                    },
                    .flat_namespaced => if (scope == .entity) {
                        if (isComponentKeyShape(content) and !scene_keys.isPascalCase(content)) return true;
                    },
                }
                pending_key = content;
            } else {
                pending_key = null;
            }
            i = j + 1;
            continue;
        }
        i += 1;
    }
    return false;
}

// ── Component-reference collection ─────────────────────────────────────────

/// One component-declaration reference found in a scene/prefab source: the
/// bare name (borrowed from `src`) and the byte offset of its first char
/// (for line/col reporting).
pub const CompRef = struct {
    name: []const u8,
    offset: usize,
};

/// Object/array scope kinds tracked while walking a scene/prefab JSONC.
/// Mirrors `scan.Scope` (the pack-rewrite walker) — the distinction that
/// matters is ENTITY (where a flat-form PascalCase key is a component, and
/// `components`/`overrides` open a component map) vs PAYLOAD (opaque
/// component data whose keys are NOT component references).
const Scope = enum {
    /// An entity / prefab-patch object. A `components`/`overrides` key opens
    /// a component map; a flat-form PascalCase key (RFC #596 axis 2) is a
    /// component reference directly here.
    entity,
    /// The value of a `components`/`overrides` key — its direct keys are
    /// component names.
    component_map,
    /// A component's value, or anything nested below it: opaque payload.
    payload,
    /// An array whose elements are entities (`children`/`entities`, plus a
    /// top-level bundle array per RFC #596 axis 3).
    array_entities,
    /// Any other array — payload/unknown lists. Elements are opaque.
    array_other,
    /// The document object of a legacy `"root"`-wrapper file. Both
    /// `sourceUsesKeyFeature` (#805) and `collectComponentRefs` (#877)
    /// produce it. Its members are opaque
    /// except `children`/`entities`, which the engine still reads as
    /// entity lists. Mirrors `pass2.Scope.file_container`.
    file_container,
};

/// Scope of the object introduced by a `{`, given its parent's scope and
/// the key it is the value of. The document root (parent == null) is an
/// entity (scene root / flat-form entity object). Mirrors `scan.childScope`.
fn childScope(parent: ?Scope, pending_key: ?[]const u8) Scope {
    const p = parent orelse return .entity;
    return switch (p) {
        .array_entities => .entity,
        .entity => blk: {
            if (pending_key) |k| {
                if (std.mem.eql(u8, k, "components") or std.mem.eql(u8, k, "overrides")) {
                    break :blk .component_map;
                }
                // No `"root"` case: the engine applies `rootObject` to the
                // document object only, so a nested entity's `root` field
                // is opaque payload (labelle-assembler#864). Both walkers
                // route the real wrapper by byte offset
                // (`pack_refs_common.rootWrapperValueOpen`) instead.
                // A flat `@` target's value is a component map
                // (labelle-engine#801).
                if (isTargetKey(k)) break :blk .component_map;
            }
            break :blk .payload;
        },
        // Inside a component map, a `@` target's value is ANOTHER
        // component map (labelle-engine#801); a component's value is
        // opaque payload.
        .component_map => blk: {
            if (pending_key) |k| {
                if (isTargetKey(k)) break :blk .component_map;
            }
            break :blk .payload;
        },
        .payload, .array_other, .file_container => .payload,
    };
}

/// Scope of the array introduced by a `[`. A top-level bundle array (RFC
/// #596 axis 3) and a `children`/`entities` list on an entity carry entity
/// elements; every other array is opaque. Mirrors `scan.childArrayScope`
/// but additionally treats the document-root array as a bundle of entities.
fn childArrayScope(parent: ?Scope, pending_key: ?[]const u8) Scope {
    const p = parent orelse return .array_entities; // top-level bundle
    if (p == .entity or p == .file_container) {
        if (pending_key) |k| {
            if (std.mem.eql(u8, k, "children") or std.mem.eql(u8, k, "entities")) {
                return .array_entities;
            }
        }
    }
    return .array_other;
}

/// Key classification: shared with the pack rewrite and the scene manifest
/// through `scene_keys.zig` (byte-parity with the engine, applied to raw
/// key spans; labelle-assembler#651, #652).
const isTargetKey = scene_keys.rawIsTargetKey;
const isComponentKeyShape = scene_keys.rawIsComponentKeyShape;

/// True iff the next significant byte at/after `from` (skipping whitespace
/// and JSONC comments) is a `:` — i.e. the preceding string literal was an
/// object key rather than a value. Pure lookahead. Mirrors
/// `scan.nextSignificantIsColon`.
fn nextSignificantIsColon(src: []const u8, from: usize) bool {
    var i = from;
    while (i < src.len) {
        const c = src[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (close) |q| q + 2 else src.len;
            continue;
        }
        return c == ':';
    }
    return false;
}

/// Collect every component-declaration reference from a scene/prefab JSONC
/// `src`: a key sitting in a `component_map` scope (`components`/`overrides`
/// map), or a flat-form PascalCase key sitting directly on an entity (RFC
/// #596 axis 2). Byte-offset-preserving so findings carry accurate
/// line/col. Never fails on malformed input — an unterminated string is
/// consumed to end-of-file and simply yields no further refs.
///
/// This is the read-only twin of `scan.rewritePackLocalRefs`'s walk; it
/// re-implements the scope tracking rather than sharing it because that
/// walker is coupled to in-place rewriting, and the two want different
/// outputs (a rewrite buffer vs. an offset list). It additionally collects
/// flat-form entity-scope PascalCase keys, which the pack rewrite (a #440
/// concern scoped to component maps) does not.
pub fn collectComponentRefs(arena: std.mem.Allocator, src: []const u8) ![]CompRef {
    var refs: std.ArrayList(CompRef) = .empty;

    var scope_stack: std.ArrayList(Scope) = .empty;
    defer scope_stack.deinit(arena);

    var pending_key: ?[]const u8 = null;
    // The legacy root wrapper's entity value, located by the engine's
    // first-match probe (#864). Only this one `{` walks as an entity on
    // the strength of a `"root"` key.
    const root_open = pack_refs_common.rootWrapperValueOpen(src);

    const topScope = struct {
        fn f(stack: []const Scope) ?Scope {
            return if (stack.len > 0) stack[stack.len - 1] else null;
        }
    }.f;

    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];

        // JSONC comments — skip verbatim.
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            const close = std.mem.indexOfPos(u8, src, i + 2, "*/");
            i = if (close) |p| p + 2 else src.len;
            continue;
        }
        if (c == '{') {
            const scope: Scope = blk: {
                if (root_open) |ro| {
                    // THE root binding (first match); a later duplicate
                    // `"root"` falls through to `.payload` below.
                    if (i == ro) break :blk .entity;
                    // The document object of a wrapped file: keys beside
                    // the wrapper are dead data, not component refs
                    // (#877, mirrors `sourceUsesKeyFeature` / #805).
                    if (scope_stack.items.len == 0) break :blk .file_container;
                }
                break :blk childScope(topScope(scope_stack.items), pending_key);
            };
            try scope_stack.append(arena, scope);
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == '[') {
            try scope_stack.append(arena, childArrayScope(topScope(scope_stack.items), pending_key));
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == '}' or c == ']') {
            if (scope_stack.items.len > 0) _ = scope_stack.pop();
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == ',') {
            pending_key = null;
            i += 1;
            continue;
        }
        if (c == '"') {
            const content_start = i + 1;
            var j = content_start;
            while (j < src.len) : (j += 1) {
                if (src[j] == '\\' and j + 1 < src.len) {
                    j += 1;
                    continue;
                }
                if (src[j] == '"') break;
            }
            if (j >= src.len) break; // unterminated — stop
            const content = src[content_start..j];
            const is_key = nextSignificantIsColon(src, j + 1);

            if (is_key) {
                const scope = topScope(scope_stack.items) orelse .entity;
                const is_ref = switch (scope) {
                    // Every key in a component map is a component name —
                    // except a `@` target (labelle-engine#801), whose
                    // value opens another component map instead.
                    .component_map => !isTargetKey(content),
                    // A flat-form component-shaped key on an entity is a
                    // component: PascalCase, or `<prefix>__<Pascal>` since
                    // engine#806 (labelle-assembler#652).
                    .entity => isComponentKeyShape(content),
                    else => false,
                };
                if (is_ref) {
                    try refs.append(arena, .{ .name = content, .offset = content_start });
                }
                pending_key = content;
            } else {
                pending_key = null;
            }
            i = j + 1;
            continue;
        }

        i += 1;
    }

    return refs.toOwnedSlice(arena);
}

// ── Lint ────────────────────────────────────────────────────────────────

/// 1-based line/column of a byte offset in `src`. Public because the #516
/// generate-time net driver (root.zig) also positions its bundle-header
/// warning with it (#521).
pub fn locOf(src: []const u8, offset: usize) struct { line: usize, col: usize } {
    var line: usize = 1;
    var col: usize = 1;
    const end = @min(offset, src.len);
    for (src[0..end]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

fn containsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| {
        if (std.mem.eql(u8, h, needle)) return true;
    }
    return false;
}

/// Lint one scene/prefab source buffer, appending a `check.Finding`
/// (`scene_bare_pack_component`) for every bare component reference that
/// silently no-ops but matches a pack component's un-prefixed name. `file`
/// is stored verbatim on each finding (borrowed). Pure; all allocation is
/// on `arena`.
///
/// A reference is flagged iff ALL of:
///   1. it is NOT already namespaced or otherwise game-owned — i.e. neither
///      the game root's own scanned `components/*.zig` names (`game_owned`)
///      NOR an engine/gfx built-in the codegen always registers
///      (`builtin_component_names`, e.g. `VideoComponent`) claims that bare
///      name. A built-in must be exempt even when a pack ships a same-named
///      component, or a legitimate `{ "VideoComponent": … }` is falsely
///      flagged + mis-suggested to `pack__VideoComponent`
///      (labelle-assembler#494, codex review); and
///   2. some pack DOES contribute a component whose un-prefixed name equals
///      the bare reference — that pack component is only reachable via its
///      `<pack>__<Name>` key, so the bare form is the trap.
/// Everything else (a correct namespaced reference, an engine builtin, a
/// genuinely-unknown name) is silent, preserving today's behavior.
pub fn lintSource(
    arena: std.mem.Allocator,
    findings: *std.ArrayList(check.Finding),
    src: []const u8,
    file: []const u8,
    pack_components: []const PackComponent,
    game_owned: []const []const u8,
) !void {
    const refs = try collectComponentRefs(arena, src);
    for (refs) |ref| {
        // A name the game root itself owns is a legitimate bare reference.
        if (containsStr(game_owned, ref.name)) continue;
        // An engine/gfx built-in the codegen always registers (e.g.
        // `VideoComponent`) is likewise legitimate by its bare name — even
        // when a pack ships a same-named component (labelle-assembler#494).
        if (containsStr(&builtin_component_names, ref.name)) continue;

        // Gather the namespaced candidates whose un-prefixed name matches.
        var candidates: std.ArrayList([]const u8) = .empty;
        for (pack_components) |pc| {
            if (std.mem.eql(u8, pc.bare, ref.name)) {
                if (!containsStr(candidates.items, pc.namespaced)) {
                    try candidates.append(arena, pc.namespaced);
                }
            }
        }
        if (candidates.items.len == 0) continue; // genuinely unknown — silent

        const loc = locOf(src, ref.offset);
        const suggestion = if (candidates.items.len == 1)
            try arena.print("'{s}'", .{candidates.items[0]})
        else blk: {
            var aw: std.Io.Writer.Allocating = .init(arena);
            const w = &aw.writer;
            try w.writeAll("one of ");
            for (candidates.items, 0..) |cand, idx| {
                if (idx != 0) try w.writeAll(", ");
                try w.print("'{s}'", .{cand});
            }
            break :blk aw.written();
        };
        const msg = try arena.print(
            "scene references component '{s}' by its bare name, but '{s}' is a pack component registered only under its namespaced key; a bare pack-component name silently no-ops as an unknown component (RFC #596). Did you mean {s}?",
            .{ ref.name, ref.name, suggestion },
        );
        try findings.append(arena, .{
            .rule = .scene_bare_pack_component,
            .file = file,
            .line = loc.line,
            .col = loc.col,
            .message = msg,
        });
    }
}

// ── Directory walk ────────────────────────────────────────────────────────

/// Recursively lint every `.jsonc` file under `dir_path` (a game-root
/// `scenes/` or `prefabs/` tree), appending findings. Each finding's `file`
/// is `dir_path`-joined and arena-owned. A missing dir / unreadable file is
/// skipped silently — the build surfaces those; the lint is a net, not a
/// gate.
pub fn scanScenesDir(
    arena: std.mem.Allocator,
    io: std.Io,
    findings: *std.ArrayList(check.Finding),
    dir_path: []const u8,
    pack_components: []const PackComponent,
    game_owned: []const []const u8,
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fs.path.join(arena, &.{ dir_path, entry.name });
        switch (entry.kind) {
            // #692: a nested repository root (worktree/submodule/clone)
            // parked under `scenes/` or `prefabs/` holds another
            // revision's scenes; linting them reports findings against
            // paths the working tree does not contain. Keyed on the
            // `.git` marker's existence, never its kind.
            .directory => {
                if (scanner.isRepoRootIo(io, dir, entry.name)) continue;
                try scanScenesDir(arena, io, findings, child, pack_components, game_owned);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".jsonc")) continue;
                const src = std.Io.Dir.cwd().readFileAlloc(io, child, arena, .limited(8 * 1024 * 1024)) catch continue;
                try lintSource(arena, findings, src, child, pack_components, game_owned);
            },
            else => {},
        }
    }
}

// ── Post-rewrite net for pack copies (#516) ───────────────────────────────

/// A bare pack-LOCAL component reference that survived the pack-copy
/// rewrite: its name plus 1-based line/col in the rewritten source.
pub const BareLocalRef = struct {
    name: []const u8,
    line: usize,
    col: usize,
};

/// Generate-time net over a pack's COPIED prefabs (#516). After
/// `scan.rewritePackLocalRefs` runs, NO component-declaration reference in
/// the copy should still equal one of the pack's OWN bare component names
/// (`local_keys`, Pascal forms) — the rewrite namespaces every declaration
/// position it understands. A survivor means the component will NOT attach
/// at load: either the file's shape escaped the rewrite walkers (the #516
/// failure class), or it is the deliberately-untouched RFC #596 HYBRID
/// form (wrapper + flat keys mixed — an authoring error the engine
/// warn-drops), or the key is dead data the engine never reads (e.g. a
/// flat key beside a `"root"` wrapper). All of those deserve a loud
/// generate-time warning instead of a silent no-op.
///
/// Pure over its inputs (arena-owned result) so it is unit-testable with
/// in-memory sources; `rewritePackPrefabRefs` (root.zig) drives it over
/// each rewritten copy and logs. Reuses `collectComponentRefs` — the same
/// recall-oriented walk the game-root lint trusts, which already covers
/// the bundle and root-wrapper container shapes.
pub fn findBareLocalRefs(
    arena: std.mem.Allocator,
    src: []const u8,
    local_keys: []const []const u8,
) ![]BareLocalRef {
    const refs = try collectComponentRefs(arena, src);
    var out: std.ArrayList(BareLocalRef) = .empty;
    // No-op under the documented arena contract, but keeps the growth path
    // leak-free if a future caller passes a general-purpose allocator
    // (Gemini on #521).
    errdefer out.deinit(arena);
    for (refs) |ref| {
        if (!containsStr(local_keys, ref.name)) continue;
        const loc = locOf(src, ref.offset);
        try out.append(arena, .{ .name = ref.name, .line = loc.line, .col = loc.col });
    }
    return out.toOwnedSlice(arena);
}

// ════════════════════════════════════════════════════════════════════════
// Tests
// ════════════════════════════════════════════════════════════════════════

const testing = std.testing;

fn lintOne(
    arena: std.mem.Allocator,
    src: []const u8,
    pack_components: []const PackComponent,
    game_owned: []const []const u8,
) ![]check.Finding {
    var findings: std.ArrayList(check.Finding) = .empty;
    try lintSource(arena, &findings, src, "scenes/main.jsonc", pack_components, game_owned);
    return findings.toOwnedSlice(arena);
}

test "collectComponentRefs: flat-form top-level PascalCase key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const refs = try collectComponentRefs(arena.allocator(),
        \\{ "name": "main", "Worker": { "hunger": 0 } }
    );
    try testing.expectEqual(@as(usize, 1), refs.len);
    try testing.expectEqualStrings("Worker", refs[0].name);
}

test "collectComponentRefs: keys inside a components map" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const refs = try collectComponentRefs(arena.allocator(),
        \\{ "components": { "Worker": {}, "Position": { "x": 1 } } }
    );
    try testing.expectEqual(@as(usize, 2), refs.len);
    try testing.expectEqualStrings("Worker", refs[0].name);
    try testing.expectEqualStrings("Position", refs[1].name);
}

test "collectComponentRefs: component payload keys are not refs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // The `Nested` key sits inside Worker's payload — opaque data, not a ref.
    const refs = try collectComponentRefs(arena.allocator(),
        \\{ "components": { "Worker": { "Nested": { "x": 1 } } } }
    );
    try testing.expectEqual(@as(usize, 1), refs.len);
    try testing.expectEqualStrings("Worker", refs[0].name);
}

test "collectComponentRefs: walks children entities" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const refs = try collectComponentRefs(arena.allocator(),
        \\{ "children": [ { "Worker": {} }, { "components": { "Enemy": {} } } ] }
    );
    try testing.expectEqual(@as(usize, 2), refs.len);
    try testing.expectEqualStrings("Worker", refs[0].name);
    try testing.expectEqualStrings("Enemy", refs[1].name);
}

test "collectComponentRefs: bundle array elements are entities" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const refs = try collectComponentRefs(arena.allocator(),
        \\[ { "meta": {} }, { "Worker": {} } ]
    );
    try testing.expectEqual(@as(usize, 1), refs.len);
    try testing.expectEqualStrings("Worker", refs[0].name);
}

test "lint: bare pack-component name is flagged with a namespaced suggestion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try lintOne(
        arena.allocator(),
        \\{ "components": { "Worker": { "hunger": 0 } } }
    ,
        &.{.{ .bare = "Worker", .namespaced = "citizens__Worker" }},
        &.{},
    );
    try testing.expectEqual(@as(usize, 1), f.len);
    try testing.expectEqual(check.Rule.scene_bare_pack_component, f[0].rule);
    try testing.expect(std.mem.indexOf(u8, f[0].message, "citizens__Worker") != null);
}

test "lint: the correct namespaced key is silent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try lintOne(
        arena.allocator(),
        \\{ "components": { "citizens__Worker": { "hunger": 0 } } }
    ,
        &.{.{ .bare = "Worker", .namespaced = "citizens__Worker" }},
        &.{},
    );
    try testing.expectEqual(@as(usize, 0), f.len);
}

test "lint: a genuinely-unknown name (no pack match) keeps today's behavior" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try lintOne(
        arena.allocator(),
        \\{ "components": { "Widget": {} } }
    ,
        &.{.{ .bare = "Worker", .namespaced = "citizens__Worker" }},
        &.{},
    );
    try testing.expectEqual(@as(usize, 0), f.len);
}

test "lint: a game-owned component of the same name is not flagged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // The game root defines its own `Worker` — a bare reference is legit.
    const f = try lintOne(
        arena.allocator(),
        \\{ "components": { "Worker": {} } }
    ,
        &.{.{ .bare = "Worker", .namespaced = "citizens__Worker" }},
        &.{"Worker"},
    );
    try testing.expectEqual(@as(usize, 0), f.len);
}

test "lint: a built-in component name is not flagged even if a pack ships one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // `VideoComponent` is an engine built-in the codegen always registers, so
    // a bare scene reference is legitimate — even though a pack here also
    // defines a `VideoComponent` (labelle-assembler#494, codex review). It
    // must NOT be flagged / mis-suggested to `media__VideoComponent`.
    const f = try lintOne(
        arena.allocator(),
        \\{ "components": { "VideoComponent": { "path": "intro" } } }
    ,
        &.{.{ .bare = "VideoComponent", .namespaced = "media__VideoComponent" }},
        &.{},
    );
    try testing.expectEqual(@as(usize, 0), f.len);
}

test "lint: flat-form top-level bare reference is flagged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try lintOne(
        arena.allocator(),
        \\{ "name": "main", "Worker": {} }
    ,
        &.{.{ .bare = "Worker", .namespaced = "citizens__Worker" }},
        &.{},
    );
    try testing.expectEqual(@as(usize, 1), f.len);
    try testing.expectEqual(check.Rule.scene_bare_pack_component, f[0].rule);
}

test "lint: ambiguous bare name lists every candidate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try lintOne(
        arena.allocator(),
        \\{ "components": { "Worker": {} } }
    ,
        &.{
            .{ .bare = "Worker", .namespaced = "citizens__Worker" },
            .{ .bare = "Worker", .namespaced = "labor__Worker" },
        },
        &.{},
    );
    try testing.expectEqual(@as(usize, 1), f.len);
    try testing.expect(std.mem.indexOf(u8, f[0].message, "citizens__Worker") != null);
    try testing.expect(std.mem.indexOf(u8, f[0].message, "labor__Worker") != null);
}

test "scanScenesDir: walks a temp scenes tree and reports a bare reference" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "scenes");
    try tmp.dir.writeFile(io, .{
        .sub_path = "scenes/main.jsonc",
        .data =
        \\{ "components": { "Worker": {} } }
        ,
    });
    // A clean sibling with the correct namespaced key must not trip.
    try tmp.dir.writeFile(io, .{
        .sub_path = "scenes/ok.jsonc",
        .data =
        \\{ "components": { "citizens__Worker": {} } }
        ,
    });

    const scenes_dir = try tmp.dir.realPathFileAlloc(io, "scenes", arena);
    var findings: std.ArrayList(check.Finding) = .empty;
    try scanScenesDir(
        arena,
        io,
        &findings,
        scenes_dir,
        &.{.{ .bare = "Worker", .namespaced = "citizens__Worker" }},
        &.{},
    );
    try testing.expectEqual(@as(usize, 1), findings.items.len);
    try testing.expectEqual(check.Rule.scene_bare_pack_component, findings.items[0].rule);
    try testing.expect(std.mem.endsWith(u8, findings.items[0].file, "main.jsonc"));
}

test "findBareLocalRefs: leftover bare pack key in a hybrid entity is reported with line/col (#516)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // The RFC #596 HYBRID form is left byte-verbatim by the pack rewrite
    // (scan.zig, codex P2 on #515), so its flat `CloudDrift` stays bare —
    // exactly the survivor the net must surface. The namespaced sibling
    // and the non-pack `Position` are silent.
    const refs = try findBareLocalRefs(arena.allocator(),
        \\{
        \\    "components": { "sky__SkyBody": {}, "Position": { "x": 1 } },
        \\    "CloudDrift": { "v": 1 }
        \\}
    , &.{ "SkyBody", "CloudDrift" });
    try testing.expectEqual(@as(usize, 1), refs.len);
    try testing.expectEqualStrings("CloudDrift", refs[0].name);
    try testing.expectEqual(@as(usize, 3), refs[0].line);
    try testing.expectEqual(@as(usize, 6), refs[0].col);
}

test "findBareLocalRefs: a correctly rewritten copy is silent, payload decoys included (#516)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // What a copy looks like after a correct rewrite: every declaration is
    // namespaced; the pack name surviving inside a payload (`Spawner`'s
    // value) is opaque data, not a declaration.
    const refs = try findBareLocalRefs(arena.allocator(),
        \\{ "components": { "sky__SkyBody": {}, "Spawner": { "SkyBody": 3 } } }
    , &.{"SkyBody"});
    try testing.expectEqual(@as(usize, 0), refs.len);
}

test "findBareLocalRefs: covers bundle and root-wrapper containers (#516)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // A survivor inside a bundle element…
    const bundle_refs = try findBareLocalRefs(arena.allocator(),
        \\[ { "meta": {} }, { "components": { "SkyBody": {} } } ]
    , &.{"SkyBody"});
    try testing.expectEqual(@as(usize, 1), bundle_refs.len);
    // …and inside a root-wrapper's entity are both reachable by the walk.
    const wrapper_refs = try findBareLocalRefs(arena.allocator(),
        \\{ "root": { "SkyBody": {} } }
    , &.{"SkyBody"});
    try testing.expectEqual(@as(usize, 1), wrapper_refs.len);
}

test "collectComponentRefs: a @ target key is structure, its contents are refs (labelle-engine#801)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\{ "prefab": "x", "overrides": { "@slot": { "Worker": {} } } }
    ;
    const refs = try collectComponentRefs(arena, src);
    try std.testing.expectEqual(@as(usize, 1), refs.len);
    try std.testing.expectEqualStrings("Worker", refs[0].name);
}

test "collectComponentRefs: flat @ target contents are refs (labelle-engine#801)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\{ "prefab": "x", "@slot": { "Worker": {} } }
    ;
    const refs = try collectComponentRefs(arena, src);
    try std.testing.expectEqual(@as(usize, 1), refs.len);
    try std.testing.expectEqualStrings("Worker", refs[0].name);
}

test "collectComponentRefs: only the document's root wrapper walks as an entity (#864)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The legacy wrapper's entity is still found…
    const wrapped = try collectComponentRefs(arena,
        \\{ "name": "x", "root": { "Worker": {}, "children": [ { "Seat": {} } ] } }
    );
    try std.testing.expectEqual(@as(usize, 2), wrapped.len);
    try std.testing.expectEqualStrings("Worker", wrapped[0].name);
    try std.testing.expectEqualStrings("Seat", wrapped[1].name);

    // …but a `root` field on a nested entity is payload.
    const nested = try collectComponentRefs(arena,
        \\{ "children": [ { "root": { "Worker": {} } } ] }
    );
    try std.testing.expectEqual(@as(usize, 0), nested.len);

    // A duplicate later `root` is dead data (first match wins).
    const dup = try collectComponentRefs(arena,
        \\{ "root": { "Worker": {} }, "root": { "Seat": {} } }
    );
    try std.testing.expectEqual(@as(usize, 1), dup.len);
    try std.testing.expectEqualStrings("Worker", dup[0].name);
}

test "collectComponentRefs: keys beside the root wrapper are dead data (#877)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A PascalCase sibling of the wrapper is not a ref…
    const sibling = try collectComponentRefs(arena,
        \\{ "root": { "Worker": {} }, "Seat": {} }
    );
    try std.testing.expectEqual(@as(usize, 1), sibling.len);
    try std.testing.expectEqualStrings("Worker", sibling[0].name);

    // …nor a sibling before it, or a sibling `components` map.
    const before = try collectComponentRefs(arena,
        \\{ "Seat": {}, "components": { "Desk": {} }, "root": { "Worker": {} } }
    );
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqualStrings("Worker", before[0].name);

    // A top-level `children` list beside the wrapper is still entities,
    // as in `sourceUsesKeyFeature` (pass2's file_container).
    const kids = try collectComponentRefs(arena,
        \\{ "root": { "Worker": {} }, "children": [ { "Seat": {} } ] }
    );
    try std.testing.expectEqual(@as(usize, 2), kids.len);
    try std.testing.expectEqualStrings("Worker", kids[0].name);
    try std.testing.expectEqualStrings("Seat", kids[1].name);
}
