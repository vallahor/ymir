//! The testing renderer: fixed metrics (a cell set and a pixel set), a fixed text measure,
//! scripted events, `settle`, and a record of each frame as text, one line per command (kind,
//! box, role, color token, text). Tests compare the record with golden files.
//!
//! The test helpers (G9) also run on a real renderer: `Driver(R)` measures and paints with `R`
//! and takes its events from a `Script` only, with a frame clock, so a run gives the same
//! frames each time (the GUI's frame capture and its conformance check).

const std = @import("std");
const metrics_file = @import("metrics.zig");
const event = @import("event.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const renderer = @import("renderer.zig");

const Metrics = metrics_file.Metrics;
const Size = metrics_file.Size;
const Point = metrics_file.Point;
const Frame = command.Frame;
const Command = command.Command;

/// `settle` stops with an error after this many frames.
pub const settle_frames_max = 100;

pub const clipboard_bytes_max = 256;

/// The events of the next frame, made by the test helpers: keys, text, a paste, and clicks and
/// moves by tag. The frame takes them all and the renderer clears the list at the frame's end.
pub const Script = struct {
    gpa: std.mem.Allocator,
    events: event.EventList = .empty,

    pub fn deinit(s: *Script) void {
        s.events.deinit(s.gpa);
        s.* = undefined;
    }

    pub fn push(s: *Script, data: event.Data) event.Error!void {
        try s.events.append(s.gpa, data);
    }

    /// A left press and its release at `position`.
    pub fn click(s: *Script, position: Point) event.Error!void {
        const before = s.events.events.items.len;
        errdefer s.events.events.shrinkRetainingCapacity(before);
        try s.push(.{ .mouse = .{ .button = .left, .action = .press, .position = position } });
        try s.push(.{ .mouse = .{ .button = .left, .action = .release, .position = position } });
    }

    /// A key that types `codepoint`.
    pub fn type_char(s: *Script, codepoint: u21) event.Error!void {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buffer) catch unreachable;
        const span = try s.events.append_text(s.gpa, buffer[0..len]);
        try s.push(.{ .key = .{ .code = .codepoint, .codepoint = codepoint, .text = span } });
    }

    /// A key with no text (Tab, an arrow, Enter).
    pub fn press_key(s: *Script, code: event.KeyCode, mods: event.Modifiers) event.Error!void {
        try s.push(.{ .key = .{ .code = code, .mods = mods } });
    }

    /// Keys that type `text`, one per codepoint.
    pub fn write_text(s: *Script, text: []const u8) (event.Error || error{InvalidUtf8})!void {
        if (text.len > event.EventList.bytes_max - s.events.bytes.items.len) {
            return error.EventTextFull;
        }
        const event_start = s.events.events.items.len;
        const byte_start = s.events.bytes.items.len;
        errdefer s.events.events.shrinkRetainingCapacity(event_start);
        errdefer s.events.bytes.shrinkRetainingCapacity(byte_start);
        const view = try std.unicode.Utf8View.init(text);
        var codepoints = view.iterator();
        while (codepoints.nextCodepoint()) |codepoint| try s.type_char(codepoint);
    }

    /// A paste of `text` as one event.
    pub fn paste(s: *Script, text: []const u8) event.Error!void {
        const span = try s.events.append_text(s.gpa, text);
        try s.push(.{ .paste = .{ .text = span } });
    }

    /// The center of the element with `tag` in the last frame.
    pub fn center_of(ctx: *const context.Context, tag: []const u8) error{TagNotFound}!Point {
        const id = ctx.find_tag(tag) orelse return error.TagNotFound;
        const box = ctx.box_of(id) orelse return error.TagNotFound;
        return box.center();
    }

    /// A click on the center of the element with `tag` in the last frame (G9).
    pub fn click_tag(
        s: *Script,
        ctx: *const context.Context,
        tag: []const u8,
    ) (event.Error || error{TagNotFound})!void {
        try s.click(try center_of(ctx, tag));
    }

    /// The pointer moves to the center of the element with `tag` (G9).
    pub fn move_to(
        s: *Script,
        ctx: *const context.Context,
        tag: []const u8,
    ) (event.Error || error{TagNotFound})!void {
        try s.push(.{ .motion = .{ .position = try center_of(ctx, tag) } });
    }
};

