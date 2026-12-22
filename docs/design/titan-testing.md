# Titan Test Engine — Architecture and API Design (WP4b & WP9b)

Date: 2026-12-18 · Scope: Architecture and Zig 0.18 API design for **WP4b — Test engine core** (`ui/ymui/sim.zig`, `ui/ymui/levi/test_harness.zig`, `ui/ymui/titan/testing/`, plus minimal L0 hooks in `ui/gui/`) and design preview for **WP9b — Test engine rest** (visual golden catalog tools, debug live-window driver, and performance regression suite).

## Sources and Design References Inspected

### Internal Repository & Design Sources
- **Project prompt & work packages:** `.ymir/local/prompts/titan-prompt.md` (§2 target layers `:31-49`, §5 test engine goals/references/requirements `:181-215`, WP4b `:239`, WP9b `:247`, §7.1 credits `:261-265`).
- **Levi layout engine design:** `docs/design/levi.md` (§1.3 purity `:41-50`, §4.3 `MeasureCtx` `:733-775`, §4.4 memory & zero-alloc invariant `:777-799`, §5.5 cache equivalence oracle `:961-974`, §6.1 temporary Clay-vs-Levi oracle `:979-1003`, §6.2 hand-authored CSS conformance suite `:1004-1034`, §6.3 benchmarks `:1035-1050`).
- **Titan design-system design:** `docs/design/titan-design-system.md` (§7.4 inspector keyed state `:1200-1222`, §10.1 component gallery matrix `:1360-1366`, §10.3 `Provenance` & inspector `:1373-1399`).
- **Existing Ymir testing & GUI infrastructure:**
  - `ui/ymui/testing.zig:1-559` (`Script`, `Driver(R)`, `Testing`, `Recorder`, `settle_frames`, fixed pixel/cell text measure, duplicate-ID checks).
  - `ui/gui/headless_run.zig:245-403` (`Screen`, virtual/real `Clock`, `TextRecord`, `Runner` frame loop) and `ui/gui/headless.zig:382-459` (`CommandKind` script grammar, `parse_key`).
  - `ui/gui/cache_oracle.zig:1-305` (`Stage`, `check_work` tile tightness, `sequence` full vs cached RGBA comparison, `expect_metal_pixels` tolerance).
  - `ui/ymui/event.zig:10-230` (`Modifiers`, `KeyCode`, `Key`, `Mouse`, `Motion`, `Wheel`, `Pinch`, `Paste`, `Compose`, `Drop`, `Data`, `EventList`).
  - `ui/ymui/a11y.zig:18-120` (`Role`, `State`, `Node`, `Tree`, `EventKind`, deterministic diffing).
  - `ui/ymui/animation.zig:15-175` (`anim_step`, `step_at`, `Easing`, `Pacing`, `Animation`, `fade`, `reduce_motion`).
  - `ui/ymui/context.zig:1425-1461` (`refresh`, `redo_frame`, `wake_at`, `reduce_motion`, `window_focused`).
  - `ui/ymui/id.zig:8-45` (`Id`, `Key`, `make`), `ui/ymui/capture.zig:1-18`.
  - `docs/testing.md:1-161` (no invasive test-only code in production, leaf test roots, runtime `-Dfilter` via `tools/test_impact.zig`, 4-shard isolation via `tools/test_shards.zig`, resettable scratch arenas in Debug).

### External Architectural References (Read-Only, Behavior & Architecture Only)
- **GPUI** (`rev 272c7ad7bb4a`):
  - `crates/gpui/src/app/test_app.rs:192-422`: `TestApp` & `TestAppWindow` deterministic `run_until_parked`, `advance_clock`, clipboard/URL capture, keystroke/text/pointer simulation.
  - `crates/gpui/src/app/headless_app_context.rs:127-141`: headless `run_until_parked`, `simulate_window_scale_factor_change`, `advance_clock`.
  - `crates/gpui_scheduler/src/test_scheduler.rs:34,438-447,718`: `TestScheduler` virtual clock, `advance_clock_to_next_timer`, chronological `advance_clock` draining intermediate timers, `TestSchedulerConfig` with seed and randomized task ordering.
  - `crates/gpui/src/app/bench_context.rs:1335-1370`: unpaced window-level benchmarking (`run_until_idle`, `simulate_resize` at `:1350`, `bench_window`) inside the same test harness context.
  - `crates/gpui_visual_tests/src/bin/render_scenes.rs:1-130`, `compare_scenes.rs:1-109`, and `compare.rs:110-128`: catalog PNG rendering + `manifest.json`, per-OS baseline comparison producing `report.json`, `report.md`, and diff images, `Thresholds`, exit codes `0`/`1`/`2`.
  - `crates/gpui/src/inspector.rs:3-63`: `InspectorElementId` and `InspectorElementPath` qualifying global element identity with source location and instance disambiguation, compiled to zero cost when disabled.
- **Rune** (`rev f993510d`):
  - `crates/rune-cli/src/inspect_mcp.rs:1-60` and `crates/rune-cli/src/inspect/unix_socket.rs:1-40`: Unix domain socket + Windows named pipe client transport, `SUN_PATH_MAX` validation and safe long-path connection without mutating CWD, bounded reply sizes, and optional MCP stdio JSON-RPC 2.0 adapter.
  - `crates/rune/src/memo/verify.rs:1-81`: `MemoVerifyMode` (`:35`: `Off`, `Warn { every }`, `Strict { every }`) for opt-in cache-hit re-evaluation and structural diffing with zero release overhead.
  - `crates/rune/src/motion_gate/check/witness.rs:1-325`: declarative motion witnesses (`AnchorWitness`, `AlphaWitness`, `RevealGateSpec`, `RasterSeamSpec`, `ActionContract`, `WitnessSet`) for timeline invariants and pixel-snap stability.
  - `crates/rune-embed/src/headless.rs:18,168`: GPU-free synchronous `HeadlessEmbed` stepping frames with fixed `frame(dt)` and querying/clicking nodes by key.
- **gpui-component** (`rev 3cd7ee629fb3`):
  - `crates/kit/src/driver.rs:1-80`: in-process live-window driver gated on debug/opt-in + user-only socket/pipe/stdin, driving real windows without moving the OS pointer or activating macOS foreground, plus `deny_input` for sensitive windows.
  - `crates/story/src/stories/`: per-component story catalog with structured fixture data.

---

## 1. Architecture & WP4b / WP9b Split

### 1.1 Design Goals and Non-Negotiable Constraints

The Titan test engine validates Levi layout, Titan components, themes, animations, caches, and L0 rendering in **seconds** without opening a window, sleeping on a wall clock, or relying solely on opaque pixel diffs. It obeys five repository invariants:

1. **Upward-only layer boundaries (`titan-prompt.md` §2):**
   - **L1 (`ui/ymui/sim.zig`):** Hosts the shared simulation primitives (`VirtualClock`, `InputDriver`, `InputOp`, `EnvEvent`, `QueuedEnvEvent`, `DragOptions`, `ScrollUnit`, `KeyTransition`, `ThemeMode`, `Contrast`) alongside `ui/ymui/event.zig` and `ui/ymui/testing.zig`. Imports only `std` and L1 `ymui.{event, metrics}` — zero L2/L3/L0 dependency.
   - **L2 (`ui/ymui/levi/`):** Pure layout harness (`ui/ymui/levi/test_harness.zig`) and conformance tests import only `std` and `levi` — zero `ymui.Context`, zero Titan, zero SDL.
   - **L3 (`ui/ymui/titan/testing/`):** Imports L1 (`ymui`, re-exporting `ymui.sim.VirtualClock` from `titan.testing.clock` and `ymui.sim.{InputDriver, InputOp, EnvEvent, ...}` from `titan.testing.input`), L2 (`levi`, re-exporting `levi.test_harness` as `titan.testing.layout`), and L3 (`titan`), with zero dependency on L0 (`ui/gui/`, SDL3, `ui/tui/`) or L5 (`ui/app/`).
   - **L0 (`ui/gui/`):** Platform runners and test hooks (`headless_run.zig`, `cache_oracle.zig`, and WP9b `live_driver.zig`) import **only L0 (`gui`) and L1 (`ymui`, including `ymui.sim`)** — never importing upward into L3 `titan.testing`. Full-stack integration tests that pair L0 pixel capture with L3 `titan.testing.oracle` live in top-level test entry points under `ui/tests/` (entry points may import L0 + L3 + L5 per `titan-prompt.md:37,42`).
   - **CLI tools (`tools/`):** Native Zig 0.18 executables (`tools/render_scenes.zig`, `tools/compare_scenes.zig`, `tools/ui_inspect_mcp.zig`) wired into `build.zig` (never Lua or shell scripts).
2. **No invasive test-only production code (`docs/testing.md:94-114`):**
   - Production modules accept explicit dependencies at construction (`Clock` / `now_ms`, `MeasureCtx`, `EventList`, `FrameHooks`) rather than `if (builtin.is_test)` logic forks or `*_for_test` methods.
   - Inspector provenance (`Provenance`, `docs/design/titan-design-system.md:1378-1391`), debug cache probes, and WP9b live-window driver hooks are gated behind explicit `build_options` flags and compile to `@sizeOf(T) == 0` in standard release builds.
3. **Leaf-root compilation and runtime `-Dfilter` (`docs/testing.md:116-155`):**
   - Pure layout tests and windowless Titan tests live in dedicated acyclic leaf `b.addTest` roots (`test_levi`, `test_titan`) that compile and run without linking SDL3 or `ymir-server`.
   - `build.zig` never sets `.filters` on `b.addTest(...)`; filtering goes through `tools/test_impact.zig` over Zig's `--listen=-` protocol (~1 s filter switch).
   - `zig build check` attaches separate non-emitted `b.addTest(...)` steps so type checking never links test executables.
   - Multi-test runs remain isolated for `tools/test_shards.zig` (`-Dshards=1..16`, isolated `safe_root`, zero shared global mutable state).
4. **Zero-allocation steady state & fast Debug execution (`docs/testing.md:142-155`, `docs/design/levi.md:794-799`):**
   - `TestHarness` pre-allocates scratch buffers and uses a resettable `std.heap.ArenaAllocator` inside hot multi-frame / table-driven loops so Debug builds avoid per-allocation DWARF stack-trace overhead on `std.testing.allocator`.
   - Steady-state frame builds assert `allocations == 0` via `std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 })` after warm-up.
5. **Explicit Zig 0.18 `std.Io`:**
   - All file, socket, pipe, PNG, and wall-clock benchmark timing calls accept `io: std.Io` explicitly (`std.Io.Timestamp.now(io, .awake)`, `std.Io.Dir`, `std.Io.File`, `std.Io.net`, `*std.Io.Writer`). Pure layout, virtual clock, and windowless component tests require no `std.Io` at all.

### 1.2 Directory Layout and Module Graph

```text
ui/ymui/
  sim.zig                     # §4 & §6 Shared L1 VirtualClock + InputDriver + InputOp + EnvEvent (zero L2/L3/L0)

ui/ymui/levi/
  test_harness.zig            # §2 Pure L2 Levi layout harness + FixedFontMeasure (zero L1/L3/SDL)
  conformance_test.zig        # Hand-authored CSS conformance suite (pure L2, no L1/L3/L0)
  clay_oracle_test.zig        # Temporary WP5 differential oracle (deleted atomically in WP5b)

ui/ymui/titan/testing/
  root.zig                    # Public namespace re-exports (`titan.testing`, including `pub const layout = levi.test_harness`)
  harness.zig                 # §3 Windowless TestHarness(DS) + FrameSnapshot + Query + NodeView
  diagnostics.zig             # §3 Rich node-path expected-vs-actual diff formatter (*std.Io.Writer)
  clock.zig                   # §4 Re-exports `ymui.sim.VirtualClock` + L3 `TestScheduler` (timers, tasks, seeded PRNG)
  motion.zig                  # §5 TimelineSampler + MotionWitnesses + IdleProbe
  input.zig                   # §6 Re-exports `ymui.sim.{InputDriver, InputOp, EnvEvent, ...}` + L3 token helpers
  oracle.zig                  # §7 Windowless L1-L4 dual-pass cache oracle, CacheVerifyMode, conformance runner
  story.zig                   # §8.1 Story trait & variant×size×state catalog registration (WP8/WP9b)
  perf.zig                    # §8.3 PerfHarness + baseline JSON comparator (WP9b)

ui/gui/
  headless_run.zig            # L0 headless runner consuming L1 `ymui.sim.{InputDriver, VirtualClock}` (zero L3 import)
  cache_oracle.zig            # L0 pixel & damage oracle using L0 `gui` + L1 `ymui.sim` (zero L3 import)
  live_driver.zig             # §8.2 Debug-only L0 in-process window driver hook (WP9b, L1 `ymui.sim` + `EventList` only)

ui/tests/
  gui_cache_oracle_test.zig   # Entry-point integration test pairing L0 pixel capture with L3 `titan.testing.oracle`

tools/
  render_scenes.zig           # §8.1 Offscreen PNG catalog renderer + manifest.json (WP9b)
  compare_scenes.zig          # §8.1 Baseline comparator -> report.json, report.md, diff PNGs (WP9b)
  ui_inspect_mcp.zig          # §8.2 Optional MCP stdio JSON-RPC adapter over live_driver socket (WP9b)
```

