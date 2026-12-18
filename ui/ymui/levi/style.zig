//! Levi style model: closed Zig enums, compact 48-byte HotStyle with two-tier cold pools,
//! rem resolution via LayoutEnv, and zero-overhead fluent style builder helpers.
//! Pure L2: imports only `std`.

const std = @import("std");

/// The input of one layout pass, in layout units (GUI logical pixels or TUI cells).
pub const LayoutEnv = struct {
    /// Physical pixels per layout unit; 1 for cells, so each edge snaps to a whole cell.
    scale_factor: f32 = 1.0,
    /// The size of one `rem` in layout units; 1 for cells.
    rem_px: f32 = 16.0,

    pub fn rem(env: LayoutEnv, value: f32) f32 {
        std.debug.assert(env.rem_px > 0);
        return value * env.rem_px;
    }
};

pub const Display = enum(u2) { flex, block, grid, none };
pub const FlexDirection = enum(u2) { row, column, row_reverse, column_reverse };
pub const Direction = FlexDirection;
pub const FlexWrap = enum(u2) { no_wrap, wrap, wrap_reverse };
pub const Position = enum(u2) { static, relative, absolute };
pub const BoxSizing = enum(u1) { border_box, content_box };
pub const Overflow = enum(u2) { visible, clip, hidden, scroll };

pub const JustifyContent = enum(u3) {
    flex_start,
    flex_end,
    center,
    stretch,
    space_between,
    space_around,
    space_evenly,
};

pub const AlignItems = enum(u3) {
    stretch,
    flex_start,
    flex_end,
    center,
    baseline,
};

pub const AlignSelf = enum(u3) {
    auto,
    stretch,
    flex_start,
    flex_end,
    center,
    baseline,

    pub fn resolve(self: AlignSelf, parent_items: AlignItems) AlignItems {
        return switch (self) {
            .auto => parent_items,
            .stretch => .stretch,
            .flex_start => .flex_start,
            .flex_end => .flex_end,
            .center => .center,
            .baseline => .baseline,
        };
    }
};

pub const AlignContent = enum(u3) {
    stretch,
    flex_start,
    flex_end,
    center,
    space_between,
    space_around,
    space_evenly,
};

pub const GridAutoFlow = enum(u2) { row, column, row_dense, column_dense };

pub const Length = union(enum(u2)) {
    px: f32,
    percent: f32,
    rem: f32,

    pub const zero: Length = .{ .px = 0 };

    pub inline fn from_px(v: f32) Length {
        return .{ .px = v };
    }

    pub inline fn from_percent(p: f32) Length {
        return .{ .percent = p };
    }

    pub inline fn from_rem(r: f32) Length {
        return .{ .rem = r };
    }

    pub fn resolve(self: Length, basis: ?f32, env: LayoutEnv) ?f32 {
        return switch (self) {
            .px => |v| v,
            .rem => |r| env.rem(r),
            .percent => |p| if (basis) |b| b * p else null,
        };
    }

    pub fn resolve_or_zero(self: Length, basis: ?f32, env: LayoutEnv) f32 {
        return self.resolve(basis, env) orelse 0;
    }

    pub fn is_zero(self: Length) bool {
        return switch (self) {
            .px => |v| v == 0,
            .percent => |p| p == 0,
            .rem => |r| r == 0,
        };
    }

    pub fn eql(a: Length, b: Length) bool {
        return std.meta.activeTag(a) == std.meta.activeTag(b) and switch (a) {
            .px => |v| v == b.px,
            .percent => |v| v == b.percent,
            .rem => |v| v == b.rem,
        };
    }
};

pub const LengthPercent = Length;

pub const LengthAuto = union(enum(u2)) {
    auto,
    px: f32,
    percent: f32,
    rem: f32,

    pub const zero: LengthAuto = .{ .px = 0 };

    pub inline fn from_px(v: f32) LengthAuto {
        return .{ .px = v };
    }

    pub inline fn from_percent(p: f32) LengthAuto {
        return .{ .percent = p };
    }

    pub inline fn from_rem(r: f32) LengthAuto {
        return .{ .rem = r };
    }

    pub inline fn is_auto(self: LengthAuto) bool {
        return self == .auto;
    }

    pub fn resolve(self: LengthAuto, basis: ?f32, env: LayoutEnv) ?f32 {
        return switch (self) {
            .auto => null,
            .px => |v| v,
            .rem => |r| env.rem(r),
            .percent => |p| if (basis) |b| b * p else null,
        };
    }

    pub fn resolve_or_zero(self: LengthAuto, basis: ?f32, env: LayoutEnv) f32 {
        return self.resolve(basis, env) orelse 0;
    }

    pub fn is_zero_px(self: LengthAuto) bool {
        return switch (self) {
            .px => |v| v == 0,
            else => false,
        };
    }

    pub fn eql(a: LengthAuto, b: LengthAuto) bool {
        return std.meta.activeTag(a) == std.meta.activeTag(b) and switch (a) {
            .auto => true,
            .px => |v| v == b.px,
            .percent => |v| v == b.percent,
            .rem => |v| v == b.rem,
        };
    }
};

pub const Dimension = union(enum(u3)) {
    auto,
    px: f32,
    percent: f32,
    rem: f32,
    min_content,
    max_content,
    fit_content_px: f32,
    fit_content_percent: f32,

    pub inline fn from_px(v: f32) Dimension {
        return .{ .px = v };
    }

    pub inline fn from_percent(p: f32) Dimension {
        return .{ .percent = p };
    }

    pub inline fn from_rem(r: f32) Dimension {
        return .{ .rem = r };
    }

    pub inline fn is_auto(self: Dimension) bool {
        return self == .auto;
    }

    pub inline fn is_intrinsic(self: Dimension) bool {
        return switch (self) {
            .min_content, .max_content, .fit_content_px, .fit_content_percent => true,
            else => false,
        };
    }

    pub fn resolve_definite(self: Dimension, basis: ?f32, env: LayoutEnv) ?f32 {
        return switch (self) {
            .px => |v| v,
            .rem => |r| env.rem(r),
            .percent => |p| if (basis) |b| b * p else null,
            .auto, .min_content, .max_content, .fit_content_px, .fit_content_percent => null,
        };
    }

    pub fn eql(a: Dimension, b: Dimension) bool {
        return std.meta.activeTag(a) == std.meta.activeTag(b) and switch (a) {
            .auto, .min_content, .max_content => true,
            .px => |v| v == b.px,
            .percent => |v| v == b.percent,
            .rem => |v| v == b.rem,
            .fit_content_px => |v| v == b.fit_content_px,
            .fit_content_percent => |v| v == b.fit_content_percent,
        };
    }
};

pub fn Edges(comptime T: type) type {
    return struct {
        left: T,
        right: T,
        top: T,
        bottom: T,

        pub fn all(v: T) @This() {
            return .{ .left = v, .right = v, .top = v, .bottom = v };
        }

        pub fn xy(x: T, y: T) @This() {
            return .{ .left = x, .right = x, .top = y, .bottom = y };
        }

        pub fn trbl(t: T, r: T, b: T, l: T) @This() {
            return .{ .left = l, .right = r, .top = t, .bottom = b };
        }

        pub fn as_array(self: @This()) [4]T {
            return .{ self.left, self.right, self.top, self.bottom };
        }
    };
}

