# Platform providers (contract v1)

A platform provider is a plugin that owns a target's platform layer: the
toolchain settings a renderer's build script needs, native sources linked into
the game, and a runtime module that the renderer and the game share. Examples
are labelle-android (NDK, native app glue, JNI) and labelle-web (IndexedDB
storage bridge). The assembler composes the provider generically: it reads
manifests and names no package, NDK or Emscripten path
(labelle-assembler#996, epic labelle-bgfx#301).

## Declaring a provider

A provider is an ordinary `.plugins` entry in `project.labelle`. Its
`plugin.labelle` declares the targets it serves:

```zig
.platform = .{
    .contract = 1,               // platform hook contract version
    .targets = .{ "android" },   // android | wasm | desktop
    .module = "labelle_android", // optional: module injected as `platform_provider`
},
```

It must also ship `platform.hook.zig` at its package root. The hook may import
`std` only; anything it needs from its own package goes through
`ctx.provider_dep`.

```zig
const std = @import("std");

/// Called before the backend's b.dependency.
/// ctx: .platform (enum literal), .target, .optimize, .provider_dep
pub fn configure(b: *std.Build, ctx: anytype) Configured { ... }

/// Called once, after the game artifact exists and before the backend's post_wire.
/// ctx: .platform, .target, .optimize, .provider_dep,
///      .artifact, .root_module, .configured (configure's result)
pub fn wire(b: *std.Build, ctx: anytype) void { ... }

/// Optional (labelle-assembler#1024). Called after the backend's post_wire,
/// only for a wasm build whose plugins declare JavaScript (`.web_js`).
/// ctx: .platform, .web_js = .{ .library = []const LazyPath, .pre = []const LazyPath }
pub fn link(b: *std.Build, ctx: anytype) void { ... }
```

A provider without `link` stays valid. If a project's plugins declare
`.web_js` and the provider has no `link`, the generated build stops with a
compile error that says so.

`Configured` is any struct. If the backend declares `.platform_options` (see
below), it needs a `dep_options` field carrying those names.

## Selection

- For each generate target, the provider is the declared plugin whose
  `.platform.targets` contains that target.
- **No provider:** the generated `build.zig` is byte-identical to a project
  without this feature.
- **Two providers for one target:** `error.MultiplePlatformProviders`. The
  message names both plugins.
- **A `.contract` this assembler does not implement:**
  `error.PlatformContractUnsupported`.
- **`.platform` without `platform.hook.zig`:** `error.PlatformHookMissing`.
- **Tests target:** gets no provider.
- **Other targets:** a provider stays a plain plugin on targets it does not
  serve, so its `build.zig` must be inert there. For example, labelle-android
  does no NDK discovery for desktop or wasm.

## What the generated build does

1. `resolve_target`, core/gfx/engine and plugin deps (the provider's included).
2. `platform_provider_build_hook.configure(...)`, before the backend's
   `b.dependency`.
3. Backend `b.dependency`, with each `.platform_options` name forwarded as
   `.<name> = platformOption(platform_configured.dep_options, "<name>")`.
   A name this target's provider does not return is passed as null, and
   `b.dependency` leaves it unset.
4. When `.module` is set:
   - the provider module goes through `unifyCoreDiamond`, so it uses the
     game's `labelle-core` and `labelle-gfx`;
   - the `platform_provider` key is replaced wherever a backend module (or
     anything it imports) already declares it.
5. Game artifact; when `.module` is set, its root module imports the provider
   as `platform_provider`.
6. `platform_provider_build_hook.wire(...)`, exactly once.
7. The backend's `post_wire`.
8. Wasm only, when plugins declare `.web_js`:
   `platform_provider_build_hook.link(...)` with their files (see
   [Plugin JavaScript](#plugin-javascript-web_js)).

## Plugin JavaScript (`.web_js`)

A plugin can ship JavaScript for wasm builds (labelle-web#55). It declares the
files in its `plugin.labelle`, with paths relative to the plugin root:

```zig
.web_js = .{
    .library = "web/gamepad.lib.js", // emcc --js-library: functions its Zig calls as `extern`
    .pre = .{"web/gamepad.pre.js"},  // emcc --pre-js: runs before the runtime starts
},
```

**Validation:**
- `.library` and `.pre` are optional, and each takes one path or a list.
- Any other key is refused (`error.PluginWebJsInvalid`).
- A path must stay inside the plugin root.
- A path that is not an existing file stops `generate` with
  `error.PluginWebJsFileMissing`, naming the plugin and the path.

**Order:** the files follow the plugins in `project.labelle` order, then each
plugin's own order. A path that resolves to a file already listed is passed
once.

**Hand-off:** on a wasm generate, the assembler hands the files to the
platform provider's `link` stage, as `plugin_<name>_dep.path(...)` lazy paths,
after the backend's `post_wire`. On other targets `.web_js` is ignored, without
a warning. If a plugin declares `.web_js` and the project has no wasm provider,
`generate` fails with `error.PluginWebJsNeedsPlatformProvider`. No `.web_js`
anywhere keeps the generated `build.zig` byte-identical.

**labelle-web's `link`** adds `--js-library` / `--pre-js` to every `Run` step
created with the name **`emcc`** (labelle-web#61). Zig renames a `Run` step
once it gets an output file argument (`emcc (game.html)`), and that form
matches too. The name is part of the contract: a backend's Emscripten link
step must be created with it. labelle-bgfx and labelle-wgpu create theirs
with `std.Build.Step.Run.create(b, "emcc")`. When there is
JavaScript and no such step, the build fails instead of dropping the
JavaScript.

**Naming rule** (documented, not enforced): a plugin's `--js-library` symbols
carry its prefix (`labelle_gamepad_*`), because every plugin shares one
`LibraryManager.library`.

## Import key: `platform_provider`

`platform_provider` is the single, fixed import name of the provider module:

- in the game root module (`main.zig` and everything compiled into it);
- in every backend module that declares the key.

Generated game code that consumes a provider service imports it under this
name. For Web storage (labelle-assembler#998), labelle-web declares its
`storage` module as `.module`, and the generated code passes
`@import("platform_provider")` to the engine as
`storage.DefaultWith(.{ .web_bindings = ... })` (engine#977).

## Web storage

Every generated `main.zig` declares `pub const DefaultStorage`. Game code
reaches it as `@import("root").DefaultStorage` and calls
`init(allocator, .{ .app_id = ... })` (labelle-assembler#998). It is
`engine.storage.DefaultWith(.{ .web_bindings = ..., .backend = BackendGfx })`
(engine >= 6.3.0, engine#977):

- **wasm with a provider `.module`:** `@import("platform_provider")` is passed
  as `.web_bindings` when it declares the binding ABI (`begin`, `status`,
  `length`, `copy`, `release`; labelle-engine `docs/persistent-blobs.md`).
  A provider module without them passes `null`: storage is optional.
- **Desktop, Android and wasm without a provider:** `.web_bindings = null`, and
  `main.zig` does not import `platform_provider` for storage.
- **`.backend = BackendGfx`:** the legacy lookup, for renderers that still
  declare `PersistentStorage` (labelle-bgfx before #304). The engine prefers
  the provider when both exist.
- **Older engines:** without `DefaultWith`, `DefaultStorage` is
  `storage.Default(BackendGfx)`. Without `storage`, it is an empty struct.

An explicit `options.store` still wins, and the instance owns the store's
lifetime, as `DefaultWith` defines. The generated code adds no C source. The
provider's `wire` compiles its bridge once. labelle-web skips its bridge when
a module in the game graph already compiles one (labelle-bgfx before #304 does
that). The symbols are therefore never duplicated during the transition.

`test/web_storage_tests.zig` checks the emitted text per target. It also
compiles the block against stub engines, renderers and providers: a substitute
provider, a provider without the ABI, a renderer with no `PersistentStorage`,
desktop without the provider module, and older engines.

A provider that uses `core.platform` needs labelle-core 3.2.0 or later. The
injected core is the game's own, so the game pins the floor.

## Backend side

```zig
.platform_options = .{ "ndk_sysroot" },
```

This field is optional in `backend.manifest.v2.zon`. Its names are build
options the backend's own `build.zig` reads with `b.option`. A backend without
it receives nothing, and released backends keep working unchanged.

The list applies to every target, but each target selects its own provider.
labelle-bgfx declares its Android NDK options, and labelle-web, its wasm
provider, returns none of them. So a provider returns only the names it
supplies, and the others stay unset. A backend that needs an option on one
target reports its absence there itself (bgfx's Android build stops with a
message naming the provider). To receive
the provider instead of a pinned copy, a renderer module declares the
`platform_provider` import.

## Android runtime shape

The `android` provider (labelle-android >= 0.11.0) owns the NativeActivity
loop. A renderer's Android template reaches it through the injected module,
and labelle-bgfx (>= 0.57.0, `templates/android.txt`) checks this shape at
comptime:

- `platform_provider.runtime.app.android_app`: the glue's
  `struct android_app`, the parameter type of `android_main`.
- `platform_provider.runtime.active`: the runtime instance over the game's
  core. It exists only when the game root declares
  `pub const labelle_android_runtime = true;` and
  `pub const labelle_core = <the game's labelle-core>;`. Otherwise it is an
  empty struct.
- Its declarations:
  - `run(app)`: drives one activity instance until it is destroyed.
  - `setInitCallback`, `setTickCallback`, `setSurfaceLostCallback`,
    `setSurfaceRestoredCallback`, `setImmersiveCallback`: the game's
    callbacks, each a `*const fn () callconv(.c) void`.
  - `setTextInputSource(.{ .wants, .apply, .take_tap })`: the renderer's
    on-screen keyboard seam.
  - `setQuitQuery(*const fn () bool)`: the runtime finishes the activity once
    it returns true.
  - `internalDataPath()` and `isDebuggable()`.

The runtime reports surfaces through `core.platform` (`surfaceCreated`,
`surfaceResized`, `surfaceDestroyed`, `paused`, `resumed`). The renderer
registers its `RendererHooks` before `run`. Input goes to the `core.android`
listeners in registration order, and the first one that consumes an event
ends its dispatch. A renderer that consumes controller keys therefore
re-registers its listener after plugin init, so plugins such as
labelle-gamepad see those events first.

A game root that sets `labelle_provides_android_main` exports its own
`android_main`. The runtime then exports only its C accessors:
`labelle_platform_*`, plus `labelle_bgfx_*` aliases for one release.

`version_floors.zig` refuses bgfx >= 0.57.0 with a pinned labelle-android
below 0.11.0, or with an `.assembler_version` below 0.144.0.

## Fixture

`test/platform_provider_tests.zig` generates the game `build.zig` for a fake
backend (`backends/pp_v2`) and two fake providers
(`test/fixtures/platform_provider`). It runs `zig build -l` on each and
checks:

- the hook order;
- the forwarded option;
- the injected runtime and shared core;
- a C source added once, on wasm only;
- no provider wiring on desktop.