Import direction diagram:

```text
Entry points (`ui/tests/`, `ymir-gui`) ──► L5 ui/app + L3 titan (+ titan.testing) + L0 gui
L5 ui/app/tests                        ──► L3 titan + titan.testing (zero L0)
L3 titan.testing                       ──► L3 titan + L2 levi (+ levi.test_harness) + L1 ymui (+ ymui.sim) (zero L0)
L2 levi (+ tests)                      ──► L2 levi + std only                                               (zero L1/L3/L0)
L0 ui/gui/ (`headless_run`, `cache_oracle`, `live_driver`) ──► L0 gui + L1 ymui (+ ymui.sim)                (zero L3)
tools/                                 ──► L0 gui (render_scenes) | std only (compare_scenes, ui_inspect_mcp)
```

### 1.3 WP4b vs. WP9b Split

WP4b ships **before** Levi implementation (WP5) and design-system machinery (WP8) so every subsequent work package validates against it immediately (`titan-prompt.md:239`). WP9b lands once components, stories, and migration are in place (`titan-prompt.md:247`).

| Work Package | `titan-prompt.md` §5.3 Items | Deliverables | Build Steps |
|---|---|---|---|
| **WP4b — Test engine core** | #1, #2, #3, #4, #5, #7 | `ymui/sim.zig`, `levi/test_harness.zig`, `titan/testing/{root,harness,diagnostics,clock,motion,input,oracle}.zig`, `headless_run.zig` L1 `ymui.sim` adoption, `cache_oracle.zig` L0 damage extension + `ui/tests/gui_cache_oracle_test.zig`, 1 real Titan + 1 L4 example test per core kind | `zig build test_levi`, `zig build test_titan`, `zig build test_gui_oracle -Dui=gui` |
| **WP9b — Test engine rest** | #6, #8, #9, #10 | `tools/render_scenes.zig`, `tools/compare_scenes.zig`, per-OS golden baselines, `ui/gui/live_driver.zig`, `tools/ui_inspect_mcp.zig`, `titan/testing/perf.zig` + baselines, full speed-budget enforcement and runner timing summary | `zig build render_scenes`, `zig build compare_scenes`, `zig build test_titan_perf -Doptimize=ReleaseFast`, `zig build ui_inspect_mcp` |
---

## 2. Pure Layout Test Harness (§5.3 #1)

### 2.1 Architecture

The pure layout harness runs Levi (`LayoutStore` + iterative solver + `round_tree`) directly with **no `ymui.Context`, no Titan theme/recipes, no render commands, and no SDL**. It serves both L2 unit/conformance tests (`ui/ymui/levi/conformance_test.zig`) and rapid regression checks for flexbox, block flow, absolute positioning, intrinsic sizing, `rem` scaling, DPI edge snapping, and CSS Grid.

- **Single reusable store:** `LayoutHarness` owns one pre-allocated `levi.LayoutStore` and one resettable scratch `std.heap.ArenaAllocator` (sizing default: 1,024 node capacity, expandable on demand between cases). Between table rows it calls `store.reset_for_test_case()` (zero syscalls, zero page frees), sustaining **> 5,000 cases/second** in Debug and keeping the full pure layout suite well under **1 s**.
- **Deterministic fixed test font (`FixedFontMeasure`):** Implements `levi.MeasureCtx` (`docs/design/levi.md:763-770`) with zero allocations and zero OS font-engine variance:
  - Supports both `.pixel` (GUI) and `.cell` (TUI) units (`docs/design/levi.md:51-64`).
  - Deterministic ASCII/UTF-8 advance widths per `TextRole` (extending `ui/ymui/testing.zig:293-308`: e.g. `.ui`/`.mono` = 8 px, `.small` = 7 px, `.h3` = 9 px, `.h2` = 10 px, `.h1` = 12 px, CJK/wide codepoints = 2× advance; TUI `.cell` = `wcwidth` cells × 1 line).
  - Deterministic word-boundary line wrapping under `avail_width`, returning exact `width`, `height`, `min_content_width` (widest unbreakable token), `max_content_width` (unwrapped single line), and `first_baseline` (`ascent` = `0.75 * line_height` in `.pixel`, `0` in `.cell`).
  - Optional per-leaf override table so spec conformance cases (such as `flex_baseline_mixed` in `docs/design/levi.md:1019`) can specify exact synthetic `(width, height, first_baseline)` leaf metrics without coupling to any font table.

### 2.2 Zig 0.18 API

```zig
const std = @import("std");
const levi = @import("levi");

pub const FontUnit = enum(u8) { pixel, cell };

/// Pure L2 font role enum packed into `levi.MeasureKey.font_key` (no L1 `ymui` import required).
pub const TestFontRole = enum(u8) { ui, medium, mono, bold, small, h1, h2, h3 };

pub const FixedFontMeasure = struct {
    unit: FontUnit = .pixel,
    scale_factor: f32 = 1.0,
    rem_px: f32 = 16.0,
    leaves: []const LeafSpec = &.{},

    pub const LeafSpec = struct {
        key_id: u64,
        text: []const u8 = "",
        role: TestFontRole = .ui,
        /// Optional explicit metrics override (for synthetic CSS baseline/intrinsic tests).
        override: ?levi.MeasureResult = null,
    };

    pub fn measure_ctx(self: *const FixedFontMeasure) levi.MeasureCtx {
        return .{
            .ptr = @ptrCast(@constCast(self)),
            .measure_fn = measure_erased,
        };
    }

    fn measure_erased(ptr: *anyopaque, req: levi.MeasureRequest) levi.MeasureResult {
        const self: *const FixedFontMeasure = @ptrCast(@alignCast(ptr));
        for (self.leaves) |leaf| {
            if (leaf.key_id != req.key.id) continue;
            if (leaf.override) |exact| return exact;
            return self.measure_utf8(leaf.text, leaf.role, req.avail_width);
        }
        return .{ .width = 0, .height = 0, .min_content_width = 0, .max_content_width = 0 };
    }

    pub fn measure_utf8(
        self: *const FixedFontMeasure,
        text: []const u8,
        role: TestFontRole,
        avail_width: levi.AvailableSpace,
    ) levi.MeasureResult {
        // Pure deterministic UTF-8 token scan: zero allocations, exact wrap & baseline.
        _ = .{ self, text, role, avail_width };
        unreachable;
    }
};

pub const ExpectedBox = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    first_baseline: ?f32 = null,
    content_width: ?f32 = null,
    content_height: ?f32 = null,
};

pub const NodeSpec = struct {
    name: []const u8,
    style: levi.Style = .{},
    text: ?[]const u8 = null,
    text_role: TestFontRole = .ui,
    expected: ExpectedBox,
    children: []const NodeSpec = &.{},
};

pub const LayoutCase = struct {
    id: []const u8,
    viewport_width: f32,
    viewport_height: f32,
    unit: FontUnit = .pixel,
    scale_factor: f32 = 1.0,
    rem_px: f32 = 16.0,
    /// 0.0 for post-snap exact checks; e.g. 0.01 for raw unrounded checks.
    tolerance_px: f32 = 0.0,
    snap: bool = true,
    root: NodeSpec,
};

pub const LayoutHarness = struct {
    gpa: std.mem.Allocator,
    store: levi.LayoutStore,
    scratch: std.heap.ArenaAllocator,
    leaf_buf: std.ArrayList(FixedFontMeasure.LeafSpec) = .empty,

    pub const RunError = error{
        OutOfMemory,
        LayoutMismatch,
        CapacityExceeded,
    };

    pub fn init(gpa: std.mem.Allocator, max_nodes: u32) !LayoutHarness {
        return .{
            .gpa = gpa,
            .store = try levi.LayoutStore.init(gpa, .{ .initial_capacity = max_nodes }),
            .scratch = .init(gpa),
        };
    }

    pub fn deinit(self: *LayoutHarness) void {
        self.leaf_buf.deinit(self.gpa);
        self.store.deinit();
        self.scratch.deinit();
        self.* = undefined;
    }

    /// Runs one declarative case and formats exact node-path diffs into `err_out` on failure.
    pub fn run_case(self: *LayoutHarness, case: LayoutCase, err_out: *std.Io.Writer) RunError!void {
        _ = self.scratch.reset(.retain_capacity);
        self.leaf_buf.clearRetainingCapacity();
        // 1. Walk `case.root`, populate `store` nodes & `leaf_buf`
        // 2. Call `store.solve(...)` and optionally `store.round_tree(case.scale_factor)`
        // 3. Compare every node against `NodeSpec.expected`; on mismatch write diagnostic & return error.LayoutMismatch
        _ = err_out;
    }

    /// Runs a full table of cases, checking steady-state zero-alloc invariant after warmup.
    pub fn run_table(self: *LayoutHarness, cases: []const LayoutCase, err_out: *std.Io.Writer) RunError!void {
        for (cases) |case| try self.run_case(case, err_out);
    }
};
```

### 2.3 Failure Diagnostic Format

When any node diverges, `run_case` emits a single deterministic, greppable block:

```text
FAIL layout case "flex_weighted_shrink_freeze" (viewport=200x40 scale=1.0 rem=16 unit=pixel):
  node: root/c1 (slot=2)
  field      expected     actual       delta
  x          120.00       100.00       -20.00
  width      80.00        100.00       +20.00
  (y=0.00, height=40.00 matched)
```

---

## 3. Windowless Component Test Harness & Query Tree (§5.3 #2)

### 3.1 Architecture

Instead of testing components only through flat command-line text dumps (`ui/ymui/testing.zig:449-503`) or full SDL screenshots, `TestHarness(DS)` runs a complete Titan frame **entirely in memory** (Levi + `ymui.Context` + `CompiledTheme(DS)` + `titan.StateStore` + `VirtualClock` + `InputDriver`) and materializes an immutable `FrameSnapshot` for structural queries and rich assertions.

- **Design-system generic (`DS`):** `TestHarness(DS)` is parameterized over any comptime `DesignSystem` (`docs/design/titan-design-system.md:412-555`), so Titan core tests run against `titan.DefaultDS`, L4 tests run against `YmirDS`, and external design-system tests run against custom specs (`AcmeDS`) with zero code duplication.
- **Stable hierarchical `id_path`:** Mirrors the `id.zig` scope stack (`ui/ymui/id.zig:27-45`) and GPUI's `InspectorElementPath` concept (`gpui/src/inspector.rs:33-40`). During a frame with inspector/testing metadata enabled, pushing a keyed scope (`ctx.push_key("settings")`, `ctx.push_key("audio")`, `ctx.push_key("mute_toggle")`) appends a segment to a pre-allocated path stack in `Context`. Unnamed siblings receive deterministic `<component>#<ordinal>` segments (e.g. `"toolbar/button#0"`, `"toolbar/button#1"`), so every element has a human-readable, stable path across refactors.
- **Unified `NodeView` projection:** `FrameSnapshot` joins four existing frame outputs by element `Id` into one compact SoA table (`nodes: []const NodeView`):
  1. **Layout & geometry (Levi):** `rect` (snapped logical rect), `unrounded_rect`, `content_size`, `clip_rect` (intersection of active scissor/clip stack), `visible` (`clip_rect` intersection is non-empty and not `display: none` or `opacity == 0`), `clipped` (`rect` extends outside `clip_rect`), `z_index`.
  2. **Interaction & focus (L1 `Context` & `focus.zig`):** `focused`, `focus_visible`, `hovered`, `pressed`, `hit_testable` (present in top hit zone at its visible center without being occluded by a higher-z `Occluder`).
  3. **Accessibility (`ui/ymui/a11y.zig`):** `role: a11y.Role`, `name: []const u8`, `value: []const u8`, `a11y_state: a11y.State` (`on`, `selected`, `disabled`, `focused`, `expanded`, `invalid`).
  4. **Visual provenance & resolved paint (`docs/design/titan-design-system.md:1378-1391`):** Carries `provenance: titan.Provenance` verbatim (`element_id`, `component`, `variant`, `size`, `part`, `state: InteractionState`, `fill_token`, `text_token`, `border_token`, `radius_token`, `source`, `cached_by_subtree`), plus three frame-joined fields materialized onto `NodeView` from the recipe table and emitted `ymui.command.Command` stream: `recipe: []const u8` (recipe name registered for `component`), `resolved_bg: ?ymui.command.Color`, and `resolved_fg: ?ymui.command.Color`.

