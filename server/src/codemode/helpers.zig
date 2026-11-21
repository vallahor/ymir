//! The codemode helpers: the global functions a script calls next to `tools.NAME`. Each helper
//! has one entry in SPECS: its named fields (null: positional arguments), its usage line and
//! what it returns. The static check reads the fields; the native helpers below check the same
//! fields when they run, so both refuse the same ones. Each native helper is a built-in of the
//! evaluator, bound in `setup` as the tools and the file helpers are.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const meta = @import("../lua/meta.zig");
const json = @import("../lua/json.zig");
const catalog_module = @import("catalog.zig");
const file_helpers = @import("file_helpers.zig");
const check_items = @import("check_items.zig");
const tool_fields = @import("tool_fields.zig");
const checks_config = @import("checks_config.zig");
const test_report = @import("test_report.zig");
const DefKind = @import("../scout/finder.zig").DefKind;

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const LuaFailure = value.Error;
const NIL = value.NIL;

pub const Helper = enum {
    // data
    pick,
    lines,
    read_lines,
    around,
    region,
    outline,
    refs,
    where,
    read_all,
    read_json,
    jsonl,
    fmt,
    signature,
    contract,
    replace_all,
    edit_files,
    // processes and checks
    check,
    tests,
    gate,
    steps,
    tail,
    wait_for,
    procs,
    headless,
    stacks,
    // the repository and the project's knowledge
    git,
    git_data,
    search,
    lessons,
    lesson,
    // flow
    await,
    outcome,
    // coordination (the Coordination interface)
    wait,
    start,
    plan,
    close,
    review,
    msg,
    query,
    me,
    parent,
    children,
    siblings,
    db,
    transcript,
    claim,
    worker,
    done,
    decide,
    decisions,
    ask_user,
    consult,
};

/// The coordination helpers: each calls `Coordination.call`.
pub const COORDINATION = [_]Helper{ .wait, .start, .plan, .close, .review, .msg, .query, .me, .parent, .children, .siblings, .db, .transcript, .claim, .worker, .done, .decide, .decisions, .ask_user, .consult };

pub fn is_coordination(helper: Helper) bool {
    for (COORDINATION) |c| {
        if (c == helper) return true;
    }
    return false;
}

pub const Spec = struct {
    /// The named fields of the argument table; null: the helper takes positional arguments.
    fields: ?[]const []const u8,
    usage: []const u8,
    returns: []const u8,
};

/// The fields of git and git_data.
const GIT_FIELDS = [_][]const u8{ "base", "rev", "range", "show", "from", "dir", "paths", "names", "hunks", "log", "files", "context", "blame", "audit", "symbols" };

/// claim's usage, also its error for an argument that names no paths.
pub const CLAIM_USAGE = "claim{paths={\"src/a.odin\"}}";

pub const PICK_USAGE = "pick(r, {\"path\",\"line\"}, max?): r is a structured result, a list of item tables or one record";

pub const SPECS = std.EnumArray(Helper, Spec).init(.{
    .pick = .{ .fields = null, .usage = PICK_USAGE, .returns = "{items, shown, text, total?, truncated}" },
    .lines = .{ .fields = null, .usage = "lines(path or text): for line, n in lines(p) do ... end", .returns = "an iterator of (line, n)" },
    .read_lines = .{ .fields = &.{ "path", "lines" }, .usage = "read_lines{path=\"src/a.c\", lines={12, \"40-45\"}}", .returns = "{path, items={{line, text}}, total, missing, text}" },
    .around = .{ .fields = &.{ "path", "pattern", "before", "after", "max" }, .usage = "around{path=\"src/a.odin\", pattern=[=[name]=], before=3, after=12, max=20}", .returns = "the lines around each match as text" },
    .region = .{ .fields = &.{ "path", "line" }, .usage = "region{path=\"src/a.odin\", line=120}", .returns = "the definition around the line" },
    .outline = .{ .fields = &.{ "path", "kinds" }, .usage = "outline{path=\"src/a.odin\"}", .returns = "the definitions of the file" },
    .refs = .{ .fields = &.{ "name", "path" }, .usage = "refs{name=\"old_name\", path=\"src\"}", .returns = "{items, text, source, by_file, summary}" },
    .where = .{ .fields = &.{ "text", "path", "glob", "max" }, .usage = "where{text=\"no such file\", path=\"src\"}", .returns = "{items, outside, text}" },
    .read_all = .{ .fields = null, .usage = "read_all(path)", .returns = "the file's exact bytes" },
    .read_json = .{ .fields = null, .usage = "read_json(path)", .returns = "the file's JSON value" },
    .jsonl = .{ .fields = null, .usage = "jsonl(path): for v in jsonl(p) do ... end", .returns = "an iterator of the JSON value of each line that is not blank" },
    .fmt = .{ .fields = null, .usage = "fmt(format, ...)", .returns = "string.format of the values" },
    .signature = .{ .fields = null, .usage = "signature(name): a tool or helper name", .returns = "its call form as text" },
    .contract = .{ .fields = null, .usage = "contract(name): a tool or helper name", .returns = "{name, fields, required, usage, returns}" },
    .replace_all = .{ .fields = null, .usage = "replace_all{find, with, glob or paths, regex?, expect?, dry?, kinds?}", .returns = "{files, changes, text}" },
    .edit_files = .{ .fields = null, .usage = "edit_files{paths or glob, steps, expect?, dry?}", .returns = "{files, changes, text}" },
    .check = .{ .fields = &.{"paths"}, .usage = "check{paths={\"src/a.zig\"}}", .returns = "ok, text, items" },
    .tests = .{ .fields = &.{ "packages", "names", "seconds" }, .usage = "tests{packages?, names?, seconds?}", .returns = "{ok, passed, failed, failures, log, text}" },
    .gate = .{ .fields = &.{"seconds"}, .usage = "gate{seconds?}", .returns = "{ok, text}" },
    .steps = .{ .fields = null, .usage = "steps{{\"build\", \"make\"}, {\"test\", \"make test\", seconds=600}, \"make lint\", seconds=N}", .returns = "{ok, failed?, not_run, steps={{name, command, ok, exit, tail}}, text}" },
    .tail = .{ .fields = &.{ "path", "n", "match", "regex" }, .usage = "tail{path=\"run.log\", n=30, match=\"ERROR\"}", .returns = "{items={{line, text}}, text, total?}" },
    .wait_for = .{ .fields = &.{ "path", "command", "pid", "match", "seconds", "every", "regex", "job", "fail", "progress", "idle_seconds", "max_seconds" }, .usage = "wait_for{path=\"/tmp/run.log\", match=\"EXIT\"}", .returns = "{found, line?, reason, seconds, tail, text}" },
    .procs = .{ .fields = &.{ "match", "regex" }, .usage = "procs{match=\"X\"}", .returns = "{items={{pid, ppid, etime, rss_kb, command}}, text}" },
    .headless = .{ .fields = &.{ "scripts", "seconds" }, .usage = "headless{scripts?, seconds?}", .returns = "{ok, passed, failed, failures, log, text}" },
    .stacks = .{ .fields = &.{"pid"}, .usage = "stacks{pid=N}", .returns = "the stack of a running process this agent started, as text" },
    .git = .{ .fields = &GIT_FIELDS, .usage = "git{base?, rev?, range?, paths?, names?, log?, show=\"REV:PATH\", blame={path,from?,to?}}", .returns = "the git output as text" },
    .git_data = .{ .fields = &GIT_FIELDS, .usage = "git_data{the fields of git}", .returns = "{text, command}" },
    .search = .{ .fields = &.{ "query", "q", "text", "in", "limit", "k", "n" }, .usage = "search{query, in?, limit?}", .returns = "{items, text}" },
    .lessons = .{ .fields = &.{ "about", "query", "q", "text", "file", "path", "symbol", "since", "topic", "limit", "id", "full", "items" }, .usage = "lessons{about?, file?, symbol?, topic?, limit?}", .returns = "the lessons as text" },
    .lesson = .{ .fields = &.{ "id", "topic", "title", "symptom", "problem", "cause", "fix", "rule", "cites", "files", "paths", "body", "verified" }, .usage = "lesson{topic, title?, symptom, cause, fix, cites?}", .returns = "the saved lesson as text" },
    .await = .{ .fields = null, .usage = "await(v)", .returns = "v, or the value of v() when v is a function" },
    .outcome = .{ .fields = null, .usage = "outcome()", .returns = "the details of the last call, null without details, nil before any call" },
    .wait = .{ .fields = &.{ "ids", "mail", "seconds", "call", "timeout" }, .usage = "wait{ids?, mail?, seconds?}", .returns = "the runs or mail that ended the wait" },
    .start = .{ .fields = &.{ "task", "step", "of", "scout", "scout_skip", "plan", "name", "model", "effort", "worktree", "lessons" }, .usage = "start{task, step?, of?, scout or scout_skip}", .returns = "{run, text}" },
    .plan = .{ .fields = &.{ "title", "summary", "steps", "plan", "step", "state", "brief" }, .usage = "plan{title, steps} or plan{step=N, state?, brief?}", .returns = "{plan, text}" },
    .close = .{ .fields = &.{ "step", "checks", "brief", "plan" }, .usage = "close{step, checks}", .returns = "{text}" },
    .review = .{ .fields = &.{ "verdict", "text", "step", "plan" }, .usage = "review{verdict, text, step?}", .returns = "{text}" },
    .msg = .{ .fields = &.{ "to", "text", "call", "reply", "urgent" }, .usage = "msg{to?, text, call?, reply?, urgent?}", .returns = "{id, state}" },
    .query = .{ .fields = &.{ "from", "where", "select", "order", "limit", "count", "group", "of" }, .usage = "query{from, where?, select?, limit?}", .returns = "{rows, count, more, text}" },
    .me = .{ .fields = &.{}, .usage = "me()", .returns = "this run" },
    .parent = .{ .fields = &.{}, .usage = "parent()", .returns = "the parent run" },
    .children = .{ .fields = &.{}, .usage = "children()", .returns = "the child runs" },
    .siblings = .{ .fields = &.{}, .usage = "siblings()", .returns = "the sibling runs" },
    .db = .{ .fields = &.{ "name", "sql", "args", "limit", "schema" }, .usage = "db{name?, sql}", .returns = "{rows, columns, text}" },
    .transcript = .{ .fields = &.{ "id", "role", "tool", "grep", "from", "last", "limit" }, .usage = "transcript{id}", .returns = "{messages, text}" },
    .claim = .{ .fields = &.{ "paths", "priority" }, .usage = CLAIM_USAGE, .returns = "true; a busy path raises" },
    .worker = .{ .fields = &.{ "id", "cancel", "model", "effort", "brief" }, .usage = "worker{id, cancel?|model?|brief?}", .returns = "{id, state, text}" },
    .done = .{ .fields = &.{ "status", "summary", "text", "checks", "issues", "not_checked" }, .usage = "done{status=\"pass\"|\"issues\"|\"blocked\", summary, checks?, issues?, not_checked?}", .returns = "{status, summary, checks, issues, not_checked, line, text}" },
    .decide = .{ .fields = &.{ "what", "why", "evidence", "result", "step", "plan", "id" }, .usage = "decide{what, why, evidence, result?, step?} or decide{id, result}", .returns = "{plan, decision, text}" },
    .decisions = .{ .fields = &.{ "query", "limit", "id", "offset" }, .usage = "decisions{query?, limit?}", .returns = "the user's earlier answers as text" },
    .ask_user = .{ .fields = &.{"questions"}, .usage = "ask_user{questions={{question, options or kind}}}", .returns = "the user's answers as text" },
    .consult = .{ .fields = &.{ "question", "handoff", "context", "model" }, .usage = "consult{question, handoff?, context?, model?}", .returns = "the consultant's answer as text" },
});

/// The helper of a global name; null: no helper.
pub fn helper_of(name: []const u8) ?Helper {
    return std.meta.stringToEnum(Helper, name);
}

/// The coordination calls of a server: the run, plan, mail and claim helpers. A run without
/// one (no project coordination) raises "not available in this server yet" for each helper.
pub const Coordination = struct {
    context: *anyopaque,
    /// `stop` is the codemode run's stop: a call that waits (wait{}) ends when it is set.
    call: *const fn (context: *anyopaque, arena: Allocator, helper: Helper, args_json: []const u8, stop: *const std.atomic.Value(bool)) Allocator.Error!catalog_module.Result,
};

// ---- the native helpers

/// The items pick keeps when no max is given.
const PICK_MAX: i64 = 200;
/// The most lines one read_lines call gives.
const READ_LINES_MAX: i64 = 400;
/// The longest wait of wait_for, in seconds.
const WAIT_S_MAX: i64 = 3600;
/// The most processes procs gives.
const PROCS_MAX: usize = 2000;
/// The most lines tail gives.
const TAIL_MAX: i64 = 2000;
/// The output lines steps keeps of each step.
const STEP_TAIL_LINES: usize = 20;
/// The lines of a failed step's tail in the steps text.
const STEP_DETAIL_LINES: usize = 15;
/// The default time limit of a tests{} run without one, in seconds.
const TESTS_TIMEOUT_S: i64 = 1800;
/// The default time limit of a headless{} run without one, in seconds.
const HEADLESS_TIMEOUT_S: i64 = 900;
/// The bytes of a failure's message and log excerpt in a tests{} result.
const EXCERPT_BYTES_MAX: usize = 1200;

/// The most named fields of one helper.
const FIELDS_MAX = 16;

comptime {
    for (std.enums.values(Helper)) |helper| {
        if (SPECS.get(helper).fields) |fields| assert(fields.len <= FIELDS_MAX);
    }
}

/// The named fields of each helper and `expect`, the field of every call, for one lookup.
const FIELD_SETS = blk: {
    @setEvalBranchQuota(20_000);
    var sets = std.EnumArray(Helper, std.StaticStringMap(void)).initUndefined();
    for (std.enums.values(Helper)) |helper| {
        const fields = SPECS.get(helper).fields orelse &.{};
        var pairs: [fields.len + 1]struct { []const u8 } = undefined;
        pairs[0] = .{"expect"};
        for (fields, 1..) |field, position| pairs[position] = .{field};
        sets.set(helper, .initComptime(pairs));
    }
    const final = sets;
    break :blk final;
};

/// A key the named argument table of the helper may hold: one of its fields, or `expect`.
pub fn is_field(helper: Helper, key: []const u8) bool {
    return FIELD_SETS.get(helper).has(key);
}

/// A key the helper takes as one of its fields when that field is not given: cwd= is dir= of
/// git and git_data.
pub fn is_alias(helper: Helper, key: []const u8) bool {
    return switch (helper) {
        .git, .git_data => std.mem.eql(u8, key, "cwd"),
        else => false,
    };
}

/// The fields of a helper as text, "path, lines".
const FIELD_TEXT = blk: {
    var texts = std.EnumArray(Helper, []const u8).initFill("");
    for (std.enums.values(Helper)) |helper| {
        const fields = SPECS.get(helper).fields orelse continue;
        var text: []const u8 = "";
        for (fields, 0..) |field, i| text = text ++ (if (i > 0) ", " else "") ++ field;
        texts.set(helper, text);
    }
    const final = texts;
    break :blk final;
};

/// The read of a file's exact bytes, as read_all makes it.
pub const ReadFile = *const fn (ev: *Eval, path: []const u8) LuaFailure!file_helpers.Read;

/// What the native helpers reach: the script's tools table, the catalog's tools, the read of a
/// file's exact bytes and re.find. One per run, in the run arena; each helper holds it as its
/// built-in state.
const Context = struct {
    tools: TableId,
    catalog: []const catalog_module.Tool,
    read_file: ReadFile,
    re_find: Value,
    checks: checks_config.Config,
};

/// The native function of each helper; null: the helper is bound elsewhere (the file helpers,
/// outcome and fmt by the codemode run and the string library, the coordination helpers by the
/// Coordination interface).
const NATIVES = std.EnumArray(Helper, ?value.Builtin).init(.{
    .pick = lua_pick,
    .lines = lua_lines,
    .read_lines = lua_read_lines,
    .around = lua_around,
    .region = lua_region,
    .outline = lua_outline,
    .refs = lua_refs,
    .where = lua_where,
    .read_all = null,
    .read_json = lua_read_json,
    .jsonl = lua_jsonl,
    .fmt = null,
    .signature = lua_signature,
    .contract = lua_contract,
    .replace_all = null,
    .edit_files = null,
    .check = lua_check,
    .tests = lua_tests,
    .gate = lua_by_tool,
    .steps = lua_steps,
    .tail = lua_tail,
    .wait_for = lua_wait_for,
    .procs = lua_procs,
    .headless = lua_headless,
    .stacks = lua_stacks,
    .git = lua_git,
    .git_data = lua_git,
    .search = lua_search,
    .lessons = lua_lessons,
    .lesson = lua_lesson,
    .await = lua_await,
    .outcome = null,
    .wait = null,
    .start = null,
    .plan = null,
    .close = null,
    .review = null,
    .msg = null,
    .query = null,
    .me = null,
    .parent = null,
    .children = null,
    .siblings = null,
    .db = null,
    .transcript = null,
    .claim = null,
    .worker = null,
    .done = null,
    .decide = null,
    .decisions = null,
    .ask_user = null,
    .consult = null,
});

