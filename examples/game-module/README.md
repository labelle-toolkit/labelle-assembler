# game-module

A hook that reads and changes the game through the generated `game` module
(`@import("game")`), and the tests of that module.

- `hooks/nudge.zig` handles `engine.entity_created` and moves the entity.
- `tests/game_module_test.zig` runs under `labelle test`, on labelle-null.

It is headless. CI builds it, runs it and runs its tests (`e2e.yml`).
