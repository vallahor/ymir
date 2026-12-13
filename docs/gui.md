# The GUI

`ymir-gui` is the desktop GUI client. It talks to the host over the wire, as `ymir` (the terminal UI) does.
The flags are in `ui/gui/main.zig`.

## Build

You need Zig 0.17.1. Run the build from the repository root:

```
zig build run -- gui
```

To build only `ymir-gui` without running it, run `zig build gui` (or `zig build` to install
`ymir-gui`, `ymir`, `ymir-server`, and `libfff_c.*` together in `zig-out/bin/`). Licences of SDL,
Clay, stb, themes, icons, and fonts are in `zig-out/share/licenses/ymir-gui/` and
`zig-out/share/licenses/clay/`. Select the UI mode with `-Dui=tui|gui|both` (default `both`):
`-Dui=tui` skips SDL and GUI compilation, and `-Dui=gui` skips the TUI. `zig build check` and
`zig build gui_test` cover the GUI. `zig build run -- gui [ARGS]` (or `zig build run_gui -- ARGS`)
builds and starts `zig-out/bin/ymir-gui`.
## Text faces

On macOS, the window and offscreen renderer use the system UI face, its semibold weight, and the
system monospace face. CoreText selects a fallback for a missing character and draws into the
coverage atlas. System font files never go through stb_truetype. If the system has no glyph,
`ymir` tries its bundled faces and then draws a missing-glyph box. On Linux and Windows it uses
the bundled faces directly.

## Start the GUI

```
./zig-out/bin/ymir-gui [FOLDER]
```

The window shows the sessions of the project of FOLDER (the working folder by default) on the left,
and the timeline of the open session. Because `ymir-gui`, `ymir-server`, and `libfff_c.*` live
together in `zig-out/bin/`, `ymir-gui` launches the sibling `ymir-server` directly.
## Flags

| Flag | What it does |
|---|---|
| `--gallery` | draws the ymui gallery, not the app screen |
| `--fixture FILE` | draws the app screen of a fixture file: sessions and a snapshot as wire JSON, with no host |
| `--frames N` | draws N frames and exits 0: a smoke run with no person at the window |
| `--metrics` | logs window waits, wakes, builds, SDL work and presents to stderr; see [GUI render metrics](metrics/gui-render.md#reading-a-window-trace) |
| `--full-paint` | bypasses the cached target and paints all commands; use it as a reference on the same renderer |
| `--size WxH` | requests the initial window size in logical pixels (default 1200x800); the OS can constrain it |
| `--font-scale PERCENT` | scales the text, from 50 to 300 |
| `--reduce-motion` | ends every animation at once |
| `--hover-fades` | fade button and list hover fills over 120 ms; off by default |

Use `--font-scale`, `--reduce-motion` and `--hover-fades` with the app screen, `--gallery` or
`--fixture`, in a window or in a capture.

## Checks with no display

These flags draw offscreen. They need no display and no person at the window.

| Flag | What it does |
|---|---|
| `--capture FILE` | with `--gallery` or `--fixture FILE`: draws offscreen until a frame asks for no refresh (or for `--frames N` frames) and writes the last frame to FILE as PNG |
| `--size WxH` | the offscreen size in logical pixels (default 1280x800) |
| `--scale N` | the physical pixels per logical pixel (default 1) |
| `--conformance` | runs the gallery script of the ymui conformance check on the real renderer and fonts, and compares its trace with the cell trace |
| `--diff A B` | compares two PNG captures and exits 1 when more than `--changed-max N` (default 0) pixels changed |
| `--tolerance N` | with `--diff`: a pixel changed when a channel differs by more than N (default 0) |
| `--out FILE` | with `--diff`: writes the diff image to FILE |

For example, to compare the gallery at density 2 with an earlier capture:

```
ymir --gallery --capture new.png --scale 2
ymir --diff old.png new.png --out diff.png
```

`ymir -p PROMPT` runs the one-shot client without opening a window.

A flag that does not go with the mode, a size under 64 logical pixels or a scale out of range is a usage error:
`ymir` writes the usage and exits 2. When `ymir` is built, `zig build smoke` (`tools/gate/smoke.zig`) checks that
exit, 3 frames of the gallery and of the app screen, the captures against their goldens in `ui/gui/testdata`, and
the conformance at scale 1 and 2.
