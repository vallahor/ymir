//! The immediate-mode context. A frame is `begin(ctx, input)`, then element calls (each with
//! `@src()` first), then `end(ctx)`, which gives the render commands. Clay computes the
//! boxes; the context keeps what Clay does not: the ids and their scopes, the user data of each
//! command, the frame's text, the focus and the pointer capture, the retained state and the
//! refresh requests.
//!
//! All the memory is taken at `create`: a frame does not allocate. Each list has a limit
//! (`Options`) and a frame that passes one gets an error.

const std = @import("std");
const clay = @import("clay.zig");
const metrics_file = @import("metrics.zig");
const event_file = @import("event.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const state_file = @import("state.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.ymui);
const refresh_log = std.log.scoped(.ymui_refresh);

const Metrics = metrics_file.Metrics;
const Rect = metrics_file.Rect;
const Point = metrics_file.Point;
const Size = metrics_file.Size;
const TextRole = metrics_file.TextRole;
const Event = event_file.Event;
const EventList = event_file.EventList;
const Span = event_file.Span;
const Command = command.Command;
const UserData = command.UserData;
const DataIndex = command.DataIndex;
const Frame = command.Frame;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

pub const Options = struct {
    /// Elements and texts of one frame (Clay's own limit is 8192).
    elements_max: u32 = 4096,
    commands_max: u32 = 8192,
    events_max: u32 = 4096,
    /// The frame's text: the events' text and the texts of the elements.
    text_bytes_max: u32 = 1 << 20,
    /// The nesting of elements.
    depth_max: u32 = 64,
    state_slots_max: u32 = 1024,
    state_keep_frames: u32 = 0,
    theme: command.Theme = .default,
    /// Log the source of each refresh (scope `.ymui_refresh`): the answer to "why did this
    /// frame draw". The app sets it from its settings or environment.
    log_refresh: bool = false,
};

/// The renderer's text measure in the frame's unit. It is the Clay measure callback, so the
/// context holds it from `begin` to `end` only.
pub const MeasureText = struct {
    function: *const fn (renderer: *anyopaque, role: TextRole, text: []const u8) Size,
    renderer: *anyopaque,

    /// The measure of a renderer type with `fn measure_text(*R, TextRole, []const u8) Size`.
    pub fn of(renderer: anytype) MeasureText {
        const R = @TypeOf(renderer.*);
        const Adapter = struct {
            fn measure(opaque_renderer: *anyopaque, role: TextRole, text: []const u8) Size {
                const typed: *R = @ptrCast(@alignCast(opaque_renderer));
                return typed.measure_text(role, text);
            }
        };
        return .{ .function = Adapter.measure, .renderer = renderer };
    }
};

pub const Input = struct {
    metrics: Metrics,
    events: *const EventList,
    measure: MeasureText,
    /// The renderer's clock, for `wake_at`.
    now_ms: u64 = 0,
};

pub const Error = error{
    EventListFull,
    TextFull,
    ElementsFull,
    CommandsFull,
    TooDeep,
} || state_file.Error;

/// Why an event does not go to an element (G2). `yes` is a match.
pub const Match = enum(u8) {
    yes,
    /// Another element took it before.
    handled,
    /// A key or a paste, and the element has not the focus.
    not_focused,
    /// A pointer event, and another element holds the capture.
    captured,
    /// The pointer is outside the element's box.
    outside,
    /// The pointer is inside the box but outside the visible part (the clip).
    clipped,
};

/// An element as `match` sees it: its id, its box and its clip, from the last layout.
pub const Target = struct {
    id: Id,
    box: Rect,
    clip: ?Rect = null,
};

