//! Declarative `.zon` workflow blueprints compiled to deterministic durable Lua workflows.
//!
//! Files under `<workspace>/.ymir/workflows/<name>.zon`, `~/.ymir/workflows/<name>.zon`, or
//! bundled Tier-3 defaults declare a strict closed-world stage graph parsed natively with
//! `std.zon.parse.fromSlice` (`ignore_unknown_fields = false`) -- no Zig toolchain is required
//! on target machines. Validated blueprints compile to deterministic Lua targeting the journaled
//! `workflow/runtime.zig` engine (replay, `dry_replay`, `workflow.patch`, inline mode, nested
//! `workflow.start`, remote `target` dispatch, and `workflow.wait` all work identically).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const LuaParser = @import("../lua/parser.zig");
const provider_types = @import("../providers/types.zig");
const run_module = @import("../subagent/run.zig");
const specializations = @import("specializations.zig");

/// Maximum stages allowed in one declarative `.zon` workflow.
pub const STAGES_MAX: u32 = 32;
/// Maximum parallel branches allowed in one `.parallel` stage.
pub const BRANCHES_MAX: u32 = 16;
/// Maximum revision transitions back to already-visited stages.
pub const REVISIONS_MAX: u32 = 10;
/// Hard execution step limit emitted into the compiled Lua loop.
pub const STEPS_MAX: u32 = 128;
/// Maximum iterations allowed in one `.loop` stage.
pub const ITERATIONS_MAX: u32 = 64;
/// Default iteration limit for a `.loop` stage when `max_iterations` is omitted.
pub const DEFAULT_LOOP_ITERATIONS: u32 = 10;
/// Maximum options allowed on a human `.gate` stage.
pub const DECIDE_OPTIONS_MAX: u32 = 8;
/// Maximum declared input parameters on a workflow.
pub const INPUTS_MAX: u32 = 16;
/// A declared `accept` input (a list or one string) goes to every stage as part of the task.
const ACCEPT_LUA =
    \\if type(args.accept) == "string" and args.accept ~= "" then args.accept = { args.accept } end
    \\if type(args.accept) == "table" and #args.accept > 0 then
    \\  _task = _task .. "\n\nAcceptance checks:\n- " .. table.concat(args.accept, "\n- ")
    \\end
    \\
;
/// The args that hold the caller's choice of the agents; a workflow cannot declare them.
pub const ChoiceKey = enum { model, effort, models };
/// The caller's `model`, `effort` and `models` (by stage id) win over the values of a stage; a
/// nested workflow gets them in its args (`contract.zig` checks and resolves them).
const CALLER_CHOICE_LUA =
    \\local function _model(id)
    \\  return (type(args.models) == "table" and args.models[id]) or args.model
    \\end
    \\local function _nested(id, a)
    \\  local c = {}
    \\  for k, v in pairs(a or {}) do c[k] = v end
    \\  c.model = _model(id) or c.model
    \\  c.effort = args.effort or c.effort
    \\  return c
    \\end
    \\
;
/// Maximum discovery tags on a workflow.
pub const TAGS_MAX: u32 = 16;
/// Maximum length in bytes of a stage, branch, or input identifier.
pub const ID_LEN_MAX: usize = 64;
/// Maximum length in bytes of a target host specification.
pub const TARGET_LEN_MAX: usize = 128;
/// Maximum length in bytes of a relative callbacks `.lua` filename.
pub const CALLBACKS_PATH_MAX: usize = 128;

/// Closed set of stage kinds in a declarative `.zon` workflow.
pub const StageKind = enum {
    agent,
    workflow,
    check,
    gate,
    parallel,
    script,
    loop,
};

/// Aggregation policy for a `.parallel` fan-out stage.
pub const ParallelPolicy = enum {
    all_ok,
    any_ok,
};

/// Declared input parameter for workflow discovery and runtime validation.
pub const InputSpec = struct {
    name: []const u8,
    description: []const u8 = "",
    required: bool = false,
    default: ?[]const u8 = null,
    /// A Lua value for the ready-to-use call when the input is not a text.
    example: ?[]const u8 = null,
};

/// Workflow-wide defaults inherited by agent stages and parallel branches.
pub const AgentDefaults = struct {
    model: ?[]const u8 = null,
    effort: ?provider_types.Effort = null,
    worktree: ?bool = null,
    specialization: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
};

/// One branch in a `.parallel` fan-out stage (either an agent or a nested workflow).
pub const ParallelBranch = struct {
    id: []const u8,
    role: ?run_module.TaskKind = null,
    task: ?[]const u8 = null,
    workflow: ?[]const u8 = null,
    args: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?provider_types.Effort = null,
    worktree: ?bool = null,
    target: ?[]const u8 = null,
    specialization: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    prompt_mode: specializations.PromptMode = .append,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
};

/// One stage in a declarative `.zon` workflow graph.
pub const StageSpec = struct {
    id: []const u8,
    kind: StageKind,
    role: ?run_module.TaskKind = null,
    task: ?[]const u8 = null,
    of: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?provider_types.Effort = null,
    worktree: ?bool = null,
    workflow: ?[]const u8 = null,
    args: ?[]const u8 = null,
    target: ?[]const u8 = null,
    specialization: ?[]const u8 = null,
    instructions: ?[]const u8 = null,
    prompt_mode: specializations.PromptMode = .append,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
    question: ?[]const u8 = null,
    options: []const []const u8 = &.{},
    approve: ?[]const u8 = null,
    branches: []const ParallelBranch = &.{},
    policy: ParallelPolicy = .all_ok,
    cancel_losers: bool = false,
    timeout_ms: ?u64 = null,
    script: ?[]const u8 = null,
    before: ?[]const u8 = null,
    validate: ?[]const u8 = null,
    next: ?[]const u8 = null,
    foreach: ?[]const u8 = null,
    while_expr: ?[]const u8 = null,
    until_expr: ?[]const u8 = null,
    max_iterations: ?u32 = null,
    on_ok: []const u8 = "done",
    on_fail: []const u8 = "block",
};

/// Closed-world root schema for `.ymir/workflows/<name>.zon`.
pub const WorkflowSpec = struct {
    name: ?[]const u8 = null,
    description: []const u8 = "",
    when: []const u8 = "",
    tags: []const []const u8 = &.{},
    inputs: []const InputSpec = &.{},
    agent_defaults: AgentDefaults = .{},
    callbacks: ?[]const u8 = null,
    target: ?[]const u8 = null,
    @"inline": bool = false,
    max_revisions: u32 = 2,
    entry: ?[]const u8 = null,
    stages: []const StageSpec,
};

/// Owned discovery metadata extracted from a validated `.zon` workflow.
pub const WorkflowMeta = struct {
    name: []u8,
    description: []u8,
    when: []u8,
    tags: [][]u8,
    inputs: []OwnedInput,
    callbacks: ?[]u8,
    target: ?[]u8,
    inline_mode: bool,
    stage_count: u32,

    pub const OwnedInput = struct {
        name: []u8,
        description: []u8,
        required: bool,
        default: ?[]u8,
    };

    pub fn deinit(self: *WorkflowMeta, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.description);
        gpa.free(self.when);
        for (self.tags) |t| gpa.free(t);
        gpa.free(self.tags);
        for (self.inputs) |inp| {
            gpa.free(inp.name);
            gpa.free(inp.description);
            if (inp.default) |d| gpa.free(d);
        }
        gpa.free(self.inputs);
        if (self.callbacks) |c| gpa.free(c);
        if (self.target) |t| gpa.free(t);
        self.* = undefined;
    }
};

/// Result of extracting metadata from a `.zon` workflow file.
pub const MetaResult = union(enum) {
    ok: WorkflowMeta,
    invalid: []u8,

    pub fn deinit(self: *MetaResult, gpa: Allocator) void {
        switch (self.*) {
            .ok => |*m| m.deinit(gpa),
            .invalid => |msg| gpa.free(msg),
        }
        self.* = .{ .invalid = &.{} };
    }
};

/// Result of parsing, validating, and compiling a `.zon` workflow file.
pub const CompileResult = union(enum) {
    ok: []u8,
    invalid: []u8,

    pub fn deinit(self: *CompileResult, gpa: Allocator) void {
        switch (self.*) {
            .ok => |code| gpa.free(code),
            .invalid => |msg| gpa.free(msg),
        }
        self.* = .{ .invalid = &.{} };
    }
};

const LuaSnippetKind = enum { expr, block };

/// Parses a `.zon` workflow source strictly (`ignore_unknown_fields = false`), validates the
/// stage graph, Lua callbacks, and transitions, and compiles it to deterministic Lua.
pub fn parse_and_compile(
    gpa: Allocator,
    source: []const u8,
    display_path: []const u8,
) error{OutOfMemory}!CompileResult {
    return parse_and_compile_with_callbacks(gpa, source, display_path, null);
}

/// Parses and compiles a `.zon` workflow with an optional pre-loaded `.lua` callbacks module.
pub fn parse_and_compile_with_callbacks(
    gpa: Allocator,
    source: []const u8,
    display_path: []const u8,
    callbacks_lua: ?[]const u8,
) error{OutOfMemory}!CompileResult {
    var place: Place = .{};
    return compile_at(gpa, source, display_path, callbacks_lua, &place);
}

/// The body of `parse_and_compile`; on `.invalid`, `place` names the field with the fault.
fn compile_at(
    gpa: Allocator,
    source: []const u8,
    display_path: []const u8,
    callbacks_lua: ?[]const u8,
    place: *Place,
) error{OutOfMemory}!CompileResult {
    assert(display_path.len > 0);
    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const arena = parse_arena.allocator();

    const spec = switch (try parse_spec(gpa, arena, source, display_path)) {
        .ok => |s| s,
        .invalid => |msg| return .{ .invalid = msg },
    };

    place.* = .{ .field = "callbacks" };
    if (spec.callbacks != null and callbacks_lua == null) {
        const msg = try std.fmt.allocPrint(
            gpa,
            "{s}: workflow declares callbacks = \"{s}\" which was not loaded",
            .{ display_path, spec.callbacks.? },
        );
        return .{ .invalid = msg };
    }
    if (callbacks_lua) |cb_src| {
        if (try check_lua_block(gpa, cb_src)) |err_txt| {
            defer gpa.free(err_txt);
            const msg = try std.fmt.allocPrint(
                gpa,
                "{s}: callbacks module syntax error: {s}",
                .{ display_path, err_txt },
            );
            return .{ .invalid = msg };
        }
    }

    if (try validate_spec(gpa, spec, place)) |err_msg| {
        return .{ .invalid = err_msg };
    }

    const lua_code = try compile_spec(gpa, spec, callbacks_lua);
    return .{ .ok = try with_source(gpa, lua_code, source) };
}

/// Starts the last line of compiled code: a Lua comment with the hash of the code before it and
/// the `.zon` source as a JSON string.
const SOURCE_MARK = "-- ymir .zon source: ";
const HASH_DIGITS = 16;

/// Adds `source` to its compiled `code`, which it takes. A run keeps only the code, so the code
/// tells the stages of the run also after its file changed. Code that would pass the limit of a
/// run row stays without a source.
fn with_source(gpa: Allocator, code: []u8, source: []const u8) error{OutOfMemory}![]u8 {
    errdefer gpa.free(code);
    const text = try std.json.Stringify.valueAlloc(gpa, source, .{});
    defer gpa.free(text);
    const hash = std.hash.Wyhash.hash(0, code);
    const out = try gpa.print("{s}" ++ SOURCE_MARK ++ "{x:0>16} {s}\n", .{ code, hash, text });
    if (out.len > run_module.WORKFLOW_CODE_MAX) {
        gpa.free(out);
        return code;
    }
    gpa.free(code);
    return out;
}

pub const Definition = struct { spec: WorkflowSpec, source: []const u8 };

