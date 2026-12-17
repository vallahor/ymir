//! The tool catalog: the one seam between the callers of the harness tools (codemode and the
//! native agent) and the tools. A caller lists the tools, starts a call by name and waits for its
//! result. The catalog runs no policy check: the caller checks a call before it starts it, so one
//! call writes one audit row.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const agent_tools = @import("../agent/tools.zig");
const write_target_module = @import("../platform/write_target.zig");
const WriteTarget = write_target_module.WriteTarget;

/// What a call may change, for the caller's run order.
pub const Effect = enum(u8) {
    /// Changes nothing: may run ahead and overlap other reads.
    read,
    /// Changes files: in call order; a later read of an overlapping path waits for it.
    write,
    /// Runs programs: waits for every earlier call.
    process,
    /// Coordination (mail, plans, subagents): waits for every earlier call.
    agents,
};

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    schema_json: []const u8,
    effect: Effect,
    /// The argument fields the tool takes: a caller may refuse an unknown field before any
    /// effect. Empty: no check.
    fields: []const []const u8 = &.{},
    /// The result depends only on the files under `args.path`: such a read waits only for a
    /// pending write of an overlapping path.
    path_scoped: bool = false,
    /// Not callable from inside codemode: the reason; null: callable.
    nested_refusal: ?[]const u8 = null,
};

pub const Result = struct {
    /// The text the model reads. In the arena of `wait`.
    text: []const u8,
    /// The structured result as one JSON object; "" none.
    details_json: []const u8 = "",
    /// The result of the call's wire item when it is not `details_json` ("": the same): a
    /// structured grep's item shows the backend, as a text grep's does.
    wire_details: []const u8 = "",
    /// The tool failed (an error, a nonzero exit, a refusal): `text` says why.
    failed: bool = false,
    /// A read refused an image: `details_json` names the file, and a direct read gives it to
    /// the agent, which sends the image to a model that takes one.
    image: bool = false,
    /// Structured grep annotated a nonempty set of hits.
    outline_read: bool = false,
    /// A foreground shell exited successfully by itself. Not sent over the wire.
    test_passed: bool = false,
    /// TestReuse skipped running the shell for this call. Not sent over the wire.
    reuse_skipped: bool = false,
    /// A navigation line for the model ("[in Name first-last]"; "" none): it follows a direct
    /// call's text and a script's output, never the text a script gets.
    nav: []const u8 = "",
};

pub const CallId = enum(u32) { _ };

/// The coordination tools' old names (`ymir_*`) and their names now. No old name runs: a call
/// by one gets RENAMED_REFUSAL, one line that names the tool to call.
const OLD_NAMES: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "ymir_msg", "msg" },
    .{ "ymir_subagent", "subagent" },
    .{ "ymir_plan", "plan" },
    .{ "ymir_wait", "wait" },
    .{ "ymir_consult", "consult" },
    .{ "ymir_claim", "claim" },
    .{ "ymir_decide", "decide" },
    .{ "ymir_decisions", "decisions" },
    .{ "ymir_link", "read_link" },
});

/// The refusal of a call by an old name: the old name, then the new name twice.
pub const RENAMED_REFUSAL = "no tool {s}: it is {s} now; call {s}{{...}} in codemode";

/// The name now of an old tool name; null for any other name.
pub fn new_name(name: []const u8) ?[]const u8 {
    return OLD_NAMES.get(name);
}

pub const StartError = error{ OutOfMemory, UnknownTool, TooManyCalls };

pub const BashPurpose = enum(u8) { tool, test_runner, spec_test, git_query, refs_scan };

pub const WaitScope = struct {
    targets: []const []const u8,
    deadline_ms: ?i64,
    active_until_ms: ?i64,
};

pub const StartOptions = struct {
    status: ?@import("status.zig").Observer = null,
    file_lease: @import("file_cache.zig").Lease = .none,
    structured: bool = false,
    bash_purpose: BashPurpose = .tool,
    /// The call comes from a codemode script, not straight from the model.
    script: bool = false,
    /// Present only for a nested call of the public wait helper.
    wait_scope: ?WaitScope = null,
    /// A codemode helper's own call (git, tail, procs, tests, ...): a bash call's details also
    /// keep `output`, the command's output with no trailer, which the helper reads.
    helper: bool = false,
    /// The id of the tool call (a script's call: `<script call id>/<n>`): the first part of a
    /// bash spill file name. "": `call`.
    call_id: []const u8 = "",
    /// Source line in a codemode call; zero for a direct call.
    line: u32 = 0,
    /// The enclosing codemode call ID, not a synthetic child ID.
    parent_call_id: []const u8 = "",
    /// Optional write target borrowed until `wait` completes; null opens directly.
    write_target: ?WriteTarget = null,
    /// `.required`: the policy is on and a native write without `write_target` is refused.
    bound_mode: write_target_module.BoundMode = .optional,
};

