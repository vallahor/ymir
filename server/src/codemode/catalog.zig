//! The tool catalog seam: codemode calls tools only through a `Catalog` passed in. The harness
//! gives the real one; a test gives a fake. Codemode keeps the order of the calls, their
//! outcomes and the pre-run check; the catalog only starts and waits for one call.
const std = @import("std");
const harness_catalog = @import("../harness/catalog.zig");

/// The shown name (`CallName.shown`) of the catalog tool `name`.
pub fn shown_name(name: []const u8) []const u8 {
    return CallName.decode(name).shown();
}

pub const CallName = union(enum) {
    builtin: harness_catalog.Kind,
    mcp: []const u8,
    other: []const u8,

    pub fn decode(text: []const u8) CallName {
        if (harness_catalog.kind_of(text)) |kind| return .{ .builtin = kind };
        if (std.mem.startsWith(u8, text, "mcp__")) return .{ .mcp = text };
        return .{ .other = text };
    }

    pub fn spelling(name: CallName) []const u8 {
        return switch (name) {
            .builtin => |kind| @tagName(kind),
            .mcp, .other => |open_name| open_name,
        };
    }

    /// The name a script calls the tool by, for text the model reads: a script runs the shell
    /// tools as `run{}`. Comparisons and records keep `spelling`.
    pub fn shown(name: CallName) []const u8 {
        return switch (name) {
            .builtin => |kind| switch (kind) {
                .bash, .powershell => "run",
                .read, .write, .edit, .grep, .find, .ls => @tagName(kind),
            },
            .mcp, .other => |open_name| open_name,
        };
    }

    pub fn is_patch(name: CallName) bool {
        return switch (name) {
            .builtin => |kind| switch (kind) {
                .edit, .write => true,
                .read, .bash, .powershell, .grep, .find, .ls => false,
            },
            .mcp, .other => false,
        };
    }
};

pub const McpDisplay = struct {
    server: []const u8,
    member: []const u8,
};

/// Extracts the human-readable MCP server and remote tool names from the catalog entry.
/// Prefers the canonical `"MCP server <server>, tool <member>."` description prefix (which
/// survives FNV-1a hashing of hyphenated names) and falls back to splitting `mcp__<srv>__<tool>`.
pub fn mcp_display_parts(tool_name: []const u8, description: []const u8) ?McpDisplay {
    if (!std.mem.startsWith(u8, tool_name, "mcp__")) return null;
    const prefix = "MCP server ";
    if (std.mem.startsWith(u8, description, prefix)) {
        const after_srv = description[prefix.len..];
        const mid = ", tool ";
        if (std.mem.indexOf(u8, after_srv, mid)) |mid_idx| {
            const srv = after_srv[0..mid_idx];
            const after_tool = after_srv[mid_idx + mid.len ..];
            const end_idx = std.mem.indexOf(u8, after_tool, ". ") orelse
                (if (std.mem.endsWith(u8, after_tool, ".")) after_tool.len - 1 else after_tool.len);
            const member = after_tool[0..end_idx];
            if (srv.len > 0 and member.len > 0) {
                return .{ .server = srv, .member = member };
            }
        }
    }
    const rest = tool_name["mcp__".len..];
    const sep = std.mem.indexOf(u8, rest, "__") orelse return null;
    const srv = rest[0..sep];
    const member = rest[sep + 2 ..];
    if (srv.len == 0 or member.len == 0) return null;
    return .{ .server = srv, .member = member };
}

/// True when `s` is a plain Lua identifier (`[A-Za-z_][A-Za-z0-9_]*`).
pub fn is_lua_ident(s: []const u8) bool {
    if (s.len == 0) return false;
    switch (s[0]) {
        'a'...'z', 'A'...'Z', '_' => {},
        else => return false,
    }
    for (s[1..]) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

/// Converts a hyphenated MCP server/tool name (e.g. `resolve-library-id`) into a valid Lua
/// snake_case identifier alias (`resolve_library_id`), or returns null if unchanged or non-ident.
pub fn mcp_ident_alias(
    arena: std.mem.Allocator,
    raw: []const u8,
) std.mem.Allocator.Error!?[]const u8 {
    if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, '-') == null) return null;
    switch (raw[0]) {
        'a'...'z', 'A'...'Z', '_' => {},
        else => return null,
    }
    for (raw[1..]) |b| switch (b) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
        else => return null,
    };
    const out = try arena.dupe(u8, raw);
    for (out) |*b| {
        if (b.* == '-') b.* = '_';
    }
    return out;
}

/// True when `a` and `b` match either verbatim or after normalizing `-` to `_`.
pub fn mcp_part_eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const na = if (ca == '-') '_' else ca;
        const nb = if (cb == '-') '_' else cb;
        if (na != nb) return false;
    }
    return true;
}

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
    /// as a global.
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

/// A failure of a script's run that its result does not flag: the text holds valid output and
/// the error block, and the model reads both. A reader that asks whether the whole script ran
/// reads this with `Result.failed`.
pub const Unflagged = enum {
    none,
    /// A read missed, the other reads ran and the script printed.
    read_miss,
};

pub const Result = struct {
    ops: []const NestedOp = &.{},
    ops_dropped: u32 = 0,

    text: []const u8,
    /// The structured fields as one JSON object ("": none).
    details_json: []const u8 = "",
    /// The result of the call's wire item when it is not `details_json` ("": the same).
    wire_details: []const u8 = "",
    failed: bool = false,
    /// A script's result: the failure that `failed` leaves out.
    unflagged: Unflagged = .none,
    /// A script's result: a call with an effect ended without failure or refusal (the loop
    /// brake's state change).
    state_changed: bool = false,
    /// A script ran a mutating native helper (e.g. git.<verb>) without a nested catalog record.
    unrecorded_effect: bool = false,
    /// Tree print before the script's first shell/MCP/git-write call, for guide baseline check.
    tree_before: ?@import("../agent/tree_print.zig").Print = null,
    /// Tree diff computed by the script across its shell/MCP/git-write calls, reused by guide.
    tree_diff: ?@import("../agent/tree_print.zig").Tree.Diff = null,
    /// Tree print after the script's last shell/MCP/git-write call, reused by guide.
    tree_after: ?@import("../agent/tree_print.zig").Print = null,
    /// TestReuse skipped running the shell for this call.
    reuse_skipped: bool = false,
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
/// A live view for one effect: the profile of the in-process path checks and the policy's read
/// check. Do not keep it between calls.
pub const Access = struct {
    profile: capability.Profile,
    /// The policy's read check; null: the policy is off.
    policy: ?capability.ReadCheck = null,
};
const capability = @import("capability.zig");
pub const Catalog = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The access view of an effect; null (or a null answer): no path check.
        access: ?*const fn (
            context: *anyopaque,
            arena: std.mem.Allocator,
        ) error{OutOfMemory}!?Access = null,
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

    /// The live access view of one effect; null: the policy and the sandbox are both off, so
    /// no path check runs (an O(1) answer with no allocation).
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
