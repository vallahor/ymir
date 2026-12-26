//! Permanent mechanical parity tests locking codemode's model-visible surface
//! (`description.zig`, `help.zig`, `capability_search.zig`, `hint.zig`, `static_check.zig`)
//! against the live Lua/Zig runtime (`codemode.zig`, `helpers.zig`, `git/ops.zig`,
//! `unified_*.zig`, `subagent/input_check.zig`, `query_sql.zig`).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const Parser = @import("../lua/parser.zig");
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const description = @import("description.zig");
const help = @import("help.zig");
const helpers = @import("helpers.zig");
const hint = @import("hint.zig");
const capability_search = @import("capability_search.zig");
const static_check = @import("static_check.zig");
const resume_mod = @import("resume.zig");
const unified_read = @import("unified_read.zig");
const unified_edit = @import("unified_edit.zig");
const unified_grep = @import("unified_grep.zig");
const git_report = @import("git_report.zig");
const git_ops = @import("../git/ops.zig");
const harness_catalog = @import("../harness/catalog.zig");
const subagent_module = @import("../subagent/subagent.zig");
const subagent_tools = @import("../subagent/tools.zig");
const input_check = @import("../subagent/input_check.zig");
const skill_session = @import("../runner/skill_session.zig");
const prompt_hints = @import("../prompts/hints.zig");
const prompt_guides = @import("../prompts/guides.zig");
const prompt_codemode = @import("../prompts/codemode.zig");
const prompt_system = @import("../prompts/system.zig");
const workflow_root = @import("../workflow/root.zig");
const check_tool = @import("../checks/Check.zig");
const git_state_tool = @import("../git/state_tool.zig");
const surface = @import("surface.zig");
const prompts_root = @import("../prompts/root.zig");
const prompt_topics = @import("../prompts/topics.zig");
const policy_layers = @import("../policy/layers.zig");
const FileHarness = @import("../harness/harness.zig");
const harness_agent_tools = @import("../harness/agent_tools.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const SessionCatalog = @import("../runner/session_catalog.zig").SessionCatalog;
const McpSet = @import("../mcp/tools.zig").Set;
const agent_tools = @import("../agent/tools.zig");

fn to_cm_tool(t: harness_catalog.Tool) catalog_module.Tool {
    return .{
        .name = t.name,
        .description = t.description,
        .schema_json = t.schema_json,
        .effect = switch (t.effect) {
            .read => .read,
            .write => .write,
            .process => .process,
            .agents => .agents,
        },
        .fields = t.fields,
        .path_scoped = t.path_scoped,
        .strict = true,
    };
}

const FullCatalog = struct {
    tools: []const catalog_module.Tool,

    const VTABLE: catalog_module.Catalog.VTable = .{
        .list = list_tools,
        .start = start_call,
        .wait = wait_call,
    };

    fn init(arena: Allocator) Allocator.Error!FullCatalog {
        var list: std.ArrayList(catalog_module.Tool) = .empty;
        for (harness_catalog.TOOLS) |t| try list.append(arena, to_cm_tool(t));
        try list.appendSlice(arena, &subagent_tools.TOOLS);
        try list.append(arena, skill_session.TOOL);
        try list.append(arena, check_tool.TOOL);
        try list.append(arena, git_state_tool.TOOL);
        return .{ .tools = list.items };
    }

    fn catalog(self: *const FullCatalog) catalog_module.Catalog {
        return .{
            .context = @constCast(self),
            .vtable = &VTABLE,
        };
    }

    fn list_tools(ctx: *anyopaque) []const catalog_module.Tool {
        const self: *const FullCatalog = @ptrCast(@alignCast(ctx));
        return self.tools;
    }

    fn start_call(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        return @fromBackingInt(@intCast(1));
    }

    fn wait_call(
        _: *anyopaque,
        _: catalog_module.CallId,
        arena: Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        return .{
            .text = try arena.dupe(u8, "test stub"),
            .failed = true,
        };
    }
};

fn has_field(slice: []const []const u8, needle: []const u8) bool {
    for (slice) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn check_snippet(
    arena: Allocator,
    parser: *Parser,
    tools: []const catalog_module.Tool,
    code: []const u8,
) !?[]const u8 {
    if (!(try parser.parse(code, .{}))) {
        return try arena.print("parse error: {s}", .{code});
    }
    return static_check.check(arena, &parser.ast, tools);
}

// ---------------------------------------------------------------------------
// Invariant 1: Discovery completeness (signature() & contract() + valid JSON)
// ---------------------------------------------------------------------------
test "contract parity 1: every bound global and namespace verb resolves in signature and contract" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Every help.RETURNS JSON value must parse as a non-empty JSON array.
    for (help.RETURNS.keys(), help.RETURNS.values()) |key, raw| {
        errdefer std.debug.print("invalid help.RETURNS JSON for {s}: {s}\n", .{ key, raw });
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
        try testing.expect(parsed == .array);
        try testing.expect(parsed.array.items.len >= 1);
    }

    const full = try FullCatalog.init(arena);
    var stop: std.atomic.Value(bool) = .init(false);
    const script =
        \\local skip = {
        \\  _G=true, _VERSION=true, assert=true, collectgarbage=true, coroutine=true,
        \\  debug=true, dofile=true, error=true, getmetatable=true, io=true, ipairs=true,
        \\  loadfile=true, math=true, next=true, os=true, package=true, pairs=true,
        \\  pcall=true, rawequal=true, rawget=true, rawlen=true, rawset=true, require=true,
        \\  select=true, setmetatable=true, string=true, table=true, tonumber=true,
        \\  tostring=true, type=true, utf8=true, warn=true, xpcall=true, params=true,
        \\  -- dynamic MCP server namespace and legacy direct-alias internals
        \\  mcp=true, bash=true, find=true, git_state=true,
        \\  -- test builds only (subagent/start_verbs.zig)
        \\  start_verbs=true,
        \\}
        \\local positional = {
        \\  text=true, print=true, fmt=true, pick=true, lines=true, signature=true,
        \\  contract=true, outcome=true, store=true, load=true, me=true, parent=true,
        \\  siblings=true, re=true, json=true, console=true, subagent=true, agent=true,
        \\  where=true, where_any=true, having=true, filter=true, rename=true, extend=true, pluck=true, map=true, flat_map=true, each=true, reduce=true, partition=true,
        \\  or_else=true, count=true, count_by=true, top=true, uniq=true, distinct=true, group_by=true,
        \\  sort_by=true, order_by=true, take=true, limit=true, slice=true, contains=true, agg=true, top_per=true, window=true, extract=true, union=true, concat=true, union_all=true, sum=true,
        \\  stats=true, first=true, index_by=true, keys=true, values=true, entries=true, enumerate=true,
        \\  split=true, join=true,
        \\  reject=true, drop=true, offset=true, last=true, min_by=true, max_by=true, any=true,
        \\  every=true, none=true, reverse=true, compact=true, chunk=true, zip=true,
        \\  pipe=true, join_by=true, inner_join=true, left_join=true, semi_join=true, intersect=true, anti_join=true, except=true,
        \\  range=true, iterate=true, take_while=true, scan=true,
        \\} 
        \\local namespaces = { "git", "agent", "workflow" }
        \\local checked = 0
        \\local fails = {}
        \\local function verify(name, allow_unknown_args)
        \\  local ok_s, sig = pcall(signature, name)
        \\  if not (ok_s and type(sig) == "string" and #sig > 0) then
        \\    fails[#fails + 1] = "signature failed for " .. name .. ": " .. tostring(sig)
        \\  end
        \\  local ok_c, con = pcall(contract, name)
        \\  if not (ok_c and type(con) == "table") then
        \\    fails[#fails + 1] = "contract failed for " .. name .. ": " .. tostring(con)
        \\  else
        \\    if not (type(con.returns) == "table" and #con.returns >= 1) then
        \\      fails[#fails + 1] = "contract returns empty/non-array for " .. name
        \\    end
        \\    if not allow_unknown_args and (not con.args or con.args.unknown == true) then
        \\      fails[#fails + 1] = "contract args unknown for " .. name
        \\    end
        \\  end
        \\  checked = checked + 1
        \\end
        \\for k, v in pairs(_G) do
        \\  if type(k) == "string" and not skip[k] then
        \\    if type(v) == "function" or type(v) == "table" then
        \\      verify(k, positional[k] == true)
        \\    end
        \\  end
        \\end
        \\for _, ns in ipairs(namespaces) do
        \\  local tbl = _G[ns]
        \\  assert(type(tbl) == "table", "missing namespace table: " .. ns)
        \\  for k, v in pairs(tbl) do
        \\    if type(k) == "string" and type(v) == "function" then
        \\      verify(ns .. "." .. k, false)
        \\    end
        \\  end
        \\end
        \\-- Explicit regression checks for L-02 (git returns a table) and L-05 (read strict=true)
        \\local gd = contract("git")
        \\assert(#gd.returns >= 1 and gd.returns[1].shape == "table", tostring(gd))
        \\assert(tostring(gd):find("ok", 1, true) ~= nil, tostring(gd))
        \\local rd = contract("read")
        \\if rd.args.strict ~= true then
        \\  fails[#fails + 1] = "read contract strict must be true"
        \\end
        \\assert(#fails == 0, table.concat(fails, "\n"))
        \\return tostring(checked)
    ;
    const res = try codemode.run(gpa, arena, full.catalog(), script, .{
        .stop = &stop,
        .io = testing.io,
    });
    errdefer std.debug.print("parity 1 failed:\n{s}\n", .{res.text});
    try testing.expect(!res.failed);
    const count = try std.fmt.parseInt(usize, res.text, 10);
    try testing.expect(count >= 90);
}

// ---------------------------------------------------------------------------
// Invariant 2: description.zig <-> runtime parity
// ---------------------------------------------------------------------------
test "contract parity 2: description.zig matches runtime verbs, signatures, and static_check" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try FullCatalog.init(arena);

    const forms = [_]description.Form{ .main, .orchestrator, .subagent, .oracle };
    for (forms) |form| {
        const text = try description.build(arena, .{
            .form = form,
            .tree_sitter = true,
        });
        // Zero stale vault_secret or single-file old/new edit/resume references.
        try testing.expect(std.mem.find(u8, text, "vault_secret") == null);
        try testing.expect(std.mem.find(u8, text, "edit{path, old") == null);
        try testing.expect(std.mem.find(u8, text, "old=...,new=...") == null);
        try testing.expect(std.mem.find(u8, text, "edits={{old") == null);
    }

    const main_text = try description.build(arena, .{
        .form = .main,
        .tree_sitter = true,
    });

    // Every signature("...") and contract("...") literal in description resolves.
    for ([_][]const u8{ "signature(\"", "contract(\"" }) |prefix| {
        var pos: usize = 0;
        while (std.mem.findPos(u8, main_text, pos, prefix)) |idx| {
            const start = idx + prefix.len;
            const end = std.mem.findScalarPos(u8, main_text, start, '"') orelse break;
            const arg = main_text[start..end];
            pos = end + 1;
            if (std.mem.findScalar(u8, arg, '<') != null) continue;
            // `signature("name")` is the placeholder of the discovery line.
            if (std.mem.eql(u8, arg, "name")) continue;
            const sig = try helpers.signature(arena, full.tools, arg);
            errdefer std.debug.print("description ref {s}{s}\") missing\n", .{ prefix, arg });
            try testing.expect(sig == .text);
        }
    }

    // The description names only hot verbs; the cold ones come from help() and signature().

    // Concrete Lua examples shown in description.zig must parse and pass static_check.
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    const desc_examples = [_][]const u8{
        "text(read{path=\"src/a.c\", outline=true})",
        "text(read{path=\"src/a.c\", region={line=12}})",
        "text(read{path=\"src/a.c\", symbols={\"A\", \"B\"}})",
        "text(read{path=\"src/b.c\", lines={{10, 40}, {90, 120}}})",
        "text(read{path=\"run.log\", tail=30, match=\"ERROR\"})",
        "text(grep{pattern=\"no such file\", regex=false, path=\"src\"})",
        "text(git{staged=true, hunks=true})",
        "text(http{url=\"https://example.com\", auth={mode=\"bearer\"}})",
        "text(wait_for{path=\"run.log\", match=\"EXIT\", seconds=120})",
        "text(procs{match=\"X\", regex=true})",
        "text(transcript{id=\"ID\", last=20, grep=\"ERR\"})",
        "text(steps{filters={\"name\"}, base=\"main\"})",
        "edit{path=\"src/a.c\", lines={10, 30}, replace=\"x\"}",
        "edit{path=\"src/a.c\", line=50, after=\"x\"}",
    };
    for (desc_examples) |ex| {
        const problem = try check_snippet(arena, &parser, full.tools, ex);
        errdefer std.debug.print("description example failed: {s}\n{s}\n", .{ ex, problem orelse "" });
        try testing.expectEqual(@as(?[]const u8, null), problem);
    }
}

// ---------------------------------------------------------------------------
// Invariant 3: Executable examples (help.EXAMPLES & capability_search)
// ---------------------------------------------------------------------------
test "contract parity 3: every help.EXAMPLES and capability_search example parses and passes checks" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try FullCatalog.init(arena);

    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();

    for (help.EXAMPLES.keys(), help.EXAMPLES.values()) |key, ex| {
        const problem = try check_snippet(arena, &parser, full.tools, ex);
        errdefer std.debug.print("help.EXAMPLES[{s}] failed:\n  {s}\n  -> {s}\n", .{
            key,
            ex,
            problem orelse "",
        });
        try testing.expectEqual(@as(?[]const u8, null), problem);

        if (std.mem.eql(u8, key, "continue")) {
            const f = try resume_mod.form(gpa, arena, ex);
            try testing.expect(f == .args and f.args.call == .continue_call);
        }
        if (std.mem.eql(u8, key, "resume")) {
            const f = try resume_mod.form(gpa, arena, ex);
            try testing.expect(f == .args and f.args.call == .resume_call);
            try testing.expect(std.mem.find(u8, ex, "old=") == null);
            try testing.expect(std.mem.find(u8, ex, "new=") == null);
        }
        if (std.mem.eql(u8, key, "re")) {
            try testing.expect(std.mem.find(u8, ex, "re.match(line,") != null);
            try testing.expect(std.mem.find(u8, ex, "%w") == null);
        }
        if (std.mem.eql(u8, key, "subagent")) {
            try testing.expect(std.mem.find(u8, ex, "accept=") != null);
        }
        if (std.mem.eql(u8, key, "skill")) {
            var actions: usize = 0;
            for ([_][]const u8{ "load=", "drop=", "select=", "deselect=" }) |act| {
                if (std.mem.find(u8, ex, act) != null) actions += 1;
            }
            try testing.expectEqual(@as(usize, 1), actions);
        }
    }

    for (capability_search.BUILTIN_CAPABILITIES) |entry| {
        const problem = try check_snippet(arena, &parser, full.tools, entry.example);
        errdefer std.debug.print("capability_search[{s}] example failed:\n  {s}\n  -> {s}\n", .{
            entry.name,
            entry.example,
            problem orelse "",
        });
        try testing.expectEqual(@as(?[]const u8, null), problem);

        // No bare recipe{...} calls or phantom subagent.fix prompt/repo fields.
        try testing.expect(std.mem.find(u8, entry.example, "recipe{") == null);
        try testing.expect(std.mem.find(u8, entry.signature, "recipe{") == null);
        if (std.mem.eql(u8, entry.name, "subagent.fix")) {
            try testing.expect(std.mem.find(u8, entry.signature, "prompt") == null);
            try testing.expect(std.mem.find(u8, entry.signature, "repo") == null);
        }
        if (std.mem.eql(u8, entry.name, "continue")) {
            const f = try resume_mod.form(gpa, arena, entry.example);
            try testing.expect(f == .args and f.args.call == .continue_call);
        }
        if (std.mem.eql(u8, entry.name, "resume")) {
            const f = try resume_mod.form(gpa, arena, entry.example);
            try testing.expect(f == .args and f.args.call == .resume_call);
        }
    }
}

// ---------------------------------------------------------------------------
// Invariant 4: SPECS <-> help.ARGUMENTS <-> runtime struct/enum parity
// ---------------------------------------------------------------------------
test "contract parity 4: SPECS, help.ARGUMENTS, query TopAlias, and StartVerb stay in sync" {
    // 4a. Every Helper with both SPECS.fields and help.ARGUMENTS has matching field sets.
    for (std.enums.values(helpers.Helper)) |helper| {
        const name = @tagName(helper);
        const spec = helpers.SPECS.get(helper);
        const spec_fields = spec.fields orelse continue;
        const doc_args = help.ARGUMENTS.get(name) orelse continue;

        var doc_fields: std.ArrayList([]const u8) = .empty;
        defer doc_fields.deinit(testing.allocator);
        for (doc_args.variants) |v| {
            for (v.fields) |f| {
                if (!has_field(doc_fields.items, f)) try doc_fields.append(testing.allocator, f);
            }
        }
        for (spec_fields) |sf| {
            errdefer std.debug.print("SPECS.{s} field '{s}' missing in help.ARGUMENTS\n", .{ name, sf });
            try testing.expect(has_field(doc_fields.items, sf));
        }
        for (doc_fields.items) |df| {
            const ok = has_field(spec_fields, df) or helpers.is_alias(helper, df);
            errdefer std.debug.print("help.ARGUMENTS[{s}] field '{s}' missing in SPECS\n", .{ name, df });
            try testing.expect(ok);
        }
    }

    // 4c. Every active subagent start verb's StartVerb.fields() is documented in help.ARGUMENTS.
    for (std.enums.values(subagent_module.Verb)) |verb| {
        if (verb.start_role() == null and verb != .orchestrator) continue;
        const verb_name = @tagName(verb);
        const start_verb = input_check.StartVerb.parse(verb_name) orelse
            return error.TestUnexpectedResult;
        var key_buf: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "subagent.{s}", .{verb_name}) catch unreachable;
        const args = help.ARGUMENTS.get(key) orelse {
            std.debug.print("missing help.ARGUMENTS for {s}\n", .{key});
            return error.TestUnexpectedResult;
        };
        var doc_fields: std.ArrayList([]const u8) = .empty;
        defer doc_fields.deinit(testing.allocator);
        for (args.variants) |v| {
            for (v.fields) |f| {
                if (!has_field(doc_fields.items, f)) try doc_fields.append(testing.allocator, f);
            }
        }
        const fset = start_verb.fields();
        for (std.enums.values(input_check.Field)) |field| {
            if (!fset.contains(field)) continue;
            const fname = @tagName(field);
            errdefer std.debug.print("StartVerb.{s} field '{s}' missing in help.ARGUMENTS[{s}]\n", .{
                verb_name,
                fname,
                key,
            });
            try testing.expect(has_field(doc_fields.items, fname));
        }
    }

    // 4d. SPECS.transcript.returns and SPECS.msg.returns match runtime fields.
    try testing.expect(std.mem.find(u8, helpers.SPECS.get(.transcript).returns, "items") != null);
    try testing.expect(std.mem.find(u8, helpers.SPECS.get(.transcript).returns, "messages") == null);
    try testing.expect(std.mem.find(u8, helpers.SPECS.get(.msg).returns, "resumed") != null);
    try testing.expect(std.mem.find(u8, helpers.SPECS.get(.msg).returns, "text") != null);
}

// ---------------------------------------------------------------------------
// Invariant 5: Unified read/edit/grep field parity with static_check
// ---------------------------------------------------------------------------
test "contract parity 5: static_check matches unified read, edit, and grep REQUEST_FIELDS" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try FullCatalog.init(arena);

    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();

    // 5a. static_check.BareReadField <-> unified_read.REQUEST_FIELDS (zero phantom read.batch).
    const read_catalog_fields = harness_catalog.TOOLS[0].fields;
    inline for (@typeInfo(static_check.BareReadField).@"enum".field_names) |name| {
        try testing.expect(has_field(&unified_read.REQUEST_FIELDS, name));
    }
    for (unified_read.REQUEST_FIELDS) |field| {
        const in_bare = std.meta.stringToEnum(static_check.BareReadField, field) != null;
        const in_cat = has_field(read_catalog_fields, field);
        errdefer std.debug.print("read field '{s}' missing from static_check/catalog\n", .{field});
        try testing.expect(in_bare or in_cat);
        const snippet = try arena.print("read{{path=\"a.zig\", {s}=x}}", .{field});
        const problem = try check_snippet(arena, &parser, full.tools, snippet);
        if (problem) |p| try testing.expect(std.mem.find(u8, p, "unknown field") == null);
    }
    try testing.expect(std.meta.stringToEnum(static_check.BareReadField, "batch") == null);

    // 5b. static_check.BareEditField <-> unified_edit.REQUEST_FIELDS (zero old/new/near/exact).
    inline for (@typeInfo(static_check.BareEditField).@"enum".field_names) |name| {
        try testing.expect(has_field(&unified_edit.REQUEST_FIELDS, name));
    }
    for (unified_edit.REQUEST_FIELDS) |field| {
        const in_bare = std.meta.stringToEnum(static_check.BareEditField, field) != null;
        const is_path = std.mem.eql(u8, field, "path");
        errdefer std.debug.print("edit field '{s}' missing from BareEditField\n", .{field});
        try testing.expect(in_bare or is_path);
        const snippet = try arena.print("edit{{path=\"a.zig\", {s}=x}}", .{field});
        const problem = try check_snippet(arena, &parser, full.tools, snippet);
        if (problem) |p| try testing.expect(std.mem.find(u8, p, "unknown field") == null);
    }
    for ([_][]const u8{ "old", "new", "near", "exact" }) |removed| {
        try testing.expect(std.meta.stringToEnum(static_check.BareEditField, removed) == null);
        try testing.expect(!has_field(&unified_edit.REQUEST_FIELDS, removed));
    }

    // 5c. static_check.BareGrepField <-> public Collection-first grep fields.
    const grep_public = [_][]const u8{
        "pattern", "path", "glob", "regex", "icase", "extract", "multiline", "kinds", "context", "body",
        "binary",  "huge",
    };
    inline for (@typeInfo(static_check.BareGrepField).@"enum".field_names) |name| {
        try testing.expect(has_field(&grep_public, name));
    }
    for (grep_public) |field| {
        errdefer std.debug.print("grep field '{s}' missing from BareGrepField\n", .{field});
        try testing.expect(std.meta.stringToEnum(static_check.BareGrepField, field) != null);
        const snippet = try arena.print("grep{{path=\"src\", {s}=x}}", .{field});
        const problem = try check_snippet(arena, &parser, full.tools, snippet);
        if (problem) |p| try testing.expect(std.mem.find(u8, p, "unknown field") == null);
    }
    try testing.expect(std.meta.stringToEnum(static_check.BareGrepField, "kind") == null);
    try testing.expect(std.meta.stringToEnum(static_check.BareGrepField, "where") == null);
    try testing.expect(std.meta.stringToEnum(static_check.BareGrepField, "limit") == null);
}

// ---------------------------------------------------------------------------
// Invariant 6: expect / always coverage across callable globals & namespaces
// ---------------------------------------------------------------------------
test "contract parity 6: callable globals and namespace verbs accept expect=any and always=true" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try FullCatalog.init(arena);
    var stop: std.atomic.Value(bool) = .init(false);

    const script =
        \\local pure = {
        \\  _G=true, _VERSION=true, assert=true, collectgarbage=true, coroutine=true,
        \\  debug=true, dofile=true, error=true, getmetatable=true, io=true, ipairs=true,
        \\  loadfile=true, math=true, mcp=true, next=true, os=true, package=true,
        \\  pairs=true, pcall=true, rawequal=true, rawget=true, rawlen=true, rawset=true,
        \\  require=true, select=true, setmetatable=true, string=true, table=true,
        \\  tonumber=true, tostring=true, type=true, utf8=true, warn=true, xpcall=true,
        \\  params=true,
        \\  text=true, print=true, fmt=true, pick=true, lines=true, signature=true,
        \\  contract=true, help=true, outcome=true, store=true, load=true,
        \\  me=true, parent=true, siblings=true, re=true, json=true, console=true,
        \\  -- standalone whole-script forms & stat/disk_free/non-table tools
        \\  continue=true, resume=true, bash=true, find=true, git_state=true,
        \\  -- side-effectful/wait helpers tested via pcall safely without blocking
        \\  wait=true, wait_for=true, retry=true, gate=true, steps=true, tests=true, headless=true,
        \\  procs=true, stacks=true, remove=true, disk=true, disk_free=true, stat=true,
        \\}
        \\local checked = 0
        \\local function probe(name, fn_val)
        \\  local ok, err = pcall(fn_val, {expect="any", always=true})
        \\  local s = tostring(err)
        \\  assert(s:find("unknown field expect", 1, true) == nil, name .. " rejected expect: " .. s)
        \\  assert(s:find("unknown field \"expect\"", 1, true) == nil, name .. " rejected expect: " .. s)
        \\  assert(s:find("unknown field always", 1, true) == nil, name .. " rejected always: " .. s)
        \\  assert(s:find("unknown field \"always\"", 1, true) == nil, name .. " rejected always: " .. s)
        \\  checked = checked + 1
        \\end
        \\local namespaces = { "git", "agent", "workflow" }
        \\for _, ns in ipairs(namespaces) do
        \\  local tbl = _G[ns]
        \\  for k, v in pairs(tbl) do
        \\    if type(k) == "string" and type(v) == "function" then
        \\      if ns ~= "workflow" or k ~= "wait" then
        \\        probe(ns .. "." .. k, v)
        \\      end
        \\    end
        \\  end
        \\end
        \\for k, v in pairs(_G) do
        \\  if type(k) == "string" and not pure[k] and type(v) == "function" then
        \\    probe(k, v)
        \\  end
        \\end
        \\return tostring(checked)
    ;
    const res = try codemode.run(gpa, arena, full.catalog(), script, .{
        .stop = &stop,
    });
    errdefer std.debug.print("parity 6 failed:\n{s}\n", .{res.text});
    try testing.expect(!res.failed);
    const count = try std.fmt.parseInt(usize, res.text, 10);
    try testing.expect(count >= 60);
}

// ---------------------------------------------------------------------------
// Invariant 7: Zero stale removed-syntax hints
// ---------------------------------------------------------------------------
test "contract parity 7: zero stale removed-syntax hints in helpers, hints, and errors" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try FullCatalog.init(arena);

    const forbidden = [_][]const u8{ "subagent{", "src/a.odin", "/tmp/", "ymir-prelude" };

    // Static strings in helpers, help, capability_search.
    const static_texts = [_][]const u8{
        helpers.CLAIM_USAGE,
        helpers.SPECS.get(.wait_for).usage,
        prompt_codemode.WORKFLOW_GUIDE,
    };
    for (static_texts) |t| {
        for (forbidden) |bad| {
            errdefer std.debug.print("stale '{s}' in static text: {s}\n", .{ bad, t });
            try testing.expect(std.mem.find(u8, t, bad) == null);
        }
    }
    for (help.SIGNATURES.values()) |sig| {
        for (forbidden) |bad| try testing.expect(std.mem.find(u8, sig, bad) == null);
    }
    for (help.EXAMPLES.values()) |ex| {
        for (forbidden) |bad| try testing.expect(std.mem.find(u8, ex, bad) == null);
    }
    for (capability_search.BUILTIN_CAPABILITIES) |entry| {
        for (forbidden) |bad| {
            try testing.expect(std.mem.find(u8, entry.summary, bad) == null);
            try testing.expect(std.mem.find(u8, entry.signature, bad) == null);
            try testing.expect(std.mem.find(u8, entry.example, bad) == null);
        }
    }

    // Dynamic hints & error paths.
    const h_git = try hint.hint_for(arena, "git{stat=true}", "git: unknown field stat", &.{});
    const h_run = try hint.hint_for(arena, "run{cmd='false'}", "out\n[exit 1 · 2 ms]", &.{});
    const h_str = try hint.hint_for(
        arena,
        "x = \"a\\nb",
        "[string \"codemode\"]:1: unfinished string near '\"a\\nb'",
        &.{},
    );
    const git_show = (try git_report.show_spec(arena, "HEAD")).refused;
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    const sc_stat = (try check_snippet(arena, &parser, full.tools, "git{stat=true}")).?;
    var stop: std.atomic.Value(bool) = .init(false);
    const wait_bad = try codemode.run(gpa, arena, full.catalog(), "wait(true)", .{ .stop = &stop });

    const dynamic_texts = [_][]const u8{ h_git, h_run, h_str, git_show, sc_stat, wait_bad.text };
    for (dynamic_texts) |t| {
        for (forbidden) |bad| {
            errdefer std.debug.print("stale '{s}' in dynamic text: {s}\n", .{ bad, t });
            try testing.expect(std.mem.find(u8, t, bad) == null);
        }
    }
    try testing.expect(std.mem.find(u8, h_str, "replace=[=e[...]=e]") != null);
    try testing.expect(std.mem.find(u8, sc_stat, "names=true") == null);
}

test "contract parity 8: done help matches validator and help(subagent) omits subagent{}" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try FullCatalog.init(arena);

    const sig = help.SIGNATURES.get("done") orelse return error.TestExpectedEqual;
    try testing.expect(
        std.mem.indexOf(u8, sig, "blockers?:{path:string, line:integer, why:string}[]") != null,
    );
    try testing.expect(
        std.mem.indexOf(u8, sig, "notes?:{text:string, owner:string}[]") != null,
    );
    try testing.expect(
        std.mem.indexOf(u8, sig, "verdict:\"pass\"|\"fail\"|\"unverified\"") != null,
    );

    const args = help.ARGUMENTS.get("done") orelse return error.TestExpectedEqual;
    const v = args.variants[0];
    var found_blockers = false;
    var found_notes = false;
    for (v.fields, v.types) |field, ty| {
        if (std.mem.eql(u8, field, "blockers")) {
            try testing.expectEqualStrings("{path:string, line:integer, why:string}[]", ty);
            found_blockers = true;
        }
        if (std.mem.eql(u8, field, "notes")) {
            try testing.expectEqualStrings("{text:string, owner:string}[]", ty);
            found_notes = true;
        }
    }
    try testing.expect(found_blockers and found_notes);

    // End-to-end help("workflow") points to workflow.* and never emits dead ex: subagent{}.
    var stop: std.atomic.Value(bool) = .init(false);
    const res = try codemode.run(
        gpa,
        arena,
        full.catalog(),
        "text(help(\"workflow\"))",
        .{ .stop = &stop },
    );
    try testing.expect(std.mem.indexOf(u8, res.text, "workflow.catalog{") != null);
    try testing.expect(std.mem.indexOf(u8, res.text, "workflow.start|run{") != null);
    try testing.expect(std.mem.indexOf(u8, res.text, "workflow.wait{") != null);
    try testing.expect(std.mem.indexOf(u8, res.text, "ex: subagent{}") == null);
    try testing.expect(std.mem.indexOf(u8, res.text, "ex:  subagent{}") == null);
}

fn expect_no_stale_codemode_api(text: []const u8) !void {
    const legacy_tools = [_][]const u8{
        "tools.read", "tools.edit",  "tools.write", "tools.grep",
        "tools.bash", "tools.scout", "tools.query", "tools.run",
    };
    for (legacy_tools) |pat| {
        try testing.expect(std.mem.find(u8, text, pat) == null);
    }
    var pos: usize = 0;
    while (std.mem.findPos(u8, text, pos, "read{")) |at| {
        const end = std.mem.findScalarPos(u8, text, at, '}') orelse text.len;
        const call = text[at..end];
        try testing.expect(std.mem.find(u8, call, "offset=") == null);
        pos = at + 5;
    }
    pos = 0;
    while (std.mem.findPos(u8, text, pos, "edit{")) |at| {
        const end = std.mem.findScalarPos(u8, text, at, '}') orelse text.len;
        const call = text[at..end];
        try testing.expect(std.mem.find(u8, call, "old=") == null);
        try testing.expect(std.mem.find(u8, call, "new=") == null);
        try testing.expect(std.mem.find(u8, call, "near=") == null);
        pos = at + 5;
    }
}

test "contract parity 8: prompts emit no stale codemode API shapes" {
    const sh = prompt_hints.shell;
    const shell_templates = [_][]const u8{
        sh.NAV_SED_FMT,
        sh.NAV_CAT_FMT,
        sh.NAV_HEAD_FMT,
        sh.NAV_TAIL_FMT,
        sh.NAV_GREP_FMT,
        sh.INLINE_JQ_FMT,
        sh.INLINE_SED_RANGE_FMT,
        sh.INLINE_SED_SUB_FMT,
        sh.INLINE_SED_DEFAULT_FMT,
        sh.INLINE_AWK_FMT,
    };
    for (shell_templates) |t| try expect_no_stale_codemode_api(t);
    for (sh.INLINE_PYTHON_TEXT.values) |t| try expect_no_stale_codemode_api(t);
    for (prompt_guides.TEXT.values) |t| try expect_no_stale_codemode_api(t);
    for (prompt_guides.PHASE_TEXT.values) |t| try expect_no_stale_codemode_api(t);
    for (prompt_guides.COMPOSITE_TEXT.values) |t| try expect_no_stale_codemode_api(t);

    try expect_no_stale_codemode_api(prompt_codemode.DESC_HEAD);
    try expect_no_stale_codemode_api(prompt_codemode.DIRECT_DELEGATE_MAIN);
    try expect_no_stale_codemode_api(prompt_codemode.DIRECT_DELEGATE_ORCHESTRATOR);
    try expect_no_stale_codemode_api(prompt_codemode.DIRECT_SUBAGENT_REPORT);
    try expect_no_stale_codemode_api(prompt_codemode.DIRECT_ORACLE);
    try expect_no_stale_codemode_api(prompt_codemode.done_guidance(.generic));
    try expect_no_stale_codemode_api(prompt_codemode.done_guidance(.orchestrator));
    for (std.enums.values(prompt_codemode.TaskKind)) |kind| {
        try expect_no_stale_codemode_api(prompt_codemode.done_guidance(.{ .task = kind }));
    }
    try expect_no_stale_codemode_api(prompt_system.PROMPT_HEAD);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_MAIN);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_SUBAGENT);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_ORCHESTRATOR);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_REVIEWER);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_EVAL);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_SUMMARIZE);
}

