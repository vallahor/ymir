# The GUI

`ymir` is the GUI client. It talks to the host over the wire, as `ymir-tui` does. It is not complete yet: the
default build does not make it. The flags are in `ui/gui/main.zig`.

## Build

You need Zig 0.17.1. Run the build from the repository root:

```
zig build gui -Dgui
```

The binary `ymir` is in `zig-out/bin`, and the licences of SDL, stb_truetype and the two fonts are in
`zig-out/share/licenses/ymir/`. Only `-Dgui` fetches SDL, so the other builds do not need it. `zig build check -Dgui`
and `zig build test -Dgui` also cover the GUI. `zig build run_gui -Dgui -- ARGS` builds and starts it.

A release made with `zig build release -Dgui` ships `ymir` beside `ymir-server` and puts the GUI licences in its
`licenses/` folder ([install.md](install.md#the-release-folder)).

## Text faces

On macOS, the window and offscreen renderer use the system UI face, its semibold weight, and the
system monospace face. CoreText selects a fallback for a missing character and draws into the
coverage atlas. System font files never go through stb_truetype. If the system has no glyph,
`ymir` tries its bundled faces and then draws a missing-glyph box. On Linux and Windows it uses
the bundled faces directly.

## Start the GUI

```
ymir [FOLDER]
```

The window shows the sessions of the project of FOLDER (the working folder by default) on the left, and the
timeline of the open session. When no host runs, `ymir` starts the `ymir-server` that is next to it.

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
