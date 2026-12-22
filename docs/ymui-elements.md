# ymui elements

`ui/ymui/elements.zig` (exported as `ymui.elements`) builds a screen as a tree of element values
with chained methods, in the style of gpui (`div()`, `child`, `on_click(cx.listener(...))`,
`cx.notify()`). The tree lowers to the same layout declarations and render commands as the
begin/end API, so both APIs give the same frame record for the same screen
(`elements_test.zig`: "a screen gives the same record as the begin/end API"). The reusable
components on top of it are in [ymui-kit.md](ymui-kit.md).

## A view with listeners

A view is a struct with a `render` function. `elements.mount` builds its tree, lowers it and
then runs the listeners that the events of the frame fired.

```zig
const Chat = struct {
    count: u32 = 0,
    pub const Cx = elements.Cx(Chat);

    pub fn render(chat: *Chat, window: *elements.Window, cx: *Cx) elements.Element {
        _ = window;
        return div().flex_col().size_full().gap(.sm).p(.lg)
            .child(cx.fmt("Messages: {d}", .{chat.count}))
            .child(Button.new("add-message").label("Add message").on_click(cx.listener(add)));
    }

    fn add(chat: *Chat, cx: *Cx) void {
        chat.count += 1;
        cx.notify();
    }
};
```

A real screen part: the diff toolbar mounts a pass struct that lives for one `mount`, so its
listeners reach the view through it (`ui/app/pages/diff/diff_view.zig:1914-1950`):

```zig
const ToolbarCx = elements.Cx(ToolbarPass);

try elements.mount(ctx, ToolbarPass, pass, render_toolbar);

fn render_toolbar(pass: *ToolbarPass, window: *elements.Window, cx: *ToolbarCx) Element {
    const m = window.metrics_of();
    const gap: ymui.metrics.Space = if (m.unit == .pixel) .sm else .xs;
    var row = div().flex_row().w(.grow).h(.grow).gap(gap).items_center();
    row = row.child(Picker.new("source").tag("source").label(pass.source).no_tab_stop()
        .h(.{ .fixed = sizes.label_button }).on_click(cx.listener(toggle_source_menu)));
```

- `elements.mount(ctx, V, view, render)` lowers into the open element of the frame: a whole
  screen, or a part inside a begin/end box.
- `elements.Root(V){ .view = &v }` is a frame build for `renderer.run_frame` and
  `Testing.settle`; its `run` calls `mount(ctx, V, view, V.render)`
  (`ui/ymui/components_test.zig:86`).
- `elements.view(V, &child, render)` puts a child view with its own `Cx` in the tree.

## Cx and listeners

`elements.Cx(V)` is the context of one view.

- `cx.listener(f)` with `f: fn (*V, *Cx(V)) void` gives a `Listener` for `on_click`, `on_hover`,
  `on_key`, `on_change`, `on_submit`, `on_pick` and `on_close`.
- `cx.listener_with(f, payload)` passes a `u32` that the listener reads with `cx.tag()`. One
  function serves several buttons (`ui/app/layouts/shell/toasts.zig:654-662`):

```zig
const listener = cx.listener_with(press, @backingInt(Press.button));
_ = box.child(ToastCard.action(ctx, "toast_button", label).on_click(listener));
...
fn press(card: *Card, cx: *elements.Cx(Card)) void {
    card.pressed = @fromBackingInt(cx.tag());
}
```

- `cx.event()` gives the `Detail` of the running listener (click modifiers, hover state, key,
  changed, submitted, picked, closed); `.none` during render.
- `cx.notify()` marks the view dirty, so a `cached` subtree builds again. During listener
  dispatch it also asks for `redo_frame`: `run_frame` builds the frame again at once with no
  input, so the painted frame shows the change.
- `cx.fmt(format, args)` is a text from the frame's text buffer. `cx.view()` gives the view.

## Element methods

- Builders: `div()`, `text(bytes)`, `fmt_text(format, args)`, `widget(Widget)`, `view(...)`.
  `label(bytes, LabelOptions)` is a text with the options of `element.label` (role, color,
  wrap, mods, advance width, key, tag, link), for code that builds the options step by step.
  `link_to(url)` makes a text a link (a terminal gets it as OSC 8); `ink(rgba)` draws a text
  in a theme's own ink in place of its color token's (the token stays for a terminal).
