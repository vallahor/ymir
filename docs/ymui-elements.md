# ymui elements

`ui/ymui/elements.zig` (exported as `ymui.elements`) builds a screen as a tree of element values
with chained methods, in the style of gpui (`div()`, `child`, `on_click(cx.listener(...))`,
`cx.notify()`). The tree lowers to the same Clay declarations and render commands as the
begin/end API, so both APIs give the same frame record for the same screen
(`elements_test.zig`: "a screen gives the same record as the begin/end API").

## API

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

- Builders: `div()`, `text(bytes)`, `cx.fmt(format, args)`, `widget(Widget)`.
- Layout: `flex`, `flex_row`, `flex_col`, `flex_1`, `size_full`, `w_full`, `h_full`, `w`/`h`
  (`Sizing`), `min_w`/`max_w`/`min_h`/`max_h`, `gap`, `p`/`px`/`py`/`pt`/`pb`/`pl`/`pr`,
  `m`/`mx`/`my`/`mt`/`mb`/`ml`/`mr` (`Space` tokens), `items_*`, `justify_*`.
- Paint (theme tokens): `bg`, `border`, `border_1`, `border_color`, `rounded`, `text_color`,
  `text_role`, `text_sm`, `font_bold`, `whitespace_nowrap`, `hover(Refine)`, `active(Refine)`.
  Text color and role pass down to the texts below.
- Behavior: `id(name)`, `at(@src())`, `tag`, `style(StyleId)`, `selected`, `disabled`,
  `focusable`, `tab_index`, `control(ButtonSize)`, `semantic`, `accessible_label`, `label`,
  `overflow_hidden`, `overflow_x_hidden`, `overflow_y_hidden`, `overflow_y_scroll`.
- Children: `child(Element)`, `children(T, items, row)` with `row: fn (*const T, u32) Element`.
- Events: `on_click`, `on_hover`, `on_key` take a `Listener` from `cx.listener(f)`, with
  `f: fn (*V, *Cx(V)) void`. `cx.event()` gives the `Detail` (click modifiers, hover state, key).
- Roots: `elements.mount(ctx, V, view, render)` lowers into the open element (a whole screen, or
  a part inside a begin/end box). `elements.Root(V){ .view = &v }` is a build for
  `renderer.run_frame` and `Testing.settle`.
- Components are functions that return a preset element: `Button.new("id")` is
  `div().id("id").style(.subtle).focusable().control(.medium).semantic(.button)`.

## Memory model

- The `Window` inside the `Context` holds the nodes, listeners and formatted text of one frame
  in arrays that `Context.create` reserves (`elements_max` nodes and listeners,
  `TEXT_BYTES_MAX` text bytes, `VIEWS_MAX` views, `FIRED_MAX` queued calls). `mount` clears them.
- `Element` is `enum(u32)`: a node index. A method changes the node and returns the same index,
  so a chain copies 4 bytes. Children are a first/next/last index list in the nodes.
- No frame allocates (`elements_test.zig`: "frames after the first allocate nothing"). A full
  array makes the builder return `.none`, on which every method does nothing, and `mount`
  returns `error.ElementsFull` or `error.TextFull`.
- A text keeps the caller's bytes until `mount` returns; Clay copies them into the frame text.
- The builders find the window through a thread-local set by `mount`, so `div()` takes no
  argument. Builders run only inside `render`.

## Event model

- `render` builds the tree; then `mount` lowers it in tree order with a fixed stack
  (`DEPTH_MAX`), no recursion.
- An element with a listener, a style or a hover/active look calls `element.interact` with its
  id: the hit test runs on its box from the last layout (`ctx.target_of`) against this frame's events
  (`ctx.frame_events()`), with the capture, the focus and the tab order of the begin/end API.
  Its state look applies in the same frame.
- A fired event queues a call (listener index, `Detail`). After the whole tree is lowered, the
  calls run in order. `cx.notify()` sets `Context.redo_frame`: `run_frame` builds the frame again
  at once with no input, so the painted frame shows the change. The second build has no events,
  so no listener fires twice.
- `on_hover` fires when the hover state changes (kept in `ctx.state`). `on_key` makes the
  element a tab stop and takes each key while it holds the focus.
- `overflow_y_scroll` keeps its offset by the element id; the wheel moves it by lines, clamped
  to the content height from the last layout.

## Lowering

| Element | Begin/end call |
|---|---|
| `div` | `element.box_open` with the `BoxOptions` from its methods |
| `div` with `style` | `element.resolve_hover` + `element.styled_open` (the look of `element.button`) |
| `control(size)` | the box rules of `element.button`: height, side padding, centered content |
| `text` | `element.label` with the inherited color, role, opacity and focus mark |
| margin | a plain box with the margin as padding around the element |
| `overflow_y_scroll` | a clipped box with `child_offset`, and a column for the content |
| `widget` | the component's `lower(ctx, window, id, node)` |

Ids: `id(name)` keys the element by the name in the parent's id scope; `at(@src())` uses the
call site; otherwise the place among the siblings keys it.

## Old and new code side by side

- Both APIs write into the same frame: `mount` can run inside an open begin/end box, and a
  `widget` element can call begin/end widgets inside a tree.
- A component wraps a begin/end widget as a `Widget { lower, data }`. Its children lower with
  `window.lower(element)`, which returns the root id (an anchor for a popover). Its own events
  (changed, picked, closed) take a listener slot from `elements.add_listener` and go out with
  `window.queue(listener, detail)`.
- Screens move one view at a time; a moved view keeps its golden record byte for byte.

## Measurement

`zig build bench_elements -Doptimize=ReleaseFast -- 8000 200` (`tools/elements_bench.zig`) draws one
screen piece in both APIs: a column of 200 status-row "Skills (N)" chips, each a compact subtle
button with a label, as `ui/app/status.zig` draws it. Both APIs name each chip by its label. The
Context and the recorder run on a counting allocator; the counts start after 4 warm-up frames.
Five rounds alternate the APIs; the table gives the fastest round of each (Apple M-series laptop,
other processes running, so single rounds vary by up to 30 %).

| Frame | ns/frame | Allocations per frame |
|---|---|---|
| begin/end API | 92 496 | 0 |
| element API | 103 472 | 0 |
| element API, build only (no lowering) | 19 167 | 0 |
| empty frame (shared cost) | 15 667 | 0 |

- No allocation on the steady path in either API.
- The element API costs about 12 % more on this piece (about 55 ns per element). The build of the
  tree costs about 3.5 µs (9 ns per element); the rest is the lowering.
- The text children name their position in the column of their source location, not in a number
  key: one hash input less per text. This took the gap from about 15 % to 12 %.
- Goal 1 (equal or better frame time) is not met yet. A profile (`sample`) shows the extra time in
  `open_div`, `box_options` and the node reads of `lower_tree`; the next step is a smaller `Node`
  and options built in place.

Raw output: `.ymir/local/runs/yw_f0ead4c4d6b7f4c5/elements_bench.txt`.
