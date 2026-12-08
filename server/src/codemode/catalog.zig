//! The tool catalog seam: codemode calls tools only through a `Catalog` passed in. The harness
//! gives the real one; a test gives a fake. Codemode keeps the order of the calls, their
//! outcomes and the pre-run check; the catalog only starts and waits for one call.
const std = @import("std");
const harness_catalog = @import("../harness/catalog.zig");

pub const CallName = union(enum) {
    builtin: harness_catalog.Kind,
    scout,
    mcp: []const u8,
    other: []const u8,

    pub fn decode(text: []const u8) CallName {
        if (harness_catalog.kind_of(text)) |kind| return .{ .builtin = kind };
        const standalone = std.StaticStringMap(CallName).initComptime(.{
            .{ "scout", .scout },
        });
        if (standalone.get(text)) |known| return known;
        if (std.mem.startsWith(u8, text, "mcp__")) return .{ .mcp = text };
        return .{ .other = text };
    }

    pub fn spelling(name: CallName) []const u8 {
        return switch (name) {
            .builtin => |kind| @tagName(kind),
            .scout => @tagName(std.meta.Tag(CallName).scout),
            .mcp, .other => |open_name| open_name,
        };
    }

    pub fn is_patch(name: CallName) bool {
        return switch (name) {
            .builtin => |kind| switch (kind) {
                .edit, .write => true,
                .read, .bash, .powershell, .grep, .find, .ls => false,
            },
            .scout, .mcp, .other => false,
        };
    }
};

/// What a tool can change: codemode stops before a call with an effect when an earlier failure
/// was not read (codemode.zig, outcomes).
pub const Effect = enum { read, write, process, agents };

pub const Expect = enum { ok, fail, any };
pub const ResultOption = enum { structured, expect };
pub const EXPECT_CONFLICT = "expect=\"{t}\" in the argument table conflicts with " ++
    "expect=\"{t}\" in the result options table";

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    schema_json: []const u8,
    effect: Effect,
    /// The argument fields the tool takes (empty: not checked before the run).
    fields: []const []const u8 = &.{},
    /// The tool takes a `path` argument inside the workspace.
    path_scoped: bool = false,
    /// The schema lists every field: codemode takes typos, drops unknown fields and names
    /// missing required ones before the call (tool_fields.zig).
    strict: bool = false,
    /// The native plan receiver takes lists for its plan and step fields.
    plan_lists: bool = false,
    /// Why codemode does not call this tool from a script (null: it may).
    nested_refusal: ?[]const u8 = null,
    /// False: only a helper of the same name calls the tool; a script does not see it
    /// (tools.NAME, ALL_TOOLS, TOOL_CATALOG).
    listed: bool = true,
};

/// A script's empty table comes as an empty object ({}), as json.encode writes it. A field
/// of `T` that takes a list or a string reads `{}` as an empty list, as the helper's Lua
/// table would.
pub fn empty_lists(comptime T: type, arena: std.mem.Allocator, input: *std.json.Value) void {
    if (input.* != .object) return;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (comptime @typeInfo(Field) == .pointer) {
            if (input.object.getPtr(name)) |field| {
                if (field.* == .object and field.object.count() == 0) {
                    field.* = .{ .array = .init(arena) };
                }
            }
        }
    }
}

/// A helper's arguments as `T`, with empty_lists applied.
pub fn parse_lists(
    comptime T: type,
    arena: std.mem.Allocator,
    json: []const u8,
    options: std.json.ParseOptions,
) (std.json.ParseError(std.json.Scanner) || std.json.ParseFromValueError)!T {
    var input = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, options);
    empty_lists(T, arena, &input);
    return std.json.parseFromValueLeaky(T, arena, input, options);
}

pub const NestedOp = @import("NestedOp.zig");

pub const Result = struct {
    ops: []const NestedOp = &.{},
    ops_dropped: u32 = 0,

    text: []const u8,
    /// The structured fields as one JSON object ("": none).
    details_json: []const u8 = "",
    /// The result of the call's wire item when it is not `details_json` ("": the same).
    wire_details: []const u8 = "",
    failed: bool = false,
    /// A script's result: a call with an effect ended without failure or refusal (the loop
    /// brake's state change).
    state_changed: bool = false,
    /// A script's result: the tool calls it made (0: the loop brake does not count the run).
    tool_calls: u32 = 0,
    /// The policy check refused the whole script before any call ran.
    refused: bool = false,
    /// The call took actual mail, not an empty inbox or a timeout. Not sent on the wire.
    mail_taken: bool = false,
    /// The grep result includes a read-only outline of its hits.
    outline_read: bool = false,
    /// A script's result: the calls it made, in run order.
    nested: []const Nested = &.{},
    /// The script's retained edit records, before fitting the parent end.
    patch_coverage: @import("RetainedPatches.zig").Coverage = .{},
    /// A navigation line for the model ("" none): the run shows it after the script's output,
    /// never in the text the script gets.
    nav: []const u8 = "",
    /// The id of the plan this call created (0: none).
    created_plan: i64 = 0,
};

