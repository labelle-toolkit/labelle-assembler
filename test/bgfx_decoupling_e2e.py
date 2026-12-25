#!/usr/bin/env python3
"""Generated-game gate for the BGFX / Android / Web split (labelle-assembler#997,
epic labelle-bgfx#301).

Every scenario generates a real game from released packages, with a fresh
LABELLE_HOME and Zig global cache of its own, and checks the build graph, not
only the exit status. Scenarios:

  desktop         bgfx desktop build. No labelle-android or labelle-web may be
                  fetched, copied or imported. The renderer must not import a
                  concrete provider.
  desktop-video   bgfx's own desktop video tests (2/2 must run; needs ffmpeg).
  wasm            bgfx + the project's Web provider, single and multi-threaded.
                  Each build must link exactly one IndexedDB bridge and use only
                  the project's provider. A renderer with no storage exports
                  builds, and the storage call names the migration. A local
                  override is honoured.
  wasm-upgrade    Same-origin save upgrade from the previous release in Chromium
                  (needs node + playwright-core): the old save is read, a new
                  write survives a reload, and IndexedDB unavailable is reported.
  android-matrix  Generate-level Android pins: the forbidden pairs fail with an
                  actionable message, the provider comes only from the project,
                  and a local override is honoured. Needs no NDK.
  android-build   Builds the Android graphs (needs ANDROID_NDK_HOME): new bgfx +
                  provider, and the transition pair old bgfx + new provider,
                  each linking exactly one provider runtime. Also a game with
                  the gamepad plugin whose script fails to compile unless the
                  plugin listens on the game's labelle-core (labelle-gamepad#22).

Usage:
  python3 test/bgfx_decoupling_e2e.py --assembler-version 0.147.0 desktop wasm android-matrix
Wasm needs no EMSDK: without one, the script activates the emsdk Zig package
the game fetched (the command the build prints) and points EMSDK at it for
labelle-web's bridge, as the CLI's `web/toolchain` hook does. Emulator/device checks (launch, surface recreation, input, audio,
video on a device) are not run here; see docs/bgfx-provider-migration.md.
"""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

# The curated set a new project gets (assembler >= 0.150.0, labelle-assembler#1029);
# --core/--engine/--gfx override it. gfx 4.0.0 hard-floors engine >= 8.0.0.
CORE, ENGINE, GFX = '4.0.0', '8.0.0', '4.0.0'
# Only where a scenario needs the previous set: bgfx < 0.58.0 on Android (core
# 4.0.0 floors bgfx >= 0.58.0 there) and the bgfx 0.58.0 save writer.
LEGACY_CORE, LEGACY_ENGINE, LEGACY_GFX = '3.2.0', '6.3.0', '3.0.0'  # gfx 4 would floor engine >= 8
BGFX = '0.59.2'                # the scaffold default; no labelle-android / labelle-web dependency (#303, #304)
BGFX_BUNDLED_STORAGE = '0.58.0'  # last release that ships browser storage itself
BGFX_PRE_PROVIDER = '0.56.0'   # last release that pins labelle-android itself
ANDROID, ANDROID_PRE_CONTRACT = '0.11.0', '0.8.0'
GAMEPAD = '0.5.0'              # first release exposing `android_core` (labelle-gamepad#49)
WEB = '0.8.1'
HERE = Path(__file__).resolve().parent
PROVIDER_PACKAGES = ('labelle_android', 'labelle_web')
# Optional since labelle-gamepad#1: a desktop game must not pull it either.
DESKTOP_FORBIDDEN = PROVIDER_PACKAGES + ('labelle_gamepad',)

# The gamepad plugin's Android source listens through `core.android`. Unless
# the assembler rewrote the plugin's `labelle-core` import to the game's core,
# that is a different module from the one bgfx dispatches to, and no input
# ever arrives, silently (labelle-gamepad#22). This fails the compile instead.
GAMEPAD_CORE_PROBE = '''const gamepad = @import("gamepad");
const core = @import("labelle-core");

pub const game_states = .{"playing"};

pub fn tick(_: anytype, _: f32) void {
    comptime {
        const c = gamepad.android_core orelse
            @compileError("gamepad: the Android source is not active in an Android build");
        if (c != core.android)
            @compileError("gamepad: the plugin listens on its own labelle-core, not the game's: no input would arrive");
    }
}
'''

