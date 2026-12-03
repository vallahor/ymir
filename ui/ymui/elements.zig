//! Elements as values: a screen builds a tree of elements with chained methods, then the tree
//! lowers to the same Clay declarations and render commands as the begin/end API. The API
//! follows the element builders of gpui (https://github.com/gpui-ce/gpui-ce,
//! crates/gpui/src/elements/div.rs and crates/gpui/src/styled.rs): `div()`, `child`, `children`,
//! the Tailwind-like layout and paint methods, `on_click` with `cx.listener`, `cx.notify`.
//!
//! Memory: the nodes, the listeners and the formatted text of one frame live in fixed arrays of
//! the `Window` inside the ymui Context, taken at `Context.create`. An `Element` is a `u32`
//! index into them; a method changes the node and returns the same index, so chains copy four
//! bytes. A frame allocates nothing. A full array gives `.none` to the builder (its methods do
//! nothing) and `mount` returns the error.
//!
//! Events: `mount` builds the tree, then lowers it in tree order. Each element with a listener
//! or a state look reads this frame's events against its box from the last layout (the same
//! `element.interact` as the begin/end API) and queues its listeners. The queued listeners run
//! after the lowering, before `mount` returns; a listener that calls `cx.notify()` asks the
//! renderer to build the frame again at once (`Context.redo_frame`), so the painted frame shows
//! the change.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const event_file = @import("event.zig");
const id_file = @import("id.zig");
const clay = @import("clay.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const style_file = @import("style.zig");
const scroll = @import("scroll.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

pub const Space = metrics.Space;
pub const Radius = metrics.Radius;
pub const BorderKind = metrics.BorderKind;
pub const TextRole = metrics.TextRole;
pub const ColorToken = command.ColorToken;
pub const StyleId = style_file.StyleId;
pub const Sizing = element.Sizing;
pub const ButtonSize = element.ButtonSize;
pub const Semantic = command.Semantic;

/// The views (entities) that one `mount` can reach from its listeners.
pub const VIEWS_MAX = 64;
/// The listener calls that one `mount` can queue.
pub const FIRED_MAX = 256;
/// The nesting of elements in one tree.
pub const DEPTH_MAX = 64;
/// The formatted text of one frame (`fmt`).
pub const TEXT_BYTES_MAX = 64 * 1024;

/// A node of the frame's tree; `.none` is the result of a builder after a full array.
pub const Element = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    // Layout. Clay lays out every box as a flex box; `flex` keeps the gpui spelling.
    pub fn flex(e: Element) Element {
        return e;
    }
    pub fn flex_row(e: Element) Element {
        if (node_of(e)) |n| n.direction = .row;
        return e;
    }
    pub fn flex_col(e: Element) Element {
        if (node_of(e)) |n| n.direction = .column;
        return e;
    }
    /// Takes the space left on the main axis of its parent.
    pub fn flex_1(e: Element) Element {
        if (node_of(e)) |n| n.flags.grow_main = true;
        return e;
    }
    pub fn size_full(e: Element) Element {
        return e.w_full().h_full();
    }
    pub fn w_full(e: Element) Element {
        return e.w(.grow);
    }
    pub fn h_full(e: Element) Element {
        return e.h(.grow);
    }
    pub fn w(e: Element, sizing: Sizing) Element {
        if (node_of(e)) |n| n.width = sizing;
        return e;
    }
    pub fn h(e: Element, sizing: Sizing) Element {
        if (node_of(e)) |n| n.height = sizing;
        return e;
    }
    pub fn min_w(e: Element, value: f32) Element {
        if (node_of(e)) |n| n.width_min = value;
        return e;
    }
    pub fn max_w(e: Element, value: f32) Element {
        if (node_of(e)) |n| n.width_max = value;
        return e;
    }
    pub fn min_h(e: Element, value: f32) Element {
        if (node_of(e)) |n| n.height_min = value;
        return e;
    }
    pub fn max_h(e: Element, value: f32) Element {
        if (node_of(e)) |n| n.height_max = value;
        return e;
    }
    pub fn gap(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.gap = space;
        return e;
    }
    pub fn p(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.padding = .all(space);
        return e;
    }
    pub fn px(e: Element, space: Space) Element {
        if (node_of(e)) |n| {
            n.padding.left = space;
            n.padding.right = space;
        }
        return e;
    }
    pub fn py(e: Element, space: Space) Element {
        if (node_of(e)) |n| {
            n.padding.top = space;
            n.padding.bottom = space;
        }
        return e;
    }
    pub fn pt(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.padding.top = space;
        return e;
    }
    pub fn pb(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.padding.bottom = space;
        return e;
    }
    pub fn pl(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.padding.left = space;
        return e;
    }
    pub fn pr(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.padding.right = space;
        return e;
    }
    /// Clay has no margin: a margin lowers to a plain box around the element with this padding.
    pub fn m(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.margin = .all(space);
        return e;
    }
    pub fn mx(e: Element, space: Space) Element {
        if (node_of(e)) |n| {
            n.margin.left = space;
            n.margin.right = space;
        }
        return e;
    }
    pub fn my(e: Element, space: Space) Element {
        if (node_of(e)) |n| {
            n.margin.top = space;
            n.margin.bottom = space;
        }
        return e;
    }
    pub fn mt(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.margin.top = space;
        return e;
    }
    pub fn mb(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.margin.bottom = space;
        return e;
    }
    pub fn ml(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.margin.left = space;
        return e;
    }
    pub fn mr(e: Element, space: Space) Element {
        if (node_of(e)) |n| n.margin.right = space;
        return e;
    }
    /// The alignment of the children on the cross axis.
    pub fn items_start(e: Element) Element {
        if (node_of(e)) |n| n.items = .start;
        return e;
    }
    pub fn items_center(e: Element) Element {
        if (node_of(e)) |n| n.items = .center;
        return e;
    }
    pub fn items_end(e: Element) Element {
        if (node_of(e)) |n| n.items = .end;
        return e;
    }
    /// The alignment of the children on the main axis.
    pub fn justify_start(e: Element) Element {
        if (node_of(e)) |n| n.justify = .start;
        return e;
    }
    pub fn justify_center(e: Element) Element {
        if (node_of(e)) |n| n.justify = .center;
        return e;
    }
    pub fn justify_end(e: Element) Element {
        if (node_of(e)) |n| n.justify = .end;
        return e;
    }
    pub fn overflow_hidden(e: Element) Element {
        if (node_of(e)) |n| {
            n.flags.clip_x = true;
            n.flags.clip_y = true;
        }
        return e;
    }
    pub fn overflow_x_hidden(e: Element) Element {
        if (node_of(e)) |n| n.flags.clip_x = true;
        return e;
    }
    pub fn overflow_y_hidden(e: Element) Element {
        if (node_of(e)) |n| n.flags.clip_y = true;
        return e;
    }
    /// A vertical scroll view: the wheel moves the children, the offset is kept by the id.
    pub fn overflow_y_scroll(e: Element) Element {
        if (node_of(e)) |n| n.flags.scroll_y = true;
        return e;
    }

    // Paint, from theme tokens.
    pub fn bg(e: Element, token: ColorToken) Element {
        if (node_of(e)) |n| n.bg = token;
        return e;
    }
    pub fn border(e: Element, kind: BorderKind) Element {
        if (node_of(e)) |n| n.border = kind;
        return e;
    }
    pub fn border_1(e: Element) Element {
        return e.border(.thin);
    }
    pub fn border_color(e: Element, token: ColorToken) Element {
        if (node_of(e)) |n| n.border_color = token;
        return e;
    }
    pub fn rounded(e: Element, radius: Radius) Element {
        if (node_of(e)) |n| n.radius = radius;
        return e;
    }
    /// The color of the texts in the element; the children inherit it.
    pub fn text_color(e: Element, token: ColorToken) Element {
        if (node_of(e)) |n| n.text_color = token;
        return e;
    }
    /// The role (font) of the texts in the element; the children inherit it.
    pub fn text_role(e: Element, role: TextRole) Element {
        if (node_of(e)) |n| {
            n.role = role;
            n.flags.role_set = true;
        }
        return e;
    }
    pub fn text_sm(e: Element) Element {
        return e.text_role(.small);
    }
    pub fn font_bold(e: Element) Element {
        return e.text_role(.bold);
    }
    /// A text that does not wrap.
    pub fn whitespace_nowrap(e: Element) Element {
        if (node_of(e)) |n| n.wrap = .none;
        return e;
    }
    /// The tokens under the pointer; `.none` keeps the resting token.
    pub fn hover(e: Element, refine: Refine) Element {
        if (node_of(e)) |n| n.hover = refine;
        return e;
    }
    /// The tokens while the left button is down on the element.
    pub fn active(e: Element, refine: Refine) Element {
        if (node_of(e)) |n| n.active = refine;
        return e;
    }

    // Behavior.
    /// A stable id from a name in the parent's id scope; also the scope of the children.
    pub fn id(e: Element, name: []const u8) Element {
        if (node_of(e)) |n| n.name = .{ .text = name };
        return e;
    }
    /// The id of the call site, as the begin/end API makes it (`@src()`).
    pub fn at(e: Element, comptime src: SourceLocation) Element {
        if (node_of(e)) |n| n.name = .{ .src = &struct {
            const location = src;
        }.location };
        return e;
    }
    /// The test tag (G9): tests find the element by it.
    pub fn tag(e: Element, name: []const u8) Element {
        if (node_of(e)) |n| n.tag = name;
        return e;
    }
    /// The theme's style for the states of the element (hover, press, focus, selected).
    pub fn style(e: Element, style_id: StyleId) Element {
        if (node_of(e)) |n| {
            n.style = style_id;
            n.flags.styled = true;
        }
        return e;
    }
    pub fn selected(e: Element, on: bool) Element {
        if (node_of(e)) |n| n.flags.selected = on;
        return e;
    }
    pub fn disabled(e: Element, off: bool) Element {
        if (node_of(e)) |n| n.flags.disabled = off;
        return e;
    }
    /// Tab reaches the element; Enter and Space click it.
    pub fn focusable(e: Element) Element {
        if (node_of(e)) |n| n.flags.focusable = true;
        return e;
    }
    pub fn tab_index(e: Element, index: u16) Element {
        if (node_of(e)) |n| n.tab_index = index;
        return e;
    }
    /// The box rules of a button of `size`: its height, its side padding in the frame's unit,
    /// centered content.
    pub fn control(e: Element, size: ButtonSize) Element {
        if (node_of(e)) |n| {
            n.control = size;
            n.flags.control = true;
        }
        return e;
    }
    pub fn semantic(e: Element, value: Semantic) Element {
        if (node_of(e)) |n| n.semantic = value;
        return e;
    }
    pub fn accessible_label(e: Element, bytes: []const u8) Element {
        if (node_of(e)) |n| n.label = bytes;
        return e;
    }
    /// A one-line text child; also the accessible label of the element.
    pub fn label(e: Element, bytes: []const u8) Element {
        const window = window_now();
        const one_line = window.add_node(.{ .kind = .text, .bytes = bytes, .wrap = .none });
        if (e != .none) window.nodes.items[@backingInt(e)].label = bytes;
        return e.child(one_line);
    }
    pub fn on_click(e: Element, listener: Listener) Element {
        if (node_of(e)) |n| n.click = add_listener(listener);
        return e;
    }
    /// Called with `cx.event().hover` when the pointer enters or leaves the element.
    pub fn on_hover(e: Element, listener: Listener) Element {
        if (node_of(e)) |n| n.hover_listener = add_listener(listener);
        return e;
    }
    /// Called with `cx.event().key` for each key while the element holds the focus.
    pub fn on_key(e: Element, listener: Listener) Element {
        if (node_of(e)) |n| {
            n.key = add_listener(listener);
            n.flags.focusable = true;
        }
        return e;
    }

    // Children.
    pub fn child(e: Element, item: Element) Element {
        if (e == .none or item == .none) return e;
        // One window lookup for the three nodes: the builders run once per element.
        const nodes = window_now().nodes.items;
        const parent = &nodes[@backingInt(e)];
        const added = &nodes[@backingInt(item)];
        assert(!added.flags.attached);
        assert(parent.kind == .div);
        added.flags.attached = true;
        if (parent.last == .none) {
            parent.first = item;
        } else {
            nodes[@backingInt(parent.last)].next = item;
        }
        parent.last = item;
        return e;
    }
    /// One child per item, from `row(item, index)`.
    pub fn children(
        e: Element,
        comptime T: type,
        items: []const T,
        comptime row: fn (item: *const T, index: u32) Element,
    ) Element {
        assert(items.len <= std.math.maxInt(u32));
        for (items, 0..) |*item, index| _ = e.child(row(item, @intCast(index)));
        return e;
    }
};

/// The tokens that a state changes; `.none` keeps the token under it.
pub const Refine = struct {
    bg: ColorToken = .none,
    text: ColorToken = .none,
    border: ColorToken = .none,
};

/// What a listener is called for.
pub const Detail = union(enum) {
    none,
    click: event_file.Modifiers,
    hover: bool,
    key: event_file.Key,
};

pub const ViewIndex = enum(u16) { _ };
pub const ListenerIndex = enum(u32) { none = std.math.maxInt(u32), _ };

/// An element that lowers itself: a component around a begin/end widget. `lower` opens and
/// closes its own Clay elements under `id`; `data` is an index into a per-frame slot that the
/// component owns. Its children (`child`) lower with `Window.lower`.
pub const Widget = struct {
    lower: *const fn (ctx: *Context, window: *Window, id: Id, node: Element) Error!void,
    data: u32,
};

/// A function of a view type with the view's index in this frame: no closure, no heap.
pub const Listener = struct {
    call: *const fn (window: *Window, view: ViewIndex, detail: Detail) void,
    view: ViewIndex,
};

/// The context of a view's render and listeners (gpui's `Context<T>`).
pub fn Cx(comptime V: type) type {
    return struct {
        const Self = @This();

        window: *Window,
        view_index: ViewIndex,
        detail: Detail = .none,

        /// A listener that calls `f` on this view.
        pub fn listener(cx: *const Self, comptime f: fn (view: *V, cx: *Self) void) Listener {
            const Thunk = struct {
                fn call(window: *Window, index: ViewIndex, detail: Detail) void {
                    var inner: Self = .{ .window = window, .view_index = index, .detail = detail };
                    f(window.view_of(V, index), &inner);
                }
            };
            return .{ .call = Thunk.call, .view = cx.view_index };
        }

        /// The view changed: the frame is built again before it is painted.
        pub fn notify(cx: *Self) void {
            cx.window.notified = true;
            cx.window.context().redo_frame(@src());
        }

        /// What the running listener was called for; `.none` during render.
        pub fn event(cx: *const Self) Detail {
            return cx.detail;
        }

        pub fn view(cx: *const Self) *V {
            return cx.window.view_of(V, cx.view_index);
        }

        // TODO: `args` is a format tuple as `std.Io.Writer.print` takes it; no typed form exists.
        pub fn fmt(cx: *const Self, comptime format: []const u8, args: anytype) Element {
            _ = cx;
            return fmt_text(format, args);
        }
    };
}

const Direction = element.Direction;
const Align = element.Align;

const Edges = struct {
    left: Space = .none,
    right: Space = .none,
    top: Space = .none,
    bottom: Space = .none,

    fn all(space: Space) Edges {
        return .{ .left = space, .right = space, .top = space, .bottom = space };
    }

    fn any(edges: Edges) bool {
        return edges.left != .none or edges.right != .none or edges.top != .none or
            edges.bottom != .none;
    }
};

const Name = union(enum) {
    /// The place among its siblings.
    position,
    text: []const u8,
    src: *const SourceLocation,
};

const Flags = packed struct(u16) {
    attached: bool = false,
    grow_main: bool = false,
    clip_x: bool = false,
    clip_y: bool = false,
    scroll_y: bool = false,
    role_set: bool = false,
    styled: bool = false,
    selected: bool = false,
    disabled: bool = false,
    focusable: bool = false,
    control: bool = false,
    _padding: u5 = 0,
};

const Kind = enum(u8) { div, text, widget };

/// One element. The slices point at the caller's bytes or the window's text; they are read
/// during the lowering of the same `mount`.
const Node = struct {
    kind: Kind,
    flags: Flags = .{},
    direction: Direction = .row,
    justify: Align = .start,
    items: Align = .start,
    gap: Space = .none,
    padding: Edges = .{},
    margin: Edges = .{},
    width: Sizing = .fit,
    height: Sizing = .fit,
    width_min: f32 = 0,
    width_max: f32 = 0,
    height_min: f32 = 0,
    height_max: f32 = 0,
    bg: ColorToken = .none,
    border: BorderKind = .none,
    border_color: ColorToken = .border,
    radius: Radius = .none,
    text_color: ColorToken = .none,
    role: TextRole = .ui,
    wrap: element.Wrap = .words,
    hover: Refine = .{},
    active: Refine = .{},
    style: StyleId = .subtle,
    control: ButtonSize = .medium,
    semantic: Semantic = .none,
    tab_index: u16 = 0,
    name: Name = .position,
    tag: []const u8 = "",
    label: []const u8 = "",
    bytes: []const u8 = "",
    first: Element = .none,
    last: Element = .none,
    next: Element = .none,
    click: ListenerIndex = .none,
    hover_listener: ListenerIndex = .none,
    key: ListenerIndex = .none,
    widget: Widget = undefined,
};

const Fired = struct { listener: ListenerIndex, detail: Detail };

/// The per-frame element store of a Context (gpui's `Window` for the build).
pub const Window = struct {
    nodes: std.ArrayList(Node),
    listeners: std.ArrayList(Listener),
    bytes: std.ArrayList(u8),
    /// The views of the current `mount`, by `ViewIndex`; reset by each `mount`.
    views: std.ArrayList(*anyopaque),
    fired: std.ArrayList(Fired),
    /// The first full array of the build; `mount` returns it.
    failure: ?Error = null,
    notified: bool = false,

    pub fn init(
        gpa: std.mem.Allocator,
        elements_max: u32,
        bytes_max: u32,
    ) error{OutOfMemory}!Window {
        var nodes: std.ArrayList(Node) = try .initCapacity(gpa, elements_max);
        errdefer nodes.deinit(gpa);
        var listeners: std.ArrayList(Listener) = try .initCapacity(gpa, elements_max);
        errdefer listeners.deinit(gpa);
        var bytes: std.ArrayList(u8) = try .initCapacity(gpa, bytes_max);
        errdefer bytes.deinit(gpa);
        var views: std.ArrayList(*anyopaque) = try .initCapacity(gpa, VIEWS_MAX);
        errdefer views.deinit(gpa);
        const fired: std.ArrayList(Fired) = try .initCapacity(gpa, FIRED_MAX);
        return .{
            .nodes = nodes,
            .listeners = listeners,
            .bytes = bytes,
            .views = views,
            .fired = fired,
        };
    }

    pub fn deinit(window: *Window, gpa: std.mem.Allocator) void {
        window.fired.deinit(gpa);
        window.views.deinit(gpa);
        window.bytes.deinit(gpa);
        window.listeners.deinit(gpa);
        window.nodes.deinit(gpa);
        window.* = undefined;
    }

    /// The Context that holds this window: the begin/end API, the metrics, the focus.
    pub fn context(window: *Window) *Context {
        return @fieldParentPtr("window", window);
    }

    pub fn metrics_of(window: *Window) *const metrics.Metrics {
        return &window.context().metrics;
    }

    fn reset(window: *Window) void {
        window.nodes.clearRetainingCapacity();
        window.listeners.clearRetainingCapacity();
        window.bytes.clearRetainingCapacity();
        window.views.clearRetainingCapacity();
        window.fired.clearRetainingCapacity();
        window.failure = null;
        window.notified = false;
    }

    fn fail(window: *Window, err: Error) void {
        if (window.failure == null) window.failure = err;
    }

    fn add_node(window: *Window, value: Node) Element {
        if (window.nodes.items.len == window.nodes.capacity) {
            window.fail(error.ElementsFull);
            return .none;
        }
        const index: u32 = @intCast(window.nodes.items.len);
        window.nodes.appendAssumeCapacity(value);
        return @fromBackingInt(index);
    }

    fn add_view(window: *Window, view: *anyopaque) Error!ViewIndex {
        if (window.views.items.len == window.views.capacity) return error.ElementsFull;
        const index: u16 = @intCast(window.views.items.len);
        window.views.appendAssumeCapacity(view);
        return @fromBackingInt(index);
    }

    fn view_of(window: *Window, comptime V: type, index: ViewIndex) *V {
        return @ptrCast(@alignCast(window.views.items[@backingInt(index)]));
    }

    /// The widget of a `.widget` element.
    pub fn widget_of(window: *const Window, e: Element) Widget {
        const node = &window.nodes.items[@backingInt(e)];
        assert(node.kind == .widget);
        return node.widget;
    }

    /// The first child of `e`; `next_of` gives the next sibling. `.none` ends.
    pub fn first_child(window: *const Window, e: Element) Element {
        return window.nodes.items[@backingInt(e)].first;
    }

    pub fn next_of(window: *const Window, e: Element) Element {
        return window.nodes.items[@backingInt(e)].next;
    }

    /// The click, hover and key listeners of `e`.
    pub fn listeners_of(window: *const Window, e: Element) struct {
        click: ListenerIndex,
        hover: ListenerIndex,
        key: ListenerIndex,
    } {
        const node = &window.nodes.items[@backingInt(e)];
        return .{ .click = node.click, .hover = node.hover_listener, .key = node.key };
    }

    /// Lowers the tree of `e` into the open element and returns the id of its root.
    pub fn lower(window: *Window, e: Element) Error!Id {
        return lower_tree(window.context(), window, e);
    }

    /// Queues a call of `listener` with `detail`; the calls run at the end of `mount`.
    pub fn queue(window: *Window, listener: ListenerIndex, detail: Detail) Error!void {
        assert(listener != .none);
        if (window.fired.items.len == window.fired.capacity) return error.EventListFull;
        window.fired.appendAssumeCapacity(.{ .listener = listener, .detail = detail });
    }
};

/// The window of the running `mount`; null outside one. The builders reach the store through
/// it, so `div()` takes no argument.
threadlocal var current_window: ?*Window = null;

fn window_now() *Window {
    return current_window orelse unreachable;
}

fn node_of(e: Element) ?*Node {
    if (e == .none) return null;
    const window = window_now();
    return &window.nodes.items[@backingInt(e)];
}

/// A listener slot for a component's own events (`Window.queue`).
pub fn add_listener(listener: Listener) ListenerIndex {
    const window = window_now();
    if (window.listeners.items.len == window.listeners.capacity) {
        window.fail(error.ElementsFull);
        return .none;
    }
    const index: u32 = @intCast(window.listeners.items.len);
    window.listeners.appendAssumeCapacity(listener);
    return @fromBackingInt(index);
}

/// A box; a row until `flex_col`.
pub fn div() Element {
    return window_now().add_node(.{ .kind = .div });
}

/// A text; its bytes stay the caller's until the end of `mount`.
pub fn text(bytes: []const u8) Element {
    return window_now().add_node(.{ .kind = .text, .bytes = bytes });
}

// TODO: `args` is a format tuple as `std.Io.Writer.print` takes it; no typed form exists.
/// A text formatted into the window's text bytes.
pub fn fmt_text(comptime format: []const u8, args: anytype) Element {
    const window = window_now();
    const start = window.bytes.items.len;
    var writer: std.Io.Writer = .fixed(window.bytes.unusedCapacitySlice());
    writer.print(format, args) catch {
        window.fail(error.TextFull);
        return .none;
    };
    window.bytes.items.len += writer.end;
    return text(window.bytes.items[start..][0..writer.end]);
}

/// An element that a component lowers itself.
pub fn widget(value: Widget) Element {
    return window_now().add_node(.{ .kind = .widget, .widget = value });
}

/// A minimal button: the theme's subtle style, a tab stop, the medium control box. The kit's
/// Button replaces it.
pub const Button = struct {
    pub fn new(name: []const u8) Element {
        // One store write instead of a chain of setters: a button is a common element.
        return window_now().add_node(.{
            .kind = .div,
            .name = .{ .text = name },
            .style = .subtle,
            .flags = .{ .styled = true, .focusable = true, .control = true },
            .control = .medium,
            .semantic = .button,
        });
    }
};

/// Builds the tree of `render` on `view` and lowers it into the open element of the frame (or
/// the root), then runs the listeners that its events fired.
pub fn mount(
    ctx: *Context,
    comptime V: type,
    view: *V,
    comptime render: fn (view: *V, window: *Window, cx: *Cx(V)) Element,
) Error!void {
    assert(ctx.in_frame);
    assert(current_window == null);
    const window = &ctx.window;
    window.reset();
    current_window = window;
    defer {
        window.views.clearRetainingCapacity();
        current_window = null;
    }
    const index = try window.add_view(view);
    var cx: Cx(V) = .{ .window = window, .view_index = index };
    const root = render(view, window, &cx);
    if (window.failure) |err| return err;
    if (root == .none) return;
    _ = try lower_tree(ctx, window, root);
    for (window.fired.items) |fired| {
        const listener = window.listeners.items[@backingInt(fired.listener)];
        listener.call(window, listener.view, fired.detail);
    }
}

/// A view as a frame build for `renderer.run_frame` and `Testing.settle`.
pub fn Root(comptime V: type) type {
    return struct {
        view: *V,

        pub fn run(root: @This(), ctx: *Context) Error!void {
            return mount(ctx, V, root.view, V.render);
        }
    };
}

// The call sites of the lowered ids: one per id form, so names and positions never meet.
const POSITION_SRC = position_src();
const NAME_SRC = name_src();
const MARGIN_SRC = margin_src();
const SCROLL_SRC = scroll_src();

fn position_at(position: u32) SourceLocation {
    var src = POSITION_SRC;
    src.column = position;
    return src;
}
fn position_src() SourceLocation {
    return @src();
}
fn name_src() SourceLocation {
    return @src();
}
fn margin_src() SourceLocation {
    return @src();
}
fn scroll_src() SourceLocation {
    return @src();
}

const ScrollState = struct { offset: f32 = 0, remainder: f32 = 0 };
const STATE_HOVER: u32 = 0x454c_0001;
const STATE_SCROLL: u32 = 0x454c_0002;

/// What a text takes from the elements around it.
const Inherit = struct {
    color: ColorToken = .text,
    role: TextRole = .ui,
    opacity: u8 = 255,
    mods: metrics.Modifiers = .{},
};

const Open = struct {
    node: Element,
    inherit: Inherit,
    direction: Direction,
    /// The children lowered so far: the place of the next one.
    count: u32 = 0,
    /// The Clay elements that the node opened.
    closes: u8,
};

/// The id of `node` at `position` among its siblings, in the open scope.
fn make_node_id(ctx: *Context, node: *const Node, position: u32) Error!Id {
    return switch (node.name) {
        .position => ctx.make_id_of(POSITION_SRC, position),
        // The seed keeps a name apart from a position.
        .text => |name| ctx.make_id_of(NAME_SRC, std.hash.Wyhash.hash(NAME_SEED, name)),
        .src => |location| ctx.make_id(location.*, .none),
    };
}

const NAME_SEED = 0x6e616d65;

fn src_and_key(node: *const Node, position: u32) struct { SourceLocation, Key } {
    return switch (node.name) {
        // The position goes in the column: one hash input less than a number key.
        .position => .{ position_at(position), .none },
        .text => |name| .{ NAME_SRC, .{ .text = name } },
        .src => |location| .{ location.*, .none },
    };
}

/// Lowers the tree in tree order with a stack of the open elements (no recursion).
fn lower_tree(ctx: *Context, window: *Window, root: Element) Error!Id {
    assert(root != .none);
    var root_id: Id = .none;
    var stack_buffer: [DEPTH_MAX]Open = undefined;
    var stack: std.ArrayList(Open) = .initBuffer(&stack_buffer);
    var inherit: Inherit = .{};
    var direction: Direction = .row;
    var position: u32 = 0;
    var current = root;
    while (true) {
        const node = &window.nodes.items[@backingInt(current)];
        switch (node.kind) {
            .text => {
                const id = try lower_text(ctx, node, position, inherit);
                if (current == root) root_id = id;
            },
            .widget => {
                const id = try make_node_id(ctx, node, position);
                if (current == root) root_id = id;
                try node.widget.lower(ctx, window, id, current);
            },
            .div => {
                if (stack.items.len == stack.capacity) return error.TooDeep;
                const opened = try open_div(ctx, window, node, position, inherit, direction);
                if (current == root) root_id = opened.id;
                if (node.first != .none) {
                    stack.appendAssumeCapacity(.{
                        .node = current,
                        .inherit = inherit,
                        .direction = direction,
                        .closes = opened.closes,
                    });
                    inherit = opened.inherit;
                    direction = node.direction;
                    position = 0;
                    current = node.first;
                    continue;
                }
                for (0..opened.closes) |_| ctx.close();
            },
        }
        // Go to the next sibling, closing the parents that have no more children.
        while (true) {
            if (stack.items.len == 0) return root_id;
            const sibling = window.nodes.items[@backingInt(current)].next;
            const top = &stack.items[stack.items.len - 1];
            top.count += 1;
            if (sibling != .none) {
                position = top.count;
                current = sibling;
                break;
            }
            const done = stack.pop().?;
            for (0..done.closes) |_| ctx.close();
            inherit = done.inherit;
            direction = done.direction;
            current = done.node;
        }
    }
}

fn lower_text(ctx: *Context, node: *const Node, position: u32, inherit: Inherit) Error!Id {
    const id = try make_node_id(ctx, node, position);
    const tag = try ctx.add_tag(id, node.tag);
    const color = if (node.text_color != .none) node.text_color else inherit.color;
    // The text goes straight to the frame, with the values `element.label` gives it (the
    // defaults of `element.LabelOptions` for the rest).
    try ctx.text_element(id, node.bytes, .{
        .text_color = ctx.rgba_of(color),
        .wrap_mode = switch (node.wrap) {
            .words => .words,
            .newlines => .newlines,
            .none => .none,
        },
    }, .{
        .semantic = .text,
        .label = try ctx.add_text(node.label),
        .role = if (node.flags.role_set) node.role else inherit.role,
        .type_style = .normal,
        .mods = inherit.mods,
        .text_width = if (node.wrap == .none) .label else .advance,
        .ink_anchor = .none,
        .color = color,
        .ink_override = null,
        .code = .none,
        .text_opacity = inherit.opacity,
        .shine = null,
        .icon = .none,
        .icon_size = .normal,
        .rotation = 0,
        .file_icon = null,
        .link = .empty,
        .tag = tag,
    });
    return id;
}

const Opened = struct { id: Id, inherit: Inherit, closes: u8 };

fn open_div(
    ctx: *Context,
    window: *Window,
    node: *const Node,
    position: u32,
    parent_inherit: Inherit,
    parent_direction: Direction,
) Error!Opened {
    var closes: u8 = 0;
    const src, const key = src_and_key(node, position);
    var width = node.width;
    var height = node.height;
    if (node.flags.grow_main) switch (parent_direction) {
        .row => width = .grow,
        .column => height = .grow,
    };
    if (node.flags.control) height = node.control.height(&ctx.metrics);
    if (node.margin.any()) {
        // The margin box takes the place in the parent; the element fills it on a grown axis.
        try element.box_open(ctx, try ctx.make_id(MARGIN_SRC, key), .{
            .width = if (width == .grow) .grow else .fit,
            .height = if (height == .grow) .grow else .fit,
            .insets = .{
                .left = node.margin.left,
                .right = node.margin.right,
                .top = node.margin.top,
                .bottom = node.margin.bottom,
            },
        });
        closes += 1;
    }
    const id = try make_node_id(ctx, node, position);
    var inherit = parent_inherit;
    if (node.flags.role_set) inherit.role = node.role;
    if (node.text_color != .none) inherit.color = node.text_color;

    const listens = node.click != .none or node.hover_listener != .none or node.key != .none;
    const looks = node.flags.styled or node.hover.bg != .none or node.hover.text != .none or
        node.hover.border != .none or node.active.bg != .none or node.active.text != .none or
        node.active.border != .none;
    var states: style_file.States = .{
        .on = node.flags.selected,
        .disabled = node.flags.disabled,
    };
    if (listens or looks or node.flags.focusable) {
        const hit = try element.interact(ctx, src, id, .{
            .tab = if (node.flags.focusable) .stop else null,
            .tab_index = node.tab_index,
            .disabled = node.flags.disabled,
            .click = node.click != .none,
        });
        states = hit.states(node.flags.selected, node.flags.disabled);
        if (listens) try queue_events(ctx, window, node, id, hit);
    }

    var look: Look = .{
        .fill = node.bg,
        .border = node.border,
        .border_color = node.border_color,
        .radius = node.radius,
    };
    if (node.flags.styled) {
        const resolved = try element.resolve_hover(ctx, src, id, node.style, states);
        inherit.color = resolved.text();
        inherit.opacity = resolved.look.text_opacity;
        inherit.mods = resolved.focus_mark(&ctx.metrics);
        look = .{
            .states = resolved.states,
            .fill = resolved.look.fill,
            .fill_override = resolved.fill_override,
            .border = resolved.border,
            .border_color = if (resolved.look.border == .none) .border else resolved.look.border,
            .radius = resolved.radius,
        };
    } else {
        // The state tokens over the resting ones.
        const refines = [_]struct { on: bool, refine: Refine }{
            .{ .on = states.hover and !states.disabled, .refine = node.hover },
            .{ .on = states.active and !states.disabled, .refine = node.active },
        };
        for (refines) |item| {
            if (!item.on) continue;
            if (item.refine.bg != .none) look.fill = item.refine.bg;
            if (item.refine.border != .none) look.border_color = item.refine.border;
            if (item.refine.text != .none) inherit.color = item.refine.text;
        }
        if (node.flags.scroll_y) {
            var options = box_options(ctx, node, parent_direction);
            options.fill = look.fill;
            options.border_color = look.border_color;
            try open_scroll(ctx, node, id, options);
            return .{ .id = id, .inherit = inherit, .closes = closes + 2 };
        }
    }
    // The box goes straight to the frame, with the declaration that `element.box_open` makes
    // from the same options (the test "elements: the same record as begin/end" holds them equal).
    const tag = try ctx.add_tag(id, node.tag);
    try ctx.open(id, div_declaration(ctx, node, width, height, look), .{
        .semantic = node.semantic,
        .label = try ctx.add_text(node.label),
        .states = look.states,
        .color = look.fill,
        .fill_override = look.fill_override,
        .border_color = look.border_color,
        .border = look.border,
        .radius = look.radius,
        .tag = tag,
    });
    return .{ .id = id, .inherit = inherit, .closes = closes + 1 };
}

/// The paint of a div after its style and its state tokens.
const Look = struct {
    states: style_file.States = .{},
    fill: ColorToken,
    fill_override: ?command.Rgba = null,
    border: BorderKind,
    border_color: ColorToken,
    radius: Radius,
};

/// The Clay declaration of a div: the one `element.box_declaration` makes from `box_options`.
fn div_declaration(
    ctx: *const Context,
    node: *const Node,
    width: Sizing,
    height: Sizing,
    look: Look,
) clay.ElementDeclaration {
    const frame_metrics = &ctx.metrics;
    const pixel = frame_metrics.unit == .pixel;
    var padding: [4]u16 = undefined;
    var gap = node.gap;
    var align_x: Align = if (node.direction == .row) node.justify else node.items;
    var align_y: Align = if (node.direction == .row) node.items else node.justify;
    if (node.flags.control) {
        // The box of `element.button`: an overlay border, so no room for it in pixels.
        const border: BorderKind = if (pixel) .none else look.border;
        const horizontal: Space = if (pixel) .lg else .xs;
        const vertical: Space = if (pixel) .none else .xs;
        const x = element.box_padding(frame_metrics, horizontal, border);
        const y = element.box_padding(frame_metrics, vertical, border);
        padding = .{ x, x, y, y };
        gap = .toolbar_pad;
        align_x = .center;
        align_y = .center;
    } else {
        padding = .{
            element.box_padding(frame_metrics, node.padding.left, look.border),
            element.box_padding(frame_metrics, node.padding.right, look.border),
            element.box_padding(frame_metrics, node.padding.top, look.border),
            element.box_padding(frame_metrics, node.padding.bottom, look.border),
        };
    }
    const border_width = frame_metrics.border(look.border);
    var radius = frame_metrics.radius(look.radius);
    // On a small button the two pill corners meet at the center of its short side.
    if (look.radius == .pill and pixel) {
        if (width == .fixed) radius = @min(radius, width.fixed / 2);
        if (height == .fixed) radius = @min(radius, height.fixed / 2);
    }
    return .{
        .layout = .{
            .sizing = .{
                .width = element.sizing_axis_bounded(width, node.width_min, node.width_max),
                .height = element.sizing_axis_bounded(height, node.height_min, node.height_max),
            },
            .padding = .{
                .left = padding[0],
                .right = padding[1],
                .top = padding[2],
                .bottom = padding[3],
            },
            .child_gap = frame_metrics.space(gap),
            .child_alignment = .{
                .x = switch (align_x) {
                    .start => .left,
                    .center => .center,
                    .end => .right,
                },
                .y = switch (align_y) {
                    .start => .top,
                    .center => .center,
                    .end => .bottom,
                },
            },
            .layout_direction = switch (node.direction) {
                .row => .left_to_right,
                .column => .top_to_bottom,
            },
        },
        .background_color = if (look.fill == .none) .{} else ctx.rgba_of(look.fill),
        .corner_radius = .{
            .top_left = radius,
            .top_right = radius,
            .bottom_left = radius,
            .bottom_right = radius,
        },
        .clip = .{ .horizontal = node.flags.clip_x, .vertical = node.flags.clip_y },
        .border = .{
            .color = if (look.border == .none) .{} else ctx.rgba_of(look.border_color),
            .width = .{
                .left = border_width,
                .right = border_width,
                .top = border_width,
                .bottom = border_width,
            },
        },
    };
}

fn box_options(ctx: *const Context, node: *const Node, parent: Direction) element.BoxOptions {
    var options: element.BoxOptions = .{
        .tag = node.tag,
        .semantic = node.semantic,
        .accessible_label = node.label,
        .direction = node.direction,
        .width = node.width,
        .height = node.height,
        .width_min = node.width_min,
        .width_max = node.width_max,
        .height_min = node.height_min,
        .height_max = node.height_max,
        .insets = .{
            .left = node.padding.left,
            .right = node.padding.right,
            .top = node.padding.top,
            .bottom = node.padding.bottom,
        },
        .gap = node.gap,
        .fill = node.bg,
        .border = node.border,
        .border_color = node.border_color,
        .radius = node.radius,
        .align_x = if (node.direction == .row) node.justify else node.items,
        .align_y = if (node.direction == .row) node.items else node.justify,
        .clip_x = node.flags.clip_x,
        .clip_y = node.flags.clip_y,
    };
    if (node.flags.grow_main) switch (parent) {
        .row => options.width = .grow,
        .column => options.height = .grow,
    };
    if (node.flags.control) {
        // The box of `element.button`, so a control looks the same from both APIs.
        const pixel = ctx.metrics.unit == .pixel;
        options.insets = .{};
        options.padding = if (pixel) .none else .xs;
        options.padding_x = if (pixel) .lg else null;
        options.height = node.control.height(&ctx.metrics);
        options.align_x = .center;
        options.align_y = .center;
        options.overlay_border = true;
        options.gap = .toolbar_pad;
    }
    return options;
}

fn queue_events(
    ctx: *Context,
    window: *Window,
    node: *const Node,
    id: Id,
    hit: element.Interaction,
) Error!void {
    if (node.click != .none and hit.fired()) {
        try window.queue(node.click, .{ .click = hit.click_mods });
    }
    if (node.hover_listener != .none) {
        const was = try ctx.state(bool, id, STATE_HOVER, false);
        if (was.* != hit.hovered) {
            was.* = hit.hovered;
            try window.queue(node.hover_listener, .{ .hover = hit.hovered });
        }
    }
    if (node.key != .none and hit.focused) {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            ctx.handle(event, @src());
            try window.queue(node.key, .{ .key = key });
        }
    }
}