/// Runs frames on `r` until one asks for no refresh; returns the number of frames.
pub fn settle_frames(ctx: *context.Context, r: anytype, build: anytype) !u32 {
    for (1..settle_frames_max + 1) |count| {
        const frame = try renderer.run_frame(ctx, r, build);
        if (frame.refresh == null) return @intCast(count);
    }
    return error.NotSettled;
}

/// A real renderer `Inner` with scripted events (G9 on the real renderer). It measures, draws
/// and sets the title with `Inner`; the events come from `script` only, the clock moves
/// `frame_ms` per frame, and a copy stays here, not on the system clipboard.
pub fn Driver(comptime Inner: type) type {
    comptime renderer.check(Inner);
    return struct {
        const D = @This();
        const flags = renderer.support(Inner);

        inner: Inner,
        script: Script,
        clock_ms: u64 = 0,
        frame_ms: u32 = 16,
        clipboard: [clipboard_bytes_max]u8 = undefined,
        clipboard_len: u32 = 0,

        pub const support_mouse = flags.mouse;
        pub const support_hover = flags.hover;
        pub const support_overlay_color = flags.overlay_color;
        pub const support_images = flags.images;
        pub const support_ime_rect = flags.ime_rect;
        pub const support_open_url = flags.open_url;
        pub const support_accessibility = flags.accessibility;

        pub fn metrics(d: *D) Metrics {
            return d.inner.metrics();
        }

        pub fn measure_text(d: *D, role: metrics_file.TextRole, text: []const u8) Size {
            return d.inner.measure_text(role, text);
        }

        pub fn measure_label(d: *D, kind: metrics_file.LabelType, text: []const u8) Size {
            if (@hasDecl(Inner, "measure_label")) return d.inner.measure_label(kind, text);
            return d.inner.measure_text(kind.role, text);
        }

        pub fn measure_generation(d: *const D) u32 {
            if (@hasDecl(Inner, "measure_generation")) return d.inner.measure_generation();
            return 0;
        }

        pub fn begin_frame(d: *D) !void {
            try d.inner.begin_frame();
        }

        pub fn end_frame(d: *D, frame: *const Frame) !void {
            try d.inner.end_frame(frame);
            d.script.events.clear();
            d.clock_ms += d.frame_ms;
        }

        pub fn now_ms(d: *const D) u64 {
            return d.clock_ms;
        }

        pub fn events(d: *const D) *const event.EventList {
            return &d.script.events;
        }

        pub fn wait(_: *D, _: ?u32, _: []const u32) renderer.Wake {
            return .timeout;
        }

        /// Keeps the start of the last copy, up to `clipboard_bytes_max`.
        pub fn clipboard_set(d: *D, text: []const u8) void {
            const len = @min(text.len, clipboard_bytes_max);
            @memcpy(d.clipboard[0..len], text[0..len]);
            d.clipboard_len = @intCast(len);
        }

        pub fn clipboard_text(d: *const D) []const u8 {
            return d.clipboard[0..d.clipboard_len];
        }

        pub fn title_set(d: *D, text: []const u8) void {
            d.inner.title_set(text);
        }

        pub fn title_inset(d: *D) f32 {
            if (@hasDecl(Inner, "title_inset")) return d.inner.title_inset();
            return 0;
        }

        pub fn drag_set(d: *D, drag: command.WindowDrag) void {
            if (@hasDecl(Inner, "drag_set")) d.inner.drag_set(drag);
        }

        pub fn settle(d: *D, ctx: *context.Context, build: anytype) !u32 {
            return settle_frames(ctx, d, build);
        }
    };
}

/// A function that still makes duplicate ids, and why it stays for now. `src.file` is relative
/// to the module root (`ui/ymui` or `ui/app`). Remove the entry when the function gets keys
/// (docs/design/ymui-phase2.md, rule I5); never add one for new code.
pub const DuplicateAllowed = struct {
    file: []const u8,
    function: []const u8,
    reason: []const u8,
};

