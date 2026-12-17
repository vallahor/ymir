//! Declarative `.zon` workflow blueprints compiled to deterministic durable Lua workflows.
//!
//! Files under `<workspace>/.ymir/workflows/<name>.zon` or `~/.ymir/workflows/<name>.zon`
//! declare a strict closed-world stage graph parsed with `std.zon.parse.fromSlice`
//! (`ignore_unknown_fields = false`). Validated blueprints compile to deterministic Lua
//! targeting the same journaled `workflow/runtime.zig` engine (replay, `dry_replay`,
//! `workflow.patch`, inline mode, and `subagent.wait` all work identically).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const provider_types = @import("../providers/types.zig");
const run_module = @import("../subagent/run.zig");

/// Maximum stages allowed in one declarative `.zon` workflow.
pub const STAGES_MAX: u32 = 32;
/// Maximum parallel branches allowed in one `.parallel` stage.
pub const BRANCHES_MAX: u32 = 16;
/// Maximum revision transitions back to already-visited stages.
pub const REVISIONS_MAX: u32 = 10;
/// Hard execution step limit emitted into the compiled Lua loop.
pub const STEPS_MAX: u32 = 64;
/// Maximum options allowed on a human `.gate` stage.
pub const DECIDE_OPTIONS_MAX: u32 = 8;
/// Maximum length in bytes of a stage or branch identifier.
pub const ID_LEN_MAX: usize = 64;

/// Closed set of stage kinds in a declarative `.zon` workflow.
pub const StageKind = enum {
    agent,
    check,
    gate,
    parallel,
};

/// One branch in a `.parallel` fan-out stage.
pub const ParallelBranch = struct {
    id: []const u8,
    role: run_module.TaskKind,
    task: []const u8,
    model: ?[]const u8 = null,
    effort: ?provider_types.Effort = null,
    worktree: ?bool = null,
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
    question: ?[]const u8 = null,
    options: []const []const u8 = &.{},
    approve: ?[]const u8 = null,
    branches: []const ParallelBranch = &.{},
    on_ok: []const u8 = "done",
    on_fail: []const u8 = "block",
};

/// Closed-world root schema for `.ymir/workflows/<name>.zon`.
pub const WorkflowSpec = struct {
    name: ?[]const u8 = null,
    description: []const u8 = "",
    @"inline": bool = false,
    max_revisions: u32 = 2,
    entry: ?[]const u8 = null,
    stages: []const StageSpec,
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

/// Parses a `.zon` workflow source strictly (`ignore_unknown_fields = false`), validates the
/// stage graph and transitions without executing anything, and compiles it to deterministic Lua.
pub fn parse_and_compile(
    gpa: Allocator,
    source: []const u8,
    display_path: []const u8,
) error{OutOfMemory}!CompileResult {
    assert(display_path.len > 0);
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
        error.ParseZon => {
            const msg = try std.fmt.allocPrint(gpa, "{f}", .{diag.fmt(display_path)});
            return .{ .invalid = msg };
        },
    };

    if (try validate_spec(gpa, spec)) |err_msg| {
        return .{ .invalid = err_msg };
    }

    const lua_code = try compile_spec(gpa, spec);
    return .{ .ok = lua_code };
}