fn open_scroll(ctx: *Context, node: *const Node, id: Id, options: element.BoxOptions) Error!void {
    const state = try ctx.state(ScrollState, id, STATE_SCROLL, .{});
    const content_id = id_file.make(id, SCROLL_SRC, .none);
    // The limit comes from the last layout: the content box against the visible box.
    var limit: f32 = 0;
    if (ctx.box_of(id)) |outer| {
        if (ctx.box_of(content_id)) |inner| limit = @max(0, inner.height - outer.height);
    }
    if (ctx.target_of(id)) |target| {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const wheel = switch (event.data) {
                .wheel => |wheel| wheel,
                else => continue,
            };
            if (ctx.match(event, target, @src()) != .yes) continue;
            const down, _ = scroll.wheel_axes(wheel);
            if (down == 0 or !std.math.isFinite(down)) continue;
            const rows: f32 = @floatFromInt(scroll.wheel_rows(&state.remainder, down));
            state.offset += rows * ctx.metrics.line;
            ctx.handle(event, @src());
        }
    }
    state.offset = std.math.clamp(state.offset, 0, limit);

    var outer = options;
    outer.insets = .{};
    outer.padding = .none;
    outer.gap = .none;
    outer.clip_y = true;
    var declaration = element.box_declaration(ctx, outer);
    declaration.clip.child_offset = .{ .x = 0, .y = -state.offset };
    try ctx.open(id, declaration, .{
        .semantic = if (node.semantic == .none) .group else node.semantic,
        .color = outer.fill,
        .border_color = outer.border_color,
        .border = outer.border,
        .radius = outer.radius,
        .tag = try ctx.add_tag(id, node.tag),
    });
    var inner = options;
    inner.tag = "";
    inner.semantic = .none;
    inner.accessible_label = "";
    inner.fill = .none;
    inner.border = .none;
    inner.radius = .none;
    inner.clip_x = false;
    inner.clip_y = false;
    inner.width = .grow;
    inner.height = .fit;
    inner.width_min = 0;
    inner.width_max = 0;
    inner.height_min = 0;
    inner.height_max = 0;
    try element.box_open(ctx, try ctx.make_id(SCROLL_SRC, .none), inner);
}