test "contract parity 9: request help, signature, and contract match runtime string decision" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try FullCatalog.init(arena);

    const sig = help.SIGNATURES.get("request") orelse return error.TestExpectedEqual;
    try testing.expect(std.mem.indexOf(u8, sig, "decision?:string") != null);
    try testing.expect(std.mem.indexOf(u8, sig, "decision?:integer") == null);

    const args = help.ARGUMENTS.get("request") orelse return error.TestExpectedEqual;
    const v = args.variants[0];
    try testing.expectEqual(v.fields.len, v.types.len);
    var found_decision = false;
    for (v.fields, v.types) |field, ty| {
        if (std.mem.eql(u8, field, "decision")) {
            try testing.expectEqualStrings("string", ty);
            found_decision = true;
        }
    }
    try testing.expect(found_decision);

    var stop: std.atomic.Value(bool) = .init(false);
    const res = try codemode.run(
        gpa,
        arena,
        full.catalog(),
        \\local s = signature("request")
        \\assert(s:find("decision?:string", 1, true), "signature mismatch: " .. s)
        \\assert(not s:find("decision?:integer", 1, true), "stale integer in signature: " .. s)
        \\local h = help("request")
        \\assert(h:find("decision?:string", 1, true), "help mismatch: " .. h)
        \\assert(not h:find("decision?:integer", 1, true), "stale integer in help: " .. h)
        \\local c = contract("request")
        \\local cs = tostring(c)
        \\assert(cs:find("decision", 1, true), "contract missing decision: " .. cs)
        \\assert(not cs:find("decision?:integer", 1, true), "stale integer in contract: " .. cs)
        \\return "ok"
    ,
        .{ .stop = &stop },
    );
    errdefer std.debug.print("parity 9 failed:\n{s}\n", .{res.text});
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("ok", res.text);
}