fn validate_spec(gpa: Allocator, spec: WorkflowSpec) error{OutOfMemory}!?[]u8 {
    if (spec.name) |n| {
        if (!is_valid_id(n)) {
            return try std.fmt.allocPrint(gpa, "invalid workflow name \"{s}\"", .{n});
        }
    }
    if (spec.max_revisions > REVISIONS_MAX) {
        return try std.fmt.allocPrint(
            gpa,
            "max_revisions ({d}) exceeds limit ({d})",
            .{ spec.max_revisions, REVISIONS_MAX },
        );
    }
    if (spec.stages.len == 0) {
        return try gpa.dupe(u8, "workflow must define at least one stage");
    }
    if (spec.stages.len > STAGES_MAX) {
        return try std.fmt.allocPrint(
            gpa,
            "workflow has {d} stages (limit {d})",
            .{ spec.stages.len, STAGES_MAX },
        );
    }

    // Validate unique stage ids first so target lookups below are complete.
    for (spec.stages, 0..) |stage, i| {
        if (!is_valid_stage_id(stage.id)) {
            return try std.fmt.allocPrint(
                gpa,
                "stage #{d} has invalid id \"{s}\" (use letters, digits, '_', '-'; " ++
                    "\"done\" and \"block\" are reserved)",
                .{ i + 1, stage.id },
            );
        }
        for (spec.stages[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, stage.id)) {
                return try std.fmt.allocPrint(gpa, "duplicate stage id \"{s}\"", .{stage.id});
            }
        }
    }

    if (spec.entry) |entry_id| {
        if (!has_stage_id(spec.stages, entry_id)) {
            return try std.fmt.allocPrint(
                gpa,
                "entry stage \"{s}\" does not exist in stages",
                .{entry_id},
            );
        }
    }

    for (spec.stages) |stage| {
        if (try validate_stage(gpa, spec.stages, stage)) |msg| return msg;
    }
    return null;
}

fn validate_stage(
    gpa: Allocator,
    stages: []const StageSpec,
    stage: StageSpec,
) error{OutOfMemory}!?[]u8 {
    if (!is_valid_target(stages, stage.on_ok)) {
        return try std.fmt.allocPrint(
            gpa,
            "stage \"{s}\": unknown on_ok target \"{s}\"",
            .{ stage.id, stage.on_ok },
        );
    }
    if (!is_valid_target(stages, stage.on_fail)) {
        return try std.fmt.allocPrint(
            gpa,
            "stage \"{s}\": unknown on_fail target \"{s}\"",
            .{ stage.id, stage.on_fail },
        );
    }

    if (stage.of) |of_id| {
        if (std.mem.eql(u8, of_id, stage.id)) {
            return try std.fmt.allocPrint(
                gpa,
                "stage \"{s}\": field 'of' cannot reference itself",
                .{stage.id},
            );
        }
        if (!has_stage_id(stages, of_id)) {
            return try std.fmt.allocPrint(
                gpa,
                "stage \"{s}\": field 'of' references unknown stage \"{s}\"",
                .{ stage.id, of_id },
            );
        }
    }

    switch (stage.kind) {
        .agent => {
            if (stage.role == null) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage requires 'role'",
                    .{stage.id},
                );
            }
            const task = stage.task orelse "";
            if (std.mem.trim(u8, task, " \t\r\n").len == 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage requires non-empty 'task'",
                    .{stage.id},
                );
            }
            if (stage.question != null or stage.options.len > 0 or stage.approve != null) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage cannot set gate fields (question/options/approve)",
                    .{stage.id},
                );
            }
            if (stage.branches.len > 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": agent stage cannot set 'branches'",
                    .{stage.id},
                );
            }
        },
        .check => {
            if (stage.role != null or stage.task != null or stage.model != null or
                stage.effort != null or stage.worktree != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": check stage cannot set agent fields",
                    .{stage.id},
                );
            }
            if (stage.question != null or stage.options.len > 0 or stage.approve != null) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": check stage cannot set gate fields",
                    .{stage.id},
                );
            }
            if (stage.branches.len > 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": check stage cannot set 'branches'",
                    .{stage.id},
                );
            }
        },
        .gate => {
            const q = stage.question orelse "";
            if (std.mem.trim(u8, q, " \t\r\n").len == 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": gate stage requires non-empty 'question'",
                    .{stage.id},
                );
            }
            if (stage.options.len > DECIDE_OPTIONS_MAX) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": gate options ({d}) exceed limit ({d})",
                    .{ stage.id, stage.options.len, DECIDE_OPTIONS_MAX },
                );
            }
            if (stage.role != null or stage.task != null or stage.of != null or
                stage.model != null or stage.effort != null or stage.worktree != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": gate stage cannot set agent/check fields",
                    .{stage.id},
                );
            }
            if (stage.branches.len > 0) {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": gate stage cannot set 'branches'",
                    .{stage.id},
                );
            }
        },
        .parallel => {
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
            if (stage.role != null or stage.task != null or stage.of != null or
                stage.model != null or stage.effort != null or stage.worktree != null or
                stage.question != null or stage.options.len > 0 or stage.approve != null)
            {
                return try std.fmt.allocPrint(
                    gpa,
                    "stage \"{s}\": parallel stage only accepts 'branches', 'on_ok', and 'on_fail'",
                    .{stage.id},
                );
            }
            for (stage.branches, 0..) |br, bi| {
                if (!is_valid_stage_id(br.id)) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "stage \"{s}\": branch #{d} has invalid id \"{s}\"",
                        .{ stage.id, bi + 1, br.id },
                    );
                }
                if (std.mem.trim(u8, br.task, " \t\r\n").len == 0) {
                    return try std.fmt.allocPrint(
                        gpa,
                        "stage \"{s}\": branch \"{s}\" requires non-empty 'task'",
                        .{ stage.id, br.id },
                    );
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
    }
    return null;
}

