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
| 0.57.0 – 0.58.0 | **provider required:** `android` plugin ≥ 0.11.0 and `.assembler_version` ≥ 0.144.0 | built in (labelle-web 0.6.0 inside bgfx) | The `post_wire` repair was removed in 0.57.0, the same release that switched to the `platform_provider` key. |
| ≥ 0.59.0 | provider required (as above) | **provider required:** `web` plugin ≥ 0.8.1, `.assembler_version` ≥ 0.146.0, `.engine_version` ≥ 6.3.0 | bgfx has no labelle-android or labelle-web dependency. A Wasm game that saves nothing needs no Web provider. |

### Refused combinations

Each one fails before or during the build with a message that says what to pin:

| Combination | Where it fails | Message (abridged) |
|---|---|---|
| bgfx ≥ 0.57.0 + labelle-android < 0.11.0 (no `.platform` contract) | `labelle-assembler generate` (`VersionFloorViolation`) | `bgfx 0.59.0 requires labelle-android >= 0.11.0; got 0.8.0 (…). Pin the android plugin (labelle-android) to 0.11.0 or newer.` |
| bgfx ≥ 0.57.0 + assembler < 0.144.0, Android | `generate` | `… requires labelle-assembler >= 0.144.0 … Set .assembler_version to 0.144.0 or newer.` |
| bgfx ≥ 0.57.0, Android, no provider declared | `labelle generate --platform=android` (CLI) stops before generating and names the provider and version to add. The assembler alone reaches bgfx's build, which names labelle-android ≥ 0.11.0 and assembler ≥ 0.144.0. On a machine without an NDK, bgfx's hook fails first with `Could not find Android NDK`. | |
| bgfx ≥ 0.59.0, Wasm, a game that saves, no `web` plugin | compile error from bgfx | `labelle-bgfx >= 0.59.0 no longer ships browser storage (labelle-bgfx#304). Add labelle-web >= 0.8.1 …` |
| Wasm target through the CLI with no target provider | `labelle generate --platform=wasm` | target resolution error with the registry pin to add (labelle-cli#600) |

Two providers for one target fail with `error.MultiplePlatformProviders`.

## Release order

The releases went out in this order. Each step kept the previous releases usable:

1. **labelle-assembler 0.144.0.** Platform provider contract v1 (#996). Projects that declare no provider generate byte-identical builds.
2. **labelle-android 0.11.0.** Ships `.platform`, `platform.hook.zig` and the NativeActivity runtime.
3. **labelle-bgfx 0.57.0** (#303). Android only through the provider. The `platform_provider` key and the removal of the `post_wire` repair **must ship in the same release**. A bgfx with the new key that kept the repair, or the reverse, would leave two runtimes or none.
4. **labelle-engine 6.3.0.** `storage.DefaultWith(.{ .web_bindings, .backend })`; the legacy `Backend.PersistentStorage` lookup stays as the fallback.
5. **labelle-web 0.8.1 and labelle-assembler 0.146.0.** The `storage` module (web#59), the generated `DefaultStorage` (#998), and per-provider `.platform_options` forwarding (#1007).
6. **labelle-bgfx 0.59.0** (#304). Drops the labelle-web pin and its bridge.
7. **labelle-registry**: provider records for android 0.11.0 and web 0.8.1 (registry#27). **labelle-cli**: provider lock checks (labelle-cli#604).

The assembler's generated defaults move to these releases only after all of
them are published. A default must never point at a bgfx whose required
provider is missing from the registry.

## Upgrading a project

Desktop only: bump bgfx. Nothing else changes, and no provider is fetched.

```zig
.backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.59.0" },
```

Android: declare the provider and pin an assembler that implements the contract.

```zig
.assembler_version = "0.146.0",
.plugins = .{
    .{ .name = "android", .repo = "github.com/labelle-toolkit/labelle-android", .version = "0.11.0" },
},
```

Web with saves: declare the Web provider and use the generated storage.

```zig
.engine_version = "6.3.0",
.assembler_version = "0.146.0",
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

- **Web.** Pin bgfx back to 0.58.0 and remove the `web` plugin. That release brings its own bridge, and `DefaultStorage` falls back to `Backend.PersistentStorage`. The rolled-back game reads the saves written by the new one, because the database is the same.
- **Android.** Pin bgfx back to 0.56.0 to go back to the built-in runtime. Remove the `android` plugin, or keep it at 0.11.0 as the transition pair. bgfx 0.57.0–0.58.0 cannot roll back to android < 0.11.0; generate refuses it.
- **Assembler.** Older than 0.146.0, the generated root has no `DefaultStorage`, so only bgfx ≤ 0.58.0 can save in the browser. Older than 0.144.0, there is no platform provider and Android needs bgfx ≤ 0.56.0.

## Validation

```sh
zig build
python3 test/bgfx_decoupling_e2e.py --assembler-version 0.146.0 \
    desktop desktop-video wasm wasm-upgrade android-matrix android-build
```

| Scenario | Checks |
|---|---|
| `desktop` | Isolated caches. bgfx 0.59.0 game built. No labelle-android or labelle-web fetched into the Zig cache, copied into `.labelle/deps`, cached in `LABELLE_HOME` or declared in a generated zon. No concrete provider import or dependency in bgfx. |
| `desktop-video` | bgfx's own desktop video tests, 2/2 run (needs ffmpeg). |
| `wasm` | bgfx 0.59.0 + labelle-web 0.8.1, single-threaded and pthreads. Each build links exactly one IndexedDB bridge. The provider is the project's copy, never a second one fetched through a dependency. Without labelle-web, a game that saves nothing builds, and one that saves gets the migration error. A `local:` override is used. |
| `wasm-upgrade` | Chromium, same origin and app_id: bgfx 0.58.0 writes; bgfx 0.59.0 + web 0.8.1 reads it and writes; the new write survives a reload; rollback to 0.58.0 reads it; the threaded build reads and writes; with IndexedDB unavailable the game reports `Unavailable` and no save. Needs node + playwright-core. |
| `android-matrix` | No NDK needed. bgfx 0.59.0 + android 0.11.0 has one provider, and bgfx declares none. bgfx 0.59.0 + android 0.8.0 is refused with the pin to use. The transition pair (bgfx 0.56.0 + android 0.11.0) generates. A `local:` override is used. |
| `android-build` | Needs `ANDROID_NDK_HOME`. bgfx 0.59.0 + android 0.11.0 and the transition pair link with exactly one NativeActivity entry point. bgfx 0.59.0 without a provider names the provider to add. |

Device-only checks are not automated here: APK launch, surface recreation,
input, audio and video on an emulator or device. Record them separately on the
epic.

Scripts in a Wasm game must not call `std.debug.print`. It traps on
`wasm32-emscripten` with Zig 0.17; log through `emscripten_console_log`, as
the probe does.