pub fn Size(comptime T: type) type {
    return struct {
        width: T,
        height: T,

        pub fn all(v: T) @This() {
            return .{ .width = v, .height = v };
        }

        pub fn xy(w_val: T, h_val: T) @This() {
            return .{ .width = w_val, .height = h_val };
        }
    };
}

// --- Grid track and placement value types (ready for WP6) ---

pub const TrackTag = enum(u8) {
    fixed,
    percent,
    fr,
    auto,
    min_content,
    max_content,
    fit_content_px,
    fit_content_percent,
};

/// 12-byte CSS Grid track sizing function: minmax(min, max).
pub const GridTrack = extern struct {
    min_val: f32 = 0,
    max_val: f32 = 0,
    min_tag: TrackTag = .auto,
    max_tag: TrackTag = .auto,
    _pad: u16 = 0,

    pub const auto: GridTrack = .{};
    pub const min_content: GridTrack = .{ .min_tag = .min_content, .max_tag = .min_content };
    pub const max_content: GridTrack = .{ .min_tag = .max_content, .max_tag = .max_content };

    pub fn px(v: f32) GridTrack {
        return .{ .min_val = v, .max_val = v, .min_tag = .fixed, .max_tag = .fixed };
    }

    pub fn percent(p: f32) GridTrack {
        return .{ .min_val = p, .max_val = p, .min_tag = .percent, .max_tag = .percent };
    }

    pub fn fr(share: f32) GridTrack {
        return .{ .min_val = 0, .max_val = share, .min_tag = .auto, .max_tag = .fr };
    }

    pub fn minmax(min_tag: TrackTag, min_v: f32, max_tag: TrackTag, max_v: f32) GridTrack {
        return .{ .min_val = min_v, .max_val = max_v, .min_tag = min_tag, .max_tag = max_tag };
    }

    pub fn fit_content_px(v: f32) GridTrack {
        return .{ .min_val = 0, .max_val = v, .min_tag = .auto, .max_tag = .fit_content_px };
    }

    pub fn fit_content_percent(p: f32) GridTrack {
        return .{ .min_val = 0, .max_val = p, .min_tag = .auto, .max_tag = .fit_content_percent };
    }

    pub fn canonical(self: GridTrack) GridTrack {
        return .{
            .min_val = canon_f32(self.min_val),
            .max_val = canon_f32(self.max_val),
            .min_tag = self.min_tag,
            .max_tag = self.max_tag,
            ._pad = 0,
        };
    }

    pub fn eql(a: GridTrack, b: GridTrack) bool {
        const ca = a.canonical();
        const cb = b.canonical();
        return ca.min_tag == cb.min_tag and
            ca.max_tag == cb.max_tag and
            @as(u32, @bitCast(ca.min_val)) == @as(u32, @bitCast(cb.min_val)) and
            @as(u32, @bitCast(ca.max_val)) == @as(u32, @bitCast(cb.max_val));
    }
};

comptime {
    std.debug.assert(@sizeOf(GridTrack) == 12);
}

pub const RepeatKind = enum(u8) { count, auto_fill, auto_fit };

pub const TrackComponent = union(enum) {
    single: GridTrack,
    repeat: struct {
        kind: RepeatKind,
        count: u16 = 1,
        tracks: []const GridTrack,
    },

    pub const auto: TrackComponent = .{ .single = GridTrack.auto };
    pub const min_content: TrackComponent = .{ .single = GridTrack.min_content };
    pub const max_content: TrackComponent = .{ .single = GridTrack.max_content };

    pub fn track(t: GridTrack) TrackComponent {
        return .{ .single = t };
    }

    pub fn px(v: f32) TrackComponent {
        return .{ .single = GridTrack.px(v) };
    }

    pub fn percent(p: f32) TrackComponent {
        return .{ .single = GridTrack.percent(p) };
    }

    pub fn fr(share: f32) TrackComponent {
        return .{ .single = GridTrack.fr(share) };
    }

    pub fn minmax(min_tag: TrackTag, min_v: f32, max_tag: TrackTag, max_v: f32) TrackComponent {
        return .{ .single = GridTrack.minmax(min_tag, min_v, max_tag, max_v) };
    }

    pub fn fit_content_px(v: f32) TrackComponent {
        return .{ .single = GridTrack.fit_content_px(v) };
    }

    pub fn fit_content_percent(p: f32) TrackComponent {
        return .{ .single = GridTrack.fit_content_percent(p) };
    }

    pub fn repeat_count(n: u16, tracks: []const GridTrack) TrackComponent {
        return .{ .repeat = .{ .kind = .count, .count = n, .tracks = tracks } };
    }

    pub fn repeat_auto_fill(tracks: []const GridTrack) TrackComponent {
        return .{ .repeat = .{ .kind = .auto_fill, .count = 1, .tracks = tracks } };
    }

    pub fn repeat_auto_fit(tracks: []const GridTrack) TrackComponent {
        return .{ .repeat = .{ .kind = .auto_fit, .count = 1, .tracks = tracks } };
    }
};

pub const GridPlacementKind = enum(u2) { auto, line, span };

/// Compact 4-byte line placement (auto, 1-based +/- line index, or span N).
pub const GridPlacement = bitpack struct(u32) {
    kind: GridPlacementKind = .auto,
    value: i30 = 0,

    pub const auto: GridPlacement = .{};

    pub fn line(n: i30) GridPlacement {
        return .{ .kind = .line, .value = n };
    }

    pub fn span(n: i30) GridPlacement {
        return .{ .kind = .span, .value = n };
    }

    pub fn eql(a: GridPlacement, b: GridPlacement) bool {
        return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
    }
};

comptime {
    std.debug.assert(@sizeOf(GridPlacement) == 4);
}

pub const GridLine = extern struct {
    start: GridPlacement = .{},
    end: GridPlacement = .{},

    pub const auto: GridLine = .{};

    pub fn start_line(n: i30) GridLine {
        return .{ .start = GridPlacement.line(n), .end = .auto };
    }

    pub fn end_line(n: i30) GridLine {
        return .{ .start = .auto, .end = GridPlacement.line(n) };
    }

    pub fn span(n: i30) GridLine {
        return .{ .start = GridPlacement.span(n), .end = .auto };
    }

    pub fn range(s: i30, e: i30) GridLine {
        return .{ .start = GridPlacement.line(s), .end = GridPlacement.line(e) };
    }

    pub fn eql(a: GridLine, b: GridLine) bool {
        return a.start.eql(b.start) and a.end.eql(b.end);
    }
};