- Layout: `flex`, `flex_row`, `flex_col`, `flex_1`, `size_full`, `w_full`, `h_full`, `w`/`h`
  (`Sizing`), `min_w`/`max_w`/`min_h`/`max_h`, `gap`, `p`/`px`/`py`/`pt`/`pb`/`pl`/`pr`,
  `m`/`mx`/`my`/`mt`/`mb`/`ml`/`mr` (`Space` tokens), `items_*`, `justify_*`.
- Paint (theme tokens): `bg`, `border`, `border_1`, `border_sides`, `border_color`, `rounded`,
  `overlay_border`, `popup_shadow`, `text_color`, `text_role`, `type_style`, `text_sm`,
  `font_bold`, `italic`, `underline`, `strike`, `opacity`, `whitespace_nowrap`, `wrap`,
  `hover(Refine)`, `active(Refine)`, `focus(Refine)`. Text color and role pass down to the
  texts below. `border_dash(.{ .on = a, .off = b })` dashes the border (lengths in layout
  units); a dashed box has no fill (the queue bubble). `.fill_override(rgba)` paints a mixed color in place of the fill token;
  `.snap_fill_origin()` puts the fill on whole logical points. `.paint_inset_y(v)` paints the fill
  and the border `v` in from the top and the bottom, and keeps the layout and hit box (a chip
  inside its line). `.fill_alpha_max(a)` caps the alpha of the painted fill (a faint code tint).
  `.square_bottom()` squares the bottom corners under rounded top ones, and `.join(.curved)` or
  `.join(.flush_left)` curves them into the card under the box (a tab on its strip).
- Behavior: `tag`, `style(StyleId)`, `selected`, `disabled`, `focusable`, `tab_index`,
  `no_tab_stop`, `control(ControlSize)`, `size(ControlSize)`, `semantic`, `accessible_label`,
  `label`, `tooltip`, `tooltip_with`, `overflow_hidden`, `overflow_x_hidden`,
  `overflow_y_hidden`, `overflow_y_scroll`, `cached(key)`.
- Caller scroll: `child_offset(x, y)` moves the children of a clip box by the offset that the
  caller keeps (the queue list, the ask card body). The element keeps no scroll state; for a
  box that owns its offset and takes the wheel, use `overflow_y_scroll`.