/// The definition that `code` was compiled from; null: the code has none, or changed after.
pub fn definition_of(arena: Allocator, code: []const u8) error{OutOfMemory}!?Definition {
    const body = std.mem.trimEnd(u8, code, "\n");
    const start = if (std.mem.findScalarLast(u8, body, '\n')) |at| at + 1 else 0;
    const line = std.mem.cutPrefix(u8, body[start..], SOURCE_MARK) orelse return null;
    if (line.len <= HASH_DIGITS) return null;
    const hash = std.fmt.parseInt(u64, line[0..HASH_DIGITS], 16) catch return null;
    if (hash != std.hash.Wyhash.hash(0, code[0..start])) return null;
    const source = std.json.parseFromSliceLeaky(
        []const u8,
        arena,
        line[HASH_DIGITS..],
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const spec = switch (try parse_spec(arena, arena, source, "workflow.zon")) {
        .ok => |spec| spec,
        .invalid => return null,
    };
    var place: Place = .{};
    if (try validate_spec(arena, spec, &place) != null) return null;
    return .{ .spec = spec, .source = source };
}

/// Parses and validates a `.zon` workflow and returns its discovery metadata (no Lua codegen).
pub fn parse_meta(
    gpa: Allocator,
    source: []const u8,
    display_path: []const u8,
) error{OutOfMemory}!MetaResult {
    assert(display_path.len > 0);
    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const arena = parse_arena.allocator();

    const spec = switch (try parse_spec(gpa, arena, source, display_path)) {
        .ok => |s| s,
        .invalid => |msg| return .{ .invalid = msg },
    };
    var place: Place = .{};
    if (try validate_spec(gpa, spec, &place)) |err_msg| {
        return .{ .invalid = err_msg };
    }

    const name = try gpa.dupe(u8, spec.name orelse "");
    errdefer gpa.free(name);
    const description = try gpa.dupe(u8, spec.description);
    errdefer gpa.free(description);
    const when = try gpa.dupe(u8, spec.when);
    errdefer gpa.free(when);

    var tags = try gpa.alloc([]u8, spec.tags.len);
    var tags_done: usize = 0;
    errdefer {
        for (tags[0..tags_done]) |t| gpa.free(t);
        gpa.free(tags);
    }
    for (spec.tags, 0..) |t, i| {
        tags[i] = try gpa.dupe(u8, t);
        tags_done = i + 1;
    }

    var inputs = try gpa.alloc(WorkflowMeta.OwnedInput, spec.inputs.len);
    var inputs_done: usize = 0;
    errdefer {
        for (inputs[0..inputs_done]) |inp| {
            gpa.free(inp.name);
            gpa.free(inp.description);
            if (inp.default) |d| gpa.free(d);
        }
        gpa.free(inputs);
    }
    for (spec.inputs, 0..) |inp, i| {
        const iname = try gpa.dupe(u8, inp.name);
        errdefer gpa.free(iname);
        const idesc = try gpa.dupe(u8, inp.description);
        errdefer gpa.free(idesc);
        const idef = if (inp.default) |d| try gpa.dupe(u8, d) else null;
        inputs[i] = .{
            .name = iname,
            .description = idesc,
            .required = inp.required,
            .default = idef,
        };
        inputs_done = i + 1;
    }

    const callbacks = if (spec.callbacks) |c| try gpa.dupe(u8, c) else null;
    errdefer if (callbacks) |c| gpa.free(c);
    const target = if (spec.target) |t| try gpa.dupe(u8, t) else null;

    return .{ .ok = .{
        .name = name,
        .description = description,
        .when = when,
        .tags = tags,
        .inputs = inputs,
        .callbacks = callbacks,
        .target = target,
        .inline_mode = spec.@"inline",
        .stage_count = @intCast(spec.stages.len),
    } };
}

/// Extracts the optional relative `.callbacks` filename from a `.zon` source without full compile.
/// Returns `null` when absent or invalid (full validation reports the exact error later).
pub fn peek_callbacks_path(gpa: Allocator, source: []const u8) error{OutOfMemory}!?[]u8 {
    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const arena = parse_arena.allocator();
    const source_z = try arena.dupeSentinel(u8, source, 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    const spec = std.zon.parse.fromSlice(WorkflowSpec, .{
        .gpa = arena,
        .arena = arena,
        .source = source_z,
        .diagnostics = &diag,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return null,
    };
    const cb = spec.callbacks orelse return null;
    if (!is_valid_callbacks_path(cb)) return null;
    return try gpa.dupe(u8, cb);
}

pub const ParseSpecResult = union(enum) {
    ok: WorkflowSpec,
    invalid: []u8,
};

/// Parses a `.zon` workflow to its declared fields; `compile` does the validation.
pub fn parse_spec(
    gpa: Allocator,
    arena: Allocator,
    source: []const u8,
    display_path: []const u8,
) error{OutOfMemory}!ParseSpecResult {
    if (std.mem.findScalar(u8, source, 0) != null) {
        return .{ .invalid = try std.fmt.allocPrint(
            gpa,
            "{s}: NUL byte in .zon source",
            .{display_path},
        ) };
    }
    const source_z = try arena.dupeSentinel(u8, source, 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    const spec = std.zon.parse.fromSlice(WorkflowSpec, .{
        .gpa = arena,
        .arena = arena,
        .source = source_z,
        .diagnostics = &diag,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            const msg = try std.fmt.allocPrint(gpa, "{f}", .{diag.fmt(display_path)});
            return .{ .invalid = msg };
        },
    };
    return .{ .ok = spec };
}

/// One fault of a `.zon` source: the first byte of `field` (1-based), or of its stage when the
/// field is absent. `line` 0: the fault has no place.
pub const Diagnostic = struct {
    line: u32 = 0,
    col: u32 = 0,
    field: []const u8 = "",
    message: []const u8,
};

pub const CheckResult = union(enum) {
    /// `code` is the Lua that the workflow runs.
    ok: struct { spec: WorkflowSpec, code: []const u8 },
    invalid: []const Diagnostic,
};

/// Parses and compiles `source` and starts nothing. The result, and the spec in it, live in
/// `arena`.
pub fn check_source(
    arena: Allocator,
    source: []const u8,
    display_path: []const u8,
    callbacks_lua: ?[]const u8,
) error{OutOfMemory}!CheckResult {
    if (std.mem.findScalar(u8, source, 0) != null) {
        return invalid_at(arena, .{ .message = "NUL byte in .zon source" });
    }
    const source_z = try arena.dupeSentinel(u8, source, 0);
    var faults: std.zon.parse.Diagnostics = undefined;
    const spec = std.zon.parse.fromSlice(WorkflowSpec, .{
        .gpa = arena,
        .arena = arena,
        .source = source_z,
        .diagnostics = &faults,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            const out = try arena.alloc(Diagnostic, faults.errors.len);
            for (out, faults.errors) |*item, fault| item.* = .{
                .line = @intCast(fault.loc.line + 1),
                .col = @intCast(fault.loc.column + 1),
                .field = field_on_line(source_z, fault.loc.line_start, fault.loc.column),
                .message = fault.msg,
            };
            return .{ .invalid = out };
        },
    };
    var place: Place = .{};
    const result = try compile_at(arena, source, display_path, callbacks_lua, &place);
    const message = switch (result) {
        .ok => |code| return .{ .ok = .{ .spec = spec, .code = code } },
        .invalid => |text| text,
    };
    const offset = place.offset(source_z);
    const before = source_z[0..offset];
    const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |at| at + 1 else 0;
    return invalid_at(arena, .{
        .line = @intCast(std.mem.countScalar(u8, before, '\n') + 1),
        .col = @intCast(offset - line_start + 1),
        .field = place.field,
        .message = message,
    });
}

fn invalid_at(arena: Allocator, item: Diagnostic) error{OutOfMemory}!CheckResult {
    return .{ .invalid = try arena.dupe(Diagnostic, &.{item}) };
}

/// The name in the last `.name` that starts at or before `column` of the line, or "".
fn field_on_line(source: []const u8, line_start: usize, column: usize) []const u8 {
    const line_end = std.mem.findScalarPos(u8, source, line_start, '\n') orelse source.len;
    const line = source[line_start..line_end];
    var at = @min(column + 1, line.len);
    while (at > 0) {
        at -= 1;
        if (line[at] != '.') continue;
        var end = at + 1;
        while (end < line.len and (std.ascii.isAlphanumeric(line[end]) or line[end] == '_')) {
            end += 1;
        }
        if (end > at + 1) return line[at + 1 .. end];
    }
    return "";
}

/// The field that the validation reads now, so that a fault has a line and a column.
const Place = struct {
    list: List = .root,
    index: u32 = 0,
    field: []const u8 = "",

    /// The tag of a list is its field name in the root of the file.
    const List = enum { root, inputs, stages };

    /// The byte offset of the field; without the field, that of its list item or of the file.
    fn offset(place: Place, source: [:0]const u8) usize {
        var tokens: std.zig.Tokenizer = .init(source);
        var depth: u32 = 0;
        var items: u32 = 0;
        var in_list = false;
        var found: usize = 0;
        var name: std.zig.Token.Loc = .{ .start = 0, .end = 0 };
        while (true) {
            const token = tokens.next();
            switch (token.tag) {
                .eof => return found,
                .identifier => name = token.loc,
                .l_brace => {
                    depth += 1;
                    if (depth == 3 and in_list) {
                        if (items == place.index) found = token.loc.start;
                        items += 1;
                    }
                },
                .r_brace => depth -|= 1,
                .equal => {
                    const text = source[name.start..name.end];
                    const is_field = std.mem.eql(u8, text, place.field);
                    if (depth == 1) {
                        if (place.list == .root and is_field) return name.start;
                        in_list = std.mem.eql(u8, text, @tagName(place.list));
                    } else if (depth == 3 and in_list and items == place.index + 1) {
                        if (is_field) return name.start;
                    }
                },
                else => {},
            }
        }
    }
};

fn validate_spec(
    gpa: Allocator,
    spec: WorkflowSpec,
    place: *Place,
) error{OutOfMemory}!?[]u8 {
    place.* = .{ .field = "stages" };
    if (spec.stages.len == 0) {
        return try gpa.dupe(u8, "workflow must declare at least one stage");
    }
    if (spec.stages.len > STAGES_MAX) {
        return try std.fmt.allocPrint(
            gpa,
            "workflow has {d} stages (limit {d})",
            .{ spec.stages.len, STAGES_MAX },
        );
    }
    place.field = "max_revisions";
    if (spec.max_revisions > REVISIONS_MAX) {
        return try std.fmt.allocPrint(
            gpa,
            "max_revisions ({d}) exceeds limit ({d})",
            .{ spec.max_revisions, REVISIONS_MAX },
        );
    }
    place.field = "name";
    if (spec.name) |n| {
        if (!is_valid_id(n)) {
            return try std.fmt.allocPrint(gpa, "invalid workflow name \"{s}\"", .{n});
        }
    }
    place.field = "callbacks";
    if (spec.callbacks) |cb| {
        if (!is_valid_callbacks_path(cb)) {
            return try std.fmt.allocPrint(
                gpa,
                "invalid callbacks path \"{s}\": must be a relative .lua file with no '..' or '/'",
                .{cb},
            );
        }
    }
    place.field = "target";
    if (spec.target) |t| {
        if (!is_valid_host_target(t)) {
            return try std.fmt.allocPrint(gpa, "invalid workflow target \"{s}\"", .{t});
        }
    }
    place.field = "tags";
    if (spec.tags.len > TAGS_MAX) {
        return try std.fmt.allocPrint(
            gpa,
            "workflow has {d} tags (limit {d})",
            .{ spec.tags.len, TAGS_MAX },
        );
    }
    for (spec.tags) |tag| {
        if (!is_valid_id(tag)) {
            return try std.fmt.allocPrint(gpa, "invalid workflow tag \"{s}\"", .{tag});
        }
    }
    place.field = "inputs";
    if (spec.inputs.len > INPUTS_MAX) {
        return try std.fmt.allocPrint(
            gpa,
            "workflow has {d} inputs (limit {d})",
            .{ spec.inputs.len, INPUTS_MAX },
        );
    }
    for (spec.inputs, 0..) |inp, ii| {
        place.* = .{ .list = .inputs, .index = @intCast(ii), .field = "name" };
        if (!is_valid_lua_ident(inp.name)) {
            return try std.fmt.allocPrint(
                gpa,
                "input #{d}: invalid identifier \"{s}\"",
                .{ ii + 1, inp.name },
            );
        }
        if (std.meta.stringToEnum(ChoiceKey, inp.name) != null) {
            return try std.fmt.allocPrint(
                gpa,
                "input \"{s}\": each workflow accepts model, effort and models; give the input " ++
                    "another name",
                .{inp.name},
            );
        }
        if (inp.example) |example| {
            place.field = "example";
            if ((try classify_lua_snippet(gpa, example)) != .expr) {
                return try std.fmt.allocPrint(
                    gpa,
                    "input \"{s}\": example must be a Lua expression",
                    .{inp.name},
                );
            }
        }
        place.field = "name";
        for (spec.inputs[0..ii]) |prev| {
            if (std.mem.eql(u8, prev.name, inp.name)) {
                return try std.fmt.allocPrint(gpa, "duplicate input name \"{s}\"", .{inp.name});
            }
        }
    }

    for (spec.stages, 0..) |stage, i| {
        place.* = .{ .list = .stages, .index = @intCast(i), .field = "id" };
        if (!is_valid_stage_id(stage.id)) {
            return try std.fmt.allocPrint(
                gpa,
                "stage #{d} has invalid id \"{s}\" (use [A-Za-z0-9_-], not 'done' or 'block')",
                .{ i + 1, stage.id },
            );
        }
        for (spec.stages[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, stage.id)) {
                return try std.fmt.allocPrint(gpa, "duplicate stage id \"{s}\"", .{stage.id});
            }
        }
    }

    place.* = .{ .field = "entry" };
    if (spec.entry) |entry_id| {
        if (!has_stage_id(spec.stages, entry_id)) {
            return try std.fmt.allocPrint(gpa, "entry stage \"{s}\" does not exist", .{entry_id});
        }
    }

    for (spec.stages, 0..) |stage, i| {
        place.* = .{ .list = .stages, .index = @intCast(i) };
        if (try validate_stage(gpa, spec.stages, stage, place)) |err| return err;
    }
    return null;
}

fn validate_stage(
    gpa: Allocator,
    stages: []const StageSpec,
    stage: StageSpec,
    place: *Place,
) error{OutOfMemory}!?[]u8 {
    place.field = "on_ok";
    if (!is_valid_transition(stages, stage.on_ok)) {
        return try std.fmt.allocPrint(
            gpa,
            "stage \"{s}\": on_ok target \"{s}\" does not exist",
            .{ stage.id, stage.on_ok },
        );
    }
    place.field = "on_fail";
    if (!is_valid_transition(stages, stage.on_fail)) {
        return try std.fmt.allocPrint(
            gpa,
            "stage \"{s}\": on_fail target \"{s}\" does not exist",
            .{ stage.id, stage.on_fail },
        );
    }
    place.field = "of";
    if (stage.of) |of_id| {
        if (!has_stage_id(stages, of_id)) {
            return try std.fmt.allocPrint(
                gpa,
                "stage \"{s}\": 'of' references unknown stage \"{s}\"",
                .{ stage.id, of_id },
            );
        }
    }
    place.field = "target";
    if (stage.target) |t| {
        if (!is_valid_host_target(t)) {
            return try std.fmt.allocPrint(
                gpa,
                "stage \"{s}\": invalid target \"{s}\"",
                .{ stage.id, t },
            );
        }
    }
    place.field = "before";
    if (try validate_lua_opt(gpa, stage.id, "before", stage.before)) |e| return e;
    place.field = "validate";
    if (try validate_lua_opt(gpa, stage.id, "validate", stage.validate)) |e| return e;
    place.field = "next";
    if (try validate_lua_opt(gpa, stage.id, "next", stage.next)) |e| return e;

    switch (stage.kind) {
        .agent => {
            place.field = "role";
            if (stage.role == null) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage requires 'role'",
                    .{stage.id},
                );
            }
            place.field = "task";
            const task = stage.task orelse "";
            if (std.mem.trim(u8, task, " \t\r\n").len == 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage requires non-empty 'task'",
                    .{stage.id},
                );
            }
            place.field = "kind";
            if (stage.workflow != null or stage.args != null or stage.script != null) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage cannot set workflow/script fields",
                    .{stage.id},
                );
            }
            if (stage.question != null or stage.options.len > 0 or stage.approve != null) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage cannot set gate fields",
                    .{stage.id},
                );
            }
            if (stage.branches.len > 0 or stage.foreach != null or stage.while_expr != null or
                stage.until_expr != null or stage.max_iterations != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage cannot set parallel/loop fields",
                    .{stage.id},
                );
            }
        },
        .workflow => {
            place.field = "workflow";
            const wf = stage.workflow orelse "";
            if (!is_valid_id(wf)) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": workflow stage requires valid 'workflow' name",
                    .{stage.id},
                );
            }
            place.field = "args";
            if (try validate_lua_opt(gpa, stage.id, "args", stage.args)) |e| return e;
            place.field = "kind";
            if (stage.role != null or stage.task != null or stage.model != null or
                stage.effort != null or stage.worktree != null or stage.script != null or
                stage.question != null or stage.options.len > 0 or stage.branches.len > 0 or
                stage.foreach != null or stage.while_expr != null or stage.until_expr != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": workflow stage cannot set agent/gate/parallel/loop/script",
                    .{stage.id},
                );
            }
        },
        .check => {
            place.field = "kind";
            if (stage.role != null or stage.task != null or stage.model != null or
                stage.effort != null or stage.worktree != null or stage.workflow != null or
                stage.args != null or stage.script != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": check stage cannot set agent/workflow/script fields",
                    .{stage.id},
                );
            }
            if (stage.question != null or stage.options.len > 0 or stage.approve != null or
                stage.branches.len > 0 or stage.foreach != null or stage.while_expr != null or
                stage.until_expr != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": check stage cannot set gate/parallel/loop fields",
                    .{stage.id},
                );
            }
        },
        .gate => {
            place.field = "question";
            const q = stage.question orelse "";
            if (std.mem.trim(u8, q, " \t\r\n").len == 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": gate stage requires non-empty 'question'",
                    .{stage.id},
                );
            }
            place.field = "options";
            if (stage.options.len > DECIDE_OPTIONS_MAX) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": gate options ({d}) exceed limit ({d})",
                    .{ stage.id, stage.options.len, DECIDE_OPTIONS_MAX },
                );
            }
            place.field = "kind";
            if (stage.role != null or stage.task != null or stage.of != null or
                stage.model != null or stage.effort != null or stage.worktree != null or
                stage.workflow != null or stage.args != null or stage.script != null or
                stage.branches.len > 0 or stage.foreach != null or stage.while_expr != null or
                stage.until_expr != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": gate stage cannot set agent/check/workflow/parallel/loop",
                    .{stage.id},
                );
            }
        },
        .parallel => {
            place.field = "branches";
            if (stage.branches.len == 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": parallel stage requires at least one branch",
                    .{stage.id},
                );
            }
            if (stage.branches.len > BRANCHES_MAX) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": parallel stage has {d} branches (limit {d})",
                    .{ stage.id, stage.branches.len, BRANCHES_MAX },
                );
            }
            place.field = "kind";
            if (stage.role != null or stage.task != null or stage.of != null or
                stage.model != null or stage.effort != null or stage.worktree != null or
                stage.workflow != null or stage.args != null or stage.script != null or
                stage.question != null or stage.options.len > 0 or stage.approve != null or
                stage.foreach != null or stage.while_expr != null or stage.until_expr != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": parallel stage only accepts branches, policy, callbacks, " ++
                        "target, on_ok, and on_fail",
                    .{stage.id},
                );
            }
            place.field = "branches";
            for (stage.branches, 0..) |br, bi| {
                if (!is_valid_stage_id(br.id)) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "stage \"{s}\": branch #{d} has invalid id \"{s}\"",
                        .{ stage.id, bi + 1, br.id },
                    );
                }
                const has_agent = br.role != null or br.task != null;
                const has_wf = br.workflow != null;
                if (has_agent and has_wf) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "stage \"{s}\": branch \"{s}\" cannot mix agent (role/task) and workflow",
                        .{ stage.id, br.id },
                    );
                }
                if (has_wf) {
                    if (!is_valid_id(br.workflow.?)) {
                        return try std.fmt.allocPrint(
                            gpa,
                            "stage \"{s}\": branch \"{s}\" has invalid workflow name",
                            .{ stage.id, br.id },
                        );
                    }
                    if (try validate_lua_opt(gpa, br.id, "args", br.args)) |e| return e;
                } else {
                    if (br.role == null) {
                        return try std.fmt.allocPrint(
                            gpa,
                            "stage \"{s}\": branch \"{s}\" requires 'role' or 'workflow'",
                            .{ stage.id, br.id },
                        );
                    }
                    const btask = br.task orelse "";
                    if (std.mem.trim(u8, btask, " \t\r\n").len == 0) {
                        return try std.fmt.allocPrint(
                            gpa,
                            "stage \"{s}\": branch \"{s}\" requires non-empty 'task'",
                            .{ stage.id, br.id },
                        );
                    }
                }
                if (br.target) |bt| {
                    if (!is_valid_host_target(bt)) {
                        return try std.fmt.allocPrint(
                            gpa,
                            "stage \"{s}\": branch \"{s}\" has invalid target \"{s}\"",
                            .{ stage.id, br.id, bt },
                        );
                    }
                }
                for (stage.branches[0..bi]) |prev| {
                    if (std.mem.eql(u8, prev.id, br.id)) {
                        return try std.fmt.allocPrint(
                            gpa,
                            "stage \"{s}\": duplicate branch id \"{s}\"",
                            .{ stage.id, br.id },
                        );
                    }
                }
            }
        },
        .script => {
            place.field = "script";
            const code = stage.script orelse "";
            if (std.mem.trim(u8, code, " \t\r\n").len == 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": script stage requires non-empty 'script'",
                    .{stage.id},
                );
            }
            place.field = "script";
            if (try validate_lua_opt(gpa, stage.id, "script", stage.script)) |e| return e;
            place.field = "kind";
            if (stage.role != null or stage.task != null or stage.workflow != null or
                stage.question != null or stage.branches.len > 0 or stage.foreach != null or
                stage.while_expr != null or stage.until_expr != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": script stage cannot set agent/workflow/gate/parallel/loop",
                    .{stage.id},
                );
            }
        },
        .loop => {
            place.field = "kind";
            const has_foreach = stage.foreach != null;
            const has_cond = stage.while_expr != null or stage.until_expr != null;
            if (!has_foreach and !has_cond) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": loop stage requires 'foreach', 'while_expr', or 'until_expr'",
                    .{stage.id},
                );
            }
            if (has_foreach and has_cond) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": loop stage cannot combine 'foreach' with while_expr/until_expr",
                    .{stage.id},
                );
            }
            place.field = "max_iterations";
            if (stage.max_iterations) |lim| {
                if (lim == 0 or lim > ITERATIONS_MAX) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "stage \"{s}\": max_iterations ({d}) must be in 1..{d}",
                        .{ stage.id, lim, ITERATIONS_MAX },
                    );
                }
            }
            place.field = "foreach";
            if (try validate_lua_opt(gpa, stage.id, "foreach", stage.foreach)) |e| return e;
            place.field = "while_expr";
            if (try validate_lua_opt(gpa, stage.id, "while_expr", stage.while_expr)) |e| return e;
            place.field = "until_expr";
            if (try validate_lua_opt(gpa, stage.id, "until_expr", stage.until_expr)) |e| return e;
            place.field = "kind";
            const has_wf = stage.workflow != null;
            const has_agent = stage.role != null or stage.task != null;
            const has_script = stage.script != null;
            const body_count: u8 = @as(u8, @intFromBool(has_wf)) +
                @as(u8, @intFromBool(has_agent)) + @as(u8, @intFromBool(has_script));
            if (body_count != 1) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": loop stage requires exactly one body: workflow, role+task, " ++
                        "or script",
                    .{stage.id},
                );
            }
            if (has_wf) {
                place.field = "workflow";
                if (!is_valid_id(stage.workflow.?)) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "stage \"{s}\": loop stage has invalid 'workflow' name",
                        .{stage.id},
                    );
                }
                place.field = "args";
                if (try validate_lua_opt(gpa, stage.id, "args", stage.args)) |e| return e;
            } else if (has_agent) {
                place.field = "task";
                const trim_task = std.mem.trim(u8, stage.task orelse "", " \t\r\n");
                if (stage.role == null or trim_task.len == 0) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "stage \"{s}\": loop agent body requires both 'role' and non-empty 'task'",
                        .{stage.id},
                    );
                }
            } else {
                place.field = "script";
                if (try validate_lua_opt(gpa, stage.id, "script", stage.script)) |e| return e;
            }
            place.field = "kind";
            if (stage.question != null or stage.options.len > 0 or stage.branches.len > 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": loop stage cannot set gate/parallel fields",
                    .{stage.id},
                );
            }
        },
    }
    return null;
}