fn compile_spec(gpa: Allocator, spec: WorkflowSpec) error{OutOfMemory}![]u8 {
    assert(spec.stages.len > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (spec.@"inline") {
        try out.appendSlice(gpa, "--- inline=true\n");
    }
    try out.appendSlice(gpa, "-- Generated from declarative .zon workflow\n");
    try out.appendSlice(
        gpa,
        "local function _sub(s, pat, val)\n" ++
            "  local i = 1\n" ++
            "  local parts = {}\n" ++
            "  while true do\n" ++
            "    local a, b = string.find(s, pat, i, true)\n" ++
            "    if not a then\n" ++
            "      parts[#parts + 1] = string.sub(s, i)\n" ++
            "      break\n" ++
            "    end\n" ++
            "    parts[#parts + 1] = string.sub(s, i, a - 1)\n" ++
            "    parts[#parts + 1] = val\n" ++
            "    i = b + 1\n" ++
            "  end\n" ++
            "  return table.concat(parts)\n" ++
            "end\n" ++
            "local function _tpl(tmpl, task, prev, fb, outs)\n" ++
            "  local s = _sub(tmpl, \"{task}\", task)\n" ++
            "  s = _sub(s, \"{prev}\", prev)\n" ++
            "  s = _sub(s, \"{feedback}\", fb)\n" ++
            "  for k, v in pairs(outs) do\n" ++
            "    s = _sub(s, \"{stage.\" .. k .. \"}\", v)\n" ++
            "  end\n" ++
            "  return s\n" ++
            "end\n" ++
            "local function _run_text(r)\n" ++
            "  if r.result and r.result ~= \"\" then return r.result end\n" ++
            "  if r.answer and r.answer ~= \"\" then return r.answer end\n" ++
            "  return r.error or \"\"\n" ++
            "end\n" ++
            "local function _run_ok(r, is_review)\n" ++
            "  if not r or r.state ~= \"done\" then return false end\n" ++
            "  if r.status == \"blocked\" or r.status == \"issues\" then return false end\n" ++
            "  if is_review then\n" ++
            "    return r.verdict == \"approve\" or (r.verdict == \"\" and r.status == \"pass\")\n" ++
            "  end\n" ++
            "  return r.verdict ~= \"changes\"\n" ++
            "end\n",
    );

    const entry_id = spec.entry orelse spec.stages[0].id;
    try out.appendSlice(
        gpa,
        "local _task = (args and args.task) or \"\"\n" ++
            "local _q = args and args.query or nil\n" ++
            "local _qs = (not _q) and ((args and args.query_skip) or \"zon workflow\") or nil\n" ++
            "local _prev = \"\"\n" ++
            "local _feedback = \"\"\n" ++
            "local _last_run = \"\"\n" ++
            "local _runs = {}\n" ++
            "local _outputs = {}\n" ++
            "local _visits = {}\n" ++
            "local _revisions = 0\n" ++
            "local _steps = 0\n" ++
            "local _status = \"done\"\n",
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
            "  if _v - 1 > _revisions then _revisions = _v - 1 end\n",
        .{ spec.max_revisions, STEPS_MAX },
    );
    defer gpa.free(max_rev_line);
    try out.appendSlice(gpa, max_rev_line);

    for (spec.stages, 0..) |stage, i| {
        try out.appendSlice(gpa, if (i == 0) "  if _cur == " else "  elseif _cur == ");
        try append_lua_string(gpa, &out, stage.id);
        try out.appendSlice(gpa, " then\n");
        try emit_stage_body(gpa, &out, stage);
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

fn emit_stage_body(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    switch (stage.kind) {
        .agent => try emit_agent_stage(gpa, out, stage),
        .check => try emit_check_stage(gpa, out, stage),
        .gate => try emit_gate_stage(gpa, out, stage),
        .parallel => try emit_parallel_stage(gpa, out, stage),
    }
}

fn emit_agent_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    const role = stage.role.?;
    const role_name = @tagName(role);
    try out.appendSlice(gpa, "    local _call = { task = _tpl(");
    try append_lua_string(gpa, out, stage.task.?);
    try out.appendSlice(gpa, ", _task, _prev, _feedback, _outputs), name = ");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, ", query = _q, query_skip = _qs");
    if (stage.model) |model| {
        try out.appendSlice(gpa, ", model = ");
        try append_lua_string(gpa, out, model);
    }
    if (stage.effort) |effort| {
        try out.appendSlice(gpa, ", effort = ");
        try append_lua_string(gpa, out, @tagName(effort));
    }
    if (stage.worktree) |wt| {
        try out.appendSlice(gpa, if (wt) ", worktree = true" else ", worktree = false");
    }
    try out.appendSlice(gpa, " }\n");

    if (stage.of) |of_id| {
        try out.appendSlice(gpa, "    local _target = _runs[");
        try append_lua_string(gpa, out, of_id);
        try out.appendSlice(gpa, "]\n");
        try out.appendSlice(gpa, "    if _target and _target ~= \"\" then _call.of = _target end\n");
    }

    try out.appendSlice(gpa, "    local _s = subagent.");
    try out.appendSlice(gpa, role_name);
    try out.appendSlice(gpa, "(_call)\n");
    try out.appendSlice(gpa, "    _runs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _s.run\n");
    try out.appendSlice(gpa, "    _last_run = _s.run\n");
    try out.appendSlice(
        gpa,
        "    local _w = wait{ runs = { _s.run } }\n" ++
            "    local _r = (_w and _w.runs and _w.runs[1]) or {}\n" ++
            "    local _txt = _run_text(_r)\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");
    const is_review_str = if (role == .review) "true" else "false";
    try out.appendSlice(gpa, "    if _run_ok(_r, ");
    try out.appendSlice(gpa, is_review_str);
    try out.appendSlice(gpa, ") then\n      _cur = ");
    try append_lua_string(gpa, out, stage.on_ok);
    try out.appendSlice(gpa, "\n    else\n      _feedback = _txt\n      _cur = ");
    try append_lua_string(gpa, out, stage.on_fail);
    try out.appendSlice(gpa, "\n    end\n");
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
            "    local _txt = (_c and _c.summary) or \"\"\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");
    try out.appendSlice(gpa, "    if _c and _c.ok == true then\n      _cur = ");
    try append_lua_string(gpa, out, stage.on_ok);
    try out.appendSlice(
        gpa,
        "\n    else\n" ++
            "      _feedback = (_txt ~= \"\" and _txt) or \"check failed\"\n" ++
            "      _cur = ",
    );
    try append_lua_string(gpa, out, stage.on_fail);
    try out.appendSlice(gpa, "\n    end\n");
}

