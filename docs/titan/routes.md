# Routes, layouts and pages

The route is one typed value that says what is on screen. `titan.route`
(`ui/ymui/titan/route/route.zig`) makes the types of one app from its services, its drawing
context and one tree. `ui/ymui/titan/route/notes/` is a small app with each part; its tree is in
`notes/routes.zig`. The tree of ymir is in `ui/app/routes.zig`. Its window layout still draws the
old screens through `ui/app/legacy.zig`; a screen leaves that file when it becomes a page.

## The four nodes

- A layout draws a frame and calls `cx.outlet()`. It stays while the page in it changes.
- A page is what the route names.
- A panel stands beside the page, in the layout that draws it with `cx.panel(...)`.
- An overlay is above all pages. The page below stays as it is.

One file is one node. Its line in the tree gives its name, its file and its limits:

```zig
pub const app = route.App(Services, titan.Context,
    .layout(.window, @import("window.zig"), .{ .contexts = 1 }, &.{
        .page(.home, @import("home.zig"), .{}),
        .page(.note, @import("note.zig"), .{ .contexts = 4 }),
    }));
```

## Identity

The parameters of a node and of the layouts above it are its key. Another key is another instance
with its own state. Nothing is copied when the route changes, so nothing can be forgotten.

Each instance has its own id scope (`Context.open_scope`). Thus two instances of one file do not
share focus, scroll, animation or a value of `use_state`, although they draw on the same source
lines.

## Life of a page

A page starts from the defaults of its fields. When you leave it, it stays in memory. Over
`contexts`, the page that was not used for the longest time writes its saved value and goes away.
Over `loaded`, only its data goes away. A page that must stay says so with `pinned`.

- `saved` names the fields that return: `pub const saved = .{ .draft, .scroll };`. For another
  form, write `Saved`, `save` and `restore`.
- If each place of a node holds a pinned page, the router refuses the next route and stays where it
  is: `router.refused` is true. Ask `router.has_place` before you start work for a new page.
- `cx.panel` gives `error.NoPlace` when each place of the panel is in use. The layout can say why. A
  full drawing context has its own error names.
- `deinit` runs when the page goes away. `d.services` can close what the page owns there, `d.params`
  names the page and `d.gpa` frees its lists. The page keeps no pointer to a service.
- `rekey` gives a page a new identity. A page of the new key that only a hover prepared gives way.
  One that was on screen does not: `error.KeyInUse`.

## Data

`load` runs again when a parameter or a value of `Depends` changes. It asks a service with its
ticket and returns null until the answer is there. A late answer has an old ticket and is dropped.
While new data loads, the old data stays on screen. If the load fails, `cx.stale` has the error.
With no old data, the nearest `failed` at or above the page is drawn. A page that failed loads again
when it returns to the screen.

A node with `needs` waits until each layout in it has data, also when the node has no `load`.

`router.deliver` gives an event to `receive`, which changes `r.data` with the memory `r.arena`:

- While a load runs, the event waits. When the load ends, each event goes to the data one time, in
  order: to the new data, or to the old data if the load failed or stopped.
- Before another load starts, the events go to the old data. The new answer has them already. Thus a
  service must read its present state when a load begins.
- With more than `EVENTS_KEPT_MAX` events, or if `receive` gives an error, the load runs again.
- With no data and no load, `deliver` returns false. The next load reads the present state.
- `receive` changes `r.data` only, not a field of the page and not a service. An event that waits is
  dropped when its page goes away or when there is no data for it; the next load has its effect in
  `Data`, and nowhere else.
- The memory of `r.arena` lives until a later load answers. It grows with each event that allocates.
  Do not use it for a long stream.

## Who owns what

- A page: what the user did in it.
- A layout: what all pages below it share.
- A service: data of the host and calls. A service knows no page.
- A control: hover, animation, an open menu.

## Run the router

```zig
var router: app.Router = try .init(gpa, &services, .home);
defer router.deinit();
// In each frame:
router.step();
try router.draw(ctx);
```

- `step` takes the requests of `cx.nav` and moves the loads. A page never changes the route while it
  is drawn.
- `pending` says that the app must draw one more frame: a request waits, the screen is older than
  its data, a page on screen must load again, or a panel gets its place in the next frame. A page
  off screen does not count. For the answer of a load, the service wakes the app.
- The services must live longer than the router: it calls them for the last time in `deinit`.
- `write_state` gives the route and the saved values as text. `read_state` takes them before the
  first `step`; it drops a record that it does not know and refuses text that it cannot read.
- Over `STATE_BYTES_MAX`, `write_state` writes nothing and gives `error.StateTooLarge`: keep the
  file that you have. A value with a float that is not finite loses its own record only.
- `HISTORY_MAX`, `OVERLAYS_MAX`, `NODES_MAX`, `EVENTS_KEPT_MAX` and `STATE_BYTES_MAX` are the limits
  of the router.

## Tests

`route.test_kit.check_pages` tests each node of the tree: change, leave, return, compare. A new page
is in it with no test code.

The compiler refuses a wrong tree or page and gives the line to write.
`zig build route_errors -Dui=both` compiles each mistake in `route/wrong_pages.zig` and compares the
message with `route/wrong_pages.zon`. A new rule in `route/check.zig` gets a case in both.