### 3.2 Zig 0.18 Query & Assertion API

```zig
const std = @import("std");
const ymui = @import("ymui");
const titan = @import("titan");
const clock_mod = @import("clock.zig");
const input_mod = @import("input.zig");

pub const NameMatch = union(enum) {
    any,
    exact: []const u8,
    contains: []const u8,
};

pub fn Query(comptime DS: type) type {
    return struct {
        /// Exact slash path ("settings/audio/mute") or suffix match when `path_suffix = true`.
        id_path: ?[]const u8 = null,
        path_suffix: bool = false,
        role: ?ymui.a11y.Role = null,
        name: NameMatch = .any,
        /// Closed-enum component & part filters (zero string comparison on closed sets).
        component: ?DS.ComponentId = null,
        part: ?DS.AnyPartId = null,
        visible_only: bool = true,
        /// 0-based index when selecting a specific occurrence; null requires exactly 1 match in `one()`.
        nth: ?u32 = null,
    };
}

/// Type-erased default query alias for tests that do not filter on DS-specific component/part enums.
pub const DefaultQuery = Query(titan.DefaultDesignSystem);

pub const NodeView = struct {
    id: ymui.Id,
    id_path: []const u8,
    rect: ymui.metrics.Rect,
    clip_rect: ymui.metrics.Rect,
    visible: bool,
    clipped: bool,
    z_index: i16,
    focused: bool,
    focus_visible: bool,
    hit_testable: bool,
    role: ymui.a11y.Role,
    name: []const u8,
    value: []const u8,
    a11y_state: ymui.a11y.State,
    /// Recipe name joined from the design system's recipe registry for `provenance.component`.
    recipe: []const u8,
    /// Resolved paint colors joined from the element's emitted `Command` records (null if unpainted).
    resolved_bg: ?ymui.command.Color,
    resolved_fg: ?ymui.command.Color,
    /// Exact inspector provenance record (`docs/design/titan-design-system.md:1378-1391`).
    provenance: titan.Provenance,
};

pub const QueryError = error{
    NotFound,
    AmbiguousMatch,
    AssertionFailed,
};

pub const FrameSnapshot = struct {
    frame_index: u64,
    now_ms: u64,
    refresh_requested: bool,
    refresh_source: ?std.lang.SourceLocation,
    next_wake_ms: ?u64,
    wake_source: ?std.lang.SourceLocation,
    nodes: []const NodeView,
    commands: []const ymui.command.Command,
    a11y_tree: *const ymui.a11y.Tree,

    /// Returns the single node matching `q`, or logs candidate diagnostics and fails.
    pub fn one(self: *const FrameSnapshot, q: Query, err_out: *std.Io.Writer) QueryError!NodeView {
        _ = .{ self, q, err_out };
        unreachable;
    }

    /// Writes all matching nodes into caller-provided slice `out` (zero allocation).
    pub fn all(self: *const FrameSnapshot, q: Query, out: []NodeView) []NodeView {
        _ = .{ self, q, out };
        unreachable;
    }

    pub fn count(self: *const FrameSnapshot, q: Query) u32 {
        _ = .{ self, q };
        unreachable;
    }
};

pub const HarnessOptions = struct {
    width: f32 = 1280,
    height: f32 = 800,
    density: f32 = 2.0,
    unit: ymui.metrics.Unit = .pixel,
    theme_mode: titan.tokens.ThemeMode = .dark,
    contrast: titan.tokens.Contrast = .normal,
    reduce_motion: bool = false,
    seed: u64 = 0x5449_5441_4E01,
    randomize_tasks: bool = false,
    /// When true, asserts 0 heap allocations on every steady-state frame after frame 1.
    assert_zero_alloc: bool = false,
};

pub fn TestHarness(comptime DS: type) type {
    return struct {
        const Self = @This();
        pub const FrameFn = *const fn (ctx: *titan.Context(DS)) anyerror!void;

        gpa: std.mem.Allocator,
        ctx: *titan.Context(DS),
        clock: ymui.sim.VirtualClock,
        scheduler: clock_mod.TestScheduler,
        input: ymui.sim.InputDriver,
        font: titan.levi.test_harness.FixedFontMeasure,
        snapshot_arena: std.heap.ArenaAllocator,
        /// Deep-copied into `snapshot_arena` each frame (never aliases growable `ctx` storage).
        last_snapshot: ?FrameSnapshot = null,
        diag_buf: std.Io.Writer.Allocating,
        frames_run: u64 = 0,
        frame_wake_due_ns: ?i64 = null,
        pub fn init(gpa: std.mem.Allocator, options: HarnessOptions) !Self {
            _ = .{ gpa, options };
            unreachable;
        }

        pub fn deinit(self: *Self) void {
            self.diag_buf.deinit();
            self.snapshot_arena.deinit();
            self.input.deinit();
            self.scheduler.deinit();
            self.ctx.destroy(self.gpa);
            self.* = undefined;
        }

        /// Executes exactly one stateless frame with currently queued input, syncs `end_observed`
        /// (`refresh` / `wake_at_ms`) into `scheduler` (§4.1 #3), and updates `last_snapshot`.
        pub fn frame(self: *Self, build_fn: FrameFn) !FrameSnapshot {
            _ = .{ self, build_fn };
            unreachable;
        }

        /// Executes one frame with caller-owned typed state (no `anytype`, no stored callback).
        pub fn frame_with(
            self: *Self,
            comptime State: type,
            state: *State,
            build_fn: *const fn (ctx: *titan.Context(DS), state: *State) anyerror!void,
        ) !FrameSnapshot {
            _ = .{ self, state, build_fn };
            unreachable;
        }

        /// Pumps stateless frames and due scheduler tasks until quiescent or `max_frames` is reached.
        pub fn settle(self: *Self, build_fn: FrameFn, max_frames: u32) !u32 {
            _ = .{ self, build_fn, max_frames };
            unreachable;
        }

        /// Pumps stateful frames and due scheduler tasks until quiescent or `max_frames` is reached.
        pub fn settle_with(
            self: *Self,
            comptime State: type,
            state: *State,
            build_fn: *const fn (ctx: *titan.Context(DS), state: *State) anyerror!void,
            max_frames: u32,
        ) !u32 {
            _ = .{ self, state, build_fn, max_frames };
            unreachable;
        }

        /// Virtual-clock & deterministic scheduler entry points (§5.3 #3):
        /// Advances virtual time by `ms` milliseconds, firing due timers and `frame_wake` callbacks in order.
        pub fn advance(self: *Self, ms: u64, build_fn: FrameFn) !u32 {
            _ = .{ self, ms, build_fn };
            unreachable;
        }

        /// Jumps virtual time directly to the next scheduled timer or `frame_wake_due_ns` and runs it.
        pub fn advance_to_next_timer(self: *Self, build_fn: FrameFn) !bool {
            _ = .{ self, build_fn };
            unreachable;
        }

        /// Runs due timers and scheduled frames until no pending timers/wakes remain (bounded by `max_steps`).
        pub fn run_until_idle(self: *Self, build_fn: FrameFn, max_steps: u32) !u32 {
            _ = .{ self, build_fn, max_steps };
            unreachable;
        }

        /// Steps virtual time by fixed `dt_ms` and executes exactly one frame (updating `frame_wake_due_ns` from `ctx.end`).
        pub fn step_frame(self: *Self, dt_ms: u64, build_fn: FrameFn) !FrameSnapshot {
            _ = .{ self, dt_ms, build_fn };
            unreachable;
        }
        /// Convenience: resolves a node by `Query` in the latest snapshot and queues a click at its visible center.
        pub fn click(self: *Self, q: Query) !void {
            const snap = self.last_snapshot orelse return error.NotFound;
            const node = try snap.one(q, &self.diag_buf.writer);
            try self.input.click(node.rect.center());
        }

        pub fn expect_node(self: *Self, q: Query, expected: NodeExpectation) QueryError!NodeView {
            const snap = self.last_snapshot orelse return error.NotFound;
            const node = try snap.one(q, &self.diag_buf.writer);
            try check_node_expectation(node, expected, &self.diag_buf.writer);
            return node;
        }
    };
}

pub const NodeExpectation = struct {
    rect: ?ymui.metrics.Rect = null,
    rect_tol_px: f32 = 0.0,
    visible: ?bool = null,
    clipped: ?bool = null,
    z_index: ?i16 = null,
    focused: ?bool = null,
    focus_visible: ?bool = null,
    hit_testable: ?bool = null,
    role: ?ymui.a11y.Role = null,
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    disabled: ?bool = null,
    selected: ?bool = null,
    expanded: ?bool = null,
    invalid: ?bool = null,
    /// Closed-enum provenance checks (typed against `DS`; never compared via stringly-typed `std.mem.eql`).
    recipe: ?DS.ComponentId = null,
    variant: ?DS.AnyVariantId = null,
    part: ?DS.AnyPartId = null,
    fill_token: ?DS.ColorRole = null,
    text_token: ?DS.ColorRole = null,
    border_token: ?DS.ColorRole = null,
    radius_token: ?titan.tokens.RadiusToken = null,
};

fn check_node_expectation(node: NodeView, exp: NodeExpectation, w: *std.Io.Writer) QueryError!void {
    _ = .{ node, exp, w };
    unreachable;
}
```

### 3.3 Rich Diff Failure Diagnostics (`diagnostics.zig`)

Every failed query or assertion prints structured context so a human or coding agent fixes the bug without rerunning with printfs:

```text
FAIL component assertion at frame=4 t=64ms seed=0x544954414e01:
  node path : "settings/theme/save_btn" (id=0x9a41c20e17b033f1)
  a11y      : role=.button name="Save" state={focused=true, disabled=false}
  provenance: component="Button" recipe="button" variant="primary" size="md" part="root"
              tokens={fill="accent.bg.hover" text="accent.fg" border="accent.border" radius="md"}
              source=ui/app/pages/settings.zig:142:17
  mismatches:
    field       expected           actual
    fill_token  "accent.bg.active" "accent.bg.hover"
    rect.width  96.00              104.00 (delta +8.00)
```

When `one(q)` fails with `error.NotFound`, `diagnostics.zig` prints the query predicate plus the top 5 closest nodes (matching role or nearest `id_path` prefix) and notes whether a matching node exists but was filtered out by `visible_only = true` (e.g., clipped offscreen or `display: none`).

### 3.4 Performance Budget

- **Single component test:** `< 10 ms` (in-memory arena reset, `FixedFontMeasure`, no SDL init, no PNG encode).
- **Full Titan component suite (all components × interactions):** `< 10 s` total across shards in Debug; `< 1 s` in ReleaseFast.

---

## 4. Virtual Clock & Deterministic Scheduler (§5.3 #3)

### 4.1 Design Principles