/// One call a script made, for the agent's guide. The strings live with the result.
pub const Nested = struct {
    name: []const u8,
    args_json: []const u8,
    /// The result text of a failed call or of a search (grep, scout); else empty: the guide
    /// reads no other.
    text: []const u8 = "",
    failed: bool = false,
    /// The gate refused the call: it ran nothing.
    refused: bool = false,
    /// The script asked for structured data instead of the display text.
    structured: bool = false,
    /// The call's number in the script, from 1.
    number: u32 = 0,
    /// The unified patch of a write or an edit; else empty.
    patch: []const u8 = "",
    /// The record was past its byte budget: the patch was not kept.
    patch_omitted: bool = false,
    created_plan: i64 = 0,

    pub const Status = enum { ok, @"error" };
};

/// Sees each call of a script as it starts and as it ends, so a client shows it while the
/// script runs. `number` counts the script's calls from 1. The texts are valid for the callback
/// only.
pub const Observer = struct {
    context: *anyopaque,
    /// Bind progress to one visible child. A recorder for held items has no live sink.
    status: ?*const fn (*anyopaque, std.mem.Allocator, u32) ?Status = null,
    started: *const fn (
        context: *anyopaque,
        number: u32,
        name: []const u8,
        args_json: []const u8,
    ) void,
    ended: *const fn (
        context: *anyopaque,
        number: u32,
        name: []const u8,
        text: []const u8,
        details_json: []const u8,
        failed: bool,
    ) void,

    pub const Status = @import("../harness/status.zig").Observer;
};

pub const CallId = enum(u32) { _ };

pub const StartError = error{ OutOfMemory, UnknownTool };

pub const BashPurpose = harness_catalog.BashPurpose;
pub const StartOptions = harness_catalog.StartOptions;
pub const WaitScope = harness_catalog.WaitScope;
/// A live view for one effect. Do not keep it between calls or across a grant request.
pub const Access = struct {
    profile: @import("capability.zig").Profile,
    offer: ?@import("../platform/secrets.zig").Offer = null,
};

pub const Catalog = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        access: ?*const fn (*anyopaque, std.mem.Allocator) error{OutOfMemory}!?Access = null,
        /// The tools, in a fixed order. The slice lives as long as the catalog.
        list: *const fn (context: *anyopaque) []const Tool,
        /// Starts one call. A call that sees `stop` ends failed with the text "interrupted".
        /// Every started call is waited for once.
        start: *const fn (
            context: *anyopaque,
            name: []const u8,
            args_json: []const u8,
            options: StartOptions,
            stop: *const std.atomic.Value(bool),
        ) StartError!CallId,
        /// The result of call `id`, its text in `arena`.
        wait: *const fn (context: *anyopaque, id: CallId, arena: std.mem.Allocator) error{
            OutOfMemory,
        }!Result,
    };

    pub fn access(catalog: Catalog, arena: std.mem.Allocator) error{OutOfMemory}!?Access {
        const resolve = catalog.vtable.access orelse return null;
        return resolve(catalog.context, arena);
    }

    pub fn list(catalog: Catalog) []const Tool {
        return catalog.vtable.list(catalog.context);
    }

    pub fn start(
        catalog: Catalog,
        name: []const u8,
        args_json: []const u8,
        structured: bool,
        stop: *const std.atomic.Value(bool),
    ) StartError!CallId {
        return catalog.start_with(name, args_json, .{ .structured = structured }, stop);
    }

    pub fn start_with(
        catalog: Catalog,
        name: []const u8,
        args_json: []const u8,
        options: StartOptions,
        stop: *const std.atomic.Value(bool),
    ) StartError!CallId {
        return catalog.vtable.start(catalog.context, name, args_json, options, stop);
    }

    pub fn wait(catalog: Catalog, id: CallId, arena: std.mem.Allocator) error{OutOfMemory}!Result {
        return catalog.vtable.wait(catalog.context, id, arena);
    }

    /// The tool named `name`, or null.
    pub fn find(catalog: Catalog, name: []const u8) ?Tool {
        for (catalog.list()) |tool| {
            if (std.mem.eql(u8, tool.name, name)) return tool;
        }
        return null;
    }
};
