# ymui Elements vs. gpui-ce and gpui-component: Source Study

Study date: 2026-12-03. Base: `8d5b9333` merged with `ymir/yw_1cc5b9bafc7cb6a7` (UY1).

Sources inspected from cloned repositories (described and cited by `file:line`; no upstream code
copied):

- `gpui-ce` (`https://github.com/gpui-ce/gpui-ce`, shallow clone at `b4c6e11`): `element.rs`,
  `arena.rs`, `window.rs`, `view.rs`, `taffy.rs`, `text_system/line_layout.rs`, `elements/div.rs`,
  `elements/uniform_list.rs`, `elements/list.rs`, `key_dispatch.rs`, `style.rs`, `app.rs`,
  `app/context.rs`, `app/entity_map.rs`, and `crates/gpui_refineable/src/refineable.rs`.
- `gpui-component` (`https://github.com/longbridge/gpui-component`, shallow clone at `5ad19bd`,
  layered into `crates/base`, `crates/component`, and `crates/kit`; same project as `gpui-kit`):
  `button/button.rs`, `input/input.rs`, `list/list.rs`, `popover.rs`, `virtual_list.rs`,
  `message_scroller.rs`, `base/src/virtual_list.rs`, and `base/src/popover.rs`. Note: because the
  clone used `--depth 1`, the older pinned commit `59d2accb` was not checked out directly; the
  read-only specs `kit-spec.md` and `gpui-kit-links.txt` from run `yw_88e22042139d1b59` were also
  read.
- Local `ymui`, `gui`, and `app` code: `ui/ymui/elements.zig`, `ui/ymui/components.zig`,
  `ui/ymui/elements_chat.zig`, `ui/ymui/context.zig`, `ui/ymui/clay.zig`, `ui/ymui/clay.c`,
  `ui/ymui/element.zig`, `ui/ymui/renderer.zig`, `ui/ymui/state.zig`, `ui/ymui/focus.zig`,
  `ui/ymui/view.zig`, `ui/ymui/scroll.zig`, `ui/ymui/measured_list.zig`, `ui/gui/measure_cache.zig`,
  `ui/gui/window.zig`, `ui/gui/paint.zig`, `ui/gui/damage.zig`, `ui/gui/font.zig`,
  `ui/app/pages/chat/timeline/timeline_view.zig`, `ui/app/layouts/status/status.zig`, `ui/app/pages/diff/diff_view.zig`,
  `docs/ymui-elements.md`, and `tools/elements_bench.zig`.

## Executive Verdict: Source Study or Invented?

**UY1 (`ui/ymui/elements.zig`, `ui/ymui/components.zig`, `docs/ymui-elements.md`) was mostly
invented from surface API impressions, not built from a source study of `gpui-ce` or
`gpui-component`.**

UY1 matches the surface builder style (`div().flex_col().child(...)`, `on_click(cx.listener(...))`,
`cx.notify()`, `Button.new()`, `List.virtual()`, `Popover.new()`) and achieves strong Zig-native
results on zero-allocation builds and direct Clay lowering. Internally, however, it misses both
GPUI's core performance and correctness mechanisms (post-layout hit testing, opt-in view subtree
caching, typed per-element payloads, full `StyleRefinement`, variable-height virtual lists) and
existing `ymui` / `gui` infrastructure (`ui/ymui/view.zig`, `ui/ymui/measured_list.zig`,
`ui/gui/measure_cache.zig`).

### What UY1 Got Right (and Improved for Zig)

- **Compact handle chaining with zero steady-state allocations**: `Element` is `enum(u32)`
  (`ui/ymui/elements.zig`, line 61). Chained methods mutate pre-reserved arrays in `Window`
  (`ui/ymui/elements.zig`, lines 746-810) and return the 4-byte index. `Window.reset` uses
  `clearRetainingCapacity()`, so steady-state frames make 0 heap allocations
  (`docs/ymui-elements.md`, lines 172-179).
- **Zero-allocation listener thunks**: `Cx(V).listener` (`ui/ymui/elements.zig`, lines 551-574)
  stores a comptime function pointer and `ViewIndex` (`u16`) in 16 bytes with no heap closure. This
  beats `gpui-ce`'s double closure heap allocation (`Rc<dyn Fn>` + `Box<dyn FnMut>`).
- **Direct Clay lowering**: `open_div` and `lower_text` (`ui/ymui/elements.zig`, lines 1184-1440)
  emit Clay declarations directly without going through `element.BoxOptions`, `element.LabelOptions`,
  or `styled_open`, and hash short ids with `Context.make_id_of` (`ui/ymui/elements.zig`, lines
  1102-1109). On the 200-chip benchmark, this beats the begin/end API by ~7 %
  (`docs/ymui-elements.md`, lines 172-187).
- **Coexistence and visual parity**: `elements.mount` lowers into the active Clay frame alongside
  begin/end code (`ui/app/layouts/status/status.zig`, line 1321; `ui/app/pages/diff/diff_view.zig`, line 2008), and
  `ui/ymui/components.zig` wraps existing `ymui` widgets and theme tokens without breaking golden
  records.

### What UY1 Got Wrong or Invented