pub const RepeatSpan = extern struct {
    track_start: u32 = 0,
    track_len: u16 = 0,
    count: u16 = 1,
    kind: RepeatKind = .count,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

// --- Authoring Struct (levi.Style) + Fluent Builder ---

pub const Style = struct {
    display: Display = .flex,
    direction: FlexDirection = .row,
    flex_wrap: FlexWrap = .no_wrap,
    position: Position = .static,
    box_sizing: BoxSizing = .border_box,
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    contain_size: bool = false,

    justify_content: JustifyContent = .flex_start,
    align_items: AlignItems = .stretch,
    align_self: AlignSelf = .auto,
    align_content: AlignContent = .stretch,
    justify_items: AlignItems = .stretch,
    justify_self: AlignSelf = .auto,

    width: Dimension = .auto,
    height: Dimension = .auto,
    min_width: Dimension = .auto,
    min_height: Dimension = .auto,
    max_width: Dimension = .auto,
    max_height: Dimension = .auto,

    padding: Edges(Length) = .all(.zero),
    border: Edges(Length) = .all(.zero),
    margin: Edges(LengthAuto) = .all(.zero),
    insets: Edges(LengthAuto) = .all(.auto),

    gap_x: Length = .zero,
    gap_y: Length = .zero,

    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis: Dimension = .auto,
    aspect_ratio: ?f32 = null,
    order: i16 = 0,

    // Grid container & item properties (empty slices = 0 cold allocation)
    grid_template_cols: []const TrackComponent = &.{},
    grid_template_rows: []const TrackComponent = &.{},
    grid_auto_cols: []const GridTrack = &.{},
    grid_auto_rows: []const GridTrack = &.{},
    grid_auto_flow: GridAutoFlow = .row,
    grid_col: GridLine = .{},
    grid_row: GridLine = .{},

    // --- Layout presets ---

    pub inline fn flex_row() Style {
        return .{ .display = .flex, .direction = .row };
    }

    pub inline fn flex_col() Style {
        return .{ .display = .flex, .direction = .column };
    }

    pub inline fn row() Style {
        return flex_row();
    }

    pub inline fn col() Style {
        return flex_col();
    }

    pub inline fn block() Style {
        return .{ .display = .block };
    }

    pub inline fn grid() Style {
        return .{ .display = .grid };
    }

    pub inline fn hidden() Style {
        return .{ .display = .none };
    }

    // --- Sizing ---

    pub inline fn w(s: Style, d: Dimension) Style {
        var r = s;
        r.width = d;
        return r;
    }

    pub inline fn h(s: Style, d: Dimension) Style {
        var r = s;
        r.height = d;
        return r;
    }

    pub inline fn w_px(s: Style, v: f32) Style {
        return s.w(.{ .px = v });
    }

    pub inline fn h_px(s: Style, v: f32) Style {
        return s.h(.{ .px = v });
    }

    pub inline fn w_pct(s: Style, pct: f32) Style {
        return s.w(.{ .percent = pct });
    }

    pub inline fn h_pct(s: Style, pct: f32) Style {
        return s.h(.{ .percent = pct });
    }

    pub inline fn w_full(s: Style) Style {
        return s.w(.{ .percent = 1.0 });
    }

    pub inline fn h_full(s: Style) Style {
        return s.h(.{ .percent = 1.0 });
    }

    pub inline fn w_rem(s: Style, v: f32) Style {
        return s.w(.{ .rem = v });
    }

    pub inline fn h_rem(s: Style, v: f32) Style {
        return s.h(.{ .rem = v });
    }

    pub inline fn size_px(s: Style, w_val: f32, h_val: f32) Style {
        return s.w_px(w_val).h_px(h_val);
    }

    pub inline fn min_w(s: Style, d: Dimension) Style {
        var r = s;
        r.min_width = d;
        return r;
    }

    pub inline fn max_w(s: Style, d: Dimension) Style {
        var r = s;
        r.max_width = d;
        return r;
    }

    pub inline fn min_h(s: Style, d: Dimension) Style {
        var r = s;
        r.min_height = d;
        return r;
    }

    pub inline fn max_h(s: Style, d: Dimension) Style {
        var r = s;
        r.max_height = d;
        return r;
    }

    // --- Padding, Margin, Border, Gap ---

    pub inline fn p(s: Style, l: Length) Style {
        var r = s;
        r.padding = .all(l);
        return r;
    }

    pub inline fn px(s: Style, l: Length) Style {
        var r = s;
        r.padding.left = l;
        r.padding.right = l;
        return r;
    }

    pub inline fn py(s: Style, l: Length) Style {
        var r = s;
        r.padding.top = l;
        r.padding.bottom = l;
        return r;
    }

    pub inline fn pad(s: Style, e: Edges(Length)) Style {
        var r = s;
        r.padding = e;
        return r;
    }

    pub inline fn pad_all(s: Style, l: Length) Style {
        return s.p(l);
    }

    pub inline fn pad_xy(s: Style, x: Length, y: Length) Style {
        return s.pad(.xy(x, y));
    }

    pub inline fn m(s: Style, l: LengthAuto) Style {
        var r = s;
        r.margin = .all(l);
        return r;
    }

    pub inline fn mx(s: Style, l: LengthAuto) Style {
        var r = s;
        r.margin.left = l;
        r.margin.right = l;
        return r;
    }

    pub inline fn my(s: Style, l: LengthAuto) Style {
        var r = s;
        r.margin.top = l;
        r.margin.bottom = l;
        return r;
    }

    pub inline fn margin_all(s: Style, l: LengthAuto) Style {
        return s.m(l);
    }

    pub inline fn margin_edges(s: Style, e: Edges(LengthAuto)) Style {
        var r = s;
        r.margin = e;
        return r;
    }

    pub inline fn margin_x_auto(s: Style) Style {
        return s.mx(.auto);
    }

    pub inline fn border_all(s: Style, l: Length) Style {
        var r = s;
        r.border = .all(l);
        return r;
    }

    pub inline fn border_edges(s: Style, e: Edges(Length)) Style {
        var r = s;
        r.border = e;
        return r;
    }

    pub inline fn gap(s: Style, l: Length) Style {
        var r = s;
        r.gap_x = l;
        r.gap_y = l;
        return r;
    }

    pub inline fn gap_xy(s: Style, x: Length, y: Length) Style {
        var r = s;
        r.gap_x = x;
        r.gap_y = y;
        return r;
    }

    // --- Flex weights, wrapping, alignment ---

    pub inline fn dir(s: Style, d: FlexDirection) Style {
        var r = s;
        r.direction = d;
        return r;
    }

    pub inline fn grow(s: Style, weight: f32) Style {
        var r = s;
        r.flex_grow = weight;
        return r;
    }

    pub inline fn shrink(s: Style, weight: f32) Style {
        var r = s;
        r.flex_shrink = weight;
        return r;
    }

    pub inline fn basis(s: Style, d: Dimension) Style {
        var r = s;
        r.flex_basis = d;
        return r;
    }

    pub inline fn flex_1(s: Style) Style {
        return s.grow(1).shrink(1).basis(.{ .px = 0 });
    }

    pub inline fn wrap(s: Style, mode: FlexWrap) Style {
        var r = s;
        r.flex_wrap = mode;
        return r;
    }

    pub inline fn wrap_items(s: Style, mode: FlexWrap) Style {
        return s.wrap(mode);
    }

    pub inline fn justify(s: Style, j: JustifyContent) Style {
        var r = s;
        r.justify_content = j;
        return r;
    }

    pub inline fn items(s: Style, a: AlignItems) Style {
        var r = s;
        r.align_items = a;
        return r;
    }

    pub inline fn self(s: Style, a: AlignSelf) Style {
        var r = s;
        r.align_self = a;
        return r;
    }

    pub inline fn content(s: Style, a: AlignContent) Style {
        var r = s;
        r.align_content = a;
        return r;
    }

    pub inline fn set_order(s: Style, o: i16) Style {
        var r = s;
        r.order = o;
        return r;
    }

    // --- Positioning, overflow, aspect, box sizing ---

    pub inline fn rel(s: Style) Style {
        var r = s;
        r.position = .relative;
        return r;
    }

    pub inline fn abs(s: Style) Style {
        var r = s;
        r.position = .absolute;
        return r;
    }

    pub inline fn pos(s: Style, p_val: Position) Style {
        var r = s;
        r.position = p_val;
        return r;
    }

    pub inline fn inset(s: Style, e: Edges(LengthAuto)) Style {
        var r = s;
        r.insets = e;
        return r;
    }

    pub inline fn inset_all(s: Style, l: LengthAuto) Style {
        return s.inset(.all(l));
    }

    pub inline fn inset_trbl(
        s: Style,
        t: LengthAuto,
        r_val: LengthAuto,
        b: LengthAuto,
        l: LengthAuto,
    ) Style {
        return s.inset(.trbl(t, r_val, b, l));
    }

    pub inline fn overflow(s: Style, o: Overflow) Style {
        var r = s;
        r.overflow_x = o;
        r.overflow_y = o;
        return r;
    }

    pub inline fn overflow_xy(s: Style, x: Overflow, y: Overflow) Style {
        var r = s;
        r.overflow_x = x;
        r.overflow_y = y;
        return r;
    }

    pub inline fn aspect(s: Style, ratio: f32) Style {
        var r = s;
        r.aspect_ratio = ratio;
        return r;
    }

    pub inline fn sizing(s: Style, bs: BoxSizing) Style {
        var r = s;
        r.box_sizing = bs;
        return r;
    }

    // --- CSS Grid container & item builders ---

    pub inline fn grid_cols(s: Style, cols: []const TrackComponent) Style {
        var r = s;
        r.grid_template_cols = cols;
        return r;
    }

    pub inline fn grid_rows(s: Style, rows: []const TrackComponent) Style {
        var r = s;
        r.grid_template_rows = rows;
        return r;
    }

    pub inline fn auto_cols(s: Style, cols: []const GridTrack) Style {
        var r = s;
        r.grid_auto_cols = cols;
        return r;
    }

    pub inline fn auto_rows(s: Style, rows: []const GridTrack) Style {
        var r = s;
        r.grid_auto_rows = rows;
        return r;
    }

    pub inline fn auto_flow(s: Style, flow: GridAutoFlow) Style {
        var r = s;
        r.grid_auto_flow = flow;
        return r;
    }

    pub inline fn grid_flow(s: Style, flow: GridAutoFlow) Style {
        return s.auto_flow(flow);
    }

    pub inline fn row_gap(s: Style, l: Length) Style {
        var r = s;
        r.gap_y = l;
        return r;
    }

    pub inline fn col_gap(s: Style, l: Length) Style {
        var r = s;
        r.gap_x = l;
        return r;
    }

    pub inline fn col_start(s: Style, line_idx: i16) Style {
        var r = s;
        if (r.grid_col.start.kind == .span and r.grid_col.end.kind == .auto) {
            r.grid_col.end = r.grid_col.start;
        }
        r.grid_col.start = GridPlacement.line(line_idx);
        return r;
    }

    pub inline fn col_end(s: Style, line_idx: i16) Style {
        var r = s;
        r.grid_col.end = GridPlacement.line(line_idx);
        return r;
    }

    pub inline fn col_span(s: Style, count: u16) Style {
        var r = s;
        if (r.grid_col.start.kind == .line) {
            r.grid_col.end = GridPlacement.span(count);
        } else {
            r.grid_col.start = GridPlacement.span(count);
        }
        return r;
    }

    pub inline fn col_range(s: Style, start_line: i16, end_line: i16) Style {
        var r = s;
        r.grid_col = GridLine.range(start_line, end_line);
        return r;
    }

    pub inline fn row_start(s: Style, line_idx: i16) Style {
        var r = s;
        if (r.grid_row.start.kind == .span and r.grid_row.end.kind == .auto) {
            r.grid_row.end = r.grid_row.start;
        }
        r.grid_row.start = GridPlacement.line(line_idx);
        return r;
    }

    pub inline fn row_end(s: Style, line_idx: i16) Style {
        var r = s;
        r.grid_row.end = GridPlacement.line(line_idx);
        return r;
    }

    pub inline fn row_span(s: Style, count: u16) Style {
        var r = s;
        if (r.grid_row.start.kind == .line) {
            r.grid_row.end = GridPlacement.span(count);
        } else {
            r.grid_row.start = GridPlacement.span(count);
        }
        return r;
    }

    pub inline fn row_range(s: Style, start_line: i16, end_line: i16) Style {
        var r = s;
        r.grid_row = GridLine.range(start_line, end_line);
        return r;
    }

    pub inline fn set_justify_items(s: Style, a: AlignItems) Style {
        var r = s;
        r.justify_items = a;
        return r;
    }

    pub inline fn set_justify_self(s: Style, a: AlignSelf) Style {
        var r = s;
        r.justify_self = a;
        return r;
    }

    pub inline fn j_items(s: Style, a: AlignItems) Style {
        return s.set_justify_items(a);
    }

    pub inline fn j_self(s: Style, a: AlignSelf) Style {
        return s.set_justify_self(a);
    }

    pub inline fn place_items(s: Style, align_v: AlignItems, justify_v: AlignItems) Style {
        var r = s;
        r.align_items = align_v;
        r.justify_items = justify_v;
        return r;
    }

    pub inline fn place_self(s: Style, align_v: AlignSelf, justify_v: AlignSelf) Style {
        var r = s;
        r.align_self = align_v;
        r.justify_self = justify_v;
        return r;
    }

    pub inline fn place_content(s: Style, align_v: AlignContent, justify_v: JustifyContent) Style {
        var r = s;
        r.align_content = align_v;
        r.justify_content = justify_v;
        return r;
    }
};

// --- Hot / Cold SoA Representation ---

pub const ColdIndex = enum(u32) { none = std.math.maxInt(u32), _ };
pub const GridIndex = enum(u32) { none = std.math.maxInt(u32), _ };
pub const OverflowIndex = enum(u32) { none = std.math.maxInt(u32), _ };

/// 2-bit inline tag for width, height, min_w, min_h, max_w, max_h, gap_x, gap_y.
/// `.cold` spills `.rem`, `.min_content`, `.max_content`, `.fit_content_*`, or values
/// outside exact `f16` range into `OverflowSizes`.
pub const InlineDimTag = enum(u2) { auto, px, percent, cold };

pub const LenTags = bitpack struct(u16) {
    width: InlineDimTag = .auto,
    height: InlineDimTag = .auto,
    min_w: InlineDimTag = .auto,
    min_h: InlineDimTag = .auto,
    max_w: InlineDimTag = .auto,
    max_h: InlineDimTag = .auto,
    gap_x: InlineDimTag = .px,
    gap_y: InlineDimTag = .px,
};

pub const BoxFlags = bitpack struct(u8) {
    display: Display = .flex,
    direction: FlexDirection = .row,
    wrap: FlexWrap = .no_wrap,
    position: Position = .static,
};

pub const FlowFlags = bitpack struct(u8) {
    overflow_x: Overflow = .visible,
    overflow_y: Overflow = .visible,
    /// Bit i = 1 means padding[i] is `.percent`; 0 means `.px`.
    pad_pct_mask: u4 = 0,
};

pub const AlignFlags = bitpack struct(u16) {
    justify_content: JustifyContent = .flex_start,
    align_items: AlignItems = .stretch,
    align_self: AlignSelf = .auto,
    align_content: AlignContent = .stretch,
    box_sizing: BoxSizing = .border_box,
    basis_is_zero: bool = false,
    contain_size: bool = false,
    _reserved: u1 = 0,
};

pub const ColdFlags = bitpack struct(u16) {
    has_margin: bool = false,
    has_inset: bool = false,
    has_border: bool = false,
    has_aspect: bool = false,
    has_exact_flex: bool = false,
    has_flex_basis: bool = false,
    has_grid_placement: bool = false,
    has_grid_align: bool = false,
    has_overflow_sizes: bool = false,
    has_order: bool = false,
    has_rem: bool = false,
    _reserved: u5 = 0,

    pub fn any(self: ColdFlags) bool {
        return @as(u16, @bitCast(self)) != 0;
    }
};

pub const HotStyle = extern struct {
    width_val: f32 = 0,
    height_val: f32 = 0,
    min_w_f16: f16 = 0,
    min_h_f16: f16 = 0,
    max_w_f16: f16 = 0,
    max_h_f16: f16 = 0,
    pad_f16: [4]f16 = .{ 0, 0, 0, 0 },
    gap_x_f16: f16 = 0,
    gap_y_f16: f16 = 0,
    flex_grow_f16: f16 = 0,
    flex_shrink_f16: f16 = 1,
    len_tags: LenTags = .{},
    box_flags: BoxFlags = .{},
    flow_flags: FlowFlags = .{},
    align_flags: AlignFlags = .{},
    cold_flags: ColdFlags = .{},
    cold_index: ColdIndex = .none,
    grid_index: GridIndex = .none,

    pub fn hot_eql(a: HotStyle, b: HotStyle) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a)[0..40], std.mem.asBytes(&b)[0..40]);
    }
};