fn emit_gate_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "    local _ans = decide{ question = _tpl(");
    try append_lua_string(gpa, out, stage.question.?);
    try out.appendSlice(gpa, ", _task, _prev, _feedback, _outputs)");
    if (stage.options.len > 0) {
        try out.appendSlice(gpa, ", options = { ");
        for (stage.options, 0..) |opt, i| {
            if (i > 0) try out.appendSlice(gpa, ", ");
            try append_lua_string(gpa, out, opt);
        }
        try out.appendSlice(gpa, " }");
    }
    try out.appendSlice(gpa, " }\n");
    try out.appendSlice(gpa, "    local _txt = _ans or \"\"\n");
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _txt\n");
    try out.appendSlice(gpa, "    _prev = _txt\n");

    if (stage.approve) |approve_val| {
        try out.appendSlice(gpa, "    if _txt == ");
        try append_lua_string(gpa, out, approve_val);
        try out.appendSlice(gpa, " then\n");
    } else if (stage.options.len > 0) {
        try out.appendSlice(gpa, "    if _txt == ");
        try append_lua_string(gpa, out, stage.options[0]);
        try out.appendSlice(gpa, " then\n");
    } else {
        try out.appendSlice(
            gpa,
            "    if _txt == \"approve\" or _txt == \"yes\" or _txt == \"ok\" then\n",
        );
    }
    try out.appendSlice(gpa, "      _cur = ");
    try append_lua_string(gpa, out, stage.on_ok);
    try out.appendSlice(gpa, "\n    else\n      _feedback = _txt\n      _cur = ");
    try append_lua_string(gpa, out, stage.on_fail);
    try out.appendSlice(gpa, "\n    end\n");
}