Today, time is fragmented across `ui/ymui/testing.zig:250` (`Testing.clock_ms += frame_ms`) and `ui/gui/headless_run.zig:255-341` (`Screen.Clock` union), neither of which models pending timers, background tasks, or randomized task interleavings. Following the deterministic scheduling architecture of GPUI (`gpui_scheduler/src/test_scheduler.rs:34,438-447,718`) and `HeadlessEmbed::frame(dt)` (`rune-embed/src/headless.rs:168`), Titan introduces a shared L1 `VirtualClock` (`ui/ymui/sim.zig`) paired with an L3 `TestScheduler` (`ui/ymui/titan/testing/clock.zig`) used across unit tests, `TestHarness`, and scripted `headless_run.zig`.

1. **Zero real sleeps:** Time advances **only** when the test explicitly calls `advance(ms)`, `advance_ns(ns)`, `advance_to_next_timer()`, or `step_frame(dt_ms)`.
2. **Chronological timer draining:** Advancing `clock` by `500 ms` does **not** jump straight to `t + 500` if a tooltip timer expires at `t + 300 ms` or a debounce fires at `t + 150 ms` — the scheduler always drains ready items in strict `(due_ns, priority, seq)` order (even if `VirtualClock` was stepped past several deadlines via `step_frame` or `advance_ms`), advances `clock` to each timer's exact `due_ns`, and exposes `item.due_ns` as the firing timestamp (matching `test_scheduler.rs:447-465`), then finally lands at `t + 500 ms`.
3. **Frame wakeup unification across L1 -> L3 (no upward import from L1 `Context`):** L1 `ymui.Context` (`ui/ymui/context.zig:499-500,1425-1460`) never imports or calls L3 `TestScheduler`; it only records `ctx.refresh_source` (via `ctx.refresh(src)`) and `ctx.wake_at_ms` (via `ctx.wake_at(time_ms, src)`, plus `ctx.wake_source: ?std.lang.SourceLocation` added in WP4b) and surfaces them in `Context.end_observed` (`ui/ymui/context.zig:2051-2052`). After every frame, `TestHarness` inspects `observed.refresh` and `observed.wake_at_ms` and schedules (replacing any prior pending `.frame_wake`) a `.frame_wake` item on `TestScheduler`: `delay_ns = 0` when `observed.refresh != null`, or `due_ns = wake_at_ms * std.time.ns_per_ms` when `observed.wake_at_ms != null`. `advance_to_next_timer()` therefore wakes up for animations, caret blinks, tooltip delays, and debounced callbacks identically while preserving strict layer isolation.
4. **Seeded PRNG task interleavings:** Ready items sharing the exact same `(due_ns, priority)` are popped in strict FIFO `seq` order by default, or in deterministic pseudo-random order using `std.Random.DefaultPrng.init(seed)` when `randomize_order = true`. Any failure prints `seed=0x{x}` so flaky interleavings reproduce 100% reliably via `-Dtest-seed=...` or passing `.seed = ...` in `HarnessOptions`.
5. **Data-layout & steady-state invariants (D4, C2, M3):** `ScheduledItem` stores pure value fields (`kind: TaskKind`, `payload: PayloadIdx`) with zero stored pointers or callbacks (`*anyopaque` / function pointers); `TestScheduler` stores no `*VirtualClock` field and instead receives `clock: *VirtualClock` per call. `pending` is bounded by `SchedulerConfig.max_pending` and pre-reserved in `init` so steady-state `schedule()` performs zero heap allocations (`appendAssumeCapacity`).

### 4.2 Zig 0.18 API (L1 `ui/ymui/sim.zig` + L3 `ui/ymui/titan/testing/clock.zig`)

`VirtualClock` lives in **L1 `ui/ymui/sim.zig`** (shared directly by `ui/gui/headless_run.zig` and re-exported by `ui/ymui/titan/testing/clock.zig`) with the exact non-zero origin `1_000_000 ms` (`1_000_000_000_000 ns`) from `ui/gui/headless_run.zig:91` so adopting the shared clock never shifts scripted timers or golden captures:

```zig
// In L1: ui/ymui/sim.zig (re-exported by ui/ymui/titan/testing/clock.zig)
const std = @import("std");

/// Non-zero virtual clock origin matching `ui/gui/headless_run.zig:91` (`VIRTUAL_CLOCK_START_MS`)
/// so `0` keeps its unset sentinel meaning in timers without shifting scripted runs or goldens.
pub const VIRTUAL_CLOCK_START_MS: u64 = 1_000_000;
pub const VIRTUAL_CLOCK_START_NS: u64 = VIRTUAL_CLOCK_START_MS * std.time.ns_per_ms; // 1_000_000_000_000 ns

pub const VirtualClock = struct {
    now_ns_val: u64 = VIRTUAL_CLOCK_START_NS,

    pub fn now_ns(self: *const VirtualClock) u64 {
        return self.now_ns_val;
    }

    pub fn now_ms(self: *const VirtualClock) u64 {
        return self.now_ns_val / std.time.ns_per_ms;
    }

    pub fn advance_ns(self: *VirtualClock, delta_ns: u64) void {
        self.now_ns_val +|= delta_ns;
    }

    pub fn advance_ms(self: *VirtualClock, delta_ms: u64) void {
        self.advance_ns(delta_ms *| std.time.ns_per_ms);
    }

    pub fn set_ns(self: *VirtualClock, target_ns: u64) void {
        std.debug.assert(target_ns >= self.now_ns_val);
        self.now_ns_val = target_ns;
    }
};
```

`TestScheduler` lives in **L3 `ui/ymui/titan/testing/clock.zig`**. It is pull-based and completely free of stored callbacks or stored pointers (D4): `TestHarness` (or any standalone test) pulls due `ScheduledItem` values and resolves `(item.kind, item.payload)` with an exhaustive `switch (item.kind)` using `item.due_ns` as the exact firing timestamp:

```zig
// In L3: ui/ymui/titan/testing/clock.zig
const std = @import("std");
const ymui = @import("ymui");

pub const VirtualClock = ymui.sim.VirtualClock;
pub const VIRTUAL_CLOCK_START_MS = ymui.sim.VIRTUAL_CLOCK_START_MS;
pub const VIRTUAL_CLOCK_START_NS = ymui.sim.VIRTUAL_CLOCK_START_NS;

pub const TaskPriority = enum(u8) { high, normal, low };

pub const TaskKind = enum(u8) {
    timer,
    frame_wake,
    debounce,
    stream_chunk,
    background_io,
};

/// Typed index into the harness's kind-specific payload table (D2/D4: never a raw pointer or callback).
pub const PayloadIdx = enum(u32) {
    none = std.math.maxInt(u32),
    _,
};

pub const ScheduledItem = struct {
    id: u64,
    seq: u64,
    due_ns: u64,
    priority: TaskPriority = .normal,
    kind: TaskKind = .timer,
    payload: PayloadIdx = .none,
    /// Static literal label for diagnostics.
    tag: []const u8 = "",
    src: std.lang.SourceLocation,
};

pub const SchedulerConfig = struct {
    seed: u64 = 0x5449_5441_4E01,
    randomize_order: bool = false,
    max_idle_steps: u32 = 1024,
    /// Hard queue bound pre-reserved in `init` (C2 bounded queue, M3 zero steady-state allocs).
    max_pending: u32 = 4096,
};

pub const TestScheduler = struct {
    gpa: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    config: SchedulerConfig,
    next_id: u64 = 1,
    next_seq: u64 = 1,
    pending: std.ArrayList(ScheduledItem) = .empty,
    executed_count: u64 = 0,
    /// Set to the next ready item's `src` before returning `error.DidNotSettle` (pinpoints infinite loops).
    last_src: ?std.lang.SourceLocation = null,

    pub const ScheduleError = error{QueueFull};
    pub const IdleError = error{DidNotSettle};

    pub fn init(gpa: std.mem.Allocator, config: SchedulerConfig) std.mem.Allocator.Error!TestScheduler {
        var pending: std.ArrayList(ScheduledItem) = .empty;
        try pending.ensureTotalCapacity(gpa, config.max_pending);
        return .{
            .gpa = gpa,
            .prng = .init(config.seed),
            .config = config,
            .pending = pending,
        };
    }

    pub fn deinit(self: *TestScheduler) void {
        self.pending.deinit(self.gpa);
        self.* = undefined;
    }

    /// Schedules work at `clock.now_ns() + delay_ns` with zero heap allocation (pre-reserved to `max_pending`).
    pub fn schedule(
        self: *TestScheduler,
        clock: *const VirtualClock,
        delay_ns: u64,
        priority: TaskPriority,
        kind: TaskKind,
        payload: PayloadIdx,
        tag: []const u8,
        src: std.lang.SourceLocation,
    ) ScheduleError!u64 {
        if (self.pending.items.len >= self.config.max_pending) return error.QueueFull;
        const id = self.next_id;
        self.next_id += 1;
        const seq = self.next_seq;
        self.next_seq += 1;
        self.pending.appendAssumeCapacity(.{
            .id = id,
            .seq = seq,
            .due_ns = clock.now_ns() +| delay_ns,
            .priority = priority,
            .kind = kind,
            .payload = payload,
            .tag = tag,
            .src = src,
        });
        return id;
    }

    /// Schedules or replaces the single pending `.frame_wake` item harvested from `Context.end_observed`.
    pub fn schedule_frame_wake(
        self: *TestScheduler,
        clock: *const VirtualClock,
        due_ns: u64,
        src: std.lang.SourceLocation,
    ) ScheduleError!u64 {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            if (self.pending.items[i].kind == .frame_wake) {
                _ = self.pending.swapRemove(i);
            } else {
                i += 1;
            }
        }
        const now = clock.now_ns();
        const delay = if (due_ns > now) due_ns - now else 0;
        return self.schedule(clock, delay, .high, .frame_wake, .none, "frame_wake", src);
    }

    pub fn cancel(self: *TestScheduler, id: u64) bool {
        for (self.pending.items, 0..) |item, i| {
            if (item.id == id) {
                _ = self.pending.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Pulls the next ready item (`due_ns <= clock.now_ns()`) for an idle-drain loop.
    /// Checks `steps.* >= max_idle_steps` BEFORE popping so an unexecuted item is never dropped.
    pub fn next_idle_item(
        self: *TestScheduler,
        clock: *const VirtualClock,
        steps: *u32,
    ) IdleError!?ScheduledItem {
        const idx = self.peek_ready_index(clock.now_ns()) orelse return null;
        if (steps.* >= self.config.max_idle_steps) {
            self.last_src = self.pending.items[idx].src;
            return error.DidNotSettle;
        }
        const item = self.pending.swapRemove(idx);
        self.last_src = item.src;
        self.executed_count += 1;
        steps.* += 1;
        return item;
    }

    /// Advances `clock` chronologically up to `target_ns`, yielding each ready item in `(due_ns, priority, seq)`
    /// order so the caller handles it at `item.due_ns`. Sets `clock` to `target_ns` once drained and returns null.
    pub fn next_until(
        self: *TestScheduler,
        clock: *VirtualClock,
        target_ns: u64,
        steps: *u32,
    ) IdleError!?ScheduledItem {
        if (try self.next_idle_item(clock, steps)) |item| return item;
        if (self.earliest_due_ns()) |next_due| {
            if (next_due <= target_ns) {
                if (next_due > clock.now_ns()) clock.set_ns(next_due);
                return try self.next_idle_item(clock, steps);
            }
        }
        if (target_ns > clock.now_ns()) clock.set_ns(target_ns);
        return null;
    }

    /// Jumps `clock` to the earliest pending timer's `due_ns` (if ahead of `now_ns`) and returns
    /// the elapsed ns, or `null` if no pending timers exist. Follow with `next_idle_item` to drain.
    pub fn jump_to_next_timer(self: *const TestScheduler, clock: *VirtualClock) ?u64 {
        const next_due = self.earliest_due_ns() orelse return null;
        const start = clock.now_ns();
        if (next_due > start) clock.set_ns(next_due);
        return clock.now_ns() - start;
    }

    pub fn earliest_due_ns(self: *const TestScheduler) ?u64 {
        if (self.pending.items.len == 0) return null;
        var min_due: u64 = self.pending.items[0].due_ns;
        for (self.pending.items[1..]) |item| min_due = @min(min_due, item.due_ns);
        return min_due;
    }

    /// Selects the next ready item strictly ordered by `(due_ns, priority, seq)` — immune to `swapRemove`
    /// scrambling. When `randomize_order == true`, breaks ties among equal `(due_ns, priority)` with `prng`.
    fn peek_ready_index(self: *TestScheduler, now_ns: u64) ?usize {
        var min_due: u64 = std.math.maxInt(u64);
        var best_prio: u8 = std.math.maxInt(u8);
        var tied_count: usize = 0;
        var best_seq: u64 = std.math.maxInt(u64);
        var best_idx: ?usize = null;

        for (self.pending.items, 0..) |item, i| {
            if (item.due_ns > now_ns) continue;
            const prio = @backingInt(item.priority);
            if (item.due_ns < min_due or (item.due_ns == min_due and prio < best_prio)) {
                min_due = item.due_ns;
                best_prio = prio;
                tied_count = 1;
                best_seq = item.seq;
                best_idx = i;
            } else if (item.due_ns == min_due and prio == best_prio) {
                tied_count += 1;
                if (item.seq < best_seq) {
                    best_seq = item.seq;
                    best_idx = i;
                }
            }
        }
        if (tied_count == 0) return null;
        if (!self.config.randomize_order or tied_count == 1) return best_idx;

        const pick = self.prng.random().uintLessThan(usize, tied_count);
        var seen: usize = 0;
        for (self.pending.items, 0..) |item, i| {
            if (item.due_ns != min_due or @backingInt(item.priority) != best_prio) continue;
            if (seen == pick) return i;
            seen += 1;
        }
        unreachable;
    }
};
```