pub const Catalog = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The tools in a fixed order. Lives as long as the catalog.
        list: *const fn (context: *anyopaque) []const Tool,
        /// Starts one call; it runs on another thread. `args_json` lives only for this call.
        /// `stop` turns true on a cancel: a running call then ends failed with "interrupted".
        /// `stop` must outlive the call. Every started call is waited for once.
        start: *const fn (
            context: *anyopaque,
            name: []const u8,
            args_json: []const u8,
            options: StartOptions,
            stop: *const std.atomic.Value(bool),
        ) StartError!CallId,
        /// Blocks until the call ended and frees its slot; the texts go in `arena`.
        wait: *const fn (
            context: *anyopaque,
            id: CallId,
            arena: std.mem.Allocator,
        ) error{OutOfMemory}!Result,
    };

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
};

/// The harness tools, in catalog order.
pub const Kind = @import("../codemode/tool_names.zig").BuiltinKind;
pub const KIND_COUNT = @backingInt(Kind.powershell);
// no reference test: git grep -in powershell a0301b53d -- src
test "Windows catalog: PowerShell replaces only the shell slot" {
    const selected = tools_for(.v5_1);
    for (selected, TOOLS, 0..) |tool, original, i| {
        if (i == @backingInt(Kind.bash)) {
            try testing.expectEqualStrings("powershell", tool.name);
            try testing.expectEqualStrings(original.schema_json, tool.schema_json);
            try testing.expect(std.mem.find(u8, tool.description, "PowerShell 5.1") != null);
        } else try testing.expectEqualDeep(original, tool);
    }
    try testing.expectEqualDeep(TOOLS, tools_for(null).*);
    try testing.expectEqualStrings("powershell", tools_for(.v7)[3].name);
    try testing.expect(std.mem.find(u8, tools_for(.v7)[3].description, "PowerShell 7") != null);
}

const PowerShellVersion = @import("procs.zig").PowerShellVersion;

pub fn tools_for(version: ?PowerShellVersion) *const [KIND_COUNT]Tool {
    return switch (version orelse return &TOOLS) {
        .v5_1 => &POWERSHELL_5_TOOLS,
        .v7 => &POWERSHELL_7_TOOLS,
    };
}

pub fn schemas_for(version: ?PowerShellVersion) *const [KIND_COUNT]types.ToolSchema {
    return switch (version orelse return &SCHEMAS) {
        .v5_1 => &POWERSHELL_5_SCHEMAS,
        .v7 => &POWERSHELL_7_SCHEMAS,
    };
}

/// The result text of a call that a cancel stopped (01 section 6.9).
pub const INTERRUPTED = agent_tools.INTERRUPTED;

/// Bash help shown to a Lua script. The provider has its own description.
pub const SCRIPT_BASH_DESCRIPTION = "Run bash -c in the project; capped output, " ++
    "timeout in seconds (default 120). background=true returns a job id at once; job=ID gives " ++
    "its state and output tail (status_only=true requires job and omits output reads/fields; " ++
    "kill=true still cancels), wait=N waits up to N s for its end, kill=true ends it. " ++
    "Jobs end with the session or a stop.";

