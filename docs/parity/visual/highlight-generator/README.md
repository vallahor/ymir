# Highlight sidecar: generation receipt

Both replays completed on 2026-11-22, in the order below. Both used the unchanged corrected snapshot and driver from `2ce024d2340e757da85c1bc206dc2f838ab29152` on macOS 26.6.2 arm64, Zig 0.17.1 Debug. Each had its own export, HOME, TMPDIR and local cache; only these builds shared the private global cache. Each build and generator exited 0.

| Mode / artifact in `../inputs/` | Server SHA | `visual-highlights` executable SHA-256 | Output SHA-256 | Spans: a2 / src/main.odin / notes.txt |
|---|---|---|---|---|
| Unknown / `highlights-unknown.json` | `cafa17737293ddeddf1104c20302d0b352444169` | `1623c4e3a2af8f32feae943cef729a0cbcd60c656b712268029289c24d8b62d2` | `aa0cd4e7c5100d9a66cabf8607f3db4d43aa744a774fa22f75eb796efb303e7b` | 0 / 0 / 0 |
| Known / `highlights.json` | `be7d909e88185a5445f3adf113ec1d6a6df21a4e` | `f32f320db05c069ecb80ff590c5fbf14b2c8626f0ac9794722c3b17b0ff4e1e6` | `d8dfd06f95355a854e7120c0d8f0ed694d6df9cdc3147c38e62f2a8129d90721` | 14 / 23 / 0 |

`cmp` of the generated unknown JSON against the pending file from `2ce024d` exited 0 **before** the known build started. The historical file is the generated output. Both committed JSON files passed `shasum -a 256 -c` against their adjacent manifests. Known parser: tree-sitter-odin `d2ca8efb4487e156a60d5bd6db2598b872629403`, with `server/src/syntax/queries/odin/highlights.scm` at the known server SHA.

Input SHA-256: `snapshot.json` `4dfce8a25deca38bf21313fca11534ea1fb1466174bfffd1dab1cb4fede2c964`; `driver_build.zig` `f46e243200e16fd5403a1511745464a3235c0d4a435f8cc7f4d0cbc774512877`; `visual_highlights.zig` `bba95eacfeccf4c2bd9bf852ba63319b8e92df21e3d00818c1dc15844afad435`.

The wire emits highlight triples on session item updates; there is no request to highlight an arbitrary message and an already recorded Git patch. A fake turn that makes fresh edits need not produce those exact patch bytes. Instead the driver calls the same two server functions as the runner (`server/src/runner/runner.zig:1288–1296,1328–1347`; `server/src/syntax/highlight.zig:705–761,764–785`). It runs the normal C parser libraries and their queries through the server module's build graph, without a provider, session store, user grammars or network session. Only compiled-in grammars are enabled. This verifies server span generation, not transport delivery.

- For `a2`, pass the entire decoded `data.text` to `message_highlights`, including Markdown and fences. Take only the `.text` wire field.
- For each diff file, pass its path as the edit argument and its **entire individual** `patch` in result details to `tool_highlights`. Take only `.result.patch`. Do not strip hunk marks, subtract offsets, split tokens, or drop spans from metadata if the server emits them.
- Roles are numeric `protocol.HighlightRole` ordinals, not theme names. The generator validates length, order, bounds and role range but never changes a span. An omitted field yields `[]`. Require nonempty spans on both Odin inputs for `known`; require empty arrays for `unknown`. `notes.txt` must remain plain. The requested status is an assertion, not a switch that disables parsing.

## Replay

Use a clean private export per server pin, not a worker build tree. From this artifact checkout, set `S` to a **fresh** directory under `$YMIR_SCRATCH`, `REV` to the full server SHA, `MODE` to `unknown` or `known`, and `ZIG` to the absolute Zig 0.17.1 executable. Historical unknown uses `cafa17737293ddeddf1104c20302d0b352444169`; known uses `be7d909e88185a5445f3adf113ec1d6a6df21a4e`. The snapshot passed to the driver always comes from the artifact checkout, not a new fixture in the build tree.

```
set -eu
A="$PWD/docs/parity/visual"
mkdir -p "$S/src" "$S/home" "$S/tmp" "$S/global" "$S/local"
git archive "$REV" | tar -xf - -C "$S/src"
cp "$A/highlight-generator/driver_build.zig" "$S/src/driver_build.zig"
cp "$A/highlight-generator/visual_highlights.zig" "$S/src/server/src/visual_highlights.zig"
cd "$S/src"
export HOME="$S/home" TMPDIR="$S/tmp" ZIG_GLOBAL_CACHE_DIR="$S/global" LC_ALL=C TZ=UTC
"$ZIG" build --build-file driver_build.zig --cache-dir "$S/local" -j1 -Doptimize=Debug sidecar
./zig-out/bin/visual-highlights "$A/inputs/snapshot.json" "$MODE" > "$S/$MODE.json"
shasum -a 256 zig-out/bin/visual-highlights "$A/inputs/snapshot.json" "$S/$MODE.json"
```

The package inputs must match that export's `build.zig.zon`. Use a prepared private `zig-pkg/` or fetch through the normal build with its private cache. Compare generated output to `highlights-unknown.json` or `highlights.json` for the requested mode. The server source and driver determine spans; no UI build is needed.