1. **One-pass lowering with last-frame hit boxes**: `open_div` calls `element.interact` before Clay
   computes layout (`ui/ymui/elements.zig`, lines 1272-1281), reading `ctx.previous_ids` through
   `Context.target_of` (`ui/ymui/context.zig`, lines 838-873). GPUI runs `prepaint` after layout,
   hit-tests **this frame's** hitboxes, and then runs `paint`.
2. **No nested views or view composition**: `mount` asserts `current_window == null` and calls
   `window.reset()` (`ui/ymui/elements.zig`, lines 1024-1026). A parent view cannot mount child
   views; there is no `Entity<V>` / `AnyView` / `RenderOnce` split.
3. **Full-frame synchronous redo on `cx.notify()`**: `Cx.notify` (`ui/ymui/elements.zig`, lines
   577-580) calls `ctx.redo_frame(@src())`, forcing `renderer.run_frame` (`ui/ymui/renderer.zig`,
   lines 105-136) to throw away and rebuild the entire frame. GPUI dirties only the notified entity
   and its ancestors, then skips unchanged `.cached()` subtrees.
4. **Ignored our existing subtree cache**: `ui/ymui/view.zig` already implements Clay subtree replay
   (used in `ui/app/pages/diff/diff_view.zig`, `ui/app/pages/chat/composer/prompt_footer.zig`, `ui/app/layouts/sidebar/sidebar.zig`, and
   `ui/app/layouts/shell/title_strip.zig`), but `ui/ymui/elements.zig` neither exposes nor calls it.
5. **Monolithic uber-`Node` plus thread-local `SlotStore`**: Every `div()` and `text()` allocates
   the same ~50-field `Node` carrying button icons, spinner rotation, tooltips, 7 `ListenerIndex`
   slots, and `Widget` (`ui/ymui/elements.zig`, lines 648-701). Component options spill into a
   separate `threadlocal var slot_store: [512]Slot` (`ui/ymui/components.zig`, lines 35-109), and
   caller pointers (`*TextBuffer`, `*bool`, `*Selection`) hijack `window.views` (`VIEWS_MAX = 256`,
   `ui/ymui/elements.zig`, lines 52, 818-826).
6. **Three-token `Refine` ignored on styled elements**: `Refine` holds only `bg`, `text`, and
   `border` (`ui/ymui/elements.zig`, lines 521-525) and sits in the `else` branch of
   `if (node.flags.styled)` (`ui/ymui/elements.zig`, lines 1289-1313), so `.hover`/`.active`
   silently do nothing whenever `.style(StyleId)` is set.
7. **No per-item payload on `Cx.listener`**: `Listener` stores only `(call, ViewIndex)`, so a loop
   of buttons cannot share one handler with a row index unless routed through a `Widget`
   `Detail.picked` path or separate comptime functions.
8. **No variable-height virtual list in the element layer**: `elements.zig` offers only non-virtual
   `overflow_y_scroll` (`ui/ymui/elements_chat.zig`, line 39), and `List.virtual`
   (`ui/ymui/components.zig`, lines 606-685) only wraps fixed-row-height `ui/ymui/list.zig`, leaving
   out `ui/ymui/measured_list.zig` and `scroll.scroll_list_begin(.measured)`.

---

## 1. Element Lifecycle and Persistent State

### How `gpui-ce` Works

- **Three phases on `Element`**: `gpui-ce/crates/gpui/src/element.rs:180-252` defines
  `request_layout`, `prepaint`, and `paint`, linked by associated state types `RequestLayoutState`
  and `PrepaintState`. `Drawable<E>` (`element.rs:573-606`) tracks phase transitions
  (`Start -> RequestLayout -> LayoutComputed -> Prepaint -> Painted`).
- **Frame sequence in `Window::draw_roots`**: `gpui-ce/crates/gpui/src/window.rs:3500-3555` calls
  `root_element.request_layout`, stretches auto root sizing, runs `prepaint_as_root` (computes Taffy
  layout and runs `prepaint` with final `Bounds<Pixels>`), prepaints deferred draws/prompts/tooltips,
  runs **hit testing on `next_frame.hitboxes`** (`window.rs:3537`), and then runs `paint`.
- **Element identity**: Stateful elements return `Some(ElementId)` from `Element::id()`
  (`element.rs:198`). `Drawable::request_layout` pushes that id onto
  `window.element_id_stack: SmallVec<[ElementId; 32]>` (`window.rs:1322`) and creates a path key
  `GlobalElementId(Arc<[ElementId]>)` (`element.rs:528`, `619-622`), verified again in `prepaint`
  (`element.rs:696-699`).
- **Cross-frame state maps and GC**: `Frame` stores
  `element_states: FxHashMap<(GlobalElementId, TypeId), ElementStateBox>` and
  `accessed_element_states: Vec<(GlobalElementId, TypeId)>` (`window.rs:1141-1142`).
  `ElementStateBox` wraps `Box<Option<S>>` (`window.rs:1462-1466`, `4299-4326`), so
  `Window::with_element_state` (`window.rs:4275-4348`) moves the box from `rendered_frame` to
  `next_frame` without reallocating. At frame end, `Frame::finish` (`window.rs:1279-1289`) migrates
  remaining accessed entries (including ranges copied by cached views), then
  `mem::swap(&mut self.rendered_frame, &mut self.next_frame)` and `self.next_frame.clear()`
  (`window.rs:3311-3312`) drop any state that was not touched.

### Comparison with `ymui`

