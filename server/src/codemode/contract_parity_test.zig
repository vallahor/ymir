//! Permanent mechanical parity tests locking codemode's model-visible surface
//! (`description.zig`, `help.zig`, `capability_search.zig`, `hint.zig`, `static_check.zig`)
//! against the live Lua/Zig runtime (`codemode.zig`, `helpers.zig`, `git/ops.zig`,
//! `forge_helpers.zig`, `unified_*.zig`, `subagent/input_check.zig`, `query_sql.zig`).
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
const forge_helpers = @import("forge_helpers.zig");
const git_report = @import("git_report.zig");
const git_ops = @import("../git/ops.zig");
const harness_catalog = @import("../harness/catalog.zig");
const subagent_module = @import("../subagent/subagent.zig");
const subagent_tools = @import("../subagent/tools.zig");
const input_check = @import("../subagent/input_check.zig");
const lsp_tool = @import("../lsp/tool.zig");
const skill_session = @import("../runner/skill_session.zig");
const prompt_hints = @import("../prompts/hints.zig");
const prompt_guides = @import("../prompts/guides.zig");
const prompt_codemode = @import("../prompts/codemode.zig");
const prompt_system = @import("../prompts/system.zig");
const query_sql = @import("../runner/query_sql.zig");
const workflow_root = @import("../workflow/root.zig");
const check_tool = @import("../checks/Check.zig");
const git_state_tool = @import("../git/state_tool.zig");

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
        try list.append(arena, lsp_tool.TOOL);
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
        \\}
        \\local positional = {
        \\  text=true, print=true, fmt=true, pick=true, lines=true, signature=true,
        \\  contract=true, outcome=true, store=true, load=true, me=true, parent=true,
        \\  siblings=true, re=true, json=true, console=true, subagent=true, agent=true,
        \\}
        \\local namespaces = { "git", "pr", "issue", "subagent", "agent", "workflow", "recipe" }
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
        \\-- Explicit regression checks for L-02 (git.* returns array) and L-05 (read strict=true)
        \\local gd = contract("git.diff")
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
            .lsp = true,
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
        .lsp = true,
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
            const sig = try helpers.signature(arena, full.tools, arg);
            errdefer std.debug.print("description ref {s}{s}\") missing\n", .{ prefix, arg });
            try testing.expect(sig == .text);
        }
    }

    // Bidirectional verb coverage in main description for all namespace enums.
    for (std.enums.values(git_ops.Verb)) |v| {
        const name = @tagName(v);
        errdefer std.debug.print("git verb missing from description.zig: {s}\n", .{name});
        try testing.expect(std.mem.find(u8, main_text, name) != null);
    }
    for (std.enums.values(forge_helpers.PrVerb)) |v| {
        const name = @tagName(v);
        errdefer std.debug.print("pr verb missing from description.zig: {s}\n", .{name});
        try testing.expect(std.mem.find(u8, main_text, name) != null);
    }
    for (std.enums.values(forge_helpers.IssueVerb)) |v| {
        const name = @tagName(v);
        errdefer std.debug.print("issue verb missing from description.zig: {s}\n", .{name});
        try testing.expect(std.mem.find(u8, main_text, name) != null);
    }
    for (std.enums.values(subagent_module.Verb)) |v| {
        const name = @tagName(v);
        errdefer std.debug.print("subagent verb missing from description.zig: {s}\n", .{name});
        try testing.expect(std.mem.find(u8, main_text, name) != null);
    }
    for (std.enums.values(subagent_module.AgentAction)) |v| {
        const name = @tagName(v);
        errdefer std.debug.print("agent verb missing from description.zig: {s}\n", .{name});
        try testing.expect(std.mem.find(u8, main_text, name) != null);
    }
    for (std.enums.values(workflow_root.WorkflowAction)) |v| {
        const name = @tagName(v);
        errdefer std.debug.print("workflow verb missing from description.zig: {s}\n", .{name});
        try testing.expect(std.mem.find(u8, main_text, name) != null);
    }
    for ([_][]const u8{"recipe.list|save|load|run"}) |r| {
        try testing.expect(std.mem.find(u8, main_text, r) != null);
    }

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
            try testing.expect(std.mem.find(u8, ex, "re.find(line,") != null);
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

    // 4b. Every query_sql.TopAlias is accepted by helpers.is_alias(.query, ...).
    inline for (@typeInfo(query_sql.TopAlias).@"enum".field_names) |alias_name| {
        errdefer std.debug.print("query_sql.TopAlias.{s} rejected by helpers.is_alias\n", .{alias_name});
        try testing.expect(helpers.is_alias(.query, alias_name));
    }

    // 4c. Every active subagent start verb's StartVerb.fields() is documented in help.ARGUMENTS.
    for (std.enums.values(subagent_module.Verb)) |verb| {
        if (verb.start_role() == null) continue;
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

    // 5c. static_check.BareGrepField <-> unified_grep.REQUEST_FIELDS + literal/expand/body.
    const grep_all = unified_grep.REQUEST_FIELDS ++ [_][]const u8{ "literal", "expand", "body" };
    inline for (@typeInfo(static_check.BareGrepField).@"enum".field_names) |name| {
        try testing.expect(has_field(&grep_all, name));
    }
    for (grep_all) |field| {
        errdefer std.debug.print("grep field '{s}' missing from BareGrepField\n", .{field});
        try testing.expect(std.meta.stringToEnum(static_check.BareGrepField, field) != null);
        const snippet = try arena.print("grep{{path=\"src\", {s}=x}}", .{field});
        const problem = try check_snippet(arena, &parser, full.tools, snippet);
        if (problem) |p| try testing.expect(std.mem.find(u8, p, "unknown field") == null);
    }
    try testing.expect(std.meta.stringToEnum(static_check.BareGrepField, "kind") == null);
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
        \\  -- standalone whole-script forms & mark/revert/stat/disk_free/non-table tools
        \\  continue=true, resume=true, bash=true, find=true, git_state=true,
        \\  -- side-effectful/wait helpers tested via pcall safely without blocking
        \\  wait=true, wait_for=true, gate=true, steps=true, tests=true, headless=true,
        \\  procs=true, stacks=true, remove=true, disk=true, disk_free=true, stat=true,
        \\  mark=true, revert=true,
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
        \\local namespaces = { "git", "pr", "issue", "subagent", "agent", "workflow", "recipe" }
        \\for _, ns in ipairs(namespaces) do
        \\  local tbl = _G[ns]
        \\  for k, v in pairs(tbl) do
        \\    if type(k) == "string" and type(v) == "function" then
        \\      -- Skip wait/list/status/cleanup/etc. only if they could touch disk?
        \\      -- No root/coordination is wired so all fail fast without side effects.
        \\      if ns ~= "subagent" or k ~= "wait" then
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
        help.WORKFLOW_GUIDE,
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
    try testing.expect(std.mem.find(u8, h_str, "replace=[=[...]=]") != null);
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

    // End-to-end help("subagent") with full catalog must never emit dead `ex: subagent{}`.
    var stop: std.atomic.Value(bool) = .init(false);
    const res = try codemode.run(
        gpa,
        arena,
        full.catalog(),
        "text(help(\"subagent\"))",
        .{ .stop = &stop },
    );
    try testing.expect(std.mem.indexOf(u8, res.text, "subagent.code{}") != null);
    try testing.expect(std.mem.indexOf(u8, res.text, "subagent.fix{}") != null);
    try testing.expect(std.mem.indexOf(u8, res.text, "subagent.review{") != null);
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
    try expect_no_stale_codemode_api(prompt_codemode.TAIL);
    try expect_no_stale_codemode_api(prompt_codemode.ORCHESTRATOR_TAIL);
    try expect_no_stale_codemode_api(prompt_codemode.SUBAGENT_TAIL_REPORT);
    try expect_no_stale_codemode_api(prompt_codemode.ORACLE_TAIL);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_HEAD);
    try expect_no_stale_codemode_api(prompt_system.PROMPT_MAIN);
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
