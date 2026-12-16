# sprite-runner — sprite atlas + animation (bgfx)

Showcase game for [labelle-toolkit#611](https://github.com/labelle-toolkit/labelle-assembler/issues/611)
(`docs/showcase-plan.md`, row 7). A robot jogs across a scrolling ground
strip, collecting spinning coins under drifting clouds.

![scene preview](preview.png)

> Deterministic still of the authored scene (real `runner` atlas frames).
> Capture the true engine frame with the **Screenshot** command below.

## What it demonstrates

The engine's TWO animation tiers, side by side, both fed from one atlas:

- **`AnimationDef`** — the comptime character rig. `animations/runner.zon`
  compiles into a precomputed clip×variant sprite-name table; the run
  script plays the `run` clip by indexing the table
  (`RunnerAnim.spriteName(.run, .bot, frame)` → `run/bot_0001.png` …
  `run/bot_0006.png`, the atlas naming convention the def expects). No
  per-frame allocation, no name buffer.
- **`SpriteAnimation`** — the declarative one-clip primitive for
  everything else. The coins' 4-frame spin is attached ONCE as data
  (`SpriteAnimation{ .frames = &COIN_FRAMES, .fps = 10 }`) and advanced by
  the **engine** (`setDriveSpriteAnimations(true)`), so the game never
  touches their frames again.

Plus a small gameplay loop: the bot moves + wraps, coin overlap bumps the
score and respawns the coin ahead, clouds parallax-drift.

Files:

- `animations/runner.zon` — the `AnimationDef` rig (`idle` + `run` clips).
- `components/{runner,coin,cloud}.zig` — gameplay tags; `sprite_animation.zig`
  re-exports the engine component into the registry.
- `scripts/playing/10_run.zig` — both animation tiers + the loop.
- `assets/runner.{png,json}` — the single atlas (run frames, idle, coin
  spin, cloud, ground).

## Version pins

The **runtime** packages and the backend pin the released Zig 0.17 set (the
same set `tile-explorer` uses); the **assembler** is `local:../../` (the
in-tree source, matching every sibling example — see the pins note in
`tile-explorer/README.md`):

```zig
.core_version = "3.0.0", .engine_version = "5.0.0", .gfx_version = "3.0.0",
.labelle_version = "1.58.0", .assembler_version = "local:../../",
.backend_package = .{ .name = "bgfx", … .version = "0.43.0" },
```

The game was first built on labelle-sokol (#611). It moved to raylib when
the sokol backend was removed from labelle (labelle-assembler#914), and to
bgfx when the raylib backend was removed (labelle-assembler#942).

## Build & run

```bash
labelle build
labelle run --timeout=20s
```

## Screenshot

```bash
labelle run --timeout=15s --screenshot=shot.png --after=3s
```

A windowed backend needs a GUI session (or xvfb) for the capture, so
screenshots are not part of CI.