- `ymui` builds a flat node tree in `render`, lowers it iteratively with a fixed `DEPTH_MAX = 64`
  stack (`lower_tree`, `ui/ymui/elements.zig`, lines 56, 1123-1182) into Clay declarations, and runs
  Clay layout once in `context.end_observed` (`ui/ymui/context.zig`, line 1216) after all `interact`
  calls have already run.
- `ymui` stores retained element state (`<= 64` bytes, `ui/ymui/state.zig`, line 15) in fixed
  preallocated slots keyed by `(Id, slot: u32)` with frame-sweep GC (`state_keep_frames`,
  `ui/ymui/context.zig`, line 55). No `Arc<[ElementId]>` or `Box<dyn Any>` allocations occur.
- **Verdict**: `ymui`'s state store and 1-pass lowering are simpler and allocation-free. `gpui-ce`'s
  3-phase split is heavier, but it guarantees same-frame hitboxes for newly positioned elements.

---

## 2. Memory Model and Frame Arena

### How `gpui-ce` Works

- **Chunked bump arena with destructor list**: `Arena` (`gpui-ce/crates/gpui/src/arena.rs:81-211`)
  manages `chunks: Vec<Chunk>` (1 MiB chunks by default: `app.rs:1031`, fallback thread-local
  `ELEMENT_ARENA` at `window.rs:362`) and `elements: Vec<ArenaElement>` storing `(value, drop_fn)`
  pairs (`arena.rs:10-20`, `201-204`).
- **Allocation and safety**: `AnyElement::new` (`element.rs:1031-1039`) allocates `Drawable<E>` in
  `cx.element_arena` via `CURRENT_ELEMENT_ARENA` and `ElementArenaScope` (`window.rs:367-444`,
  `3234`, `3375`). Every `ArenaBox<T>` holds an `Rc<Cell<bool>>` checked on every dereference
  (`arena.rs:213-252`). Reentrant draws increment `Arena.scope_depth` (`arena.rs:116-148`) so nested
  draws defer `clear()`.
- **Per-frame teardown and reuse**: The caller clears `cx.element_arena` via `ArenaClearNeeded`
  (`app.rs:2080`). `Arena::force_clear` (`arena.rs:150-158`) invalidates `valid`, runs `Drop` on
  every `ArenaElement`, and resets chunk offsets to `start` while retaining chunk memory. Double-
  buffered `Frame` (`window.rs:1214-1240`, `3311-3312`) and `TaffyLayoutEngine` (`taffy.rs:104-114`)
  keep backing `Vec`/`FxHashMap` capacities across frames.
- **Per-frame heap allocations that still happen**: Even with `ElementArena`, every `div()`
  allocates `base_style: Box<StyleRefinement>` (`elements/div.rs:3106`); hover/active refinements
  allocate additional `Box<StyleRefinement>`s (`div.rs:3108-3115`); identified elements allocate
  `Arc<[ElementId]>` (`element.rs:621`); listeners allocate `Rc`/`Box` closures (`div.rs:2374`,
  `window.rs:5696`); and `HitTest::new` allocates a `HashMap` (`window.rs:809`).

### Comparison with `ymui`

- `ymui` allocates all per-frame storage once in `Context.create` (`ui/ymui/context.zig`, line 396;
  `ui/ymui/elements.zig`, lines 758-779): Clay's fixed arena, `Window.nodes` (`elements_max`),
  `Window.listeners`, `Window.bytes` (64 KiB), `Window.views` (256), and `Window.fired` (256).
  Steady-state frames make **0 heap allocations**.
- **Where `ymui` loses cache efficiency**: Every `Node` (`ui/ymui/elements.zig`, lines 648-701)
  embeds ~50 fields (layout, paint, text, button icons, spin/rotation, tooltip text and options, 7
  listener indices, `Widget`). Every `div()` or `text()` writes hundreds of default bytes, and
  `components.zig` keeps a separate thread-local `[512]Slot` union (`ui/ymui/components.zig`, lines
  35-109) sized to its largest option struct.
- **Verdict**: `ymui`'s zero-allocation flat arrays are fundamentally faster than `gpui-ce`'s arena
  plus scattered heap boxes. Splitting cold widget/button fields out of `Node` and moving component
  slot storage into a per-`Window` byte bump buffer fixes the cache bloat and removes thread-local
  state.

---

## 3. Caching: Views, Layout (Taffy vs. Clay), and Text

### How `gpui-ce` Works

- **Opt-in view caching only**: Plain `Entity<V>` views (`ViewElement` with `cached_style: None`)
  run `render`, `request_layout`, `prepaint`, and `paint` every frame (`view.rs:493-502`). Caching
  is strictly opt-in via `entity.cached(style: StyleRefinement)` or `any_view.cached(style)`
  (`gpui-ce/crates/gpui/src/view.rs:72`, `330`, `372`), requiring an explicit layout style because
  skipping `render()` prevents intrinsic content measurement.