comptime {
    std.debug.assert(@sizeOf(HotStyle) == 48);
}

pub const EdgeTags = bitpack struct(u8) {
    left: u2 = 0,
    right: u2 = 0,
    top: u2 = 0,
    bottom: u2 = 0,
};

pub const GridAlignFlags = bitpack struct(u8) {
    justify_items: AlignItems = .stretch,
    justify_self: AlignSelf = .auto,
    _pad: u2 = 0,
};

pub const GridFlowFlags = bitpack struct(u8) {
    auto_flow: GridAutoFlow = .row,
    _pad: u6 = 0,
};
/// Cold box record allocated only when `HotStyle.cold_flags.any()` is true.
pub const BoxCold = extern struct {
    margin: [4]f32 = .{ 0, 0, 0, 0 },
    inset: [4]f32 = .{ 0, 0, 0, 0 },
    border: [4]f32 = .{ 0, 0, 0, 0 },
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_basis_val: f32 = 0,
    aspect_ratio: f32 = 0,
    grid_col: GridLine = .{},
    grid_row: GridLine = .{},
    overflow_index: OverflowIndex = .none,
    order: i16 = 0,
    margin_tags: EdgeTags = .{},
    inset_tags: EdgeTags = .{},
    border_tags: EdgeTags = .{},
    flex_basis_tag: u8 = 0,
    grid_align: GridAlignFlags = .{},
    _pad: [3]u8 = @splat(0),

    pub fn eql(a: BoxCold, b: BoxCold) bool {
        var ca = a;
        var cb = b;
        ca.overflow_index = .none;
        cb.overflow_index = .none;
        return std.mem.eql(u8, std.mem.asBytes(&ca), std.mem.asBytes(&cb));
    }
};