// ---------------------------------------------------------------------------
// Invariant 10: a disabled capability leaves none of its calls in the description
// ---------------------------------------------------------------------------
test "contract parity 10: a disabled capability leaves none of its call tokens in any form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (std.enums.values(policy_layers.Capability)) |cap| {
        var disabled: policy_layers.CapabilitySet = .empty;
        disabled.insert(cap);
        for (std.enums.values(description.Form)) |form| {
            const text = try description.build(arena, .{ .form = form, .disabled_caps = disabled });
            for (description.call_tokens(cap)) |token| {
                errdefer std.debug.print(
                    "capability {t} off, form {t}: the description holds {s}\n",
                    .{ cap, form, token },
                );
                try testing.expect(!description.has_call_token(text, token));
            }
        }
    }

    // The tokens are those of the text: with each capability on, the main form holds a token
    // of each capability that a direct piece names. No direct piece names an MCP call.
    const enabled = try description.build(arena, .{ .form = .main });
    for (std.enums.values(policy_layers.Capability)) |cap| {
        var held = false;
        for (description.call_tokens(cap)) |token| {
            if (description.has_call_token(enabled, token)) held = true;
        }
        errdefer std.debug.print("capability {t}: held {}\n", .{ cap, held });
        try testing.expectEqual(cap != .mcp, held);
    }
    try testing.expect(description.has_call_token("a run{cmd}", "run{"));
    try testing.expect(description.has_call_token("run{cmd}", "run{"));
    try testing.expect(!description.has_call_token("workflow.run{name}", "run{"));
    try testing.expect(!description.has_call_token("rerun{cmd}", "run{"));
}

