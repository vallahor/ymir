# Timeline replay with known Odin highlights

Use the private-export recipe in `../README.md`, with production `9ccb58b35d15acfb938d7a280ce755082ac0c7b8`. Use `visual_scene.zig` and the `visual_scene` build step from `2be4795`. In the export's `docs/parity/visual/`, use these pinned files instead of the historical inputs and loader:

- `106facf`: `scene.zig` and `scene_highlights.zig`
- `2ce024d`: `inputs/snapshot.json` (adaptive thinking, default scope)
- `6afddeb1`: `inputs/highlights.json` (known Odin grammar)

`inputs.sha256` identifies the two embedded inputs. `driver.sha256` identifies the installed scene driver used for both densities, not the `ymir` executable. The trace shows the expanded work rows and highlighted Odin code. The diff file headers are open; this pin has no patch field in the right-pane input. This is not a same-input pixel comparison with the earlier `817ede2` capture.