/// Full-precision overflow record for rem, intrinsic keywords, or non-f16 values.
pub const OverflowSizes = struct {
    width: Dimension = .auto,
    height: Dimension = .auto,
    min_width: Dimension = .auto,
    min_height: Dimension = .auto,
    max_width: Dimension = .auto,
    max_height: Dimension = .auto,
    gap_x: Length = .zero,
    gap_y: Length = .zero,
    padding: Edges(Length) = .all(.zero),

    pub fn eql(a: OverflowSizes, b: OverflowSizes) bool {
        return a.width.eql(b.width) and
            a.height.eql(b.height) and
            a.min_width.eql(b.min_width) and
            a.min_height.eql(b.min_height) and
            a.max_width.eql(b.max_width) and
            a.max_height.eql(b.max_height) and
            a.gap_x.eql(b.gap_x) and
            a.gap_y.eql(b.gap_y) and
            a.padding.left.eql(b.padding.left) and
            a.padding.right.eql(b.padding.right) and
            a.padding.top.eql(b.padding.top) and
            a.padding.bottom.eql(b.padding.bottom);
    }
};

/// Grid cold placeholder (48 bytes exact, allocated only when `display == .grid`, WP6).
pub const GridCold = extern struct {
    template_cols_start: u32 = 0,
    template_rows_start: u32 = 0,
    auto_cols_start: u32 = 0,
    auto_rows_start: u32 = 0,
    repeat_cols_start: u32 = 0,
    repeat_rows_start: u32 = 0,
    template_cols_len: u16 = 0,
    template_rows_len: u16 = 0,
    auto_cols_len: u16 = 0,
    auto_rows_len: u16 = 0,
    repeat_cols_len: u16 = 0,
    repeat_rows_len: u16 = 0,
    auto_flow: GridFlowFlags = .{},
    _pad: [11]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(GridCold) == 48);
}

/// Canonicalize `-0.0` to `+0.0` so bit comparisons stay deterministic.
pub inline fn canon_f32(v: f32) f32 {
    return if (v == 0) 0.0 else v;
}

/// Returns an exact `f16` representation iff `v` round-trips cleanly without precision loss.
pub fn pack_f16_exact(v: f32) ?f16 {
    if (!std.math.isFinite(v)) return null;
    const c = canon_f32(v);
    const h: f16 = @floatCast(c);
    if (@as(f32, @floatCast(h)) == c) return h;
    return null;
}

pub const PackedStyle = struct {
    hot: HotStyle = .{},
    cold: ?BoxCold = null,
    overflow: ?OverflowSizes = null,
};

fn encode_length_auto_tag(v: LengthAuto) u2 {
    return switch (v) {
        .auto => 0,
        .px => 1,
        .percent => 2,
        .rem => 3,
    };
}

fn encode_length_auto_val(v: LengthAuto) f32 {
    return switch (v) {
        .auto => 0,
        .px => |x| canon_f32(x),
        .percent => |x| canon_f32(x),
        .rem => |x| canon_f32(x),
    };
}

pub fn decode_length_auto(tag: u2, val: f32) LengthAuto {
    return switch (tag) {
        0 => .auto,
        1 => .{ .px = val },
        2 => .{ .percent = val },
        3 => .{ .rem = val },
    };
}

fn encode_length_tag(v: Length) u2 {
    return switch (v) {
        .px => 0,
        .percent => 1,
        .rem => 2,
    };
}

fn encode_length_val(v: Length) f32 {
    return switch (v) {
        .px => |x| canon_f32(x),
        .percent => |x| canon_f32(x),
        .rem => |x| canon_f32(x),
    };
}

pub fn decode_length(tag: u2, val: f32) Length {
    return switch (tag) {
        0 => .{ .px = val },
        1 => .{ .percent = val },
        else => .{ .rem = val },
    };
}

fn encode_dim_tag(d: Dimension) u8 {
    return switch (d) {
        .auto => 0,
        .px => 1,
        .percent => 2,
        .rem => 3,
        .min_content => 4,
        .max_content => 5,
        .fit_content_px => 6,
        .fit_content_percent => 7,
    };
}