// ---------------------------------------------------------------------------
// Invariant 11: each call that a prompt text shows is a call that the runtime takes
// ---------------------------------------------------------------------------

/// A call in a prompt text that the scan refuses and that stays for now. The scan fails when
/// an entry does not trigger: a fixed text takes its entry with it.
const KnownStale = struct {
    /// The declaration that holds the text.
    where: []const u8,
    /// The call as the text shows it.
    call: []const u8,
};

const KNOWN_STALE = [_]KnownStale{};

/// The verb that only a workflow program has: `workflow/runtime.zig` binds it for a stage.
const WORKFLOW_STAGE_VERB = "start";

/// The text of a removed route names the removed call on purpose.
const REMOVED_ROUTES = "prompts.coordination.route.REMOVED_TEXT";

fn names_removed_route(arena: Allocator, where: []const u8, call: surface.Call) !bool {
    if (!std.mem.eql(u8, where, REMOVED_ROUTES)) return false;
    if (call.helper != .subagent) return false;
    const Removed = prompts_root.coordination.route.Removed;
    const tag = try arena.print("subagent_{s}", .{call.verb});
    return std.meta.stringToEnum(Removed, tag) != null;
}

const PROMPT_NAMESPACE_DEPTH_MAX = 4;

const PromptScan = struct {
    arena: Allocator,
    texts: u32 = 0,
    calls: u32 = 0,
    problems: std.ArrayList([]const u8) = .empty,
    stale_seen: [KNOWN_STALE.len]bool = @splat(false),

    fn text(scan: *PromptScan, where: []const u8, bytes: []const u8) !void {
        scan.texts += 1;
        var calls: surface.Calls = .{ .text = bytes };
        while (calls.next()) |call| {
            scan.calls += 1;
            const why = try call_problem(scan.arena, call) orelse continue;
            if (try names_removed_route(scan.arena, where, call)) continue;
            const stale = for (KNOWN_STALE, 0..) |entry, index| {
                if (!std.mem.eql(u8, entry.where, where)) continue;
                if (std.mem.eql(u8, entry.call, call.text)) break index;
            } else null;
            if (stale) |index| {
                scan.stale_seen[index] = true;
                continue;
            }
            try scan.problems.append(
                scan.arena,
                try scan.arena.print("{s}: {s}: {s}", .{ where, why, call.text }),
            );
        }
    }
};