/// Binds the native helpers as globals over `tools` (the script's tools table), then sets
/// `tools.NAME` to the global helper of each helper name that no catalog tool has. Call it after
/// the other helpers are bound.
pub fn setup(ev: *Eval, tools: TableId, catalog_tools: []const catalog_module.Tool, read_file: ReadFile, with_catalog: bool, checks: checks_config.Config) LuaFailure!void {
    const context = try ev.arena.create(Context);
    const re = value.raw_get_str(&ev.o, ev.globals, "re");
    context.* = .{
        .tools = tools,
        .catalog = catalog_tools,
        .read_file = read_file,
        .re_find = if (re.kind == .table) value.raw_get_str(&ev.o, re.u.t, "find") else NIL,
        .checks = checks,
    };
    for (std.enums.values(Helper)) |helper| {
        const native = NATIVES.get(helper) orelse continue;
        const f = try lib.builtin(ev, @tagName(helper), native);
        const index = @backingInt(f.u.func);
        const vals = try ev.arena.alloc(Value, 1);
        vals[0] = value.int_value(@backingInt(helper));
        ev.o.funcs.items(.vals)[index] = vals;
        ev.o.funcs.items(.state)[index] = context;
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, @tagName(helper), f);
    }
    for (std.enums.values(Helper)) |helper| {
        const name = @tagName(helper);
        if (value.raw_get_str(&ev.o, tools, name).kind != .nil) continue;
        const global = value.raw_get_str(&ev.o, ev.globals, name);
        if (global.kind == .function) try value.raw_set_str(&ev.o, ev.arena, tools, name, global);
    }
    try catalog_globals(ev, catalog_tools, with_catalog);
}

/// ALL_TOOLS: the names of the tools a script may call, in catalog order. TOOL_CATALOG (when
/// `with_catalog`: the script names it): one table per catalog tool, {name, description, schema,
/// nested, reason, strict, fields}, its schema decoded once for the run.
fn catalog_globals(ev: *Eval, catalog_tools: []const catalog_module.Tool, with_catalog: bool) LuaFailure!void {
    const all = try new_list(ev);
    var n: i64 = 0;
    for (catalog_tools) |t| {
        if (t.nested_refusal != null) continue;
        n += 1;
        try set_at(ev, all, n, try value.str_copy(&ev.o, ev.arena, t.name));
    }
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "ALL_TOOLS", value.table_value(all));
    if (!with_catalog) return;
    const list = try new_list(ev);
    for (catalog_tools, 1..) |t, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "name", t.name);
        try put_text(ev, row, "description", t.description);
        const schema_json = try value.str_copy(&ev.o, ev.arena, t.schema_json);
        const schema = switch (try json.decode_text(ev, schema_json, schema_json.n)) {
            .ok => |v| v,
            .err => NIL,
        };
        try put(ev, row, "schema", schema);
        try put(ev, row, "nested", bool_value(t.nested_refusal == null));
        try put_text(ev, row, "reason", t.nested_refusal orelse "");
        try put(ev, row, "strict", bool_value(t.strict));
        try put(ev, row, "fields", bool_value(t.fields.len > 0));
        try set_at(ev, list, @intCast(i), value.table_value(row));
    }
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "TOOL_CATALOG", value.table_value(list));
}

/// read_all's error for a path that is the last line of a tools.bash result.
/// A path argument as an error shows it: the text, or "nil" or the type of a value that is
/// no string.
pub fn path_shown(ev: *const Eval, v: Value) []const u8 {
    return switch (v.kind) {
        .string => value.as_str(&ev.o, v),
        else => value.type_name(v),
    };
}

pub fn exit_line_text(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "read_all({s}): this is the last line of a tools.bash result (its exit and time), not a path: skip lines that start with \"[exit \"", .{path});
}

/// The table of named arguments of a helper: every key is one of its fields (or expect). A key that
/// is a typo of a field not given is taken as that field (pth as path), in a copy; the other
/// keys are the problems of one error, as the field check of a tool call names them.
pub fn check_named(ev: *Eval, helper: Helper, t: Value, from_lua: bool) LuaFailure!TableId {
    const fields = SPECS.get(helper).fields.?;
    if (!is_table(ev, t)) return fail_at(ev, from_lua, "{s}{{...}}: give a table with fields {s}", .{ @tagName(helper), FIELD_TEXT.get(helper) });
    var unknown: [FIELDS_MAX][]const u8 = undefined;
    var unknown_count: usize = 0;
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) {
            return fail_at(ev, from_lua, "{s}: every argument needs a name, as in {{{s}=...}}; fields: {s}", .{ @tagName(helper), fields[0], FIELD_TEXT.get(helper) });
        }
        const k = value.as_str(&ev.o, next.k);
        if (is_field(helper, k)) continue;
        if (unknown_count == FIELDS_MAX) return fail_at(ev, from_lua, "{s}: more than {d} unknown fields; fields: {s}", .{ @tagName(helper), FIELDS_MAX, FIELD_TEXT.get(helper) });
        unknown[unknown_count] = try ev.arena.dupe(u8, k);
        unknown_count += 1;
    }
    if (unknown_count == 0) return t.u.t;
    std.mem.sort([]const u8, unknown[0..unknown_count], {}, text_less);
    var taken: [FIELDS_MAX]struct { key: []const u8, field: []const u8 } = undefined;
    var taken_count: usize = 0;
    var problems: std.ArrayList([]const u8) = .empty;
    for (unknown[0..unknown_count]) |k| {
        const field = tool_fields.typo_of(k, fields, &.{}, true);
        const given = field.len > 0 and (get(ev, t.u.t, field).kind != .nil or for (taken[0..taken_count]) |x| {
            if (std.mem.eql(u8, x.field, field)) break true;
        } else false);
        if (field.len > 0 and !given) {
            taken[taken_count] = .{ .key = k, .field = field };
            taken_count += 1;
        } else if (field.len > 0) {
            try problems.append(ev.arena, try std.fmt.allocPrint(ev.arena, "unknown field {s} (did you mean {s}? it is given too)", .{ k, field }));
        } else {
            try problems.append(ev.arena, try std.fmt.allocPrint(ev.arena, "unknown field {s}", .{k}));
        }
    }
    if (problems.items.len > 0) return fail_at(ev, from_lua, "{s}: {s}; fields: {s}", .{ @tagName(helper), try std.mem.join(ev.arena, "; ", problems.items), FIELD_TEXT.get(helper) });
    const copy = try new_table(ev);
    key = NIL;
    while (value.table_next(&ev.o, t.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        const k = value.as_str(&ev.o, next.k);
        const name_of = for (taken[0..taken_count]) |x| {
            if (std.mem.eql(u8, x.key, k)) break x.field;
        } else k;
        try put(ev, copy, name_of, next.v);
    }
    return copy;
}

/// A helper's error: at the line of the Lua call (from_lua), as error(msg, 2) does, else
/// without a position.
fn fail_at(ev: *Eval, from_lua: bool, comptime format: []const u8, args: anytype) LuaFailure {
    const msg = try std.fmt.allocPrint(ev.arena, format, args);
    return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
}

/// The named argument table of a coordination helper, as it goes to the Coordination
/// interface: without the call options (expect, always), then through `check_named`. A value
/// that is no table, and claim's list of paths, go as they are.
pub fn coordination_fields(ev: *Eval, helper: Helper, given: Value) LuaFailure!Value {
    assert(is_coordination(helper));
    if (!is_table(ev, given)) return given;
    if (helper == .claim and at(ev, given.u.t, 1).kind != .nil) return given;
    const copy = try new_table(ev);
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, given.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind == .string and tool_fields.is_option(value.as_str(&ev.o, next.k))) continue;
        try value.raw_set(&ev.o, ev.arena, copy, next.k, next.v);
    }
    return value.table_value(try check_named(ev, helper, value.table_value(copy), true));
}

/// One call of a native helper.
const Call = struct {
    ev: *Eval,
    context: *Context,
    helper: Helper,
    /// Lua code called the helper: an error names the line of that call, as error(msg, 2) does.
    /// Called by pcall or another built-in, the error has no position.
    from_lua: bool,

    fn of(ev: *Eval, f: FuncId) Call {
        const index = @backingInt(f);
        const state = ev.o.funcs.items(.state)[index].?;
        const tag: i64 = ev.o.funcs.items(.vals)[index][0].u.i;
        return .{
            .ev = ev,
            .context = @ptrCast(@alignCast(state)),
            .helper = @fromBackingInt(@as(@typeInfo(Helper).@"enum".tag_type, @intCast(tag))),
            .from_lua = ev.builtin_lua,
        };
    }

    fn name(c: Call) []const u8 {
        return @tagName(c.helper);
    }

    fn fail(c: Call, msg: []const u8) LuaFailure {
        return if (c.from_lua) eval.throw_at_caller(c.ev, msg) else eval.throw(c.ev, msg);
    }

    fn failf(c: Call, comptime format: []const u8, args: anytype) LuaFailure {
        return c.fail(try std.fmt.allocPrint(c.ev.arena, format, args));
    }

    /// A catalog tool of that name.
    fn has_tool(c: Call, tool_name: []const u8) bool {
        for (c.context.catalog) |t| {
            if (std.mem.eql(u8, t.name, tool_name)) return true;
        }
        return false;
    }

    /// The catalog tool of a check helper (check, tests, gate, headless), or the error that this
    /// server has none. tools.NAME of a helper is the helper itself, so only the catalog counts.
    fn tool_for(c: Call) LuaFailure!void {
        if (!c.has_tool(c.name())) return c.failf("{s}: not available in this server yet (no {s} tool)", .{ c.name(), c.name() });
    }

    /// tools.NAME(args) or, structured, tools.NAME(args, {structured=true, expect="any"}): the
    /// first value.
    fn call_tool(c: Call, tool_name: []const u8, args: Value, structured: bool) LuaFailure!Value {
        const ev = c.ev;
        const f = get(ev, c.context.tools, tool_name);
        if (f.kind == .nil) return c.failf("{s}: not available in this server yet (no {s} tool)", .{ c.name(), tool_name });
        var argv: [2]Value = .{ args, NIL };
        var count: usize = 1;
        if (structured) {
            const options = try new_table(ev);
            try put(ev, options, "structured", value.TRUE);
            try put_text(ev, options, "expect", "any");
            argv[1] = value.table_value(options);
            count = 2;
        }
        const r = try eval.call_value(ev, f, argv[0..count]);
        return if (r.len > 0) r[0] else NIL;
    }

    /// The table of named arguments: every key is a field of the helper (or expect), as
    /// `check_named` checks it.
    fn named(c: Call, t: Value) LuaFailure!TableId {
        return check_named(c.ev, c.helper, t, c.from_lua);
    }

    fn required(c: Call, t: TableId, field: []const u8) LuaFailure!Value {
        const v = get(c.ev, t, field);
        if (v.kind == .nil) return c.failf("{s}: {s} is required; fields: {s}", .{ c.name(), field, FIELD_TEXT.get(c.helper) });
        return v;
    }

    /// The exact bytes of a file; an error names the helper and the path.
    fn whole(c: Call, path_value: Value) LuaFailure![]const u8 {
        const ev = c.ev;
        if (path_value.kind != .string or path_value.n == 0) return switch (c.helper) {
            .lines, .jsonl => c.failf("{s}: a path string is required", .{c.name()}),
            else => c.failf("{s}({s}): a path string is required", .{ c.name(), path_shown(ev, path_value) }),
        };
        const path = try ev.arena.dupe(u8, value.as_str(&ev.o, path_value));
        if (std.mem.startsWith(u8, path, "[exit ")) return c.fail(try exit_line_text(ev.arena, path));
        const read = try c.context.read_file(ev, path);
        if (read.binary) return c.failf("{s}({s}): is a binary file", .{ c.name(), path });
        if (read.err.len > 0) return c.failf("{s}({s}): {s}", .{ c.name(), path, read.err });
        return read.content;
    }
};

// ---- value access. A string's bytes live until the next append to the byte store (each new
// string and each new string key): the helpers copy a text they keep past such an append.

fn get(ev: *Eval, t: TableId, key: []const u8) Value {
    return value.raw_get_str(&ev.o, t, key);
}

fn put(ev: *Eval, t: TableId, key: []const u8, v: Value) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, t, key, v);
}

fn put_text(ev: *Eval, t: TableId, key: []const u8, text: []const u8) LuaFailure!void {
    const v = try value.str_copy(&ev.o, ev.arena, text);
    try value.raw_set_str(&ev.o, ev.arena, t, key, v);
}

fn at(ev: *Eval, t: TableId, i: i64) Value {
    return value.raw_get(&ev.o, t, value.int_value(i));
}

fn set_at(ev: *Eval, t: TableId, i: i64, v: Value) LuaFailure!void {
    try value.raw_set(&ev.o, ev.arena, t, value.int_value(i), v);
}

fn new_table(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .none);
}

/// A list that json.encode writes as an array, also when it is empty.
fn new_list(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .array);
}

/// A result whose tostring, and whose value as the script's result, is its `text` field; its
/// methods are the string functions, so r:match(p) reads the text.
pub fn text_result(ev: *Eval, t: TableId) Value {
    ev.o.tables.items(.meta)[@backingInt(t)] = .text;
    ev.o.tables.items(.mt)[@backingInt(t)] = ev.string_mt;
    return value.table_value(t);
}

fn is_table(ev: *const Eval, v: Value) bool {
    return v.kind == .table and v.u.t != ev.json_null;
}

fn either(a: Value, b: Value) Value {
    return if (value.truthy(a)) a else b;
}

/// t[key] with metatables: a structured result's outcome fields are read so.
fn get_field(ev: *Eval, t: Value, key: []const u8) LuaFailure!Value {
    if (t.kind != .table) return NIL;
    return eval.index_value(ev, t, try value.str_copy(&ev.o, ev.arena, key), null);
}

/// tostring(v), in the arena.
fn tostring(ev: *Eval, v: Value) LuaFailure![]const u8 {
    const s = try meta.tostring_meta(ev, v);
    return ev.arena.dupe(u8, value.as_str(&ev.o, s));
}

/// A value as pick and the errors show it: nil, null, JSON of a table, else tostring.
fn shown(ev: *Eval, v: Value) LuaFailure![]const u8 {
    if (v.kind == .nil) return "nil";
    if (v.kind == .table and v.u.t == ev.json_null) return "null";
    if (v.kind == .table) return ev.arena.dupe(u8, try json.encode(ev, &.{v}));
    return tostring(ev, v);
}

/// A string value's bytes, in the arena; "" for another value.
fn text_of(ev: *Eval, v: Value) Allocator.Error![]const u8 {
    if (v.kind != .string) return "";
    return ev.arena.dupe(u8, value.as_str(&ev.o, v));
}

/// s as one shell word.
fn quote(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, ch);
    }
    try out.append(arena, '\'');
    return out.items;
}

/// The lines of a text: a line end is \n or \r\n; a last line end starts no line.
const LineIter = struct {
    s: []const u8,
    pos: usize = 0,
    n: i64 = 0,

    const Range = struct { start: usize, end: usize };

    fn next_range(it: *LineIter) ?Range {
        if (it.pos >= it.s.len) return null;
        const start = it.pos;
        var end = it.s.len;
        if (std.mem.findScalar(u8, it.s[start..], '\n')) |e| {
            end = start + e;
            it.pos = end + 1;
        } else {
            it.pos = it.s.len;
        }
        if (end > start and it.s[end - 1] == '\r') end -= 1;
        it.n += 1;
        return .{ .start = start, .end = end };
    }

    fn next(it: *LineIter) ?[]const u8 {
        const r = it.next_range() orelse return null;
        return it.s[r.start..r.end];
    }
};

/// The last n lines of a text, joined by \n.
fn last_lines(arena: Allocator, s: []const u8, n: usize) Allocator.Error![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    var it: LineIter = .{ .s = s };
    while (it.next()) |line| try all.append(arena, line);
    const from = all.items.len -| n;
    return std.mem.join(arena, "\n", all.items[from..]);
}

fn all_digits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn has_text(s: []const u8) bool {
    for (s) |ch| {
        if (!std.ascii.isWhitespace(ch)) return true;
    }
    return false;
}

// ---- data