Harness dispatch loop (runs inside `TestHarness.advance`, `advance_to_next_timer`, and `run_until_idle`, passing `item.due_ns` — never a later `clock.now_ns()` — into each handler):

```zig
var steps: u32 = 0;
const target_ns = self.clock.now_ns() +| (delta_ms *| std.time.ns_per_ms);
while (try self.scheduler.next_until(&self.clock, target_ns, &steps)) |item| {
    switch (item.kind) {
        .frame_wake => self.frame_wake_due_ns = item.due_ns,
        .timer => self.fire_timer(item.payload, item.due_ns),
        .debounce => self.fire_debounce(item.payload, item.due_ns),
        .stream_chunk => self.deliver_stream_chunk(item.payload, item.due_ns),
        .background_io => self.complete_background_io(item.payload, item.due_ns),
    }
}
```

### 4.3 Concrete Microsecond Test Patterns

| Scenario | How VirtualClock + TestScheduler Tests It | Wall Time |
|---|---|---|
| **Tooltip hover delay (400 ms)** | `hover(btn)` -> `frame()` -> assert tooltip absent -> `advance(399)` -> `frame()` -> still absent -> `advance(1)` -> `frame()` -> tooltip visible | ~40 µs |
| **Search debounce (250 ms)** | Type `"a"`, `advance(100)`, type `"b"`, `advance(100)` -> assert 0 queries fired -> `advance(250)` -> assert exactly 1 query for `"ab"` | ~60 µs |
| **Caret blink (530 ms)** | Focus `TextField` -> `frame()` (caret visible) -> `advance_to_next_timer()` (530 ms) -> `frame()` (caret hidden) -> `advance_to_next_timer()` -> visible | ~30 µs |
| **Token streaming + race check** | Schedule 200 `.stream_chunk` items interleaved with user scroll events across 8 seeds (`randomize_order = true`); assert bottom-follow anchor never corrupts | ~2 ms |
| **Spring / easing transition** | Trigger collapse/open -> sample via `TimelineSampler` (§5) across `[0, 300 ms]` -> verify exact settle & 0 idle frames | ~100 µs |

---

## 5. Animation & Idle-Frame Checks (§5.3 #4)

### 5.1 Timeline Property Sampler & Motion Witnesses

Animation testing verifies **curves, physical bounds, accessibility compliance, and power hygiene** without wall-clock sleeps or flaky frame drops (informed by `rune/src/motion_gate/check/witness.rs:11-325` and `ui/ymui/animation.zig:15-175`).

`TimelineSampler` steps `TestHarness` at a fixed virtual cadence (default `step_ms = 16`, or `8` for 120 Hz spring verification) and records a bounded `MotionTrace` of `(time_ms, value, snapped_px, refresh_requested, next_wake_ms)` samples for any user-supplied scalar extractor (e.g., node `rect.height`, `rect.x`, opacity, scroll offset, or direct `animation_value`).

```zig
const std = @import("std");

pub const CurveKind = enum(u8) {
    /// Non-spring easing (.linear, .out_cubic, .in_out_cubic): strictly monotonic, zero overshoot.
    monotonic_easing,
    /// Damped spring: bounded overshoot permitted, envelope must decay and settle within max_ms.
    spring,
};

pub const MotionSample = struct {
    t_ms: u64,
    value: f32,
    refresh_requested: bool,
    next_wake_ms: ?u64,
};

pub const MotionTrace = struct {
    samples: []const MotionSample,
    start_value: f32,
    target_value: f32,
    settled_at_ms: ?u64,
    culprit_src: ?std.lang.SourceLocation,

    /// Interpolates or returns the exact sampled value at `t_ms` (relative to trace start).
    pub fn sample(self: *const MotionTrace, t_ms: u64) ?f32 {
        for (self.samples) |s| {
            if (s.t_ms == t_ms) return s.value;
        }
        // Piecewise linear lookup between bracketing samples when `t_ms` falls between ticks.
        if (self.samples.len == 0) return null;
        for (self.samples[0 .. self.samples.len - 1], self.samples[1..]) |a, b| {
            if (t_ms > a.t_ms and t_ms < b.t_ms) {
                const frac: f32 = @as(f32, @floatFromInt(t_ms - a.t_ms)) /
                    @as(f32, @floatFromInt(b.t_ms - a.t_ms));
                return a.value + (b.value - a.value) * frac;
            }
        }
        return null;
    }
};

pub const MotionContract = struct {
    kind: CurveKind = .monotonic_easing,
    from: f32,
    to: f32,
    expected_duration_ms: u32,
    duration_tolerance_ms: u32 = 16,
    value_tolerance: f32 = 1e-3,
    /// Allowed overshoot fraction of `|to - from|` when `kind == .spring` (must be 0 for `.monotonic_easing`).
    max_overshoot_ratio: f32 = 0.0,
    /// Virtual window probed after settlement to prove zero idle wakeups.
    idle_probe_ms: u64 = 5_000,
    /// Require device-pixel snapped geometry stability after settle (zero 1px jitter).
    check_snap_stability: bool = true,
};

pub const MotionError = error{
    EndStateMismatch,
    DurationOutOfRange,
    OvershootDetected,
    NonMonotonicEasing,
    ReduceMotionDidNotSnap,
    IdleWakeupLeak,
    SnapJitterDetected,
};

pub const IdleReport = struct {
    probe_window_ms: u64,
    frames_scheduled: u32,
    refresh_requests: u32,
    wakeups: u32,
    first_culprit: ?std.lang.SourceLocation,
};
```

### 5.2 Five Mandatory Motion Witnesses

Every animated Titan component (collapsible, drawer, toast, popover fade, hover fade, spinner, shimmer, kinetic scroll) is verified against five composable checks in `titan/testing/motion.zig`:

1. **End-state witness (`expect_end_state`):** Final sampled value equals `contract.to` within `value_tolerance` (and `0.0 px` on snapped `NodeView.rect`), and `settled_at_ms != null`.
2. **Duration witness (`expect_duration`):** Animation is still in-flight at `expected_duration_ms - duration_tolerance_ms` (not prematurely snapped) and settled by `expected_duration_ms + duration_tolerance_ms`.
3. **Non-overshoot & monotonicity witness (`expect_curve_bounds`):**
   - When `kind == .monotonic_easing`: every sample satisfies `min(from, to) - eps <= v(t) <= max(from, to) + eps` AND `(v(t_{i+1}) - v(t_i)) * sign(to - from) >= -eps`. Fails immediately with `error.OvershootDetected` or `error.NonMonotonicEasing`, printing the exact timestamp `t_ms` and offending sample triple.
   - When `kind == .spring`: overshoot is bounded by `|to - from| * max_overshoot_ratio`, and oscillation peak amplitudes strictly decay until settlement.
4. **Reduce-motion witness (`expect_reduce_motion`):** Re-runs the same interaction with `HarnessOptions.reduce_motion = true` (`ui/ymui/animation.zig:28,109,131,157`). Asserts the component reaches `contract.to` on the **first frame** (`frames_to_settle == 1`), schedules `0` follow-up refreshes (`refresh_requested == false`), and registers `0` pending animation wakeups (`next_wake_ms == null`). Decorative loops (`spin_angle`, `shimmer`) must report static appearance and arm no deadline.
5. **Zero-idle-frame witness (`expect_idle_quiet`):** Once settled, probes the app for `idle_probe_ms` (default 5,000 ms) by stepping `TestScheduler` across the window. Asserts `wakeups == 0`, `refresh_requests == 0`, and `frames_scheduled == 0`. On failure (`error.IdleWakeupLeak`), prints the exact `SourceLocation` captured by `ctx.refresh(src)` or `ctx.wake_at(due, src)` (`ui/ymui/context.zig:1425-1460`), immediately pinpointing the leaking widget. Also supports an unfocused/occluded variant (`occlusion_change{ .occluded = true }`) asserting that even active decorative animations schedule zero frames while occluded.

---

## 6. Unified Input Simulation API (§5.3 #5)

### 6.1 Single Contract Across Unit Tests, Headless Scripts, and Live Driver

Today, input generation is split between `ui/ymui/testing.zig:29-107` (`Script`: limited to `click`, `type_char`, `press_key`, `write_text`, `paste`, `click_tag`, `move_to`) and `ui/gui/headless_run.zig` (which constructs `ymui.EventList` entries directly for drag, wheel, resize, density, window hide/show, and drop). Neither supports full IME composition sequences, theme changes, scale-factor changes, or occlusion events through a shared typed API.

L1 `ui/ymui/sim.zig` defines **one closed `InputDriver` API** (re-exported by L3 `ui/ymui/titan/testing/input.zig`) that produces `ymui.event.EventList` events plus typed `EnvEvent` mutations. Because it lives in L1 alongside `ui/ymui/event.zig`, all three consumers lower into it without violating layer boundaries:

1. **Unit & component tests (`TestHarness`):** Direct Zig method calls via `titan.testing.input` (`h.input.press_chord("cmd+k")`, `h.input.ime_preedit("nihon", 5)`, `h.input.scroll_at(pt, 0, -3.5, .pixels)`).
2. **`ui/gui/headless_run.zig`:** Imports L1 `ymui.sim.InputDriver` directly (zero L3 import) and translates every parsed `headless.CommandKind` (`ui/gui/headless.zig:382-459`) into `InputDriver` calls, eliminating duplicated event-packing logic and keeping scripted runs 100% consistent with unit tests.
3. **WP9b live-window driver (`ui/gui/live_driver.zig`):** Decodes JSON-RPC socket commands into the exact same L1 `ymui.sim.InputOp` union and injects them into the live window's `InputDriver` / `EventList` / `DisplayState`.

### 6.2 Closed Types and API (L1 `ui/ymui/sim.zig`, re-exported by `ui/ymui/titan/testing/input.zig`)

Keeping exact parity with the real SDL backend (`ui/gui/input.zig:363`, `headless_run.zig:3897`: `ymui` has no key-release event, and consumers such as `ui/app/pages/chat/ask/ask_card.zig:644`, `ui/app/layouts/overlays/card.zig:226`, and `ui/ymui/event.zig:289` treat any non-repeat `Key` event as a press), `KeyTransition.release` stays **driver-local**: it clears held modifier bits in `InputDriver.active_mods` (and push-to-talk harness state) without injecting a duplicate `ymui.event.Key` press into `EventList`.

