# gamepad-plugin

An end-to-end check of the [labelle-gamepad](https://github.com/labelle-toolkit/labelle-gamepad)
plugin in a generated game (labelle-assembler#953, Phase C of the gamepad Epic
labelle-toolkit/labelle-gamepad#1).

The game declares the plugin in `project.labelle` instead of the old
`.gamepad = ...` key. `scripts/playing/01_gamepad_log.zig` logs what the plugin
reports through its public API (`[gamepad] ...` lines), and what the engine's own
gamepad input reports (`[engine] ...` lines). The run ends after 12 s of game time.

## In CI (Linux)

`tools/run_with_pad.sh <binary> [--engine]` starts the game next to one virtual
pad (`tools/uinput_pad.py`: plug, press the bottom face button, unplug), then
checks the log. It needs root (uinput and `/dev/input/event*`) and `python3-evdev`.

- **Null backend**, as checked in (`e2e.yml`, examples-integration): the plugin
  sees the pad connect, the press and the disconnect.
- **bgfx**, retargeted to the curated pins (`e2e.yml`, `gamepad-plugin-bgfx`):
  runs under xvfb with `--engine`. The engine's own path (GLFW and labelle-core's
  evdev fallback) sees the pad and the press while the plugin has it open, so
  both read the same evdev nodes at once. wgpu is built only.

## Run it locally

```sh
labelle-assembler install --project-root .
labelle-assembler generate --project-root .
cd .labelle/null_desktop && zig build
# Linux, with a pad or as root with the virtual one:
sudo ../../tools/run_with_pad.sh "$PWD/zig-out/bin/gamepad_plugin_demo"
```

The `local:` pins expect labelle-core, labelle-engine, labelle-gfx and labelle-cli
checkouts next to labelle-assembler, as in the e2e lane.