fn classify_lua_snippet(gpa: Allocator, src: []const u8) error{OutOfMemory}!?LuaSnippetKind {
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    if (trimmed.len == 0) return null;

    // 1. Try as a single Lua expression wrapped in `return (<src>)`.
    const expr_wrap = try std.fmt.allocPrint(gpa, "return ({s})", .{trimmed});
    defer gpa.free(expr_wrap);
    {
        var p: LuaParser = undefined;
        p.init(gpa);
        defer p.deinit();
        if (try p.parse(expr_wrap, .{ .chunk = "=expr" })) return .expr;
    }

    // 2. Try as a multi-statement Lua chunk.
    {
        var p: LuaParser = undefined;
        p.init(gpa);
        defer p.deinit();
        if (try p.parse(trimmed, .{ .chunk = "=block" })) return .block;
    }
    return null;
}

fn check_lua_block(gpa: Allocator, src: []const u8) error{OutOfMemory}!?[]u8 {
    var p: LuaParser = undefined;
    p.init(gpa);
    defer p.deinit();
    const msg = try p.refusal(src, .{ .chunk = "=callbacks" }) orelse return null;
    return try gpa.dupe(u8, msg);
}

fn validate_lua_opt(
    gpa: Allocator,
    stage_id: []const u8,
    field_name: []const u8,
    opt_src: ?[]const u8,
) error{OutOfMemory}!?[]u8 {
    const src = opt_src orelse return null;
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    if (trimmed.len == 0) {
        return try std.fmt.allocPrint(
            gpa,
            "stage \"{s}\": '{s}' callback cannot be empty",
            .{ stage_id, field_name },
        );
    }
    if ((try classify_lua_snippet(gpa, trimmed)) == null) {
        return try std.fmt.allocPrint(
            gpa,
            "stage \"{s}\": '{s}' is not valid Lua 5.4 syntax",
            .{ stage_id, field_name },
        );
    }
    return null;
}

