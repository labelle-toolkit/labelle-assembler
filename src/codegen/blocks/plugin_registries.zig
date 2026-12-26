//! Plugin registry block writers extracted from `main_zig.zig`
//! (labelle-assembler#183, step 6 of the cut plan).
//!
//! Each method here emits one top-level registry block into the
//! generated `main.zig`: `PluginControllers`, `PluginEvents`. The shapes
//! mirror the RFC-PLUGIN-EVENTS / RFC-plugin-controllers contracts (see per-method doc comments below).
//!
//! ⚠️  Bit-identical contract: every `try bw.writeAll(...)` /
//! `try bw.print(...)` string literal here is a verbatim slice of the
//! generated `main.zig`. Any whitespace or punctuation drift surfaces
//! as a downstream backend recompile or behavior change. The
//! orchestrator's per-example bit-identical diff harness
//! (`scripts/gen_all_examples.sh`) is the contract enforcer.
//!
//! Dependency story: pure consumers of `scan.zig`'s already-extracted
//! discovery type (`PluginEvent`) plus `config.ProjectConfig` for the controllers
//! variant. No ident helpers needed at this layer — the qualified
//! field names were sanitised upstream when `scan.zig` built the
//! discovery records.
//!
//! Mixin-only surface: the previous standalone `pub fn writeXxxBlock`
//! forms were collapsed into the mixin methods once every external
//! caller (orchestrator + tests + `root.zig:generateGameShim`) had
//! migrated to dispatch through a `Codegen` context. See the file
//! header on `codegen/context.zig` for the model.

const std = @import("std");
const config = @import("../../config.zig");
const scan = @import("../scan.zig");

const ProjectConfig = config.ProjectConfig;
const PluginEvent = scan.PluginEvent;