/// The names that the table of `call` can have, from the module that owns them; null: the
/// module has no list for the call.
fn foreign_takes(arena: Allocator, call: surface.Call, name: []const u8) !?bool {
    switch (call.helper) {
        .read, .grep, .edit, .http, .img => return null,
        .git, .subagent, .files, .symbols, .db => {
            const key = switch (call.helper) {
                .files => "files",
                .symbols => "symbols",
                .db => "db",
                .git => "git",
                else => try arena.print("subagent.{s}", .{call.verb}),
            };
            const arguments = help.ARGUMENTS.get(key) orelse return null;
            if (arguments.lenient) return null;
            for (arguments.variants) |variant| {
                if (has_field(variant.fields, name)) return true;
            }
            if (call.helper == .files) return helpers.is_alias(.files, name);
            if (call.helper == .db) return helpers.is_alias(.db, name);
            return false;
        },
    }
}

/// What is wrong with one call of a prompt text; null: the runtime takes it.
fn call_problem(arena: Allocator, call: surface.Call) !?[]const u8 {
    if (surface.check_keys(call)) |problem| return switch (problem) {
        .not_a_call => "not a call",
        .unclosed => "the braces do not close",
        .unknown_helper => |name| try arena.print("unknown helper {s}", .{name}),
        .unknown_field => |name| try arena.print("unknown field {s}", .{name}),
        .reserved_key => |name| try arena.print("reserved word {s} as a bare key", .{name}),
    };
    if (!call.helper.has_verb() or call.any_verb()) {
        return null;
    } else {
        const known = switch (call.helper) {
            .git => std.meta.stringToEnum(git_ops.Verb, call.verb) != null,
            .subagent => std.meta.stringToEnum(subagent_module.Verb, call.verb) != null or
                std.mem.eql(u8, call.verb, WORKFLOW_STAGE_VERB),
            .read, .grep, .edit, .http, .img, .files, .symbols, .db => true,
        };
        if (!known) return try arena.print("unknown verb {s}", .{call.verb});
    }
    var keys = call.keys();
    while (keys.next()) |key| {
        if (!key.top) continue;
        if (std.meta.stringToEnum(surface.CallOption, key.name) != null) continue;
        const takes = try foreign_takes(arena, call, key.name) orelse return null;
        if (!takes) return try arena.print("unknown field {s}", .{key.name});
    }
    return null;
}