- **The `notify` -> dirty -> re-render path**:
  1. `EntityMap` records every entity leased or inserted during draw in `accessed_entities`
     (`gpui-ce/crates/gpui/src/app/entity_map.rs:62-64`, `126-165`, `187`). At frame end,
     `Window::record_entities_accessed` (`window.rs:3351`, `3378-3390`) registers each window's
     `WindowInvalidator` against accessed entities.
  2. `Context::notify` (`gpui-ce/crates/gpui/src/app/context.rs:416-418`) calls `App::notify`
     (`gpui-ce/crates/gpui/src/app.rs:3407-3441`), which filters `window_invalidators_by_entity`
     through `tracked_entities` and calls `WindowInvalidator::invalidate_view` (`window.rs:195-220`).
  3. `invalidate_view` inserts the entity into `inner.dirty_views`, sets `inner.dirty = true`, and
     wakes the loop; `App::flush_effects` (`app.rs:2085-2092`) calls `schedule_frame()`.
  4. At the top of `Window::draw` (`window.rs:3236`), `invalidate_entities` (`window.rs:3392-3398`)
     calls `mark_view_dirty` (`window.rs:2271-2283`), walking
     `rendered_frame.dispatch_tree.view_path_reversed(view_id)` to dirty the entity and all ancestor
     views.
- **What a clean cached view skips**:
  - In `request_layout` (`view.rs:448-491`), if `!window.dirty_views.contains(&entity_id)` and
    `!window.refreshing`, `ViewElement` inserts one leaf Taffy node with `cached_style` and skips
    `render()` plus all child `request_layout` calls.
  - In `prepaint` (`view.rs:535-560`), if `ViewElementCacheKey { bounds, content_mask, text_style,
    direction, unicode_bidi }` (`view.rs:413-419`) matches, it calls
    `window.reuse_prepaint(prepaint_range)` (`window.rs:1163-1170`, `3799-3848`), copying hitboxes,
    tooltip requests, accessed element states, dispatch tree subtree, deferred draws, and line
    layout ranges, and extends `cx.entities.accessed_entities` from `ViewElementState`.
  - In `paint` (`view.rs:639-659`), it calls `window.reuse_paint(paint_range)`
    (`window.rs:1173-1182`, `3863-3934`), copying scene primitives, mouse listeners, pointer
    observers, input handlers, cursor styles, tab stops, and line layouts.
- **Taffy layout caching**: **No cross-frame cache.** `Window::draw` calls
  `self.layout_engine.as_mut().unwrap().clear()` every frame (`window.rs:3304`), clearing
  `TaffyTree` and all 9 metadata `FxHashMap`s (`gpui-ce/crates/gpui/src/taffy.rs:64-65`, `104-114`).
  Taffy caches only within one `compute_layout` pass (`taffy.rs:451`, `659`), while retaining heap
  capacities.
- **Text shaping and `LineLayoutCache`**: `LineLayoutCache`
  (`gpui-ce/crates/gpui/src/text_system/line_layout.rs:998-1295`) double-buffers `previous_frame`
  (`Mutex<FrameCache>`) and `current_frame` (`RwLock<FrameCache>`) across `lines`, `shaped_texts`,
  and `inline_layouts`.
  - Lookups borrow `CacheKeyRef<'a>` (`line_layout.rs:1414-1419`) over `(text, font_size,
    &[ShapingRun], options)` with zero allocation on hit.
  - `ShapingRun` (`line_layout.rs:1422-1426`) hashes only `len`, `font`, and `letter_spacing` —
    **not color, underline, or strikethrough**. When only paint attributes change (e.g., hover),
    `repaint_line_layout` (`line_layout.rs:1067-1086`) patches `paint_fragments` without re-shaping.
  - A `current_frame` miss promotes from `previous_frame` (`line_layout.rs:1211-1215`, `1274-1276`).
    `finish_frame()` (`line_layout.rs:1176-1183`, called at `window.rs:3305`) swaps and clears:
    automatic 1-frame eviction without LRU overhead. Cached views keep entries alive via
    `reuse_layouts(range)` (`line_layout.rs:1145-1161`).

### Comparison with `ymui`

- **Subtree caching**: `ui/ymui/view.zig` already implements Clay subtree replay (`VIEWS_MAX = 8`,
  `ELEMENTS_MAX = 128`, `COMMANDS_MAX = 256`, `TEXT_BYTES_MAX = 16384`), used in
  `ui/app/pages/diff/diff_view.zig` (line 1916), `ui/app/pages/chat/composer/prompt_footer.zig` (line 134), `ui/app/layouts/sidebar/sidebar.zig`
  (line 1846), and `ui/app/layouts/shell/title_strip.zig` (line 90). A clean view emits one Clay marker and
  replays declarations, commands, hitboxes, and tab stops (`ui/ymui/view.zig`, lines 123-165),
  invalidating on pointer entry, input, focus/capture ownership, timer wake, theme/metrics/measure
  generation change, or key mismatch. `ui/ymui/elements.zig` does not wire it at all.
- **Layout caching**: Like Taffy, Clay rebuilds its layout tree every frame from preallocated
  memory. Clay's C arena is faster per node than Taffy's Rust `FxHashMap` + `Box<MeasureFn>` tree
  (`taffy.rs:66-78`, `167`), and `ui/gui/damage.zig` (`Grid`, 64×64 physical-pixel tiles) already
  skips pixel rasterization on clean tiles.