/// Mixin factory for `Codegen` (labelle-assembler#183, mixin conversion).
///
/// Reads `cfg` and `plugin_events` from `self` so the orchestrator
/// dispatches `ctx.writePluginXxxBlock(w)` instead of re-threading the
/// discovered scan results into every call.
pub fn Mixin(comptime Self: type) type {
    return struct {
        /// Emit the `PluginControllers` comptime dispatcher that scans
        /// each plugin's root module for `pub const Controller = struct { ... }`
        /// and forwards `setup` / `deinit` lifecycle calls.
        ///
        /// Backward-compatible: the `@hasDecl` guard means plugins that
        /// don't opt in contribute nothing at comptime and generate no
        /// code.
        ///
        /// RFC: flying-platform-labelle#208 §1 (manifest contract) and §2
        /// (lifecycle wiring). This is the step-1 discovery: only `setup`
        /// and `deinit` are auto-wired; per-frame plugin work ships as
        /// plugin scripts (step 3).
        pub fn writePluginControllersBlock(self: *Self, bw: anytype) !void {
            const cfg = self.cfg;
            try bw.writeAll("// --- Plugin controllers (RFC-plugin-controllers §1–§2) ---\n");
            try bw.writeAll("// Discovers `pub const Controller` in each plugin root module at comptime\n");
            try bw.writeAll("// and dispatches `setup` / `deinit` on scene load / unload. Plugins without\n");
            try bw.writeAll("// a Controller export are silently skipped by the `@hasDecl` guard.\n");
            try bw.writeAll("const PluginControllers = struct {\n");
            try bw.writeAll("    const _plugin_mods = .{\n");
            for (cfg.plugins) |plugin| {
                try bw.print("        @import(\"{s}\"),\n", .{plugin.name});
            }
            try bw.writeAll("    };\n\n");
            try bw.writeAll("    /// Call Controller.setup(game) on every plugin that declares one.\n");
            try bw.writeAll("    /// Plugins whose root module does not export a `Controller` are silently skipped.\n");
            try bw.writeAll("    pub fn setup(game: anytype) !void {\n");
            try bw.writeAll("        inline for (_plugin_mods) |mod| {\n");
            try bw.writeAll("            if (@hasDecl(mod, \"Controller\")) {\n");
            try bw.writeAll("                const C = @field(mod, \"Controller\");\n");
            try bw.writeAll("                if (@hasDecl(C, \"setup\")) try C.setup(game);\n");
            try bw.writeAll("            }\n");
            try bw.writeAll("        }\n");
            try bw.writeAll("    }\n\n");
            try bw.writeAll("    /// Call Controller.deinit on every plugin that declares one.\n");
            try bw.writeAll("    /// Mirrors setup(). Skips plugins without a Controller export or without a\n");
            try bw.writeAll("    /// deinit. Arity-dispatched at comptime (labelle-assembler#593): module-\n");
            try bw.writeAll("    /// singleton controllers with no per-game state declare `deinit()` — e.g.\n");
            try bw.writeAll("    /// a process-wide runtime — while stateful ones keep\n");
            try bw.writeAll("    /// `deinit(game)`.\n");
            try bw.writeAll("    pub fn deinit(game: anytype) void {\n");
            try bw.writeAll("        inline for (_plugin_mods) |mod| {\n");
            try bw.writeAll("            if (@hasDecl(mod, \"Controller\")) {\n");
            try bw.writeAll("                const C = @field(mod, \"Controller\");\n");
            try bw.writeAll("                if (@hasDecl(C, \"deinit\")) {\n");
            try bw.writeAll("                    if (comptime @typeInfo(@TypeOf(C.deinit)).@\"fn\".param_types.len == 0) C.deinit() else C.deinit(game);\n");
            try bw.writeAll("                }\n");
            try bw.writeAll("            }\n");
            try bw.writeAll("        }\n");
            try bw.writeAll("    }\n");
            try bw.writeAll("};\n\n");
        }

        /// Emit the `PluginEvents` tagged union (RFC-PLUGIN-EVENTS phase 1).
        ///
        /// Plugin events are discovered **at assembler time** by parsing
        /// each plugin's `src/root.zig` AST (see `discoverPluginEvents`)
        /// and folding every `pub const <name> = struct` inside the
        /// plugin's top-level `pub const Events = struct { … }` into a
        /// union variant with a plugin-qualified tag
        /// (`<plugin>__<event>`). `.` is not a valid Zig identifier
        /// character, so the dot form (`box2d.collision_begin`)
        /// becomes the qualified tag (`box2d__collision_begin`).
        ///
        /// Why a literal `union(enum) { … }` rather than the comptime
        /// `@Union(.auto, …)` builtin: `@Union` with zero fields returns
        /// an "uninstantiable" type. `std.ArrayList(T)`'s deinit path
        /// does `@memset(self.items, undefined)`, which the 0.16 compiler
        /// rejects for uninstantiable unions ("cannot coerce to
        /// uninstantiable type"). That manifests as the plugin-
        /// controllers CI failure on every post-`9f8c5fc` commit. Writing
        /// the union out as source bypasses the builtin entirely and, in
        /// the empty-discovery case, we emit `void` instead (the engine's
        /// `has_events = GameEvents != void` gate then elides the event
        /// buffer at type level).
        ///
        /// Plugins without a `pub const Events` struct contribute zero
        /// entries — that's the back-compat path every existing plugin
        /// (labelle-fsm, labelle-pathfinding, the demo plugin) takes.
        ///
        /// The plugin "name" prefix is the same string used in
        /// `@import("<name>")` (project.labelle's `.plugins[].name`),
        /// sanitized to a valid Zig identifier — non-`[A-Za-z0-9_]` bytes
        /// collapse to `_`. Two plugins whose sanitized name collide
        /// would produce duplicate variant names, which Zig rejects at
        /// the union declaration itself.
        pub fn writePluginEventsBlock(self: *Self, bw: anytype) !void {
            const plugin_events = self.plugin_events;
            try bw.writeAll("// --- Plugin events (RFC-PLUGIN-EVENTS phase 1) ---\n");
            try bw.writeAll("// Discovered at assembler time from `pub const Events` on each\n");
            try bw.writeAll("// plugin's `src/root.zig` — same convention as the comptime walk\n");
            try bw.writeAll("// (Components/Systems/GizmoCategories) but materialised statically\n");
            try bw.writeAll("// so the union is a real source-level type (the comptime `@Union`\n");
            try bw.writeAll("// builtin's zero-field result is uninstantiable in std.ArrayList).\n");
            try bw.writeAll("// Variant tag = `<plugin>__<event>` so a flow's dotted name\n");
            try bw.writeAll("// (`box2d.collision_begin`) maps to a Zig identifier.\n");
            // Consumption filter (labelle-assembler#630): discovered
            // events nothing in the project references were elided
            // upstream (`scan.filterConsumedEvents`), so the plugins'
            // comptime `@hasField(GameEvents, tag)` emit gates fold the
            // whole emit path away. One comment line per elided event so
            // a missing variant is diagnosable from the generated file;
            // set `.plugin_events = .all` in project.labelle to restore
            // unconditional folding.
            for (self.plugin_events_elided) |e| {
                try bw.print("// elided (no consumer): {s}__{s}\n", .{ e.plugin_sanitized, e.event_name });
            }
            // Ungated-emit force-keeps (#630 follow-up): these variants
            // are in `plugin_events` below, but only because their
            // provider emits them with a raw union literal
            // (`game.emit(.{ .<tag> = ... })`) — eliding them would
            // break the provider's own compile. One comment per entry
            // so an unconsumed-but-kept variant is explainable from the
            // generated file.
            for (self.plugin_events_force_kept) |e| {
                try bw.print("// force-kept (provider emits ungated): {s}__{s}\n", .{ e.plugin_sanitized, e.event_name });
            }
            if (plugin_events.len == 0) {
                // No plugin contributed an `Events` decl — emit `void` and let
                // `has_events = GameEvents != void` elide the event buffer.
                try bw.writeAll("pub const PluginEvents = void;\n\n");
                return;
            }
            try bw.writeAll("pub const PluginEvents = union(enum) {\n");
            for (plugin_events) |e| {
                // The engine is discovered alongside plugins (labelle-engine
                // #578) but its Zig module name is `labelle-engine`, not
                // `engine` (the latter is just the dotted-form prefix used in
                // the qualified variant tag and on-disk JSONC names). Special-
                // case the resolver so `@import("...").Events.<name>` lands on
                // the right module. Plugins keep their identity-mapped name.
                const import_name = if (std.mem.eql(u8, e.plugin_import_name, "engine"))
                    "labelle-engine"
                else
                    e.plugin_import_name;
                try bw.print(
                    "    {s}__{s}: @import(\"{s}\").Events.{s},\n",
                    .{ e.plugin_sanitized, e.event_name, import_name, e.event_name },
                );
            }
            try bw.writeAll("};\n\n");
        }
    };
}