/// pick(r, fields, max): the named fields of each item of a result, a list or one record.
fn lua_pick(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const keep_usage = PICK_USAGE ++ "; give the fields to keep";
    const r = lib.arg(args, 0);
    if (r.kind != .table) return eval.throw(ev, PICK_USAGE);
    var fields: std.ArrayList([]const u8) = .empty;
    const given = lib.arg(args, 1);
    if (given.kind == .string) {
        try fields.append(ev.arena, try text_of(ev, given));
    } else {
        if (!is_table(ev, given) or at(ev, given.u.t, 1).kind == .nil) return eval.throw(ev, keep_usage);
        const count = value.raw_len(&ev.o, given.u.t);
        var i: i64 = 1;
        while (i <= count) : (i += 1) {
            const field = at(ev, given.u.t, i);
            if (field.kind == .nil) break;
            if (field.kind != .string) return eval.throw(ev, keep_usage);
            try fields.append(ev.arena, try text_of(ev, field));
        }
    }
    var max: i64 = PICK_MAX;
    const max_value = lib.arg(args, 2);
    if (max_value.kind != .nil) {
        if (max_value.kind != .int or max_value.u.i < 1) return eval.throw(ev, "pick: max is an integer from 1");
        max = max_value.u.i;
    }
    const items_value = get(ev, r.u.t, "items");
    const result = items_value.kind == .table;
    var all = r.u.t;
    var single = false;
    if (result) {
        all = items_value.u.t;
    } else {
        const first = value.table_next(&ev.o, r.u.t, NIL);
        const empty = first == null or first.?.k.kind == .nil;
        single = !empty and at(ev, r.u.t, 1).kind == .nil;
    }
    const n: i64 = if (single) 1 else value.raw_len(&ev.o, all);
    const items = try new_list(ev);
    var lines: std.ArrayList(u8) = .empty;
    const shown_count = @min(n, max);
    var i: i64 = 1;
    while (i <= shown_count) : (i += 1) {
        const item = if (single) r else at(ev, all, i);
        if (!is_table(ev, item)) return eval.throw(ev, try std.fmt.allocPrint(ev.arena, "{s}; item {d} is a {s}", .{ PICK_USAGE, i, type_word(ev, item) }));
        const kept = try new_table(ev);
        const path = get(ev, item.u.t, "path");
        const line = get(ev, item.u.t, "line");
        try put(ev, kept, "path", path);
        try put(ev, kept, "line", line);
        if (i > 1) try lines.append(ev.arena, '\n');
        var parts: u32 = 0;
        if (path.kind != .nil and line.kind != .nil) {
            try lines.print(ev.arena, "{s}:{s}", .{ try tostring(ev, path), try tostring(ev, line) });
            parts = 1;
        } else if (path.kind != .nil or line.kind != .nil) {
            try lines.appendSlice(ev.arena, try tostring(ev, if (path.kind != .nil) path else line));
            parts = 1;
        }
        for (fields.items) |field| {
            if (std.mem.eql(u8, field, "path") or std.mem.eql(u8, field, "line")) continue;
            const v = get(ev, item.u.t, field);
            try put(ev, kept, field, v);
            if (parts > 0) try lines.append(ev.arena, ' ');
            parts += 1;
            try lines.print(ev.arena, "{s}={s}", .{ field, try shown(ev, v) });
        }
        try set_at(ev, items, i, value.table_value(kept));
    }
    if (shown_count > 0) try pick_known(ev, if (single) r.u.t else all, single, shown_count, fields.items);
    var source_cut = false;
    if (result) {
        const more = get(ev, r.u.t, "more");
        const truncated = get(ev, r.u.t, "truncated");
        const partial = get(ev, r.u.t, "partial");
        source_cut = (truncated.kind == .bool and truncated.u.b) or (partial.kind == .bool and partial.u.b) or value.truthy(more);
    }
    if (n > max) {
        if (lines.items.len > 0) try lines.append(ev.arena, '\n');
        try lines.print(ev.arena, "[{d} more: max={d}]", .{ n - max, max });
    }
    const out = try new_table(ev);
    try put(ev, out, "items", value.table_value(items));
    try put(ev, out, "shown", value.int_value(@max(shown_count, 0)));
    try put_text(ev, out, "text", lines.items);
    try put(ev, out, "truncated", bool_value(source_cut or n > max));
    const total = if (result) get(ev, r.u.t, "total") else NIL;
    if (total.kind == .int or total.kind == .float) {
        try put(ev, out, "total", total);
    } else if (!source_cut) {
        try put(ev, out, "total", value.int_value(n));
    }
    if (result) {
        const path = get(ev, r.u.t, "path");
        if (path.kind == .string) try put(ev, out, "path", path);
    }
    return lib.ret1(ev, text_result(ev, out));
}

/// The fields pick keeps for every result kind, also when no item has them.
const PICK_KNOWN = [_][]const u8{ "after", "before", "col", "def", "depth", "kind", "label", "last", "line", "parent", "path", "signature", "source", "symbol", "symbol_kind", "text" };

/// "a number", "a string", "a boolean", "a function": the type of a value as an error names it.
fn type_word(ev: *const Eval, v: Value) []const u8 {
    if (v.kind == .table and v.u.t == ev.json_null) return "null";
    return value.type_name(v);
}

/// The keys of a pick item as text: 1..#t of a list, else its keys.
fn item_keys(ev: *Eval, t: TableId, keys: *std.ArrayList([]const u8)) LuaFailure!void {
    const n = value.raw_len(&ev.o, t);
    if (n > 0) {
        var i: i64 = 1;
        while (i <= n) : (i += 1) try keys.append(ev.arena, try std.fmt.allocPrint(ev.arena, "{d}", .{i}));
        return;
    }
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        try keys.append(ev.arena, try tostring(ev, next.k));
    }
}

/// A field that no shown item has and no result kind keeps is an error that lists the fields
/// the items have.
fn pick_known(ev: *Eval, all: TableId, single: bool, count: i64, fields: []const []const u8) LuaFailure!void {
    var keys: std.ArrayList([]const u8) = .empty;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const item = if (single) value.table_value(all) else at(ev, all, i);
        try item_keys(ev, item.u.t, &keys);
    }
    var missing: std.ArrayList([]const u8) = .empty;
    for (fields) |field| {
        if (contains(&PICK_KNOWN, field) or contains(keys.items, field)) continue;
        if (!contains(missing.items, field)) try missing.append(ev.arena, field);
    }
    if (missing.items.len == 0) return;
    var names: std.ArrayList([]const u8) = .empty;
    for (keys.items) |k| {
        if (!contains(names.items, k)) try names.append(ev.arena, k);
    }
    for (PICK_KNOWN) |k| {
        if (!contains(names.items, k)) try names.append(ev.arena, k);
    }
    std.mem.sort([]const u8, names.items, {}, text_less);
    return eval.throw(ev, try std.fmt.allocPrint(ev.arena, "pick: unknown field {s}; fields: {s}", .{ try std.mem.join(ev.arena, ", ", missing.items), try std.mem.join(ev.arena, ", ", names.items) }));
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, s)) return true;
    }
    return false;
}

/// lines(path or text): an iterator of (line, n).
fn lua_lines(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const x = lib.arg(args, 0);
    var content = x;
    if (x.kind != .string or std.mem.findScalar(u8, value.as_str(&ev.o, x), '\n') == null) {
        content = try value.str_copy(&ev.o, ev.arena, try c.whole(x));
    }
    const it = try lib.builtin(ev, "lines", lua_line_next);
    const vals = try ev.arena.alloc(Value, 3);
    vals[0] = content;
    vals[1] = value.int_value(0);
    vals[2] = value.int_value(0);
    ev.o.funcs.items(.vals)[@backingInt(it.u.func)] = vals;
    return lib.ret1(ev, it);
}

/// The next (line, n) of a lines iterator: its text, the position and the count in its values.
fn lua_line_next(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = args;
    const vals = ev.o.funcs.items(.vals)[@backingInt(f)];
    const content = vals[0];
    var it: LineIter = .{ .s = value.as_str(&ev.o, content), .pos = @intCast(vals[1].u.i), .n = vals[2].u.i };
    const r = it.next_range() orelse return lib.ret1(ev, NIL);
    vals[1] = value.int_value(@intCast(it.pos));
    vals[2] = value.int_value(it.n);
    // A part of a string in the store is not copied.
    const line = try value.str_copy(&ev.o, ev.arena, value.as_str(&ev.o, content)[r.start..r.end]);
    return lib.ret2(ev, line, value.int_value(it.n));
}

/// read_json(path): the file's JSON value.
fn lua_read_json(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const content = try c.whole(lib.arg(args, 0));
    const path = try text_of(ev, lib.arg(args, 0));
    if (content.len > file_helpers.READ_WHOLE_MAX) return c.failf("read_json({s}): {s}", .{ path, try file_helpers.over_whole(ev.arena, path, content.len) });
    const s = try value.str_copy(&ev.o, ev.arena, content);
    return switch (try json.decode_text(ev, s, s.n)) {
        .ok => |v| lib.ret1(ev, v),
        .err => |m| c.failf("read_json({s}): {s}", .{ path, m }),
    };
}

/// jsonl(path): a table of the JSON values of the lines that are not blank. A call gives the
/// next value; t[i] reads up to the i-th. The metatable holds the text, the position, the line
/// number, the count read and the path.
fn lua_jsonl(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const content = try c.whole(lib.arg(args, 0));
    const path = try text_of(ev, lib.arg(args, 0));
    const values = try new_table(ev);
    const mt = try new_table(ev);
    try put(ev, mt, "__call", try lib.builtin(ev, "jsonl", jsonl_call));
    try put(ev, mt, "__index", try lib.builtin(ev, "jsonl", jsonl_index));
    try put_text(ev, mt, "content", content);
    try put_text(ev, mt, "path", path);
    try put(ev, mt, "pos", value.int_value(0));
    try put(ev, mt, "n", value.int_value(0));
    try put(ev, mt, "count", value.int_value(0));
    ev.o.tables.items(.mt)[@backingInt(values)] = mt;
    return lib.ret1(ev, value.table_value(values));
}

/// The next JSON value of a jsonl table, nil past the last line.
fn jsonl_pull(ev: *Eval, mt: TableId, from_lua: bool) LuaFailure!Value {
    const content = get(ev, mt, "content");
    var it: LineIter = .{ .s = value.as_str(&ev.o, content), .pos = @intCast(get(ev, mt, "pos").u.i), .n = get(ev, mt, "n").u.i };
    // The lines of the text bound the loop.
    while (it.next_range()) |r| {
        if (!has_text(value.as_str(&ev.o, content)[r.start..r.end])) continue;
        try put(ev, mt, "pos", value.int_value(@intCast(it.pos)));
        try put(ev, mt, "n", value.int_value(it.n));
        const line = try value.str_copy(&ev.o, ev.arena, value.as_str(&ev.o, content)[r.start..r.end]);
        switch (try json.decode_text(ev, line, line.n)) {
            .ok => |v| return v,
            .err => {
                const path = try text_of(ev, get(ev, mt, "path"));
                const msg = try std.fmt.allocPrint(ev.arena, "jsonl({s}) line {d}: JSON decode failed", .{ path, it.n });
                return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
            },
        }
    }
    try put(ev, mt, "pos", value.int_value(@intCast(it.pos)));
    try put(ev, mt, "n", value.int_value(it.n));
    return NIL;
}

/// Keeps v as the next value of the jsonl table t.
fn jsonl_keep(ev: *Eval, t: TableId, mt: TableId, v: Value) LuaFailure!void {
    const count = get(ev, mt, "count").u.i + 1;
    try put(ev, mt, "count", value.int_value(count));
    try set_at(ev, t, count, v);
}

fn jsonl_call(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const from_lua = ev.builtin_lua;
    const t = lib.arg(args, 0);
    assert(t.kind == .table);
    const mt = meta.table_mt(ev, t.u.t);
    const v = try jsonl_pull(ev, mt, from_lua);
    if (v.kind != .nil) try jsonl_keep(ev, t.u.t, mt, v);
    return lib.ret1(ev, v);
}

fn jsonl_index(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const from_lua = ev.builtin_lua;
    const t = lib.arg(args, 0);
    const k = lib.arg(args, 1);
    assert(t.kind == .table);
    if (k.kind != .int) return lib.ret1(ev, NIL);
    const mt = meta.table_mt(ev, t.u.t);
    // Each pull reads a line or ends: the lines of the text bound the loop.
    while (get(ev, mt, "count").u.i < k.u.i) {
        const v = try jsonl_pull(ev, mt, from_lua);
        if (v.kind == .nil) return lib.ret1(ev, NIL);
        try jsonl_keep(ev, t.u.t, mt, v);
    }
    return lib.ret1(ev, value.raw_get(&ev.o, t.u.t, k));
}

/// The first and last line of one read_lines item: N, "N" or "A-B".
fn range_of(ev: *Eval, item: Value) ?[2]i64 {
    if (item.kind == .int) return .{ item.u.i, item.u.i };
    if (item.kind != .string) return null;
    const s = std.mem.trim(u8, value.as_str(&ev.o, item), &std.ascii.whitespace);
    if (all_digits(s)) {
        const n = std.fmt.parseInt(i64, s, 10) catch return null;
        return .{ n, n };
    }
    const dash = std.mem.findScalar(u8, s, '-') orelse return null;
    const a = std.mem.trim(u8, s[0..dash], &std.ascii.whitespace);
    const b = std.mem.trim(u8, s[dash + 1 ..], &std.ascii.whitespace);
    if (!all_digits(a) or !all_digits(b)) return null;
    return .{ std.fmt.parseInt(i64, a, 10) catch return null, std.fmt.parseInt(i64, b, 10) catch return null };
}

fn first_less(_: void, x: [2]i64, y: [2]i64) bool {
    return x[0] < y[0];
}

/// read_lines{path, lines}: {path, items={{line, text}}, total, missing, text}; the text has
/// the numbered lines, then the asked lines past the end.
fn lua_read_lines(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try c.named(lib.arg(args, 0));
    const path = get(ev, t, "path");
    if (path.kind != .string or path.n == 0) return c.fail(comptime SPECS.get(.read_lines).usage ++ ": path is a file");
    const want = try c.required(t, "lines");
    var ranges: std.ArrayList([2]i64) = .empty;
    if (want.kind == .table) {
        const count = value.raw_len(&ev.o, want.u.t);
        var i: i64 = 1;
        while (i <= count) : (i += 1) {
            const item = at(ev, want.u.t, i);
            if (item.kind == .nil) break;
            try ranges.append(ev.arena, try read_range(c, item));
        }
    } else {
        try ranges.append(ev.arena, try read_range(c, want));
    }
    std.mem.sort([2]i64, ranges.items, {}, first_less);
    var merged: std.ArrayList([2]i64) = .empty;
    for (ranges.items) |r| {
        if (merged.items.len > 0 and r[0] <= merged.items[merged.items.len - 1][1] + 1) {
            const last = &merged.items[merged.items.len - 1];
            last[1] = @max(last[1], r[1]);
        } else {
            try merged.append(ev.arena, r);
        }
    }
    var count: i64 = 0;
    for (merged.items) |r| count += r[1] - r[0] + 1;
    if (count > READ_LINES_MAX) return c.failf("read_lines: more than {d} lines; ask for fewer", .{READ_LINES_MAX});
    // The exact bytes once: the raw read gives the whole file.
    var all: std.ArrayList([]const u8) = .empty;
    var it: LineIter = .{ .s = try c.whole(path) };
    while (it.next()) |line| try all.append(ev.arena, line);
    const total: i64 = @intCast(all.items.len);
    const items = try new_list(ev);
    const missing = try new_list(ev);
    var out: std.ArrayList(u8) = .empty;
    var past: std.ArrayList(u8) = .empty;
    for (merged.items) |r| {
        var n = r[0];
        while (n <= r[1]) : (n += 1) {
            if (n <= total) {
                const line = all.items[@intCast(n - 1)];
                if (out.items.len > 0) try out.append(ev.arena, '\n');
                try out.print(ev.arena, "{d:>6}\t{s}", .{ @as(u64, @intCast(n)), line });
                const item = try new_table(ev);
                try put(ev, item, "line", value.int_value(n));
                try put_text(ev, item, "text", line);
                try set_at(ev, items, @intCast(value.raw_len(&ev.o, items) + 1), value.table_value(item));
            } else {
                if (past.items.len > 0) try past.appendSlice(ev.arena, ", ");
                try past.print(ev.arena, "{d}", .{n});
                try set_at(ev, missing, @intCast(value.raw_len(&ev.o, missing) + 1), value.int_value(n));
            }
        }
    }
    if (past.items.len > 0) {
        if (out.items.len > 0) try out.append(ev.arena, '\n');
        try out.print(ev.arena, "[past the end ({d} lines): {s}]", .{ total, past.items });
    }
    const result = try new_table(ev);
    try put(ev, result, "path", path);
    try put(ev, result, "items", value.table_value(items));
    try put(ev, result, "total", value.int_value(total));
    try put(ev, result, "missing", value.table_value(missing));
    try put_text(ev, result, "text", out.items);
    return lib.ret1(ev, text_result(ev, result));
}

fn read_range(c: Call, item: Value) LuaFailure![2]i64 {
    const r = range_of(c.ev, item) orelse return no_range(c, item);
    if (r[0] < 1 or r[1] < r[0]) return no_range(c, item);
    return r;
}

fn no_range(c: Call, item: Value) LuaFailure {
    return c.failf("read_lines: {s} is no line or range; lines={{12, \"40-45\"}}", .{try shown(c.ev, item)});
}

/// A count field of around: its value, or the default when it is nil.
fn count_field(c: Call, t: TableId, field: []const u8, default: i64) LuaFailure!i64 {
    const v = get(c.ev, t, field);
    if (v.kind == .nil) return default;
    if (v.kind == .int) return v.u.i;
    if (v.kind == .float) {
        if (value.float_int(v.u.f)) |n| return n;
    }
    return c.failf("around: {s} is a count of lines ({d})", .{ field, default });
}

const Window = struct { path: []const u8, first: i64, last: i64 };