```zig
// In L1: ui/ymui/sim.zig (imports only `std` and L1 `ymui.{event, metrics}`)
const std = @import("std");
const event = @import("event.zig");
const metrics = @import("metrics.zig");

pub const ScrollUnit = enum(u8) { lines, pixels };

pub const KeyTransition = enum(u8) { press, repeat, release };

/// L1-native theme mode & contrast enums (mapped 1:1 with `titan.tokens.{ThemeMode, Contrast}`).
pub const ThemeMode = enum(u8) { dark, light };
pub const Contrast = enum(u8) { normal, high };

pub const EnvEvent = union(enum) {
    resize: struct { width: f32, height: f32 },
    scale_factor: struct { density: f32 },
    theme: struct {
        theme_id: []const u8,
        mode: ThemeMode,
        contrast: Contrast = .normal,
    },
    focus: struct { focused: bool },
    occlusion: struct { occluded: bool },
    reduce_motion: struct { enabled: bool },
};

/// Frame-stored environment event using `Span` into `InputDriver.env_strings` (never dangles on realloc).
pub const QueuedEnvEvent = union(enum) {
    resize: struct { width: f32, height: f32 },
    scale_factor: struct { density: f32 },
    theme: struct {
        theme_id: event.Span,
        mode: ThemeMode,
        contrast: Contrast,
    },
    focus: struct { focused: bool },
    occlusion: struct { occluded: bool },
    reduce_motion: struct { enabled: bool },
};

pub const DragOptions = struct {
    button: event.MouseButton = .left,
    mods: event.Modifiers = .none,
    steps: u16 = 8,
    step_ms: u32 = 16,
};

pub const InputOp = union(enum) {
    /// Sets persistent held modifiers merged into all subsequent key, pointer, wheel, and pinch ops.
    set_held_mods: event.Modifiers,
    key: struct {
        code: event.KeyCode,
        codepoint: u21 = 0,
        mods: event.Modifiers = .none,
        transition: KeyTransition = .press,
        text: []const u8 = "",
    },
    text: []const u8,
    paste: struct { text: []const u8, truncated: bool = false },
    ime_preedit: struct { text: []const u8, cursor_bytes: u32 },
    ime_commit: []const u8,
    ime_cancel,
    pointer_move: struct { pos: metrics.Point, mods: event.Modifiers = .none, button: ?event.MouseButton = null },
    pointer_press: struct { pos: metrics.Point, button: event.MouseButton = .left, mods: event.Modifiers = .none, clicks: u8 = 1 },
    pointer_release: struct { pos: metrics.Point, button: event.MouseButton = .left, mods: event.Modifiers = .none, clicks: u8 = 1 },
    /// Wheel scroll in `ymui` sign convention (`dy > 0` scrolls down, `dx > 0` scrolls right).
    scroll: struct { pos: metrics.Point, dx: f32, dy: f32, unit: ScrollUnit = .lines, mods: event.Modifiers = .none },
    pinch: struct { pos: metrics.Point, scale: f32, mods: event.Modifiers = .none },
    drop_file: struct { path: []const u8, pos: metrics.Point, source: event.Drop.Source = .pointer },
    env: EnvEvent,
};

fn join_mods(a: event.Modifiers, b: event.Modifiers) event.Modifiers {
    return @bitCast(@as(u8, @bitCast(a)) | @as(u8, @bitCast(b)));
}

pub const InputDriver = struct {
    gpa: std.mem.Allocator,
    events: event.EventList = .empty,
    env_queue: std.ArrayList(QueuedEnvEvent) = .empty,
    env_strings: std.ArrayList(u8) = .empty,
    pointer_pos: metrics.Point = .{ .x = 0, .y = 0 },
    pressed_button: ?event.MouseButton = null,
    /// Persistent held modifiers (`hold` in headless scripts), merged into every key/pointer/wheel/pinch op.
    active_mods: event.Modifiers = .none,
    /// Pixels per logical scroll line when converting `.pixels` deltas for line-based handlers.
    line_height_px: f32 = 20.0,

    pub const Error = event.Error || error{ InvalidUtf8, UnknownKey };

    pub fn init(gpa: std.mem.Allocator) InputDriver {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *InputDriver) void {
        self.events.deinit(self.gpa);
        self.env_queue.deinit(self.gpa);
        self.env_strings.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn clear_frame(self: *InputDriver) void {
        self.events.clear();
        self.env_queue.clearRetainingCapacity();
        self.env_strings.clearRetainingCapacity();
    }

    pub fn set_held_mods(self: *InputDriver, mods: event.Modifiers) void {
        self.active_mods = mods;
    }

    pub fn env_text(self: *const InputDriver, span: event.Span) []const u8 {
        if (span.len == 0) return "";
        return self.env_strings.items[span.start..][0..span.len];
    }

    pub fn emit(self: *InputDriver, op: InputOp) Error!void {
        switch (op) {
            .set_held_mods => |mods| self.active_mods = mods,
            .key => |k| {
                // Keep key-up driver-local (matching `ui/gui/input.zig:363` and `headless_run.zig:3897`):
                // release clears held modifier state without emitting a Key event that existing press consumers would re-trigger.
                if (k.transition == .release) {
                    self.active_mods = clear_mods(self.active_mods, k.mods);
                    return;
                }
                const action: event.KeyAction = switch (k.transition) {
                    .press => .press,
                    .repeat => .repeat,
                    .release => unreachable,
                };
                const span = if (k.text.len > 0)
                    try self.events.append_text(self.gpa, k.text)
                else
                    event.Span.empty;
                try self.events.append(self.gpa, .{ .key = .{
                    .code = k.code,
                    .codepoint = k.codepoint,
                    .mods = join_mods(k.mods, self.active_mods),
                    .action = action,
                    .text = span,
                } });
            },
            .text => |utf8| try self.type_utf8(utf8),
            .paste => |p| {
                const span = try self.events.append_text(self.gpa, p.text);
                try self.events.append(self.gpa, .{ .paste = .{ .text = span, .truncated = p.truncated } });
            },
            .ime_preedit => |c| {
                std.debug.assert(c.cursor_bytes <= c.text.len);
                const span = try self.events.append_text(self.gpa, c.text);
                try self.events.append(self.gpa, .{ .compose = .{ .text = span, .cursor = c.cursor_bytes } });
            },
            .ime_commit => |committed| {
                // End active composition (empty Compose) followed by committed UTF-8 key event (`ui/ymui/event.zig:130-137`).
                try self.events.append(self.gpa, .{ .compose = .{ .text = .empty, .cursor = 0 } });
                if (committed.len > 0) {
                    const span = try self.events.append_text(self.gpa, committed);
                    try self.events.append(self.gpa, .{ .key = .{
                        .code = .codepoint,
                        .codepoint = 0,
                        .mods = self.active_mods,
                        .action = .press,
                        .text = span,
                    } });
                }
            },
            .ime_cancel => {
                try self.events.append(self.gpa, .{ .compose = .{ .text = .empty, .cursor = 0 } });
            },
            .pointer_move => |m| {
                self.pointer_pos = m.pos;
                try self.events.append_motion(self.gpa, .{
                    .position = m.pos,
                    .mods = join_mods(m.mods, self.active_mods),
                    .button = m.button orelse self.pressed_button,
                });
            },
            .pointer_press => |p| {
                self.pointer_pos = p.pos;
                self.pressed_button = p.button;
                try self.events.append(self.gpa, .{ .mouse = .{
                    .button = p.button,
                    .action = .press,
                    .position = p.pos,
                    .mods = join_mods(p.mods, self.active_mods),
                    .clicks = p.clicks,
                } });
            },
            .pointer_release => |r| {
                self.pointer_pos = r.pos;
                if (self.pressed_button == r.button) self.pressed_button = null;
                try self.events.append(self.gpa, .{ .mouse = .{
                    .button = r.button,
                    .action = .release,
                    .position = r.pos,
                    .mods = join_mods(r.mods, self.active_mods),
                    .clicks = r.clicks,
                } });
            },
            .scroll => |s| {
                const mods = join_mods(s.mods, self.active_mods);
                // Always emit motion at the scroll target before wheel so hover/scroll hit-testing
                // matches `ui/gui/headless_run.zig:3883`.
                self.pointer_pos = s.pos;
                try self.events.append_motion(self.gpa, .{
                    .position = s.pos,
                    .mods = mods,
                    .button = self.pressed_button,
                });
                const factor: f32 = switch (s.unit) {
                    .lines => 1.0,
                    .pixels => 1.0 / self.line_height_px,
                };
                try self.events.append_wheel(self.gpa, .{
                    .position = s.pos,
                    .mods = mods,
                    .delta = .{ .x = s.dx * factor, .y = s.dy * factor },
                });
            },
            .pinch => |p| try self.events.append(self.gpa, .{ .pinch = .{
                .position = p.pos,
                .mods = join_mods(p.mods, self.active_mods),
                .scale = p.scale,
            } }),
            .drop_file => |d| {
                const span = try self.events.append_text(self.gpa, d.path);
                try self.events.append(self.gpa, .{ .drop = .{
                    .path = span,
                    .position = d.pos,
                    .source = d.source,
                } });
            },
            .env => |ev| {
                const queued: QueuedEnvEvent = switch (ev) {
                    .resize => |sz| blk: {
                        try self.events.append(self.gpa, .{ .resize = .{ .width = sz.width, .height = sz.height } });
                        break :blk .{ .resize = sz };
                    },
                    .focus => |f| blk: {
                        try self.events.append(self.gpa, if (f.focused) .focus_gained else .focus_lost);
                        break :blk .{ .focus = f };
                    },
                    .theme => |t| blk: {
                        const start: u32 = @intCast(self.env_strings.items.len);
                        try self.env_strings.appendSlice(self.gpa, t.theme_id);
                        break :blk .{ .theme = .{
                            .theme_id = .{ .start = start, .len = @intCast(t.theme_id.len) },
                            .mode = t.mode,
                            .contrast = t.contrast,
                        } };
                    },
                    .scale_factor => |s| .{ .scale_factor = s },
                    .occlusion => |o| .{ .occlusion = o },
                    .reduce_motion => |r| .{ .reduce_motion = r },
                };
                try self.env_queue.append(self.gpa, queued);
            },
        }
    }

    pub fn click(self: *InputDriver, pos: metrics.Point) Error!void {
        try self.emit(.{ .pointer_move = .{ .pos = pos } });
        try self.emit(.{ .pointer_press = .{ .pos = pos, .button = .left, .clicks = 1 } });
        try self.emit(.{ .pointer_release = .{ .pos = pos, .button = .left, .clicks = 1 } });
    }

    pub fn type_utf8(self: *InputDriver, utf8: []const u8) Error!void {
        const view = std.unicode.Utf8View.init(utf8) catch return error.InvalidUtf8;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            try self.emit(.{ .key = .{ .code = .codepoint, .codepoint = cp, .text = buf[0..len] } });
        }
    }

    /// Parses portable key chords ("cmd+shift+p", "enter", "escape", "tab") using shared grammar.
    pub fn press_chord(self: *InputDriver, chord: []const u8) Error!void {
        _ = .{ self, chord };
        unreachable;
    }
};
```

### 6.3 Lossless Mapping of `ui/gui/headless.zig` Commands to `InputDriver`

Every existing script command in `ui/gui/headless_run.zig:3475-3573,3879-3919` lowers losslessly into `ymui.sim.InputDriver` with identical event order, modifier merging, and coordinate sign conventions:

| `headless.zig` Command (`:382-459`) | Lowered `InputDriver` Call(s) & Exact Semantics |
|---|---|
| `move`, `click`, `rclick`, `dclick`, `down`, `up` | Always `pointer_move{ .pos, .mods }` first, then `pointer_press` / `pointer_release` (`clicks = 1\|2`, `button = .left\|.right`); per-command `mods` are merged with `active_mods` (`headless_run.zig:3482-3516`) |
| `drag` | `pointer_move(start)` -> `pointer_press(start, .left)` -> settle -> `DRAG_STEPS` × (`pointer_move` with `button = .left` + settle) -> `pointer_release(end, .left)` (all merging `active_mods`, `headless_run.zig:3520-3555`) |
| `wheel TARGET DY [DX]` | `scroll{ .pos = point_of(at), .dx = item.dx, .dy = -item.dy, .unit = .lines, .mods = .none }` — preserves both the script `dy` sign flip (`headless_run.zig:3884-3886`: script `dy > 0` scrolls up, `ymui` `dy > 0` scrolls down) and the preceding `.motion` at `pos` with `active_mods` emitted by `emit(.scroll)` (`headless_run.zig:3883`) |
| `hold <mods>` | `set_held_mods(modifiers_of(mods))` — sets `InputDriver.active_mods` (replacing `runner.held` at `headless_run.zig:626,3900`), merged into all subsequent key, pointer, wheel, and pinch ops |
| `key <chords...>` | Per chord: `key{ .code, .codepoint, .mods, .transition = .press, .text }` (merged with `active_mods`, `headless_run.zig:3557-3573`) |
| `key-up <chords...>` | Per chord: `key{ .code, .codepoint, .mods, .transition = .release, .text = "" }` — emits `ymui.event.KeyAction.release` (merged with `active_mods`), ending held keys and push-to-talk shortcuts such as `ui/gui/testdata/headless/mic.txt:41-47` |
| `type`, `paste` | `type_utf8(text)`, `paste{ .text, .truncated }` |
| `size`, `density`, `scale`, `window hide\|show` | `env(.resize)`, `env(.scale_factor)`, `env(.occlusion)` / `env(.focus)` |
| `drop` | `drop_file` |
| *(new script verbs enabled by WP4b)* `ime-preedit`, `ime-commit`, `ime-cancel`, `theme`, `reduce-motion` | `ime_preedit`, `ime_commit`, `ime_cancel`, `env(.theme)`, `env(.reduce_motion)` |