- Floating (gpui's `anchored`): `anchored()` takes the box out of the parent's flow and places it
  in window coordinates; `left(x)` and `top(y)` give the offset, `layer(Layer)` the draw order
  (`ymui.layer.Layer`, its z), `pointer_passthrough()` lets the pointer reach the boxes under it.
  `attached()` is the same, placed from the parent's top left.
- Overlays and focus traps: `dismiss_outside()` closes an element on an unhandled press outside
  its last rect or an unhandled unmodified Escape, firing `on_close` when attached and recording
  its `DismissCause` (`outside_press` or `escape`) for `elements.dismissed(ctx, id)` and
  `elements.dismiss_cause(ctx, id)`. `trap()` keeps Tab and Shift+Tab focus inside the element
  while it is open and restores the prior focus when it closes.
- Insets in layout units: `inset_x(v)` and `inset_y(v)` set the side insets of one axis to `v`,
  and `pad_exact(top, right, bottom, left)` sets exact per-side padding in layout units, in place
  of the token padding and the room for the border. `ui_lint` counts `pad_exact` in `ui/app/`
  screens as a raw size; kit components use it where the token scale does not fit.
- Kit looks: `variant`, `primary`, `secondary`, `subtle`, `danger`, `link`, `icon`,
  `trailing_icon`, `icon_size`, `loading`, `spin`, `rotation`. The kit widgets read them.
- Children: `child(Element)`, `children(T, items, row)` with `row: fn (*const T, u32) Element`.

## Ids

- `.id(name)` keys the element by the name in the parent's id scope.
- `.key(number)` keys it by a number of the data (a row's key or index), with no text. A list
  row keyed by its item keeps its id, its focus and its hover when the order changes.
- `.at(@src())` uses the call site, as the begin/end API does. Use it when begin/end code and a
  tree must agree on an id, or when a kit `put` gives its box the id of the caller's `src`
  (`ui/ymui/kit/key_hint.zig:33`).
- `.with_id(id)` takes an id that the caller made first with `ctx.make_id`, to read the input
  before the tree. `.hit(interaction)` then gives the box its state looks from that input; the
  box reads no input itself.
- Otherwise the place among the siblings keys the element.

## Trees with no view

`elements.open(ctx)` returns a `Tree`: a screen part with no listener. It reads its input first
(`with_id`, `hit`) and lowers elements into the open element of the frame.

- `tree.lower(ctx, element)` lowers one part. `tree.lower_id(ctx, element)` also returns the
  root id (for `Context.align_icon_to_capital` and the like).
- `tree.begin(ctx, div)` opens the div with its children and returns an inner `Tree`. The
  caller adds begin/end calls and more `lower` calls, then `inner.end(ctx)` closes the div.
- `elements.open(ctx).begin_and_close(ctx, div)` is `begin`, then `close`: the div stays open
  until `end`, and the code inside builds its own trees and views.
- `tree.begin_free(ctx, div)` is `begin`, then it frees the builders, so a `mount` with
  listeners can run in the box until `end`.
- `tree.close()` ends the builders (use `defer tree.close();`).

A sidebar header reads its input, opens the kit row and adds parts and begin/end buttons
(`ui/app/layouts/sidebar/sidebar.zig:2215-2254`):

```zig
var tree = elements.open(ctx);
defer tree.close();
const look: kit.SideRow.Look = .{ .height = sizes.folder, .hot = hot };
var row = try tree.begin(ctx, kit.SideRow.header(id, hit, look)
    .tag(tag).border(drop_line_border(show_drop)).border_color(.accent));
try row.lower(ctx, kit.Gap.w(@as(f32, @floatFromInt(head.depth)) * sizes.icon_tile));
try row.lower(ctx, kit.SideRow.icon(.oct_folder, sizes.icon_tile, folder_color));
...
if (try kit.IconButton.button(ctx, @src(), .oct_pin, pin_look)) {
...
row.end(ctx);
```

A box that holds a mounted view frees the builders (`ui/app/pages/chat/composer/composer.zig:1260-1262`):

```zig
var tree = elements.open(ctx);
const column = try tree.begin_free(ctx, div().flex_col().tag("composer").w(.grow)
    .h(.{ .fixed = options.height }).justify_end());
```

## How a kit component lowers

A kit component is a function that returns an `Element`.

- A preset div: `CenterRow.new()` is `elements.div().w(.grow).gap(.xs).items_center()`
  (`ui/ymui/kit/center_row.zig:9-11`). It lowers as any div.
- A widget: `KeyHint.new(name)` is `elements.widget(.{ .lower = lower, .data = 0 }).label(name)`
  (`ui/ymui/kit/key_hint.zig:24-27`). At lowering, `lower(ctx, window, id, node)` reads the
  chained values with `window.meta_of(node)` and draws with `element.styled_open`,
  `element.label` and `ctx.close` (`ui/ymui/kit/key_hint.zig:36-55`).
- Data that does not fit the node goes into a frame slot: `window.alloc_slot(T, value)` at
  build, `window.get_slot(T, window.widget_of(node).data)` at lowering
  (`ui/ymui/kit/icon_button.zig:112-138`).
- A widget that reads its own input queues the listeners of its node with
  `components.queue_hit_events(ctx, window, meta, id, hit, fired)`. Its own events (changed,
  picked, closed) go out with `window.queue(listener, detail)`. Its children lower with
  `window.lower(element)`, which returns the root id (an anchor for a popover).
- The begin/end form of the same component opens a tree and lowers the element at the
  caller's call site (`ui/ymui/kit/key_hint.zig:30-34`):

```zig
pub fn put(ctx: *Context, comptime src: SourceLocation, name: []const u8, look: Look) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, new(name).tag(look.tag).disabled(look.disabled).at(src));
}
```

## Memory model

- The `Window` inside the `Context` holds the nodes, listeners and formatted text of one frame
  in arrays that `Context.create` reserves (`elements_max` nodes and listeners,
  `TEXT_BYTES_MAX` text bytes, `VIEWS_MAX` views, `FIRED_MAX` queued calls, `SLOTS_MAX` widget
  slots). `mount` and `open` clear them.
- `Element` is `enum(u32)`: a node index. A method changes the node and returns the same index,
  so a chain copies 4 bytes. Children are a first/next/last index list in the nodes.
- No frame allocates (`elements_test.zig`: "frames after the first allocate nothing"). A full
  array makes the builder return `.none`, on which every method does nothing, and `mount`
  returns `error.ElementsFull` or `error.TextFull`.
- A text keeps the caller's bytes until `mount` returns; the context copies them into the frame text.
- The builders find the window through a thread-local set by `mount` and `open`, so `div()`
  takes no argument. Builders run only inside `render` or an open `Tree`.

## Event model

- `render` builds the tree; then `mount` lowers it in tree order with a fixed stack
  (`DEPTH_MAX`), no recursion.
- An element with a listener, a style or a hover/active look calls `element.interact` with its
  id: the hit test runs on its box from the last layout (`ctx.target_of`) against this frame's
  events (`ctx.frame_events()`), with the capture, the focus and the tab order of the begin/end
  API. Its state look applies in the same frame.
- A fired event queues a call (listener index, `Detail`). After the whole tree is lowered, the
  calls run in order. The second build after `cx.notify()` has no events, so no listener fires
  twice. A `mount` inside an open tree queues no listener call.
- `on_hover` fires when the hover state changes (kept in `ctx.state`). `on_key` makes the
  element a tab stop and takes each key while it holds the focus.
- `overflow_y_scroll` keeps its offset by the element id; the wheel moves it by lines, clamped
  to the content height from the last layout.

## Lowering

| Element | Begin/end call |
|---|---|
| `div` | `ctx.open` with its layout declaration (`div_declaration`) |
| `anchored` | the `floating` of the declaration: attach to the root, offset, z, pointer |
| `attached` | the same `floating`, attached to the parent |
| `div` with `style` | `element.resolve_hover` + `element.styled_open` (the look of a button) |
| `control(size)` | the box rules of a button: height, side padding, centered content |
| `text` | `ctx.text_element` with the inherited color, role, opacity and focus mark |
| margin | a plain box with the margin as padding around the element |
| `overflow_y_scroll` | a clipped box with `child_offset`, and a column for the content |
| `widget` | the component's `lower(ctx, window, id, node)` |

## Old and new code side by side

- Both APIs write into the same frame: `mount` and `open` can run inside an open begin/end box,
  and a `widget` element can call begin/end code inside a tree.
- Screens move one view at a time; a moved view keeps its frame record byte for byte at s1 and
  s2.

## Measurement

`zig build bench_elements -Doptimize=ReleaseFast -- 100 200` (`tools/elements_bench.zig`) draws
one screen piece in both APIs: a column of 200 status-row "Skills (N)" chips, each a compact
subtle button with a label, as `ui/app/layouts/status/status.zig` draws it. Both APIs name each chip by its label
and make the same 401 ids. Each API has its own Context and recorder on a counting allocator; the
counts start after 4 warm-up frames. In one process the APIs take turns, 100 batches of 100
frames each, so a slow spell of the machine hits all of them. The table gives the fastest batch of
5 runs (Apple M-series laptop, other processes running).

| Frame | Best ns/frame | Allocations in 10 000 frames |
|---|---|---|
| begin/end API | 106 352 | 0 |
| element API | 99 245 | 0 |
| element API, build only (no lowering) | 21 696 | 0 |
| empty frame (shared cost) | 18 276 | 0 |

- No allocation on the steady path in either API.
- The element API is about 7 % faster on this piece; each of the 5 runs gives the same order
  (new 5 to 9 % faster on the best batch and on the mean).
- The build of the tree costs about 3.4 µs (17 ns per chip). The lowering wins it back and more:
  - A div goes straight to `ctx.open` with its layout declaration (`div_declaration`), not through
    `element.BoxOptions`, `box_declaration` and `styled_open`.
  - A text goes straight to `ctx.text_element`, not through `element.LabelOptions`.
  - An element named by its position or by a text gets its id from one hash of 8 bytes
    (`Context.make_id_of`), not from the hash of the source location and a key.
- The test "elements: a screen gives the same record as the begin/end API" holds the declarations
  of the direct path equal to the begin/end ones.

Raw output: `.ymir/local/runs/yw_f0ead4c4d6b7f4c5/elements_bench.txt`.