/// around{path, pattern, before, after, max}: the lines around each grep match, a window per
/// group of near matches.
fn lua_around(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const usage = SPECS.get(.around).usage;
    const given = lib.arg(args, 0);
    if (!is_table(ev, given) or get(ev, given.u.t, "path").kind != .string or get(ev, given.u.t, "pattern").kind != .string) return c.fail(usage);
    const t = try c.named(given);
    const before = try count_field(c, t, "before", 3);
    const after = try count_field(c, t, "after", 12);
    const max = try count_field(c, t, "max", 20);
    const grep_args = try new_table(ev);
    try put(ev, grep_args, "pattern", get(ev, t, "pattern"));
    try put(ev, grep_args, "path", get(ev, t, "path"));
    try put(ev, grep_args, "limit", value.int_value(max));
    const found = try c.call_tool("grep", value.table_value(grep_args), true);
    if (!value.truthy(try get_field(ev, found, "ok"))) return c.failf("around: {s}", .{try tostring(ev, try get_field(ev, found, "text"))});
    const hits = try get_field(ev, found, "items");
    const count: i64 = if (hits.kind == .table) value.raw_len(&ev.o, hits.u.t) else 0;
    if (count == 0) return lib.ret1(ev, try get_field(ev, found, "text"));
    var windows: std.ArrayList(Window) = .empty;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const hit = at(ev, hits.u.t, i);
        const line = if (is_table(ev, hit)) get(ev, hit.u.t, "line") else NIL;
        const hit_path = if (is_table(ev, hit)) get(ev, hit.u.t, "path") else NIL;
        if (line.kind != .int or hit_path.kind != .string) return c.failf("around: grep match {d} has no path and line", .{i});
        const first = @max(line.u.i - before, 1);
        const last = line.u.i + after;
        const p = value.as_str(&ev.o, hit_path);
        if (windows.items.len > 0) {
            const w = &windows.items[windows.items.len - 1];
            if (std.mem.eql(u8, w.path, p) and first <= w.last + 1) {
                w.last = @max(w.last, last);
                continue;
            }
        }
        try windows.append(ev.arena, .{ .path = try ev.arena.dupe(u8, p), .first = first, .last = last });
    }
    var out: std.ArrayList(u8) = .empty;
    for (windows.items, 0..) |w, x| {
        const read_args = try new_table(ev);
        try put_text(ev, read_args, "path", w.path);
        try put(ev, read_args, "offset", value.int_value(w.first));
        try put(ev, read_args, "limit", value.int_value(w.last - w.first + 1));
        const part = try tostring(ev, try c.call_tool("read", value.table_value(read_args), false));
        if (x > 0) try out.appendSlice(ev.arena, "\n…\n");
        try out.appendSlice(ev.arena, part);
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, out.items));
}

// ---- code structure: region, outline, refs and where call the read and grep definition forms.

/// The kinds outline{kinds} takes at most.
const KINDS_MAX = @typeInfo(DefKind).@"enum".field_names.len;

/// The named arguments of a code structure helper; a value that is no table raises its usage.
fn structure_args(c: Call, given: Value) LuaFailure!TableId {
    if (!is_table(c.ev, given)) return c.fail(SPECS.get(c.helper).usage);
    return c.named(given);
}

/// A string field: its value, or the usage error when it is no string or empty.
fn text_field(c: Call, t: TableId, field: []const u8) LuaFailure!Value {
    const v = try c.required(t, field);
    if (v.kind != .string or v.n == 0) return c.failf("{s}: {s} is a string; {s}", .{ c.name(), field, SPECS.get(c.helper).usage });
    return v;
}

/// A tool's structured answer as the helper's result {text, items}; a failed call raises its text.
fn structure_answer(c: Call, found: Value) LuaFailure![]const Value {
    const ev = c.ev;
    if (!value.truthy(try get_field(ev, found, "ok"))) return c.failf("{s}: {s}", .{ c.name(), try tostring(ev, try get_field(ev, found, "text")) });
    const items = try get_field(ev, found, "items");
    return answer_of(c, try get_field(ev, found, "text"), if (items.kind == .table) items else value.table_value(try new_list(ev)));
}

fn answer_of(c: Call, text: Value, items: Value) LuaFailure![]const Value {
    const out = try new_table(c.ev);
    try put(c.ev, out, "text", text);
    try put(c.ev, out, "items", items);
    return lib.ret1(c.ev, text_result(c.ev, out));
}

/// region{path, line}: the definition that holds the line (read region=line).
fn lua_region(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try structure_args(c, lib.arg(args, 0));
    const path = try text_field(c, t, "path");
    const line = try c.required(t, "line");
    if (line.kind != .int or line.u.i < 1) return c.failf("region: line is a line number from 1; {s}", .{SPECS.get(.region).usage});
    const read_args = try new_table(ev);
    try put(ev, read_args, "path", path);
    try put(ev, read_args, "region", line);
    return structure_answer(c, try c.call_tool("read", value.table_value(read_args), true));
}

/// outline{path, kinds}: the definitions of a file or folder (read outline=true); kinds keeps
/// the definitions of those kinds.
fn lua_outline(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try structure_args(c, lib.arg(args, 0));
    const path = try text_field(c, t, "path");
    var kinds: std.EnumSet(DefKind) = .empty;
    const kinds_value = get(ev, t, "kinds");
    switch (kinds_value.kind) {
        .nil => {},
        .string => kinds.insert(try kind_of(c, kinds_value)),
        .table => {
            var i: i64 = 1;
            while (i <= KINDS_MAX + 1) : (i += 1) {
                const kind = at(ev, kinds_value.u.t, i);
                if (kind.kind == .nil) break;
                if (i > KINDS_MAX) return c.failf("outline: more than {d} kinds", .{KINDS_MAX});
                kinds.insert(try kind_of(c, kind));
            }
        },
        else => return c.fail("outline: kinds is a kind or a list of kinds, as in kinds={\"function\",\"method\"}"),
    }
    const read_args = try new_table(ev);
    try put(ev, read_args, "path", path);
    try put(ev, read_args, "outline", value.TRUE);
    const found = try c.call_tool("read", value.table_value(read_args), true);
    if (kinds.count() == 0) return structure_answer(c, found);
    if (!value.truthy(try get_field(ev, found, "ok"))) return c.failf("outline: {s}", .{try tostring(ev, try get_field(ev, found, "text"))});
    // The rows of the kinds asked for, grouped by file as a folder outline shows them.
    const items = try get_field(ev, found, "items");
    const kept = try new_list(ev);
    var text: std.ArrayList(u8) = .empty;
    var group: std.ArrayList(u8) = .empty;
    var group_path: []const u8 = "";
    var group_count: u32 = 0;
    var groups: u32 = 0;
    var kept_count: i64 = 0;
    const count: i64 = if (items.kind == .table) value.raw_len(&ev.o, items.u.t) else 0;
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const item = at(ev, items.u.t, i);
        if (!is_table(ev, item)) continue;
        const kind_text = try text_of(ev, get(ev, item.u.t, "kind"));
        const kind = std.meta.stringToEnum(DefKind, kind_text) orelse continue;
        if (!kinds.contains(kind)) continue;
        const item_path = try text_of(ev, get(ev, item.u.t, "path"));
        if (group_count > 0 and !std.mem.eql(u8, item_path, group_path)) {
            try write_group(ev.arena, &text, group_path, group_count, groups == 0, group.items);
            groups += 1;
            group.clearRetainingCapacity();
            group_count = 0;
        }
        group_path = item_path;
        group_count += 1;
        try group.print(ev.arena, "  {s}-{s},{s},{s}\n", .{
            try tostring(ev, get(ev, item.u.t, "first")), try tostring(ev, get(ev, item.u.t, "last")), kind_text, try text_of(ev, get(ev, item.u.t, "name")),
        });
        kept_count += 1;
        try set_at(ev, kept, kept_count, item);
    }
    if (group_count > 0) try write_group(ev.arena, &text, group_path, group_count, groups == 0, group.items);
    if (kept_count == 0) try text.print(ev.arena, "{s}: no definition of those kinds\n", .{try text_of(ev, path)});
    return answer_of(c, try value.str_copy(&ev.o, ev.arena, text.items), value.table_value(kept));
}

/// One file's rows as a folder outline shows them: only the first group has the field header.
fn write_group(arena: Allocator, text: *std.ArrayList(u8), path: []const u8, count: u32, first: bool, rows: []const u8) Allocator.Error!void {
    try text.print(arena, "\"{s}\"[{d}]{s}:\n{s}", .{ path, count, if (first) "{lines,kind,name}" else "", rows });
}

fn kind_of(c: Call, v: Value) LuaFailure!DefKind {
    const text = try text_of(c.ev, v);
    return std.meta.stringToEnum(DefKind, text) orelse c.failf("outline: unknown kind {s}; kinds: {s}", .{ try c.ev.arena.dupe(u8, text), KIND_TEXT });
}

const KIND_TEXT = blk: {
    var text: []const u8 = "";
    for (@typeInfo(DefKind).@"enum".field_names, 0..) |name, index| text = text ++ (if (index > 0) ", " else "") ++ name;
    break :blk text;
};

/// The prelude's grep limits of refs and where.
const REFS_GREP_LIMIT: i64 = 5000;
const WHERE_GREP_LIMIT: i64 = 2000;
/// Uses refs lists in its text; structured=true gives all.
const REFS_TEXT_MAX: usize = 100;
/// Files the refs summary names.
const REFS_FILES_SHOWN: usize = 10;
/// Bytes of one refs row text.
const REFS_TEXT_BYTES: usize = 160;
/// Definitions where lists by default.
const WHERE_DEFS_DEFAULT: usize = 20;
/// At most this many definitions: where shows their bodies too.
const WHERE_BODIES_MAX: usize = 3;
/// Lines of one where body.
const WHERE_BODY_LINES: i64 = 80;
/// Hit lines where lists per definition.
const WHERE_LINES_MAX: usize = 5;
/// Hit lines outside every definition where lists.
const WHERE_OUTSIDE_MAX: usize = 20;

const REFS_NAME_ERROR = "refs{name=\"parse_args\", path=\"src\"}: name is one identifier";
const WHERE_TEXT_ERROR = "where{text=\"no such file\", path=\"src\"}: text is the literal text to find";

/// One grep hit of a code structure helper.
const CodeHit = struct { path: []const u8, line: i64, col: i64, text: []const u8 };
/// The definition around a hit, from grep's expand=definition.
const HitDef = struct { name: []const u8, kind: []const u8, first: i64, last: i64, signature: []const u8 };

/// One structured grep of refs or where; a failed grep raises its text.
fn code_grep(c: Call, pattern: Value, literal: bool, path: Value, glob: Value, limit: i64, expand: bool) LuaFailure!Value {
    const ev = c.ev;
    const grep_args = try new_table(ev);
    try put(ev, grep_args, "pattern", pattern);
    if (literal) try put(ev, grep_args, "literal", value.TRUE);
    if (path.kind == .nil) try put_text(ev, grep_args, "path", ".") else try put(ev, grep_args, "path", path);
    try put(ev, grep_args, "glob", glob);
    try put(ev, grep_args, "limit", value.int_value(limit));
    if (expand) try put_text(ev, grep_args, "expand", "definition");
    const found = try c.call_tool("grep", value.table_value(grep_args), true);
    if (!value.truthy(try get_field(ev, found, "ok"))) return c.failf("{s}: {s}", .{ c.name(), try tostring(ev, try get_field(ev, found, "text")) });
    return found;
}

fn int_field(ev: *Eval, t: TableId, key: []const u8) i64 {
    const v = get(ev, t, key);
    return if (v.kind == .int) v.u.i else 0;
}

/// The hits of a grep answer, in its order.
fn code_hits(ev: *Eval, found: Value) LuaFailure![]const CodeHit {
    const items = try get_field(ev, found, "items");
    if (items.kind != .table) return &.{};
    var hits: std.ArrayList(CodeHit) = .empty;
    const count = value.raw_len(&ev.o, items.u.t);
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const item = at(ev, items.u.t, i);
        if (!is_table(ev, item)) continue;
        try hits.append(ev.arena, .{
            .path = try text_of(ev, get(ev, item.u.t, "path")),
            .line = int_field(ev, item.u.t, "line"),
            .col = int_field(ev, item.u.t, "col"),
            .text = try text_of(ev, get(ev, item.u.t, "text")),
        });
    }
    return hits.items;
}

/// The definitions of an expand=definition grep answer, by "path\x00line".
fn hit_defs(ev: *Eval, found: Value) LuaFailure!std.StringHashMapUnmanaged(HitDef) {
    var defs: std.StringHashMapUnmanaged(HitDef) = .empty;
    const items = try get_field(ev, found, "items");
    if (items.kind != .table) return defs;
    const count = value.raw_len(&ev.o, items.u.t);
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const item = at(ev, items.u.t, i);
        if (!is_table(ev, item)) continue;
        const def = get(ev, item.u.t, "def");
        if (!is_table(ev, def)) continue;
        const key = try hit_key(ev.arena, try text_of(ev, get(ev, item.u.t, "path")), int_field(ev, item.u.t, "line"));
        try defs.put(ev.arena, key, .{
            .name = try text_of(ev, get(ev, def.u.t, "name")),
            .kind = try text_of(ev, get(ev, def.u.t, "kind")),
            .first = int_field(ev, def.u.t, "first"),
            .last = int_field(ev, def.u.t, "last"),
            .signature = try text_of(ev, get(ev, def.u.t, "signature")),
        });
    }
    return defs;
}

fn hit_key(arena: Allocator, path: []const u8, line: i64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}\x00{d}", .{ path, line });
}

/// The last part of a qualified name (`go` of `S.go`).
fn last_part(name: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return name;
    return name[dot + 1 ..];
}