## 7. Oracles (§5.3 #7)

Three independent differential oracles prevent silent regressions across caching, layout, and incremental rendering.

### 7.1 Cache Equivalence Oracle (`titan/testing/oracle.zig` + `ui/tests/gui_cache_oracle_test.zig`)

Complements the L0 pixel oracle (`ui/gui/cache_oracle.zig:1-305`, strictly L0 + L1) and implements `docs/design/levi.md` §5.5 (`:961-974`), incorporating Rune's opt-in per-hit verification model (`rune/src/memo/verify.rs:35-81`). Windowless L1–L4 cache verification runs inside L3 `zig build test_titan`; full-stack L0+L3+L5 pixel-plus-frame verification lives in the top-level entry point `ui/tests/gui_cache_oracle_test.zig` so `ui/gui/` never imports L3.
#### Dual-Pass Windowless Frame Oracle (`CacheOracle`)

Runs identical scripted multi-frame sequences (idle, hover sweep, keyboard Tab traversal, click, wheel scroll, resize, scale change, theme switch, streaming append, animation start/settle) through two isolated instances of `TestHarness(DS)`:

- **Cold Reference Pass:** `CacheLayerMask.none` — L1 Measure Cache bypassed, L2 Levi Node Cache forced dirty every frame, L3 `titan.cached` closures always executed, L4 virtualization evaluated against the full visible window.
- **Candidate Cached Pass:** Tested incrementally across `L1`, `L1+L2`, `L1+L2+L3`, and `L1+L2+L3+L4`.

On **every single frame**, `CacheOracle.assert_frame_equal` checks four complete artifacts with **0.0 tolerance** (bit-equal after layout snapping):

1. **Render command stream (`[]const ymui.command.Command`):** Identical length, command kind, `box` coordinates (`@as(u32, @bitCast(f))` after `-0.0` canonicalization), `z`, colors, clip scissors, text byte slices, and custom payload fields.
2. **Hit zones & routing:** Identical `HitTarget` list, `Occluder` list, `hover_rects_buf`, and `track_rects_buf` (element `Id`, clipped rect, z-order).
3. **Focus order:** Identical `[]focus.TabStop` sequence, active focused `Id`, `focus_visible` flag, and active modal trap group.
4. **Accessibility tree (`ui/ymui/a11y.zig`):** Identical node count, root indices, parent/child topology, `Role`, accessible `name` & `value` bytes, `a11y.State` bitpack, and bounding rects.

#### Inline Subtree-Cache Verification Probe (`CacheVerifyMode`)

Complementing the dual-pass oracle, L3 `titan.cached` accepts an explicit `CacheVerifyMode` on `Context` (default `.off`, zero-cost `void` in `.fast`/`.small` release builds — never a hidden `if (builtin.is_test)` branch):

```zig
pub const CacheVerifyMode = union(enum) {
    /// Default: zero extra work.
    off,
    /// Re-run the cached subtree body on every `every`-th hit into a scratch probe; log diffs.
    warn_every: u32,
    /// Same as `warn_every`, returning `error.StaleCacheReuse` on the first divergence.
    strict_every: u32,
};

pub const CacheLayerMask = bitpack struct(u8) {
    l1_measure: bool = false,
    l2_levi_node: bool = false,
    l3_titan_subtree: bool = false,
    l4_virtual_list: bool = false,
    l0_tile_damage: bool = false,
    _pad: u3 = 0,

    pub const none: CacheLayerMask = .{};
    pub const all_windowless: CacheLayerMask = .{
        .l1_measure = true,
        .l2_levi_node = true,
        .l3_titan_subtree = true,
        .l4_virtual_list = true,
    };
    pub const all: CacheLayerMask = .{
        .l1_measure = true,
        .l2_levi_node = true,
        .l3_titan_subtree = true,
        .l4_virtual_list = true,
        .l0_tile_damage = true,
    };
};

pub const DivergenceKind = enum(u8) {
    command_count,
    command_payload,
    hit_zone,
    focus_order,
    a11y_tree,
    state_touch_mismatch,
};

pub const CacheDivergence = struct {
    frame_index: u64,
    kind: DivergenceKind,
    index: u32,
    element_id: ymui.Id,
    id_path: []const u8,
    detail: []const u8,
};
```

On a cache hit under `.strict_every`, `titan.cached` replays the cached commands and **also** executes the closure against a scratch probe buffer (capturing commands, hit zones, focus stops, a11y nodes, and touched `StateStore` keys) and diffs them immediately — catching any forgotten cache-key input (e.g. a theme token, hover state, or clock tick read inside a cached subtree) at the exact call site.

### 7.2 Levi Conformance Table Oracle & Temporary WP5 Clay-vs-Levi Oracle

1. **Hand-Authored CSS Conformance Oracle (`ui/ymui/levi/conformance_test.zig`):**
   - Drives the full hand-authored CSS specification table defined in `docs/design/levi.md:1004-1034` through `LayoutHarness` (§2):
     - Flexbox (§9, §9.2, §9.3, §9.4, §9.6, §9.7, §4.5, §8.1), Box Alignment (§5.2), CSS Positioning (§3), CSS Display (§2), Block Margin Collapse (CSS 2.2 §8.3.1), Intrinsic Sizing & Aspect Ratio (Sizing §4), `rem` scaling across GUI (`16 px`, `24 px`) and TUI (`1 cell`), DPI cumulative edge snapping at `1.0×`, `1.25×`, `1.5×`, `2.0×`, and WP6 CSS Grid (§7.2, §8.5, §11).
   - Verifies both raw unrounded geometry (`tolerance_px = 0.01`) and snapped device-pixel geometry (`tolerance_px = 0.0`) plus the **zero-gap / zero-overlap sibling edge invariant** (`child[i].x + child[i].width + gap == child[i+1].x` in device pixels).
   - Independent oracle rule (`docs/testing.md:62-65`): all expected coordinates are hand-derived from the CSS equations, never computed by calling Levi helpers.

2. **Temporary WP5 Clay-vs-Levi Differential Oracle (`ui/ymui/levi/clay_oracle_test.zig`):**
   - Active **only during WP5** and deleted atomically with `clay.c` / `clay.zig` in WP5b (`docs/design/levi.md:988-1003,1051-1082`).
   - Lowers each of the 5 target scenes (**1000-turn timeline**, **Settings page**, **Component gallery**, **100k-row virtualized table**, **Nested grid form**) into both Clay and Levi using the compatibility mapping of `docs/design/levi.md:990`.
   - Asserts `|clay_box - levi_box| <= 0.5 px` unrounded and exact match post-snap, with an explicit allowlist of documented CSS Flexbox §9.7 vs. Clay water-filling divergences (`docs/design/levi.md:992-995`) verified against CSS §9.7 expected values.

### 7.3 Damage Region vs. Full Redraw Oracle (`ui/gui/cache_oracle.zig`)

Retains and generalizes the existing L0 pixel oracle (`ui/gui/cache_oracle.zig:69-305`) so it validates both SDL software tiled caching and the future WP2 SDL_GPU dirty-rect / damage-region renderer:

| Stage / Transition | Soundness Assertion | Tightness / Work Assertion |
|---|---|---|
| `.initial`, `.invalidate`, `.theme_change`, `.resize` | RGBA pixels match full redraw (`0` diff on software; `<= 1` UNORM channel step on Metal/GPU, `cache_oracle.zig:302-304`) | `dirty_tiles == total_tiles` (or full-surface damage rect) |
| `.edit`, `.hover`, `.caret_blink`, `.show_overlay`, `.move_overlay`, `.dismiss_overlay` | Identical RGBA output vs. full redraw AND non-identical to prior stage (proving reference is live, `cache_oracle.zig:207-210`) | `0 < dirty_tiles < total_tiles`; untouched panes (`sidebar_card`, `right_card`, `diff_view`) intersect `0` dirty tiles (`cache_oracle.zig:119-123`) |
| `.scroll` | Identical RGBA output vs. full redraw | Scroll-blit path engaged; only newly exposed strip rasterized |
| `.stable` (idle frame) | Identical RGBA output vs. prior settled frame | `dirty_tiles == 0`, `replay_fills == 0`, `replay_images == 0`, `composites == 0`, `output == .none` (`cache_oracle.zig:126-131`) |

---

## 8. WP9b Design Preview (§5.3 #6, #8, #9, #10)

WP9b builds on WP4b's core engine once WP8 (design-system machinery & stories) and WP9 (component migration) land (`titan-prompt.md:247`).

### 8.1 Visual Golden Catalog (`tools/render_scenes.zig` & `tools/compare_scenes.zig`, §5.3 #6)

Modeled on the split render-and-compare pipeline of `gpui_visual_tests/src/bin/{render_scenes,compare_scenes}.rs` (`:1-130`, `:1-109`, `compare.rs:110-128`), implemented in native Zig 0.18 using `std.Io`:

- **Single source of truth (`ui/ymui/titan/testing/story.zig`):** Every Titan and L4 component registers a comptime `Story` (`docs/design/titan-design-system.md:1360-1366`) enumerating its `variant × size × state` matrix (`normal`, `hovered`, `active`, `focus_visible`, `selected`, `open`, `disabled`, `loading`, `invalid`). Adding a component or enum variant automatically adds it to both the interactive gallery (`ymir-gui --gallery`) and the golden catalog.
- **`tools/render_scenes.zig` (`zig build render_scenes -- [--out DIR] [--scene NAME]... [--theme NAME]... [--scale 1x|2x]... [--mode light|dark]...`):**
  - Renders every selected story offscreen through the deterministic L0 renderer into `<out>/<os>/<scene>[.<frame>]@<scale>x-<theme>-<mode>.png`.
  - Emits `<out>/<os>/manifest.json` recording: `schema_version`, `os` (`macos`|`linux`|`windows`), `arch`, `renderer_backend`, `git_commit`, `font_fingerprint`, and for every image: `{ file, scene, frame, theme, mode, scale, width, height, sha256 }`.
