//! Manifest **v2** desktop codegen splice (epic #453 item 3, PR 3 — see
//! `docs/design/manifest-v2-build-graph.md` §3/§5/§7). This is the codegen half
//! of manifest-v2: it renders a project's backend-dep + link wiring from a typed,
//! declarative `BackendManifestV2` (PR 1) instead of the v1 raw-text fragments.
//!
//! Every backend's build.zig is rendered from its v2 manifest (the enum/v1
//! path was deleted in #461). Each platform cell (desktop, android, ios, wasm)
//! is generated from the typed manifest data and gated by a reviewed golden.
//! The former sokol-desktop byte anchor (a verbatim, unrolled sokol residual)
//! was removed with the sokol backend (labelle-assembler#914).
//!
//! ── Barrel ──────────────────────────────────────────────────────────
//! This file was a single ~1500-line module; it is now a thin barrel that
//! re-exports the public surface from focused per-platform sub-modules under
//! `manifest_v2_splice/` (behavior-preserving split, mirrors #539). Every symbol
//! keeps its original name and identity so existing `manifest_v2_splice.<Name>`
//! call sites are unchanged:
//!
//!   - `manifest_v2_splice/common.zig`   — cross-platform helpers (dep-option
//!                                          values, merge, module/artifact idents,
//!                                          the generic walk splice, hook staging,
//!                                          packaging, root build-deps).
//!   - `manifest_v2_splice/desktop.zig`  — desktop generic emitters.
//!   - `manifest_v2_splice/android.zig`  — android header/deps/backend-dep/link.
//!   - `manifest_v2_splice/ios.zig`      — ios header/deps/backend-dep/link.
//!   - `manifest_v2_splice/wasm.zig`     — wasm header/deps/backend-dep/link/footer.
//!   - `manifest_v2_splice/dispatch.zig` — the backend-dep + link section routers.

const common = @import("manifest_v2_splice/common.zig");
const desktop = @import("manifest_v2_splice/desktop.zig");
const android = @import("manifest_v2_splice/android.zig");
const ios = @import("manifest_v2_splice/ios.zig");
const wasm = @import("manifest_v2_splice/wasm.zig");
const dispatch = @import("manifest_v2_splice/dispatch.zig");

// ── Cross-platform helpers (manifest_v2_splice/common.zig) ───────────
pub const emitCoreDiamondWalk = common.emitCoreDiamondWalk;
pub const hook_import_name = common.hook_import_name;
pub const stageBackendBuildHook = common.stageBackendBuildHook;
pub const platformEntry = common.platformEntry;
pub const platformNeedsBuildHook = common.platformNeedsBuildHook;
pub const missingBuildHookMessage = common.missingBuildHookMessage;
pub const renderPackageV2 = common.renderPackageV2;
pub const emitRootBuildDepsV2 = common.emitRootBuildDepsV2;

// ── Section dispatchers (manifest_v2_splice/dispatch.zig) ────────────
pub const renderBackendDepSectionV2 = dispatch.renderBackendDepSectionV2;
pub const renderLinkSectionV2 = dispatch.renderLinkSectionV2;

// ── Desktop emitters (manifest_v2_splice/desktop.zig) ────────────────
pub const renderDesktopDepsDeclsV2 = desktop.renderDesktopDepsDeclsV2;
pub const renderDesktopTestLinkGenericV2 = desktop.renderDesktopTestLinkGenericV2;

// ── Android emitters (manifest_v2_splice/android.zig) ────────────────
pub const renderAndroidHeaderV2 = android.renderAndroidHeaderV2;
pub const renderAndroidDepsDeclsV2 = android.renderAndroidDepsDeclsV2;

// ── iOS emitters (manifest_v2_splice/ios.zig) ────────────────────────
pub const renderIosHeaderV2 = ios.renderIosHeaderV2;
pub const renderIosDepsDeclsV2 = ios.renderIosDepsDeclsV2;

// ── WASM emitters (manifest_v2_splice/wasm.zig) ──────────────────────
pub const renderWasmHeaderV2 = wasm.renderWasmHeaderV2;
pub const renderWasmDepsDeclsV2 = wasm.renderWasmDepsDeclsV2;
pub const renderWasmFooterV2 = wasm.renderWasmFooterV2;

// Pull every sub-module's tests into the `manifest_v2_splice.zig` analysis so
// `zig build test` keeps running the specs that used to live here.
test {
    _ = common;
    _ = desktop;
    _ = android;
    _ = ios;
    _ = wasm;
    _ = dispatch;
}