/// The text up to `bytes`, cut at a UTF-8 character start.
fn cut_text(text: []const u8, bytes: usize) []const u8 {
    if (text.len <= bytes) return text;
    var end = bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// The extension of a path (its last dot and the word after it), or "".
fn path_extension(path: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return "";
    if (dot == path.len - 1) return "";
    for (path[dot + 1 ..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return "";
    }
    return path[dot..];
}

const RefsFile = struct { path: []const u8, total: u32 = 0, definition: u32 = 0, call: u32 = 0, use: u32 = 0 };

fn refs_file_less(_: void, a: RefsFile, b: RefsFile) bool {
    if (a.total != b.total) return a.total > b.total;
    return std.mem.order(u8, a.path, b.path) == .lt;
}

/// refs{name, path}: the uses of one identifier, by name: a word grep finds them, and grep's
/// expand=definition gives the definition around each. A use on its definition's first line is
/// the definition, a use an opening parenthesis follows is a call, any other a use. When a
/// definition is found, every hit file has its extension and a language server answers the lsp
/// tool, the server's answer is the text and the source is lsp.
fn lua_refs(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try structure_args(c, lib.arg(args, 0));
    const name_value = try c.required(t, "name");
    if (name_value.kind != .string or name_value.n == 0) return c.fail(REFS_NAME_ERROR);
    const name = try text_of(ev, name_value);
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$') return c.fail(REFS_NAME_ERROR);
    }
    var pattern: std.ArrayList(u8) = .empty;
    try pattern.appendSlice(ev.arena, "\\b");
    for (name) |ch| {
        if (ch == '$') try pattern.append(ev.arena, '\\');
        try pattern.append(ev.arena, ch);
    }
    try pattern.appendSlice(ev.arena, "\\b");
    const pattern_value = try value.str_copy(&ev.o, ev.arena, pattern.items);
    const path = get(ev, t, "path");
    const plain = try code_grep(c, pattern_value, false, path, NIL, REFS_GREP_LIMIT, false);
    const hits = try code_hits(ev, plain);
    var defs: std.StringHashMapUnmanaged(HitDef) = .empty;
    if (hits.len > 0) defs = try hit_defs(ev, try code_grep(c, pattern_value, false, path, NIL, REFS_GREP_LIMIT, true));
    const partial = value.truthy(try get_field(ev, plain, "truncated"));

    const items = try new_list(ev);
    var files: std.ArrayList(RefsFile) = .empty;
    var rows: std.ArrayList(u8) = .empty;
    var definition: ?usize = null;
    for (hits, 0..) |hit, index| {
        const def = defs.get(try hit_key(ev.arena, hit.path, hit.line));
        const after_start: usize = @intCast(@min(@max(hit.col - 1, 0) + @as(i64, @intCast(name.len)), @as(i64, @intCast(hit.text.len))));
        const after = std.mem.trimStart(u8, hit.text[after_start..], " \t");
        const kind: []const u8 = if (def != null and def.?.first == hit.line and std.mem.eql(u8, last_part(def.?.name), name))
            "definition"
        else if (std.mem.startsWith(u8, after, "("))
            "call"
        else
            "use";
        if (definition == null and kind[0] == 'd') definition = index;
        const symbol: []const u8 = if (def != null and kind[0] != 'd') def.?.name else "";
        const text = cut_text(std.mem.trim(u8, hit.text, " \t"), REFS_TEXT_BYTES);
        const item = try new_table(ev);
        try put_text(ev, item, "path", hit.path);
        try put(ev, item, "line", value.int_value(hit.line));
        try put(ev, item, "col", value.int_value(hit.col));
        try put_text(ev, item, "kind", kind);
        if (symbol.len > 0) try put_text(ev, item, "symbol", symbol);
        try put_text(ev, item, "text", text);
        try set_at(ev, items, @intCast(index + 1), value.table_value(item));
        const file = for (files.items) |*file| {
            if (std.mem.eql(u8, file.path, hit.path)) break file;
        } else blk: {
            try files.append(ev.arena, .{ .path = hit.path });
            break :blk &files.items[files.items.len - 1];
        };
        file.total += 1;
        switch (kind[0]) {
            'd' => file.definition += 1,
            'c' => file.call += 1,
            else => file.use += 1,
        }
        if (index == REFS_TEXT_MAX) {
            try rows.print(ev.arena, "\n… {d} more (structured=true or path= narrows)", .{hits.len - index});
        } else if (index < REFS_TEXT_MAX) {
            try rows.print(ev.arena, "\n{s}:{d}:{d} {s}", .{ hit.path, hit.line, hit.col, kind });
            if (symbol.len > 0) try rows.print(ev.arena, " in {s}", .{symbol});
            try rows.print(ev.arena, ": {s}", .{text});
        }
    }
    var text: std.ArrayList(u8) = .empty;
    try text.print(ev.arena, "refs of {s} (tree-sitter, by name): {d} in {d} of {d} files", .{ name, hits.len, files.items.len, files.items.len });
    if (partial) try text.appendSlice(ev.arena, "; partial search, not proof of absent references; use a configured LSP for semantic navigation");
    try text.appendSlice(ev.arena, rows.items);
    var source: []const u8 = "tree-sitter";
    if (definition) |index| {
        if (try lsp_references(c, hits, hits[index], name)) |lsp_text| {
            text.clearRetainingCapacity();
            try text.appendSlice(ev.arena, lsp_text);
            source = "lsp";
        }
    }
    std.mem.sort(RefsFile, files.items, {}, refs_file_less);
    var summary: std.ArrayList(u8) = .empty;
    try summary.print(ev.arena, "{d} references of {s} in {d} files ({s})", .{ hits.len, name, files.items.len, source });
    const by_file = try new_list(ev);
    for (files.items, 0..) |file, index| {
        if (index < REFS_FILES_SHOWN) {
            try summary.appendSlice(ev.arena, if (index == 0) ": " else "; ");
            try summary.print(ev.arena, "{s} {d} ({d} def, {d} call, {d} use)", .{ file.path, file.total, file.definition, file.call, file.use });
        }
        const row = try new_table(ev);
        try put_text(ev, row, "path", file.path);
        try put(ev, row, "total", value.int_value(file.total));
        try put(ev, row, "definition", value.int_value(file.definition));
        try put(ev, row, "call", value.int_value(file.call));
        try put(ev, row, "use", value.int_value(file.use));
        try set_at(ev, by_file, @intCast(index + 1), value.table_value(row));
    }
    if (files.items.len > REFS_FILES_SHOWN) try summary.print(ev.arena, "; {d} more files", .{files.items.len - REFS_FILES_SHOWN});
    const out = try new_table(ev);
    try put_text(ev, out, "text", text.items);
    try put(ev, out, "items", value.table_value(items));
    try put(ev, out, "files", value.int_value(@intCast(files.items.len)));
    // The word grep searches every file: none is skipped.
    try put(ev, out, "skipped", value.table_value(try new_list(ev)));
    try put(ev, out, "partial", if (partial) value.TRUE else value.FALSE);
    try put_text(ev, out, "source", source);
    try put(ev, out, "by_file", value.table_value(by_file));
    try put_text(ev, out, "summary", summary.items);
    return lib.ret1(ev, text_result(ev, out));
}

/// The lsp tool's references of the definition when every hit file has its extension and a
/// language server answers; null otherwise.
fn lsp_references(c: Call, hits: []const CodeHit, definition: CodeHit, name: []const u8) LuaFailure!?[]const u8 {
    const ev = c.ev;
    if (!c.has_tool("lsp")) return null;
    const extension = path_extension(definition.path);
    if (extension.len == 0) return null;
    for (hits) |hit| {
        if (!std.mem.eql(u8, path_extension(hit.path), extension)) return null;
    }
    const lsp_args = try new_table(ev);
    try put_text(ev, lsp_args, "action", "references");
    try put_text(ev, lsp_args, "path", definition.path);
    try put(ev, lsp_args, "line", value.int_value(definition.line));
    try put_text(ev, lsp_args, "symbol", name);
    const answer = try c.call_tool("lsp", value.table_value(lsp_args), true);
    if (!value.truthy(try get_field(ev, answer, "ok"))) return null;
    if (!std.mem.eql(u8, try text_of(ev, try get_field(ev, answer, "source")), "server")) return null;
    return try text_of(ev, try get_field(ev, answer, "text"));
}

const WhereDef = struct {
    path: []const u8,
    def: HitDef,
    lines: std.ArrayList(i64) = .empty,
    texts: std.ArrayList([]const u8) = .empty,
};

/// where{text, path, glob, max}: the hits of a literal text grouped by the definition around
/// each (grep's expand=definition), the bodies when there are few definitions, then the hits
/// outside every definition. max: the definitions listed (20 by default).
fn lua_where(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try structure_args(c, lib.arg(args, 0));
    const needle = try c.required(t, "text");
    if (needle.kind != .string or needle.n == 0) return c.fail(WHERE_TEXT_ERROR);
    const max_value = get(ev, t, "max");
    const limit: usize = if (max_value.kind == .int and max_value.u.i > 0) @intCast(max_value.u.i) else WHERE_DEFS_DEFAULT;
    const path = get(ev, t, "path");
    const glob = get(ev, t, "glob");
    const plain = try code_grep(c, needle, true, path, glob, WHERE_GREP_LIMIT, false);
    const hits = try code_hits(ev, plain);
    if (hits.len == 0) {
        const out = try new_table(ev);
        try put(ev, out, "text", try get_field(ev, plain, "text"));
        try put(ev, out, "items", value.table_value(try new_list(ev)));
        try put(ev, out, "outside", value.table_value(try new_list(ev)));
        return lib.ret1(ev, text_result(ev, out));
    }
    const defs = try hit_defs(ev, try code_grep(c, needle, true, path, glob, WHERE_GREP_LIMIT, true));
    var groups: std.ArrayList(WhereDef) = .empty;
    var outside: std.ArrayList(CodeHit) = .empty;
    for (hits) |hit| {
        const text = std.mem.trim(u8, hit.text, " \t");
        const def = defs.get(try hit_key(ev.arena, hit.path, hit.line)) orelse {
            try outside.append(ev.arena, .{ .path = hit.path, .line = hit.line, .col = hit.col, .text = text });
            continue;
        };
        const group = for (groups.items) |*group| {
            if (group.def.first == def.first and group.def.last == def.last and std.mem.eql(u8, group.def.name, def.name) and std.mem.eql(u8, group.path, hit.path)) break group;
        } else blk: {
            try groups.append(ev.arena, .{ .path = hit.path, .def = def });
            break :blk &groups.items[groups.items.len - 1];
        };
        try group.lines.append(ev.arena, hit.line);
        try group.texts.append(ev.arena, text);
    }
    var out_text: std.ArrayList(u8) = .empty;
    const w = &out_text;
    const needle_text = try text_of(ev, needle);
    try w.print(ev.arena, "where {f}: {d} {s} in {d} {s} (tree-sitter)", .{
        std.json.fmt(needle_text, .{}), hits.len, if (hits.len == 1) "hit" else "hits", groups.items.len, if (groups.items.len == 1) "definition" else "definitions",
    });
    if (outside.items.len > 0) try w.print(ev.arena, ", {d} outside any", .{outside.items.len});
    try w.append(ev.arena, '\n');
    const bodies = groups.items.len <= WHERE_BODIES_MAX;
    for (groups.items, 0..) |group, index| {
        if (index == limit) {
            try w.print(ev.arena, "… {d} more definitions (max= or path= narrows; structured=true gives all)\n", .{groups.items.len - index});
            break;
        }
        try w.print(ev.arena, "{s} ({s}) {s}:{d}-{d}\n", .{ group.def.name, group.def.kind, group.path, group.def.first, group.def.last });
        if (bodies) {
            try w.appendSlice(ev.arena, "  hits at line ");
            for (group.lines.items, 0..) |line, at_index| try w.print(ev.arena, "{s}{d}", .{ if (at_index > 0) ", " else "", line });
            try w.append(ev.arena, '\n');
            try where_body(c, w, group);
            continue;
        }
        try w.print(ev.arena, "  {s}\n", .{group.def.signature});
        for (group.lines.items, group.texts.items, 0..) |line, text, at_index| {
            if (at_index == WHERE_LINES_MAX) {
                try w.print(ev.arena, "  … {d} more hits\n", .{group.lines.items.len - at_index});
                break;
            }
            try w.print(ev.arena, "  {d}: {s}\n", .{ line, text });
        }
    }
    if (outside.items.len > 0) try w.appendSlice(ev.arena, "outside any definition:\n");
    for (outside.items, 0..) |hit, index| {
        if (index == WHERE_OUTSIDE_MAX) {
            try w.print(ev.arena, "… {d} more\n", .{outside.items.len - index});
            break;
        }
        try w.print(ev.arena, "{s}:{d}: {s}\n", .{ hit.path, hit.line, hit.text });
    }
    const items = try new_list(ev);
    for (groups.items, 1..) |group, n| {
        const item = try new_table(ev);
        try put_text(ev, item, "path", group.path);
        try put_text(ev, item, "name", group.def.name);
        try put_text(ev, item, "kind", group.def.kind);
        try put(ev, item, "first", value.int_value(group.def.first));
        try put(ev, item, "last", value.int_value(group.def.last));
        try put_text(ev, item, "signature", group.def.signature);
        const lines = try new_list(ev);
        for (group.lines.items, 1..) |line, k| try set_at(ev, lines, @intCast(k), value.int_value(line));
        try put(ev, item, "lines", value.table_value(lines));
        try set_at(ev, items, @intCast(n), value.table_value(item));
    }
    const outside_list = try new_list(ev);
    for (outside.items, 1..) |hit, n| {
        const item = try new_table(ev);
        try put_text(ev, item, "path", hit.path);
        try put(ev, item, "line", value.int_value(hit.line));
        try put_text(ev, item, "text", hit.text);
        try set_at(ev, outside_list, @intCast(n), value.table_value(item));
    }
    const out = try new_table(ev);
    try put_text(ev, out, "text", std.mem.trimEnd(u8, out_text.items, "\n"));
    try put(ev, out, "items", value.table_value(items));
    try put(ev, out, "outside", value.table_value(outside_list));
    return lib.ret1(ev, text_result(ev, out));
}

/// The numbered lines of one where definition, WHERE_BODY_LINES at most, from one read.
fn where_body(c: Call, w: *std.ArrayList(u8), group: WhereDef) LuaFailure!void {
    const ev = c.ev;
    const count = @min(group.def.last - group.def.first + 1, WHERE_BODY_LINES);
    if (count < 1) return;
    const read_args = try new_table(ev);
    try put_text(ev, read_args, "path", group.path);
    try put(ev, read_args, "offset", value.int_value(group.def.first));
    try put(ev, read_args, "limit", value.int_value(count));
    const found = try c.call_tool("read", value.table_value(read_args), true);
    if (!value.truthy(try get_field(ev, found, "ok"))) return;
    const lines = try get_field(ev, found, "lines");
    if (lines.kind != .table) return;
    const total = value.raw_len(&ev.o, lines.u.t);
    var i: i64 = 1;
    while (i <= total) : (i += 1) {
        const line: u64 = @intCast(@max(group.def.first + i - 1, 0));
        try w.print(ev.arena, "{d:>6}\t{s}\n", .{ line, try text_of(ev, at(ev, lines.u.t, i)) });
    }
    const end = group.def.first + total - 1;
    if (end < group.def.last) try w.print(ev.arena, "  [{d} more lines: read{{path={f}, offset={d}}}]\n", .{ group.def.last - end, std.json.fmt(group.path, .{}), end + 1 });
}

/// The tool or helper a name means.
const Named = union(enum) { tool: catalog_module.Tool, helper: Helper, none };

/// NAME of tools.NAME or async.NAME, else the name itself.
fn tool_part(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "tools.") or std.mem.startsWith(u8, name, "async.")) return name["tools.".len..];
    return name;
}

/// tools.NAME and async.NAME name a catalog tool; a bare name a helper, else a catalog tool.
fn lookup(c: Call, name: []const u8) Named {
    const tool_name = tool_part(name);
    if (tool_name.len == name.len) {
        if (helper_of(name)) |helper| return .{ .helper = helper };
    }
    for (c.context.catalog) |t| {
        if (std.mem.eql(u8, t.name, tool_name)) return .{ .tool = t };
    }
    return .none;
}

/// The error of a name that is no tool or helper; a name with "model" in it also says where the
/// model ids are. It has no position: a script that catches it reads the same text.
fn unknown_tool(ev: *Eval, name: []const u8) LuaFailure {
    const models = if (std.ascii.findIgnoreCase(name, "model") != null)
        " No tool lists models: worker_start{model=\"provider/id\"} refuses an unknown id and names the connected ones."
    else
        "";
    return eval.throw(ev, try std.fmt.allocPrint(ev.arena, "unknown tool: {s}; ALL_TOOLS lists available tool names and TOOL_CATALOG has their schemas.{s} This is a runtime discovery miss; do not replay earlier effects.", .{ name, models }));
}

/// The fields of a tool schema, sorted, and its required fields; null: no properties object.
pub const SchemaFields = struct { names: []const []const u8, required: []const []const u8, properties: std.json.ObjectMap };

pub fn schema_fields(arena: Allocator, schema_json: []const u8) Allocator.Error!?SchemaFields {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, schema_json, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const properties = parsed.object.get("properties") orelse return null;
    if (properties != .object) return null;
    const names = try arena.dupe([]const u8, properties.object.keys());
    std.mem.sort([]const u8, names, {}, text_less);
    var required: std.ArrayList([]const u8) = .empty;
    if (parsed.object.get("required")) |list| {
        if (list == .array) {
            for (list.array.items) |item| {
                if (item == .string) try required.append(arena, item.string);
            }
        }
    }
    return .{ .names = names, .required = required.items, .properties = properties.object };
}

fn text_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The call form of a tool schema: {path:string, offset?:integer, ...}.
fn schema_text(arena: Allocator, schema_json: []const u8) Allocator.Error![]const u8 {
    const fields = try schema_fields(arena, schema_json) orelse return "{...}";
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    for (fields.names, 0..) |name, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        const needed = for (fields.required) |r| {
            if (std.mem.eql(u8, r, name)) break true;
        } else false;
        const property = fields.properties.get(name).?;
        const kind = if (property == .object) property.object.get("type") else null;
        const type_text = if (kind != null and kind.? == .string) kind.?.string else "any";
        try out.print(arena, "{s}{s}{s}", .{ name, if (needed) ":" else "?:", type_text });
    }
    try out.append(arena, '}');
    return out.items;
}

/// signature(name): the call form of a tool or helper.
fn lua_signature(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const v = lib.arg(args, 0);
    if (v.kind != .string) return unknown_tool(ev, try text_of(ev, try meta.tostring_value(ev, v)));
    const name = try text_of(ev, v);
    const named = lookup(c, name);
    if (named == .none) return unknown_tool(ev, tool_part(name));
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, try signature_text(ev.arena, named)));
}

/// The signature of a tool or helper: its call form, or why a script cannot call the tool.
fn signature_text(arena: Allocator, named: Named) Allocator.Error![]const u8 {
    return switch (named) {
        .tool => |t| if (t.nested_refusal) |why|
            try std.fmt.allocPrint(arena, "{s}: {s}", .{ t.name, why })
        else
            try std.fmt.allocPrint(arena, "tools.{s}{s}{s}{s}", .{ t.name, try schema_text(arena, t.schema_json), if (t.description.len > 0) ": " else "", t.description }),
        .helper => |h| try std.fmt.allocPrint(arena, "{s} -> {s}", .{ SPECS.get(h).usage, SPECS.get(h).returns }),
        .none => unreachable,
    };
}

fn text_list(ev: *Eval, texts: []const []const u8) LuaFailure!Value {
    const list = try new_list(ev);
    for (texts, 1..) |text, i| try set_at(ev, list, @intCast(i), try value.str_copy(&ev.o, ev.arena, text));
    return value.table_value(list);
}

/// contract(name): the fields and texts of a tool or helper as a table; its text is the signature.
fn lua_contract(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const v = lib.arg(args, 0);
    if (v.kind != .string) return c.failf("{s}(\"read\"): give a tool or helper name", .{c.name()});
    const name = try text_of(ev, v);
    const out = try new_table(ev);
    const named = lookup(c, name);
    const callable = switch (named) {
        .tool => |t| t.nested_refusal == null,
        .helper => true,
        .none => false,
    };
    if (!callable) {
        const tool_name = tool_part(name);
        if (tool_name.len < name.len) return eval.throw(ev, try std.fmt.allocPrint(ev.arena, "contract: unknown tool tools.{s}; ALL_TOOLS lists the tools", .{tool_name}));
        return eval.throw(ev, try std.fmt.allocPrint(ev.arena, "contract: unknown tool or helper {s}; ALL_TOOLS lists the tools, signature(NAME) the helpers", .{name}));
    }
    switch (named) {
        .none => unreachable,
        .tool => |t| {
            const fields = try schema_fields(ev.arena, t.schema_json);
            try put_text(ev, out, "name", try std.fmt.allocPrint(ev.arena, "tools.{s}", .{t.name}));
            try put_text(ev, out, "kind", "tool");
            try put(ev, out, "fields", try text_list(ev, if (fields) |x| x.names else &.{}));
            try put(ev, out, "required", try text_list(ev, if (fields) |x| x.required else &.{}));
            try put_text(ev, out, "description", t.description);
        },
        .helper => |h| {
            const spec = SPECS.get(h);
            try put_text(ev, out, "name", @tagName(h));
            try put_text(ev, out, "kind", "helper");
            try put(ev, out, "fields", try text_list(ev, spec.fields orelse &.{}));
            try put(ev, out, "positional", bool_value(spec.fields == null));
            try put_text(ev, out, "usage", spec.usage);
            try put_text(ev, out, "returns", spec.returns);
        },
    }
    try put_text(ev, out, "text", try signature_text(ev.arena, named));
    return lib.ret1(ev, text_result(ev, out));
}