/// The functions whose duplicate ids the testing renderer lets through.
pub const DUPLICATES_ALLOWED = [_]DuplicateAllowed{
    .{
        .file = "elements.zig",
        .function = "position_src",
        .reason = "element trees side by side give their unnamed children the same " ++
            "position ids (rule I4); lane L3 owns elements.zig",
    },
    .{
        .file = "timeline_view.zig",
        .function = "draw",
        .reason = "vertical_gap opens one tree per line keyed by the row index, and the " ++
            "lines of one row repeat it",
    },
    .{
        .file = "timeline_view.zig",
        .function = "cell_bubble",
        .reason = "the bubble tree of a row repeats its root and line ids (not traced)",
    },
    .{
        .file = "timeline_view.zig",
        .function = "bubble_text_images",
        .reason = "the text pieces between chips are labels in a loop with no key",
    },
    .{
        .file = "timeline_view.zig",
        .function = "draw_grid",
        .reason = "one tree per table line keyed by the line index repeats a root id " ++
            "(not traced)",
    },
    .{
        .file = "sidebar.zig",
        .function = "draw_line",
        .reason = "each gap line is a Gap.put_h with one source and no key",
    },
    .{
        .file = "sidebar.zig",
        .function = "draw_btw",
        .reason = "the /btw and Oracle rows of one session take the id of the owner's " ++
            "session id",
    },
    .{
        .file = "Images.zig",
        .function = "draw_chip",
        .reason = "the end gap of each chip is a tree with one source and no key",
    },
    .{
        .file = "rich_block_view.zig",
        .function = "cell_text",
        .reason = "the cells of a table are labels from one helper with no key",
    },
    .{
        .file = "gallery_kit.zig",
        .function = "shell_sidebar",
        .reason = "the gallery shell sidebar repeats an id of its parts (not traced)",
    },
};

fn duplicates_allowed(duplicates: command.Duplicates) bool {
    if (duplicates.dropped) return false;
    for (duplicates.sources) |src| {
        if (!duplicate_allowed(src)) {
            std.debug.print("{s}:{d}:{d}: the same id twice in one frame in {s}; " ++
                "give the call a key\n", .{ src.file, src.line, src.column, src.fn_name });
            return false;
        }
    }
    return true;
}

fn duplicate_allowed(src: std.lang.SourceLocation) bool {
    for (DUPLICATES_ALLOWED) |allowed| {
        if (std.mem.eql(u8, allowed.file, src.file) and
            std.mem.eql(u8, allowed.function, src.fn_name)) return true;
    }
    return false;
}