fn compile_spec(
    gpa: Allocator,
    spec: WorkflowSpec,
    callbacks_lua: ?[]const u8,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (spec.@"inline") {
        try out.appendSlice(gpa, "-- workflow: inline\n");
    }
    try out.appendSlice(
        gpa,
        "local function _str(v)\n" ++
            "  if v == nil then return \"\" end\n" ++
            "  local t = type(v)\n" ++
            "  if t == \"string\" then return v end\n" ++
            "  if t == \"number\" or t == \"boolean\" then return \"\" .. v end\n" ++
            "  return json.encode(v)\n" ++
            "end\n" ++
            "local function _tpl(tmpl, task, prev, fb, outs, item, idx)\n" ++
            "  local parts, i, n = {}, 1, #tmpl\n" ++
            "  while i <= n do\n" ++
            "    local open = string.find(tmpl, \"{\", i, true)\n" ++
            "    if not open then\n" ++
            "      parts[#parts + 1] = string.sub(tmpl, i)\n" ++
            "      break\n" ++
            "    end\n" ++
            "    if open > i then parts[#parts + 1] = string.sub(tmpl, i, open - 1) end\n" ++
            "    local close = string.find(tmpl, \"}\", open + 1, true)\n" ++
            "    if not close then\n" ++
            "      parts[#parts + 1] = string.sub(tmpl, open)\n" ++
            "      break\n" ++
            "    end\n" ++
            "    local key = string.sub(tmpl, open + 1, close - 1)\n" ++
            "    local val = nil\n" ++
            "    if key == \"task\" then val = task or \"\"\n" ++
            "    elseif key == \"prev\" then val = prev or \"\"\n" ++
            "    elseif key == \"feedback\" then val = fb or \"\"\n" ++
            "    elseif key == \"item\" then val = _str(item)\n" ++
            "    elseif key == \"index\" then val = idx and (\"\" .. idx) or \"\"\n" ++
            "    elseif string.sub(key, 1, 6) == \"stage.\" then\n" ++
            "      local sk = string.sub(key, 7)\n" ++
            "      if outs and outs[sk] ~= nil then val = _str(outs[sk]) end\n" ++
            "    elseif string.sub(key, 1, 6) == \"input.\" then\n" ++
            "      local ik = string.sub(key, 7)\n" ++
            "      if args and args[ik] ~= nil then val = _str(args[ik]) end\n" ++
            "    end\n" ++
            "    if val ~= nil then\n" ++
            "      parts[#parts + 1] = val\n" ++
            "      i = close + 1\n" ++
            "    else\n" ++
            "      parts[#parts + 1] = \"{\"\n" ++
            "      i = open + 1\n" ++
            "    end\n" ++
            "  end\n" ++
            "  return table.concat(parts)\n" ++
            "end\n" ++
            "local function _run_text(r)\n" ++
            "  if r.result and r.result ~= \"\" then return r.result end\n" ++
            "  if r.answer and r.answer ~= \"\" then return r.answer end\n" ++
            "  if r.diagnostic and r.diagnostic ~= \"\" then return r.diagnostic end\n" ++
            "  return r.error or \"\"\n" ++
            "end\n" ++
            "local function _run_ok(r, mode)\n" ++
            "  if not r or r.state ~= \"done\" then return false end\n" ++
            "  if r.status == \"blocked\" or r.status == \"issues\" then return false end\n" ++
            "  if r.verdict == \"changes\" or r.verdict == \"fail\" or " ++
            "r.verdict == \"reject\" then return false end\n" ++
            "  if mode == \"review\" then\n" ++
            "    return r.verdict == \"approve\" or (r.verdict == \"\" and r.status == \"pass\")\n" ++
            "  elseif mode == \"eval\" then\n" ++
            "    return r.verdict == \"pass\" or (r.verdict == \"\" and r.status == \"pass\")\n" ++
            "  elseif mode == \"workflow\" then\n" ++
            "    local txt = r.result or \"\"\n" ++
            "    if string.sub(txt, 1, 1) == \"{\" then\n" ++
            "      local ok_dec, dec = pcall(json.decode, txt)\n" ++
            "      if ok_dec and type(dec) == \"table\" then\n" ++
            "        if dec.ok == false or dec.status == \"blocked\" then return false end\n" ++
            "      end\n" ++
            "    end\n" ++
            "  end\n" ++
            "  return true\n" ++
            "end\n",
    );

    if (callbacks_lua) |cb_src| {
        try out.appendSlice(gpa, "local cb = (function()\n");
        try out.appendSlice(gpa, cb_src);
        try out.appendSlice(gpa, "\nend)() or {}\n");
    } else {
        try out.appendSlice(gpa, "local cb = {}\n");
    }

    // Apply declared input defaults and enforce required inputs (bracket-indexed for Lua safety).
    try out.appendSlice(gpa, "args = args or {}\n" ++ CALLER_CHOICE_LUA);
    for (spec.inputs) |inp| {
        if (inp.default) |def_val| {
            try out.appendSlice(gpa, "if args[");
            try append_lua_string(gpa, &out, inp.name);
            try out.appendSlice(gpa, "] == nil then args[");
            try append_lua_string(gpa, &out, inp.name);
            try out.appendSlice(gpa, "] = ");
            try append_lua_string(gpa, &out, def_val);
            try out.appendSlice(gpa, " end\n");
        }
        if (inp.required) {
            try out.appendSlice(gpa, "if args[");
            try append_lua_string(gpa, &out, inp.name);
            try out.appendSlice(gpa, "] == nil or args[");
            try append_lua_string(gpa, &out, inp.name);
            try out.appendSlice(
                gpa,
                "] == \"\" then return json.encode({ ok = false, status = \"blocked\", " ++
                    "feedback = ",
            );
            const msg = try std.fmt.allocPrint(gpa, "missing required input: {s}", .{inp.name});
            defer gpa.free(msg);
            try append_lua_string(gpa, &out, msg);
            try out.appendSlice(gpa, " }) end\n");
        }
    }

    const entry_id = spec.entry orelse spec.stages[0].id;
    try out.appendSlice(gpa, "local _task = (args and args.task) or \"\"\n");
    for (spec.inputs) |inp| {
        if (std.mem.eql(u8, inp.name, "accept")) try out.appendSlice(gpa, ACCEPT_LUA);
    }
    try out.appendSlice(
        gpa,
        "local _q = args and args.query or nil\n" ++
            "local _qs = (not _q) and ((args and args.query_skip) or \"zon workflow\") or nil\n" ++
            "local _wf_label = (args and (args.name or args.title or args.label)) or \"\"\n" ++
            "if _wf_label == \"\" and _task ~= \"\" then\n" ++
            "  local _l, _first = \"\", \"\"\n" ++
            "  for _line in _task:gmatch(\"[^\\r\\n]+\") do\n" ++
            "    local _t = _line:gsub(\"^[#%-%*>%s`]+\", \"\")" ++
            ":gsub(\"%s+\", \" \"):gsub(\"%s+$\", \"\")\n" ++
            "    if _t ~= \"\" then\n" ++
            "      if _first == \"\" then _first = _t end\n" ++
            "      local _lo = _t:lower()\n" ++
            "      local _sk = (_lo:find(\"^load \") or _lo:find(\"^use \")) " ++
            "and _lo:find(\"skill\", 1, true)\n" ++
            "      if not _sk then\n" ++
            "        _l = _t\n" ++
            "        break\n" ++
            "      end\n" ++
            "    end\n" ++
            "  end\n" ++
            "  if _l == \"\" then _l = _first end\n" ++
            "  if #_l > 36 then\n" ++
            "    local _cut = 36\n" ++
            "    while _cut > 1 and _l:byte(_cut + 1) >= 128 and _l:byte(_cut + 1) < 192 do\n" ++
            "      _cut = _cut - 1\n" ++
            "    end\n" ++
            "    _l = _l:sub(1, _cut):gsub(\"%s+%S*$\", \"\")\n" ++
            "  end\n" ++
            "  _wf_label = _l\n" ++
            "end\n" ++
            "local function _stage_name(id)\n" ++
            "  if _wf_label ~= \"\" then return id .. \" · \" .. _wf_label end\n" ++
            "  return id\n" ++
            "end\n" ++
            "local _prev = \"\"\n" ++
            "local _feedback = \"\"\n" ++
            "local _last_run = \"\"\n" ++
            "local _runs = {}\n" ++
            "local _outputs = {}\n" ++
            "local _visits = {}\n" ++
            "local _revisions = 0\n" ++
            "local _steps = 0\n" ++
            "local _status = \"done\"\n" ++
            "local ctx = { task = _task, prev = _prev, feedback = _feedback, " ++
            "last_run = _last_run, runs = _runs, outputs = _outputs, stage = \"\", " ++
            "revisions = 0, item = nil, index = 0, iteration = 0 }\n" ++
            "local function _sync_ctx()\n" ++
            "  ctx.task = _task\n" ++
            "  ctx.prev = _prev\n" ++
            "  ctx.feedback = _feedback\n" ++
            "  ctx.last_run = _last_run\n" ++
            "  ctx.revisions = _revisions\n" ++
            "end\n",
    );
    try out.appendSlice(gpa, "local _cur = ");
    try append_lua_string(gpa, &out, entry_id);
    try out.append(gpa, '\n');

    const max_rev_line = try std.fmt.allocPrint(
        gpa,
        "local _max_revisions = {d}\n" ++
            "while _cur ~= \"done\" and _cur ~= \"block\" do\n" ++
            "  _steps = _steps + 1\n" ++
            "  if _steps > {d} then\n" ++
            "    _status = \"blocked\"\n" ++
            "    _feedback = \"workflow exceeded step limit\"\n" ++
            "    break\n" ++
            "  end\n" ++
            "  local _v = (_visits[_cur] or 0) + 1\n" ++
            "  _visits[_cur] = _v\n" ++
            "  if _v - 1 > _max_revisions then\n" ++
            "    _status = \"blocked\"\n" ++
            "    _prev = \"revision limit exceeded at stage \" .. _cur\n" ++
            "    break\n" ++
            "  end\n" ++
            "  if _v - 1 > _revisions then _revisions = _v - 1 end\n" ++
            "  ctx.stage = _cur\n" ++
            "  _sync_ctx()\n",
        .{ spec.max_revisions, STEPS_MAX },
    );
    defer gpa.free(max_rev_line);
    try out.appendSlice(gpa, max_rev_line);

    for (spec.stages, 0..) |stage, i| {
        try out.appendSlice(gpa, if (i == 0) "  if _cur == " else "  elseif _cur == ");
        try append_lua_string(gpa, &out, stage.id);
        try out.appendSlice(gpa, " then\n");
        try emit_stage_body(gpa, &out, spec.target, spec.agent_defaults, stage);
    }

    try out.appendSlice(
        gpa,
        "  else\n" ++
            "    _status = \"blocked\"\n" ++
            "    _feedback = \"unknown stage \" .. _cur\n" ++
            "    break\n" ++
            "  end\n" ++
            "end\n" ++
            "if _cur == \"block\" then _status = \"blocked\" end\n" ++
            "if _status == \"done\" then _feedback = \"\" end\n" ++
            "return json.encode({\n" ++
            "  ok = (_status == \"done\"),\n" ++
            "  status = _status,\n" ++
            "  stage = _cur,\n" ++
            "  revisions = _revisions,\n" ++
            "  output = _prev,\n" ++
            "  feedback = _feedback,\n" ++
            "  runs = _runs,\n" ++
            "  outputs = _outputs,\n" ++
            "})\n",
    );

    return out.toOwnedSlice(gpa);
}