pub const Context = struct {
    options: Options,
    clay_memory: []align(64) u8,
    clay_context: *clay.Context,
    clay_error: ?clay.ErrorType = null,
    clay_error_count: u32 = 0,

    metrics: Metrics = .cells(0, 0),
    measure: ?MeasureText = null,
    now_ms: u64 = 0,
    in_frame: bool = false,
    frame_index: u64 = 0,

    events: std.ArrayList(Event),
    /// Fixed capacity: Clay holds pointers into it until `end`.
    text: std.ArrayList(u8),
    data: std.ArrayList(UserData),
    commands: std.ArrayList(Command),
    ids: std.AutoHashMapUnmanaged(Id, void),
    /// Ids that came twice in the frame: a call in a loop without a key (G1).
    duplicate_ids: u32 = 0,
    scope: std.ArrayList(Id),

    focus: Id = .none,
    capture: Id = .none,
    pointer: Point = .{ .x = -1, .y = -1 },
    pointer_down: bool = false,
    store: state_file.Store,
    extras: command.Extras = .{},
    refresh_source: ?SourceLocation = null,
    wake_at_ms: ?u64 = null,

    pub fn create(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!*Context {
        assert(options.elements_max <= 8192);
        assert(options.depth_max > 0);
        const ctx = try gpa.create(Context);
        errdefer gpa.destroy(ctx);
        const clay_memory = try gpa.alignedAlloc(u8, .@"64", clay.Clay_MinMemorySize());
        errdefer gpa.free(clay_memory);
        var events: std.ArrayList(Event) = try .initCapacity(gpa, options.events_max);
        errdefer events.deinit(gpa);
        var text: std.ArrayList(u8) = try .initCapacity(gpa, options.text_bytes_max);
        errdefer text.deinit(gpa);
        var data: std.ArrayList(UserData) = try .initCapacity(gpa, options.elements_max);
        errdefer data.deinit(gpa);
        var commands: std.ArrayList(Command) = try .initCapacity(gpa, options.commands_max);
        errdefer commands.deinit(gpa);
        var ids: std.AutoHashMapUnmanaged(Id, void) = .empty;
        try ids.ensureTotalCapacity(gpa, options.elements_max);
        errdefer ids.deinit(gpa);
        var scope: std.ArrayList(Id) = try .initCapacity(gpa, options.depth_max);
        errdefer scope.deinit(gpa);
        var store: state_file.Store = try .init(gpa, options.state_slots_max, options.state_keep_frames);
        errdefer store.deinit(gpa);

        // Clay can call the error handler from `Clay_Initialize`.
        ctx.clay_error = null;
        ctx.clay_error_count = 0;
        const arena = clay.Clay_CreateArenaWithCapacityAndMemory(clay_memory.len, clay_memory.ptr);
        const previous = clay.Clay_GetCurrentContext();
        const clay_context = clay.Clay_Initialize(arena, .{}, .{
            .error_handler_function = on_clay_error,
            .user_data = ctx,
        }) orelse return error.OutOfMemory;
        // Clay makes the new context current; the caller's current one stays.
        if (previous != null) clay.Clay_SetCurrentContext(previous);
        ctx.* = .{
            .options = options,
            .clay_memory = clay_memory,
            .clay_context = clay_context,
            .events = events,
            .text = text,
            .data = data,
            .commands = commands,
            .ids = ids,
            .scope = scope,
            .store = store,
        };
        return ctx;
    }

    pub fn destroy(ctx: *Context, gpa: std.mem.Allocator) void {
        assert(!ctx.in_frame);
        if (clay.Clay_GetCurrentContext() == ctx.clay_context) clay.Clay_SetCurrentContext(null);
        ctx.store.deinit(gpa);
        ctx.scope.deinit(gpa);
        ctx.ids.deinit(gpa);
        ctx.commands.deinit(gpa);
        ctx.data.deinit(gpa);
        ctx.text.deinit(gpa);
        ctx.events.deinit(gpa);
        gpa.free(ctx.clay_memory);
        gpa.destroy(ctx);
    }

    /// The id of an element at `src` in the current scope. A second equal id in one frame is
    /// counted and logged, and gets a new id, so Clay sees no duplicate.
    pub fn make_id(ctx: *Context, src: SourceLocation, key: Key) Error!Id {
        assert(ctx.in_frame);
        const parent: Id = if (ctx.scope.items.len > 0) ctx.scope.items[ctx.scope.items.len - 1] else .none;
        var id = id_file.make(parent, src, key);
        if (ctx.ids.count() >= ctx.options.elements_max) return error.ElementsFull;
        if (ctx.ids.contains(id)) {
            ctx.duplicate_ids += 1;
            log.debug("{s}:{d}:{d}: the same id twice in one frame; pass a key", .{ src.file, src.line, src.column });
            var attempt: u64 = 0;
            while (ctx.ids.contains(id)) : (attempt += 1) {
                assert(attempt < ctx.options.elements_max);
                id = id_file.make(id, src, .{ .number = attempt });
            }
        }
        ctx.ids.putAssumeCapacityNoClobber(id, {});
        return id;
    }

    fn add_data(ctx: *Context, data: UserData) Error!DataIndex {
        if (ctx.data.items.len >= ctx.options.elements_max) return error.ElementsFull;
        const index: u32 = @intCast(ctx.data.items.len);
        ctx.data.appendAssumeCapacity(data);
        return @fromBackingInt(index);
    }

    /// Opens an element: Clay gets the declaration, and the element becomes the id scope of
    /// the elements in it until `close`.
    pub fn open(ctx: *Context, id: Id, declaration: clay.ElementDeclaration, data: UserData) Error!void {
        assert(ctx.in_frame);
        assert(id != .none);
        if (ctx.scope.items.len >= ctx.options.depth_max) return error.TooDeep;
        var with_data = data;
        with_data.id = id;
        const index = try ctx.add_data(with_data);
        var element = declaration;
        element.user_data = encode(index);
        const clay_id = id.clay_id();
        clay.Clay__OpenElementWithId(.{ .id = clay_id.id, .base_id = clay_id.id });
        clay.Clay__ConfigureOpenElementPtr(&element);
        ctx.scope.appendAssumeCapacity(id);
    }

    pub fn close(ctx: *Context) void {
        assert(ctx.in_frame);
        assert(ctx.scope.items.len > 0);
        _ = ctx.scope.pop();
        clay.Clay__CloseElement();
    }

    /// A text in the open element. The bytes are copied into the frame's text.
    pub fn text_element(
        ctx: *Context,
        id: Id,
        bytes: []const u8,
        config: clay.TextElementConfig,
        data: UserData,
    ) Error!void {
        assert(ctx.in_frame);
        const span = try ctx.add_text(bytes);
        var with_data = data;
        with_data.id = id;
        const index = try ctx.add_data(with_data);
        var text_config = config;
        text_config.user_data = encode(index);
        clay.Clay__OpenTextElement(.{
            .length = @intCast(span.len),
            .chars = ctx.text.items.ptr + span.start,
        }, text_config);
    }

    /// Copies bytes into the frame's text, which renderers read through spans.
    pub fn add_text(ctx: *Context, bytes: []const u8) Error!Span {
        const start: u32 = @intCast(ctx.text.items.len);
        ctx.text.appendSliceBounded(bytes) catch return error.TextFull;
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    pub fn rgba_of(ctx: *const Context, token: command.ColorToken) clay.Color {
        const color = ctx.options.theme.rgba(token);
        return .{
            .r = @floatFromInt(color.r),
            .g = @floatFromInt(color.g),
            .b = @floatFromInt(color.b),
            .a = @floatFromInt(color.a),
        };
    }

    /// The box of an element in the last layout, or null when it was not in it.
    pub fn box_of(ctx: *const Context, id: Id) ?Rect {
        assert(clay.Clay_GetCurrentContext() == ctx.clay_context);
        const data = clay.Clay_GetElementData(id.clay_id());
        if (!data.found) return null;
        const box = data.bounding_box;
        return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    }

    /// The events of this frame: elements read them and mark what they take.
    pub fn frame_events(ctx: *Context) []Event {
        return ctx.events.items;
    }

    /// Text of an event (a key's text, a paste).
    pub fn event_text(ctx: *const Context, span: Span) []const u8 {
        assert(span.start + span.len <= ctx.text.items.len);
        return ctx.text.items[span.start..][0..span.len];
    }

    /// Whether `event` goes to `target` (G2). The holder of the capture gets every pointer
    /// event but the wheel, also outside its box.
    pub fn match(ctx: *const Context, event: *const Event, target: Target) Match {
        if (event.handled) return .handled;
        const position: Point = switch (event.data) {
            .key, .paste => return if (ctx.focus == target.id) .yes else .not_focused,
            .resize, .focus_gained, .focus_lost, .wake => return .yes,
            .mouse => |mouse| mouse.position,
            .motion => |motion| motion.position,
            .wheel => |wheel| wheel.position,
        };
        if (ctx.capture != .none) {
            if (ctx.capture != target.id) return .captured;
            if (event.data != .wheel) return .yes;
        }
        if (!target.box.contains(position)) return .outside;
        if (target.clip) |clip| {
            if (!clip.contains(position)) return .clipped;
        }
        return .yes;
    }

    /// Marks `event` as taken by the element at `src`.
    pub fn handle(ctx: *const Context, event: *Event, src: SourceLocation) void {
        _ = ctx;
        assert(!event.handled);
        event.handled = true;
        log.debug("{s}:{d}: handled {t}", .{ src.file, src.line, event.data });
    }

    /// Asks for one more frame after this one (G5).
    pub fn refresh(ctx: *Context, src: SourceLocation) void {
        if (ctx.options.log_refresh) refresh_log.info("refresh from {s}:{d}", .{ src.file, src.line });
        if (ctx.refresh_source == null) ctx.refresh_source = src;
    }

    /// Asks for a frame at `time_ms` on the renderer's clock (G5).
    pub fn wake_at(ctx: *Context, time_ms: u64, src: SourceLocation) void {
        if (ctx.options.log_refresh) {
            refresh_log.info("wake at {d} ms from {s}:{d}", .{ time_ms, src.file, src.line });
        }
        if (ctx.wake_at_ms) |current| {
            if (time_ms >= current) return;
        }
        ctx.wake_at_ms = time_ms;
    }

    /// The retained value of `T` for an element (G8).
    pub fn state(ctx: *Context, comptime T: type, id: Id, slot: u32, initial: T) Error!*T {
        return ctx.store.get(T, .{ .id = id, .slot = slot }, initial);
    }

    fn span_of(ctx: *const Context, slice: clay.StringSlice) Span {
        if (slice.length == 0) return .empty;
        const base = @intFromPtr(ctx.text.items.ptr);
        const start = @intFromPtr(slice.chars.?) - base;
        const len: usize = @intCast(slice.length);
        assert(start + len <= ctx.text.items.len);
        return .{ .start = @intCast(start), .len = @intCast(len) };
    }
};

fn encode(index: DataIndex) ?*anyopaque {
    return @ptrFromInt(@as(usize, @backingInt(index)) + 1);
}

fn decode(pointer: ?*anyopaque) DataIndex {
    const value = @intFromPtr(pointer);
    if (value == 0) return .none;
    return @fromBackingInt(@as(u32, @intCast(value - 1)));
}

fn on_clay_error(error_data: clay.ErrorData) callconv(.c) void {
    const ctx: *Context = @ptrCast(@alignCast(error_data.user_data.?));
    if (ctx.clay_error == null) ctx.clay_error = error_data.error_type;
    ctx.clay_error_count += 1;
    const text = error_data.error_text;
    const bytes = if (text.chars) |chars| chars[0..@intCast(text.length)] else "";
    log.debug("clay: {t}: {s}", .{ error_data.error_type, bytes });
}

fn measure_text(
    slice: clay.StringSlice,
    config: *clay.TextElementConfig,
    user_data: ?*anyopaque,
) callconv(.c) clay.Dimensions {
    const ctx: *Context = @ptrCast(@alignCast(user_data.?));
    const index = decode(config.user_data);
    const role: TextRole = if (index == .none) .ui else ctx.data.items[@backingInt(index)].role;
    const bytes = if (slice.chars) |chars| chars[0..@intCast(slice.length)] else "";
    const measure = ctx.measure.?;
    const size = measure.function(measure.renderer, role, bytes);
    return .{ .width = size.width, .height = size.height };
}

/// Starts a frame: copies the events and their text, and opens Clay's layout.
pub fn begin(ctx: *Context, input: Input) Error!void {
    assert(!ctx.in_frame);
    ctx.events.clearRetainingCapacity();
    ctx.text.clearRetainingCapacity();
    ctx.data.clearRetainingCapacity();
    ctx.commands.clearRetainingCapacity();
    ctx.ids.clearRetainingCapacity();
    ctx.scope.clearRetainingCapacity();
    ctx.duplicate_ids = 0;
    ctx.extras = .{};
    ctx.refresh_source = null;
    ctx.wake_at_ms = null;
    ctx.clay_error = null;
    ctx.clay_error_count = 0;

    const events = input.events.events.items;
    if (events.len > ctx.options.events_max) return error.EventListFull;
    ctx.events.appendSliceAssumeCapacity(events);
    // The events' spans index the frame's text from its start.
    ctx.text.appendSliceBounded(input.events.bytes.items) catch return error.TextFull;
    for (events) |event| {
        switch (event.data) {
            .mouse => |mouse| {
                ctx.pointer = mouse.position;
                if (mouse.button == .left) ctx.pointer_down = mouse.action == .press;
            },
            .motion => |motion| ctx.pointer = motion.position,
            .wheel => |wheel| ctx.pointer = wheel.position,
            .key, .paste, .resize, .focus_gained, .focus_lost, .wake => {},
        }
    }

    ctx.metrics = input.metrics;
    ctx.measure = input.measure;
    ctx.now_ms = input.now_ms;
    ctx.in_frame = true;
    clay.Clay_SetCurrentContext(ctx.clay_context);
    clay.Clay_SetLayoutDimensions(.{ .width = input.metrics.size.width, .height = input.metrics.size.height });
    clay.Clay_SetMeasureTextFunction(measure_text, ctx);
    clay.Clay_SetPointerState(.{ .x = ctx.pointer.x, .y = ctx.pointer.y }, ctx.pointer_down);
    clay.Clay_BeginLayout();
}

/// Ends a frame: Clay computes the layout, and the frame holds its commands. The frame stays
/// valid until the next `begin`.
pub fn end(ctx: *Context) (Error || error{LayoutFailed})!Frame {
    assert(ctx.in_frame);
    assert(ctx.scope.items.len == 0);
    const clay_commands = clay.Clay_EndLayout(0);
    ctx.in_frame = false;
    ctx.measure = null;
    ctx.store.sweep();
    ctx.frame_index += 1;
    if (ctx.clay_error_count > 0) return error.LayoutFailed;

    const length: usize = @intCast(clay_commands.length);
    if (length > ctx.options.commands_max) return error.CommandsFull;
    for (0..length) |index| {
        const source = &clay_commands.internal_array.?[index];
        if (convert(ctx, source)) |converted| ctx.commands.appendAssumeCapacity(converted);
    }
    return .{
        .metrics = ctx.metrics,
        .commands = ctx.commands.items,
        .data = ctx.data.items,
        .text = ctx.text.items,
        .extras = ctx.extras,
        .refresh = ctx.refresh_source,
        .wake_at_ms = ctx.wake_at_ms,
    };
}

/// Ends a frame that an element call left with an error: closes the open elements and drops
/// the layout.
pub fn cancel(ctx: *Context) void {
    assert(ctx.in_frame);
    while (ctx.scope.items.len > 0) ctx.close();
    _ = clay.Clay_EndLayout(0);
    ctx.in_frame = false;
    ctx.measure = null;
}

fn rgba(color: clay.Color) command.Rgba {
    return .{
        .r = @intFromFloat(color.r),
        .g = @intFromFloat(color.g),
        .b = @intFromFloat(color.b),
        .a = @intFromFloat(color.a),
    };
}

fn convert(ctx: *const Context, source: *const clay.RenderCommand) ?Command {
    const index = decode(source.user_data);
    const data: UserData = if (index == .none) .{} else ctx.data.items[@backingInt(index)];
    const theme = &ctx.options.theme;
    const render = &source.render_data;
    const kind: Command.Kind = switch (source.command_type) {
        .none => return null,
        .rectangle => .{ .rectangle = .{
            .color = theme.rgba(data.color),
            .radius = render.rectangle.corner_radius.top_left,
        } },
        .border => .{ .border = .{
            .color = theme.rgba(data.border_color),
            .width = .{
                .left = render.border.width.left,
                .right = render.border.width.right,
                .top = render.border.width.top,
                .bottom = render.border.width.bottom,
            },
            .radius = render.border.corner_radius.top_left,
        } },
        .text => .{ .text = .{
            .text = ctx.span_of(render.text.string_contents),
            .color = theme.rgba(data.color),
        } },
        .image => .{ .image = .{ .color = rgba(render.image.background_color) } },
        .scissor_start => .{ .scissor_start = .{
            .horizontal = render.clip.horizontal,
            .vertical = render.clip.vertical,
        } },
        .scissor_end => .scissor_end,
        .overlay_color_start => .{ .overlay_start = .{ .color = rgba(render.overlay_color.color) } },
        .overlay_color_end => .overlay_end,
        .custom => .{ .custom = .{ .color = rgba(render.custom.background_color) } },
    };
    const box = source.bounding_box;
    return .{
        .box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height },
        .z = source.z_index,
        .data = index,
        .kind = kind,
    };
}