pub const TOOLS = [KIND_COUNT]Tool{
    .{
        .name = "read",
        .description = "Read numbered lines (page with offset/limit). " ++
            "symbol= one definition (part of a name lists matches); symbols=[...] several; " ++
            "outline=true lists definitions (a folder: per file); kinds filters, " ++
            "body=true reads bodies. With symbol=: skeleton=true elides child bodies; " ++
            "callees/callers=true list what it calls and what calls it. On a file over 32 KB, " ++
            "full=true reads lines, not its outline.",
        .schema_json = "{\"type\":\"object\"," ++
            "\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"file or folder\"}," ++
            "\"offset\":{\"type\":\"integer\",\"description\":\"1-based\"}," ++
            "\"limit\":{\"type\":\"integer\"},\"body\":{\"type\":\"boolean\"}," ++
            "\"symbol\":{\"type\":\"string\",\"description\":\"Foo or Parent.Foo\"}," ++
            "\"symbols\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}," ++
            "\"outline\":{\"type\":\"boolean\"}," ++
            "\"kinds\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"function, ...\"}," ++
            "\"region\":{\"type\":[\"integer\",\"object\"]," ++
            "\"properties\":{\"line\":{\"type\":\"integer\"}," ++
            "\"context\":{\"type\":\"integer\"}}," ++
            "\"required\":[\"line\"]," ++
            "\"description\":\"line N or {line, context?}: the definition holding it\"}," ++
            "\"skeleton\":{\"type\":\"boolean\"},\"callees\":{\"type\":\"boolean\"}," ++
            "\"full\":{\"type\":\"boolean\",\"description\":\"a file over 32 KB: lines, not outline\"}," ++
            "\"callers\":{\"type\":\"boolean\"}},\"required\":[\"path\"]}",
        .effect = .read,
        .fields = &.{
            "path", "offset",   "limit",   "symbol",  "symbols", "outline", "kinds", "region",
            "body", "skeleton", "callees", "callers", "full",
        },
        .path_scoped = true,
    },
    .{
        .name = "write",
        .description = "Write a whole file, or append at EOF with append= (folders are made).",
        .schema_json = "{\"type\":\"object\",\"properties\":{" ++
            "\"path\":{\"type\":\"string\"}," ++
            "\"content\":{\"type\":\"string\"}," ++
            "\"append\":{\"type\":\"string\"}" ++
            "},\"required\":[\"path\"]}",
        .effect = .write,
        .fields = &.{ "path", "content", "append" },
    },
    .{
        .name = "edit",
        .description = "Replace text in a file. old must match exactly once. edits: several " ++
            "replacements, in order, written once. near=LINE picks the match closest to that " ++
            "line. An edits item written against the original file applies there when it " ++
            "overlaps no earlier item.",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
            "\"near\":{\"type\":\"integer\",\"description\":\"line of the wanted match when " ++
            "old repeats\"},\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}," ++
            "\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{" ++
            "\"near\":{\"type\":\"integer\",\"description\":\"line of the wanted match when " ++
            "old repeats\"},\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}}," ++
            "\"required\":[\"old\",\"new\"]}}},\"required\":[\"path\"]}",
        .effect = .write,
        .fields = &.{ "path", "old", "new", "edits", "near" },
    },
    .{
        .name = "bash",
        .description = "Run a bash command in the working folder (sandboxed). timeout: seconds " ++
            "(default 120). background=true: returns a job id; job=ID with wait=seconds or " ++
            "kill=true: its state, exit and output tail; status_only=true requires job, reads " ++
            "its state and keeps it (kill=true still ends it).",
        .schema_json = "{\"type\":\"object\",\"properties\":{" ++
            "\"command\":{\"type\":\"string\"},\"timeout\":{\"type\":\"number\"}," ++
            "\"background\":{\"type\":\"boolean\"},\"job\":{\"type\":\"string\"}," ++
            "\"wait\":{\"type\":[\"number\",\"boolean\"]},\"kill\":{\"type\":\"boolean\"}," ++
            "\"status_only\":{\"type\":\"boolean\"}}}",
        .effect = .process,
        .fields = &.{ "command", "timeout", "background", "job", "wait", "kill", "status_only" },
    },
    .{
        .name = "grep",
        .description = "Search file contents with a regex (RE2-like) or a literal. path: a file " ++
            "or folder; glob: file filter; limit: matches shown; context: lines around each " ++
            "match; expand=\"definition\": each match's enclosing definition; body=true reads it.",
        .schema_json = "{\"type\":\"object\"," ++
            "\"properties\":{\"pattern\":{\"type\":\"string\"}," ++
            "\"path\":{\"type\":\"string\"},\"glob\":{\"type\":\"string\"}," ++
            "\"ignoreCase\":{\"type\":\"boolean\"}," ++
            "\"literal\":{\"type\":\"boolean\",\"description\":\"plain text, not regex\"}," ++
            "\"context\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":4294967295," ++
            "\"description\":\"lines around each match (0)\"}," ++
            "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":4294967295," ++
            "\"description\":\"max output lines (100)\"}," ++
            "\"expand\":{\"type\":\"string\",\"enum\":[\"definition\",\"none\"]}," ++
            "\"body\":{\"type\":\"boolean\"}},\"required\":[\"pattern\"]}",
        .effect = .read,
        .fields = &.{
            "pattern",
            "path",
            "glob",
            "literal",
            "ignoreCase",
            "limit",
            "context",
            "body",
            "expand",
        },
        .path_scoped = true,
    },
    .{
        .name = "find",
        .description = "Find files by glob (* in a name, ** across folders). " ++
            "path: the folder; limit: paths shown.",
        .schema_json = "{\"type\":\"object\"," ++
            "\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}," ++
            "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":4294967295," ++
            "\"description\":\"Maximum files (default 1000).\"}},\"required\":[\"pattern\"]}",
        .effect = .read,
        .fields = &.{ "pattern", "path", "limit" },
        .path_scoped = true,
    },
    .{
        .name = "ls",
        .description = "List a folder: its folders and files.",
        .schema_json =
        \\{"type":"object","properties":{"path":{"type":"string"},"limit":{"type":"integer"}}}
        ,
        .effect = .read,
        .fields = &.{ "path", "limit" },
        .path_scoped = true,
    },
};