fn emit_callback_call(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    src: []const u8,
    params: []const u8,
    args_call: []const u8,
) error{OutOfMemory}!void {
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    const kind = (try classify_lua_snippet(gpa, trimmed)) orelse .block;
    try out.appendSlice(gpa, "((function(");
    try out.appendSlice(gpa, params);
    try out.appendSlice(gpa, ") ");
    if (kind == .expr) {
        try out.appendSlice(gpa, "return (");
        try out.appendSlice(gpa, trimmed);
        try out.appendSlice(gpa, ")");
    } else {
        try out.appendSlice(gpa, trimmed);
    }
    try out.appendSlice(gpa, " end)(");
    try out.appendSlice(gpa, args_call);
    try out.appendSlice(gpa, "))");
}

fn emit_before_hook(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    const before_src = stage.before orelse return;
    try out.appendSlice(gpa, "    local _before_task = ctx.task\n");
    try out.appendSlice(gpa, "    local _before_res = ");
    try emit_callback_call(gpa, out, before_src, "ctx, args, cb", "ctx, args, cb");
    try out.appendSlice(
        gpa,
        "\n    if type(_before_res) == \"string\" then\n" ++
            "      _task = _before_res\n" ++
            "      ctx.task = _before_res\n" ++
            "    elseif ctx.task ~= _before_task and type(ctx.task) == \"string\" then\n" ++
            "      _task = ctx.task\n" ++
            "    end\n",
    );
}

fn emit_transition(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
    result_var: []const u8,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "    _sync_ctx()\n");
    if (stage.validate) |val_src| {
        try out.appendSlice(gpa, "    local _val = ");
        const call_args = try std.fmt.allocPrint(gpa, "ctx, {s}, _stage_ok, cb", .{result_var});
        defer gpa.free(call_args);
        try emit_callback_call(gpa, out, val_src, "ctx, result, ok, cb", call_args);
        try out.appendSlice(gpa, "\n    _stage_ok = (_val == true)\n");
    }
    try out.appendSlice(
        gpa,
        "    if _stage_ok then\n" ++
            "      _feedback = \"\"\n" ++
            "    elseif _feedback == \"\" and _prev ~= \"\" then\n" ++
            "      _feedback = _prev\n" ++
            "    end\n",
    );
    if (stage.next) |next_src| {
        try out.appendSlice(gpa, "    local _routed = ");
        const call_args = try std.fmt.allocPrint(gpa, "ctx, {s}, _stage_ok, cb", .{result_var});
        defer gpa.free(call_args);
        try emit_callback_call(gpa, out, next_src, "ctx, result, ok, cb", call_args);
        try out.appendSlice(gpa, "\n    if type(_routed) == \"string\" and _routed ~= \"\" then\n");
        try out.appendSlice(gpa, "      _cur = _routed\n");
        try out.appendSlice(gpa, "    elseif _stage_ok then\n      _cur = ");
        try append_lua_string(gpa, out, stage.on_ok);
        try out.appendSlice(gpa, "\n    else\n      _cur = ");
        try append_lua_string(gpa, out, stage.on_fail);
        try out.appendSlice(gpa, "\n    end\n");
    } else {
        try out.appendSlice(gpa, "    if _stage_ok then\n      _cur = ");
        try append_lua_string(gpa, out, stage.on_ok);
        try out.appendSlice(gpa, "\n    else\n      _cur = ");
        try append_lua_string(gpa, out, stage.on_fail);
        try out.appendSlice(gpa, "\n    end\n");
    }
}

fn run_ok_mode_for_role(role: run_module.TaskKind) []const u8 {
    return switch (role) {
        .review => "review",
        .eval => "eval",
        else => "default",
    };
}

fn emit_str_list_field(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    key: []const u8,
    defaults: []const []const u8,
    extras: []const []const u8,
    replace_defaults: bool,
) error{OutOfMemory}!void {
    const use_defaults = !replace_defaults and defaults.len > 0;
    if (!use_defaults and extras.len == 0) return;
    try out.appendSlice(gpa, ", ");
    try out.appendSlice(gpa, key);
    try out.appendSlice(gpa, " = { ");
    var first = true;
    if (use_defaults) {
        for (defaults) |item| {
            if (!first) try out.appendSlice(gpa, ", ");
            first = false;
            try append_lua_string(gpa, out, item);
        }
    }
    for (extras) |item| {
        if (!first) try out.appendSlice(gpa, ", ");
        first = false;
        try append_lua_string(gpa, out, item);
    }
    try out.appendSlice(gpa, " }");
}

fn emit_agent_opts(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    defaults: AgentDefaults,
    stage_id: []const u8,
    model_opt: ?[]const u8,
    effort_opt: ?provider_types.Effort,
    worktree_opt: ?bool,
    target_opt: ?[]const u8,
    spec_opt: ?[]const u8,
    inst_opt: ?[]const u8,
    prompt_mode: specializations.PromptMode,
    commands: []const []const u8,
    skills: []const []const u8,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, ", model = _model(");
    try append_lua_string(gpa, out, stage_id);
    if (model_opt orelse defaults.model) |model| {
        try out.appendSlice(gpa, ") or ");
        try append_lua_string(gpa, out, model);
    } else try out.append(gpa, ')');
    try out.appendSlice(gpa, ", effort = args.effort");
    if (effort_opt orelse defaults.effort) |effort| {
        try out.appendSlice(gpa, " or ");
        try append_lua_string(gpa, out, @tagName(effort));
    }
    if (worktree_opt orelse defaults.worktree) |wt| {
        try out.appendSlice(gpa, if (wt) ", worktree = true" else ", worktree = false");
    }
    if (target_opt) |t| {
        try out.appendSlice(gpa, ", target = ");
        try append_lua_string(gpa, out, t);
    }
    if (spec_opt orelse defaults.specialization) |sp| {
        try out.appendSlice(gpa, ", specialization = ");
        try append_lua_string(gpa, out, sp);
    }
    const replace_defaults = prompt_mode == .replace and inst_opt != null;
    if (prompt_mode != .append) {
        try out.appendSlice(gpa, ", prompt_mode = ");
        try append_lua_string(gpa, out, @tagName(prompt_mode));
    }
    const eff_inst: ?[]const u8 = if (replace_defaults)
        inst_opt
    else if (defaults.instructions != null and inst_opt != null)
        null
    else
        inst_opt orelse defaults.instructions;
    if (eff_inst) |inst| {
        try out.appendSlice(gpa, ", instructions = _tpl(");
        try append_lua_string(gpa, out, inst);
        try out.appendSlice(gpa, ", _task, _prev, _feedback, _outputs, ctx.item, ctx.index)");
    } else if (defaults.instructions != null and inst_opt != null) {
        try out.appendSlice(gpa, ", instructions = _tpl(");
        try append_lua_string(gpa, out, defaults.instructions.?);
        try out.appendSlice(
            gpa,
            ", _task, _prev, _feedback, _outputs, ctx.item, ctx.index) .. \"\\n\\n\" .. _tpl(",
        );
        try append_lua_string(gpa, out, inst_opt.?);
        try out.appendSlice(gpa, ", _task, _prev, _feedback, _outputs, ctx.item, ctx.index)");
    }
    try emit_str_list_field(gpa, out, "commands", defaults.commands, commands, replace_defaults);
    try emit_str_list_field(gpa, out, "skills", defaults.skills, skills, replace_defaults);
}

/// The args of a nested `workflow.start` from the Lua table `var_name`, with the caller's choice.
fn emit_nested_args(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage_id: []const u8,
    var_name: []const u8,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, ", args = _nested(");
    try append_lua_string(gpa, out, stage_id);
    try out.appendSlice(gpa, ", ");
    try out.appendSlice(gpa, var_name);
    try out.append(gpa, ')');
}

fn emit_stage_body(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    default_target: ?[]const u8,
    defaults: AgentDefaults,
    stage: StageSpec,
) error{OutOfMemory}!void {
    try emit_before_hook(gpa, out, stage);
    const eff_target = stage.target orelse default_target;
    switch (stage.kind) {
        .agent => try emit_agent_stage(gpa, out, eff_target, defaults, stage),
        .workflow => try emit_workflow_stage(gpa, out, eff_target, stage),
        .check => try emit_check_stage(gpa, out, stage),
        .gate => try emit_gate_stage(gpa, out, stage),
        .parallel => try emit_parallel_stage(gpa, out, eff_target, defaults, stage),
        .script => try emit_script_stage(gpa, out, stage),
        .loop => try emit_loop_stage(gpa, out, eff_target, defaults, stage),
    }
}

/// Whether a second visit of a stage with `role` continues the run of the first. A review and an
/// evaluation start again: they judge the new work without their old answer.
fn reworks_in_place(role: run_module.TaskKind) bool {
    return switch (role) {
        .code, .fix, .design, .docs => true,
        .review, .investigate, .integrate, .eval, .summarize => false,
    };
}

fn is_local_target(target: ?[]const u8) bool {
    const name = target orelse return true;
    return name.len == 0 or std.mem.eql(u8, name, "local");
}

