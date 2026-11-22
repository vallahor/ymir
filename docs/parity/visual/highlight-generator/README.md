# Highlight sidecar: generation receipt

**PENDING — unknown fixture, not a server observation.** `../inputs/highlights.json` currently holds the expected no-query result for `cafa17737293ddeddf1104c20302d0b352444169`. Its adjacent `highlights.sha256` identifies these placeholder bytes only. No generator binary has been built or run for this receipt. The [scene input correction](../README.md#thinking-setting) changes only the thinking setting, not the highlighted message or patch bytes. The corrected snapshot SHA-256 is embedded in both the fixture and driver.

The wire emits highlight triples on session item updates; there is no request to highlight an arbitrary message and an already recorded Git patch. A fake turn that makes fresh edits need not produce those exact patch bytes. Instead the driver calls the same two server functions as the runner (`server/src/runner/runner.zig:1288–1296,1328–1347`; `server/src/syntax/highlight.zig:705–761,764–785`). It runs the normal C parser libraries and their queries through the server module's build graph, without a provider, session store, user grammars or network session. Only compiled-in grammars are enabled. This verifies server span generation, not transport delivery.

- For `a2`, pass the entire decoded `data.text` to `message_highlights`, including Markdown and fences. Take only the `.text` wire field.
- For each diff file, pass its path as the edit argument and its **entire individual** `patch` in result details to `tool_highlights`. Take only `.result.patch`. Do not strip hunk marks, subtract offsets, split tokens, or drop spans from metadata if the server emits them.
- Roles are numeric `protocol.HighlightRole` ordinals, not theme names. The generator validates length, order, bounds and role range but never changes a span. An omitted field yields `[]`. Require nonempty spans on both Odin inputs for `known`; require empty arrays for `unknown`. `notes.txt` must remain plain. The requested status is an assertion, not a switch that disables parsing.

## Replay after slot release

Use a clean private export per server pin, not a worker build tree. From this artifact checkout, set `S` to a **fresh** directory under `$YMIR_SCRATCH`, `REV` to the full server SHA, `MODE` to `unknown` or `known`, and `ZIG` to the absolute Zig 0.17.1 executable. Historical unknown uses `cafa17737293ddeddf1104c20302d0b352444169`; known requires the reviewed Odin grammar pin. The snapshot passed to the driver always comes from the artifact checkout, not a new fixture in the build tree.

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

The package inputs must match that export's `build.zig.zon`. Use a prepared private `zig-pkg/` or fetch through the normal build with its private cache. A failed build, status mismatch or generator failure is not permission to substitute the placeholder. For `unknown`, compare the successful output byte for byte with the pending file. Before promoting `known` to `inputs/highlights.json`, retain the verified unknown JSON and digest under a separate historical name. Record the actual server SHA, generator SHA, executable/output hashes, mode, counts and command status here at generation time. Do not update the snapshot.