pub const Testing = struct {
    gpa: std.mem.Allocator,
    frame_metrics: Metrics,
    script: Script,
    output: std.Io.Writer.Allocating,
    frames: u32 = 0,
    /// The clock of the frames: each frame is `frame_ms` after the one before.
    clock_ms: u64 = 0,
    frame_ms: u32 = 16,
    clipboard: [clipboard_bytes_max]u8 = undefined,
    clipboard_len: u32 = 0,
    /// What `title_inset` answers: the window buttons' width that a test sets.
    inset: f32 = 0,
    /// The window drag rectangles of the last frame.
    drag: command.WindowDrag = .{},
    /// The duplicate ids a frame may have; more fail `end_frame` with `error.DuplicateId`,
    /// unless each comes from a function in `DUPLICATES_ALLOWED`. Only a test of the duplicate
    /// count itself raises it.
    duplicate_ids_max: u32 = 0,

    pub const support_mouse = true;
    pub const support_hover = true;
    pub const support_overlay_color = true;

    pub fn init(gpa: std.mem.Allocator, frame_metrics: Metrics) Testing {
        return .{
            .gpa = gpa,
            .frame_metrics = frame_metrics,
            .script = .{ .gpa = gpa },
            .output = .init(gpa),
        };
    }

    pub fn deinit(t: *Testing) void {
        t.script.deinit();
        t.output.deinit();
        t.* = undefined;
    }

    pub fn metrics(t: *Testing) Metrics {
        return t.frame_metrics;
    }

    /// Cells: one cell per codepoint, one line. Pixels: a fixed advance and line per role.
    pub fn measure_text(t: *Testing, role: metrics_file.TextRole, text: []const u8) Size {
        const count: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
        return switch (t.frame_metrics.unit) {
            .cell => .{ .width = count, .height = 1 },
            .pixel => {
                const advance: f32 = switch (role) {
                    .ui, .medium, .mono, .bold => 8,
                    .small => 7,
                    .h1 => 12,
                    .h2 => 10,
                    .h3 => 9,
                };
                return .{ .width = count * advance, .height = advance * 2 };
            },
        };
    }

    pub fn begin_frame(t: *Testing) !void {
        t.output.clearRetainingCapacity();
    }

    pub fn end_frame(t: *Testing, frame: *const Frame) !void {
        try record(frame, &t.output.writer);
        t.script.events.clear();
        t.frames += 1;
        t.clock_ms += t.frame_ms;
        // Two elements with one id share their state and their input: a key is missing.
        const duplicates = frame.duplicates;
        if (duplicates.count > t.duplicate_ids_max and !duplicates_allowed(duplicates)) {
            return error.DuplicateId;
        }
    }

    pub fn now_ms(t: *Testing) u64 {
        return t.clock_ms;
    }

    pub fn events(t: *Testing) *const event.EventList {
        return &t.script.events;
    }

    pub fn wait(t: *Testing, timeout_ms: u32, handles: []const u32) renderer.Wake {
        _ = t;
        _ = timeout_ms;
        _ = handles;
        return .timeout;
    }

    /// Keeps the start of the last copy, up to `clipboard_bytes_max`.
    pub fn clipboard_set(t: *Testing, text: []const u8) void {
        const len = @min(text.len, clipboard_bytes_max);
        @memcpy(t.clipboard[0..len], text[0..len]);
        t.clipboard_len = @intCast(len);
    }

    pub fn clipboard_text(t: *const Testing) []const u8 {
        return t.clipboard[0..t.clipboard_len];
    }

    pub fn title_set(t: *Testing, text: []const u8) void {
        _ = t;
        _ = text;
    }

    pub fn title_inset(t: *const Testing) f32 {
        return t.inset;
    }

    pub fn drag_set(t: *Testing, drag: command.WindowDrag) void {
        t.drag = drag;
    }

    /// The hash includes elements with no paint commands, their state and their names.
    pub fn snapshot_hash(_: *const Testing, ctx: *const context.Context) u64 {
        return @import("capture.zig").snapshot_hash(ctx);
    }

    /// The record of the last frame.
    pub fn recorded(t: *Testing) []const u8 {
        return t.output.written();
    }

    pub fn push(t: *Testing, data: event.Data) event.Error!void {
        try t.script.push(data);
    }

    /// A left press and its release at `position`, in the next frame.
    pub fn click(t: *Testing, position: Point) event.Error!void {
        try t.script.click(position);
    }

    /// A key that types `codepoint`, in the next frame.
    pub fn type_char(t: *Testing, codepoint: u21) event.Error!void {
        try t.script.type_char(codepoint);
    }

    /// A key with no text (Tab, an arrow, Enter), in the next frame.
    pub fn press_key(t: *Testing, code: event.KeyCode, mods: event.Modifiers) event.Error!void {
        try t.script.press_key(code, mods);
    }

    /// Keys that type `text`, one per codepoint, in the next frame.
    pub fn write_text(t: *Testing, text: []const u8) (event.Error || error{InvalidUtf8})!void {
        try t.script.write_text(text);
    }

    /// A paste of `text` as one event, in the next frame.
    pub fn paste(t: *Testing, text: []const u8) event.Error!void {
        try t.script.paste(text);
    }

    /// The center of the element with `tag` in the last frame.
    pub const center_of = Script.center_of;

    /// A click on the center of the element with `tag` in the last frame (G9).
    pub fn click_tag(
        t: *Testing,
        ctx: *const context.Context,
        tag: []const u8,
    ) (event.Error || error{TagNotFound})!void {
        try t.script.click_tag(ctx, tag);
    }

    /// The pointer moves to the center of the element with `tag` (G9).
    pub fn move_to(
        t: *Testing,
        ctx: *const context.Context,
        tag: []const u8,
    ) (event.Error || error{TagNotFound})!void {
        try t.script.move_to(ctx, tag);
    }

    /// Runs frames until one asks for no refresh; returns the number of frames.
    pub fn settle(t: *Testing, ctx: *context.Context, build: anytype) !u32 {
        return settle_frames(ctx, t, build);
    }
};

