# Routes, layouts and pages

The route is one typed value that says what is on screen. `titan.route`
(`ui/ymui/titan/route/route.zig`) makes the types of one app from its services, its drawing
context and one tree. `ui/ymui/titan/route/notes/` is a small app with each part; its tree is in
`notes/routes.zig`. The screens of `ui/app/` do not use a route tree yet.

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
share focus, scroll or animation, although they draw on the same source lines.

## Life of a page

A page starts from the defaults of its fields. When you leave it, it stays in memory. Over
`contexts`, the page that was not used for the longest time writes its saved value and goes away.
Over `loaded`, only its data goes away. A page that must stay says so with `pinned`.

- `saved` names the fields that return: `pub const saved = .{ .draft, .scroll };`. For another
  form, write `Saved`, `save` and `restore`.
- If each place of a node holds a pinned page, the router refuses the next route and stays where it
  is: `router.refused` is true. Ask `router.has_place` before you start work for a new page.

## Data

`load` runs again when a parameter or a value of `Depends` changes. It asks a service with its
ticket and returns null until the answer is there. A late answer has an old ticket and is dropped.
While new data loads, the old data stays on screen. If the load fails, `cx.stale` has the error.
With no old data, the nearest `failed` at or above the page is drawn.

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
  is drawn. `pending` says that one more frame is needed.
- `write_state` gives the route and the saved values as text. `read_state` takes them before the
  first `step`; it drops a record that it does not know and refuses text that it cannot read.
- `HISTORY_MAX`, `OVERLAYS_MAX`, `NODES_MAX` and `STATE_BYTES_MAX` are the limits of the router.

## Tests

`route.test_kit.check_pages` tests each node of the tree: change, leave, return, compare. A new page
is in it with no test code.

The compiler refuses a wrong tree or page and gives the line to write. `zig build route_errors`
compiles each mistake in `route/wrong_pages.zig` and compares the message with
`route/wrong_pages.zon`. A new rule in `route/check.zig` gets a case in both.