// ---- processes and checks

/// {paths={...}} of a list.
fn paths_table(ev: *Eval, paths: Value) LuaFailure!Value {
    const t = try new_table(ev);
    try put(ev, t, "paths", paths);
    return value.table_value(t);
}

/// The outcome a check tool's details name (`outcome`); codemode admits clean and diagnostics as
/// answered outcomes.
const CheckOutcome = enum { unknown, clean, diagnostics, failed, cancelled, timeout };

/// check{paths} or check(path) or check{path, ...}: ok, text, items of the check tool. ok: the
/// outcome is clean, or no check covers the files ("no check for: ") and the outcome is not
/// diagnostics. items: the details' items, else the diagnostic lines of the text. A tool error
/// is the text with ok false: diagnostics and failed checks do not raise.
fn lua_check(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    try c.tool_for();
    var t = lib.arg(args, 0);
    if (t.kind == .string) {
        const list = try new_list(ev);
        try set_at(ev, list, 1, t);
        t = try paths_table(ev, value.table_value(list));
    } else if (is_table(ev, t) and at(ev, t.u.t, 1).kind != .nil and get(ev, t.u.t, "paths").kind == .nil) {
        t = try paths_table(ev, t);
    } else if (is_table(ev, t) and at(ev, t.u.t, 1).kind != .nil) {
        const why = "check: every argument needs a name, as in {path=\"a\", offset=10}; a value without name= was given";
        return lib.ret3(ev, value.FALSE, try value.str_copy(&ev.o, ev.arena, why), value.table_value(try new_list(ev)));
    }
    if (t.kind != .nil) {
        const named = try c.named(t);
        const paths = get(ev, named, "paths");
        if (paths.kind == .string) {
            const list = try new_list(ev);
            try set_at(ev, list, 1, paths);
            t = try paths_table(ev, value.table_value(list));
        }
    }
    const r = try c.call_tool("check", t, true);
    const answered = value.truthy(try get_field(ev, r, "ok"));
    const text = try get_field(ev, r, "text");
    const report = try text_of(ev, text);
    const said = try get_field(ev, r, "outcome");
    const outcome = if (said.kind == .string) std.meta.stringToEnum(CheckOutcome, value.as_str(&ev.o, said)) else null;
    const uncovered = std.mem.startsWith(u8, report, "no check for: ") and outcome != .diagnostics and std.mem.find(u8, report, "; not a clean result)") == null;
    const ok = answered and (outcome == .clean or uncovered);
    var items = try get_field(ev, r, "items");
    if (!is_table(ev, items)) items = try check_items_value(ev, try check_items.parse(ev.arena, report));
    return lib.ret3(ev, bool_value(ok), text, items);
}

/// The items of a check report as a list of tables.
fn check_items_value(ev: *Eval, items: []const check_items.Item) LuaFailure!Value {
    const list = try new_list(ev);
    for (items, 1..) |it, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "path", it.path);
        if (it.line) |n| try put(ev, row, "line", value.int_value(n));
        if (it.col) |n| try put(ev, row, "col", value.int_value(n));
        try put_text(ev, row, "severity", it.severity);
        try put_text(ev, row, "message", it.message);
        if (it.symbol) |s| {
            try put_text(ev, row, "symbol", s);
            try put_text(ev, row, "symbol_kind", it.symbol_kind);
        }
        if (it.signature) |s| try put_text(ev, row, "signature", s);
        if (it.source.len > 0) try put_text(ev, row, "source", it.source);
        try set_at(ev, list, @intCast(i), value.table_value(row));
    }
    return value.table_value(list);
}

/// tests{packages=, names=, seconds=} or tests('pkg'): the project's tests runner of
/// checks.json, run by one bash call; its output is parsed here.
fn lua_tests(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_runner(ev, args, f, .tests);
}

/// headless{scripts=, seconds=} or headless('script'): the project's headless runner.
fn lua_headless(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    return lua_runner(ev, args, f, .headless);
}

fn lua_runner(ev: *Eval, args: []const Value, f: FuncId, kind: checks_config.Kind) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const list_key = switch (kind) {
        .tests => "packages",
        .headless => "scripts",
    };
    var items: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var seconds = NIL;
    const a = lib.arg(args, 0);
    if (a.kind == .string) {
        try items.append(ev.arena, try text_of(ev, a));
    } else if (is_table(ev, a)) {
        // The test name filter also comes as filter, only or run, when names is not given.
        var alias = NIL;
        var has_names = false;
        var key = NIL;
        // A table has fewer than 2^32 keys: the loop ends at its last one.
        while (value.table_next(&ev.o, a.u.t, key)) |next| {
            if (next.k.kind == .nil) break;
            key = next.k;
            if (next.k.kind != .string) {
                if (next.v.kind == .string) try items.append(ev.arena, try text_of(ev, next.v));
                continue;
            }
            const k = try text_of(ev, next.k);
            if (std.mem.eql(u8, k, list_key)) {
                try strings_into(ev, &items, next.v);
            } else if (kind == .tests and std.mem.eql(u8, k, "names")) {
                has_names = true;
                try strings_into(ev, &names, next.v);
            } else if (kind == .tests and (std.mem.eql(u8, k, "filter") or std.mem.eql(u8, k, "only") or std.mem.eql(u8, k, "run"))) {
                alias = next.v;
            } else if (std.mem.eql(u8, k, "seconds")) {
                seconds = next.v;
            } else if (!std.mem.eql(u8, k, "expect")) {
                return c.failf("{s}: unknown field {s}; fields: {s}", .{ c.name(), k, FIELD_TEXT.get(c.helper) });
            }
        }
        if (!has_names and alias.kind != .nil) try strings_into(ev, &names, alias);
    } else if (a.kind != .nil) {
        return c.failf("{s}: a {s} name or a table of fields; fields: {s}", .{ c.name(), list_key, FIELD_TEXT.get(c.helper) });
    }
    const result = try run_runner(c, kind, items.items, names.items, seconds);
    return lib.ret1(ev, text_result(ev, result));
}

/// The strings of a string or of a list of strings, appended to `out`.
fn strings_into(ev: *Eval, out: *std.ArrayList([]const u8), v: Value) LuaFailure!void {
    if (v.kind == .string) return out.append(ev.arena, try text_of(ev, v));
    if (!is_table(ev, v)) return;
    const count = value.raw_len(&ev.o, v.u.t);
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const x = at(ev, v.u.t, i);
        if (x.kind == .string) try out.append(ev.arena, try text_of(ev, x));
    }
}

/// One run of the `kind` runner of checks.json for `items` and `names`: the command goes to
/// one bash call, and its whole output (the spill file when bash cut it) to the runner's
/// parser. The result: ok, the counts, exit, ms, the failures and the report text.
fn run_runner(c: Call, kind: checks_config.Kind, items_given: []const []const u8, names: []const []const u8, seconds: Value) LuaFailure!TableId {
    const ev = c.ev;
    const arena = ev.arena;
    const r = c.context.checks.runner(@tagName(kind)) orelse return c.failf(
        "{s}: the project has no {s} runner in .ymir/checks.json: run the project's own test command with bash. A runner can be added there (formats: {s}).",
        .{ c.name(), @tagName(kind), test_report.FORMAT_NAMES },
    );
    const items = try arena.alloc([]const u8, items_given.len);
    for (items_given, items) |x, *y| y.* = if (kind == .tests) checks_config.package_name(r.dirs, x) else x;
    const command = try checks_config.words(arena, r, items, names);
    const default_s: i64 = if (r.timeout_s > 0) r.timeout_s else switch (kind) {
        .tests => TESTS_TIMEOUT_S,
        .headless => HEADLESS_TIMEOUT_S,
    };
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command);
    try put(ev, bash_args, "timeout", if (seconds.kind == .int or seconds.kind == .float) seconds else value.int_value(default_s));
    const b = try c.call_tool("bash", value.table_value(bash_args), true);
    const exit_value = try get_field(ev, b, "exit");
    const state = try text_of(ev, try get_field(ev, b, "state"));
    const out = try new_table(ev);
    try put_text(ev, out, "kind", @tagName(kind));
    if (!value.truthy(try get_field(ev, b, "ok")) and exit_value.kind != .int and state.len == 0) {
        // bash did not run it (a refusal, a busy shell): its text says why.
        const why = try text_of(ev, try get_field(ev, b, "text"));
        try put(ev, out, "ok", value.FALSE);
        for ([_][]const u8{ "passed", "failed", "skipped" }) |field| try put(ev, out, field, value.int_value(0));
        try put(ev, out, "timed_out", value.FALSE);
        try put(ev, out, "exit_code", value.int_value(-1));
        try put(ev, out, "exit", value.int_value(-1));
        try put(ev, out, "failures", value.table_value(try new_list(ev)));
        try put(ev, out, "leaks", value.table_value(try new_list(ev)));
        try put_text(ev, out, "error", why);
        try put_text(ev, out, "text", try std.mem.concat(arena, u8, &.{ "FAIL: ", why }));
        return out;
    }
    var output = try text_of(ev, either(try get_field(ev, b, "output"), try get_field(ev, b, "text")));
    const spill = try text_of(ev, try get_field(ev, b, "spill"));
    if (spill.len > 0) {
        const whole = try c.context.read_file(ev, spill);
        if (whole.err.len == 0 and !whole.binary) output = whole.content;
    }
    const timed_out = exit_value.kind != .int;
    const exit_code: i64 = if (exit_value.kind == .int) exit_value.u.i else -1;
    const format_name = if (r.format.len > 0) r.format else switch (kind) {
        .tests => "lines",
        .headless => "headless",
    };
    var report = try test_report.parse(arena, test_report.format_of(format_name), output);
    if (timed_out) report.timed_out = true;
    if (exit_code != 0 and report.failed == 0 and report.failures.len == 0) {
        const cause: []const u8 = if (!timed_out) "" else if (std.mem.eql(u8, state, "timed_out"))
            test_report.TIMED_OUT
        else if (std.mem.eql(u8, state, "interrupted"))
            test_report.INTERRUPTED
        else
            last_line_of(try text_of(ev, try get_field(ev, b, "text")));
        report = try test_report.without_result(arena, report, kind, exit_code, cause, command, output);
    }
    const ok = exit_code == 0 and report.failed == 0 and report.failures.len == 0;
    try put(ev, out, "ok", bool_value(ok));
    try put(ev, out, "passed", value.int_value(report.passed));
    try put(ev, out, "failed", value.int_value(report.failed));
    try put(ev, out, "skipped", value.int_value(report.skipped));
    try put(ev, out, "timed_out", bool_value(report.timed_out));
    try put(ev, out, "exit_code", value.int_value(exit_code));
    try put(ev, out, "exit", value.int_value(exit_code));
    try put(ev, out, "ms", try get_field(ev, b, "ms"));
    if (report.not_ran.len > 0) try put_text(ev, out, "not_ran", report.not_ran);
    try put(ev, out, "ran", value.int_value(@as(i64, report.passed) + report.failed));
    const failures = try new_list(ev);
    const listed = report.failures[0..@min(report.failures.len, test_report.FAILURES_SHOWN_MAX)];
    for (listed, 1..) |failure, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "name", failure.name);
        if (failure.pkg.len > 0) try put_text(ev, row, "pkg", failure.pkg);
        if (failure.path.len > 0) try put_text(ev, row, "path", failure.path);
        if (failure.line > 0) try put(ev, row, "line", value.int_value(failure.line));
        if (failure.message.len > 0) try put_text(ev, row, "message", utf8_cut(failure.message, EXCERPT_BYTES_MAX));
        if (failure.log_excerpt.len > 0) try put_text(ev, row, "log_excerpt", utf8_cut(failure.log_excerpt, EXCERPT_BYTES_MAX));
        try put(ev, row, "frames", value.table_value(try new_list(ev)));
        try set_at(ev, failures, @intCast(i), value.table_value(row));
    }
    try put(ev, out, "failures", value.table_value(failures));
    try put(ev, out, "leaks", value.table_value(try new_list(ev)));
    if (timed_out) try put_text(ev, out, "error", try text_of(ev, try get_field(ev, b, "text")));
    try put_text(ev, out, "text", try test_report.report_text(arena, report, ok, kind, exit_code, test_report.FAILURES_SHOWN_MAX));
    if (spill.len > 0) try put_text(ev, out, "log", spill);
    return out;
}

fn bool_value(b: bool) Value {
    return if (b) value.TRUE else value.FALSE;
}

/// The last line of a text that is not blank; "" when none.
fn last_line_of(text: []const u8) []const u8 {
    var rest = std.mem.trimEnd(u8, text, " \t\r\n");
    if (std.mem.findScalarLast(u8, rest, '\n')) |nl| rest = rest[nl + 1 ..];
    return std.mem.trim(u8, rest, " \t\r");
}

/// At most `max` bytes of `s`, cut before a UTF-8 continuation byte.
fn utf8_cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// "40 ms" under a second, else "1.2 s"; "?" when the value is no number.
fn ms_text(arena: Allocator, ms: Value) Allocator.Error![]const u8 {
    const n: f64 = switch (ms.kind) {
        .int => @floatFromInt(ms.u.i),
        .float => ms.u.f,
        else => return "?",
    };
    if (n < std.time.ms_per_s) {
        if (ms.kind == .int) return std.fmt.allocPrint(arena, "{d} ms", .{ms.u.i});
        return std.fmt.allocPrint(arena, "{d} ms", .{n});
    }
    return std.fmt.allocPrint(arena, "{d:.1} s", .{n / std.time.ms_per_s});
}

/// gate: the structured result of the tool of the same name.
fn lua_by_tool(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    try c.tool_for();
    const t = lib.arg(args, 0);
    if (t.kind != .nil) _ = try c.named(t);
    return lib.ret1(ev, try c.call_tool(c.name(), t, true));
}

/// The first word of a command, or null.
fn first_word(s: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, s, &std.ascii.whitespace);
    return it.next();
}

const Step = struct { name: []const u8, command: []const u8, seconds: Value };

/// One step of steps: "command", {name, command}, {command} or {name=, run= or command=}.
fn step_of(ev: *Eval, s: Value) Allocator.Error!?Step {
    if (s.kind == .string) {
        const command = try text_of(ev, s);
        return .{ .name = first_word(command) orelse return null, .command = command, .seconds = NIL };
    }
    if (!is_table(ev, s)) return null;
    const t = s.u.t;
    var name = either(get(ev, t, "name"), at(ev, t, 1));
    var command = either(either(get(ev, t, "run"), get(ev, t, "command")), at(ev, t, 2));
    var command_text = try text_of(ev, command);
    var name_text = try text_of(ev, name);
    if (command.kind == .nil and at(ev, t, 2).kind == .nil and at(ev, t, 1).kind == .string) {
        command = at(ev, t, 1);
        command_text = try text_of(ev, command);
        const word = first_word(command_text);
        name = if (word != null) command else NIL;
        name_text = word orelse "";
    }
    if (name.kind != .string or command.kind != .string) return null;
    return .{ .name = name_text, .command = command_text, .seconds = get(ev, t, "seconds") };
}

