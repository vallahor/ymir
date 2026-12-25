//! Elements as values: a screen builds a tree of elements with chained methods, then the tree
//! lowers to the same layout declarations and render commands as the begin/end API. The API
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
const layout_types = @import("layout_types.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const style_file = @import("style.zig");
const scroll = @import("scroll.zig");
const tooltip_file = @import("layer.zig").tooltip;
const view_file = @import("view.zig");
const layer_file = @import("layer.zig");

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
pub const ControlSize = metrics.ControlSize;
pub const Semantic = command.Semantic;
pub const Layer = layer_file.Layer;

/// The views and widget value refs that one `mount` can reach.
pub const VIEWS_MAX = 256;
/// The listener calls that one `mount` can queue.
pub const FIRED_MAX = 256;
/// The nesting of elements in one tree.
pub const DEPTH_MAX = 64;
/// The formatted text of one frame (`fmt`).
pub const TEXT_BYTES_MAX = 64 * 1024;
/// The most component payload slots and bytes that one `mount` can hold.
pub const SLOTS_MAX: u32 = 512;
pub const SLOT_BYTES_MAX: u32 = 64 * 1024;
comptime {
    // Size of one hot element node, locked to <= 128 bytes.
    std.debug.assert(@sizeOf(Node) <= 128);
}

/// A node of the frame's tree; `.none` is the result of a builder after a full array.
pub const Element = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    // Layout. Levi lays out every box as a flex box; `flex` keeps the gpui spelling.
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
        if (extra_of(e)) |x| x.width_min = value;
        return e;
    }
    pub fn max_w(e: Element, value: f32) Element {
        if (extra_of(e)) |x| x.width_max = value;
        return e;
    }
    pub fn min_h(e: Element, value: f32) Element {
        if (extra_of(e)) |x| x.height_min = value;
        return e;
    }
    pub fn max_h(e: Element, value: f32) Element {
        if (extra_of(e)) |x| x.height_max = value;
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
    /// The declaration has no margin: a margin lowers to a plain box around the element with
    /// this padding.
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
    /// The sides that draw the border and keep room for it (gpui's `border_l_1` and the like).
    pub fn border_sides(e: Element, sides: element.Sides) Element {
        if (extra_of(e)) |x| x.border_sides = sides;
        return e;
    }
    pub fn border_color(e: Element, token: ColorToken) Element {
        if (node_of(e)) |n| n.border_color = token;
        return e;
    }
    /// Paint `rgba` in place of the fill token (a blend between two theme colors).
    pub fn fill_override(e: Element, rgba: command.Rgba) Element {
        if (extra_of(e)) |x| x.fill_override = rgba;
        return e;
    }
    /// Paint `rgba` in place of the border token (e.g. semantic `border_soft`).
    pub fn border_override(e: Element, rgba: command.Rgba) Element {
        if (extra_of(e)) |x| x.border_override = rgba;
        return e;
    }
    /// Align the fill to logical points without moving the text or the hit box.
    pub fn snap_fill_origin(e: Element) Element {
        if (node_of(e)) |n| n.flags.snap_fill_origin = true;
        return e;
    }
    pub fn rounded(e: Element, radius: Radius) Element {
        if (node_of(e)) |n| n.radius = radius;
        return e;
    }
    /// The painted border color, over the token; the token stays the border's role.
    pub fn border_rgba(e: Element, rgba: ?command.Rgba) Element {
        if (extra_of(e)) |x| x.border_override = rgba;
        return e;
    }
    /// Dashes the border: `on` and `off` lengths in layout units. A dashed border has no fill
    /// under it, as the fill would show in its gaps.
    pub fn border_dash(e: Element, dash: command.Dash) Element {
        assert(dash.on > 0);
        assert(dash.off > 0);
        if (extra_of(e)) |x| x.border_dash = dash;
        return e;
    }
    /// Square bottom corners under the rounded top ones (a tab that meets its card).
    pub fn square_bottom(e: Element) Element {
        if (node_of(e)) |n| n.flags.square_bottom = true;
        return e;
    }
    /// The curve that joins a tab's bottom corners to the card under it.
    pub fn join(e: Element, value: command.BottomJoin) Element {
        if (extra_of(e)) |x| x.join = value;
        return e;
    }
    /// A pixel border drawn over the content: the padding takes no room for it.
    pub fn overlay_border(e: Element) Element {
        if (node_of(e)) |n| n.flags.overlay_border = true;
        return e;
    }
    /// A box out of the parent's flow, placed in window coordinates by `left` and `top` and
    /// drawn in the order of its `layer` (gpui's `anchored`).
    pub fn anchored(e: Element) Element {
        if (extra_of(e)) |x| x.float.to = .root;
        return e;
    }
    /// A box out of the parent's flow, placed from the parent's top left by `left` and `top`
    /// and drawn in the order of its `layer`.
    pub fn attached(e: Element) Element {
        if (extra_of(e)) |x| x.float.to = .parent;
        return e;
    }
    /// The x offset of a floating box from its attach point.
    pub fn left(e: Element, value: f32) Element {
        if (extra_of(e)) |x| x.float.x = value;
        return e;
    }
    /// The y offset of a floating box from its attach point.
    pub fn top(e: Element, value: f32) Element {
        if (extra_of(e)) |x| x.float.y = value;
        return e;
    }
    /// The layer of a floating box: a higher layer draws later.
    pub fn layer(e: Element, value: Layer) Element {
        if (extra_of(e)) |x| x.float.layer = value;
        return e;
    }
    /// A floating box that lets the pointer reach the boxes under it.
    pub fn pointer_passthrough(e: Element) Element {
        if (extra_of(e)) |x| x.float.passthrough = true;
        return e;
    }
    /// The left and right insets in layout units, in place of the token padding and the room
    /// for the border on that axis.
    pub fn inset_x(e: Element, value: f32) Element {
        assert(value >= 0);
        if (extra_of(e)) |x| x.inset_x = value;
        return e;
    }
    /// The top and bottom insets in layout units, as `inset_x`.
    pub fn inset_y(e: Element, value: f32) Element {
        assert(value >= 0);
        if (extra_of(e)) |x| x.inset_y = value;
        return e;
    }
    /// Exact per-side padding in layout units (top, right, bottom, left), in place of token
    /// padding and border room. Screen code in `ui/app/` is checked by `ui_lint`.
    pub fn pad_exact(
        e: Element,
        top_pad: f32,
        right_pad: f32,
        bottom_pad: f32,
        left_pad: f32,
    ) Element {
        assert(std.math.isFinite(top_pad) and top_pad >= 0);
        assert(std.math.isFinite(right_pad) and right_pad >= 0);
        assert(std.math.isFinite(bottom_pad) and bottom_pad >= 0);
        assert(std.math.isFinite(left_pad) and left_pad >= 0);
        if (extra_of(e)) |x| x.pad_exact = .{
            .top = top_pad,
            .right = right_pad,
            .bottom = bottom_pad,
            .left = left_pad,
        };
        return e;
    }
    /// Dismisses the element on an unhandled press outside its last rect or an unhandled
    /// unmodified Escape. Read with `elements.dismissed(ctx, id)` or `on_close`.
    pub fn dismiss_outside(e: Element) Element {
        if (node_of(e)) |n| n.flags.dismiss_outside = true;
        return e;
    }
    /// Keeps Tab and Shift+Tab focus inside this element while it is open.
    pub fn trap(e: Element) Element {
        if (node_of(e)) |n| n.flags.trap = true;
        return e;
    }
    /// Moves the children by (`x`, `y`) inside a clip box (`overflow_hidden`): the scroll
    /// offset that the caller keeps; the element keeps no scroll state.
    pub fn child_offset(e: Element, x: f32, y: f32) Element {
        assert(std.math.isFinite(x));
        assert(std.math.isFinite(y));
        if (extra_of(e)) |extra| extra.child_offset = .{ .x = x, .y = y };
        return e;
    }
    /// Paints the fill and the border `value` in from the top and the bottom; the layout box
    /// and the hit box keep their size (a chip inside its line).
    pub fn paint_inset_y(e: Element, value: f32) Element {
        assert(value >= 0);
        if (extra_of(e)) |x| x.paint_inset_y = value;
        return e;
    }
    /// The largest alpha of the painted fill (a fill token drawn as a faint tint).
    pub fn fill_alpha_max(e: Element, alpha: u8) Element {
        if (extra_of(e)) |x| x.fill_alpha_max = alpha;
        return e;
    }
    /// A popup shadow under the element's own box.
    pub fn popup_shadow(e: Element) Element {
        if (node_of(e)) |n| n.flags.popup_shadow = true;
        return e;
    }
    /// The ink of a text in place of its color token's (a theme's own diff ink); the token
    /// stays the color of the text for a terminal and for the frame record.
    pub fn ink(e: Element, rgba: command.Rgba) Element {
        if (extra_of(e)) |x| x.ink_override = rgba;
        return e;
    }
    /// The target of a link text (a terminal gets it as OSC 8); the text reads as a link.
    pub fn link_to(e: Element, url: []const u8) Element {
        assert(url.len > 0);
        if (extra_of(e)) |x| x.link = url;
        return e;
    }
    /// A one-line text that keeps its advance width, as a line of a wrapped text does.
    pub fn advance_width(e: Element) Element {
        if (node_of(e)) |n| n.flags.advance_width = true;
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
    pub fn wrap(e: Element, mode: element.Wrap) Element {
        if (node_of(e)) |n| n.wrap = mode;
        return e;
    }
    pub fn type_style(e: Element, value: metrics.TypeStyle) Element {
        if (extra_of(e)) |x| x.type_style = value;
        return e;
    }
    pub fn italic(e: Element) Element {
        if (extra_of(e)) |x| x.text_mods.italic = true;
        return e;
    }
    pub fn underline(e: Element) Element {
        if (extra_of(e)) |x| x.text_mods.underline = true;
        return e;
    }
    pub fn strike(e: Element) Element {
        if (extra_of(e)) |x| x.text_mods.strike = true;
        return e;
    }
    pub fn text_mods(e: Element, mods: metrics.Modifiers) Element {
        if (extra_of(e)) |x| x.text_mods = mods;
        return e;
    }
    pub fn opacity(e: Element, value: u8) Element {
        if (node_of(e)) |n| {
            if (ensure_extra(window_now(), n)) |x| {
                x.text_opacity = value;
                n.flags.opacity_set = true;
            }
        }
        return e;
    }
    /// The tokens under the pointer; `.none` keeps the resting token.
    pub fn hover(e: Element, refine: Refine) Element {
        if (extra_of(e)) |x| x.hover = refine;
        return e;
    }
    /// Keeps the hover look on a disabled element: a control that is off still shows that the
    /// pointer is on it, and its tooltip says why.
    pub fn hover_when_disabled(e: Element) Element {
        if (node_of(e)) |n| n.flags.hover_disabled = true;
        return e;
    }
    /// The tokens while the left button is down on the element.
    pub fn active(e: Element, refine: Refine) Element {
        if (extra_of(e)) |x| x.active = refine;
        return e;
    }
    /// The tokens while the element holds the focus from the keyboard (the focus ring).
    pub fn focus(e: Element, refine: Refine) Element {
        if (extra_of(e)) |x| x.focus = refine;
        return e;
    }

    // Behavior.
    /// A stable id from a name in the parent's id scope; also the scope of the children.
    pub fn id(e: Element, name: []const u8) Element {
        if (node_of(e)) |n| n.name = .{ .text = name };
        return e;
    }
    /// A stable id from a number of the data (a row's key or index) in the parent's id scope:
    /// a list row needs no name of its own.
    pub fn key(e: Element, value: u64) Element {
        if (node_of(e)) |n| n.name = .{ .key = value };
        return e;
    }
    /// The id that the caller made before the element, to read its input first (`hit`).
    pub fn with_id(e: Element, value: Id) Element {
        assert(value != .none);
        if (node_of(e)) |n| n.name = .{ .id = value };
        return e;
    }
    /// The input of the element, read by the caller with `element.interact` before the tree:
    /// the element takes its state looks from it and reads no input itself.
    pub fn hit(e: Element, interaction: element.Interaction) Element {
        if (node_of(e)) |n| {
            if (ensure_extra(window_now(), n)) |x| {
                n.flags.pre_hit = true;
                x.pre_states = interaction.states(false, false);
            }
        }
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
        if (extra_of(e)) |x| x.tag = name;
        return e;
    }

    /// Opt-in subtree caching via `ui/ymui/view.zig`: assigns a stable cache identity
    /// (`cache_id`: `[]const u8`, integer key, `Id`, or `Key`) and generation stamp `gen`.
    /// Skips lowering children (and child view `render`) while `gen`, view dirty state,
    /// layout constraints, theme, density, scale, and pointer/focus state stay unchanged.
    pub fn cached(e: Element, cache_id: anytype, gen: u64) Element {
        if (node_of(e)) |node| {
            const T = @TypeOf(cache_id);
            if (T == Id) {
                assert(cache_id != .none);
                node.name = .{ .id = cache_id };
            } else if (T == Key) {
                switch (cache_id) {
                    .none => {},
                    .number => |n| node.name = .{ .key = n },
                    .text => |s| node.name = .{ .text = s },
                }
            } else if (comptime is_string_type(T)) {
                node.name = .{ .text = cache_id };
            } else if (@typeInfo(T) == .int or @typeInfo(T) == .comptime_int) {
                node.name = .{ .key = @intCast(cache_id) };
            } else {
                @compileError("cached id must be []const u8, integer, Id, or Key");
            }
            if (ensure_extra(window_now(), node)) |x| {
                node.flags.cached = true;
                x.cache_key = gen;
            }
        }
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
    pub fn invalid(e: Element, flag: bool) Element {
        if (node_of(e)) |n| n.flags.invalid = flag;
        return e;
    }
    pub fn ink_anchor(e: Element, anchor: command.InkAnchor) Element {
        if (extra_of(e)) |x| x.ink_anchor = anchor;
        return e;
    }
    pub fn code_role(e: Element, role: command.CodeRole) Element {
        if (extra_of(e)) |x| x.code = role;
        return e;
    }
    /// Tab reaches the element; Enter and Space click it.
    pub fn focusable(e: Element) Element {
        if (node_of(e)) |n| n.flags.focusable = true;
        return e;
    }
    pub fn tab_index(e: Element, index: u16) Element {
        if (extra_of(e)) |x| x.tab_index = index;
        return e;
    }
    /// The box rules of a button of `size`: its height, its side padding in the frame's unit,
    /// centered content.
    pub fn control(e: Element, value: ControlSize) Element {
        if (node_of(e)) |n| {
            n.control = value;
            n.flags.control = true;
        }
        return e;
    }
    /// Kit control size (compact 18 / default 22 / medium 28 / large 32 px; aliases xs/sm/md/lg).
    pub fn size(e: Element, value: ControlSize) Element {
        if (node_of(e)) |n| {
            if (ensure_extra(window_now(), n)) |x| {
                x.control_size = value;
                n.flags.control_size_set = true;
            }
        }
        return e;
    }
    pub fn variant(e: Element, value: style_file.ButtonVariant) Element {
        return e.style(value.style());
    }
    pub fn primary(e: Element) Element {
        return e.style(.tinted);
    }
    pub fn secondary(e: Element) Element {
        return e.style(.filled);
    }
    pub fn subtle(e: Element) Element {
        return e.style(.subtle);
    }
    pub fn danger(e: Element) Element {
        return e.style(.danger);
    }
    pub fn link(e: Element) Element {
        return e.style(.link);
    }
    pub fn icon(e: Element, value: command.Icon) Element {
        if (extra_of(e)) |x| x.icon = value;
        return e;
    }
    pub fn trailing_icon(e: Element, value: command.Icon) Element {
        if (extra_of(e)) |x| x.trailing_icon = value;
        return e;
    }
    pub fn icon_size(e: Element, value: command.IconSize) Element {
        if (extra_of(e)) |x| x.icon_size = value;
        return e;
    }
    pub fn loading(e: Element, on: bool) Element {
        if (node_of(e)) |n| n.flags.loading = on;
        return e;
    }
    pub fn spin(e: Element, on: bool) Element {
        if (node_of(e)) |n| n.flags.spin = on;
        return e;
    }
    pub fn rotation(e: Element, radians: f32) Element {
        if (extra_of(e)) |x| x.rotation = radians;
        return e;
    }
    pub fn no_tab_stop(e: Element) Element {
        if (node_of(e)) |n| n.flags.no_tab_stop = true;
        return e;
    }
    pub fn tooltip(e: Element, bytes: []const u8) Element {
        return e.tooltip_with(bytes, .{});
    }
    pub fn tooltip_with(e: Element, bytes: []const u8, options: tooltip_file.Options) Element {
        if (extra_of(e)) |x| {
            x.tooltip_text = bytes;
            x.tooltip_options = options;
        }
        return e;
    }
    pub fn semantic(e: Element, value: Semantic) Element {
        if (node_of(e)) |n| n.semantic = value;
        return e;
    }
    pub fn accessible_label(e: Element, bytes: []const u8) Element {
        if (node_of(e)) |n| set_node_label(window_now(), n, bytes);
        return e;
    }
    /// A one-line text child on a div, or the label text of a widget; also the accessible label.
    pub fn label(e: Element, bytes: []const u8) Element {
        if (e == .none) return e;
        const window = window_now();
        const node = &window.nodes.items[@backingInt(e)];
        set_node_label(window, node, bytes);
        if (node.kind == .widget) return e;
        const one_line = window.add_node(.{
            .kind = .text,
            .payload = .{ .bytes = bytes },
            .wrap = .none,
        });
        return e.child(one_line);
    }
    pub fn on_click(e: Element, listener: Listener) Element {
        if (node_of(e)) |n| n.click = add_listener(listener);
        return e;
    }
    /// Called with `cx.event().hover` when the pointer enters or leaves the element.
    pub fn on_hover(e: Element, listener: Listener) Element {
        if (extra_of(e)) |x| x.hover_listener = add_listener(listener);
        return e;
    }
    /// Called with `cx.event().key` for each key while the element holds the focus.
    pub fn on_key(e: Element, listener: Listener) Element {
        if (node_of(e)) |n| {
            if (ensure_extra(window_now(), n)) |x| {
                x.key = add_listener(listener);
                n.flags.focusable = true;
            }
        }
        return e;
    }
    pub fn on_change(e: Element, listener: Listener) Element {
        if (extra_of(e)) |x| x.change = add_listener(listener);
        return e;
    }
    pub fn on_submit(e: Element, listener: Listener) Element {
        if (extra_of(e)) |x| x.submit = add_listener(listener);
        return e;
    }
    pub fn on_pick(e: Element, listener: Listener) Element {
        if (extra_of(e)) |x| x.pick = add_listener(listener);
        return e;
    }
    pub fn on_close(e: Element, listener: Listener) Element {
        if (extra_of(e)) |x| x.close = add_listener(listener);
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
        assert(parent.kind == .div or parent.kind == .widget);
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

/// The tokens that a state changes; `.none` / `null` keeps the token under it.
pub const Refine = struct {
    bg: ColorToken = .none,
    text: ColorToken = .none,
    border: ColorToken = .none,
    border_kind: ?BorderKind = null,
    radius: ?Radius = null,
    opacity: ?u8 = null,

    fn any(r: Refine) bool {
        return r.bg != .none or r.text != .none or r.border != .none or
            r.border_kind != null or r.radius != null or r.opacity != null;
    }
};

/// Why a `.dismiss_outside()` element dismissed in this frame.
pub const DismissCause = enum(u8) { outside_press, escape };

/// The dismiss cause recorded for `id` in the current frame, or null.
pub fn dismiss_cause(ctx: *const Context, id: Id) ?DismissCause {
    if (id == .none) return null;
    for (ctx.window.dismissed_items[0..ctx.window.dismissed_len]) |item| {
        if (item.id == id) return item.cause;
    }
    return null;
}

/// True when `id` dismissed via `.dismiss_outside()` in the current frame.
pub fn dismissed(ctx: *const Context, id: Id) bool {
    return dismiss_cause(ctx, id) != null;
}

/// What a listener is called for.
pub const Detail = union(enum) {
    none,
    click: event_file.Modifiers,
    hover: bool,
    key: event_file.Key,
    changed: bool,
    submitted,
    picked: u32,
    closed: ?u32,
};

pub const ViewIndex = enum(u16) { _ };
pub const ListenerIndex = enum(u32) { none = std.math.maxInt(u32), _ };

/// An element that lowers itself: a component around a begin/end widget. `lower` opens and
/// closes its own layout elements under `id`; `data` is an index into a per-frame slot that the
/// component owns. Its children (`child`) lower with `Window.lower`.
pub const Widget = struct {
    lower: *const fn (ctx: *Context, window: *Window, id: Id, node: Element) Error!void,
    data: u32,
};

/// A function of a view type with the view's index and optional `u32` tag: no closure, no heap.
pub const Listener = struct {
    call: *const fn (window: *Window, view: ViewIndex, detail: Detail, tag: u32) void,
    view: ViewIndex,
    tag: u32 = 0,
};

comptime {
    assert(@sizeOf(Listener) <= 24);
}

/// The context of a view's render and listeners (gpui's `Context<T>`).
pub fn Cx(comptime V: type) type {
    return struct {
        const Self = @This();

        window: *Window,
        view_index: ViewIndex,
        detail: Detail = .none,
        event_tag: u32 = 0,

        /// A listener that calls `f` on this view.
        pub fn listener(cx: *const Self, comptime f: fn (view: *V, cx: *Self) void) Listener {
            return cx.listener_with(f, 0);
        }

        /// A listener that calls `f` on this view with `payload_tag` readable via `cx.tag()`.
        pub fn listener_with(
            cx: *const Self,
            comptime f: fn (view: *V, cx: *Self) void,
            payload_tag: u32,
        ) Listener {
            const Thunk = struct {
                fn call(window: *Window, index: ViewIndex, detail: Detail, payload: u32) void {
                    var inner: Self = .{
                        .window = window,
                        .view_index = index,
                        .detail = detail,
                        .event_tag = payload,
                    };
                    f(window.view_of(V, index), &inner);
                }
            };
            return .{ .call = Thunk.call, .view = cx.view_index, .tag = payload_tag };
        }

        /// Marks this view dirty so its cached subtree rebuilds; requests a full `redo_frame`
        /// only during listener dispatch when this frame was already lowered with stale state.
        pub fn notify(cx: *Self) void {
            cx.window.mark_dirty(cx.view_index);
        }

        /// What the running listener was called for; `.none` during render.
        pub fn event(cx: *const Self) Detail {
            return cx.detail;
        }

        /// The `u32` payload passed to `listener_with`; 0 for `listener` and during render.
        pub fn tag(cx: *const Self) u32 {
            return cx.event_tag;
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
    key: u64,
    id: Id,
};

const Flags = bitpack struct(u32) {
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
    control_size_set: bool = false,
    loading: bool = false,
    spin: bool = false,
    no_tab_stop: bool = false,
    opacity_set: bool = false,
    cached: bool = false,
    hover_disabled: bool = false,
    overlay_border: bool = false,
    popup_shadow: bool = false,
    advance_width: bool = false,
    pre_hit: bool = false,
    snap_fill_origin: bool = false,
    square_bottom: bool = false,
    dismiss_outside: bool = false,
    trap: bool = false,
    invalid: bool = false,
    _pad: u5 = 0,
};

const Kind = enum(u8) { div, text, widget, view };

const ChildView = struct {
    render: *const fn (window: *Window, view: ViewIndex) Element,
    view: ViewIndex,
};

const ExtraIndex = enum(u32) { none = std.math.maxInt(u32), _ };

const Payload = union {
    label: []const u8,
    bytes: []const u8,
    widget: Widget,
    child_view: ChildView,
};

/// Cold fields allocated on demand in `Window.extras`; common `div`/`text`/`Button` nodes stay
/// in the hot 104-byte `Node` with `extra == .none`.
const Extra = struct {
    width_min: f32 = 0,
    width_max: f32 = 0,
    height_min: f32 = 0,
    height_max: f32 = 0,
    type_style: metrics.TypeStyle = .normal,
    text_mods: metrics.Modifiers = .{},
    text_opacity: u8 = 255,
    hover: Refine = .{},
    active: Refine = .{},
    focus: Refine = .{},
    control_size: ControlSize = .default,
    icon: command.Icon = .none,
    trailing_icon: command.Icon = .none,
    icon_size: ?command.IconSize = null,
    rotation: f32 = 0,
    border_override: ?command.Rgba = null,
    /// The dashes from `border_dash`; null: a solid border.
    border_dash: ?command.Dash = null,
    tooltip_text: []const u8 = "",
    tooltip_options: tooltip_file.Options = .{},
    tab_index: u16 = 0,
    tag: []const u8 = "",
    accessible_label: []const u8 = "",
    /// The target of a link text (`link_to`); empty: not a link.
    link: []const u8 = "",
    /// The ink from `ink`; null: the color token's.
    ink_override: ?command.Rgba = null,
    ink_anchor: command.InkAnchor = .none,
    code: command.CodeRole = .none,
    hover_listener: ListenerIndex = .none,
    key: ListenerIndex = .none,
    change: ListenerIndex = .none,
    submit: ListenerIndex = .none,
    pick: ListenerIndex = .none,
    close: ListenerIndex = .none,
    cache_key: u64 = 0,
    fill_override: ?command.Rgba = null,
    border_sides: element.Sides = .all,
    /// The states from `Element.hit`.
    pre_states: style_file.States = .{},
    float: Float = .{},
    /// Exact per-side padding from `pad_exact`; null: the token padding.
    pad_exact: ?PadExact = null,
    /// The insets from `inset_x` and `inset_y`; null: the token padding.
    inset_x: ?f32 = null,
    inset_y: ?f32 = null,
    /// The caller's scroll offset of the children (`child_offset`).
    child_offset: layout_types.Vector2 = .{},
    /// The bottom join from `join`.
    join: command.BottomJoin = .none,
    /// The paint inset from `paint_inset_y`.
    paint_inset_y: f32 = 0,
    /// The fill alpha cap from `fill_alpha_max`.
    fill_alpha_max: u8 = 255,
};

/// Exact per-side padding in layout units (`pad_exact`).
const PadExact = struct { top: f32, right: f32, bottom: f32, left: f32 };

/// Where a floating box attaches (`anchored`), its offset and its layer.
const Float = struct {
    to: layout_types.AttachTo = .none,
    x: f32 = 0,
    y: f32 = 0,
    layer: Layer = .page,
    passthrough: bool = false,
};

const DEFAULT_EXTRA: Extra = .{};

/// One hot element node (<= 128 bytes). The slices point at the caller's bytes or the window's
/// text; they are read during the lowering of the same `mount`.
const Node = struct {
    name: Name = .position,
    payload: Payload = .{ .label = "" },
    width: Sizing = .fit,
    height: Sizing = .fit,
    flags: Flags = .{},
    first: Element = .none,
    last: Element = .none,
    next: Element = .none,
    click: ListenerIndex = .none,
    extra: ExtraIndex = .none,
    kind: Kind,
    direction: Direction = .row,
    justify: Align = .start,
    items: Align = .start,
    gap: Space = .none,
    padding: Edges = .{},
    margin: Edges = .{},
    bg: ColorToken = .none,
    border: BorderKind = .none,
    border_color: ColorToken = .border,
    radius: Radius = .none,
    text_color: ColorToken = .none,
    role: TextRole = .ui,
    style: StyleId = .subtle,
    control: ControlSize = .medium,
    wrap: element.Wrap = .words,
    semantic: Semantic = .none,
};

comptime {
    assert(@sizeOf(Node) <= 128);
}

/// Read-only view of a node's fields for `.widget` lowerers.
pub const NodeMeta = struct {
    tag: []const u8,
    label: []const u8,
    style: StyleId,
    styled: bool,
    selected: bool,
    disabled: bool,
    focusable: bool,
    no_tab_stop: bool,
    tab_index: u16,
    width: Sizing,
    width_min: f32,
    width_max: f32,
    height: Sizing,
    control_size: ControlSize,
    control_size_set: bool,
    icon: command.Icon,
    trailing_icon: command.Icon,
    icon_size: ?command.IconSize,
    loading: bool,
    spin: bool,
    rotation: f32,
    tooltip_text: []const u8,
    tooltip_options: tooltip_file.Options,
    text_color: ColorToken,
    role: TextRole,
    role_set: bool,
    type_style: metrics.TypeStyle,
    text_mods: metrics.Modifiers,
    text_opacity: u8,
    opacity_set: bool,
    wrap: element.Wrap,
    click: ListenerIndex,
    hover: ListenerIndex,
    key: ListenerIndex,
    change: ListenerIndex,
    submit: ListenerIndex,
    pick: ListenerIndex,
    close: ListenerIndex,
};

const Fired = struct { listener: ListenerIndex, detail: Detail };
const DISMISSED_MAX = 32;
const Dismissed = struct { id: Id = .none, cause: DismissCause = .outside_press };
const VIEW_EPOCHS_MAX = 64;
const ViewEpoch = struct { ptr: usize = 0, id: Id = .none, epoch: u64 = 0 };

/// The per-frame element store of a Context (gpui's `Window` for the build).
pub const Window = struct {
    nodes: std.ArrayList(Node),
    extras: std.ArrayList(Extra),
    listeners: std.ArrayList(Listener),
    bytes: std.ArrayList(u8),
    /// Per-window aligned bump buffer for component widget payloads; cleared in `Window.reset()`.
    slot_bytes: std.ArrayList(u8),
    slot_count: u32 = 0,
    /// The views of the current `mount`, by `ViewIndex`; reset by each `mount`.
    views: std.ArrayList(*anyopaque),
    fired: std.ArrayList(Fired),
    /// Dismissals recorded for `.dismiss_outside()` elements during the current frame.
    dismissed_items: [DISMISSED_MAX]Dismissed = @splat(.{}),
    dismissed_len: u8 = 0,
    /// Per-view dirty epochs and cached ids preserved across frames so `cx.notify()`
    /// invalidates only that view's cached subtree (and its cached ancestors).
    view_epochs: [VIEW_EPOCHS_MAX]ViewEpoch = @splat(.{}),
    view_epoch_next: u8 = 0,
    view_epoch_clock: u64 = 0,
    failure: ?Error = null,
    notified: bool = false,
    dispatching: bool = false,
    generation: u64 = 0,

    pub fn init(
        gpa: std.mem.Allocator,
        elements_max: u32,
        bytes_max: u32,
    ) error{OutOfMemory}!Window {
        var nodes: std.ArrayList(Node) = try .initCapacity(gpa, elements_max);
        errdefer nodes.deinit(gpa);
        var extras: std.ArrayList(Extra) = try .initCapacity(gpa, elements_max);
        errdefer extras.deinit(gpa);
        var listeners: std.ArrayList(Listener) = try .initCapacity(gpa, elements_max);
        errdefer listeners.deinit(gpa);
        var bytes: std.ArrayList(u8) = try .initCapacity(gpa, bytes_max);
        errdefer bytes.deinit(gpa);
        var slot_bytes: std.ArrayList(u8) = try .initCapacity(gpa, SLOT_BYTES_MAX);
        errdefer slot_bytes.deinit(gpa);
        var views: std.ArrayList(*anyopaque) = try .initCapacity(gpa, VIEWS_MAX);
        errdefer views.deinit(gpa);
        const fired: std.ArrayList(Fired) = try .initCapacity(gpa, FIRED_MAX);
        return .{
            .nodes = nodes,
            .extras = extras,
            .listeners = listeners,
            .bytes = bytes,
            .slot_bytes = slot_bytes,
            .views = views,
            .fired = fired,
        };
    }

    pub fn deinit(window: *Window, gpa: std.mem.Allocator) void {
        window.fired.deinit(gpa);
        window.views.deinit(gpa);
        window.slot_bytes.deinit(gpa);
        window.bytes.deinit(gpa);
        window.listeners.deinit(gpa);
        window.extras.deinit(gpa);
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

    /// Clears per-frame element records at the start of a new frame.
    pub fn begin_frame(window: *Window) void {
        window.dismissed_len = 0;
    }

    fn record_dismiss(window: *Window, id: Id, cause: DismissCause) Error!void {
        assert(id != .none);
        if (window.dismissed_len >= DISMISSED_MAX) return error.LayersFull;
        window.dismissed_items[window.dismissed_len] = .{ .id = id, .cause = cause };
        window.dismissed_len += 1;
    }

    fn reset(window: *Window) void {
        window.nodes.clearRetainingCapacity();
        window.extras.clearRetainingCapacity();
        window.listeners.clearRetainingCapacity();
        window.bytes.clearRetainingCapacity();
        window.slot_bytes.clearRetainingCapacity();
        window.slot_count = 0;
        window.views.clearRetainingCapacity();
        window.fired.clearRetainingCapacity();
        window.failure = null;
        window.notified = false;
        window.dispatching = false;
        next_generation +%= 1;
        if (next_generation == 0) next_generation = 1;
        window.generation = next_generation;
    }

    /// Allocates one aligned component payload in this window's per-frame bump buffer.
    pub fn alloc_slot(window: *Window, comptime T: type, value: T) ?u32 {
        if (window.slot_count >= SLOTS_MAX) {
            window.fail(error.ElementsFull);
            return null;
        }
        const start = std.mem.alignForward(usize, window.slot_bytes.items.len, @alignOf(T));
        const end = start + @sizeOf(T);
        if (end > window.slot_bytes.capacity) {
            window.fail(error.ElementsFull);
            return null;
        }
        window.slot_bytes.items.len = end;
        window.slot_count += 1;
        const dst: *T = @ptrCast(@alignCast(window.slot_bytes.items[start..end].ptr));
        dst.* = value;
        return @intCast(start);
    }

    /// Reads a component payload previously allocated with `alloc_slot` in the same `mount`.
    pub fn get_slot(window: *const Window, comptime T: type, offset: u32) *const T {
        const start: usize = offset;
        const end = start + @sizeOf(T);
        assert(end <= window.slot_bytes.items.len);
        return @ptrCast(@alignCast(window.slot_bytes.items[start..end].ptr));
    }

    pub fn fail_build(window: *Window, err: Error) void {
        window.fail(err);
    }

    /// Marks `target` dirty so only its cached subtree (and cached ancestors) rebuilds on
    /// the next frame, requesting a redraw without forcing a full-frame `redo_frame`.
    pub fn notify_view(window: *Window, target: *const anyopaque) void {
        const key = @intFromPtr(target);
        window.notified = true;
        window.view_epoch_clock +%= 1;
        if (window.view_epoch_clock == 0) window.view_epoch_clock = 1;
        const next_epoch = window.view_epoch_clock;
        const ctx = window.context();
        if (ctx.refresh_source == null) ctx.refresh_source = @src();
        for (&window.view_epochs) |*slot| {
            if (slot.ptr == key) {
                slot.epoch = next_epoch;
                if (slot.id != .none) ctx.views.invalidate(slot.id);
                return;
            }
            if (slot.ptr == 0) {
                slot.* = .{ .ptr = key, .id = .none, .epoch = next_epoch };
                return;
            }
        }
        const victim = &window.view_epochs[window.view_epoch_next % VIEW_EPOCHS_MAX];
        window.view_epoch_next +%= 1;
        victim.* = .{ .ptr = key, .id = .none, .epoch = next_epoch };
    }

    fn bind_view_id(window: *Window, target: *const anyopaque, id: Id) void {
        const key = @intFromPtr(target);
        for (&window.view_epochs) |*slot| {
            if (slot.ptr == key) {
                slot.id = id;
                return;
            }
            if (slot.ptr == 0) {
                slot.* = .{ .ptr = key, .id = id, .epoch = 0 };
                return;
            }
        }
        const victim = &window.view_epochs[window.view_epoch_next % VIEW_EPOCHS_MAX];
        window.view_epoch_next +%= 1;
        victim.* = .{ .ptr = key, .id = id, .epoch = 0 };
    }

    fn mark_dirty(window: *Window, index: ViewIndex) void {
        window.notify_view(window.views.items[@backingInt(index)]);
        if (window.dispatching) {
            window.context().redo_frame(@src());
        }
    }

    fn view_epoch(window: *const Window, target: *const anyopaque) u64 {
        const key = @intFromPtr(target);
        for (&window.view_epochs) |*slot| {
            if (slot.ptr == key) return slot.epoch;
            if (slot.ptr == 0) return 0;
        }
        return 0;
    }
    /// Stores a transient caller-owned value reference for this `mount`; cleared when `mount`
    /// exits.
    pub fn add_ref(window: *Window, ptr: *anyopaque) ?ViewIndex {
        if (window.views.items.len == window.views.capacity) {
            window.fail(error.ElementsFull);
            return null;
        }
        const index: u16 = @intCast(window.views.items.len);
        window.views.appendAssumeCapacity(ptr);
        return @fromBackingInt(index);
    }

    pub fn ref_of(window: *Window, comptime T: type, index: ViewIndex) *T {
        return window.view_of(T, index);
    }

    pub fn meta_of(window: *const Window, e: Element) NodeMeta {
        const node = &window.nodes.items[@backingInt(e)];
        const x = read_extra(window, node);
        return .{
            .tag = x.tag,
            .label = node_label(window, node),
            .style = node.style,
            .styled = node.flags.styled,
            .selected = node.flags.selected,
            .disabled = node.flags.disabled,
            .focusable = node.flags.focusable,
            .no_tab_stop = node.flags.no_tab_stop,
            .tab_index = x.tab_index,
            .width = node.width,
            .width_min = x.width_min,
            .width_max = x.width_max,
            .height = node.height,
            .control_size = x.control_size,
            .control_size_set = node.flags.control_size_set,
            .icon = x.icon,
            .trailing_icon = x.trailing_icon,
            .icon_size = x.icon_size,
            .loading = node.flags.loading,
            .spin = node.flags.spin,
            .rotation = x.rotation,
            .tooltip_text = x.tooltip_text,
            .tooltip_options = x.tooltip_options,
            .text_color = node.text_color,
            .role = node.role,
            .role_set = node.flags.role_set,
            .type_style = x.type_style,
            .text_mods = x.text_mods,
            .text_opacity = x.text_opacity,
            .opacity_set = node.flags.opacity_set,
            .wrap = node.wrap,
            .click = node.click,
            .hover = x.hover_listener,
            .key = x.key,
            .change = x.change,
            .submit = x.submit,
            .pick = x.pick,
            .close = x.close,
        };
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

    fn add_view(window: *Window, target: *anyopaque) Error!ViewIndex {
        if (window.views.items.len == window.views.capacity) return error.ElementsFull;
        const index: u16 = @intCast(window.views.items.len);
        window.views.appendAssumeCapacity(target);
        return @fromBackingInt(index);
    }

    fn view_of(window: *Window, comptime V: type, index: ViewIndex) *V {
        return @ptrCast(@alignCast(window.views.items[@backingInt(index)]));
    }

    /// The widget of a `.widget` element.
    pub fn widget_of(window: *const Window, e: Element) Widget {
        const node = &window.nodes.items[@backingInt(e)];
        assert(node.kind == .widget);
        return node.payload.widget;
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
        const x = read_extra(window, node);
        return .{ .click = node.click, .hover = x.hover_listener, .key = x.key };
    }

    /// The box of a div-like `e` from its layout and paint methods (size, insets, gap, fill,
    /// border, clip), for a component that opens its own box.
    pub fn box_options_of(window: *Window, e: Element) element.BoxOptions {
        const node = &window.nodes.items[@backingInt(e)];
        const x = read_extra(window, node);
        var options = box_options(window.context(), window, node, x, .row);
        options.fill_override = x.fill_override;
        options.border_override = x.border_override;
        options.snap_fill_origin = node.flags.snap_fill_origin;
        options.square_bottom = node.flags.square_bottom;
        options.join = x.join;
        return options;
    }

    /// Lowers the tree of `e` into the open element and returns the id of its root.
    pub fn lower(window: *Window, e: Element) Error!Id {
        return lower_tree_at(window.context(), window, e, .{});
    }

    /// Lowers the tree of `e` at sibling `position` (e.g., row index in a virtual list).
    pub fn lower_at(window: *Window, e: Element, position: u32) Error!Id {
        return lower_tree_at(window.context(), window, e, .{ .position = position });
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
threadlocal var next_generation: u64 = 0;

fn window_now() *Window {
    return current_window orelse unreachable;
}

/// The window of the running `mount`. Call only during `render`.
pub fn active_window() *Window {
    return window_now();
}

fn node_of(e: Element) ?*Node {
    if (e == .none) return null;
    const window = window_now();
    return &window.nodes.items[@backingInt(e)];
}

fn read_extra(window: *const Window, node: *const Node) *const Extra {
    if (node.extra == .none) return &DEFAULT_EXTRA;
    return &window.extras.items[@backingInt(node.extra)];
}

fn ensure_extra(window: *Window, node: *Node) ?*Extra {
    if (node.extra != .none) return &window.extras.items[@backingInt(node.extra)];
    if (window.extras.items.len == window.extras.capacity) {
        window.fail(error.ElementsFull);
        return null;
    }
    const index: u32 = @intCast(window.extras.items.len);
    window.extras.appendAssumeCapacity(.{});
    node.extra = @fromBackingInt(index);
    return &window.extras.items[index];
}

fn extra_of(e: Element) ?*Extra {
    const node = node_of(e) orelse return null;
    return ensure_extra(window_now(), node);
}

fn set_node_label(window: *Window, node: *Node, bytes: []const u8) void {
    if (node.kind == .div) {
        node.payload = .{ .label = bytes };
    } else if (ensure_extra(window, node)) |x| {
        x.accessible_label = bytes;
    }
}

fn node_label(window: *const Window, node: *const Node) []const u8 {
    return if (node.kind == .div) node.payload.label else read_extra(window, node).accessible_label;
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
    return window_now().add_node(.{ .kind = .text, .payload = .{ .bytes = bytes } });
}

/// A text with the options of `element.label`, for a caller that builds the options step by step
/// (the timeline's inline spans). The options with no tree form stay at their defaults.
pub fn label(bytes: []const u8, options: element.LabelOptions) Element {
    assert(options.shine == null and options.file_icon == null);
    assert(options.icon == .none and options.rotation == 0);
    var e = text(bytes).text_role(options.role).text_color(options.color).wrap(options.wrap);
    if (options.type_style != .normal) e = e.type_style(options.type_style);
    if (options.opacity != 255) e = e.opacity(options.opacity);
    if (options.tag.len > 0) e = e.tag(options.tag);
    if (options.accessible_label.len > 0) e = e.accessible_label(options.accessible_label);
    if (options.text_width == .advance) e = e.advance_width();
    if (options.link.len > 0) e = e.link_to(options.link);
    if (options.ink_override) |ink| e = e.ink(ink);
    if (options.ink_anchor != .none) e = e.ink_anchor(options.ink_anchor);
    if (options.code != .none) e = e.code_role(options.code);
    if (!std.meta.eql(options.mods, metrics.Modifiers{})) e = e.text_mods(options.mods);
    switch (options.key) {
        .none => {},
        .number => |value| e = e.key(value),
        .text => |value| e = e.key(std.hash.Wyhash.hash(0, value)),
    }
    return e;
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
    return window_now().add_node(.{ .kind = .widget, .payload = .{ .widget = value } });
}

/// A nested child view rendered within the current `mount` without resetting `Window`.
/// Combine with `.cached(id, gen)` to skip `render_fn` while the child view is clean.
pub fn view(
    comptime V: type,
    target: *V,
    comptime render_fn: fn (view: *V, window: *Window, cx: *Cx(V)) Element,
) Element {
    const window = window_now();
    const index = window.add_view(target) catch |err| {
        window.fail(err);
        return .none;
    };
    const Thunk = struct {
        fn render(w: *Window, idx: ViewIndex) Element {
            var cx: Cx(V) = .{ .window = w, .view_index = idx };
            return render_fn(w.view_of(V, idx), w, &cx);
        }
    };
    return window.add_node(.{
        .kind = .view,
        .payload = .{ .child_view = .{ .render = Thunk.render, .view = index } },
    });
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
    target: *V,
    comptime render: fn (view: *V, window: *Window, cx: *Cx(V)) Element,
) Error!void {
    assert(ctx.in_frame);
    const window = &ctx.window;
    const outer = current_window == null;
    if (outer) {
        window.reset();
        current_window = window;
    } else {
        assert(current_window == window);
    }
    defer if (outer) {
        window.dispatching = false;
        window.views.clearRetainingCapacity();
        current_window = null;
    };
    const index = try window.add_view(target);
    var cx: Cx(V) = .{ .window = window, .view_index = index };
    const root = render(target, window, &cx);
    if (window.failure) |err| return err;
    if (root == .none) return;
    _ = try lower_tree(ctx, window, root);
    if (outer) {
        window.dispatching = true;
        defer window.dispatching = false;
        for (window.fired.items) |fired| {
            const listener = window.listeners.items[@backingInt(fired.listener)];
            listener.call(window, listener.view, fired.detail, listener.tag);
        }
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

/// A tree with no view: a screen part that reads its input before its boxes open
/// (`Element.with_id`, `Element.hit`) and so needs no listener. `open` starts the builders,
/// `lower` puts trees into the open element of the frame, `close` ends the builders.
/// `begin` keeps a box open for begin/end calls between its tree children and `end`.
pub const Tree = struct {
    outer: bool,
    /// The place of the next lowered tree among the children of the open element.
    position: u32 = 0,
    inherit: Inherit = .{},
    direction: Direction = .row,
    /// The frame elements that `begin` opened and `end` closes.
    closes: u8 = 0,
    id: Id = .none,
    trap: bool = false,
    dismiss_outside: bool = false,
    layer_pushed: bool = false,
    close_listener: ListenerIndex = .none,
    layer: Layer = .page,
    src: SourceLocation = POSITION_SRC,

    pub fn lower(tree: *Tree, ctx: *Context, root: Element) Error!void {
        _ = try tree.lower_id(ctx, root);
    }

    /// `lower`, and the id of the root (for `Context.align_icon_to_capital` and the like).
    pub fn lower_id(tree: *Tree, ctx: *Context, root: Element) Error!Id {
        const window = window_now();
        if (window.failure) |err| return err;
        if (root == .none) return .none;
        const id = try lower_tree_at(ctx, window, root, .{
            .position = tree.position,
            .inherit = tree.inherit,
            .direction = tree.direction,
        });
        tree.position += 1;
        return id;
    }

    /// Opens the div `root` with its children; the result adds more children until `end`.
    pub fn begin(tree: *Tree, ctx: *Context, root: Element) Error!Tree {
        const window = window_now();
        if (window.failure) |err| return err;
        const node = &window.nodes.items[@backingInt(root)];
        assert(node.kind == .div);
        assert(!node.flags.cached);
        const opened = try open_div(ctx, window, node, tree.position, tree.inherit, tree.direction);
        tree.position += 1;
        var inner: Tree = .{
            .outer = false,
            .inherit = opened.inherit,
            .direction = node.direction,
            .closes = opened.closes,
            .id = opened.id,
            .trap = opened.trap,
            .dismiss_outside = opened.dismiss_outside,
            .layer_pushed = opened.layer_pushed,
            .close_listener = opened.close_listener,
            .layer = opened.layer,
            .src = opened.src,
        };
        var child = node.first;
        while (child != .none) : (child = window.nodes.items[@backingInt(child)].next) {
            try inner.lower(ctx, child);
        }
        return inner;
    }

    /// `begin`, then `close`: the div stays open for begin/end children until `end`, and the
    /// code inside it builds its own trees and views, whose listeners run at their own `mount`.
    /// Takes the tree by value, so `elements.open(ctx).begin_and_close(ctx, div()...)` opens the
    /// builders before the div is built.
    pub fn begin_and_close(tree: Tree, ctx: *Context, root: Element) Error!Tree {
        var outer = tree;
        defer outer.close();
        return outer.begin(ctx, root);
    }

    /// `begin`, then frees the builders: begin/end code and a `mount` with listeners run in the
    /// box until `end` (a mount inside an open tree queues no listener call).
    pub fn begin_free(tree: *Tree, ctx: *Context, root: Element) Error!Tree {
        defer if (tree.outer) {
            tree.close();
            tree.outer = false;
        };
        return tree.begin(ctx, root);
    }

    pub fn end(tree: Tree, ctx: *Context) void {
        assert(!tree.outer);
        if (tree.trap) ctx.tab_group_end();
        if (tree.dismiss_outside) {
            check_dismiss(
                ctx,
                &ctx.window,
                tree.id,
                tree.layer,
                tree.close_listener,
                tree.src,
            ) catch |err| ctx.window.fail(err);
        }
        if (tree.layer_pushed) ctx.layer_pop();
        for (0..tree.closes) |_| ctx.close();
    }

    pub fn close(tree: Tree) void {
        if (!tree.outer) return;
        window_now().views.clearRetainingCapacity();
        current_window = null;
    }
};

pub fn open(ctx: *Context) Tree {
    assert(ctx.in_frame);
    const window = &ctx.window;
    const outer = current_window == null;
    if (outer) {
        window.reset();
        current_window = window;
    } else {
        assert(current_window == window);
    }
    return .{ .outer = outer };
}

// The call sites of the lowered ids: one per id form, so names and positions never meet.
const POSITION_SRC = position_src();
const NAME_SRC = name_src();
const MARGIN_SRC = margin_src();
const SCROLL_SRC = scroll_src();
const SCROLL_VBAR_SRC = scroll_vbar_src();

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
fn scroll_vbar_src() SourceLocation {
    return @src();
}
const ScrollState = struct { offset: f32 = 0, remainder: f32 = 0, grab: f32 = 0 };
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
    id: Id,
    inherit: Inherit,
    direction: Direction,
    /// Children visited so far, for the sibling position key of the next child.
    count: u32 = 0,
    /// The frame elements that `open_div` opened and closing this div closes.
    closes: u8,
    /// True when a `cached` div opened a view cache entry that must end on pop.
    view_active: bool = false,
    trap: bool = false,
    dismiss_outside: bool = false,
    layer_pushed: bool = false,
    close_listener: ListenerIndex = .none,
    layer: Layer = .page,
    src: SourceLocation = POSITION_SRC,
};

/// The id of `node` at `position` among its siblings, in the open scope.
fn make_node_id(ctx: *Context, node: *const Node, position: u32) Error!Id {
    return switch (node.name) {
        .position => ctx.make_id_of(POSITION_SRC, position),
        // The seed keeps a name apart from a position.
        .text => |name| ctx.make_id_of(NAME_SRC, std.hash.Wyhash.hash(NAME_SEED, name)),
        .src => |location| ctx.make_id(location.*, .none),
        // The seed keeps a key apart from a position and a name.
        .key => |value| ctx.make_id_of(
            NAME_SRC,
            std.hash.Wyhash.hash(KEY_SEED, std.mem.asBytes(&value)),
        ),
        .id => |value| value,
    };
}

const NAME_SEED = 0x6e616d65;
const KEY_SEED = 0x6b6579;

fn src_and_key(node: *const Node, position: u32) struct { SourceLocation, Key } {
    return switch (node.name) {
        // The position goes in the column: one hash input less than a number key.
        .position => .{ position_at(position), .none },
        .text => |name| .{ NAME_SRC, .{ .text = name } },
        .src => |location| .{ location.*, .none },
        .key => |value| .{ NAME_SRC, .{ .number = value } },
        .id => |value| .{ NAME_SRC, .{ .number = @backingInt(value) } },
    };
}
fn is_string_type(comptime T: type) bool {
    if (T == []const u8 or T == []u8) return true;
    const info = @typeInfo(T);
    if (info != .pointer or info.pointer.size != .one) return false;
    const child = @typeInfo(info.pointer.child);
    return child == .array and child.array.child == u8;
}

fn hash_f32(hasher: *std.hash.Wyhash, value: f32) void {
    const bits: u32 = @bitCast(value);
    hasher.update(std.mem.asBytes(&bits));
}

fn hash_sizing(hasher: *std.hash.Wyhash, sizing: Sizing) void {
    const tag: u8 = @backingInt(sizing);
    hasher.update(std.mem.asBytes(&tag));
    switch (sizing) {
        .fit, .grow => {},
        .fixed => |v| hash_f32(hasher, v),
        .percent => |v| hash_f32(hasher, v),
    }
}

/// Mixes `gen`, view dirty `epoch`, layout constraints, and inherited text paint into the
/// cache stamp passed to `ui/ymui/view.zig`.
fn cached_effective_key(
    node: *const Node,
    x: *const Extra,
    parent_direction: Direction,
    inherit: Inherit,
    epoch: u64,
) u64 {
    var hasher: std.hash.Wyhash = .init(x.cache_key);
    hasher.update(std.mem.asBytes(&epoch));
    hash_sizing(&hasher, node.width);
    hash_sizing(&hasher, node.height);
    hash_f32(&hasher, x.width_min);
    hash_f32(&hasher, x.width_max);
    hash_f32(&hasher, x.height_min);
    hash_f32(&hasher, x.height_max);
    const fixed_fields = [_]u8{
        @backingInt(node.direction),
        @backingInt(parent_direction),
        @backingInt(node.justify),
        @backingInt(node.items),
        @backingInt(node.gap),
        @intFromBool(node.flags.grow_main),
        @intFromBool(node.flags.control),
        @backingInt(node.control),
        @backingInt(node.padding.left),
        @backingInt(node.padding.right),
        @backingInt(node.padding.top),
        @backingInt(node.padding.bottom),
        @backingInt(inherit.color),
        @backingInt(inherit.role),
        inherit.opacity,
        @as(u8, @bitCast(inherit.mods)),
    };
    hasher.update(&fixed_fields);
    if (x.pad_exact) |pad| {
        hasher.update(&.{1});
        hash_f32(&hasher, pad.top);
        hash_f32(&hasher, pad.right);
        hash_f32(&hasher, pad.bottom);
        hash_f32(&hasher, pad.left);
    } else hasher.update(&.{0});
    if (x.inset_x) |v| {
        hasher.update(&.{1});
        hash_f32(&hasher, v);
    } else hasher.update(&.{0});
    if (x.inset_y) |v| {
        hasher.update(&.{1});
        hash_f32(&hasher, v);
    } else hasher.update(&.{0});
    return hasher.final();
}

/// Lowers the tree in tree order with a stack of the open elements (no recursion).
fn lower_tree(ctx: *Context, window: *Window, root: Element) Error!Id {
    return lower_tree_at(ctx, window, root, .{});
}

/// Where a tree goes: its place among its siblings and what its parent gives it.
const Start = struct {
    position: u32 = 0,
    inherit: Inherit = .{},
    direction: Direction = .row,
};

fn lower_tree_at(ctx: *Context, window: *Window, root: Element, start: Start) Error!Id {
    assert(root != .none);
    var root_id: Id = .none;
    var stack_buffer: [DEPTH_MAX]Open = undefined;
    var stack: std.ArrayList(Open) = .initBuffer(&stack_buffer);
    var inherit = start.inherit;
    var direction = start.direction;
    var position: u32 = start.position;
    var current = root;
    while (true) {
        const node = &window.nodes.items[@backingInt(current)];
        switch (node.kind) {
            .text => {
                const id = try lower_text(ctx, window, node, position, inherit);
                if (current == root) root_id = id;
            },
            .widget => {
                const id = try make_node_id(ctx, node, position);
                if (current == root) root_id = id;
                try node.payload.widget.lower(ctx, window, id, current);
            },
            .view => {
                const cv = node.payload.child_view;
                const target_ptr = window.views.items[@backingInt(cv.view)];
                if (node.flags.cached) {
                    const opened = try open_div(ctx, window, node, position, inherit, direction);
                    if (current == root) root_id = opened.id;
                    window.bind_view_id(target_ptr, opened.id);
                    const src, _ = src_and_key(node, position);
                    const epoch = window.view_epoch(target_ptr);
                    const x = read_extra(window, node);
                    const effective_key = cached_effective_key(node, x, direction, inherit, epoch);
                    if (try view_file.begin(ctx, src, effective_key)) {
                        const child_root = cv.render(window, cv.view);
                        if (window.failure) |err| return err;
                        if (child_root != .none) _ = try lower_tree(ctx, window, child_root);
                        view_file.end(ctx);
                    }
                    try close_opened(ctx, window, opened);
                } else {
                    const child_root = cv.render(window, cv.view);
                    if (window.failure) |err| return err;
                    if (child_root != .none) {
                        const id = try lower_tree(ctx, window, child_root);
                        if (current == root) root_id = id;
                    }
                }
            },
            .div => {
                if (stack.items.len == stack.capacity) return error.TooDeep;
                const opened = try open_div(ctx, window, node, position, inherit, direction);
                if (current == root) root_id = opened.id;
                var view_active = false;
                if (node.flags.cached) {
                    const src, _ = src_and_key(node, position);
                    const x = read_extra(window, node);
                    const effective_key = cached_effective_key(node, x, direction, inherit, 0);
                    if (!try view_file.begin(ctx, src, effective_key)) {
                        try close_opened(ctx, window, opened);
                        // Skip lowering cached children; fall through to sibling advance.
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
                            if (done.view_active) view_file.end(ctx);
                            try close_frame(ctx, window, done);
                            inherit = done.inherit;
                            direction = done.direction;
                            current = done.node;
                        }
                        continue;
                    }
                    view_active = true;
                }
                if (node.first != .none) {
                    stack.appendAssumeCapacity(.{
                        .node = current,
                        .id = opened.id,
                        .inherit = inherit,
                        .direction = direction,
                        .closes = opened.closes,
                        .view_active = view_active,
                        .trap = opened.trap,
                        .dismiss_outside = opened.dismiss_outside,
                        .layer_pushed = opened.layer_pushed,
                        .close_listener = opened.close_listener,
                        .layer = opened.layer,
                        .src = opened.src,
                    });
                    inherit = opened.inherit;
                    direction = node.direction;
                    position = 0;
                    current = node.first;
                    continue;
                }
                if (view_active) view_file.end(ctx);
                try close_opened(ctx, window, opened);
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
            if (done.view_active) view_file.end(ctx);
            try close_frame(ctx, window, done);
            inherit = done.inherit;
            direction = done.direction;
            current = done.node;
        }
    }
}

fn lower_text(
    ctx: *Context,
    window: *const Window,
    node: *const Node,
    position: u32,
    inherit: Inherit,
) Error!Id {
    const id = try make_node_id(ctx, node, position);
    const x = read_extra(window, node);
    const tag = try ctx.add_tag(id, x.tag);
    const color = if (node.text_color != .none) node.text_color else inherit.color;
    const mods: metrics.Modifiers = .{
        .bold = inherit.mods.bold or x.text_mods.bold,
        .italic = inherit.mods.italic or x.text_mods.italic,
        .underline = inherit.mods.underline or x.text_mods.underline,
        .strike = inherit.mods.strike or x.text_mods.strike,
    };
    // The text goes straight to the frame, with the values `element.label` gives it (the
    // defaults of `element.LabelOptions` for the rest).
    const no_link: @import("event.zig").Span = .empty;
    const link = if (x.link.len > 0) try ctx.add_text(x.link) else no_link;
    try ctx.text_element(id, node.payload.bytes, .{
        .text_color = ctx.rgba_of(color),
        .wrap_mode = switch (node.wrap) {
            .words => .words,
            .newlines => .newlines,
            .none => .none,
        },
    }, .{
        .semantic = if (link.len > 0) .link else .text,
        .label = try ctx.add_text(x.accessible_label),
        .role = if (node.flags.role_set) node.role else inherit.role,
        .type_style = x.type_style,
        .mods = mods,
        .text_width = if (node.wrap == .none and !node.flags.advance_width) .label else .advance,
        .ink_anchor = x.ink_anchor,
        .color = color,
        .ink_override = x.ink_override,
        .code = x.code,
        .text_opacity = if (node.flags.opacity_set) x.text_opacity else inherit.opacity,
        .shine = null,
        .icon = x.icon,
        .icon_size = x.icon_size orelse .normal,
        .rotation = x.rotation,
        .file_icon = null,
        .link = link,
        .tag = tag,
    });
    return id;
}

const Opened = struct {
    id: Id,
    inherit: Inherit,
    closes: u8,
    trap: bool = false,
    dismiss_outside: bool = false,
    layer_pushed: bool = false,
    close_listener: ListenerIndex = .none,
    layer: Layer = .page,
    src: SourceLocation = POSITION_SRC,
};

fn close_opened(ctx: *Context, window: *Window, opened: Opened) Error!void {
    if (opened.trap) ctx.tab_group_end();
    if (opened.dismiss_outside) {
        try check_dismiss(ctx, window, opened.id, opened.layer, opened.close_listener, opened.src);
    }
    if (opened.layer_pushed) ctx.layer_pop();
    for (0..opened.closes) |_| ctx.close();
}

fn close_frame(ctx: *Context, window: *Window, frame: Open) Error!void {
    if (frame.trap) ctx.tab_group_end();
    if (frame.dismiss_outside) {
        try check_dismiss(ctx, window, frame.id, frame.layer, frame.close_listener, frame.src);
    }
    if (frame.layer_pushed) ctx.layer_pop();
    for (0..frame.closes) |_| ctx.close();
}

fn above_layer(ctx: *const Context, element_layer: Layer, point: ?metrics.Point) bool {
    assert(ctx.occluders.items.len <= ctx.options.layers_max);
    for (ctx.occluders.items) |cover| {
        if (cover.layer.z() <= element_layer.z()) continue;
        if (point) |position| {
            if (!cover.box.contains(position)) continue;
        }
        return true;
    }
    return false;
}

fn check_dismiss(
    ctx: *Context,
    window: *Window,
    id: Id,
    element_layer: Layer,
    close_listener: ListenerIndex,
    src: SourceLocation,
) Error!void {
    const box = ctx.box_of(id);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const cause: DismissCause = switch (event.data) {
            .key => |key| blk: {
                if (key.code != .escape or !key.mods.is_none()) continue;
                if (above_layer(ctx, element_layer, null)) continue;
                ctx.handle(event, src);
                break :blk .escape;
            },
            .mouse => |mouse| blk: {
                if (mouse.action != .press) continue;
                const bounds = box orelse continue;
                if (bounds.contains(mouse.position)) continue;
                if (above_layer(ctx, element_layer, mouse.position)) continue;
                ctx.drop_presses(src);
                break :blk .outside_press;
            },
            else => continue,
        };
        try window.record_dismiss(id, cause);
        if (close_listener != .none) try window.queue(close_listener, .{ .closed = null });
        ctx.refresh(src);
        return;
    }
}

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
    if (node.flags.control) height = element.control_sizing(&ctx.metrics, node.control);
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
    if (node.flags.trap) ctx.tab_group_begin(0, true);
    errdefer if (node.flags.trap) ctx.tab_group_end();
    var inherit = parent_inherit;
    if (node.flags.role_set) inherit.role = node.role;
    if (node.text_color != .none) inherit.color = node.text_color;

    const x = read_extra(window, node);
    const listens = node.click != .none or x.hover_listener != .none or x.key != .none;
    const has_refine = x.hover.any() or x.active.any() or x.focus.any();
    const looks = node.flags.styled or has_refine;
    var states: style_file.States = .{
        .on = node.flags.selected,
        .invalid = node.flags.invalid,
        .disabled = node.flags.disabled,
    };
    if (node.flags.pre_hit) {
        states = x.pre_states;
        states.on = node.flags.selected;
        states.invalid = node.flags.invalid;
        states.disabled = node.flags.disabled;
    } else if (listens or looks or node.flags.focusable) {
        const hit = try element.interact(ctx, src, id, .{
            .tab = if (node.flags.focusable) .stop else null,
            .tab_index = x.tab_index,
            .disabled = node.flags.disabled,
            .click = node.click != .none,
        });
        states = hit.states(node.flags.selected, node.flags.disabled);
        states.invalid = node.flags.invalid;
        if (listens) try queue_events(ctx, window, node, x, id, hit);
    }
    // A disabled element has no hit state; its pointer hover comes from the last layout.
    if (node.flags.disabled and node.flags.hover_disabled) {
        if (ctx.target_of(id)) |target| {
            states.hover = ctx.hovered(target);
        } else {
            ctx.note_unprobed_mount(id);
        }
    }

    var look: Look = .{
        .states = if (node.flags.pre_hit) states else .{},
        .fill = node.bg,
        .fill_override = x.fill_override,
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
            .fill = if (node.bg != .none) node.bg else resolved.look.fill,
            .fill_override = x.fill_override orelse resolved.fill_override,
            .border = resolved.border,
            .border_color = if (resolved.look.border == .none) .border else resolved.look.border,
            .radius = resolved.radius,
        };
    }
    // Apply hover/active refinements over both resting tokens and resolved `.style(StyleId)` looks.
    if (has_refine and (!states.disabled or node.flags.hover_disabled)) {
        const refines = [_]struct { on: bool, refine: Refine }{
            .{ .on = states.hover, .refine = x.hover },
            .{ .on = states.active, .refine = x.active },
            .{ .on = states.focus, .refine = x.focus },
        };
        for (refines) |item| {
            if (!item.on) continue;
            if (item.refine.bg != .none) {
                look.fill = item.refine.bg;
                look.fill_override = null;
            }
            if (item.refine.border != .none) look.border_color = item.refine.border;
            if (item.refine.border_kind) |bk| look.border = bk;
            if (item.refine.radius) |rad| look.radius = rad;
            if (item.refine.text != .none) inherit.color = item.refine.text;
            if (item.refine.opacity) |op| inherit.opacity = op;
        }
    }
    const push_layer = x.float.to != .none and !x.float.passthrough and x.float.layer != .page;
    if (!node.flags.styled and node.flags.scroll_y) {
        var options = box_options(ctx, window, node, x, parent_direction);
        options.fill = look.fill;
        options.border = look.border;
        options.border_color = look.border_color;
        options.radius = look.radius;
        try open_scroll(ctx, node, id, options);
        if (push_layer) {
            ctx.layer_push(x.float.layer, id, 2, false, .block) catch |err| {
                ctx.close();
                ctx.close();
                return err;
            };
        }
        return .{
            .id = id,
            .inherit = inherit,
            .closes = if (push_layer) closes else closes + 2,
            .trap = node.flags.trap,
            .dismiss_outside = node.flags.dismiss_outside,
            .layer_pushed = push_layer,
            .close_listener = x.close,
            .layer = x.float.layer,
            .src = src,
        };
    }
    // The box goes straight to the frame, with the declaration that `element.box_open` makes
    // from the same options (the test "elements: the same record as begin/end" holds them equal).
    const tag = try ctx.add_tag(id, x.tag);
    try ctx.open(id, div_declaration(ctx, node, x, width, height, look), .{
        .semantic = node.semantic,
        .label = try ctx.add_text(node_label(window, node)),
        .states = look.states,
        .color = look.fill,
        .fill_override = look.fill_override,
        .border_color = look.border_color,
        .border_override = x.border_override,
        .border_dash = x.border_dash,
        .border = look.border,
        .radius = look.radius,
        .join = x.join,
        .paint_inset_y = x.paint_inset_y,
        .fill_alpha_max = x.fill_alpha_max,
        .popup_shadow = node.flags.popup_shadow,
        .snap_fill_origin = node.flags.snap_fill_origin,
        .tag = tag,
    });
    if (push_layer) {
        ctx.layer_push(x.float.layer, id, 1, false, .block) catch |err| {
            ctx.close();
            return err;
        };
    }
    errdefer if (push_layer) ctx.layer_pop() else ctx.close();
    if (x.tooltip_text.len > 0) {
        try tooltip_file.Tooltip.new(id).text(x.tooltip_text).with(x.tooltip_options).show(ctx);
    }
    return .{
        .id = id,
        .inherit = inherit,
        .closes = if (push_layer) closes else closes + 1,
        .trap = node.flags.trap,
        .dismiss_outside = node.flags.dismiss_outside,
        .layer_pushed = push_layer,
        .close_listener = x.close,
        .layer = x.float.layer,
        .src = src,
    };
}

fn pad_u16(value: f32) u16 {
    return @intFromFloat(@max(0, @min(65535, @round(value))));
}

/// The border of one side: none where the side draws no border.
fn side(drawn: bool, border: BorderKind) BorderKind {
    return if (drawn) border else .none;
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

/// The layout declaration of a div: the one `element.box_declaration` makes from `box_options`.
fn div_declaration(
    ctx: *const Context,
    node: *const Node,
    extra: *const Extra,
    width: Sizing,
    height: Sizing,
    look: Look,
) layout_types.ElementDeclaration {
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
        const sides = extra.border_sides;
        // An overlay border takes no room in pixels.
        const border: BorderKind = if (pixel and node.flags.overlay_border) .none else look.border;
        padding = .{
            element.box_padding(frame_metrics, node.padding.left, side(sides.left, border)),
            element.box_padding(frame_metrics, node.padding.right, side(sides.right, border)),
            element.box_padding(frame_metrics, node.padding.top, side(sides.top, border)),
            element.box_padding(frame_metrics, node.padding.bottom, side(sides.bottom, border)),
        };
    }
    if (extra.pad_exact) |exact| padding = .{
        pad_u16(exact.left),
        pad_u16(exact.right),
        pad_u16(exact.top),
        pad_u16(exact.bottom),
    };
    if (extra.inset_x) |inset| padding[0..2].* = @splat(@intFromFloat(inset));
    if (extra.inset_y) |inset| padding[2..4].* = @splat(@intFromFloat(inset));
    const float = extra.float;
    const sides = extra.border_sides;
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
                .width = element.sizing_axis_bounded(width, extra.width_min, extra.width_max),
                .height = element.sizing_axis_bounded(height, extra.height_min, extra.height_max),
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
            .bottom_left = if (node.flags.square_bottom) 0 else radius,
            .bottom_right = if (node.flags.square_bottom) 0 else radius,
        },
        .floating = if (float.to == .none) .{} else .{
            .attach_to = float.to,
            .offset = .{ .x = float.x, .y = float.y },
            .z_index = float.layer.z(),
            .pointer_capture_mode = if (float.passthrough) .passthrough else .capture,
        },
        .clip = .{
            .horizontal = node.flags.clip_x,
            .vertical = node.flags.clip_y,
            .child_offset = extra.child_offset,
        },
        .border = .{
            .color = if (look.border == .none) .{} else ctx.rgba_of(look.border_color),
            .width = .{
                .left = if (sides.left) border_width else 0,
                .right = if (sides.right) border_width else 0,
                .top = if (sides.top) border_width else 0,
                .bottom = if (sides.bottom) border_width else 0,
            },
        },
    };
}

fn box_options(
    ctx: *const Context,
    window: *const Window,
    node: *const Node,
    x: *const Extra,
    parent: Direction,
) element.BoxOptions {
    var options: element.BoxOptions = .{
        .tag = x.tag,
        .semantic = node.semantic,
        .accessible_label = node_label(window, node),
        .direction = node.direction,
        .width = node.width,
        .height = node.height,
        .width_min = x.width_min,
        .width_max = x.width_max,
        .height_min = x.height_min,
        .height_max = x.height_max,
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
        .border_override = x.border_override,
        .overlay_border = node.flags.overlay_border,
        .popup_shadow = node.flags.popup_shadow,
        .border_sides = x.border_sides,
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
        options.height = element.control_sizing(&ctx.metrics, node.control);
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
    x: *const Extra,
    id: Id,
    hit: element.Interaction,
) Error!void {
    if (node.click != .none and hit.fired()) {
        try window.queue(node.click, .{ .click = hit.click_mods });
    }
    if (x.hover_listener != .none) {
        const was = try ctx.state(bool, id, STATE_HOVER, false);
        if (was.* != hit.hovered) {
            was.* = hit.hovered;
            try window.queue(x.hover_listener, .{ .hover = hit.hovered });
        }
    }
    if (x.key != .none and hit.focused) {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            ctx.handle(event, @src());
            try window.queue(x.key, .{ .key = key });
        }
    }
}

fn open_scroll(ctx: *Context, node: *const Node, id: Id, options: element.BoxOptions) Error!void {
    const state = try ctx.state(ScrollState, id, STATE_SCROLL, .{});
    const content_id = id_file.make(id, SCROLL_SRC, .none);
    const outer_box = ctx.box_of(id);
    const inner_box = ctx.box_of(content_id);
    if (outer_box == null or inner_box == null) ctx.refresh(@src());
    // The limit comes from the last layout: the content box against the visible box.
    const view_height = if (outer_box) |box| box.height else 0;
    const content_height = if (inner_box) |box| box.height else 0;
    const limit: f32 = @max(0, content_height - view_height);
    const bar_id = id_file.make(id, SCROLL_VBAR_SRC, .none);
    var vbar: scroll.VerticalBar = .{
        .offset = state.offset,
        .view_height = view_height,
        .content_height = content_height,
    };
    if (outer_box) |box| {
        if (scroll.VerticalBar.drag(&state.grab, ctx, bar_id, box, &vbar)) {
            state.offset = vbar.offset;
            state.remainder = 0;
        }
    }
    state.offset = std.math.clamp(state.offset, 0, limit);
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
            if (ctx.wheel_claimed_by_child(event, id, down, 0)) continue;
            if (!scroll.wheel_offset(
                ctx.metrics,
                &state.offset,
                &state.remainder,
                down,
                limit,
            )) continue;
            ctx.latch_wheel(id, wheel.position);
            ctx.handle(event, @src());
        }
    }
    state.offset = std.math.clamp(state.offset, 0, limit);
    vbar.offset = state.offset;

    var outer = options;
    outer.insets = .{};
    outer.padding = .none;
    outer.gap = .none;
    outer.clip_y = true;
    var declaration = element.box_declaration(ctx, outer);
    declaration.clip.child_offset = .{ .x = 0, .y = -state.offset };
    if (ctx.metrics.unit == .pixel and vbar.needs_scrollbar()) {
        declaration.layout.padding.right +|= scroll.VerticalBar.gutter_px(ctx);
    }
    try ctx.open(id, declaration, .{
        .semantic = if (node.semantic == .none) .group else node.semantic,
        .color = outer.fill,
        .border_color = outer.border_color,
        .border = outer.border,
        .radius = outer.radius,
        .tag = try ctx.add_tag(id, options.tag),
    });
    ctx.record_scroll(.{
        .id = id,
        .wheel_id = id,
        .can_up = state.offset > 0,
        .can_down = state.offset < limit,
    });
    if (outer_box) |box| {
        try scroll.VerticalBar.draw(ctx, try ctx.make_id(SCROLL_VBAR_SRC, .none), "", box, vbar);
    }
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
