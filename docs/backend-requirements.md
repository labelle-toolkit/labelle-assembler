# What a backend declares about itself

These fields let a backend or GUI plugin state facts the assembler used to keep
in tables keyed by backend name (#1050). They work for any backend, including
third-party ones and `local:` checkouts. All are optional.

## Version floors: `.requires`

In `backend.manifest.v2.zon`:

```zig
.requires = .{
    .core = .{ .at_least = "3.2.0", .why = "the video player imports core's `video_frames`" },
    .core_recommended = .{ .at_least = "4.0.0", .why = "the pixel water effect needs it" },
    .android = .{
        .provider = .{ .at_least = "0.11.0", .why = "Android runs on labelle-android's NativeActivity runtime" },
        .assembler = .{ .at_least = "0.145.0", .why = "older generated Android code calls `backendContext()`" },
    },
},
```

| Field | Judged against | Below it |
|---|---|---|
| `core` | `.core_version` | refused: it does not compile |
| `core_recommended` | `.core_version` | warning |
| `android.provider` | the `android` plugin (labelle-android) | refused, Android projects only |
| `android.assembler` | `.assembler_version` | refused, Android projects only |

- State the floors of **this** release only. Each release carries its own.
- `.at_least` is a plain `MAJOR.MINOR.PATCH`; anything else makes the manifest
  invalid. `.why` is optional; it is printed in the message, cut at 240 bytes.
- A declared `.requires` replaces the assembler's core and Android tables for
  this package. A floor you leave out is not checked, so declare all that apply.
- A `.core_version`, android plugin or `.assembler_version` that is not a
  release (`local:`, a branch) is not judged. The backend itself may be a
  `local:` checkout: its manifest still applies.
- `generate`, `check` and `upgrade` read it from the installed package, and
  never fetch it. A release without the field, or one that is not installed
  yet, is judged by the assembler's tables (`src/version_floors.zig`).

## Game-owned materials: `.game_materials`

```zig
.game_materials = true,
```

The backend builds games that own [shader materials](shader-materials.md).
Without it, only official labelle-bgfx and labelle-null releases from before the
field can use them. It is a field
and not a `.capabilities` tag because older assemblers reject a manifest with a
capability they do not know.

Older assemblers skip both fields, so a backend can add them without raising its
minimum assembler version.

## GUI bridges by provider ID: `.backend_bridges`

In a GUI plugin's `gui.labelle`:

```zig
.backend_bridges = .{
    .{ .backend = "labelle.bgfx", .adapter = "bgfx_imgui_bridge", .path = "./bridges/bgfx" },
},
```

`.backend` is the `.id` in the backend's manifest. An entry here wins over the
older `.bridges`, which is keyed by backend name and still works.

The ID of a third-party backend is only known from its installed manifest, so
the package has to be installed (`labelle-assembler install`) before `generate`.
`generate` needs it for the rest of its work anyway.

`gui.labelle` is parsed strictly: an assembler from before this field rejects
the file. A plugin that uses it has to state its minimum assembler version.

## `HookContext.ios_sdk_path` is gone

The generated `post_wire` call no longer passes `.ios_sdk_path` (the `ios`
target was removed). A backend hook that declares the field without a default
fails to compile with "missing struct field: ios_sdk_path": delete the field.
The call still passes it to labelle-bgfx before 0.61.1 and labelle-wgpu before
0.9.1, so projects pinned to those keep building.

## `os` in a web template

The generated web `main.zig` declares `os.heap.page_allocator` as
`std.heap.c_allocator`: std's own grows memory behind emscripten's malloc, and
does not compile in a threaded build. A web template that declares its own
root `os` gets nothing added, so it must include that declaration itself.