fn emit_agent_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    eff_target: ?[]const u8,
    defaults: AgentDefaults,
    stage: StageSpec,
) error{OutOfMemory}!void {
    const role = stage.role.?;
    const role_name = @tagName(role);
    try out.appendSlice(gpa, "    local _call = { task = _tpl(");
    try append_lua_string(gpa, out, stage.task.?);
    try out.appendSlice(
        gpa,
        ", _task, _prev, _feedback, _outputs, ctx.item, ctx.index), name = _stage_name(",
    );
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "), query = _q, query_skip = _qs");
    try emit_agent_opts(
        gpa,
        out,
        defaults,
        stage.id,
        stage.model,
        stage.effort,
        stage.worktree,
        eff_target,
        stage.specialization,
        stage.instructions,
        stage.prompt_mode,
        stage.commands,
        stage.skills,
    );
    try out.appendSlice(gpa, " }\n");
    if (reworks_in_place(role) and is_local_target(eff_target)) {
        // A stage that runs again corrects its earlier work, in the same run when it can.
        try out.appendSlice(gpa, "    local _prior = _runs[");
        try append_lua_string(gpa, out, stage.id);
        try out.appendSlice(
            gpa,
            "]\n    if _prior and _prior ~= \"\" then\n" ++
                "      _call.rework = _prior\n" ++
                "      if not _call.task:find(_feedback, 1, true) then\n" ++
                "        _call.task = _call.task .. \"\\n\\nFeedback:\\n\" .. _feedback\n" ++
                "      end\n    end\n",
        );
    }

    if (stage.of) |of_id| {
        try out.appendSlice(gpa, "    local _of_run = _runs[");
        try append_lua_string(gpa, out, of_id);
        try out.appendSlice(gpa, "]\n");
        try out.appendSlice(
            gpa,
            "    if _of_run and _of_run ~= \"\" then _call.of = _of_run end\n",
        );
    }

    try out.appendSlice(gpa, "    local _s = subagent.");
    try out.appendSlice(gpa, role_name);
    try out.appendSlice(gpa, "(_call)\n");
    try out.appendSlice(gpa, "    _runs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _s.run\n");
    try out.appendSlice(gpa, "    _last_run = _s.run\n");
    if (stage.timeout_ms) |tms| {
        const wline = try std.fmt.allocPrint(
            gpa,
            "    local _w = wait{{ runs = {{ _s.run }}, timeout_ms = {d} }}\n" ++
                "    if _w and _w.timed_out and cancel then " ++
                "cancel{{ run = _s.run, reason = \"stage timed out\" }} end\n",
            .{tms},
        );
        defer gpa.free(wline);
        try out.appendSlice(gpa, wline);
    } else {
        try out.appendSlice(gpa, "    local _w = wait{ runs = { _s.run } }\n");
    }
    try out.appendSlice(
        gpa,
        "    local _r = (_w and _w.runs and _w.runs[1]) or {}\n" ++
            "    local _txt = _run_text(_r)\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");
    try out.appendSlice(gpa, "    local _stage_ok = (not (_w and _w.timed_out)) and _run_ok(_r, ");
    try append_lua_string(gpa, out, run_ok_mode_for_role(role));
    try out.appendSlice(gpa, ")\n");
    try out.appendSlice(
        gpa,
        "    if not _stage_ok then _feedback = " ++
            "(_w and _w.timed_out and \"stage timed out\") or _txt end\n",
    );
    try emit_transition(gpa, out, stage, "_r");
}

fn emit_workflow_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    eff_target: ?[]const u8,
    stage: StageSpec,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "    local _wargs = ");
    if (stage.args) |args_src| {
        try emit_callback_call(gpa, out, args_src, "ctx, args, cb", "ctx, args, cb");
    } else {
        try out.appendSlice(gpa, "{ task = _task, item = ctx.item, _inherited = true }");
    }
    try out.appendSlice(gpa, "\n    local _wf_call = { name = ");
    try append_lua_string(gpa, out, stage.workflow.?);
    try emit_nested_args(gpa, out, stage.id, "_wargs");
    if (eff_target) |t| {
        try out.appendSlice(gpa, ", target = ");
        try append_lua_string(gpa, out, t);
    }
    try out.appendSlice(gpa, " }\n");
    try out.appendSlice(gpa, "    local _s = workflow.start(_wf_call)\n");
    try out.appendSlice(gpa, "    _runs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _s.run\n");
    try out.appendSlice(gpa, "    _last_run = _s.run\n");
    if (stage.timeout_ms) |tms| {
        const wline = try std.fmt.allocPrint(
            gpa,
            "    local _w = wait{{ runs = {{ _s.run }}, timeout_ms = {d} }}\n" ++
                "    if _w and _w.timed_out and cancel then " ++
                "cancel{{ run = _s.run, reason = \"workflow stage timed out\" }} end\n",
            .{tms},
        );
        defer gpa.free(wline);
        try out.appendSlice(gpa, wline);
    } else {
        try out.appendSlice(gpa, "    local _w = wait{ runs = { _s.run } }\n");
    }
    try out.appendSlice(
        gpa,
        "    local _r = (_w and _w.runs and _w.runs[1]) or {}\n" ++
            "    local _txt = _run_text(_r)\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");
    try out.appendSlice(
        gpa,
        "    local _stage_ok = (not (_w and _w.timed_out)) and _run_ok(_r, \"workflow\")\n",
    );
    try out.appendSlice(
        gpa,
        "    if not _stage_ok then _feedback = " ++
            "(_w and _w.timed_out and \"workflow stage timed out\") or _txt end\n",
    );
    try emit_transition(gpa, out, stage, "_r");
}

fn emit_check_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    if (stage.of) |of_id| {
        try out.appendSlice(gpa, "    local _chk_run = _runs[");
        try append_lua_string(gpa, out, of_id);
        try out.appendSlice(gpa, "] or _last_run\n");
    } else {
        try out.appendSlice(gpa, "    local _chk_run = _last_run\n");
    }
    try out.appendSlice(
        gpa,
        "    local _c = check{ run = _chk_run }\n" ++
            "    local _txt = (_c and (_c.summary or _c.error or _c.text)) or \"\"\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");
    try out.appendSlice(
        gpa,
        "    local _stage_ok = (_c and (_c.ok == true or _c.status == \"skipped\")) or false\n",
    );
    try out.appendSlice(gpa, "    if not _stage_ok then _feedback = _txt end\n");
    try emit_transition(gpa, out, stage, "_c");
}

fn emit_gate_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "    local _d = decide{ question = _tpl(");
    try append_lua_string(gpa, out, stage.question.?);
    try out.appendSlice(gpa, ", _task, _prev, _feedback, _outputs, ctx.item, ctx.index)");
    if (stage.options.len > 0) {
        try out.appendSlice(gpa, ", options = { ");
        for (stage.options, 0..) |opt, i| {
            if (i > 0) try out.appendSlice(gpa, ", ");
            try append_lua_string(gpa, out, opt);
        }
        try out.appendSlice(gpa, " }");
    }
    try out.appendSlice(gpa, " }\n");
    try out.appendSlice(
        gpa,
        "    local _txt = (type(_d) == \"string\" and _d) or " ++
            "(type(_d) == \"table\" and (_d.answer or _d.choice or \"\")) or \"\"\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");
    if (stage.approve) |approve_val| {
        try out.appendSlice(gpa, "    local _stage_ok = (_txt == ");
        try append_lua_string(gpa, out, approve_val);
        try out.appendSlice(gpa, ")\n");
    } else if (stage.options.len > 0) {
        try out.appendSlice(gpa, "    local _stage_ok = (_txt == ");
        try append_lua_string(gpa, out, stage.options[0]);
        try out.appendSlice(gpa, ")\n");
    } else {
        try out.appendSlice(
            gpa,
            "    local _stage_ok = (_txt == \"approve\" or _txt == \"yes\" or _txt == \"ok\")\n",
        );
    }
    try out.appendSlice(gpa, "    if not _stage_ok then _feedback = _txt end\n");
    try emit_transition(gpa, out, stage, "{ answer = _txt }");
}

