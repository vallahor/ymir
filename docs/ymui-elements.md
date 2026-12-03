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
  `focusable`, `tab_index`, `control(ControlSize)`, `semantic`, `accessible_label`, `label`,
  `overflow_hidden`, `overflow_x_hidden`, `overflow_y_hidden`, `overflow_y_scroll`.
- Children: `child(Element)`, `children(T, items, row)` with `row: fn (*const T, u32) Element`.
- Events: `on_click`, `on_hover`, `on_key` take a `Listener` from `cx.listener(f)`, with
  `f: fn (*V, *Cx(V)) void`. `cx.event()` gives the `Detail` (click modifiers, hover state, key).
- Roots: `elements.mount(ctx, V, view, render)` lowers into the open element (a whole screen, or
  a part inside a begin/end box). `elements.Root(V){ .view = &v }` is a build for
  `renderer.run_frame` and `Testing.settle`.
- Trees with no view: `var tree = elements.open(ctx); defer tree.close();`, then
  `tree.lower(ctx, element)` for each part (`lower_id` also gives the root id). The caller reads
  the input first and gives it to the box: `div().with_id(id).hit(hit)` takes the state looks
  from `hit` and reads no input. `tree.begin(ctx, box)` keeps a box open after its children, for
  begin/end calls (a close button) and more `lower` calls; `end(ctx)` closes it.
- Ids: `.id(name)`, `.key(number)` (a row's key or index, no text) and `.with_id(id)`. A list
  row keyed by its item keeps its id, its focus and its hover when the order changes.
- Paint: `.fill_override(rgba)` paints a mixed color in place of the fill token;
  `.snap_fill_origin()` puts the fill on whole logical points.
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

## Components

`ui/ymui/components.zig` (exported as `ymui.components`) provides the gpui-kit component layer on
top of `ymui.elements`. Every constructor returns `Element`, so components chain with layout,
paint, tooltip and event methods and pass straight to `div().child(...)` with no conversion. Each
component wraps the existing `ymui` widget logic and Targino tokens, keeping the drawn result of
the existing widget.

### Example

```zig
const ui = ymui.components;

pub fn render(chat: *Chat, window: *elements.Window, cx: *Cx) elements.Element {
    _ = window;
    return elements.div().flex().flex_col().size_full().gap(.sm).p(.lg)
        .child(ui.Label.new("Conversation").text_role(.h2))
        .child(
            ui.Button.new("add-message")
                .label("Add message")
                .icon(.plus)
                .size(.md)
                .style(.filled)
                .on_click(cx.listener(Chat.add)),
        );
}
```

### Sizes, styles and states

- Sizes (`metrics.ControlSize`): `.compact` (`.xs`, 18 px), `.default` (`.sm`, 22 px), `.medium`
  (`.md`, 28 px), `.large` (`.lg`, 32 px) at scale 1; one line in cells.
- Button styles (`style.StyleId` / `buttons.Variant`): `.tinted` (`primary`), `.filled`
  (`secondary`, default), `.subtle`, `.danger`, `.icon`, `.link`.
- States covered across the kit: rest, hover, press (active), focus (ring after Tab only),
  disabled (no events, no tab stop), loading (spinner replaces leading icon; inert; danger keeps
  its resting tint), selected (`on`).

### Catalog

| Component | Entry points | Wraps | Key methods & events |
|---|---|---|---|
| `Button` | `Button.new(id)` | `buttons.button` | `.label`, `.icon`, `.trailing_icon`, `.size`, `.style` / `.variant` / `.primary` / `.secondary` / `.subtle` / `.danger` / `.link`, `.loading`, `.selected`, `.disabled`, `.w_full`, `.tooltip` / `.tooltip_with`, `.on_click` |
| `Label` | `Label.new(text)`, `Label.styled(text, opts)`, `Label.h1`/`h2`/`h3`/`small`/`mono`/`bold`/`muted` | `element.label`, `styled_label.label` | `.text_role`, `.type_style`, `.text_color`, `.italic`, `.underline`, `.strike`, `.wrap`, `.whitespace_nowrap`, `.opacity`; `styled` adds `secondary`, `matches`, `masked`, `layout` (`fit`/`wrap`/`truncate`), `alignment` |
| `Icon` | `Icon.new(icon)` | `element.label` (`.icon`) | `.size`, `.icon_size`, `.text_color`, `.spin`, `.rotation`, `.opacity` |
| `IconButton` | `IconButton.new(id, icon)`, `IconButton.fixed(id, icon, px)` | `buttons.icon_only`, `tooltip.Tooltip` | `.size`, `.style` / `.variant`, `.icon_size`, `.accessible_label`, `.tooltip` / `.tooltip_with`, `.selected`, `.disabled`, `.loading`, `.spin`, `.on_click` |
| `Input` | `Input.new(id, &buffer, opts)` | `text_input.text_input` | `text_input.InputOptions` (placeholder, password, clear_button, multiline, invalid, read_only, disabled), `.w_full`, `.disabled`, `.on_change` (`Detail.changed`), `.on_submit` (`Detail.submitted`) |
| `List` & `ListItem` | `List.new(id)`, `List.virtual(id, &selected, count, opts, row)`, `ListItem.new(id)`, `ListItem.menu(id, label, hint)` | `list.list_begin`/`list_end`, `component.list_item`/`menu_item` | `.label`, `.icon`, `.selected`, `.disabled`, `.on_click`, `.on_change`, `.on_pick` (`Detail.picked`) |
| `Popover` & `Menu` | `Popover.new().width(w).element(id, &open, trigger)`, `Menu.new(id, &open, trigger, items, opts)` | `popover.Popover`, `menu.menu` | `.child(...)` (popover body), `.disabled`, `.on_pick` (`Detail.picked`), `.on_close` (`Detail.closed`) |
| `Tabs` | `Tabs.new(&selected, labels).element()`, `Tabs.panel(selected, index)` | `kit/tabs.zig` `show`, `panel_begin`/`panel_end` | `.variant(.underline / .pill)`, `.disabled_items`, `.closable_items`, `.content`, `.menus`, `.size`, `.disabled`, `.on_change` (`Detail.picked`), `.on_close` (`Detail.closed`) |

### Per-frame storage

Component widget slots live in a bounded per-frame store (`SLOTS_MAX = 512`) reset automatically
on every `Window.reset()`. No frame allocates after `Context.create`; exceeding `SLOTS_MAX` marks
the window with `error.ElementsFull` and returns `.none`.

## Measurement

`zig build bench_elements -Doptimize=ReleaseFast -- 100 200` (`tools/elements_bench.zig`) draws
one screen piece in both APIs: a column of 200 status-row "Skills (N)" chips, each a compact
subtle button with a label, as `ui/app/status.zig` draws it. Both APIs name each chip by its label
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
  - A div goes straight to `ctx.open` with its Clay declaration (`div_declaration`), not through
    `element.BoxOptions`, `box_declaration` and `styled_open`.
  - A text goes straight to `ctx.text_element`, not through `element.LabelOptions`.
  - An element named by its position or by a text gets its id from one hash of 8 bytes
    (`Context.make_id_of`), not from the hash of the source location and a key.
- The test "elements: a screen gives the same record as the begin/end API" holds the declarations
  of the direct path equal to the begin/end ones.

Raw output: `.ymir/local/runs/yw_f0ead4c4d6b7f4c5/elements_bench.txt`.