/// steps{...}: runs each command in order until one fails; the others are not run.
fn lua_steps(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const usage = comptime SPECS.get(.steps).usage ++ ": name and command per step";
    const list = lib.arg(args, 0);
    if (!is_table(ev, list) or at(ev, list.u.t, 1).kind == .nil) return c.fail(usage);
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, list.u.t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const k = value.as_str(&ev.o, next.k);
        if (!std.mem.eql(u8, k, "seconds")) return c.failf("steps: unknown field {s}; {s}", .{ k, usage });
    }
    const default_seconds = get(ev, list.u.t, "seconds");
    var plan: std.ArrayList(Step) = .empty;
    const count = value.raw_len(&ev.o, list.u.t);
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const s = at(ev, list.u.t, i);
        if (s.kind == .nil) break;
        var step = try step_of(ev, s) orelse {
            if (is_table(ev, s) and either(get(ev, s.u.t, "name"), at(ev, s.u.t, 1)).kind != .nil) {
                return c.failf("steps: step {d} has no command; {s}", .{ i, usage });
            }
            return c.fail(usage);
        };
        step.seconds = either(step.seconds, default_seconds);
        try plan.append(ev.arena, step);
    }
    const results = try new_list(ev);
    const not_run = try new_list(ev);
    var lines: std.ArrayList(u8) = .empty;
    var failed: ?[]const u8 = null;
    var ran: i64 = 0;
    var skipped: i64 = 0;
    for (plan.items) |step| {
        if (failed != null) {
            skipped += 1;
            try set_at(ev, not_run, skipped, try value.str_copy(&ev.o, ev.arena, step.name));
            continue;
        }
        const row = try new_table(ev);
        try put_text(ev, row, "name", step.name);
        try put_text(ev, row, "command", step.command);
        // A step whose command is the project's tests or headless runner runs as tests{} or
        // headless{}: its row has the parsed report.
        const runner = try checks_config.runner_of(ev.arena, c.context.checks, step.command);
        if (runner) |match| {
            const t = try run_runner(c, match.kind, match.items, &.{}, step.seconds);
            try put_text(ev, row, "runner", @tagName(match.kind));
            const FIELDS = [_][2][]const u8{ .{ "ok", "ok" }, .{ "exit", "exit_code" }, .{ "ms", "ms" }, .{ "timed_out", "timed_out" }, .{ "failures", "failures" }, .{ "leaks", "leaks" }, .{ "spill", "log" }, .{ "text", "text" }, .{ "error", "error" } };
            for (FIELDS) |pair| try put(ev, row, pair[0], get(ev, t, pair[1]));
            try put_text(ev, row, "tail", try last_lines(ev.arena, try text_of(ev, get(ev, t, "text")), STEP_TAIL_LINES));
        } else {
            const bash_args = try new_table(ev);
            try put_text(ev, bash_args, "command", step.command);
            try put(ev, bash_args, "timeout", step.seconds);
            const r = try c.call_tool("bash", value.table_value(bash_args), true);
            const exit = try get_field(ev, r, "exit");
            const state = try text_of(ev, try get_field(ev, r, "state"));
            if (!value.truthy(try get_field(ev, r, "ok")) and exit.kind == .nil and state.len == 0) {
                // bash did not run it (a refusal, a busy shell): its text says why.
                const why = try text_of(ev, try get_field(ev, r, "text"));
                try put(ev, row, "ok", value.FALSE);
                try put(ev, row, "exit", value.int_value(-1));
                try put(ev, row, "timed_out", value.FALSE);
                try put_text(ev, row, "error", why);
                try put_text(ev, row, "tail", why);
            } else {
                const timed_out = std.mem.eql(u8, state, "timed_out");
                try put(ev, row, "ok", try get_field(ev, r, "ok"));
                try put(ev, row, "exit", either(exit, value.int_value(-1)));
                try put(ev, row, "ms", try get_field(ev, r, "ms"));
                try put(ev, row, "timed_out", bool_value(timed_out));
                try put(ev, row, "spill", try get_field(ev, r, "spill"));
                const output = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
                try put_text(ev, row, "tail", try last_lines(ev.arena, try text_of(ev, output), STEP_TAIL_LINES));
                if (timed_out and step.seconds.kind == .nil) try put_text(ev, row, "note", "timed out at the bash default limit: give the step seconds=N");
            }
        }
        ran += 1;
        try set_at(ev, results, ran, value.table_value(row));
        const ok = value.truthy(get(ev, row, "ok"));
        if (lines.items.len > 0) try lines.append(ev.arena, '\n');
        try lines.print(ev.arena, "{s} {s} · exit {s} · {s}", .{ step.name, if (ok) "ok" else "FAIL", try tostring(ev, get(ev, row, "exit")), try ms_text(ev.arena, get(ev, row, "ms")) });
        if (!ok) {
            failed = step.name;
            const text = get(ev, row, "text");
            const detail = if (runner != null and text.kind == .string) try text_of(ev, text) else try last_lines(ev.arena, try text_of(ev, get(ev, row, "tail")), STEP_DETAIL_LINES);
            var it: LineIter = .{ .s = detail };
            while (it.next()) |line| try lines.print(ev.arena, "\n  {s}", .{line});
            const spill = get(ev, row, "spill");
            if (runner == null and spill.kind == .string) try lines.print(ev.arena, "\n  whole output: {s} (lines(path) reads it)", .{try text_of(ev, spill)});
            const note = get(ev, row, "note");
            if (note.kind == .string) try lines.print(ev.arena, "\n  {s}", .{try text_of(ev, note)});
        }
    }
    for (plan.items[@intCast(ran)..]) |step| {
        if (lines.items.len > 0) try lines.append(ev.arena, '\n');
        try lines.print(ev.arena, "{s} not run", .{step.name});
    }
    const title = if (failed) |name|
        try std.fmt.allocPrint(ev.arena, "steps: FAIL at {s} ({d} of {d} steps ran)", .{ name, ran, plan.items.len })
    else
        try std.fmt.allocPrint(ev.arena, "steps: ok ({d} steps)", .{plan.items.len});
    const out = try new_table(ev);
    try put(ev, out, "ok", bool_value(failed == null));
    if (failed) |name| try put_text(ev, out, "failed", name);
    try put(ev, out, "not_run", value.table_value(not_run));
    try put(ev, out, "steps", value.table_value(results));
    try put_text(ev, out, "text", try std.fmt.allocPrint(ev.arena, "{s}\n{s}", .{ title, lines.items }));
    return lib.ret1(ev, text_result(ev, out));
}

/// tail{path, n, match, regex} or tail(path): the last lines of a log, or its last matches.
fn lua_tail(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    var given = lib.arg(args, 0);
    if (given.kind == .string) {
        const t = try new_table(ev);
        try put(ev, t, "path", given);
        given = value.table_value(t);
    }
    const t = try c.named(given);
    const path = try c.required(t, "path");
    if (path.kind != .string) return c.fail("tail: path is a file path");
    const n_value = either(get(ev, t, "n"), value.int_value(30));
    if (n_value.kind != .int or n_value.u.i < 1 or n_value.u.i > TAIL_MAX) return c.fail("tail: n is a count of lines (30)");
    const n = n_value.u.i;
    const p = try quote(ev.arena, try text_of(ev, path));
    const pattern = get(ev, t, "match");
    var command: std.ArrayList(u8) = .empty;
    try command.print(ev.arena, "[ -f {s} ] || {{ echo \"no such file: \"{s}; exit 2; }}; ", .{ p, p });
    if (pattern.kind != .nil) {
        const flag: []const u8 = if (value.truthy(get(ev, t, "regex"))) "E" else "F";
        try command.print(ev.arena, "grep -n{s} -e {s} -- {s} | tail -n {d}", .{ flag, try quote(ev.arena, try tostring(ev, pattern)), p, n });
    } else {
        try command.print(ev.arena, "awk 'END{{print NR}}' {s} && tail -n {d} {s}", .{ p, n, p });
    }
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command.items);
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    const ok = value.truthy(try get_field(ev, r, "ok"));
    const items = try new_list(ev);
    var count: i64 = 0;
    var text: std.ArrayList(u8) = .empty;
    var total: ?i64 = null;
    var it: LineIter = .{ .s = output };
    if (pattern.kind == .nil) {
        const first = it.next();
        if (first != null and all_digits(first.?)) total = std.fmt.parseInt(i64, first.?, 10) catch null;
        if (!ok or total == null) return c.failf("tail: {s}", .{output});
        var got: std.ArrayList([]const u8) = .empty;
        while (it.next()) |line| try got.append(ev.arena, line);
        for (got.items, 1..) |line, i| {
            try add_line(ev, items, &count, &text, total.? - @as(i64, @intCast(got.items.len)) + @as(i64, @intCast(i)), line);
        }
    } else {
        if (!ok) return c.failf("tail: {s}", .{output});
        while (it.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (!all_digits(line[0..colon])) continue;
            const number = std.fmt.parseInt(i64, line[0..colon], 10) catch continue;
            try add_line(ev, items, &count, &text, number, line[colon + 1 ..]);
        }
    }
    const out = try new_table(ev);
    try put(ev, out, "items", value.table_value(items));
    try put_text(ev, out, "text", text.items);
    if (total) |x| try put(ev, out, "total", value.int_value(x));
    return lib.ret1(ev, text_result(ev, out));
}

/// One {line, text} item of tail and its "%6d\t%s" line.
fn add_line(ev: *Eval, items: TableId, count: *i64, text: *std.ArrayList(u8), number: i64, line: []const u8) LuaFailure!void {
    const item = try new_table(ev);
    try put(ev, item, "line", value.int_value(number));
    try put_text(ev, item, "text", line);
    count.* += 1;
    try set_at(ev, items, count.*, value.table_value(item));
    if (text.items.len > 0) try text.append(ev.arena, '\n');
    try text.print(ev.arena, "{d:>6}\t{s}", .{ @as(u64, @intCast(@max(number, 0))), line });
}

/// A whole count from 0 to WAIT_S_MAX (an integral float counts), or null.
fn whole_seconds(v: Value) ?i64 {
    const n: i64 = switch (v.kind) {
        .int => v.u.i,
        .float => if (std.math.isFinite(v.u.f) and @floor(v.u.f) == v.u.f and @abs(v.u.f) <= WAIT_S_MAX) @intFromFloat(v.u.f) else return null,
        else => return null,
    };
    return if (n >= 0 and n <= WAIT_S_MAX) n else null;
}

/// The loop of wait_for: test every `every` seconds until the test holds or `seconds` pass;
/// it prints "__FOUND__ N" or "__TIMEOUT__ N" with the seconds that passed.
fn wait_loop(arena: Allocator, test_text: []const u8, seconds: i64, every: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "s=$(date +%s); while :; do if {s}; then echo \"__FOUND__ $(( $(date +%s) - s ))\"; break; fi; if [ $(( $(date +%s) - s )) -ge {d} ]; then echo \"__TIMEOUT__ $(( $(date +%s) - s ))\"; break; fi; sleep {s}; done; ", .{ test_text, seconds, every });
}

/// wait_for{path|command|pid, match, seconds, every, regex}: polls until the log or the output
/// of the command holds match, or until the process ends. job (an owned background job) and its
/// fields are checked, but this server has no owned jobs yet.
fn lua_wait_for(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try c.named(lib.arg(args, 0));
    const seconds_value = either(get(ev, t, "seconds"), value.int_value(120));
    const every_value = either(get(ev, t, "every"), value.int_value(2));
    const seconds = whole_seconds(seconds_value);
    const every: f64 = switch (every_value.kind) {
        .int => @floatFromInt(every_value.u.i),
        .float => every_value.u.f,
        else => -1,
    };
    if (seconds == null or !(every > 0) or !std.math.isFinite(every)) return c.fail("wait_for: seconds is a whole count (120), every a positive finite number (2)");
    const path = get(ev, t, "path");
    const command = get(ev, t, "command");
    const pid = get(ev, t, "pid");
    const pattern = get(ev, t, "match");
    const job = get(ev, t, "job");
    if (job.kind != .nil) {
        if (command.kind != .nil or pid.kind != .nil) return c.fail("wait_for: job is an owned background job id; command and pid cannot bind it");
        if (pattern.kind != .string or pattern.n == 0) return c.fail("wait_for: nonempty match is required with job");
        const progress = get(ev, t, "progress");
        const max_seconds = get(ev, t, "max_seconds");
        const idle = get(ev, t, "idle_seconds");
        const max_ok = max_seconds.kind == .nil or (whole_seconds(max_seconds) != null and whole_seconds(max_seconds).? >= seconds.?);
        const idle_ok = idle.kind == .nil or progress.kind != .nil or (whole_seconds(idle) orelse 1) == 0;
        if (!max_ok or !idle_ok) return c.fail("wait_for: max_seconds is a whole count >= seconds; extensions and positive idle_seconds require progress (regex with an integer capture)");
        if (progress.kind != .nil and (progress.kind != .string or progress.n == 0)) return c.fail("wait_for: progress is a regex with an integer capture");
        return c.fail("wait_for: job is not available in this server yet (no owned background jobs)");
    }
    for ([_][]const u8{ "fail", "progress", "idle_seconds", "max_seconds" }) |field| {
        if (get(ev, t, field).kind != .nil) return c.fail("wait_for: fail/progress/idle_seconds/max_seconds require an owned job");
    }
    const modes = @as(u8, @intFromBool(path.kind != .nil)) + @intFromBool(command.kind != .nil) + @intFromBool(pid.kind != .nil);
    if (modes != 1) return c.fail(comptime "wait_for: give one of path, command or pid: " ++ SPECS.get(.wait_for).usage);
    if (pid.kind == .nil and (pattern.kind != .string or pattern.n == 0)) return c.fail("wait_for: match is required with path or command (the text to wait for)");
    if (pid.kind != .nil and (pid.kind != .int or pid.u.i < 1)) return c.fail("wait_for: pid is a process id (a whole number from 1)");
    const s = seconds.?;
    const every_text = try tostring(ev, every_value);
    const flag: []const u8 = if (value.truthy(get(ev, t, "regex"))) "-E" else "-F";
    var cmd: []const u8 = undefined;
    if (pid.kind != .nil) {
        const test_text = try std.fmt.allocPrint(ev.arena, "! ps -p {d} >/dev/null 2>&1", .{pid.u.i});
        cmd = try std.fmt.allocPrint(ev.arena, "{s}ps -o pid=,etime=,args= -p {d}", .{ try wait_loop(ev.arena, test_text, s, every_text), pid.u.i });
    } else {
        const m = try quote(ev.arena, try tostring(ev, pattern));
        if (path.kind != .nil) {
            const p = try quote(ev.arena, try tostring(ev, path));
            const test_text = try std.fmt.allocPrint(ev.arena, "grep {s} -e {s} -q -- {s} 2>/dev/null", .{ flag, m, p });
            cmd = try std.fmt.allocPrint(ev.arena, "{s}grep {s} -e {s} -n -m 1 -- {s} 2>/dev/null | sed \"s/^/__LINE__ /\"; tail -n 20 {s} 2>/dev/null", .{ try wait_loop(ev.arena, test_text, s, every_text), flag, m, p, p });
        } else {
            const run = try tostring(ev, command);
            const test_text = try std.fmt.allocPrint(ev.arena, "out=$( ({s}) 2>&1 ); printf \"%s\\n\" \"$out\" | grep {s} -e {s} -q", .{ run, flag, m });
            cmd = try std.fmt.allocPrint(ev.arena, "{s}printf \"%s\\n\" \"$out\" | grep {s} -e {s} -n -m 1 | sed \"s/^/__LINE__ /\"; printf \"%s\\n\" \"$out\" | tail -n 20", .{ try wait_loop(ev.arena, test_text, s, every_text), flag, m });
        }
    }
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", cmd);
    try put(ev, bash_args, "timeout", value.int_value(s + 30));
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    if (!value.truthy(try get_field(ev, r, "ok"))) return c.failf("wait_for: {s}", .{output});
    var it: LineIter = .{ .s = output };
    const first = it.next() orelse "";
    const found = std.mem.startsWith(u8, first, "__FOUND__ ");
    if (!found and !std.mem.startsWith(u8, first, "__TIMEOUT__ ")) return c.failf("wait_for: {s}", .{output});
    const waited = std.fmt.parseInt(i64, std.mem.trim(u8, first[std.mem.findScalar(u8, first, ' ').? + 1 ..], " \r"), 10) catch 0;
    var line: ?[]const u8 = null;
    var tail_text: std.ArrayList(u8) = .empty;
    while (it.next()) |l| {
        if (line == null and tail_text.items.len == 0 and std.mem.startsWith(u8, l, "__LINE__ ")) {
            line = l["__LINE__ ".len..];
            continue;
        }
        if (tail_text.items.len > 0) try tail_text.append(ev.arena, '\n');
        try tail_text.appendSlice(ev.arena, l);
    }
    const tail_lines = std.mem.trimEnd(u8, tail_text.items, "\n");
    var text: std.ArrayList(u8) = .empty;
    if (pid.kind != .nil) {
        try text.print(ev.arena, "pid {d} {s} after {d} s", .{ pid.u.i, if (found) "ended" else "still runs", waited });
    } else if (!found) {
        try text.print(ev.arena, "not found after {d} s", .{waited});
    } else if (line) |l| {
        try text.print(ev.arena, "found after {d} s: {s}", .{ waited, l });
    } else {
        try text.print(ev.arena, "found after {d} s", .{waited});
    }
    if (tail_lines.len > 0) try text.print(ev.arena, "\n{s}", .{tail_lines});
    const out = try new_table(ev);
    try put(ev, out, "found", bool_value(found));
    if (line) |l| try put_text(ev, out, "line", l);
    try put_text(ev, out, "reason", if (found) "matched" else "timeout");
    try put(ev, out, "seconds", value.int_value(waited));
    try put_text(ev, out, "tail", tail_lines);
    try put_text(ev, out, "text", text.items);
    return lib.ret1(ev, text_result(ev, out));
}

/// One row of ps: pid, ppid, elapsed time, resident KB and the command.
const ProcRow = struct { pid: u64, ppid: u64, etime: []const u8, rss: u64, command: []const u8 };

/// "  PID  PPID  ETIME  RSS  COMMAND", or null.
fn proc_row(line: []const u8) ?ProcRow {
    var at_byte: usize = 0;
    const pid = proc_field(line, &at_byte, true) orelse return null;
    const ppid = proc_field(line, &at_byte, true) orelse return null;
    const etime = proc_field(line, &at_byte, false) orelse return null;
    const rss = proc_field(line, &at_byte, true) orelse return null;
    const start = at_byte;
    while (at_byte < line.len and std.ascii.isWhitespace(line[at_byte])) at_byte += 1;
    if (at_byte == start) return null;
    return .{
        .pid = std.fmt.parseInt(u64, pid, 10) catch return null,
        .ppid = std.fmt.parseInt(u64, ppid, 10) catch return null,
        .etime = etime,
        .rss = std.fmt.parseInt(u64, rss, 10) catch return null,
        .command = line[at_byte..],
    };
}

/// The next field of a ps row after its spaces (the first field may have none before it).
fn proc_field(line: []const u8, at_byte: *usize, digits: bool) ?[]const u8 {
    const start = at_byte.*;
    while (at_byte.* < line.len and std.ascii.isWhitespace(line[at_byte.*])) at_byte.* += 1;
    if (start > 0 and at_byte.* == start) return null;
    const field_start = at_byte.*;
    while (at_byte.* < line.len and !std.ascii.isWhitespace(line[at_byte.*])) at_byte.* += 1;
    const field = line[field_start..at_byte.*];
    if (field.len == 0) return null;
    if (digits and !all_digits(field)) return null;
    return field;
}

