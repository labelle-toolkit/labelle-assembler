//! Preview-mode codegen string templates extracted from `main_zig.zig`
//! (part of labelle-toolkit/labelle-assembler#183). All snippets are
//! pure string literals consumed by `generateMainZigFromTemplate` via
//! `std.mem.concat` — no logic lives here. See
//! `docs/REFACTOR-PLAN-main-zig.md` for the full cut plan.
//!
//! ── Barrel ──────────────────────────────────────────────────────────
//! This file was a single ~1300-line module; it is now a thin barrel that
//! re-exports the public surface from focused sub-modules under `preview/`
//! (behavior-preserving split). Every symbol keeps its original name and
//! identity so existing `preview.<Name>` call sites are unchanged:
//!
//!   - `preview/wasm_workaround.zig` — Zig 0.16 wasm32-emscripten panic /
//!                                     debug-io workarounds
//!   - `preview/helpers.zig`         — module-scope clock/getenv helper +
//!                                     raylib desktop PBO readback bridges
//!   - `preview/loop.zig`            — loop-backend snippets (raylib/sdl/
//!                                     bgfx/wgpu): setup, readback, heartbeat,
//!                                     input dispatch
//!   - `preview/callback.zig`        — callback-backend snippets (wasm,
//!                                     declared callback): init/heartbeat
//!   - `preview/editor.zig`          — editor-preview codegen (labelle-studio)

const wasm_workaround = @import("preview/wasm_workaround.zig");
const helpers = @import("preview/helpers.zig");
const loop = @import("preview/loop.zig");
const callback = @import("preview/callback.zig");
const editor = @import("preview/editor.zig");

// ── Zig 0.16 wasm32-emscripten workarounds (preview/wasm_workaround.zig) ──
pub const WASM_PANIC_WORKAROUND = wasm_workaround.WASM_PANIC_WORKAROUND;

// ── Module-scope preview helpers (preview/helpers.zig) ──────────────
pub const PREVIEW_HELPERS = helpers.PREVIEW_HELPERS;
pub const PREVIEW_READBACK_HELPERS = helpers.PREVIEW_READBACK_HELPERS;

// ── Loop-backend snippets (preview/loop.zig) ────────────────────────
pub const PREVIEW_LOOP_SETUP = loop.PREVIEW_LOOP_SETUP;
pub const PREVIEW_READBACK_SETUP = loop.PREVIEW_READBACK_SETUP;
pub const PREVIEW_HEARTBEAT_LOOP = loop.PREVIEW_HEARTBEAT_LOOP;
pub const PREVIEW_INPUT_DISPATCH = loop.PREVIEW_INPUT_DISPATCH;
pub const PREVIEW_INPUT_DISPATCH_STUB = loop.PREVIEW_INPUT_DISPATCH_STUB;
pub const PREVIEW_READBACK_LOOP = loop.PREVIEW_READBACK_LOOP;

// ── Callback-backend snippets (preview/callback.zig) ────────────────
pub const PREVIEW_INIT_CALLBACK = callback.PREVIEW_INIT_CALLBACK;
pub const PREVIEW_HEARTBEAT_CALLBACK = callback.PREVIEW_HEARTBEAT_CALLBACK;

// ── Editor-preview codegen (preview/editor.zig) ─────────────────────
pub const EDITOR_PREVIEW_BIND = editor.EDITOR_PREVIEW_BIND;
pub const EDITOR_PREVIEW_SIM_OPEN = editor.EDITOR_PREVIEW_SIM_OPEN;
pub const EDITOR_PREVIEW_SIM_CLOSE = editor.EDITOR_PREVIEW_SIM_CLOSE;