/// A declaration of this type is one text.
fn is_text(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| switch (pointer.size) {
            .slice => pointer.child == u8,
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| array.child == u8,
                else => false,
            },
            .many, .c => false,
        },
        else => false,
    };
}

/// A declaration of this type is a list of texts: an array, a pointer to one, or a slice.
fn is_text_list(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array => |array| is_text(array.child),
        .pointer => |pointer| switch (pointer.size) {
            .slice => is_text(pointer.child),
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| is_text(array.child),
                else => false,
            },
            .many, .c => false,
        },
        else => false,
    };
}

/// A struct type with declarations only: the prompt files and the groups in them.
fn is_namespace(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| info.field_names.len == 0,
        else => false,
    };
}

/// Scans each public text of `Namespace` and of the namespaces in it: a text, a list of
/// texts, the values of an enum array and the values of a string map.
fn scan_namespace(
    comptime Namespace: type,
    comptime path: []const u8,
    comptime depth: u8,
    scan: *PromptScan,
) !void {
    if (depth > PROMPT_NAMESPACE_DEPTH_MAX) {
        @compileError("the prompt groups nest too deep: " ++ path);
    }
    inline for (@typeInfo(Namespace).@"struct".decl_names) |name| {
        const where = path ++ "." ++ name;
        const Decl = @TypeOf(@field(Namespace, name));
        if (Decl == type) {
            const Inner = @field(Namespace, name);
            if (comptime is_namespace(Inner)) try scan_namespace(Inner, where, depth + 1, scan);
        } else if (comptime is_text(Decl)) {
            try scan.text(where, @field(Namespace, name));
        } else if (comptime is_text_list(Decl)) {
            for (@field(Namespace, name)) |item| try scan.text(where, item);
        } else if (comptime @typeInfo(Decl) == .@"struct") {
            if (comptime @hasField(Decl, "values") and is_text_list(@FieldType(Decl, "values"))) {
                for (@field(Namespace, name).values) |item| try scan.text(where, item);
            } else if (comptime @hasDecl(Decl, "values") and @hasDecl(Decl, "keys")) {
                const values = @field(Namespace, name).values();
                if (comptime is_text_list(@TypeOf(values))) {
                    for (values) |item| try scan.text(where, item);
                }
            }
        }
    }
}