comptime {
    for (TOOLS, 0..) |tool, index| {
        assert(std.mem.eql(u8, tool.name, @tagName(@as(Kind, @fromBackingInt(@as(u8, index))))));
    }
}

/// The schemas the native agent sends, in catalog order.
pub const SCHEMAS = schemas_of(TOOLS);
const POWERSHELL_5_TOOLS = with_powershell(.v5_1);
const POWERSHELL_7_TOOLS = with_powershell(.v7);
const POWERSHELL_5_SCHEMAS = schemas_of(POWERSHELL_5_TOOLS);
const POWERSHELL_7_SCHEMAS = schemas_of(POWERSHELL_7_TOOLS);

fn with_powershell(comptime version: PowerShellVersion) [KIND_COUNT]Tool {
    var out = TOOLS;
    const shell = &out[@backingInt(Kind.bash)];
    shell.name = @tagName(Kind.powershell);
    shell.description = "Run commands in " ++ version.label() ++
        " in the working folder; capped output, timeout in seconds (default 120). " ++
        "background=true returns a job id; job=ID gives its state and output tail. " ++
        "wait=N waits up to N s, kill=true ends the job; status_only=true omits output. " ++
        "Jobs end with the session or a stop.";
    return out;
}

fn schemas_of(tools: [KIND_COUNT]Tool) [KIND_COUNT]types.ToolSchema {
    var out: [KIND_COUNT]types.ToolSchema = undefined;
    for (tools, 0..) |tool, index| {
        out[index] = .{
            .name = tool.name,
            .description = tool.description,
            .schema = tool.schema_json,
        };
    }
    return out;
}

pub const kind_of = @import("../codemode/tool_names.zig").kind_of;

pub fn tool_of(kind: Kind) *const Tool {
    if (kind == .powershell) return &POWERSHELL_7_TOOLS[@backingInt(Kind.bash)];
    return &TOOLS[@backingInt(kind)];
}

/// The lane of a call in the native agent's batch order (D11): reads run together, writes in
/// a batch, bash alone.
pub fn lane_of(kind: Kind) agent_tools.Lane {
    return switch (kind) {
        .read, .grep, .find, .ls => .read,
        .write, .edit => .write,
        .bash, .powershell => .bash,
    };
}

const testing = std.testing;
const agent_module = @import("../agent/agent.zig");

test "harness catalog: names, lanes and effects agree" {
    for (TOOLS, 0..) |tool, index| {
        const kind = kind_of(tool.name).?;
        try testing.expectEqual(index, @backingInt(kind));
        const lane = lane_of(kind);
        switch (tool.effect) {
            .read => try testing.expectEqual(agent_tools.Lane.read, lane),
            .write => try testing.expectEqual(agent_tools.Lane.write, lane),
            .process => try testing.expectEqual(agent_tools.Lane.bash, lane),
            .agents => return error.TestUnexpectedResult,
        }
        // Each schema is one JSON object.
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            testing.allocator,
            tool.schema_json,
            .{},
        );
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);
    }
}

test "harness catalog: the tool payload stays under its ceilings" {
    // Each request also sends the agent's own checkpoint and rewind schemas.
    const payload = agent_module.tool_payload(
        &SCHEMAS,
    ) + agent_module.tool_payload(&@import("../agent/rewind.zig").SCHEMAS);
    try testing.expect(payload <= agent_module.TOOL_PAYLOAD_CEILING);
    try testing.expect(payload <= agent_module.TOOL_PAYLOAD_DEFAULT_CEILING);
}

test "tool_renamed: every old ymir_* name has its new name; other names have none" {
    const pairs = [_][2][]const u8{
        .{ "ymir_msg", "msg" },         .{ "ymir_subagent", "subagent" },
        .{ "ymir_plan", "plan" },       .{ "ymir_wait", "wait" },
        .{ "ymir_consult", "consult" }, .{ "ymir_claim", "claim" },
        .{ "ymir_decide", "decide" },   .{ "ymir_decisions", "decisions" },
        .{ "ymir_link", "read_link" },
    };
    for (pairs) |pair| try std.testing.expectEqualStrings(pair[1], new_name(pair[0]).?);
    for ([_][]const u8{ "msg", "read_link", "ymir_", "bash", "" }) |name| {
        try std.testing.expect(new_name(name) == null);
    }
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "no tool ymir_link: it is read_link now; call read_link{...} in codemode",
        try std.mem.print(&buffer, RENAMED_REFUSAL, .{ "ymir_link", "read_link", "read_link" }),
    );
}