fn encode_dim_val(d: Dimension) f32 {
    return switch (d) {
        .auto, .min_content, .max_content => 0,
        .px => |v| canon_f32(v),
        .percent => |v| canon_f32(v),
        .rem => |v| canon_f32(v),
        .fit_content_px => |v| canon_f32(v),
        .fit_content_percent => |v| canon_f32(v),
    };
}

pub fn decode_dim(tag: u8, val: f32) Dimension {
    return switch (tag) {
        0 => .auto,
        1 => .{ .px = val },
        2 => .{ .percent = val },
        3 => .{ .rem = val },
        4 => .min_content,
        5 => .max_content,
        6 => .{ .fit_content_px = val },
        7 => .{ .fit_content_percent = val },
        else => .auto,
    };
}

fn pack_dim_f32(d: Dimension, out_val: *f32, needs_overflow: *bool, has_rem: *bool) InlineDimTag {
    switch (d) {
        .auto => {
            out_val.* = 0;
            return .auto;
        },
        .px => |v| {
            out_val.* = canon_f32(v);
            return .px;
        },
        .percent => |v| {
            out_val.* = canon_f32(v);
            return .percent;
        },
        .rem => {
            out_val.* = 0;
            needs_overflow.* = true;
            has_rem.* = true;
            return .cold;
        },
        .min_content, .max_content, .fit_content_px, .fit_content_percent => {
            out_val.* = 0;
            needs_overflow.* = true;
            return .cold;
        },
    }
}

fn pack_dim_f16(d: Dimension, out_val: *f16, needs_overflow: *bool, has_rem: *bool) InlineDimTag {
    switch (d) {
        .auto => {
            out_val.* = 0;
            return .auto;
        },
        .px => |v| {
            if (pack_f16_exact(v)) |h| {
                out_val.* = h;
                return .px;
            }
            out_val.* = 0;
            needs_overflow.* = true;
            return .cold;
        },
        .percent => |v| {
            if (pack_f16_exact(v)) |h| {
                out_val.* = h;
                return .percent;
            }
            out_val.* = 0;
            needs_overflow.* = true;
            return .cold;
        },
        .rem => {
            out_val.* = 0;
            needs_overflow.* = true;
            has_rem.* = true;
            return .cold;
        },
        .min_content, .max_content, .fit_content_px, .fit_content_percent => {
            out_val.* = 0;
            needs_overflow.* = true;
            return .cold;
        },
    }
}

fn pack_len_f16(l: Length, out_val: *f16, needs_overflow: *bool, has_rem: *bool) InlineDimTag {
    switch (l) {
        .px => |v| {
            if (pack_f16_exact(v)) |h| {
                out_val.* = h;
                return .px;
            }
            out_val.* = 0;
            needs_overflow.* = true;
            return .cold;
        },
        .percent => |v| {
            if (pack_f16_exact(v)) |h| {
                out_val.* = h;
                return .percent;
            }
            out_val.* = 0;
            needs_overflow.* = true;
            return .cold;
        },
        .rem => {
            out_val.* = 0;
            needs_overflow.* = true;
            has_rem.* = true;
            return .cold;
        },
    }
}

/// Packs an authoring `Style` into a 48-byte `HotStyle` and optional cold records.
pub fn pack(s: Style) PackedStyle {
    var hot: HotStyle = .{
        .box_flags = .{
            .display = s.display,
            .direction = s.direction,
            .wrap = s.flex_wrap,
            .position = s.position,
        },
        .flow_flags = .{
            .overflow_x = s.overflow_x,
            .overflow_y = s.overflow_y,
            .pad_pct_mask = 0,
        },
        .align_flags = .{
            .justify_content = s.justify_content,
            .align_items = s.align_items,
            .align_self = s.align_self,
            .align_content = s.align_content,
            .box_sizing = s.box_sizing,
            .basis_is_zero = switch (s.flex_basis) {
                .px => |v| v == 0,
                else => false,
            },
            .contain_size = s.contain_size,
        },
    };

    var needs_overflow = false;
    var has_rem = false;

    hot.len_tags.width = pack_dim_f32(s.width, &hot.width_val, &needs_overflow, &has_rem);
    hot.len_tags.height = pack_dim_f32(s.height, &hot.height_val, &needs_overflow, &has_rem);
    hot.len_tags.min_w = pack_dim_f16(s.min_width, &hot.min_w_f16, &needs_overflow, &has_rem);
    hot.len_tags.min_h = pack_dim_f16(s.min_height, &hot.min_h_f16, &needs_overflow, &has_rem);
    hot.len_tags.max_w = pack_dim_f16(s.max_width, &hot.max_w_f16, &needs_overflow, &has_rem);
    hot.len_tags.max_h = pack_dim_f16(s.max_height, &hot.max_h_f16, &needs_overflow, &has_rem);
    hot.len_tags.gap_x = pack_len_f16(s.gap_x, &hot.gap_x_f16, &needs_overflow, &has_rem);
    hot.len_tags.gap_y = pack_len_f16(s.gap_y, &hot.gap_y_f16, &needs_overflow, &has_rem);

    const pad_arr = s.padding.as_array();
    var pad_mask: u4 = 0;
    for (pad_arr, 0..) |edge, i| {
        const bit: u4 = @as(u4, 1) << @intCast(i);
        switch (edge) {
            .px => |v| {
                if (pack_f16_exact(v)) |h| {
                    hot.pad_f16[i] = h;
                } else {
                    needs_overflow = true;
                }
            },
            .percent => |v| {
                if (pack_f16_exact(v)) |h| {
                    hot.pad_f16[i] = h;
                    pad_mask |= bit;
                } else {
                    needs_overflow = true;
                }
            },
            .rem => {
                needs_overflow = true;
                has_rem = true;
            },
        }
    }
    hot.flow_flags.pad_pct_mask = pad_mask;

    var cold: BoxCold = .{};

    if (pack_f16_exact(s.flex_grow)) |g| {
        hot.flex_grow_f16 = g;
    } else {
        hot.cold_flags.has_exact_flex = true;
        cold.flex_grow = canon_f32(s.flex_grow);
    }
    if (pack_f16_exact(s.flex_shrink)) |sh| {
        hot.flex_shrink_f16 = sh;
    } else {
        hot.cold_flags.has_exact_flex = true;
        cold.flex_shrink = canon_f32(s.flex_shrink);
    }
    if (hot.cold_flags.has_exact_flex) {
        cold.flex_grow = canon_f32(s.flex_grow);
        cold.flex_shrink = canon_f32(s.flex_shrink);
    }

    const basis_inline = s.flex_basis == .auto or hot.align_flags.basis_is_zero;
    if (!basis_inline) {
        hot.cold_flags.has_flex_basis = true;
        cold.flex_basis_tag = encode_dim_tag(s.flex_basis);
        cold.flex_basis_val = encode_dim_val(s.flex_basis);
        if (s.flex_basis == .rem) has_rem = true;
    }

    const m_arr = s.margin.as_array();
    if (!m_arr[0].is_zero_px() or !m_arr[1].is_zero_px() or
        !m_arr[2].is_zero_px() or !m_arr[3].is_zero_px())
    {
        hot.cold_flags.has_margin = true;
        cold.margin = .{
            encode_length_auto_val(m_arr[0]),
            encode_length_auto_val(m_arr[1]),
            encode_length_auto_val(m_arr[2]),
            encode_length_auto_val(m_arr[3]),
        };
        cold.margin_tags = .{
            .left = encode_length_auto_tag(m_arr[0]),
            .right = encode_length_auto_tag(m_arr[1]),
            .top = encode_length_auto_tag(m_arr[2]),
            .bottom = encode_length_auto_tag(m_arr[3]),
        };
        for (m_arr) |e| {
            if (e == .rem) has_rem = true;
        }
    }

    const in_arr = s.insets.as_array();
    if (!in_arr[0].is_auto() or !in_arr[1].is_auto() or
        !in_arr[2].is_auto() or !in_arr[3].is_auto())
    {
        hot.cold_flags.has_inset = true;
        cold.inset = .{
            encode_length_auto_val(in_arr[0]),
            encode_length_auto_val(in_arr[1]),
            encode_length_auto_val(in_arr[2]),
            encode_length_auto_val(in_arr[3]),
        };
        cold.inset_tags = .{
            .left = encode_length_auto_tag(in_arr[0]),
            .right = encode_length_auto_tag(in_arr[1]),
            .top = encode_length_auto_tag(in_arr[2]),
            .bottom = encode_length_auto_tag(in_arr[3]),
        };
        for (in_arr) |e| {
            if (e == .rem) has_rem = true;
        }
    }

    const b_arr = s.border.as_array();
    if (!b_arr[0].is_zero() or !b_arr[1].is_zero() or
        !b_arr[2].is_zero() or !b_arr[3].is_zero())
    {
        hot.cold_flags.has_border = true;
        cold.border = .{
            encode_length_val(b_arr[0]),
            encode_length_val(b_arr[1]),
            encode_length_val(b_arr[2]),
            encode_length_val(b_arr[3]),
        };
        cold.border_tags = .{
            .left = encode_length_tag(b_arr[0]),
            .right = encode_length_tag(b_arr[1]),
            .top = encode_length_tag(b_arr[2]),
            .bottom = encode_length_tag(b_arr[3]),
        };
        for (b_arr) |e| {
            if (e == .rem) has_rem = true;
        }
    }

    if (s.aspect_ratio) |ar| {
        if (std.math.isFinite(ar) and ar > 0) {
            hot.cold_flags.has_aspect = true;
            cold.aspect_ratio = canon_f32(ar);
        }
    }

    if (s.order != 0) {
        hot.cold_flags.has_order = true;
        cold.order = s.order;
    }

    if (s.grid_col.start.kind != .auto or s.grid_col.end.kind != .auto or
        s.grid_row.start.kind != .auto or s.grid_row.end.kind != .auto)
    {
        hot.cold_flags.has_grid_placement = true;
        cold.grid_col = s.grid_col;
        cold.grid_row = s.grid_row;
    }

    if (s.justify_items != .stretch or s.justify_self != .auto) {
        hot.cold_flags.has_grid_align = true;
        cold.grid_align = .{
            .justify_items = s.justify_items,
            .justify_self = s.justify_self,
        };
    }

    if (needs_overflow) {
        hot.cold_flags.has_overflow_sizes = true;
    }
    if (has_rem) {
        hot.cold_flags.has_rem = true;
    }

    const overflow_rec: ?OverflowSizes = if (needs_overflow) .{
        .width = s.width,
        .height = s.height,
        .min_width = s.min_width,
        .min_height = s.min_height,
        .max_width = s.max_width,
        .max_height = s.max_height,
        .gap_x = s.gap_x,
        .gap_y = s.gap_y,
        .padding = s.padding,
    } else null;

    return .{
        .hot = hot,
        .cold = if (hot.cold_flags.any()) cold else null,
        .overflow = overflow_rec,
    };
}