- **`tools/compare_scenes.zig` (`zig build compare_scenes -- --baseline DIR --current DIR --out DIR [--tolerance-json FILE]`):**
  - Compares per-OS directories against committed per-OS baselines (`ui/gui/testdata/goldens/<os>/`), because native font rasterization and subpixel AA vary legitimately across macOS CoreText, Linux FreeType, and Windows DirectWrite.
  - **Existing Ymir infrastructure preserved (§5.1 "keep and extend"):**
    - Existing full-app and gallery goldens `ui/gui/testdata/{app,gallery}_1280x800_s{1,2}.png` stay intact and passing alongside the new per-OS scene catalog under `ui/gui/testdata/goldens/<os>/`.
    - `YMIR_HEADLESS_REAL=1` real-host runs continue to work unchanged: `ymui.sim.VirtualClock` supports `.virtual` (default deterministic test clock) and `.real` (live wall-clock passthrough preserving `headless_run.zig:4301` for `YMIR_HEADLESS_REAL=1` runs against a real `ymir-server`).
  - **Documented pixel tolerances (`Thresholds`):**
    - `same_platform_software_channel_max: u8 = 0` (exact bit-equality on deterministic software renderer).
    - `same_platform_gpu_channel_max: u8 = 2` (allows ±2/255 GPU/MSAA/UNORM rounding on Metal/Vulkan/D3D12).
    - `same_platform_max_diff_fraction: f64 = 0.0005` (at most 0.05% of pixels may exceed `channel_max` before failing; default `0.0` for software).
    - `cross_platform_channel_max: u8 = 32` and `cross_platform_margin: f64 = 0.001` (tracks cross-OS parity drift relative to baseline cross-OS delta without false-failing on native font hinting).
  - **Outputs in `--out`:**
    1. `report.json`: machine-readable summary (totals, per-image `status`, `max_channel_delta`, `differing_pixels`, `diff_fraction`, `diff_bbox`, `baseline_sha256`, `current_sha256`).
    2. `report.md`: concise human- and agent-readable Markdown summary listing only failures and warnings with exact scene/variant/state/bbox/channel-delta tables and paths to diff PNGs.
    3. `<scene>...-diff.png` + side-by-side strip (`baseline | current | 8× amplified diff`) emitted **only for failing entries**.
  - **Exit codes:**
    - `0` — all compared scenes passed within documented tolerances.
    - `1` — one or more visual regressions or missing/unexpected scenes detected.
    - `2` — comparison could not complete (unreadable directory/manifest, corrupt PNG, schema mismatch, or I/O error).
  - **Agent workflow rule (`titan-prompt.md:209`):** Coding agents inspect `report.md` (or `report.json`) to diagnose failures; agents never read raw PNG files into context.

### 8.2 Live-Window Driver (`ui/gui/live_driver.zig` & `tools/ui_inspect_mcp.zig`, §5.3 #8)

Combines Rune's cross-platform user-only socket/pipe transport and optional MCP stdio adapter (`rune-cli/src/inspect_mcp.rs:1-60`, `rune-cli/src/inspect/unix_socket.rs:1-40`) with `gpui-component`'s in-process non-activating driver (`kit/src/driver.rs:1-80`):

- **Triple-gate security invariant (all three required to activate):**
  1. **Compile-time debug gate:** Compiled in **only** when `builtin.mode == .debug` AND build option `-Dlive_driver=true`. In `.safe`, `.fast`, and `.small` builds, `live_driver` compiles to empty `void` stubs (0 bytes, zero socket code linked).
  2. **Explicit runtime opt-in:** Disabled by default even in debug builds unless `YMIR_UI_DRIVER=socket:<path>` (or `YMIR_UI_DRIVER=stdin`) is set at launch.
  3. **User-only transport ACLs:**
     - macOS/Linux: creates parent dir `0o700`, binds Unix domain socket with `0o600`, validates path against empty/NUL/trailing-slash and platform `SUN_PATH_MAX` (`103` bytes macOS/BSD, `107` bytes Linux), supporting long paths via safe short temp alias without mutating process-global CWD.
     - Windows: local named pipe `\\.\pipe\ymir-ui-<pid>` with explicit current-user-only security descriptor (max 256 UTF-16 code units).
- **Non-disruptive in-process driving (L0 + L1 boundary):**
  - `ui/gui/live_driver.zig` injects decoded L1 `ymui.sim.InputOp` commands directly into the window's `ymui.sim.InputDriver` / `EventList` without moving the OS cursor or stealing macOS foreground activation (opt-in `YMIR_UI_DRIVER_FOREGROUND=1` restores normal activation) and without importing L3 `titan.testing`. The app entry point (`ymir-gui` main) supplies the read-only layout/a11y query callback at startup.
  - Supports `live_driver.deny_input(window_id)` for sensitive dialogs (API keys, credentials, destructive confirmations): input commands fail with `error.InputDenied`, while read-only layout queries remain explicit.
- **Line-delimited JSON-RPC 2.0 protocol (bounded: 1 MiB request cap, 8 MiB reply cap):**
  - `query` (takes the same `Query` filter as §3.2 -> returns matching `NodeView` JSON with rect, a11y, and provenance),
  - `input` (takes any serialized L1 `ymui.sim.InputOp` from §6.2 — click by `id_path`/role/name, type, IME compose, drag, scroll, resize, theme switch),
  - `screenshot` (captures GPU/software surface to PNG path and returns `{ width, height, scale, path }`),
  - `record_start` / `record_stop` (captures PNG sequence or motion trace JSON for visual/motion post-mortem).
- **Optional MCP stdio adapter (`tools/ui_inspect_mcp.zig`, `zig build ui_inspect_mcp`):** Thin stateless Zig stdio bridge translating MCP `tools/call` JSON-RPC requests into the live driver socket so agents can inspect and drive a running debug `ymir-gui` session safely.

### 8.3 Performance Regression Tests in the Same Engine (§5.3 #9)

Modeled on GPUI's in-harness benchmarking (`gpui/src/app/bench_context.rs:1335-1370`) and aligned with Levi's acceptance targets (`docs/design/levi.md:1035-1050`):

- **`titan/testing/perf.zig` (`zig build test_titan_perf -Doptimize=ReleaseFast`):**
  - Runs the 5 canonical scenes from `docs/design/levi.md:996-1002` (1000-turn timeline idle/scroll/stream, Settings page, Component gallery, 100k-row virtualized table, Nested grid form) inside `TestHarness(YmirDS)` with `VirtualClock` driving simulated interaction sequences (no wall-clock waits) and `std.Io.Timestamp.now(io, .awake)` timing each frame phase.
  - Wraps the allocator in a lightweight `CountingAllocator` to verify `allocs_per_frame == 0` after warm-up.
  - Collects per-scene metrics:
    - `frame_p50_us`, `frame_p95_us` (total UI frame build + Levi solve + command emit),
    - `layout_p50_us`, `layout_p95_us` (Levi solve + snap),
    - `allocs_per_frame` (hard invariant: `== 0`),
    - `idle_wakeups_5s` (hard invariant: `== 0`),
    - `l1_measure_hit_pct`, `l2_layout_hit_pct`, `l3_subtree_hit_pct`.
  - **Regression gating:** Compares against committed per-OS baseline (`ui/ymui/titan/testing/perf_baseline_<os>.json`). Fails if:
    - `allocs_per_frame > 0` or `idle_wakeups_5s > 0` (hard failure, zero tolerance), OR
    - `current_p95_us > max(baseline_p95_us * 1.15, baseline_p95_us + 25.0)` (15% relative threshold with a 25 µs noise floor so sub-50 µs micro-scenes do not flake).
  - Supports `--update-baseline` to refresh the JSON snapshot intentionally when recording an accepted improvement.

### 8.4 Speed Target Budget & Verification Table (§5.3 #10)

Every suite fits `docs/testing.md`'s leaf-root, runtime `-Dfilter`, and parallel-shard rules, and prints a one-line timing summary (`suite=... cases=N elapsed_ms=T budget_ms=B status=PASS|OVER_BUDGET`) at completion.

| Suite | `titan-prompt.md` Target | `zig build` Step | Leaf Root / Dependencies | `-Dfilter` & Shards | Verification Mode |
|---|---|---|---|---|---|
| **Pure Levi layout & conformance** | **< 1 s** (thousands of cases/s) | `zig build test_levi` | `ui/ymui/levi/` only (zero L1/L3/SDL) | Runtime `-Dfilter`, 4 shards | Debug & ReleaseFast |
| **Single Titan component test** | **< 10 ms** | `zig build test_titan -Dfilter=<name>` | `ui/ymui/titan/` (L1+L2+L3, zero SDL) | ~1 s filter switch via `test_impact` | Debug (scratch arena) |
| **Full Titan component suite** | **< 10 s** | `zig build test_titan` | `ui/ymui/titan/` + `ui/app/components/` | 4 parallel shards via `test_shards` | Debug |
| **Windowless cache & motion oracles** | **< 10 s** (included in `test_titan`) | `zig build test_titan -Dfilter=oracle` | `titan.testing.{oracle,motion}` (zero SDL) | Runtime `-Dfilter`, sharded | Debug (`CacheVerifyMode.strict_every = 1`) |
| **L0 pixel cache & damage oracle** | **< 15 s** | `zig build test_gui_oracle -Dui=gui` | `ui/gui/cache_oracle.zig` (L0+L1) + `ui/tests/gui_cache_oracle_test.zig` (entry point) | Runtime `-Dfilter` | Debug (optional Metal opt-in) |
| **Visual golden catalog (WP9b)** | **< 60 s per OS** | `zig build render_scenes && zig build compare_scenes` | `tools/{render,compare}_scenes.zig` + L0 | `--scene` / `--theme` / `--scale` filters; multi-threaded scene workers | ReleaseFast / CI per-OS |
| **Perf regression suite (WP9b)** | **< 15 s** | `zig build test_titan_perf -Doptimize=ReleaseFast` | `ui/ymui/titan/testing/perf.zig` | `--scene` filter | ReleaseFast only (never assert timing in Debug) |

---

## 9. Acceptance Criteria Traceability (§5.3)

| §5.3 Requirement | Delivered In | Concrete Verification Examples (AC: 1 real Titan component + 1 L4 app component) |
|---|---|---|
| **1. Pure layout tests** | WP4b (`levi/test_harness.zig`, `conformance_test.zig`) | Pure L2 Levi layout trees for `titan.Button` (icon + label + trailing badge flex row) & `app.components.SideRow` (truncated title + unread badge + timestamp row), plus table-driven CSS conformance cases & `FixedFontMeasure` wrapping in `< 1 s` |
| **2. Windowless component harness & query tree** | WP4b (`harness.zig`, `diagnostics.zig`) | `titan.Button` (L3) & `app.components.SideRow` (L4): assert rect, clip, z, focus, a11y role/name, and `(recipe, part, token)` provenance |
| **3. Virtual clock & deterministic scheduler** | WP4b (`ymui/sim.zig`, `titan/testing/clock.zig`) | `titan.Tooltip` 400 ms hover delay & `app.components.Composer` 250 ms debounced autocomplete + seeded task interleaving |
| **4. Animation & idle-frame checks** | WP4b (`motion.zig`) | `titan.Collapsible` expand curve (monotonic, end-state, duration, reduce-motion snap, `wakeups == 0` over 5 s idle) & `app.components.SideRow` hover fade |
| **5. Unified input simulation API** | WP4b (`ymui/sim.zig`, `titan/testing/input.zig`, `headless_run.zig`) | `titan.TextField` (UTF-8, IME preedit/commit, paste, focus/scale/theme change) & `app.components.Composer` (IME compose, multiline paste, `hold` + chord shortcuts, wheel scroll); shared losslessly with `ui/gui/testdata/headless/` |
| **6. Visual goldens & report** | WP9b (`render_scenes.zig`, `compare_scenes.zig`) | Full `titan.Button` & `app.components.SideRow` `variant × size × state` catalog across light/dark themes, `report.md` + `report.json`, exit 0/1/2 |
| **7. Oracles (cache, conformance, damage)** | WP4b (`oracle.zig`, `cache_oracle.zig`, `gui_cache_oracle_test.zig`, `clay_oracle_test.zig`) | Dual-pass L1–L4 bit-equal frame oracle on `titan.Button` & `app.components.SideRow`, CSS conformance oracle, WP5 Clay oracle, L0 damage soundness/tightness |
| **8. Live-window driver** | WP9b (`live_driver.zig`, `ui_inspect_mcp.zig`) | Debug-only user-only socket/pipe driving real `ymir-gui` window without foreground steal: `titan.Select` (open/choose option in Settings) & `app.components.Composer` (focus, type, submit, screenshot); `deny_input` verified on API-key modal |
| **9. Performance regression tests** | WP9b (`perf.zig`) | `titan.Button` / `titan.List` gallery matrix scene & `app.components.TimelineTurn` + `app.components.SideRow` (1,000-row virtualized session + streaming turn) scenes measured in `ReleaseFast` vs per-OS baseline; `0` allocs/frame & `0` idle wakeups enforced |
| **10. Speed targets & `-Dfilter` / shards** | WP4b (core) & WP9b (full) | Runner prints wall time vs budget; `< 1 s` pure layout, `< 10 ms` single component, `< 10 s` full component suite, `< 60 s` goldens |