/// procs{match, regex} or procs(text): the processes whose command holds the text.
fn lua_procs(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    var given = lib.arg(args, 0);
    if (given.kind == .string) {
        const t = try new_table(ev);
        try put(ev, t, "match", given);
        given = value.table_value(t);
    }
    var pattern = NIL;
    var regex = false;
    if (given.kind != .nil) {
        const t = try c.named(given);
        pattern = get(ev, t, "match");
        regex = value.truthy(get(ev, t, "regex"));
    }
    const pattern_text = try tostring(ev, pattern);
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", "ps -eo pid=,ppid=,etime=,rss=,args=");
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    if (!value.truthy(try get_field(ev, r, "ok"))) return c.failf("procs: {s}", .{output});
    const items = try new_list(ev);
    var count: usize = 0;
    var rows: std.ArrayList(u8) = .empty;
    try rows.appendSlice(ev.arena, "    pid    ppid      elapsed       rss  command");
    var it: LineIter = .{ .s = output };
    while (it.next()) |line| {
        const row = proc_row(line) orelse continue;
        if (count >= PROCS_MAX or std.mem.find(u8, row.command, "ps -eo pid=") != null) continue;
        var hit = pattern.kind == .nil;
        if (!hit and regex) {
            if (c.context.re_find.kind == .nil) return c.fail("procs: regex=true needs re.find");
            const command_value = try value.str_copy(&ev.o, ev.arena, row.command);
            const pattern_value = try value.str_copy(&ev.o, ev.arena, pattern_text);
            const found = try eval.call_value(ev, c.context.re_find, &.{ command_value, pattern_value });
            hit = found.len > 0 and found[0].kind != .nil;
        }
        if (!hit and !regex) hit = std.mem.find(u8, row.command, pattern_text) != null;
        if (!hit) continue;
        const item = try new_table(ev);
        try put(ev, item, "pid", value.int_value(@intCast(row.pid)));
        try put(ev, item, "ppid", value.int_value(@intCast(row.ppid)));
        try put_text(ev, item, "etime", row.etime);
        try put(ev, item, "rss_kb", value.int_value(@intCast(row.rss)));
        try put_text(ev, item, "command", row.command);
        count += 1;
        try set_at(ev, items, @intCast(count), value.table_value(item));
        try rows.print(ev.arena, "\n{d:>7}{d:>8}{s:>13}{d:>9} KB  {s}", .{ row.pid, row.ppid, row.etime, row.rss, row.command });
    }
    const out = try new_table(ev);
    try put(ev, out, "items", value.table_value(items));
    if (count == 0) {
        try put_text(ev, out, "text", try std.fmt.allocPrint(ev.arena, "no process holds {s}", .{pattern_text}));
    } else {
        try put_text(ev, out, "text", rows.items);
    }
    return lib.ret1(ev, text_result(ev, out));
}

/// The most parent steps stacks walks from a pid to this server.
const STACKS_DEPTH_MAX = 64;

/// The argument table of a helper that also takes one value: a string as {[string_key] = v}, a
/// number as {[number_key] = v}, nil or false as {}; any other value as it is.
fn wrapped(ev: *Eval, given: Value, string_key: ?[]const u8, number_key: ?[]const u8) LuaFailure!Value {
    const key = switch (given.kind) {
        .string => string_key,
        .int, .float => number_key,
        .nil => return value.table_value(try new_table(ev)),
        .bool => if (value.truthy(given)) null else return value.table_value(try new_table(ev)),
        else => null,
    };
    const k = key orelse return given;
    const t = try new_table(ev);
    try put(ev, t, k, given);
    return value.table_value(t);
}

/// stacks{pid=N} (or stacks(N), stacks{N}): the stack of a running process that descends from
/// this server, read with the first stack tool there is (macOS sample; Linux eu-stack or gdb;
/// Python py-spy); another pid raises.
fn lua_stacks(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    var given = try wrapped(ev, lib.arg(args, 0), null, "pid");
    if (is_table(ev, given) and get(ev, given.u.t, "pid").kind == .nil and at(ev, given.u.t, 1).kind != .nil) {
        const t = try new_table(ev);
        try put(ev, t, "pid", at(ev, given.u.t, 1));
        given = value.table_value(t);
    }
    const t = try c.named(given);
    const pid_value = try c.required(t, "pid");
    const pid: i64 = switch (pid_value.kind) {
        .int => pid_value.u.i,
        .float => if (std.math.isFinite(pid_value.u.f) and @floor(pid_value.u.f) == pid_value.u.f and @abs(pid_value.u.f) < 1 << 31) @intFromFloat(pid_value.u.f) else 0,
        else => 0,
    };
    if (pid < 1) return c.fail("stacks: pid is a process id");
    if (builtin.os.tag == .windows) return c.fail("stacks: not available on Windows in this server yet");
    const own: i64 = std.c.getpid();
    const ps_args = try new_table(ev);
    try put_text(ev, ps_args, "command", "ps -eo pid=,ppid=,etime=,rss=,args=");
    const ps = try c.call_tool("bash", value.table_value(ps_args), true);
    const ps_output_value = either(try get_field(ev, ps, "output"), try get_field(ev, ps, "text"));
    const ps_output = if (ps_output_value.kind == .nil) "" else try tostring(ev, ps_output_value);
    if (!value.truthy(try get_field(ev, ps, "ok"))) return c.failf("stacks: {s}", .{ps_output});
    var at_pid = pid;
    var depth: usize = 0;
    const owned = while (depth < STACKS_DEPTH_MAX) : (depth += 1) {
        if (at_pid == own) break true;
        if (at_pid <= 1) break false;
        var it: LineIter = .{ .s = ps_output };
        const parent = while (it.next()) |line| {
            const row = proc_row(line) orelse continue;
            if (row.pid == at_pid) break @as(i64, @intCast(row.ppid));
        } else break false;
        at_pid = parent;
    } else false;
    if (!owned) return c.failf("stacks: pid {d} is not a running process this agent started", .{pid});
    const command = try std.fmt.allocPrint(ev.arena, "{{ sample {d} 1 2>/dev/null || eu-stack -p {d} 2>/dev/null || gdb -p {d} -batch -ex 'thread apply all bt' 2>/dev/null || py-spy dump --pid {d} 2>/dev/null; }} | head -n 400", .{ pid, pid, pid, pid });
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command);
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    if (std.mem.trim(u8, output, " \t\r\n").len == 0) {
        return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, try std.fmt.allocPrint(ev.arena, "stacks: no stack for pid {d} (no tool could read it: macOS sample; Linux eu-stack or gdb; Python py-spy)", .{pid})));
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, output));
}

/// The git argument table with cwd= as dir= (when dir is not given) and show="REV" without
/// ":PATH" as rev= (when rev is not given); t itself when neither applies.
fn git_aliases(ev: *Eval, t: TableId) LuaFailure!TableId {
    const show = get(ev, t, "show");
    const cwd_as_dir = get(ev, t, "cwd").kind != .nil and get(ev, t, "dir").kind == .nil;
    const show_as_rev = show.kind == .string and std.mem.findScalar(u8, value.as_str(&ev.o, show), ':') == null and get(ev, t, "rev").kind == .nil;
    if (!cwd_as_dir and !show_as_rev) return t;
    const copy = try new_table(ev);
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        var k = next.k;
        if (k.kind == .string) {
            const name = value.as_str(&ev.o, k);
            if (cwd_as_dir and std.mem.eql(u8, name, "cwd")) k = try value.str_copy(&ev.o, ev.arena, "dir");
            if (show_as_rev and std.mem.eql(u8, name, "show")) k = try value.str_copy(&ev.o, ev.arena, "rev");
        }
        try value.raw_set(&ev.o, ev.arena, copy, k, next.v);
    }
    return copy;
}

/// A whole number field of git, or its default.
fn git_count(c: Call, t: TableId, field: []const u8, default: i64) LuaFailure!i64 {
    const v = get(c.ev, t, field);
    return switch (v.kind) {
        .nil => default,
        .int => if (v.u.i >= 0 and v.u.i <= 100_000) v.u.i else c.failf("{s}: {s} is a whole number", .{ c.name(), field }),
        else => c.failf("{s}: {s} is a whole number", .{ c.name(), field }),
    };
}

/// The shell command of a git call: show of a file, blame, one commit, a range, the work since
/// the fork point from base, or the uncommitted work; each read-only and bounded.
fn git_command(c: Call, t: TableId) LuaFailure![]const u8 {
    const ev = c.ev;
    const arena = ev.arena;
    for ([_][]const u8{ "names", "files", "audit", "symbols" }) |field| {
        if (value.truthy(get(ev, t, field))) return c.failf("{s}: {s}= is not available in this server yet", .{ c.name(), field });
    }
    const dir = get(ev, t, "dir");
    const g = if (dir.kind == .string) try std.fmt.allocPrint(arena, "git -C {s}", .{try quote(arena, value.as_str(&ev.o, dir))}) else "git";
    var scope: std.ArrayList(u8) = .empty;
    const paths = get(ev, t, "paths");
    if (is_table(ev, paths)) {
        try scope.appendSlice(arena, " --");
        var i: i64 = 1;
        // A list has fewer than 2^31 entries: the loop ends at its first nil.
        while (at(ev, paths.u.t, i).kind == .string) : (i += 1) {
            try scope.print(arena, " {s}", .{try quote(arena, value.as_str(&ev.o, at(ev, paths.u.t, i)))});
        }
    }
    const log = try git_count(c, t, "log", 5);
    const context = try git_count(c, t, "context", 3);
    const hunks = value.truthy(get(ev, t, "hunks"));
    const show = get(ev, t, "show");
    if (show.kind == .string) {
        const from = try git_count(c, t, "from", 1);
        return std.fmt.allocPrint(arena, "{s} show {s} | awk -v f={d} 'NR>=f && NR<f+400 {{printf \"%6d\\t%s\\n\", NR, $0}}'", .{ g, try quote(arena, value.as_str(&ev.o, show)), from });
    }
    const blame = get(ev, t, "blame");
    if (is_table(ev, blame)) {
        const path = get(ev, blame.u.t, "path");
        if (path.kind != .string) return c.failf("{s}: blame={{path, from?, to?}} needs a path", .{c.name()});
        const from = get(ev, blame.u.t, "from");
        const to = get(ev, blame.u.t, "to");
        const lines = if (from.kind == .int) try std.fmt.allocPrint(arena, " -L {d},{s}", .{ from.u.i, if (to.kind == .int) try std.fmt.allocPrint(arena, "{d}", .{to.u.i}) else "" }) else "";
        return std.fmt.allocPrint(arena, "{s} blame{s} -- {s} | head -n 400", .{ g, lines, try quote(arena, value.as_str(&ev.o, path)) });
    }
    var command: std.ArrayList(u8) = .empty;
    const rev = get(ev, t, "rev");
    const range = get(ev, t, "range");
    const base = get(ev, t, "base");
    var patch_of: []const u8 = undefined;
    if (rev.kind == .string) {
        const r = try quote(arena, value.as_str(&ev.o, rev));
        try command.print(arena, "{s} show --stat --format=medium {s}{s}", .{ g, r, scope.items });
        patch_of = try std.fmt.allocPrint(arena, "{s} show -U{d} --format= {s}{s}", .{ g, context, r, scope.items });
    } else if (range.kind == .string) {
        const r = try quote(arena, value.as_str(&ev.o, range));
        try command.print(arena, "{s} log --oneline -n {d} {s}{s} && {s} diff --stat {s}{s}", .{ g, log, r, scope.items, g, r, scope.items });
        patch_of = try std.fmt.allocPrint(arena, "{s} diff -U{d} {s}{s}", .{ g, context, r, scope.items });
    } else if (base.kind == .string) {
        try command.print(arena, "fork=$({s} merge-base {s} HEAD) && {s} log --oneline -n {d} \"$fork\"..HEAD && {s} diff --stat \"$fork\"{s} && {{ {s} diff --check \"$fork\"{s} || true; }}", .{ g, try quote(arena, value.as_str(&ev.o, base)), g, log, g, scope.items, g, scope.items });
        patch_of = try std.fmt.allocPrint(arena, "{s} diff -U{d} \"$fork\"{s}", .{ g, context, scope.items });
    } else {
        try command.print(arena, "{s} status --short --branch{s} && {s} log --oneline -n {d} && {s} diff --stat HEAD{s} && {{ {s} diff --check HEAD{s} || true; }}", .{ g, scope.items, g, log, g, scope.items, g, scope.items });
        patch_of = try std.fmt.allocPrint(arena, "{s} diff -U{d} HEAD{s}", .{ g, context, scope.items });
    }
    if (hunks) try command.print(arena, " && {s} | head -n 2000", .{patch_of});
    return command.items;
}

/// git{...} and git_data{...}: git commands through bash; git gives the output as text,
/// git_data {text, command}.
fn lua_git(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const given = try wrapped(ev, lib.arg(args, 0), null, null);
    const t = try c.named(if (is_table(ev, given)) value.table_value(try git_aliases(ev, given.u.t)) else given);
    const command = try git_command(c, t);
    const bash_args = try new_table(ev);
    try put_text(ev, bash_args, "command", command);
    const r = try c.call_tool("bash", value.table_value(bash_args), true);
    const output_value = either(try get_field(ev, r, "output"), try get_field(ev, r, "text"));
    const output = if (output_value.kind == .nil) "" else try tostring(ev, output_value);
    if (!value.truthy(try get_field(ev, r, "ok"))) return c.failf("{s}: {s}", .{ c.name(), output });
    switch (c.helper) {
        .git_data => {
            const out = try new_table(ev);
            try put_text(ev, out, "text", output);
            try put_text(ev, out, "command", command);
            return lib.ret1(ev, text_result(ev, out));
        },
        else => return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, output)),
    }
}

/// search{query=, in=, limit=} (or search("query")): checks its fields; the search index is
/// not in this server yet.
fn lua_search(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try c.named(try wrapped(ev, lib.arg(args, 0), "query", null));
    const query = either(either(get(ev, t, "query"), get(ev, t, "q")), get(ev, t, "text"));
    if (query.kind != .string or query.n == 0) return c.fail("search: query is required (q= and text= work too); fields: query, q, text, in, limit, k, n");
    return c.fail("search: not available in this server yet (no search index)");
}

/// lessons{about=, ...} (a string is about, a number id): checks its fields; the lesson store
/// is not in this server yet.
fn lua_lessons(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    _ = try c.named(try wrapped(ev, lib.arg(args, 0), "about", "id"));
    return c.fail("lessons: not available in this server yet (no lesson store)");
}

/// lesson{topic=, ...}: checks its fields and that a fix list holds only strings and numbers;
/// the lesson store is not in this server yet.
fn lua_lesson(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const c: Call = .of(ev, f);
    const t = try c.named(try wrapped(ev, lib.arg(args, 0), null, null));
    const fix = either(get(ev, t, "fix"), get(ev, t, "rule"));
    if (is_table(ev, fix)) {
        const count = value.raw_len(&ev.o, fix.u.t);
        var i: i64 = 1;
        while (i <= count) : (i += 1) {
            const v = at(ev, fix.u.t, i);
            switch (v.kind) {
                .string, .int, .float => {},
                else => return c.failf("invalid value ({s}) at index {d} in table for 'concat'", .{ value.type_name(v), i }),
            }
        }
    }
    return c.fail("lesson: not available in this server yet (no lesson store)");
}

/// claim's argument table: a string or a list is paths; paths= a string is a list of one.
/// null: the argument names no paths.
pub fn claim_args(ev: *Eval, given: Value) LuaFailure!?Value {
    if (given.kind == .string) {
        const list = try new_list(ev);
        try set_at(ev, list, 1, given);
        const t = try new_table(ev);
        try put(ev, t, "paths", value.table_value(list));
        return value.table_value(t);
    }
    if (!is_table(ev, given)) return null;
    const paths = get(ev, given.u.t, "paths");
    const t = try new_table(ev);
    if (paths.kind == .nil and at(ev, given.u.t, 1).kind != .nil) {
        try put(ev, t, "paths", given);
    } else if (paths.kind == .string) {
        const list = try new_list(ev);
        try set_at(ev, list, 1, paths);
        try put(ev, t, "paths", value.table_value(list));
        try put(ev, t, "priority", get(ev, given.u.t, "priority"));
    } else if (is_table(ev, paths)) {
        try put(ev, t, "paths", paths);
        try put(ev, t, "priority", get(ev, given.u.t, "priority"));
    } else return null;
    return value.table_value(t);
}

// ---- flow

/// await(v): v, or the values of v() when v is a function.
fn lua_await(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const v = lib.arg(args, 0);
    if (v.kind == .function) return eval.call_value(ev, v, &.{});
    return lib.ret1(ev, v);
}

test "codemode helpers: every helper has a usage line and a return text" {
    for (std.enums.values(Helper)) |helper| {
        const spec = SPECS.get(helper);
        try std.testing.expect(spec.usage.len > 0);
        try std.testing.expect(spec.returns.len > 0);
    }
    try std.testing.expectEqual(Helper.pick, helper_of("pick").?);
    try std.testing.expectEqual(@as(?Helper, null), helper_of("pik"));
    try std.testing.expect(is_coordination(.plan));
    try std.testing.expect(!is_coordination(.pick));
}