fn emit_parallel_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    eff_target: ?[]const u8,
    defaults: AgentDefaults,
    stage: StageSpec,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "    local _pids = {}\n");
    try out.appendSlice(gpa, "    local _pmeta = {}\n");
    try out.appendSlice(gpa, "    local _mode_by_run = {}\n");
    for (stage.branches) |br| {
        const br_target = br.target orelse eff_target;
        try out.appendSlice(gpa, "    do\n");
        if (br.workflow) |wf_name| {
            try out.appendSlice(gpa, "      local _bargs = ");
            if (br.args) |args_src| {
                try emit_callback_call(gpa, out, args_src, "ctx, args, cb", "ctx, args, cb");
            } else {
                try out.appendSlice(gpa, "{ task = _task, _inherited = true }");
            }
            try out.appendSlice(gpa, "\n      local _s = workflow.start{ name = ");
            try append_lua_string(gpa, out, wf_name);
            try emit_nested_args(gpa, out, br.id, "_bargs");
            if (br_target) |t| {
                try out.appendSlice(gpa, ", target = ");
                try append_lua_string(gpa, out, t);
            }
            try out.appendSlice(gpa, " }\n");
        } else {
            const role = br.role.?;
            try out.appendSlice(gpa, "      local _s = subagent.");
            try out.appendSlice(gpa, @tagName(role));
            try out.appendSlice(gpa, "{ task = _tpl(");
            try append_lua_string(gpa, out, br.task.?);
            try out.appendSlice(
                gpa,
                ", _task, _prev, _feedback, _outputs, ctx.item, ctx.index), name = _stage_name(",
            );
            try append_lua_string(gpa, out, br.id);
            try out.appendSlice(gpa, "), query = _q, query_skip = _qs");
            try emit_agent_opts(
                gpa,
                out,
                defaults,
                br.id,
                br.model,
                br.effort,
                br.worktree,
                br_target,
                br.specialization,
                br.instructions,
                br.prompt_mode,
                br.commands,
                br.skills,
            );
            try out.appendSlice(gpa, " }\n");
        }
        try out.appendSlice(gpa, "      _runs[");
        try append_lua_string(gpa, out, br.id);
        try out.appendSlice(gpa, "] = _s.run\n");
        try out.appendSlice(gpa, "      _last_run = _s.run\n");
        try out.appendSlice(gpa, "      _pids[#_pids + 1] = _s.run\n");
        const mode_str = if (br.workflow != null) "workflow" else run_ok_mode_for_role(br.role.?);
        try out.appendSlice(gpa, "      _mode_by_run[_s.run] = ");
        try append_lua_string(gpa, out, mode_str);
        try out.appendSlice(gpa, "\n      _pmeta[#_pmeta + 1] = { id = ");
        try append_lua_string(gpa, out, br.id);
        try out.appendSlice(gpa, ", run = _s.run, mode = ");
        try append_lua_string(gpa, out, mode_str);
        try out.appendSlice(gpa, " }\n    end\n");
    }
    try out.appendSlice(
        gpa,
        "    local _by_id = {}\n" ++
            "    local _has_ids = false\n" ++
            "    local _winner = nil\n" ++
            "    local _timed_out = false\n" ++
            "    local _pending = {}\n" ++
            "    local _w = nil\n",
    );
    if (stage.policy == .any_ok) {
        if (stage.timeout_ms) |tms| {
            const init_to = try std.fmt.allocPrint(gpa, "    local _rem_to = {d}\n", .{tms});
            defer gpa.free(init_to);
            try out.appendSlice(gpa, init_to);
        }
        try out.appendSlice(
            gpa,
            "    local _rem = _pids\n" ++
                "    local _witer = 0\n" ++
                "    while #_rem > 0 and _witer <= #_pids do\n" ++
                "      _witer = _witer + 1\n" ++
                "      _w = wait{ runs = _rem, mode = \"any\"",
        );
        if (stage.timeout_ms != null) {
            try out.appendSlice(gpa, ", timeout_ms = _rem_to");
        }
        try out.appendSlice(
            gpa,
            " }\n" ++
                "      if _w and _w.runs then\n" ++
                "        for _ri = 1, #_w.runs do\n" ++
                "          local _rr = _w.runs[_ri]\n" ++
                "          if _rr and _rr.id then\n" ++
                "            _has_ids = true\n" ++
                "            _by_id[_rr.id] = _rr\n" ++
                "            if not _winner and _run_ok(_rr, _mode_by_run[_rr.id]) then\n" ++
                "              _winner = _rr.id\n" ++
                "            end\n" ++
                "          end\n" ++
                "        end\n" ++
                "      end\n" ++
                "      _rem = (_w and _w.pending) or {}\n" ++
                "      if _w and _w.timed_out then _timed_out = true break end\n" ++
                "      if _winner then break end\n",
        );
        if (stage.timeout_ms != null) {
            try out.appendSlice(
                gpa,
                "      _rem_to = _rem_to - ((_w and _w.elapsed_ms) or 0)\n" ++
                    "      if _rem_to <= 0 and #_rem > 0 then _timed_out = true break end\n",
            );
        }
        try out.appendSlice(
            gpa,
            "    end\n" ++
                "    _pending = _rem\n",
        );
    } else {
        try out.appendSlice(gpa, "    _w = wait{ runs = _pids");
        if (stage.timeout_ms) |tms| {
            const tfrag = try std.fmt.allocPrint(gpa, ", timeout_ms = {d}", .{tms});
            defer gpa.free(tfrag);
            try out.appendSlice(gpa, tfrag);
        }
        try out.appendSlice(
            gpa,
            " }\n" ++
                "    if _w and _w.runs then\n" ++
                "      for _ri = 1, #_w.runs do\n" ++
                "        local _rr = _w.runs[_ri]\n" ++
                "        if _rr and _rr.id then\n" ++
                "          _has_ids = true\n" ++
                "          _by_id[_rr.id] = _rr\n" ++
                "        end\n" ++
                "      end\n" ++
                "    end\n" ++
                "    _pending = (_w and _w.pending) or {}\n" ++
                "    _timed_out = (_w and _w.timed_out) or false\n",
        );
    }
    if (stage.cancel_losers) {
        try out.appendSlice(
            gpa,
            "    if #_pending > 0 and cancel then\n" ++
                "      for _pi = 1, #_pending do\n" ++
                "        cancel{ run = _pending[_pi], " ++
                "reason = \"parallel stage completed\" }\n" ++
                "      end\n" ++
                "    end\n",
        );
    } else if (stage.timeout_ms != null) {
        try out.appendSlice(
            gpa,
            "    if _timed_out and #_pending > 0 and cancel then\n" ++
                "      for _pi = 1, #_pending do\n" ++
                "        cancel{ run = _pending[_pi], " ++
                "reason = \"parallel stage timed out\" }\n" ++
                "      end\n" ++
                "    end\n",
        );
    }
    try out.appendSlice(
        gpa,
        "    if _winner then _last_run = _winner end\n" ++
            "    local _all_ok = not _timed_out\n" ++
            "    local _any_ok = false\n" ++
            "    local _parts = {}\n" ++
            "    local _fails = {}\n" ++
            "    local _pres = {}\n" ++
            "    for _i = 1, #_pmeta do\n" ++
            "      local _m = _pmeta[_i]\n" ++
            "      local _fb = (not _has_ids) and _w and _w.runs and _w.runs[_i]\n" ++
            "      local _r = _by_id[_m.run] or _fb or {}\n" ++
            "      local _txt = _run_text(_r)\n" ++
            "      _outputs[_m.id] = _txt\n" ++
            "      _pres[_m.id] = _r\n" ++
            "      if _txt ~= \"\" then _parts[#_parts + 1] = _m.id .. \": \" .. _txt end\n" ++
            "      if _run_ok(_r, _m.mode) then\n" ++
            "        _any_ok = true\n" ++
            "        if not _winner then _last_run = _m.run end\n" ++
            "      else\n" ++
            "        _all_ok = false\n" ++
            "        _fails[#_fails + 1] = _m.id .. \": \" .. " ++
            "(_txt ~= \"\" and _txt or \"pending/failed\")\n" ++
            "      end\n" ++
            "    end\n" ++
            "    local _joined = table.concat(_parts, \"\\n\")\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _joined\n");
    try out.appendSlice(gpa, "    if _winner then _runs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _winner elseif _last_run and _last_run ~= \"\" then _runs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _last_run end\n");
    try out.appendSlice(gpa, "    _prev = _joined\n");
    try out.appendSlice(
        gpa,
        if (stage.policy == .any_ok)
            "    local _stage_ok = _any_ok\n"
        else
            "    local _stage_ok = _all_ok\n",
    );
    try out.appendSlice(
        gpa,
        "    if not _stage_ok then _feedback = table.concat(_fails, \"\\n\") end\n",
    );
    try emit_transition(gpa, out, stage, "_pres");
}

fn emit_script_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "    local _sc = ");
    try emit_callback_call(gpa, out, stage.script.?, "ctx, args, cb", "ctx, args, cb");
    try out.appendSlice(
        gpa,
        "\n    local _stage_ok = true\n" ++
            "    local _txt = \"\"\n" ++
            "    if type(_sc) == \"boolean\" then\n" ++
            "      _stage_ok = _sc\n" ++
            "    elseif type(_sc) == \"table\" then\n" ++
            "      if _sc.ok ~= nil then _stage_ok = (_sc.ok == true) end\n" ++
            "      _txt = _sc.output or _sc.summary or _sc.error or json.encode(_sc)\n" ++
            "    elseif _sc ~= nil then\n" ++
            "      _txt = _str(_sc)\n" ++
            "    end\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");
    try out.appendSlice(gpa, "    if not _stage_ok then _feedback = _txt end\n");
    try emit_transition(gpa, out, stage, "_sc");
}

fn emit_loop_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    eff_target: ?[]const u8,
    defaults: AgentDefaults,
    stage: StageSpec,
) error{OutOfMemory}!void {
    const max_iter = stage.max_iterations orelse DEFAULT_LOOP_ITERATIONS;
    try out.appendSlice(
        gpa,
        "    local _loop_ok = true\n" ++
            "    local _until_met = false\n" ++
            "    local _loop_parts = {}\n" ++
            "    local _loop_fails = {}\n" ++
            "    local _loop_res = {}\n" ++
            "    local _loop_run = nil\n",
    );
    const max_line = try std.fmt.allocPrint(gpa, "    local _max_iter = {d}\n", .{max_iter});
    defer gpa.free(max_line);
    try out.appendSlice(gpa, max_line);

    if (stage.foreach) |fe_src| {
        try out.appendSlice(gpa, "    local _items = ");
        try emit_callback_call(gpa, out, fe_src, "ctx, args, cb", "ctx, args, cb");
        try out.appendSlice(
            gpa,
            "\n    if type(_items) ~= \"table\" then _items = {} end\n" ++
                "    local _n = #_items\n" ++
                "    if _n > _max_iter then _n = _max_iter end\n" ++
                "    for _idx = 1, _n do\n" ++
                "      ctx.item = _items[_idx]\n" ++
                "      ctx.index = _idx\n" ++
                "      ctx.iteration = _idx\n",
        );
        try emit_loop_body(gpa, out, eff_target, defaults, stage);
        try out.appendSlice(gpa, "    end\n");
    } else {
        try out.appendSlice(
            gpa,
            "    for _idx = 1, _max_iter do\n" ++
                "      ctx.index = _idx\n" ++
                "      ctx.iteration = _idx\n",
        );
        if (stage.while_expr) |wh_src| {
            try out.appendSlice(gpa, "      if not ");
            try emit_callback_call(gpa, out, wh_src, "ctx, args, cb", "ctx, args, cb");
            try out.appendSlice(gpa, " then break end\n");
        }
        try emit_loop_body(gpa, out, eff_target, defaults, stage);
        if (stage.until_expr) |un_src| {
            try out.appendSlice(gpa, "      if ");
            try emit_callback_call(gpa, out, un_src, "ctx, args, cb", "ctx, args, cb");
            try out.appendSlice(
                gpa,
                " then\n        _until_met = true\n        break\n      end\n",
            );
        }
        try out.appendSlice(gpa, "    end\n");
    }

    try out.appendSlice(
        gpa,
        "    ctx.item = nil\n" ++
            "    ctx.index = 0\n" ++
            "    ctx.iteration = 0\n" ++
            "    local _joined = table.concat(_loop_parts, \"\\n\")\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _joined\n");
    try out.appendSlice(gpa, "    _prev = _joined\n");
    if (stage.until_expr != null) {
        try out.appendSlice(gpa, "    local _stage_ok = _until_met\n");
    } else {
        try out.appendSlice(gpa, "    local _stage_ok = _loop_ok\n");
    }
    try out.appendSlice(
        gpa,
        "    if not _stage_ok then _feedback = table.concat(_loop_fails, \"\\n\") end\n",
    );
    var loop_transition_stage = stage;
    loop_transition_stage.validate = null;
    try emit_transition(gpa, out, loop_transition_stage, "_loop_res");
}

fn emit_loop_body(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    eff_target: ?[]const u8,
    defaults: AgentDefaults,
    stage: StageSpec,
) error{OutOfMemory}!void {
    if (stage.workflow) |wf_name| {
        try out.appendSlice(gpa, "      local _largs = ");
        if (stage.args) |args_src| {
            try emit_callback_call(gpa, out, args_src, "ctx, args, cb", "ctx, args, cb");
        } else {
            try out.appendSlice(
                gpa,
                "{ task = (type(ctx.item) == \"string\" and ctx.item) or _task, " ++
                    "item = ctx.item, prev = _prev, _inherited = true }",
            );
        }
        try out.appendSlice(gpa, "\n      local _ls = workflow.start{ name = ");
        try append_lua_string(gpa, out, wf_name);
        try emit_nested_args(gpa, out, stage.id, "_largs");
        if (eff_target) |t| {
            try out.appendSlice(gpa, ", target = ");
            try append_lua_string(gpa, out, t);
        }
        try out.appendSlice(gpa, " }\n");
        try out.appendSlice(
            gpa,
            "      _last_run = _ls.run\n" ++
                "      local _lw = wait{ runs = { _ls.run } }\n" ++
                "      local _lr = (_lw and _lw.runs and _lw.runs[1]) or {}\n" ++
                "      local _ltxt = _run_text(_lr)\n" ++
                "      local _iter_ok = _run_ok(_lr, \"workflow\")\n",
        );
    } else if (stage.role) |role| {
        const reuse_worktree = stage.foreach == null and
            (stage.worktree orelse false) and
            reworks_in_place(role) and
            is_local_target(eff_target);
        try out.appendSlice(gpa, "      local _lcall = { task = _tpl(");
        try append_lua_string(gpa, out, stage.task.?);
        try out.appendSlice(
            gpa,
            ", _task, _prev, _feedback, _outputs, ctx.item, ctx.index), name = _stage_name(",
        );
        try append_lua_string(gpa, out, stage.id);
        try out.appendSlice(gpa, " .. \"-\" .. _idx), query = _q, query_skip = _qs");
        try emit_agent_opts(
            gpa,
            out,
            defaults,
            stage.id,
            stage.model,
            stage.effort,
            stage.worktree,
            eff_target,
            stage.specialization,
            stage.instructions,
            stage.prompt_mode,
            stage.commands,
            stage.skills,
        );
        try out.appendSlice(gpa, " }\n");
        if (reuse_worktree) {
            try out.appendSlice(
                gpa,
                "      if _loop_run and _loop_run ~= \"\" then _lcall.rework = _loop_run end\n",
            );
        }
        try out.appendSlice(gpa, "      local _ls = subagent.");
        try out.appendSlice(gpa, @tagName(role));
        try out.appendSlice(
            gpa,
            "(_lcall)\n" ++
                "      _loop_run = _ls.run\n" ++
                "      _last_run = _ls.run\n" ++
                "      local _lw = wait{ runs = { _ls.run } }\n" ++
                "      local _lr = (_lw and _lw.runs and _lw.runs[1]) or {}\n" ++
                "      local _ltxt = _run_text(_lr)\n" ++
                "      local _iter_ok = _run_ok(_lr, ",
        );
        try append_lua_string(gpa, out, run_ok_mode_for_role(role));
        try out.appendSlice(gpa, ")\n");
    } else {
        try out.appendSlice(gpa, "      local _lr = ");
        try emit_callback_call(gpa, out, stage.script.?, "ctx, args, cb", "ctx, args, cb");
        try out.appendSlice(
            gpa,
            "\n      local _ltxt = _str(_lr)\n" ++
                "      local _iter_ok = not (_lr == false or " ++
                "(type(_lr) == \"table\" and _lr.ok == false))\n",
        );
    }
    try out.appendSlice(
        gpa,
        "      _loop_res[_idx] = _lr\n" ++
            "      _loop_parts[#_loop_parts + 1] = _ltxt\n" ++
            "      _prev = _ltxt\n" ++
            "      if not _iter_ok then\n" ++
            "        _loop_ok = false\n" ++
            "        _feedback = _ltxt\n" ++
            "        _loop_fails[#_loop_fails + 1] = _ltxt\n" ++
            "      end\n" ++
            "      ctx.last_ok = _iter_ok\n" ++
            "      ctx.last_result = _lr\n" ++
            "      _sync_ctx()\n",
    );
    if (stage.validate) |val_src| {
        try out.appendSlice(gpa, "      do\n        local _vok = ");
        try emit_callback_call(
            gpa,
            out,
            val_src,
            "ctx, result, ok, cb, res",
            "ctx, _lr, _iter_ok, cb, _lr",
        );
        try out.appendSlice(
            gpa,
            "\n        if type(_vok) == \"boolean\" then\n" ++
                "          _iter_ok = _vok\n" ++
                "          ctx.last_ok = _iter_ok\n" ++
                "        end\n      end\n",
        );
    }
}