fn emit_parallel_stage(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    stage: StageSpec,
) error{OutOfMemory}!void {
    try out.appendSlice(gpa, "    local _pids = {}\n");
    try out.appendSlice(gpa, "    local _pmeta = {}\n");
    for (stage.branches) |br| {
        const role_name = @tagName(br.role);
        try out.appendSlice(gpa, "    do\n      local _s = subagent.");
        try out.appendSlice(gpa, role_name);
        try out.appendSlice(gpa, "{ task = _tpl(");
        try append_lua_string(gpa, out, br.task);
        try out.appendSlice(gpa, ", _task, _prev, _feedback, _outputs), name = ");
        try append_lua_string(gpa, out, br.id);
        try out.appendSlice(gpa, ", query = _q, query_skip = _qs");
        if (br.model) |model| {
            try out.appendSlice(gpa, ", model = ");
            try append_lua_string(gpa, out, model);
        }
        if (br.effort) |effort| {
            try out.appendSlice(gpa, ", effort = ");
            try append_lua_string(gpa, out, @tagName(effort));
        }
        if (br.worktree) |wt| {
            try out.appendSlice(gpa, if (wt) ", worktree = true" else ", worktree = false");
        }
        try out.appendSlice(gpa, " }\n      _runs[");
        try append_lua_string(gpa, out, br.id);
        try out.appendSlice(gpa, "] = _s.run\n");
        try out.appendSlice(gpa, "      _last_run = _s.run\n");
        try out.appendSlice(gpa, "      _pids[#_pids + 1] = _s.run\n");
        try out.appendSlice(gpa, "      _pmeta[#_pmeta + 1] = { id = ");
        try append_lua_string(gpa, out, br.id);
        try out.appendSlice(gpa, ", is_review = ");
        try out.appendSlice(gpa, if (br.role == .review) "true" else "false");
        try out.appendSlice(gpa, " }\n    end\n");
    }
    try out.appendSlice(
        gpa,
        "    local _w = wait{ runs = _pids }\n" ++
            "    local _all_ok = true\n" ++
            "    local _parts = {}\n" ++
            "    local _fails = {}\n" ++
            "    for _i = 1, #_pmeta do\n" ++
            "      local _m = _pmeta[_i]\n" ++
            "      local _r = (_w and _w.runs and _w.runs[_i]) or {}\n" ++
            "      local _txt = _run_text(_r)\n" ++
            "      _outputs[_m.id] = _txt\n" ++
            "      _parts[#_parts + 1] = _m.id .. \": \" .. _txt\n" ++
            "      if not _run_ok(_r, _m.is_review) then\n" ++
            "        _all_ok = false\n" ++
            "        _fails[#_fails + 1] = _m.id .. \": \" .. _txt\n" ++
            "      end\n" ++
            "    end\n" ++
            "    local _joined = table.concat(_parts, \"\\n\")\n",
    );
    try out.appendSlice(gpa, "    _outputs[");
    try append_lua_string(gpa, out, stage.id);
    try out.appendSlice(gpa, "] = _joined\n");
    try out.appendSlice(gpa, "    _prev = _joined\n");
    try out.appendSlice(gpa, "    if _all_ok then\n      _cur = ");
    try append_lua_string(gpa, out, stage.on_ok);
    try out.appendSlice(
        gpa,
        "\n    else\n" ++
            "      _feedback = table.concat(_fails, \"\\n\")\n" ++
            "      _cur = ",
    );
    try append_lua_string(gpa, out, stage.on_fail);
    try out.appendSlice(gpa, "\n    end\n");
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

fn is_valid_target(stages: []const StageSpec, target: []const u8) bool {
    if (std.mem.eql(u8, target, "done") or std.mem.eql(u8, target, "block")) return true;
    return has_stage_id(stages, target);
}

const testing = std.testing;
const LuaParser = @import("../lua/parser.zig");

test "zon_workflow: parses and compiles code-check-review loop into valid Lua" {
    const gpa = testing.allocator;
    const src =
        \\.{
        \\    .name = "feature",
        \\    .description = "Code, check, review with bounded revisions",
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
        \\            .task = "Review: {task}",
        \\            .on_ok = "done",
        \\            .on_fail = "draft",
        \\        },
        \\    },
        \\}
    ;

    var res = try parse_and_compile(gpa, src, ".ymir/workflows/feature.zon");
    defer res.deinit(gpa);
    switch (res) {
        .ok => |code| {
            var parser: LuaParser = undefined;
            parser.init(gpa);
            defer parser.deinit();
            try testing.expectEqual(
                @as(?[]const u8, null),
                try parser.refusal(code, .{ .chunk = "@feature.zon" }),
            );
            try testing.expect(std.mem.find(u8, code, "subagent.code") != null);
            try testing.expect(std.mem.find(u8, code, "subagent.review") != null);
            try testing.expect(std.mem.find(u8, code, "check{ run = _chk_run }") != null);
            try testing.expect(std.mem.find(u8, code, "tostring") == null);
        },
        .invalid => |msg| {
            std.debug.print("unexpected invalid: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

test "zon_workflow: parses inline, gate, and parallel stages into valid Lua" {
    const gpa = testing.allocator;
    const src =
        \\.{
        \\    .@"inline" = true,
        \\    .stages = .{
        \\        .{
        \\            .id = "fan",
        \\            .kind = .parallel,
        \\            .branches = .{
        \\                .{ .id = "a", .role = .investigate, .task = "Check A for {task}" },
        \\                .{ .id = "b", .role = .investigate, .task = "Check B for {task}", .effort = .high },
        \\            },
        \\            .on_ok = "approve",
        \\        },
        \\        .{
        \\            .id = "approve",
        \\            .kind = .gate,
        \\            .question = "Ship {stage.fan}?",
        \\            .options = .{ "ship", "hold" },
        \\            .approve = "ship",
        \\            .on_ok = "done",
        \\            .on_fail = "block",
        \\        },
        \\    },
        \\}
    ;

    var res = try parse_and_compile(gpa, src, ".ymir/workflows/ship.zon");
    defer res.deinit(gpa);
    switch (res) {
        .ok => |code| {
            try testing.expect(std.mem.startsWith(u8, code, "--- inline=true\n"));
            var parser: LuaParser = undefined;
            parser.init(gpa);
            defer parser.deinit();
            try testing.expectEqual(
                @as(?[]const u8, null),
                try parser.refusal(code, .{ .chunk = "@ship.zon" }),
            );
            try testing.expect(std.mem.find(u8, code, "decide{") != null);
            try testing.expect(std.mem.find(u8, code, "subagent.investigate") != null);
        },
        .invalid => |msg| {
            std.debug.print("unexpected invalid: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
}

test "zon_workflow: rejects unknown fields, bad transitions, and invalid stage configs" {
    const gpa = testing.allocator;
    const bad_cases = [_]struct { src: []const u8, needle: []const u8 }{
        .{
            .src = ".{ .bogus = 1, .stages = .{ .{ .id = \"a\", .kind = .check } } }",
            .needle = "bogus",
        },
        .{
            .src = ".{ .stages = .{} }",
            .needle = "at least one stage",
        },
        .{
            .src = ".{ .max_revisions = 99, .stages = .{ .{ .id = \"a\", .kind = .check } } }",
            .needle = "exceeds limit",
        },
        .{
            .src = ".{ .entry = \"missing\", .stages = .{ .{ .id = \"a\", .kind = .check } } }",
            .needle = "entry stage",
        },
        .{
            .src = ".{ .stages = .{ .{ .id = \"a\", .kind = .check, .on_ok = \"nope\" } } }",
            .needle = "unknown on_ok",
        },
        .{
            .src = ".{ .stages = .{ .{ .id = \"a\", .kind = .check }, .{ .id = \"a\", .kind = .check } } }",
            .needle = "duplicate stage id",
        },
        .{
            .src = ".{ .stages = .{ .{ .id = \"a\", .kind = .agent, .task = \"hi\" } } }",
            .needle = "requires 'role'",
        },
        .{
            .src = ".{ .stages = .{ .{ .id = \"a\", .kind = .gate } } }",
            .needle = "requires non-empty 'question'",
        },
        .{
            .src = ".{ .stages = .{ .{ .id = \"a\", .kind = .parallel } } }",
            .needle = "at least one branch",
        },
        .{
            .src = ".{ .stages = .{ .{ .id = \"done\", .kind = .check } } }",
            .needle = "reserved",
        },
    };

    for (bad_cases) |case| {
        var res = try parse_and_compile(gpa, case.src, "bad.zon");
        defer res.deinit(gpa);
        switch (res) {
            .ok => return error.TestUnexpectedResult,
            .invalid => |msg| {
                try testing.expect(std.mem.find(u8, msg, case.needle) != null);
            },
        }
    }
}

fn oom_probe(gpa: Allocator) error{OutOfMemory}!void {
    const src =
        \\.{
        \\    .name = "oom",
        \\    .stages = .{
        \\        .{ .id = "a", .kind = .agent, .role = .code, .task = "do {task}", .on_ok = "b" },
        \\        .{ .id = "b", .kind = .check, .of = "a", .on_ok = "done", .on_fail = "a" },
        \\    },
        \\}
    ;
    var res = try parse_and_compile(gpa, src, "oom.zon");
    defer res.deinit(gpa);
}

test "zon_workflow: handles allocation failures without leaking" {
    try testing.checkAllAllocationFailures(testing.allocator, oom_probe, .{});
}
