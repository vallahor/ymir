# AST Rule Impact and Latency Benchmark

Paired A/B/C wall-clock latency measurements for `tools/ast_lint.zig` and
`server/src/syntax/ast_rules.zig` compiled in `ReleaseFast`.

- Date: 2026-12-14
- Binary: `./zig-out/bin/ast_lint` (`zig build ast_lint -Doptimize=ReleaseFast -- --help`)
- Corpus: `server/src` (125 `.zig` files) + `ui` (144 `.zig` files) = **269 Zig files**
- Changed-set slice (simulating `check_items.zig` per-edit evaluation): 5 large `.zig` files
  (`server/src/syntax/ast_rules.zig`, `server/src/backend/wire_codex.zig`,
  `server/src/backend/products.zig`, `ui/gui/main.zig`, `ui/tui/renderer.zig`)
- Protocol: 1 warm-up run per set, then 7 interleaved paired iterations (A, B, C) with `--quiet`.

## Rule sets

- **A (0 rules)**: empty rules directory (exercises early no-op short-circuit).
- **B (3 Zig rules)**: `no-bare-unreachable` (`not_inside = .{"test_declaration"}`),
  `no-panic-builtin` (`@panic` with `#eq?` and `not_inside`), and `no-embed-file` (`@embedFile`).
- **C (9 Zig rules + 1 `ban_shortcuts`)**: all 3 rules from B plus `no-c-import` (`@cImport`),
  `no-int-from-ptr` (`@intFromPtr`), `no-ptr-cast` (`@ptrCast`), `no-align-cast` (`@alignCast`),
  `no-export-fn` (`inside = .{"function_declaration"}`), and `no-placeholder-stub` (with a
  `ban_shortcuts` companion query).

## Results

### Full repository slice (`server/src` + `ui`, 269 Zig files)

| Config | Rules | Files scanned | Matches | Min (ms) | Median (ms) | p95 (ms) | Mean (ms) | Median / file |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| A | 0 | 0 (short-circuit) | 0 | 4 | 6 | 9 | 6.1 | 0.02 ms |
| B | 3 | 269 | 1,273 | 3,724 | 4,478 | 7,759 | 4,851.1 | 16.65 ms |
| C | 9 | 269 | 2,928 | 7,342 | 7,986 | 23,592 | 10,120.0 | 29.69 ms |

### Changed-file slice (5 Zig files)

| Config | Rules | Files scanned | Matches | Min (ms) | Median (ms) | p95 (ms) | Mean (ms) | Median / file |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| A | 0 | 0 (short-circuit) | 0 | 4 | 5 | 6 | 4.9 | 1.00 ms |
| B | 3 | 5 | 1 | 10 | 12 | 13 | 11.7 | 2.40 ms |
| C | 9 | 5 | 1 | 24 | 26 | 27 | 25.9 | 5.20 ms |

## Observations and recommendation

1. **Zero-rule overhead is negligible.** When `.ymir/rules/` is absent or empty, `ast_lint` exits
   in 4-6 ms without scanning or invoking Tree-sitter.
2. **Per-edit (`check_items.zig`) cost is interactive-safe.** Evaluating 3-9 rules on a 5-file
   changed set takes **12-26 ms median** (2.4-5.2 ms/file). Enabling `.ymir/rules/*.zon` by default
   for **changed-file checks** in `check{}` is safe and adds negligible turn latency.
3. **Full-repo sweeps scale linearly with rules and files.** On 269 Zig files, single-threaded
   `ast_lint` takes **4.5 s** (3 rules) to **8.0 s** (9 rules) median because Tree-sitter parses
   every file that passes literal pre-filtering sequentially. Keep full-repo `zig build ast_lint`
   scoped to changed paths or CI gates unless `tools/ast_lint.zig` is parallelized across files.

## Reproduction

```sh
# 1. Build ReleaseFast binary (installs zig-out/bin/ast_lint)
zig build ast_lint -Doptimize=ReleaseFast -- --help

# 2. Create temporary rule directories outside .ymir/rules/ (e.g. under $YMIR_SCRATCH)
#    and run paired timings against server/src and ui:
./zig-out/bin/ast_lint --quiet --rules-dir "$YMIR_SCRATCH/rules_a" server/src ui
./zig-out/bin/ast_lint --quiet --rules-dir "$YMIR_SCRATCH/rules_b" server/src ui
./zig-out/bin/ast_lint --quiet --rules-dir "$YMIR_SCRATCH/rules_c" server/src ui

# 3. Changed-file slice:
./zig-out/bin/ast_lint --quiet --rules-dir "$YMIR_SCRATCH/rules_c" \
  server/src/syntax/ast_rules.zig \
  server/src/backend/wire_codex.zig \
  server/src/backend/products.zig \
  ui/gui/main.zig \
  ui/tui/renderer.zig
```