- **Text measuring and painting**:
  - Clay retains its internal word-measure cache across frames until `measure.generation` changes
    (`ui/ymui/context.zig`, lines 1198-1201).
  - Outside Clay (`ctx.text_size`, timeline `band()`, wrapping, truncation), `ui/gui/window.zig`
    (lines 521-533) calls `paint.measure_label` directly every time. `ui/gui/measure_cache.zig`
    (64 direct-mapped slots, `<= 64` bytes, size only) exists but is **only imported by tests**
    (`ui/gui/cache_measure_app_test.zig`, `ui/gui/measure_cache_test.zig`).
  - During painting, `ui/gui/paint.zig` (lines 697-722) re-runs `font.Run.next()` (UTF-8 decode,
    glyph lookup, kerning, atlas lookup) for every dirty text command; glyph bitmaps are atlased,
    but glyph placement runs are not cached.

### Direct Answers: View Caching and Text Layout Caching

- **Should we cache unchanged views or subtrees between frames? Yes — opt-in, by wiring
  `ui/ymui/view.zig` into `ui/ymui/elements.zig` as `.cached(key)`.** Follow GPUI's rule: do not
  auto-cache every node; cache coarse, rarely-changing panels (sidebar search, diff toolbar, title
  strip, prompt footer, status bar) and raise `ui/ymui/view.zig`'s fixed limits (`VIEWS_MAX`,
  `ELEMENTS_MAX`) so more panels fit.
- **Should we cache text layout? Yes, in two steps**:
  1. Wire and expand `ui/gui/measure_cache.zig` inside `ui/gui/window.zig:Renderer.measure_label`
     (512-1024 slots or a 2-frame double-buffered table, raising `RUN_BYTES_MAX` to 256 bytes,
     invalidated on `measure_generation`).
  2. Add a 2-frame, color-independent placed-run cache (`(glyph, x)` keyed by `(sized_font, bytes)`)
     in `ui/gui/paint.zig`, swapped at frame end like `LineLayoutCache`, so scrolling and hover
     color transitions skip `font.Run`.

---

## 4. Events: Hit Testing, Dispatch Tree, Focus, and Listeners

### How `gpui-ce` Works

- **Hit testing after `prepaint`**: Elements register hitboxes via `window.insert_hitbox(bounds,
  behavior)` in `prepaint` (`window.rs:5537`). Before `paint` starts, `Window::draw_roots` runs
  `self.mouse_hit_test = self.next_frame.hit_test(self.mouse_position)` (`window.rs:3537`).
  `HitTest::new` (`window.rs:806-846`) iterates `hitboxes` in reverse paint order, tracks
  `hover_hitbox_count` (`BlockMouse` vs. `BlockMouseExceptScroll`), stops collecting after an
  occluding hitbox, and stores `ordered_ids: SmallVec<[HitboxId; 8]>`. Every `dispatch_mouse_event`
  recomputes `rendered_frame.hit_test(mouse_position)` (`window.rs:6229`). Note a real cost:
  `HitTest::new` populates a fresh `HashMap<HitboxId, HitTestEntry>` for every hitbox even after
  occlusion (`window.rs:812-819`).
- **Dispatch tree and focus**: `DispatchTree` (`gpui-ce/crates/gpui/src/key_dispatch.rs:71-91`) is
  a flat `Vec<DispatchNode>` built during `prepaint`, holding `parent`, `KeyContext`, `FocusId`,
  `EntityId`, `key_listeners`, `action_listeners`, and `focusable_node_ids`. Key events
  (`window.rs:6293-6300`) resolve the focused node's `dispatch_path(node_id)` and run Capture then
  Bubble. Focus change notifications diff `previous_focus_path` vs. `current_focus_path` after frame
  swap (`window.rs:3309-3348`).
- **Listener storage and cost**: Mouse listeners are **not** in `ElementArena` (the arena clears
  after `draw`, while listeners must survive between frames to handle input). `Interactivity` stores
  15+ `Vec<...Listener>` fields (`elements/div.rs:3119-3136`; `ClickListener = Rc<dyn Fn(...)>` at
  `div.rs:2374`). During `paint`, `paint_mouse_listeners` (`div.rs:3773-4059`) drains them and calls
  `window.on_mouse_event` (`window.rs:5690-5703`), heap-allocating `Box<dyn FnMut(...)>`
  (`AnyMouseListener`, `window.rs:752-753`) into `next_frame.mouse_listeners` (`window.rs:1143`).
  One `.on_click` registers multiple closures (`MouseDown`, `MouseMove` for drag threshold,
  `MouseUp`, plus `Rc<RefCell<...>>` state). On every mouse event, `dispatch_mouse_event`
  (`window.rs:6243-6266`) linearly calls **every** mouse listener in `rendered_frame` twice
  (Capture then Bubble), with each closure testing `hitbox.is_hovered(window)`.

### Comparison with `ymui`

- **Hit testing**: `element.interact` (`ui/ymui/element.zig`, lines 387-411) calls
  `ctx.target_of(id)` (`ui/ymui/context.zig`, lines 838-873), reading last frame's Clay box from
  `ctx.previous_ids` clipped by its ancestor clip chain. Fired listeners append to `window.fired`
  and run at the end of `mount` (`ui/ymui/elements.zig`, lines 1038-1041).
- **Focus**: `ui/ymui/focus.zig` (`Tabs`) records flat `TabStop` entries with group paths and modal
  traps in declaration order, showing the focus ring after keyboard navigation only. There is no
  ancestor key-bubbling `DispatchTree`; `on_key` delivers only to the focused leaf.