test "contract parity 11: each call that a prompt text shows names a helper and its fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var scan: PromptScan = .{ .arena = arena_state.allocator() };

    try scan_namespace(prompts_root, "prompts", 0, &scan);
    for (std.enums.values(prompt_topics.Topic)) |topic| {
        try scan.text("prompts.topics.card", prompt_topics.card(topic).body);
    }

    for (scan.problems.items) |problem| std.debug.print("prompt call: {s}\n", .{problem});
    try testing.expectEqual(0, scan.problems.items.len);
    for (KNOWN_STALE, scan.stale_seen) |entry, seen| {
        errdefer std.debug.print("KNOWN_STALE no longer triggers: {s}\n", .{entry.call});
        try testing.expect(seen);
    }
    // The walk reaches the prompt files: a walk that finds no text proves nothing.
    try testing.expect(scan.texts >= 200);
    try testing.expect(scan.calls >= 100);
}

test {
    _ = surface;
}

// ---------------------------------------------------------------------------
// Invariant 12/13: each read{} and grep{} mode returns the keys of its shape
// ---------------------------------------------------------------------------

/// A real tree behind a session catalog: a script's read{} and grep{} go through the routes
/// that a session uses, not through a stub.
const RouteTree = struct {
    tmp: testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    clock: SystemClock,
    harness: FileHarness,
    session: SessionCatalog,
    mcp_set: McpSet,
    stop: std.atomic.Value(bool),

    const ZIG_SOURCE =
        \\pub fn alpha() u32 {
        \\    return 1;
        \\}
        \\pub fn beta() u32 {
        \\    return 2;
        \\}
        \\
    ;

    fn init(tree: *RouteTree) !void {
        const io = testing.io;
        tree.tmp = testing.tmpDir(.{});
        errdefer tree.tmp.cleanup();
        tree.memory = .init(testing.allocator);
        errdefer tree.memory.deinit();
        const arena = tree.memory.allocator();
        const root = try tree.tmp.dir.realPathFileAlloc(io, ".", arena);
        const dir = tree.tmp.dir;
        try dir.writeFile(io, .{ .sub_path = "a.zig", .data = ZIG_SOURCE });
        try dir.writeFile(io, .{
            .sub_path = "notes.txt",
            .data = "one\ntwo alpha\nthree\nfour\n",
        });
        try dir.writeFile(io, .{ .sub_path = "data.json", .data = "{\"port\": 80}\n" });
        try dir.writeFile(io, .{ .sub_path = "rows.jsonl", .data = "{\"n\": 1}\n{\"n\": 2}\n" });
        tree.clock = SystemClock.init(io);
        tree.stop = .init(false);
        try tree.harness.init(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = tree.clock.clock(),
            .guard = .{ .kind = .passthrough, .available = false },
            .profiles = &.{null},
            .root = root,
            .home = root,
            .env = &.{"PATH=/usr/bin:/bin"},
            .spill_dir = root,
            .bash = "/bin/bash",
        });
        errdefer tree.harness.deinit();
        tree.mcp_set = try .build(arena, harness_agent_tools.of(&tree.harness), &.{});
        try tree.session.start(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = tree.clock.clock(),
            .harness = &tree.harness,
            .mcp_set = &tree.mcp_set,
            .gate = .none,
            .policy = null,
            .root = root,
            .grammar_root = try arena.print("{s}/grammar-cache", .{root}),
            .env = &.{"PATH=/usr/bin:/bin"},
            .path_env = "/usr/bin:/bin",
            .guard = .{ .kind = .passthrough, .available = false },
            .session = "s_parity",
        });
    }

    fn deinit(tree: *RouteTree) void {
        tree.session.deinit();
        tree.harness.deinit();
        tree.memory.deinit();
        tree.tmp.cleanup();
    }

    fn run(tree: *RouteTree, code: []const u8) !agent_tools.Result {
        const arena = tree.memory.allocator();
        const args = try std.json.Stringify.valueAlloc(arena, .{ .code = code }, .{});
        const call: agent_tools.Call = .{ .id = "cm", .name = "codemode", .args_json = args };
        return tree.session.tools().run(arena, call, &tree.stop);
    }
};

/// One call through the real route, the shape of its result, and the keys that a script reads
/// from it.
const RouteCase = struct {
    call: []const u8,
    shape: surface.Shape,
    keys: []const surface.ResultKey,
    /// A Lua expression over the result `r` that holds.
    check: []const u8 = "true",
};

const FILE_RESULT = [_]surface.ResultKey{ .text, .content, .lines, .total };
const DEFINITION_RESULT = [_]surface.ResultKey{ .text, .items, .total };
const BATCH_RESULT = [_]surface.ResultKey{ .text, .items, .paths };
const GREP_RESULT = [_]surface.ResultKey{ .text, .rows, .count, .more, .paths, .total, .qid };