const Recorder = struct {
    writer: *std.Io.Writer,

    pub const Error = std.Io.Writer.Error;

    fn head(recorder: *Recorder, name: []const u8, item: *const Command) Error!void {
        const box = item.box;
        try recorder.writer.print("{s} {d},{d} {d}x{d}", .{ name, box.x, box.y, box.width, box.height });
        if (item.z != 0) try recorder.writer.print(" z={d}", .{item.z});
    }

    fn data_of(frame: *const Frame, item: *const Command) command.UserData {
        return if (frame.user_data(item)) |data| data.* else .{};
    }

    pub fn rectangle(recorder: *Recorder, frame: *const Frame, item: *const Command, _: anytype) Error!void {
        const data = data_of(frame, item);
        try recorder.head("rectangle", item);
        try recorder.writer.print(" color={t} radius={t}", .{ data.color, data.radius });
        try recorder.tag(frame, data);
    }
    pub fn border(recorder: *Recorder, frame: *const Frame, item: *const Command, payload: anytype) Error!void {
        const data = data_of(frame, item);
        try recorder.head("border", item);
        const width = payload.width;
        try recorder.writer.print(" color={t} kind={t} radius={t} width={d},{d},{d},{d}", .{
            data.border_color, data.border, data.radius,
            width.left,        width.right, width.top,
            width.bottom,
        });
        if (payload.dash) |dash| try recorder.writer.print(" dash={d},{d}", .{ dash.on, dash.off });
        try recorder.tag(frame, data);
    }
    pub fn text(recorder: *Recorder, frame: *const Frame, item: *const Command, payload: anytype) Error!void {
        const data = data_of(frame, item);
        try recorder.head("text", item);
        try recorder.writer.print(" role={t} color={t} {f}", .{
            data.role,
            data.color,
            std.json.fmt(frame.bytes(payload.text), .{}),
        });
        if (data.icon != .none) try recorder.writer.print(" icon={t}", .{data.icon});
        if (data.code != .none) try recorder.writer.print(" code={t}", .{data.code});
        if (data.mods.underline) try recorder.writer.writeAll(" underline");
        if (data.link.len > 0) {
            try recorder.writer.print(" link={f}", .{std.json.fmt(frame.bytes(data.link), .{})});
        }
        try recorder.tag(frame, data);
    }

    /// Ends the line of a command: its element's tag, if it has one.
    fn tag(recorder: *Recorder, frame: *const Frame, data: command.UserData) Error!void {
        if (data.tag.len > 0) try recorder.writer.print(" tag={s}", .{frame.bytes(data.tag)});
        try recorder.writer.writeByte('\n');
    }
    pub fn image(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("image", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn scissor_start(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("scissor_start", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn scissor_end(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("scissor_end", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn overlay_start(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("overlay_start", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn overlay_end(recorder: *Recorder, _: *const Frame, item: *const Command, _: anytype) Error!void {
        try recorder.head("overlay_end", item);
        try recorder.writer.writeByte('\n');
    }
    pub fn shape(
        recorder: *Recorder,
        frame: *const Frame,
        item: *const Command,
        index: command.ShapeIndex,
    ) Error!void {
        try command.record_shape(recorder.writer, frame, item, index);
    }

    pub fn custom(
        recorder: *Recorder,
        _: *const Frame,
        item: *const Command,
        effect: @FieldType(Command.Kind, "custom"),
    ) Error!void {
        try recorder.head(switch (effect) {
            .color => "custom",
            .shimmer => "shimmer",
            .popup_shadow => "popup_shadow",
            .composer_hill => "composer_hill",
        }, item);
        try recorder.writer.writeByte('\n');
    }
};

/// Writes a frame as text: a head line with the unit and the size, then one line per command.
pub fn record(frame: *const Frame, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const size = frame.metrics.size;
    try writer.print("frame {t} {d}x{d}\n", .{ frame.metrics.unit, size.width, size.height });
    var recorder: Recorder = .{ .writer = writer };
    try command.dispatch(frame, &recorder);
    if (frame.extras.caret) |caret| {
        const box = caret.box;
        try writer.print("caret {d},{d} {d}x{d} shape={t}\n", .{ box.x, box.y, box.width, box.height, caret.shape });
    }
}