- **Verdict**: `ymui` is far faster on listener allocation and dispatch (16-byte flat slots, zero
  heap, invoked only when hit instead of scanning every mouse listener on every pointer move). Its
  gaps are 1-frame-lagged boxes on newly moved elements, no `tag: u32` payload on `Listener`, and no
  ancestor key dispatch tree.

---

## 5. Styling, `gpui-component`, and Virtual Lists

### How `gpui-ce` and `gpui-component` Work

- **Refineable styles**: `#[derive(Refineable)]`
  (`gpui-ce/crates/gpui_refineable/src/refineable.rs:29-50`; `gpui-ce/crates/gpui/src/style.rs:247`)
  generates `StyleRefinement` with optional/nested overrides for every field of `Style`.
  `Interactivity` holds `base_style` plus optional `Box<StyleRefinement>` layers for `disabled`,
  `in_focus`, `focus`, `focus_visible`, `group_hover`, `hover`, `group_active`, `active`, and
  `drag_over` (`elements/div.rs:3106-3118`). `compute_style_internal` (`div.rs:4465-4585`) merges
  active layers in strict precedence order.
- **Component architecture in `gpui-component`**: Headless behavior, positioning, focus, and a11y
  live in `crates/base`; themed visual shells live in `crates/component`:
  - **Button** (`component/src/button/button.rs:205`, `647-741`): stateless `RenderOnce` wrapping
    `gpui_base::Button`, merging `StyleRefinement` overrides and `ButtonVariant` palettes, and
    persisting a `FocusHandle` via `window.use_keyed_state(self.id, ...)` (`button.rs:681-686`).
  - **Input** (`component/src/input/input.rs:224`, `679-703`): persistent state lives in
    `Entity<InputState>` (`TextInputState`), while `Input` is a stateless `RenderOnce` shell adding
    chrome (prefix, suffix, clear button, password mask) around `gpui_base::InputBase`.
  - **Popover** (`component/src/popover.rs:108`, `328-425`; `base/src/popover.rs:39`, `378-445`):
    `RenderOnce` persisting `PopoverState` via `window.use_keyed_state`, rendering a deferred,
    anchored `Popup` with `.occlude()`, `.tab_group()`, `.on_mouse_down_out(...)`, focus restore,
    and Escape `Cancel`.
  - **Virtual lists (three tiers)**:
    1. `gpui::uniform_list` (`gpui-ce/crates/gpui/src/elements/uniform_list.rs:110`, `434-510`):
       fixed row height measured once (`measure_item`), O(1) visible range from `scroll_offset /
       item_height` in `prepaint`, O(visible) layout and paint.
    2. `gpui::list` (`gpui-ce/crates/gpui/src/elements/list.rs:88`, `112-134`, `1844-1915`):
       variable row heights in a `SumTree<ListItem>` summarized by `Count` and `Height`
       (`list.rs:123`, `1975-2055`), lazy viewport measurement, width-change invalidation
       (`list.rs:1862-1866`), `ListAlignment::Top`/`Bottom`, and absolute/proportional scroll
       anchoring (`list.rs:143-164`). `gpui-component`'s `MessageScroller`
       (`component/src/message_scroller.rs:23-38`, `242`, `372`) wraps `ListState` for chat feeds.
    3. `gpui_base::VirtualList` (`gpui-component/crates/base/src/virtual_list.rs:216`, `425-755`,
       used by `component/src/list/list.rs:662`): caller passes `Rc<Vec<Size<Pixels>>>`;
       `request_layout` caches prefix-sum origins, `prepaint` binary-searches `visible_range`, and
       only visible items run `layout_as_root` + `prepaint_at`.

### Comparison with `ymui` Components and the Timeline Virtual List

- **`Button`**: `ui/ymui/components.zig` (`Button`, lines 155-211) wraps `buttons.button` via a
  `.widget` node; faster than `gpui-component`'s `Button` (no heap boxes or `use_keyed_state` map),
  but relies on bloated button fields baked into every `elements.Node`.
- **`Input`**: `ui/ymui/components.zig` (`Input`, lines 468-524) follows the right caller-owned
  state pattern (`*text_input.TextBuffer`), matching `gpui-component`'s `Entity<InputState>` split,
  but stores the pointer in `window.views` and options in thread-local `slot_store`.
