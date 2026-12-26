# labelle-assembler

Code generator and build assembler for the [labelle](https://github.com/labelle-toolkit) game toolkit.

Reads a game project's `project.labelle` configuration and materializes the
`.labelle/<backend>_<platform>/` build directory with all generated build files
(`build.zig`, `build.zig.zon`, `main.zig`, plugin manifests, copied source
trees). Designed to be invoked as a subprocess by the `labelle` CLI launcher,
so generator versions can evolve independently of the CLI binary.

See the [RFC: Split the assembler from the CLI](https://github.com/labelle-toolkit/labelle-cli/blob/rfc/split-assembler/RFC-split-assembler.md)
([tracking issue #122](https://github.com/labelle-toolkit/labelle-cli/issues/122))
for the architectural plan and migration phases.

**Writing a plugin?** See the
[plugin authoring guide](https://github.com/labelle-toolkit/labelle-cli/blob/main/docs/plugin-authoring.md)
for the end-to-end `Controller` + `plugin.labelle` walk-through, and
[`examples/plugin-controllers/`](./examples/plugin-controllers/) for a
minimal working example that exercises every layer the assembler wires
up.

## Build

Requires [Zig 0.17.1](https://ziglang.org/download/) (the generated build
trees target the same version).

Zig 0.16 is no longer supported from v0.128.0 on; the last Zig 0.16 line is
v0.127.x, kept on the `zig-0.16` branch.

```bash
zig build
```

The binary is written to `zig-out/bin/labelle-assembler`.

## Usage

```bash
./zig-out/bin/labelle-assembler --help
./zig-out/bin/labelle-assembler --protocol-version
./zig-out/bin/labelle-assembler generate --project-root /path/to/game
./zig-out/bin/labelle-assembler routes --project-root /path/to/game
./zig-out/bin/labelle-assembler describe --project-root /path/to/game --target desktop
```

### Generate options

| Flag | Description |
|------|-------------|
| `--project-root <path>` | Path to game project (containing `project.labelle`) |
| `--scene <name>` | Override the initial prefab |
| `--platform <name>` | Override target platform (`desktop`, `wasm`, `android`) |
| `--target <name>` | Alias for `--platform`, spelled the way the CLI names targets. An unknown name exits 2 with a message naming the resolved backend and the target |

A project names its graphics backend, and the one its tests build on:

```zig
.backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.62.0" },
.tests_backend_package = .{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.6.0" },
```

The assembler knows no backend and has no default (labelle-assembler#1052).
`init` writes both lines at their latest releases. Without
`.tests_backend_package` no `.labelle/tests/` is generated, so `labelle test`
has nothing to run. When both name the same package, as in a headless project,
they need the same version; `upgrade backend` moves them together. The former `.backend = .bgfx` key fails with the line that
replaces it; `upgrade backend` makes the edit. A `.backend_package` pointing at
labelle-raylib or labelle-sokol fails with a "removed" error (#941, #914). A
backend states the versions it needs in its manifest, and `generate` refuses a
project below them (`docs/backend-requirements.md`).

The `ios` target was removed (labelle-assembler#951; labelle-ios is
archived). `--platform ios`, `--target ios`, `.platform = .ios` and an
`.ios` block in `project.labelle` (even an empty `.ios = .{}`) fail with a
"removed" error that says to build for desktop, android or wasm; delete the
`.ios` block. `describe --target ios` answers `supported: false` with the
same reason.

Gamepad support moved to the
[labelle-gamepad](https://github.com/labelle-toolkit/labelle-gamepad) plugin
(labelle-assembler#954, Epic labelle-gamepad#1). `.gamepad` and
`.gamepad_hidapi` in `project.labelle` fail with a "removed" error. Delete
them and declare the plugin instead:

```zig
.plugins = .{
    .{ .name = "gamepad", .repo = "github.com/labelle-toolkit/labelle-gamepad", .version = "0.3.3" },
},
```

The assembler no longer stages a gamepad source or passes gamepad options
to the backend, and backends no longer declare `.gamepad_polling`.
`examples/gamepad-plugin` shows a game that uses the plugin.

`.asset_compression` is keyed by target name (labelle-cli RFC #471 P1):
`.desktop`, `.android` and `.wasm` select `.png` (the default) or
`.astc` for that target. Any other identifier key is accepted and ignored,
with a warning, so a project written for a newer target set still
generates. `.ios` is ignored the same way, and its warning says the target
was removed. `.web` is the original spelling of `.wasm` and stays accepted
as a warned alias; `.wasm` wins when both are set. The `.platform` key in
`project.labelle` is deprecated: the target comes from the command line
(the `labelle` CLI always passes it). `generate` warns about the key only
when `--platform` or `--target` is given, since that is when the key was
overridden. A direct `generate` with neither still takes its target from
`.platform`, with no warning.

The `null` backend is a headless test/CI backend with no graphics, audio,
input, or window subsystem — every backend module is a no-op stub. The
generated `main()` runs the engine's tick loop for `LABELLE_NULL_FRAMES`
frames (default 5) and exits cleanly so `defer`-bound teardown actually
runs. Name labelle-null in `.backend_package` for lifecycle /
integration / determinism tests that don't exercise rendering — see
`examples/plugin-controllers/` for a worked example. It is also what
`.tests_backend_package` normally names.

### Inspect hook event routes

```bash
./zig-out/bin/labelle-assembler routes --project-root /path/to/game
./zig-out/bin/labelle-assembler routes --project-root /path/to/game --event pulse
./zig-out/bin/labelle-assembler routes --project-root /path/to/game --json | jq .
```

Answers "which listeners does event X reach, in what order, and can one of
them consume it" without reading the generated `MergeHooks` tuple. Reports
the receiver dispatch order (with each receiver's rank and why it sits
where it does), every event with its final generated tag, payload schema,
consumable semantics, listeners and emission call sites — plus, explicitly,
what it could not resolve.

`generate` writes the report to `<game>/.labelle/hook_routes.json` from the
same data that emits the receiver tuple, so the reported order **is** the
dispatch order rather than a second derivation of it. `routes` reads that
file: no package cache, no backend, no renderer. Run `generate` first.

`--json` emits the `labelle.hook-routes/v1` schema — deterministic,
documented, and keyed on the same handler identity
(`docs/design/hook-handler-ordering.md` §2.2) that runtime tracing uses.
See `docs/design/hook-route-inspection.md`.

### Describe a backend × target (the CLI's source of backend facts)

```bash
./zig-out/bin/labelle-assembler describe --project-root /path/to/game --target android
./zig-out/bin/labelle-assembler describe --project-root /path/to/game --target desktop --json
```

`describe` is the **single source of backend and target facts for the
`labelle` CLI** (labelle-cli RFC #471). The CLI asks it, from protocol 7 on,
instead of re-deriving them from its own copy of the assembler's enums —
which is how the CLI came to name a third-party
`.backend_package = .{ .name = "acme" }` project's target dir
`.labelle/bgfx_desktop` while `generate` wrote `.labelle/acme_desktop`.

It answers with the same code `generate` runs: the `.backend` shorthand
(`builtinProvider`), an explicit `.backend_package`, third-party packages,
the `bgfx` default, `backendName()` for the target dir, and `.asset_compression`
for the asset format. For `supported`, when the package is installed, it
calls **the same provider check `generate` runs before codegen**
(`provider_contracts.checkProvider`). That check covers:
- the manifest requirement and version floors;
- the v2 manifest parse;
- lifecycle privilege, provider identity and id collision;
- capabilities;
- the declared build hook;
- the `.platforms.<target>` entry, its entry template and builtin root deps;
- the callback-lifecycle rule.

A failure there is `supported: false`, with the exact diagnostic `generate`
prints as the `reason`.

It is **offline and config-only**: it reads `project.labelle` and, when the
backend package is already installed, that package's manifest. It fetches
nothing, writes nothing to the cache, and generates nothing. When the package
is not installed, only version floors can be judged, and the answer is
supported but unverified (`capabilities_source: "unknown"`), the same
back-compat rule `generate` applies to a provider that declares no
capabilities. Requirements that come from a resolved GUI plugin are not part
of the answer.

`--json` emits the `labelle.describe/v1` schema. Key order is fixed;
`package_dir` appears only when the package is installed, and `reason` only
when `supported` is false:

```json
{
  "schema": "labelle.describe/v1",
  "target": "desktop",
  "target_dir": ".labelle/bgfx_desktop",
  "backend": {
    "name": "bgfx",
    "id": "labelle.bgfx",
    "repo": "github.com/labelle-toolkit/labelle-bgfx",
    "version": "0.56.0",
    "local_path": null
  },
  "asset_format": "png",
  "supported": true,
  "capabilities_source": "unknown"
}
```

| Key | Meaning |
|-----|---------|
| `target_dir` | `.labelle/<backend name>_<target>`, relative to the project root — the dir `generate` creates |
| `backend.name` | `backendName()`: the package name (`bgfx`, `acme`) |
| `backend.id` | Canonical provider id: from the installed manifest once it passes `generate`'s identity check (a reserved, drifted or malformed id is `supported: false` with that check's reason instead), derived as `labelle.<name>` for an official labelle-toolkit package, else `null` |
| `backend.repo`, `backend.version` | The resolved package's pin |
| `backend.local_path` | The resolved directory of a `local:` / `@` package, else `null` |
| `package_dir` | The package's directory, only when it is on disk |
| `asset_format` | `png` or `astc`, from `.asset_compression` for this target |
| `supported`, `reason` | Whether this backend can generate for this target, and why not |
| `capabilities_source` | `manifest` (parsed from the installed v2 manifest) or `unknown` (nothing read: not installed, or installed without a readable v2 manifest) |

Exit codes: 0 whenever an answer was produced, `supported: false` included
(`describe` is a query, not a gate); 1 when `project.labelle` cannot be read
or parsed; 2 on a usage error. An unknown target is `supported: false` with
a reason naming the backend and the target.

### Upgrade the backend

```bash
./zig-out/bin/labelle-assembler upgrade --project-root /path/to/game backend          # to its latest release
./zig-out/bin/labelle-assembler upgrade --project-root /path/to/game backend 0.62.0   # to a given release
```

`upgrade backend [version]` bumps the backend pin in `project.labelle`
(labelle-cli RFC #471, D2). Without a version it looks the latest published
release up online; offline, pass one. A first run that has a line to write (the table
below, or a missing `.tests_backend_package`) writes only that and keeps the
version; run it again to move. The release's own requirements
(`docs/backend-requirements.md`) are known only once it is installed, so a
latest release that needs a newer core or assembler is refused by the next
`generate`, not here. The same goes for `init`.

In a project with a `tests/` dir, this and every other `upgrade` also add a
missing `.tests_backend_package`: the project's own labelle-null when it is
headless, else the labelle-null release the assembler used to pick. To move a
tests backend that is not also the project's backend, edit its `.version`.

The edit is minimal. Only the version string changes, or the one field that
is added; comments, ordering and spacing are kept. Each rewrite is parsed
back before it is written, and one that does not resolve to the same
backend at the requested version is refused, not written.

| Project has | No version given | A version given |
|---|---|---|
| The removed `.backend` key, or no backend at all | Rewritten to name the package it stood for, at the version it already used, plus a `.tests_backend_package`. The game build does not change; in a project that also had an explicit `.backend_package` and has no `.tests_backend_package`, the tests used to build on the first and now build on labelle-null. Every other `upgrade` does this too | Rewritten, and `.version` set to it |
| A `.backend_package` from a repo | `.version` set to the latest release. A pin already newer is left alone (never downgraded) | `.version` set to it |
| A `local:` / `@` `.backend_package` | No-op: it builds from its checkout | Refused (exit 2) |

The prospective pins go through the same `version_floors` gate as
`generate` and `upgrade core|engine|gfx`. A backend version whose floor on
`.core_version` is a compile break is refused (exit 2) with the floor's own
message, and nothing is written; upgrade core first (`upgrade core <ver>` or
`upgrade all`). A curated floor warns and proceeds. The command doesn't move
core, engine or gfx: an incoherent trio is only warned about, and a no-op
still warns when the current pairing is already below a floor. Versions must be
strict semver; anything else (`1.2`, `1.2.3.4`, `v1.2.3`) is refused (exit 2).
A pre-release or build suffix (`1.2.3-rc.1`, `1.2.3+b.5`) is written as
given. It is fetched as the tag of the same name (`v1.2.3-rc.1`, build
metadata kept), and the floors judge it as its `MAJOR.MINOR.PATCH`
(assembler#783).

### Plugin build options supplied by the assembler

A plugin's `plugin.labelle` may list, in `.build_options`, `-D` options that
only the assembler knows the value of (#776). An unknown name fails the
manifest load. The assembler supplies none today: the only one,
`ios_sdk_path`, went with the `ios` target (#951). A manifest that still
lists it keeps loading, with a warning that the option is ignored; remove it
from `.build_options`.

### Plugins that live in a monorepo directory (`.subdir`)

A plugin doesn't need a repo of its own. `.subdir` pins one directory of a
tagged repo, so a game can use the assembler's debug overlay
(`plugins/debug`) with no sibling `labelle-assembler` checkout (#771):

```zig
.plugins = .{
    .{ .name = "debug", .repo = "github.com/labelle-toolkit/labelle-assembler",
       .version = "0.118.0", .subdir = "plugins/debug" },
},
```

The tag's source archive is cached whole under
`~/.labelle/packages/plugins/<repo>/<version>/`, and the plugin is built from
`<that>/<subdir>`. Two plugins from the same repo and version share one
download. `.subdir` must be a relative, `/`-separated path inside the repo (no `..`, no
absolute path), and it only applies to a remote `.repo`. A `local:`/`@` repo
already names the plugin directory.

### Build one plugin from a local checkout (`install plugin`)

To work on one plugin against a game that pins everything to releases,
override it outside the committed files (#772):

```bash
labelle install plugin debug local:../labelle-assembler/plugins/debug
labelle install plugin debug            # is it overridden, and by what?
labelle install plugin debug --unlink   # back to the pinned release
```

(`labelle install …` forwards to `labelle-assembler install …`.) The checkout
is linked into `~/.labelle/packages/local/plugins/`. Every build, by any
assembler, then uses it instead of the pinned release and prints a warning.
Nothing in `project.labelle` or `labelle.lock` changes, so the override can't
be committed by accident. The path is the plugin directory (the one with its
`build.zig.zon`), even for a `.subdir` pin. A relative path resolves against
`--project-root` if you pass one, else the working directory.
`labelle-assembler clean` drops every override.

### Run tests

```bash
zig build test
```

## Release binaries

Pre-built binaries are published on the
[Releases](https://github.com/labelle-toolkit/labelle-assembler/releases) page
when a version tag is pushed. Binary naming convention:

- `labelle-assembler-macos-aarch64`
- `labelle-assembler-macos-x86_64`
- `labelle-assembler-linux-aarch64`
- `labelle-assembler-linux-x86_64`

The macOS binaries require **macOS 13.0 (Ventura) or later**, on Apple
Silicon and Intel. The release build pins this as the deployment target
(`aarch64-macos.13.0` / `x86_64-macos.13.0`) and checks the `minos` it
writes (`tools/macho_minos.py`).

### WASM compilation symbols

Set `LABELLE_WASM_STRIP=1` when invoking the Labelle CLI to omit debug symbols
while compiling the WASM game library:

```sh
LABELLE_WASM_STRIP=1 labelle bundle --platform=wasm --optimize=ReleaseSafe --output dist
```

The generated build reads this setting at build time, including the web
provider's threaded build and single-threaded fallback. `1`/`true` omit symbols;
`0`/`false` explicitly retain them. Unset preserves Zig's existing default.
Other values fail the build rather than silently changing diagnostics.

This affects the WASM game compilation only: it does not change optimization
mode, runtime safety checks, compiler parallelism, native host tools, desktop
or Android symbols. Keep symbols enabled when debugging intermediate objects.
It can lower compiler memory use and compilation time; measure on your runner
before changing memory limits. Generated files need not be patched in CI.