fn append_lua_string(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) error{OutOfMemory}!void {
    try out.append(gpa, '"');
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0 => try out.appendSlice(gpa, "\\000"),
            else => {
                if (c < 0x20 or c == 0x7f) {
                    var buf: [4]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\{d:0>3}", .{c}) catch unreachable;
                    try out.appendSlice(gpa, esc);
                } else {
                    try out.append(gpa, c);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

fn is_valid_id(id: []const u8) bool {
    if (id.len == 0 or id.len > ID_LEN_MAX) return false;
    if (!std.ascii.isAlphanumeric(id[0])) return false;
    for (id[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

fn is_valid_lua_ident(id: []const u8) bool {
    if (id.len == 0 or id.len > ID_LEN_MAX) return false;
    if (!std.ascii.isAlphabetic(id[0]) and id[0] != '_') return false;
    for (id[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn is_valid_callbacks_path(path: []const u8) bool {
    if (path.len <= 4 or path.len > CALLBACKS_PATH_MAX) return false;
    if (!std.mem.endsWith(u8, path, ".lua")) return false;
    if (std.mem.find(u8, path, "..") != null) return false;
    for (path) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20) return false;
    }
    return true;
}

fn is_valid_host_target(target: []const u8) bool {
    if (target.len == 0 or target.len > TARGET_LEN_MAX) return false;
    for (target) |c| {
        if (c <= 0x20 or c >= 0x7f) return false;
    }
    return true;
}

fn is_valid_stage_id(id: []const u8) bool {
    if (!is_valid_id(id)) return false;
    if (std.mem.eql(u8, id, "done") or std.mem.eql(u8, id, "block")) return false;
    return true;
}

fn has_stage_id(stages: []const StageSpec, id: []const u8) bool {
    for (stages) |st| {
        if (std.mem.eql(u8, st.id, id)) return true;
    }
    return false;
}

fn is_valid_transition(stages: []const StageSpec, target: []const u8) bool {
    if (std.mem.eql(u8, target, "done") or std.mem.eql(u8, target, "block")) return true;
    return has_stage_id(stages, target);
}

const testing = std.testing;

test "zon_workflow: parses and compiles code-check-review loop into valid Lua" {
    const gpa = testing.allocator;
    const src =
        \\.{
        \\    .name = "feature",
        \\    .description = "Code, check, review with bounded revisions",
        \\    .when = "Feature implementation requiring review",
        \\    .tags = .{ "code", "review" },
        \\    .max_revisions = 2,
        \\    .entry = "draft",
        \\    .stages = .{
        \\        .{
        \\            .id = "draft",
        \\            .kind = .agent,
        \\            .role = .code,
        \\            .task = "Implement: {task}\n{feedback}",
        \\            .on_ok = "verify",
        \\        },
        \\        .{
        \\            .id = "verify",
        \\            .kind = .check,
        \\            .of = "draft",
        \\            .on_ok = "review",
        \\            .on_fail = "draft",
        \\        },
        \\        .{
        \\            .id = "review",
        \\            .kind = .agent,
        \\            .role = .review,
        \\            .of = "draft",
        \\            .task = "Review draft for: {task}",
        \\            .on_ok = "done",
        \\            .on_fail = "draft",
        \\        },
        \\    },
        \\}
    ;
    var res = try parse_and_compile(gpa, src, "feature.zon");
    defer res.deinit(gpa);
    switch (res) {
        .ok => |lua_code| {
            var parser: LuaParser = undefined;
            parser.init(gpa);
            defer parser.deinit();
            try testing.expect(try parser.parse(lua_code, .{ .chunk = "=feature.zon" }));
        },
        .invalid => |msg| {
            std.debug.print("unexpected invalid: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

test "zon_workflow: compiled code keeps its source, and changed code has none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        \\.{
        \\    // A comment with "quotes" and ]] stays.
        \\    .stages = .{.{ .id = "ask", .kind = .gate, .question = "Ship \"it\"?" }},
        \\}
        \\
    ;
    const code = (try parse_and_compile(arena, source, "ask.zon")).ok;
    const found = (try definition_of(arena, code)) orelse return error.NoDefinition;
    try testing.expectEqualStrings(source, found.source);
    try testing.expectEqualStrings("ask", found.spec.stages[0].id);

    try testing.expectEqual(null, try definition_of(arena, ""));
    try testing.expectEqual(null, try definition_of(arena, "return 1"));
    const changed = try arena.print("local x = 1\n{s}", .{code});
    try testing.expectEqual(null, try definition_of(arena, changed));
    // A hash that is right does not make a source without stages valid.
    const empty = try with_source(arena, try arena.dupe(u8, "return 1\n"), ".{ .stages = .{} }");
    try testing.expectEqual(null, try definition_of(arena, empty));

    const large = try arena.alloc(u8, run_module.WORKFLOW_CODE_MAX);
    @memset(large, ' ');
    try testing.expectEqual(large.ptr, (try with_source(arena, large, source)).ptr);
}

test "zon_workflow: a fault of the validation has the place of its field or of its item" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { source: []const u8, line: u32, col: u32, field: []const u8 };
    for ([_]Case{
        // The second stage has the field.
        .{ .line = 5, .col = 56, .field = "on_ok", .source =
        \\.{
        \\    .inputs = .{.{ .name = "on_ok" }},
        \\    .stages = .{
        \\        .{ .id = "a", .kind = .gate, .question = "?", .on_ok = "b" },
        \\        .{ .id = "b", .question = "?", .kind = .gate, .on_ok = "none" },
        \\    },
        \\}
        },
        // The second stage does not have the field.
        .{ .line = 4, .col = 10, .field = "question", .source =
        \\.{
        \\    .stages = .{
        \\        .{ .id = "a", .kind = .gate, .question = "?", .options = .{ "x", "y" } },
        \\        .{ .id = "b", .kind = .gate },
        \\    },
        \\}
        },
        // The second input, after a list of the same shape.
        .{ .line = 4, .col = 31, .field = "name", .source =
        \\.{
        \\    .stages = .{.{ .id = "name", .kind = .gate, .question = "?" }},
        \\    .inputs = .{ .{ .name = "ok" },
        \\        .{ .required = true, .name = "not ok" } },
        \\}
        },
        // A field of the root.
        .{ .line = 1, .col = 5, .field = "stages", .source = ".{ .stages = .{} }" },
    }) |case| {
        const faults = (try check_source(arena, case.source, "bad.zon", null)).invalid;
        errdefer std.debug.print("{s}: {s}\n", .{ case.field, faults[0].message });
        try testing.expectEqual(1, faults.len);
        try testing.expectEqualStrings(case.field, faults[0].field);
        try testing.expectEqual(case.line, faults[0].line);
        try testing.expectEqual(case.col, faults[0].col);
    }
}

test "zon_workflow: rejects unknown fields, unknown targets, and bad Lua callbacks" {
    const gpa = testing.allocator;
    const unknown_field =
        \\.{
        \\    .stages = .{
        \\        .{ .id = "a", .kind = .agent, .role = .code, .task = "x", .bogus = 1 },
        \\    },
        \\}
    ;
    var r1 = try parse_and_compile(gpa, unknown_field, "bad.zon");
    defer r1.deinit(gpa);
    try testing.expect(r1 == .invalid);

    const bad_target =
        \\.{
        \\    .stages = .{
        \\        .{ .id = "a", .kind = .agent, .role = .code, .task = "x", .on_ok = "ghost" },
        \\    },
        \\}
    ;
    var r2 = try parse_and_compile(gpa, bad_target, "bad.zon");
    defer r2.deinit(gpa);
    try testing.expect(r2 == .invalid);

    const bad_lua =
        \\.{
        \\    .stages = .{
        \\        .{ .id = "a", .kind = .script, .script = "if then end ===" },
        \\    },
        \\}
    ;
    var r3 = try parse_and_compile(gpa, bad_lua, "bad.zon");
    defer r3.deinit(gpa);
    try testing.expect(r3 == .invalid);
}

test "zon_workflow: compiles nested workflow, script, loop, callbacks, and remote target" {
    const gpa = testing.allocator;
    const src =
        \\.{
        \\    .name = "factory",
        \\    .description = "Issue factory running nested lane workflows",
        \\    .when = "Batch multiple issues end-to-end",
        \\    .tags = .{ "factory", "loop" },
        \\    .callbacks = "factory_cb.lua",
        \\    .target = "build-box",
        \\    .inputs = .{
        \\        .{ .name = "issues", .description = "Issue list", .required = false },
        \\    },
        \\    .stages = .{
        \\        .{
        \\            .id = "prep",
        \\            .kind = .script,
        \\            .script = "ctx.items = args.issues or { args.task }; return true",
        \\            .on_ok = "run_all",
        \\        },
        \\        .{
        \\            .id = "run_all",
        \\            .kind = .loop,
        \\            .foreach = "ctx.items",
        \\            .max_iterations = 8,
        \\            .workflow = "lane",
        \\            .args = "{ task = ctx.item }",
        \\            .validate = "cb.all_green(ctx, result, ok)",
        \\            .on_ok = "done",
        \\            .on_fail = "block",
        \\        },
        \\    },
        \\}
    ;
    const cb_lua = "return { all_green = function(ctx, result, ok) return ok end }";
    var res = try parse_and_compile_with_callbacks(gpa, src, "factory.zon", cb_lua);
    defer res.deinit(gpa);
    switch (res) {
        .ok => |lua_code| {
            var parser: LuaParser = undefined;
            parser.init(gpa);
            defer parser.deinit();
            try testing.expect(try parser.parse(lua_code, .{ .chunk = "=factory.zon" }));
            try testing.expect(std.mem.find(u8, lua_code, "workflow.start") != null);
            try testing.expect(std.mem.find(u8, lua_code, "build-box") != null);
            try testing.expect(std.mem.find(u8, lua_code, "cb.all_green") != null);
        },
        .invalid => |msg| {
            std.debug.print("unexpected invalid: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }

    var meta = try parse_meta(gpa, src, "factory.zon");
    defer meta.deinit(gpa);
    switch (meta) {
        .ok => |m| {
            try testing.expectEqualStrings("factory", m.name);
            try testing.expectEqualStrings("build-box", m.target.?);
            try testing.expectEqualStrings("factory_cb.lua", m.callbacks.?);
            try testing.expectEqual(@as(u32, 2), m.stage_count);
        },
        .invalid => return error.TestUnexpectedResult,
    }
}