/// What Lua's type() gives for the value of a contract key.
fn lua_type(key: surface.ResultKey) []const u8 {
    return switch (key) {
        .text, .content, .qid, .@"error" => "string",
        .lines, .items, .rows, .paths, .data => "table",
        .total, .count => "number",
        .ok, .more => "boolean",
    };
}

fn expect_route_cases(cases: []const RouteCase) !void {
    var tree: RouteTree = undefined;
    try tree.init();
    defer tree.deinit();
    const arena = tree.memory.allocator();
    for (cases) |case| {
        errdefer std.debug.print("route case: {s}\n", .{case.call});
        var code: std.ArrayList(u8) = .empty;
        try code.print(arena, "local r = {s}\n", .{case.call});
        try code.appendSlice(
            arena,
            "if type(r) ~= 'table' then error('the result is a ' .. type(r)) end\n",
        );
        for (case.keys) |key| {
            // The shape check of the route covers each key that this case reads.
            const checked = surface.result_keys(case.shape);
            try testing.expect(std.mem.findScalar(surface.ResultKey, checked, key) != null);
            try code.print(
                arena,
                "do local v = rawget(r, '{t}')\n" ++
                    "if type(v) ~= '{s}' then error('{t} is a ' .. type(v)) end end\n",
                .{ key, lua_type(key), key },
            );
        }
        try code.print(
            arena,
            "if not ({s}) then error('the check does not hold') end\nreturn 'route-ok'\n",
            .{case.check},
        );
        const result = try tree.run(code.items);
        errdefer std.debug.print("  {s}\n", .{result.text});
        try testing.expect(!result.is_error);
        try testing.expect(std.mem.find(u8, result.text, "route-ok") != null);
    }
}

test "contract parity 12: each read mode gives the keys of its shape through the real route" {
    try expect_route_cases(&.{
        .{ .call = "read{path='notes.txt'}", .shape = .read_slice, .keys = &FILE_RESULT },
        .{
            .call = "read{path='notes.txt', whole=true}",
            .shape = .read_whole,
            .keys = &FILE_RESULT,
            .check = "#r.lines == 4 and r.total == 4",
        },
        .{
            .call = "read{path='notes.txt', lines={2,3}}",
            .shape = .read_slice,
            .keys = &FILE_RESULT,
            .check = "#r.lines == 2 and r.lines[1] == 'two alpha'",
        },
        .{
            .call = "read{path='notes.txt', offset=2, limit=2}",
            .shape = .read_slice,
            .keys = &FILE_RESULT,
            .check = "#r.lines == 2 and r.lines[1] == 'two alpha'",
        },
        .{
            // `max_bytes` moves the slice off the catalog route.
            .call = "read{path='notes.txt', offset=2, limit=2, max_bytes=4000}",
            .shape = .read_slice,
            .keys = &FILE_RESULT,
            .check = "#r.lines == 2 and r.lines[1] == 'two alpha'",
        },
        .{
            .call = "read{path='notes.txt', lines={{1,2},{4,4}}}",
            .shape = .read_ranges,
            .keys = &.{ .text, .total },
        },
        .{
            .call = "read{path='notes.txt', tail=2}",
            .shape = .read_tail,
            .keys = &FILE_RESULT,
            .check = "#r.lines == 2 and r.lines[2] == 'four'",
        },
        .{
            .call = "read{path='notes.txt', match='alpha'}",
            .shape = .read_match,
            .keys = &FILE_RESULT,
        },
        .{
            .call = "read{path='notes.txt', region={line=2}}",
            .shape = .read_region,
            .keys = &.{ .text, .total },
        },
        .{
            .call = "read{path='a.zig', outline=true}",
            .shape = .read_outline,
            .keys = &DEFINITION_RESULT,
            .check = "#r.items == 2 and r.total == 6",
        },
        .{
            .call = "read{path='a.zig', outline=true, max_bytes=4000}",
            .shape = .read_outline,
            .keys = &DEFINITION_RESULT,
            .check = "#r.items == 2 and r.total == 6",
        },
        .{
            .call = "read{path='a.zig', symbol='alpha'}",
            .shape = .read_symbol,
            .keys = &DEFINITION_RESULT,
            .check = "#r.items == 1 and r.items[1].name == 'alpha' and r.total == 6",
        },
        .{
            // `max_bytes` moves the symbol read off the catalog route.
            .call = "read{path='a.zig', symbol='alpha', max_bytes=4000}",
            .shape = .read_symbol,
            .keys = &DEFINITION_RESULT,
            .check = "#r.items == 1 and r.items[1].name == 'alpha' and r.total == 6",
        },
        .{
            .call = "read{path='a.zig', symbols={'alpha','beta'}}",
            .shape = .read_symbol,
            .keys = &DEFINITION_RESULT,
            .check = "#r.items == 2",
        },
        .{
            .call = "read{paths={'a.zig','notes.txt'}}",
            .shape = .read_batch,
            .keys = &BATCH_RESULT,
            .check = "#r.items == 2 and #r.paths == 2",
        },
        .{
            .call = "read{qid=grep{pattern='alpha'}.qid}",
            .shape = .read_batch,
            .keys = &BATCH_RESULT,
            .check = "#r.items == 2",
        },
        .{
            .call = "read{path='data.json', json=true}",
            .shape = .read_json,
            .keys = &.{ .text, .content, .data, .total },
            .check = "r.data.port == 80 and #r.content > 0",
        },
        .{
            .call = "read{path='rows.jsonl', jsonl=true}",
            .shape = .read_jsonl,
            .keys = &.{ .text, .content, .rows, .items, .total },
            .check = "#r.rows == 2 and r.rows[2].n == 2 and #r.content > 0",
        },
    });
}

test "contract parity 13: each grep mode gives the keys of its shape through the real route" {
    try expect_route_cases(&.{
        .{
            .call = "grep{pattern='alpha'}",
            .shape = .grep_result,
            .keys = &GREP_RESULT,
            .check = "r.total >= 2 and #r.paths == 2",
        },
        .{
            .call = "grep{pattern='alpha', body=true}",
            .shape = .grep_result,
            .keys = &GREP_RESULT,
            .check = "#r.rows >= 2 and #r.paths == 2",
        },
        .{
            .call = "grep{pattern='alpha', context=1}",
            .shape = .grep_result,
            .keys = &GREP_RESULT,
            .check = "#r.rows >= 2 and #r.paths == 2",
        },
        .{
            .call = "grep{pattern={'alpha','beta'}}",
            .shape = .grep_result,
            .keys = &GREP_RESULT,
            .check = "#r.rows >= 3",
        },
        .{
            .call = "grep{pattern='alpha', path={'a.zig','notes.txt'}}",
            .shape = .grep_result,
            .keys = &GREP_RESULT,
            .check = "#r.paths == 2",
        },
        .{
            .call = "grep{pattern='alpha'}:where{path='a.zig'}",
            .shape = .grep_result,
            .keys = &.{ .rows, .count, .total, .more, .paths },
            .check = "r.count >= 1 and r.rows[1].path == 'a.zig'",
        },
        .{
            .call = "grep{pattern='zzz_none', expect='any'}",
            .shape = .grep_result,
            .keys = &GREP_RESULT,
            .check = "r.total == 0 and #r.rows == 0",
        },
    });
}