/// Decoded read-only view of a node's style (unpacked on the stack during solve).
pub const DecodedStyle = struct {
    display: Display,
    direction: FlexDirection,
    flex_wrap: FlexWrap,
    position: Position,
    box_sizing: BoxSizing,
    overflow_x: Overflow,
    overflow_y: Overflow,
    contain_size: bool,

    justify_content: JustifyContent,
    align_items: AlignItems,
    align_self: AlignSelf,
    align_content: AlignContent,
    justify_items: AlignItems = .stretch,
    justify_self: AlignSelf = .auto,

    width: Dimension,
    height: Dimension,
    min_width: Dimension,
    min_height: Dimension,
    max_width: Dimension,
    max_height: Dimension,

    padding: Edges(Length),
    border: Edges(Length),
    margin: Edges(LengthAuto),
    insets: Edges(LengthAuto),

    gap_x: Length,
    gap_y: Length,

    flex_grow: f32,
    flex_shrink: f32,
    flex_basis: Dimension,
    aspect_ratio: ?f32,
    order: i16,
    grid_col: GridLine = .{},
    grid_row: GridLine = .{},
};

fn unpack_dim_f32(
    tag: InlineDimTag,
    val: f32,
    ov: ?*const OverflowSizes,
    comptime field: []const u8,
) Dimension {
    return switch (tag) {
        .auto => .auto,
        .px => .{ .px = val },
        .percent => .{ .percent = val },
        .cold => if (ov) |o| @field(o, field) else .auto,
    };
}

fn unpack_dim_f16(
    tag: InlineDimTag,
    val: f16,
    ov: ?*const OverflowSizes,
    comptime field: []const u8,
) Dimension {
    return switch (tag) {
        .auto => .auto,
        .px => .{ .px = @floatCast(val) },
        .percent => .{ .percent = @floatCast(val) },
        .cold => if (ov) |o| @field(o, field) else .auto,
    };
}

fn unpack_len_f16(
    tag: InlineDimTag,
    val: f16,
    ov: ?*const OverflowSizes,
    comptime field: []const u8,
) Length {
    return switch (tag) {
        .px => .{ .px = @floatCast(val) },
        .percent => .{ .percent = @floatCast(val) },
        .auto => .zero,
        .cold => if (ov) |o| @field(o, field) else .zero,
    };
}