- **`Popover`**: `ui/ymui/components.zig` (`Popover`, lines 689-727) wraps `popover.popover_begin`
  (which already uses `ymui`'s deferred layer stack, placement, backdrop, and Escape focus restore)
  and lowers children via `window.lower(child_el)`.
- **`List` and the timeline question**:
  - **Finding**: `ui/app/pages/chat/timeline/timeline_view.zig` (lines 3787-3811) **already virtualizes the timeline**
    via `ymui.scroll.scroll_list_begin` with `.measured` and per-row cached `band()` heights, and
    `ui/ymui/measured_list.zig` already provides a standalone row-height cache. The live begin/end
    timeline does **not** need a brand-new virtualizer.
  - **Gap in `ymui.elements`**: `ui/ymui/elements.zig` exposes only non-virtual `overflow_y_scroll`,
    and `List.virtual` (`ui/ymui/components.zig`, lines 606-685) only wraps fixed-row-height
    `ui/ymui/list.zig`. Before moving the timeline (or any variable-height feed like
    `ui/ymui/elements_chat.zig`) onto `ymui.elements`, we must add a variable-height virtual list
    element wrapping `scroll_list_begin(.measured)` / `ui/ymui/measured_list.zig`.

---

## Point-by-Point Comparison Table

| Area | `gpui-ce` / `gpui-component` | `ymui` (with UY1) | Faster / Simpler | Recommended Change |
|---|---|---|---|---|
| **Element lifecycle** | 3-phase (`request_layout`, `prepaint`, `hit_test`, `paint`) | 1-pass `render` -> `lower_tree` -> Clay `end`, last-frame `target_of` | `ymui` simpler/faster; GPUI avoids 1-frame stale boxes | Keep 1-pass Clay; allow nested view rendering inside `mount` |
| **Element state** | `FxHashMap<(GlobalElementId, TypeId), Box<Option<S>>>` | Preallocated `(Id, slot) -> [64]u8` (`ui/ymui/state.zig`) | `ymui` faster & zero-alloc | Keep `ui/ymui/state.zig` |
| **Frame memory** | 1 MiB chunk `Arena` + `Drop` list; heap `Box`/`Rc`/`Arc` per element | Pre-reserved flat arrays, 0 allocs/frame; fat `Node` + thread-local `SlotStore` | `ymui` faster on allocs; `Node` wastes cache lines | Split cold fields out of `Node`; move `SlotStore` into `Window` |
| **View caching** | Opt-in `.cached(style)`, dirty ancestor walk, `reuse_prepaint` / `reuse_paint` | `ui/ymui/view.zig` exists for begin/end; **not wired** into `elements.zig`; `cx.notify` does full `redo_frame` | GPUI skips subtree render/layout/paint cleanly | Wire `ui/ymui/view.zig` into `elements.zig` as `.cached(key)`; raise caps |
| **Layout engine** | Taffy, **cleared every frame** (`taffy.rs:104`); no cross-frame cache | Clay, reset every frame; C arena + `damage.Grid` tiles (`ui/gui/damage.zig`) | `ymui` + Clay faster per node | Keep Clay; no cross-frame layout cache needed |
| **Text caching** | 2-frame `LineLayoutCache`, borrowed key, color-independent repaint | Clay word cache only; `ui/gui/measure_cache.zig` **unused in `window.zig`**; `paint.zig` re-runs `font.Run` | GPUI much faster on measure & text paint | Wire + expand `measure_cache.zig` in `window.zig`; add 2-frame placed-run cache in `paint.zig` |
| **Events & listeners** | Post-prepaint `HitTest`; `DispatchTree` key bubble; `Rc`+`Box` mouse scan | Last-frame `target_of`; flat `Tabs`; 16-byte `Listener` queued on hit | `ymui` far faster on dispatch/alloc; GPUI better on key bubble | Add `tag: u32` payload to `Listener` |
| **Styling & refine** | `#[derive(Refineable)]` full `StyleRefinement` state layers | `StyleId` tables + 3-token `Refine` (ignored when `.style` is set) | `ymui` faster; GPUI more expressive | Expand `Refine` (border, radius, opacity) and layer over `.style` |
| **Virtual lists** | `uniform_list`, `SumTree` `list` (`MessageScroller`), `VirtualList` | `timeline_view.zig` uses `scroll_list_begin(.measured)`; `elements` only has fixed-height `List.virtual` | Both O(visible); `elements` lacks variable-height list | Wrap `measured_list.zig` / `scroll_list_begin(.measured)` in `components.zig` |

---

## Ranked List of Changes Worth Making

Measure every element-layer change with `zig build bench_elements -Doptimize=ReleaseFast -- 100 200`
by adding targeted arms to `tools/elements_bench.zig`, checking both ns/frame and 0 steady-state
allocations.

### 1. Wire and Expand `ui/gui/measure_cache.zig` in `ui/gui/window.zig`, Then Add a Placed-Run Cache in `ui/gui/paint.zig`

- **Why**: `ui/gui/window.zig:measure_label` (lines 521-533) bypasses `ui/gui/measure_cache.zig`
  completely, and `ui/gui/paint.zig:text` (lines 697-722) re-runs UTF-8 decoding and kerning on
  every dirty text command. `gpui-ce`'s `LineLayoutCache` (`line_layout.rs:998-1295`) demonstrates
  that a 2-frame double-buffered, color-independent cache avoids repeated shaping with zero LRU
  bookkeeping.
- **Change**: Wire a 512-1024 slot (or 2-frame) measure cache into `Renderer.measure_label` with
  `RUN_BYTES_MAX = 256`, invalidated on `measure_generation`. Next, add a 2-frame `(glyph, x)`
  placed-run cache in `ui/gui/paint.zig` keyed by `(sized_font, bytes)` (excluding color) so hover
  color changes and scrolling skip `font.Run`.
- **Expected gain**: 30-70 % reduction in `measure` zone time on text-heavy frames (timeline wrap,
  sidebar, diff, palette) and lower paint CPU during scrolling and hover fades.
- **How to measure**: Add a font-measuring arm to `tools/elements_bench.zig` backed by `gui.font` +
  `paint.measure_label` on 200 chips and 200 wrapped lines; compare `measure_calls` and ns/frame
  with `zig build bench_elements -Doptimize=ReleaseFast`.

### 2. Expose Opt-In Subtree Caching (`ui/ymui/view.zig`) and Nested Views in `ui/ymui/elements.zig`

- **Why**: `ui/ymui/view.zig` already gives Clay GPUI-style subtree replay (one Clay marker plus
  replayed commands, hitboxes, and tab stops), yet `elements.zig` cannot use it, cannot nest child
  views, and triggers a full-frame `redo_frame` on `cx.notify()`.
- **Change**: Add opt-in `.cached(key: u64)` (or `elements.cached(id, key, build_fn)`) backed by
  `ui/ymui/view.zig`, raise `VIEWS_MAX` from 8 to 32 (and enlarge snapshot caps for real panels),
  and allow child views to register in `Window.views` without resetting `Window`.
- **Expected gain**: 50-85 % drop in frame build + Clay layout time when one small region updates
  beside unchanged panels (e.g., blinking caret or counter chip next to a static 200-chip panel).
- **How to measure**: Add a `cached` arm in `tools/elements_bench.zig` wrapping the 200-chip column
  in `.cached(key)` with a constant key beside one changing label; run `zig build bench_elements
  -Doptimize=ReleaseFast -- 100 200` and compare `new` (~99 µs/frame) against `cached` (expected
  near empty-frame ~20-25 µs/frame, 0 allocations).

### 3. Slim `elements.Node` and Move `components.SlotStore` into `Window`

- **Why**: Every `div()` and `text()` currently initializes a ~50-field `Node`
  (`ui/ymui/elements.zig`, lines 648-701), while `ui/ymui/components.zig` (lines 35-109) stores
  widget options in a process-wide thread-local `[512]Slot` union and consumes `window.views`
  (`VIEWS_MAX = 256`) for transient value pointers.
- **Change**: Keep hot layout/paint fields in `Node` (target `<= 128` bytes), move cold fields
  (icons, spin/rotation, tooltip, widget metadata, extra listeners) into an optional `ExtrasIndex`
  array on `Window`, and replace `threadlocal var slot_store` with a per-`Window` aligned bump byte
  buffer reset in `Window.reset()`.
- **Expected gain**: 20-35 % faster tree build (`build` arm in `elements_bench.zig`, currently
  3.4 µs for 200 chips), ~2-3× smaller L1/L2 footprint on > 1000-node frames, and safe multi-window
  isolation.
- **How to measure**: Run `zig build bench_elements -Doptimize=ReleaseFast -- 100 200` and
  `-- 100 1000`, comparing `build` and `new` ns/frame before and after with 0 allocations.

### 4. Add a Variable-Height Virtual List Component for `ymui.elements`

- **Why**: `ui/app/pages/chat/timeline/timeline_view.zig` (line 3787) already virtualizes the begin/end timeline with
  `scroll_list_begin(.measured)`. Migrating the timeline or any long feed onto `ymui.elements`
  today would regress to O(N) `overflow_y_scroll` or hit fixed-row-height `List.virtual`.
- **Change**: Add `components.MeasuredList` (or `MessageScroller`) wrapping
  `ui/ymui/scroll.zig`'s `.measured` mode and `ui/ymui/measured_list.zig` with a lazy row builder
  invoked only for `[first..end]`. Migrate `ui/ymui/elements_chat.zig` to it as the example.
- **Expected gain**: Keeps element-API timelines O(visible) (> 10× faster than `overflow_y_scroll`
  at 1000+ rows) and prevents `error.ElementsFull`.
- **How to measure**: Add a `list_1000` arm in `tools/elements_bench.zig` comparing
  `overflow_y_scroll` vs. `MeasuredList` across 1000 variable-height rows (20 visible) with
  `zig build bench_elements -Doptimize=ReleaseFast -- 100 1000`.

### 5. Add a `tag: u32` Payload to `Listener` and Layer `Refine` Over `.style(StyleId)`

- **Why**: Dynamic lists of buttons in one view currently cannot pass a row index into one shared
  `cx.listener`, and `.hover`/`.active` refinements silently do nothing whenever `.style(StyleId)`
  is set (`ui/ymui/elements.zig`, lines 1289-1313).
- **Change**: Add `tag: u32 = 0` to `Listener` (24 bytes, zero heap) with `cx.listener_with(fn,
  tag)` exposed on `Cx.event()`. Expand `Refine` with `border_kind`, `radius`, and `opacity`, and
  apply non-default overrides after `element.resolve_hover` even when `.style` is set.
- **Expected gain**: Eliminates per-row `Widget` workarounds and styling surprises at zero frame
  cost.
- **How to measure**: Run `zig build bench_elements -Doptimize=ReleaseFast -- 100 200` to confirm no
  regression on `new` or `build`, alongside tests in `ui/ymui/elements_test.zig`.

### Explicit Non-Goals (What Not to Copy from GPUI)

- **Do not adopt GPUI's 3-phase `request_layout` / `prepaint` / `paint` split into Clay**: Clay is a
  1-pass immediate-mode layout engine; adding a 3-phase trait-object pipeline would duplicate layout
  work for minimal gain over `ymui`'s `redo_frame` + `damage.Grid` architecture.
- **Do not build a cross-frame layout tree cache**: `gpui-ce` itself clears Taffy every frame
  (`window.rs:3304`, `taffy.rs:104`). Subtree replay (`ui/ymui/view.zig`) and text measurement/run
  caching provide the real cross-frame wins.
