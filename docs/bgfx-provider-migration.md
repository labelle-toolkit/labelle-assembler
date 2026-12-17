# BGFX without Android and Web: compatibility, release order and rollback

Epic labelle-bgfx#301 moved the Android and Web platform code out of
labelle-bgfx and into platform providers (contract v1, see
[platform-providers.md](platform-providers.md)):

- **Android.** labelle-android owns the NDK, the NativeActivity runtime and JNI. bgfx gets the NDK paths through `.platform_options` and the runtime as the `platform_provider` module (labelle-bgfx#303).
- **Web storage.** labelle-web owns the IndexedDB bridge. The generated `main.zig` passes its `storage` module to `engine.storage.DefaultWith` (labelle-assembler#998, labelle-bgfx#304).

This page lists the pins that work together, the order the releases went out
in, and how to upgrade or roll back a project. `test/bgfx_decoupling_e2e.py`
checks every row on real released packages.

## Compatibility matrix

| labelle-bgfx | Android | Web saves | Notes |
|---|---|---|---|
| ≤ 0.56.0 | built in (pins labelle-android 0.8.0) | built in (pins labelle-web 0.6.0) | Declaring the `android` plugin 0.11.0 as well is the **transition pair**: bgfx's `post_wire` points every `labelle_android` import at the plugin's module, so the game links one runtime. |
| 0.57.0 | **provider required:** `android` plugin ≥ 0.11.0 and `.assembler_version` ≥ 0.144.0 | built in (labelle-web 0.6.0 inside bgfx) | The `post_wire` repair was removed in 0.57.0, the same release that switched to the `platform_provider` key. |
| 0.58.0 | provider required, and `.assembler_version` ≥ **0.145.0** | built in (labelle-web 0.6.0 inside bgfx) | bgfx 0.58.0 drops `backendContext()`, which assemblers before 0.145.0 call in generated Android code (#1002). First bgfx that builds Android on core 4.0.0. |
| ≥ 0.59.0 | provider required (as 0.58.0) | **provider required:** `web` plugin ≥ 0.8.1, `.assembler_version` ≥ 0.146.0, `.engine_version` ≥ 6.3.0 | bgfx has no labelle-android or labelle-web dependency. A Wasm game that saves nothing needs no Web provider. |

On **Android**, core 4.0.0 also needs bgfx ≥ 0.58.0: core 4.0.0 deletes
`AndroidBackendContext`, which an older bgfx returns (labelle-core#90). A
desktop build is not affected. The curated set at the end of this migration
(assembler 0.147.0, CLI v6.1.0) was core 4.0.0, engine 7.0.0, gfx 3.0.0, with
bgfx ≥ 0.58.0. From assembler 0.150.0 it is core 4.0.0, engine 8.0.0, gfx
4.0.0 and bgfx 0.59.2 (labelle-gfx#328 typed texture handles).

### Refused combinations

Each one fails before or during the build with a message that says what to pin:

| Combination | Where it fails | Message (abridged) |
|---|---|---|
| bgfx ≥ 0.57.0 + labelle-android < 0.11.0 (no `.platform` contract) | `labelle-assembler generate` (`VersionFloorViolation`) | ``bgfx 0.59.0 requires labelle-android >= 0.11.0; got 0.8.0 (…). Pin the `android` plugin (labelle-android) to 0.11.0 or newer.`` |
| bgfx ≥ 0.57.0 + assembler < 0.144.0, Android | `generate` | `… requires labelle-assembler >= 0.144.0 … Set .assembler_version to 0.144.0 or newer.` |
| bgfx ≥ 0.58.0 + assembler < 0.145.0, Android | `generate` | `bgfx 0.58.0 requires labelle-assembler >= 0.145.0 … Set .assembler_version to 0.145.0 or newer.` |
| core ≥ 4.0.0 + bgfx < 0.58.0, Android | `generate` (compile-break floor, #1009) | ``labelle-core 4.0.0 requires labelle-bgfx >= 0.58.0 on Android; got 0.56.0 (…). Run `labelle-assembler upgrade backend`, or pin labelle-bgfx 0.58.0 or newer.`` |
| bgfx ≥ 0.57.0, Android, no provider declared | `labelle generate --platform=android` (CLI) stops before generating and names the provider and version to add. The assembler alone reaches bgfx's build, which names labelle-android ≥ 0.11.0 and assembler ≥ 0.144.0. On a machine without an NDK, bgfx's hook fails first with `Could not find Android NDK`. | |
| bgfx ≥ 0.59.0, Wasm, a game that saves, no `web` plugin | compile error from bgfx | `labelle-bgfx >= 0.59.0 no longer ships browser storage (labelle-bgfx#304). Add labelle-web >= 0.8.1 …` |
| Wasm target through the CLI with no target provider | `labelle generate --platform=wasm` | target resolution error with the registry pin to add (labelle-cli#600) |

Two providers for one target fail with `error.MultiplePlatformProviders`.

## Release order

The releases went out in this order. Each step kept the previous releases usable:

1. **labelle-engine 6.3.0.** `storage.DefaultWith(.{ .web_bindings, .backend })`; the legacy `Backend.PersistentStorage` lookup stays as the fallback.
2. **labelle-assembler 0.144.0.** Platform provider contract v1 (#996). Projects that declare no provider generate byte-identical builds.
3. **labelle-android 0.11.0.** Ships `.platform`, `platform.hook.zig` and the NativeActivity runtime.
4. **labelle-bgfx 0.57.0** (#303). Android only through the provider. The `platform_provider` key and the removal of the `post_wire` repair **must ship in the same release**. A bgfx with the new key that kept the repair, or the reverse, would leave two runtimes or none.
5. **labelle-assembler 0.145.0.** Generated Android code calls `backendContext()` only when the backend has it (#1002), plus the bgfx/android/assembler floors (#1004).
6. **labelle-bgfx 0.58.0.** Drops `backendContext()`.
7. **labelle-core 4.0.0 and labelle-engine 7.0.0.** Core deletes the gamepad contract and `AndroidBackendContext` (labelle-core#90); the engine drops its gamepad API.
8. **labelle-web 0.8.1 and labelle-assembler 0.146.0.** The `storage` module (web#59), the generated `DefaultStorage` (#998), and per-provider `.platform_options` forwarding (#1007).
9. **labelle-bgfx 0.59.0** (#304). Drops the labelle-web pin and its bridge.
10. **labelle-assembler 0.147.0** (#1009). Curated defaults move to core 4.0.0 / engine 7.0.0 / bgfx 0.58.0, and the core 4 floors are added.
11. **labelle-registry**: provider records for android 0.11.0 and web 0.8.1 (registry#27). **labelle-cli** v6.0.0 and v6.1.0: provider lock checks (labelle-cli#604), and the new defaults for `labelle init`.

The generated defaults moved only after every release they need was published
(assembler 0.147.0, CLI v6.1.0). A default must never point at a bgfx whose
required provider is missing from the registry.

## Upgrading a project

Desktop only: bump bgfx. Nothing else changes, and no provider is fetched.

```zig
.backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.59.0" },
```

Android: declare the provider and pin an assembler that implements the
contract. The pins below are the minimums; prefer the current defaults
(`labelle init` writes them).

```zig
.assembler_version = "0.147.0", // 0.145.0 or newer for bgfx 0.58.0+
.core_version = "4.0.0",        // needs bgfx 0.58.0 or newer on Android
.plugins = .{
    .{ .name = "android", .repo = "github.com/labelle-toolkit/labelle-android", .version = "0.11.0" },
},
```

Web with saves: declare the Web provider and use the generated storage.

```zig
.engine_version = "7.0.0",       // 6.3.0 or newer
.assembler_version = "0.147.0", // 0.146.0 or newer
.plugins = .{
    .{ .name = "web", .repo = "github.com/labelle-toolkit/labelle-web", .version = "0.8.1" },
},
```

```zig
// in a script: the generated root picks the project's Web provider
const DefaultStorage = @import("root").DefaultStorage;
var store = try DefaultStorage.init(allocator, .{ .app_id = "my-game" });
```

Replace any `engine.storage.Default(backend)` with `@import("root").DefaultStorage`.
With the CLI, run `labelle providers resolve` and then `--accept` to pin the
providers in `labelle.providers.lock`. labelle-web compiles its bridge against
an activated Emscripten SDK. The CLI's `web/toolchain` hook provides one; a
bare `zig build` needs `EMSDK` set, or `labelle web toolchain install`.

**Saves survive the upgrade.** The database is `labelle.blobs.<app_id>` before
and after. Keep the same `app_id` and serve from the same origin. The e2e
writes a save with bgfx 0.58.0 (bundled bridge), opens it with bgfx 0.59.0 +
labelle-web 0.8.1, reloads, and rolls back.

Local overrides work for both providers. Use `.repo = "local:../labelle-android"`
(or `labelle install plugin <name> local:<path>`); the override is the only
provider copy in the build.

## Rolling back

- **Web.** Pin bgfx back to 0.58.0 and remove the `web` plugin. That release brings its own bridge, and `DefaultStorage` falls back to `Backend.PersistentStorage`. The rolled-back game reads the saves written by the new one, because the database is the same. The e2e checks both rollbacks:
  - keeping the current core 4.0.0 / engine 7.0.0;
  - going back to the whole previous set (core 3.2.0 / engine 6.3.0).
- **Android.** Pin bgfx back to 0.56.0 to go back to the built-in runtime. That also means core < 4.0.0 (3.2.0 with engine 6.3.0), since core 4.0.0 refuses bgfx < 0.58.0 on Android. Remove the `android` plugin, or keep it at 0.11.0 as the transition pair. bgfx 0.57.0 and later cannot roll back to android < 0.11.0; generate refuses it.
- **Assembler.** Older than 0.147.0, `init` scaffolds core 3.x. Older than 0.146.0, the generated root has no `DefaultStorage`, so only bgfx ≤ 0.58.0 can save in the browser. Older than 0.145.0, bgfx 0.58.0 and later cannot build Android. Older than 0.144.0, there is no platform provider and Android needs bgfx ≤ 0.56.0.

## Validation

```sh
zig build
python3 test/bgfx_decoupling_e2e.py --assembler-version 0.147.0 \
    desktop desktop-video wasm wasm-upgrade android-matrix android-build
```

Every scenario runs on the curated set (core 4.0.0, engine 8.0.0, gfx 4.0.0,
bgfx 0.59.2 since assembler 0.150.0;
`--core`/`--engine`/`--gfx` override it). Only the transition pair (bgfx
0.56.0 on Android) and the bgfx 0.58.0 save writer pin core 3.2.0 / engine 6.3.0 /
gfx 3.0.0.

| Scenario | Checks |
|---|---|
| `desktop` | Isolated caches. bgfx 0.59.0 game built. No labelle-android, labelle-web or labelle-gamepad fetched into the Zig cache, copied into `.labelle/deps`, cached in `LABELLE_HOME` or declared in a generated zon. No concrete provider import or dependency in bgfx. |
| `desktop-video` | bgfx's own desktop video tests, 2/2 run (needs ffmpeg). |
| `wasm` | bgfx 0.59.0 + labelle-web 0.8.1, single-threaded and pthreads. Each build links exactly one IndexedDB bridge. The provider is the project's copy, never a second one fetched through a dependency. Without labelle-web, a game that saves nothing builds, and one that saves gets the migration error. A `local:` override is used. |
| `wasm-upgrade` | Chromium, same origin and app_id: bgfx 0.58.0 (core 3.2.0) writes; bgfx 0.59.0 + web 0.8.1 reads it and writes; the new write survives a reload; rollback to bgfx 0.58.0 reads it, both on core 4.0.0 / engine 7.0.0 and on core 3.2.0 / engine 6.3.0; the threaded build reads and writes; with IndexedDB unavailable the new build reports `Unavailable` for both the read and the write, and no save. Needs node + playwright-core. |
| `android-matrix` | No NDK needed. bgfx 0.59.0 + android 0.11.0 has one provider, and bgfx declares none. bgfx 0.59.0 + android 0.8.0 is refused with the pin to use. The transition pair (bgfx 0.56.0 + android 0.11.0, core 3.2.0) generates; on core 4.0.0 it is refused with the bgfx pin to use. A `local:` override is used. |
| `android-build` | Needs `ANDROID_NDK_HOME`. bgfx 0.59.0 + android 0.11.0 and the transition pair link with exactly one NativeActivity entry point. bgfx 0.59.0 without a provider names the provider to add. |

Device-only checks are not automated here: APK launch, surface recreation,
input, audio and video on an emulator or device. Record them separately on the
epic.

Scripts in a Wasm game must not call `std.debug.print`. It traps on
`wasm32-emscripten` with Zig 0.17; log through `emscripten_console_log`, as
the probe does.