pub inline fn unpack(
    hot: HotStyle,
    cold: ?*const BoxCold,
    ov: ?*const OverflowSizes,
) DecodedStyle {
    const padding: Edges(Length) = if (hot.cold_flags.has_overflow_sizes and ov != null)
        ov.?.padding
    else blk: {
        const mask = hot.flow_flags.pad_pct_mask;
        var arr: [4]Length = undefined;
        inline for (0..4) |i| {
            const v: f32 = @floatCast(hot.pad_f16[i]);
            arr[i] = if ((mask & (@as(u4, 1) << i)) != 0)
                .{ .percent = v }
            else
                .{ .px = v };
        }
        break :blk .{ .left = arr[0], .right = arr[1], .top = arr[2], .bottom = arr[3] };
    };

    var border: Edges(Length) = .all(.zero);
    var margin: Edges(LengthAuto) = .all(.zero);
    var insets: Edges(LengthAuto) = .all(.auto);
    var flex_grow: f32 = @floatCast(hot.flex_grow_f16);
    var flex_shrink: f32 = @floatCast(hot.flex_shrink_f16);
    var flex_basis: Dimension = if (hot.align_flags.basis_is_zero) .{ .px = 0 } else .auto;
    var aspect_ratio: ?f32 = null;
    var order: i16 = 0;
    var grid_col: GridLine = .{};
    var grid_row: GridLine = .{};
    var justify_items: AlignItems = .stretch;
    var justify_self: AlignSelf = .auto;

    if (cold) |c| {
        if (hot.cold_flags.has_border) {
            border = .{
                .left = decode_length(c.border_tags.left, c.border[0]),
                .right = decode_length(c.border_tags.right, c.border[1]),
                .top = decode_length(c.border_tags.top, c.border[2]),
                .bottom = decode_length(c.border_tags.bottom, c.border[3]),
            };
        }
        if (hot.cold_flags.has_margin) {
            margin = .{
                .left = decode_length_auto(c.margin_tags.left, c.margin[0]),
                .right = decode_length_auto(c.margin_tags.right, c.margin[1]),
                .top = decode_length_auto(c.margin_tags.top, c.margin[2]),
                .bottom = decode_length_auto(c.margin_tags.bottom, c.margin[3]),
            };
        }
        if (hot.cold_flags.has_inset) {
            insets = .{
                .left = decode_length_auto(c.inset_tags.left, c.inset[0]),
                .right = decode_length_auto(c.inset_tags.right, c.inset[1]),
                .top = decode_length_auto(c.inset_tags.top, c.inset[2]),
                .bottom = decode_length_auto(c.inset_tags.bottom, c.inset[3]),
            };
        }
        if (hot.cold_flags.has_exact_flex) {
            flex_grow = c.flex_grow;
            flex_shrink = c.flex_shrink;
        }
        if (hot.cold_flags.has_flex_basis) {
            flex_basis = decode_dim(c.flex_basis_tag, c.flex_basis_val);
        }
        if (hot.cold_flags.has_aspect) {
            aspect_ratio = c.aspect_ratio;
        }
        if (hot.cold_flags.has_order) {
            order = c.order;
        }
        if (hot.cold_flags.has_grid_placement) {
            grid_col = c.grid_col;
            grid_row = c.grid_row;
        }
        if (hot.cold_flags.has_grid_align) {
            justify_items = c.grid_align.justify_items;
            justify_self = c.grid_align.justify_self;
        }
    }

    return .{
        .display = hot.box_flags.display,
        .direction = hot.box_flags.direction,
        .flex_wrap = hot.box_flags.wrap,
        .position = hot.box_flags.position,
        .box_sizing = hot.align_flags.box_sizing,
        .overflow_x = hot.flow_flags.overflow_x,
        .overflow_y = hot.flow_flags.overflow_y,
        .contain_size = hot.align_flags.contain_size,
        .justify_content = hot.align_flags.justify_content,
        .align_items = hot.align_flags.align_items,
        .align_self = hot.align_flags.align_self,
        .align_content = hot.align_flags.align_content,
        .justify_items = justify_items,
        .justify_self = justify_self,
        .width = unpack_dim_f32(hot.len_tags.width, hot.width_val, ov, "width"),
        .height = unpack_dim_f32(hot.len_tags.height, hot.height_val, ov, "height"),
        .min_width = unpack_dim_f16(hot.len_tags.min_w, hot.min_w_f16, ov, "min_width"),
        .min_height = unpack_dim_f16(hot.len_tags.min_h, hot.min_h_f16, ov, "min_height"),
        .max_width = unpack_dim_f16(hot.len_tags.max_w, hot.max_w_f16, ov, "max_width"),
        .max_height = unpack_dim_f16(hot.len_tags.max_h, hot.max_h_f16, ov, "max_height"),
        .padding = padding,
        .border = border,
        .margin = margin,
        .insets = insets,
        .gap_x = unpack_len_f16(hot.len_tags.gap_x, hot.gap_x_f16, ov, "gap_x"),
        .gap_y = unpack_len_f16(hot.len_tags.gap_y, hot.gap_y_f16, ov, "gap_y"),
        .flex_grow = flex_grow,
        .flex_shrink = flex_shrink,
        .flex_basis = flex_basis,
        .aspect_ratio = aspect_ratio,
        .order = order,
        .grid_col = grid_col,
        .grid_row = grid_row,
    };
}

test "levi style: HotStyle is 48 bytes and standard flex nodes need zero cold records" {
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(HotStyle));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(GridTrack));
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(GridPlacement));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(GridCold));

    const s = Style.flex_row()
        .w_px(300)
        .h_px(40)
        .p(.{ .px = 10 })
        .gap(.{ .px = 8 })
        .grow(1)
        .shrink(0)
        .basis(.{ .px = 0 })
        .justify(.space_between)
        .items(.center);
    const packed_s = pack(s);
    try std.testing.expect(packed_s.cold == null);
    try std.testing.expect(packed_s.overflow == null);

    const decoded = unpack(packed_s.hot, null, null);
    try std.testing.expectEqual(Display.flex, decoded.display);
    try std.testing.expectEqual(FlexDirection.row, decoded.direction);
    try std.testing.expect(decoded.width.eql(.{ .px = 300 }));
    try std.testing.expect(decoded.height.eql(.{ .px = 40 }));
    try std.testing.expect(decoded.padding.left.eql(.{ .px = 10 }));
    try std.testing.expect(decoded.gap_x.eql(.{ .px = 8 }));
    try std.testing.expectEqual(@as(f32, 1), decoded.flex_grow);
    try std.testing.expectEqual(@as(f32, 0), decoded.flex_shrink);
    try std.testing.expect(decoded.flex_basis.eql(.{ .px = 0 }));
}

test "levi style: rem, intrinsic, margin, inset, and non-f16 values round-trip via cold pools" {
    const s = Style.flex_col()
        .w_rem(2.5)
        .min_w(.min_content)
        .max_w(.{ .px = 2049.5 })
        .p(.{ .rem = 0.5 })
        .m(.auto)
        .abs()
        .inset_trbl(.{ .px = 4 }, .{ .percent = 0.1 }, .auto, .{ .rem = 1.0 })
        .grow(0.3333)
        .aspect(1.75)
        .set_order(-2);
    const p = pack(s);
    try std.testing.expect(p.cold != null);
    try std.testing.expect(p.overflow != null);
    try std.testing.expect(p.hot.cold_flags.has_rem);
    try std.testing.expect(p.hot.cold_flags.has_margin);
    try std.testing.expect(p.hot.cold_flags.has_inset);
    try std.testing.expect(p.hot.cold_flags.has_aspect);
    try std.testing.expect(p.hot.cold_flags.has_exact_flex);
    try std.testing.expect(p.hot.cold_flags.has_order);

    const d = unpack(p.hot, &p.cold.?, &p.overflow.?);
    try std.testing.expect(d.width.eql(.{ .rem = 2.5 }));
    try std.testing.expect(d.min_width.eql(.min_content));
    try std.testing.expect(d.max_width.eql(.{ .px = 2049.5 }));
    try std.testing.expect(d.padding.top.eql(.{ .rem = 0.5 }));
    try std.testing.expect(d.margin.left.is_auto());
    try std.testing.expect(d.insets.top.eql(.{ .px = 4 }));
    try std.testing.expect(d.insets.right.eql(.{ .percent = 0.1 }));
    try std.testing.expect(d.insets.left.eql(.{ .rem = 1.0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0.3333), d.flex_grow, 1e-6);
    try std.testing.expectEqual(@as(?f32, 1.75), d.aspect_ratio);
    try std.testing.expectEqual(@as(i16, -2), d.order);
}
