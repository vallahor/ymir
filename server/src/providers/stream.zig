//! The per-request parse state that the wire adapters share: the frame's document and arena,
//! the events of the frame, the open tool calls and whether a terminal event came.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");
const document = @import("../wire/document.zig");

const Document = document.Document;
pub const Index = document.Index;
const Event = types.Event;

/// The most tool calls one answer opens.
pub const TOOLS_MAX: u32 = 128;
/// The most argument bytes of one tool call.
pub const TOOL_ARGS_BYTES_MAX: u32 = 4 * 1024 * 1024;

pub const Error = error{ TooManyEvents, TooManyTools, ToolArgsTooLarge } ||
    document.ParseError || std.mem.Allocator.Error;

const OpenTool = struct {
    index: u32,
    args: std.ArrayList(u8) = .empty,
    /// `tool_end` came for this call.
    ended: bool = false,
};

pub const State = struct {
    gpa: std.mem.Allocator,
    /// Freed at the start of every frame: the document and formatted messages.
    frame_arena: std.heap.ArenaAllocator,
    events: std.ArrayList(Event) = .empty,
    tools: std.ArrayList(OpenTool) = .empty,
    usage: types.Usage = .{},
    /// A stop or an error came: nothing follows it.
    terminal: bool = false,
    /// Wire-specific small state (the Responses summary boundary).
    has_summary: bool = false,
    summary_pending: bool = false,
    summary_output: i64 = 0,
    summary_index: i64 = 0,
    /// The chat wire: the finish reason came; the stop goes out after the usage chunk.
    pending_stop: ?types.StopReason = null,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{ .gpa = gpa, .frame_arena = .init(gpa) };
    }

    pub fn deinit(state: *State) void {
        for (state.tools.items) |*tool| tool.args.deinit(state.gpa);
        state.tools.deinit(state.gpa);
        state.events.deinit(state.gpa);
        state.frame_arena.deinit();
        state.* = undefined;
    }

    /// Starts a frame: the events and strings of the last frame end here.
    pub fn begin(state: *State) std.mem.Allocator.Error!void {
        _ = state.frame_arena.reset(.retain_capacity);
        state.events.clearRetainingCapacity();
        try state.events.ensureTotalCapacity(state.gpa, types.EVENTS_PER_FRAME_MAX);
    }

    pub fn arena(state: *State) std.mem.Allocator {
        return state.frame_arena.allocator();
    }

    /// The frame as a document in the frame arena; null when it is not JSON (skipped, as a
    /// comment line would be).
    pub fn parse(state: *State, frame: []const u8) Error!?Document {
        return Document.parse(state.arena(), frame) catch |err| switch (err) {
            error.SyntaxError, error.TrailingData => null,
            else => |other| other,
        };
    }

    pub fn emit(state: *State, event: Event) Error!void {
        if (state.terminal) return;
        if (state.events.items.len >= types.EVENTS_PER_FRAME_MAX) return error.TooManyEvents;
        state.events.appendAssumeCapacity(event);
        switch (event) {
            .stop, .@"error" => state.terminal = true,
            else => {},
        }
    }

    pub fn fail(state: *State, class: types.ErrorClass, message: []const u8) Error!void {
        try state.emit(.{ .@"error" = .{ .class = class, .message = message } });
    }

    pub fn print(state: *State, comptime format: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.allocPrint(state.arena(), format, args);
    }

    fn find_tool(state: *State, index: u32) ?*OpenTool {
        for (state.tools.items) |*tool| {
            if (tool.index == index) return tool;
        }
        return null;
    }

    pub fn tool_start(state: *State, index: u32, id: []const u8, name: []const u8) Error!void {
        if (state.terminal) return;
        if (state.find_tool(index) == null) {
            if (state.tools.items.len >= TOOLS_MAX) return error.TooManyTools;
            try state.tools.append(state.gpa, .{ .index = index });
        }
        try state.emit(.{ .tool_start = .{ .index = index, .id = id, .name = name } });
    }

    /// An argument delta of an open call; a delta for a call that never started is dropped.
    pub fn tool_args(state: *State, index: u32, text: []const u8) Error!void {
        if (state.terminal or text.len == 0) return;
        const tool = state.find_tool(index) orelse return;
        if (tool.ended) return;
        if (tool.args.items.len + text.len > TOOL_ARGS_BYTES_MAX) return error.ToolArgsTooLarge;
        try tool.args.appendSlice(state.gpa, text);
        try state.emit(.{ .tool_args_delta = .{ .index = index, .text = text } });
    }

    /// Ends a call once. `final` replaces the assembled deltas when the wire sends the whole
    /// argument text at the end.
    pub fn tool_end(state: *State, index: u32, final: ?[]const u8) Error!void {
        if (state.terminal) return;
        const tool = state.find_tool(index) orelse return;
        if (tool.ended) return;
        if (final) |text| {
            if (text.len > TOOL_ARGS_BYTES_MAX) return error.ToolArgsTooLarge;
            tool.args.clearRetainingCapacity();
            try tool.args.appendSlice(state.gpa, text);
        }
        tool.ended = true;
        try state.emit(.{ .tool_end = .{ .index = index, .text = tool.args.items } });
    }

    /// Ends every open call (a wire that has no per-call end).
    pub fn tool_end_all(state: *State) Error!void {
        for (state.tools.items) |tool| {
            if (!tool.ended) try state.tool_end(tool.index, null);
        }
    }

    pub fn has_tool(state: *State, index: u32) bool {
        return state.find_tool(index) != null;
    }

    pub fn has_tools(state: *const State) bool {
        return state.tools.items.len > 0;
    }
};

// Reading a document without errors: a missing member or a wrong kind reads as absent.

pub fn get(doc: *const Document, at: ?Index, name: []const u8) ?Index {
    const index = at orelse return null;
    if (doc.tag(index) != .object) return null;
    return doc.find(index, name);
}

pub fn string(doc: *const Document, at: ?Index) []const u8 {
    const index = at orelse return "";
    if (doc.tag(index) != .string) return "";
    return doc.string(index);
}

pub fn is_string(doc: *const Document, at: ?Index) bool {
    const index = at orelse return false;
    return doc.tag(index) == .string;
}

/// An integer, or a float with a whole value.
pub fn integer(doc: *const Document, at: ?Index) ?i64 {
    const index = at orelse return null;
    switch (doc.tag(index)) {
        .integer => return doc.integer(index),
        .float => {
            const value = doc.number(index);
            if (value != @trunc(value) or @abs(value) > 9007199254740992.0) return null;
            return @intFromFloat(value);
        },
        else => return null,
    }
}

pub fn number(doc: *const Document, at: ?Index) ?f64 {
    const index = at orelse return null;
    return switch (doc.tag(index)) {
        .integer, .float => doc.number(index),
        else => null,
    };
}

/// A token count: a non-negative integer, else 0.
pub fn count(doc: *const Document, at: ?Index) u64 {
    const value = integer(doc, at) orelse return 0;
    if (value < 0) return 0;
    return @intCast(value);
}

/// A stream index: 0 up to `TOOLS_MAX * 64`, else null.
pub fn small_index(doc: *const Document, at: ?Index) ?u32 {
    const value = integer(doc, at) orelse return null;
    if (value < 0 or value >= TOOLS_MAX * 64) return null;
    return @intCast(value);
}