SCENE = '''{
    "name": "main",
    "children": [
        { "name": "box", "components": {
            "Position": { "x": 400, "y": 300 },
            "Shape": { "shape": { "rectangle": { "width": 32, "height": 32 } },
                       "color": { "r": 60, "g": 120, "b": 220, "a": 255 }, "layer": "world" } } }
    ]
}
'''


class Failure(Exception):
    pass


def check(ok, what):
    if not ok:
        raise Failure(what)
    print(f'  PASS {what}')


class Run:
    def __init__(self, args, root):
        self.args, self.root = args, root
        # A copy outside the checkout: a binary inside a toolkit checkout finds
        # sibling repositories and builds them instead of the declared releases
        # (cache.local.findRepoRoot), as test/clean_home_install_e2e.py notes.
        # Windows runs only a file named .exe (CreateProcess appends it).
        binary = root / ('bin/labelle-assembler.exe' if os.name == 'nt' else 'bin/labelle-assembler')
        binary.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(Path(args.assembler).resolve(), binary)
        self.assembler = str(binary)

    def env(self, name):
        env = dict(os.environ)
        env['LABELLE_HOME'] = str(self.root / name / 'home')
        env['ZIG_GLOBAL_CACHE_DIR'] = str(self.root / name / 'zig-cache')
        return env

    def project(self, name, bgfx, plugins=(), script=None, legacy=False):
        """`plugins`: (name, repo, version) triples. `legacy` pins the previous
        core/engine set instead of the one under test."""
        core = LEGACY_CORE if legacy else self.args.core
        engine = LEGACY_ENGINE if legacy else self.args.engine
        gfx = LEGACY_GFX if legacy else self.args.gfx
        d = self.root / name / 'project'
        shutil.rmtree(d, ignore_errors=True)
        (d / 'scenes').mkdir(parents=True)
        (d / 'scenes/main.jsonc').write_text(SCENE)
        if script is not None:
            (d / 'scripts/playing').mkdir(parents=True)
            (d / 'scripts/playing/probe.zig').write_text(script)
        plugin_block = ''
        if plugins:
            plugin_block = '    .plugins = .{\n' + ''.join(
                f'        .{{ .name = "{n}", .repo = "{r}", .version = "{v}" }},\n' for n, r, v in plugins) + '    },\n'
        (d / 'project.labelle').write_text(f'''.{{
    .name = "{name.replace('-', '_')}",
    .title = "assembler#997 {name}",
    .backend_package = .{{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "{bgfx}" }},
    .tests_backend_package = .{{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.5.0" }},
    .y_axis = .up,
    .ecs = .mock,
    .states = .{{"playing"}},
    .layers = .{{ .{{ .name = "world", .order = 0, .space = .world }} }},
{plugin_block}    .core_version = "{core}",
    .engine_version = "{engine}",
    .gfx_version = "{gfx}",
    .assembler_version = "{self.args.assembler_version}",
}}
''')
        return d

    def sh(self, cmd, cwd, env, expect_ok=True):
        p = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
        out = p.stdout + p.stderr
        if expect_ok and p.returncode != 0:
            print(out[-6000:])
            raise Failure(f'{" ".join(map(str, cmd[:3]))} failed ({p.returncode}) in {cwd}')
        return p.returncode, out

    def generate(self, d, env, *flags, expect_ok=True):
        self.sh([self.assembler, 'install', '--project-root', '.'], d, env)
        return self.sh([self.assembler, 'generate', '--project-root', '.', *flags], d, env, expect_ok)

    def zig_build(self, d, env, *flags, expect_ok=True):
        """`zig build`, applying the two one-time fixes a user applies by hand:
        the placeholder fingerprint (the CLI patches it too) and, in a fresh
        cache, activating the fetched emsdk package with the command the build
        prints."""
        transient_left, fixes_left = 3, 4  # separate budgets; a fix always gets its rebuild
        while True:
            rc, out = self.sh(['zig', 'build', *flags], d, env, expect_ok=False)
            if rc == 0:
                break
            if re.search(r'invalid HTTP response|HttpConnection|ConnectionResetByPeer|ConnectionTimedOut'
                         r'|unable to unpack git files|unable to fetch|unable to create fetch stream|ProtocolError', out):
                if transient_left == 0:
                    break
                transient_left -= 1
                continue  # a transient package download error: retry the same build
            if fixes_left == 0:
                break
            fixes_left -= 1
            bad = re.search(r'invalid fingerprint: (0x[0-9a-f]+)', out)
            good = re.search(r'use this value: (0x[0-9a-f]+)', out)
            emsdk = re.search(r'cd "([^"]+)" && \./emsdk install latest', out)
            if bad and good:
                zon = d / 'build.zig.zon'
                zon.write_text(zon.read_text().replace(bad.group(1), good.group(1)))
            elif emsdk:
                sdk = d / emsdk.group(1)
                # Windows ships the launcher as emsdk.bat; `./emsdk` is the POSIX script.
                launcher = [str(sdk / 'emsdk.bat')] if os.name == 'nt' else ['./emsdk']
                for step in ('install', 'activate'):
                    self.sh([*launcher, step, 'latest'], sdk, env)
            elif 'needs an activated Emscripten SDK' in out and not env.get('EMSDK'):
                # labelle-web's bridge compiles against an activated EMSDK (the
                # CLI's `web/toolchain` hook sets it). Use the package just activated.
                sdks = [p for p in (d / 'zig-pkg').glob('*') if (p / 'upstream/emscripten/emcc').exists()]
                if not sdks:
                    break
                env['EMSDK'] = str(sdks[0])
            else:
                break  # a real failure: report it
        if expect_ok and rc != 0:
            print(out[-6000:])
            raise Failure(f'zig build {" ".join(flags)} failed in {d}')
        return rc, out

    # ── shared assertions ────────────────────────────────────────────────
    def fetched(self, name, package):
        """Copies of `package` Zig fetched for this scenario: in its global cache
        (`p/`) and in every project-local `zig-pkg/` (where zig 0.17 unpacks a
        build's dependencies, src/deps_sync.zig)."""
        scenario = self.root / name
        dirs = [scenario / 'zig-cache/p']
        dirs += [z for z in scenario.rglob('zig-pkg') if z.is_dir() and 'zig-pkg' not in z.parent.parts]
        return sorted({f'{x.parent.name}/{x.name}' for d in dirs if d.is_dir()
                       for x in d.iterdir() if x.name.startswith(package + '-')})

    def assert_no_provider_anywhere(self, name, d, packages=PROVIDER_PACKAGES):
        for pkg in packages:
            dash = pkg.replace('_', '-')
            check(not self.fetched(name, pkg), f'{name}: Zig fetched no {pkg}')
            check(not (d / '.labelle/deps' / dash).exists(), f'{name}: no {dash} copied into .labelle/deps')
            home = self.root / name / 'home'
            hits = [str(x) for x in home.rglob('*') if x.is_dir() and dash in x.name] if home.exists() else []
            check(not hits, f'{name}: LABELLE_HOME holds no {dash} ({hits[:2]})')
            for zon in (d / '.labelle').glob('*/build.zig.zon'):
                check(f'.{pkg} = ' not in zon.read_text(), f'{name}: {zon.parent.name}/build.zig.zon declares no {pkg}')

    def assert_renderer_names_no_provider(self, name, d):
        bgfx = d / '.labelle/deps/labelle-bgfx'
        zon = (bgfx / 'build.zig.zon').read_text()
        for pkg in PROVIDER_PACKAGES:
            check(f'.{pkg} = ' not in zon, f'{name}: labelle-bgfx build.zig.zon has no {pkg} dependency')
        imports = []
        for f in bgfx.rglob('*.zig'):
            if 'zig-pkg' in f.parts or '.zig-cache' in f.parts:
                continue
            for pkg in PROVIDER_PACKAGES:
                if f'@import("{pkg}")' in f.read_text(errors='replace'):
                    imports.append(f'{f.relative_to(bgfx)}: {pkg}')
        check(not imports, f'{name}: no concrete provider import in labelle-bgfx {imports[:3]}')

    # ── scenarios ────────────────────────────────────────────────────────
    def desktop(self):
        env = self.env('desktop')
        d = self.project('desktop', BGFX)
        self.generate(d, env)
        self.zig_build(d / '.labelle/bgfx_desktop', env)
        check(True, f'desktop: bgfx {BGFX} game built')
        self.assert_no_provider_anywhere('desktop', d, DESKTOP_FORBIDDEN)
        self.assert_renderer_names_no_provider('desktop', d)

    def desktop_video(self):
        env = self.env('desktop')
        bgfx = self.root / 'desktop/project/.labelle/deps/labelle-bgfx'
        if not bgfx.is_dir():
            self.desktop()
        rc, out = self.sh(['zig', 'build', 'test-video-desktop', '--summary', 'all'], bgfx, env, expect_ok=False)
        print('\n'.join(l for l in out.splitlines() if 'tests passed' in l or 'error' in l)[:2000])
        check(rc == 0 and '2/2 tests passed' in out, 'desktop-video: both bgfx desktop video tests ran and passed')
        check(not self.fetched('desktop', 'labelle_android') and not self.fetched('desktop', 'labelle_web'),
              'desktop-video: standalone bgfx fetched no provider')

    def wasm_builds(self):
        """Builds the new game (single + threaded) once; reused by wasm-upgrade."""
        if hasattr(self, '_wasm'):
            return self._wasm
        env = self.env('wasm')
        probe = (HERE / 'bgfx_decoupling/storage_probe.zig.in').read_text()
        marker = f'new-bgfx-{BGFX}-web-{WEB}'
        web = ('web', 'github.com/labelle-toolkit/labelle-web', WEB)
        d = self.project('wasm', BGFX, [web], probe.replace('@MARKER@', marker))
        self.generate(d, env, '--platform', 'wasm')
        out_single = self.root / 'wasm/out-single'
        self.zig_build(d / '.labelle/bgfx_wasm', env, '-Doptimize=ReleaseSmall', '-p', str(out_single))
        self.generate(d, env, '--platform', 'wasm', '--wasm-threads')
        out_threads = self.root / 'wasm/out-threads'
        self.zig_build(d / '.labelle/bgfx_wasm', env, '-Doptimize=ReleaseSmall', '-p', str(out_threads))
        self._wasm = (d, env, marker, out_single / 'web', out_threads / 'web')
        return self._wasm

    def wasm(self):
        d, env, _, single, threads = self.wasm_builds()
        for label, out in (('single-threaded', single), ('threaded', threads)):
            # One bridge = one `indexedDB` reference in game.js: each bridge's JS
            # opens the database once, and the Emscripten runtime itself names
            # it nowhere today. A runtime that starts to (IDBFS, say) breaks this
            # count without any change here; read game.js before loosening it.
            js = (out / 'game.js').read_text()
            check(js.count('indexedDB') == 1, f'wasm {label}: exactly one IndexedDB bridge linked ({js.count("indexedDB")})')
        check('PThread' in (threads / 'game.js').read_text(), 'wasm threaded: pthreads linked')
        check((d / '.labelle/deps/labelle-web').is_dir(), 'wasm: the project-selected labelle-web is the provider')
        check(not self.fetched('wasm', 'labelle_web'), 'wasm: no second labelle-web fetched through a dependency')
        self.assert_no_provider_anywhere('wasm', d, ('labelle_android',))
        self.assert_renderer_names_no_provider('wasm', d)

        # A renderer with no storage exports: builds without the Web provider…
        env2 = self.env('wasm-nostore')
        d2 = self.project('wasm-nostore', BGFX)
        self.generate(d2, env2, '--platform', 'wasm')
        self.zig_build(d2 / '.labelle/bgfx_wasm', env2, '-Doptimize=ReleaseSmall')
        check(True, 'wasm without labelle-web: a game that saves nothing builds')
        self.assert_no_provider_anywhere('wasm-nostore', d2)
        # …and a game that does save is told how to migrate, at compile time.
        probe = (HERE / 'bgfx_decoupling/storage_probe.zig.in').read_text().replace('@MARKER@', 'x')
        (d2 / 'scripts/playing').mkdir(parents=True)
        (d2 / 'scripts/playing/probe.zig').write_text(probe)
        self.generate(d2, env2, '--platform', 'wasm')
        rc, out = self.zig_build(d2 / '.labelle/bgfx_wasm', env2, '-Doptimize=ReleaseSmall', expect_ok=False)
        check(rc != 0 and 'no longer ships browser storage' in out and 'labelle-web' in out,
              'wasm without labelle-web: a game that saves fails with the bgfx migration message')

        # Local override of the Web provider.
        local = self.root / 'web-local'
        shutil.rmtree(local, ignore_errors=True)  # --keep reuses the work directory
        shutil.copytree(d / '.labelle/deps/labelle-web', local)
        (local / 'LOCAL_OVERRIDE_997').write_text('marker\n')
        env3 = self.env('wasm-local')
        # as_posix: a Windows path's backslashes are escapes inside a ZON string
        # (`D:\wasm\web-local` does not parse); forward slashes work on every host.
        d3 = self.project('wasm-local', BGFX, [('web', f'local:{local.as_posix()}', WEB)])
        self.generate(d3, env3, '--platform', 'wasm')
        check((d3 / '.labelle/deps/labelle-web/LOCAL_OVERRIDE_997').exists(), 'wasm: a local: Web override is the provider')
        check(not self.fetched('wasm-local', 'labelle_web'), 'wasm: the override fetched no remote labelle-web')

    def wasm_upgrade(self):
        node = shutil.which('node')
        if not node:
            raise Failure('wasm-upgrade needs node with playwright-core')
        _, _, marker, single, threads = self.wasm_builds()
        env = self.env('wasm-old')
        old_marker = f'old-bgfx-{BGFX_BUNDLED_STORAGE}'
        probe = (HERE / 'bgfx_decoupling/storage_probe.zig.in').read_text().replace('@MARKER@', old_marker)
        d = self.project('wasm-old', BGFX_BUNDLED_STORAGE, (), probe, legacy=True)
        self.generate(d, env, '--platform', 'wasm')
        old = self.root / 'wasm-old/out'
        self.zig_build(d / '.labelle/bgfx_wasm', env, '-Doptimize=ReleaseSmall', '-p', str(old))
        check((old / 'web/game.js').read_text().count('indexedDB') == 1, f'wasm-upgrade: bgfx {BGFX_BUNDLED_STORAGE} links its one bridge')
        # A rollback that keeps the current core/engine and only moves bgfx back.
        # Its probe writes the new marker back, so the driver's later steps read the same save.
        env_rb = self.env('wasm-rollback')
        probe_rb = (HERE / 'bgfx_decoupling/storage_probe.zig.in').read_text().replace('@MARKER@', marker)
        d_rb = self.project('wasm-rollback', BGFX_BUNDLED_STORAGE, (), probe_rb)
        self.generate(d_rb, env_rb, '--platform', 'wasm')
        rollback = self.root / 'wasm-rollback/out'
        self.zig_build(d_rb / '.labelle/bgfx_wasm', env_rb, '-Doptimize=ReleaseSmall', '-p', str(rollback))
        p = subprocess.run([node, str(HERE / 'bgfx_decoupling/upgrade_driver.js'), str(old / 'web'), old_marker,
                            str(single), marker, str(threads), str(rollback / 'web')], capture_output=True, text=True)
        print(p.stdout + p.stderr)
        check(p.returncode == 0, 'wasm-upgrade: same-origin save upgrade, reload and IndexedDB-unavailable checks')

    def android_matrix(self):
        android = lambda v: ('android', 'github.com/labelle-toolkit/labelle-android', v)
        cases = [
            # name, bgfx, plugins, legacy core/engine, expect generate ok,
            # (refusal, fix) texts, provider copies in the game, in bgfx's zon
            ('a-new-provider', BGFX, [android(ANDROID)], False, True, None, 1, 0),
            ('a-new-old-provider', BGFX, [android(ANDROID_PRE_CONTRACT)], False, False,
             (f'requires labelle-android >= {ANDROID}', 'Pin the `android` plugin'), None, None),
            ('a-transition', BGFX_PRE_PROVIDER, [android(ANDROID)], True, True, None, 1, 1),
            ('a-transition-core4', BGFX_PRE_PROVIDER, [android(ANDROID)], False, False,
             (f'requires labelle-bgfx >= 0.58.0 on Android', 'upgrade backend'), None, None),
            ('a-new-none', BGFX, [], False, True, None, 0, 0),
        ]
        for name, bgfx, plugins, legacy, ok, text, game_copies, bgfx_copies in cases:
            env = self.env(name)
            d = self.project(name, bgfx, plugins, legacy=legacy)
            rc, out = self.generate(d, env, '--platform', 'android', expect_ok=False)
            core = LEGACY_CORE if legacy else self.args.core
            check((rc == 0) == ok, f'{name}: core {core} + bgfx {bgfx} + {plugins[0][2] if plugins else "no provider"} generate {"succeeds" if ok else "fails"}')
            if text:
                check(all(t in out for t in text), f'{name}: actionable message "{text[0]}" … "{text[1]}"')
                continue
            zon = (d / '.labelle/bgfx_android/build.zig.zon').read_text()
            check(zon.count('.labelle_android = ') == game_copies, f'{name}: game declares {game_copies} labelle_android')
            bzon = (d / '.labelle/deps/labelle-bgfx/build.zig.zon').read_text()
            check(bzon.count('.labelle_android = ') == bgfx_copies, f'{name}: bgfx {bgfx} declares {bgfx_copies} labelle_android')
            if bgfx == BGFX:
                self.assert_renderer_names_no_provider(name, d)
        # Local override of the Android provider.
        src = self.root / 'a-new-provider/project/.labelle/deps/labelle-android'
        local = self.root / 'android-local'
        shutil.rmtree(local, ignore_errors=True)  # --keep reuses the work directory
        shutil.copytree(src, local)
        (local / 'LOCAL_OVERRIDE_997').write_text('marker\n')
        env = self.env('a-local')
        d = self.project('a-local', BGFX, [('android', f'local:{local.as_posix()}', ANDROID)])
        self.generate(d, env, '--platform', 'android')
        check((d / '.labelle/deps/labelle-android/LOCAL_OVERRIDE_997').exists(), 'android: a local: override is the provider')
        check(not self.fetched('a-local', 'labelle_android'), 'android: the override fetched no remote labelle-android')

    def android_build(self):
        ndk = os.environ.get('ANDROID_NDK_HOME')
        if not ndk:
            raise Failure('android-build needs ANDROID_NDK_HOME')
        if not (self.root / 'a-new-provider/project/.labelle').is_dir():
            self.android_matrix()
        nm = next(Path(ndk).glob('toolchains/llvm/prebuilt/*/bin/llvm-nm'))
        for name, transition in (('a-new-provider', False), ('a-transition', True)):
            d, env = self.root / name / 'project', self.env(name)
            out = self.root / name / 'out'
            self.zig_build(d / '.labelle/bgfx_android', env, '-p', str(out))
            libs = list(out.rglob('libgame.so')) or list(out.rglob('*.so'))
            check(bool(libs), f'{name}: native library linked')
            syms = subprocess.run([str(nm), '--defined-only', str(libs[0])], capture_output=True, text=True).stdout
            entry = [l for l in syms.splitlines() if l.endswith(' ANativeActivity_onCreate')]
            check(len(entry) == 1, f'{name}: one NativeActivity entry point in {libs[0].name}')
            fetched = self.fetched(name, 'labelle_android')
            if transition:
                print(f'  note {name}: bgfx {BGFX_PRE_PROVIDER} still fetches its own copy: {fetched}')
            else:
                check(not fetched, f'{name}: the only labelle-android is the project provider')
        # The gamepad plugin shares the game's labelle-core (labelle-gamepad#22).
        # It reuses a-new-provider's home and Zig cache (its checks are done):
        # a second cold Android build would not fit the lane's 15 minutes.
        name = 'a-gamepad'
        env = self.env('a-new-provider')
        d = self.project(name, BGFX, [('android', 'github.com/labelle-toolkit/labelle-android', ANDROID),
                                      ('gamepad', 'github.com/labelle-toolkit/labelle-gamepad', GAMEPAD)],
                         script=GAMEPAD_CORE_PROBE)
        self.generate(d, env, '--platform', 'android')
        self.zig_build(d / '.labelle/bgfx_android', env, '-p', str(self.root / name / 'out'))
        check(True, f'{name}: gamepad {GAMEPAD} listens on the game\'s core.android (the probe compiled)')

        # No provider declared: bgfx's build must say what to add, not fail somewhere deeper.
        d, env = self.root / 'a-new-none/project', self.env('a-new-none')
        rc, out = self.zig_build(d / '.labelle/bgfx_android', env, expect_ok=False)
        if 'Add labelle-android >= ' not in out:
            print(out[-4000:])
        check(rc != 0 and 'Add labelle-android >= ' in out,
              f'a-new-none: bgfx {BGFX} Android build without a provider names the provider to add')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    # `zig build` names the binary labelle-assembler.exe on Windows; an explicit
    # --assembler is used as given.
    parser.add_argument('--assembler', default='zig-out/bin/labelle-assembler' + ('.exe' if os.name == 'nt' else ''))
    parser.add_argument('--assembler-version', required=True,
                        help='released assembler the projects pin (its bundled packages are fetched)')
    parser.add_argument('--core', default=CORE, help=f'core pin under test (default {CORE})')
    parser.add_argument('--engine', default=ENGINE, help=f'engine pin under test (default {ENGINE})')
    parser.add_argument('--gfx', default=GFX, help=f'gfx pin under test (default {GFX})')
    parser.add_argument('--keep', help='work in this directory and keep it')
    parser.add_argument('scenarios', nargs='+', choices=['desktop', 'desktop-video', 'wasm', 'wasm-upgrade',
                                                         'android-matrix', 'android-build'])
    args = parser.parse_args()
    zig = subprocess.run(['zig', 'version'], capture_output=True, text=True).stdout.strip()
    print('Versions under test:')
    print(f'  assembler {args.assembler_version} (bundle) / {args.assembler}; zig {zig}')
    print(f'  core {args.core}, engine {args.engine}, gfx {args.gfx}'
          f' (core {LEGACY_CORE} / engine {LEGACY_ENGINE} / gfx {LEGACY_GFX} only for bgfx {BGFX_PRE_PROVIDER} on Android and the bgfx {BGFX_BUNDLED_STORAGE} save writer)')
    print(f'  bgfx {BGFX} (new), {BGFX_BUNDLED_STORAGE} (bundled storage), {BGFX_PRE_PROVIDER} (pre-provider)')
    print(f'  labelle-android {ANDROID} (provider), {ANDROID_PRE_CONTRACT} (pre-contract); labelle-web {WEB}')
    print('  labelle-cli: not used (assembler-level gate; CLI provider paths: labelle-cli#604)')
    if args.keep:
        root = Path(args.keep).resolve()
        root.mkdir(parents=True, exist_ok=True)
        ctx = None
    else:
        ctx = tempfile.TemporaryDirectory(prefix='assembler-997-')
        root = Path(ctx.name)
    run, failed = Run(args, root), []
    try:
        for s in args.scenarios:
            print(f'== {s}')
            try:
                getattr(run, s.replace('-', '_'))()
            except Failure as e:
                print(f'  FAIL {e}')
                failed.append(s)
            except Exception as e:  # a missing tool or file is a scenario failure, not a crash
                print(f'  FAIL {type(e).__name__}: {e}')
                failed.append(s)
    finally:
        if ctx:
            ctx.cleanup()
    print('RESULT: ' + ('FAIL ' + ', '.join(failed) if failed else 'all scenarios passed'))
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
