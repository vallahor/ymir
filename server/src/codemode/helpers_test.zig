//! The codemode helpers against a fake catalog: one case per rule and per error text. Each
//! case is a script, the text it gives and, when it matters, the calls it makes.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const helpers = @import("helpers.zig");

const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

const READ_SCHEMA =
    \\{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"}},"required":["path"]}
;

const TOOLS = [_]Tool{
    .{ .name = "read", .description = "Read a file.", .schema_json = READ_SCHEMA, .effect = .read },
    .{ .name = "grep", .description = "", .schema_json = "{}", .effect = .read },
    .{ .name = "bash", .description = "", .schema_json = "{}", .effect = .process },
    .{ .name = "check", .description = "", .schema_json = "{}", .effect = .read },
    .{ .name = "msg", .description = "", .schema_json = "{}", .effect = .agents },
};

/// One answer of the fake: the first rule whose tool is `name` and whose argument text holds
/// `has` gives the result.
const Rule = struct { name: []const u8, has: []const u8, text: []const u8 = "", details: []const u8 = "", failed: bool = false };

const RULES = [_]Rule{
    .{ .name = "read", .has = "\"missing\"", .text = "missing: no such file", .failed = true },
    .{ .name = "read", .has = "\"a.txt\"", .details = "{\"path\":\"a.txt\",\"content\":\"l1\\nl2\\r\\nl3\\n\"}" },
    .{ .name = "read", .has = "\"b.json\"", .details = "{\"path\":\"b.json\",\"content\":\"{\\\"k\\\":[1,2]}\"}" },
    .{ .name = "read", .has = "\"c.jsonl\"", .details = "{\"path\":\"c.jsonl\",\"content\":\"{\\\"a\\\":1}\\n\\n[2]\\nnot json\\n\"}" },
    .{ .name = "grep", .has = "near", .text = "2 hits", .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":5,\"text\":\"x\"},{\"path\":\"a.zig\",\"line\":30,\"text\":\"y\"}]}" },
    .{ .name = "grep", .has = "none", .text = "No matches", .details = "{\"items\":[]}" },
    .{ .name = "read", .has = "\"region\":6", .text = "function alpha · a.zig:5-7 · 3 lines", .details = "{\"path\":\"a.zig\",\"items\":[{\"path\":\"a.zig\",\"name\":\"alpha\",\"kind\":\"function\",\"first\":5,\"last\":7,\"depth\":0}]}" },
    .{ .name = "read", .has = "\"region\":90", .text = "a.zig:90 is outside every definition", .failed = true },
    .{ .name = "read", .has = "\"path\":\"src\"", .text = "summary: 2 definitions in 2 files under src", .details = "{\"path\":\"src\",\"items\":[{\"path\":\"src/a.zig\",\"name\":\"alpha\",\"kind\":\"function\",\"first\":5,\"last\":7,\"depth\":0},{\"path\":\"src/b.zig\",\"name\":\"beta\",\"kind\":\"function\",\"first\":1,\"last\":3,\"depth\":0}]}" },
    .{ .name = "read", .has = "\"outline\":true", .text = "summary: 3 definitions in a.zig (7 lines, zig)", .details = "{\"path\":\"a.zig\",\"items\":[{\"path\":\"a.zig\",\"name\":\"S\",\"kind\":\"struct\",\"first\":1,\"last\":3,\"depth\":0},{\"path\":\"a.zig\",\"name\":\"go\",\"kind\":\"method\",\"first\":2,\"last\":2,\"depth\":1},{\"path\":\"a.zig\",\"name\":\"alpha\",\"kind\":\"function\",\"first\":5,\"last\":7,\"depth\":0}]}" },
    // refs{name='go'}: the word grep, then the same grep with expand=definition.
    .{ .name = "grep", .has = "\"expand\":\"definition\",\"limit\":5000", .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":2,\"col\":8,\"text\":\"    fn go() u32 {\",\"def\":{\"name\":\"S.go\",\"kind\":\"method\",\"first\":2,\"last\":4,\"signature\":\"fn go() u32\"}},{\"path\":\"a.zig\",\"line\":6,\"col\":7,\"text\":\"    S.go();\",\"def\":{\"name\":\"alpha\",\"kind\":\"function\",\"first\":5,\"last\":7,\"signature\":\"fn alpha() void\"}}],\"outside\":[\"b.zig:1:const x = go;\"],\"truncated\":false}" },
    .{ .name = "grep", .has = "\"limit\":5000", .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":2,\"col\":8,\"text\":\"    fn go() u32 {\"},{\"path\":\"a.zig\",\"line\":6,\"col\":7,\"text\":\"    S.go();\"},{\"path\":\"b.zig\",\"line\":1,\"col\":11,\"text\":\"const x = go;\"}],\"truncated\":false}" },
    // where{text='four', max=2}: four definitions, one hit each.
    .{ .name = "grep", .has = "definition\",\"limit\":2000,\"literal\":true,\"path\":\".\",\"pattern\":\"four\"", .details = "{\"items\":[" ++
        "{\"path\":\"a.zig\",\"line\":2,\"col\":5,\"text\":\"four\",\"def\":{\"name\":\"f1\",\"kind\":\"function\",\"first\":1,\"last\":2,\"signature\":\"fn f1() void\"}}," ++
        "{\"path\":\"a.zig\",\"line\":4,\"col\":5,\"text\":\"four\",\"def\":{\"name\":\"f2\",\"kind\":\"function\",\"first\":3,\"last\":4,\"signature\":\"fn f2() void\"}}," ++
        "{\"path\":\"a.zig\",\"line\":6,\"col\":5,\"text\":\"four\",\"def\":{\"name\":\"f3\",\"kind\":\"function\",\"first\":5,\"last\":6,\"signature\":\"fn f3() void\"}}," ++
        "{\"path\":\"a.zig\",\"line\":8,\"col\":5,\"text\":\"four\",\"def\":{\"name\":\"f4\",\"kind\":\"function\",\"first\":7,\"last\":8,\"signature\":\"fn f4() void\"}}],\"outside\":[]}" },
    .{ .name = "grep", .has = "\"pattern\":\"four\"", .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":2,\"col\":5,\"text\":\"    four\"},{\"path\":\"a.zig\",\"line\":4,\"col\":5,\"text\":\"    four\"},{\"path\":\"a.zig\",\"line\":6,\"col\":5,\"text\":\"    four\"},{\"path\":\"a.zig\",\"line\":8,\"col\":5,\"text\":\"    four\"}]}" },
    // where{text='go'}: two hits in alpha, one outside.
    .{ .name = "grep", .has = "\"expand\":\"definition\",\"limit\":2000", .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":6,\"col\":5,\"text\":\"    go();\",\"def\":{\"name\":\"alpha\",\"kind\":\"function\",\"first\":5,\"last\":7,\"signature\":\"fn alpha() void\"}},{\"path\":\"a.zig\",\"line\":7,\"col\":1,\"text\":\"go\",\"def\":{\"name\":\"alpha\",\"kind\":\"function\",\"first\":5,\"last\":7,\"signature\":\"fn alpha() void\"}}],\"outside\":[\"b.zig:1:go\"],\"truncated\":false}" },
    .{ .name = "grep", .has = "\"limit\":2000", .text = "3 hits", .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":6,\"col\":5,\"text\":\"    go();\"},{\"path\":\"a.zig\",\"line\":7,\"col\":1,\"text\":\"go\"},{\"path\":\"b.zig\",\"line\":1,\"col\":1,\"text\":\"go\"}],\"truncated\":false}" },
    .{ .name = "read", .has = "\"limit\":3,\"offset\":5", .details = "{\"path\":\"a.zig\",\"first\":5,\"last\":7,\"total\":7,\"lines\":[\"fn alpha() void {\",\"    go();\",\"go\"]}" },
    .{ .name = "check", .has = "a.zig", .text = "1 error", .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":1}]}", .failed = true },
    .{ .name = "bash", .has = "-ge 1 ]", .text = "__TIMEOUT__ 1\nlog a", .details = "{\"exit\":0}" },
    .{ .name = "bash", .has = "__FOUND__", .text = "__FOUND__ 2\n__LINE__ 7:ready now\nlog a\nlog b", .details = "{\"exit\":0}" },
    .{ .name = "bash", .has = "awk", .text = "12\nalpha\nbeta", .details = "{\"exit\":0}" },
    .{ .name = "bash", .has = "grep -n", .text = "4:foo one\n9:foo two", .details = "{\"exit\":0}" },
    .{ .name = "bash", .has = "ps -eo", .text = "  101     1 01:02:03  2048 /usr/bin/ymir --serve\n  202   101    00:05   512 sleep 30\n  303   101    00:01    64 ps -eo pid=,ppid=,etime=,rss=,args=", .details = "{\"exit\":0}" },
    .{ .name = "bash", .has = "make fail", .text = "err1\nerr2", .details = "{\"exit\":2}", .failed = true },
    .{ .name = "bash", .has = "", .text = "built", .details = "{\"exit\":0}" },
};

fn answer(arena: Allocator, name: []const u8, args: []const u8) Allocator.Error!Result {
    for (RULES) |rule| {
        if (std.mem.eql(u8, rule.name, name) and std.mem.find(u8, args, rule.has) != null) {
            return .{ .text = rule.text, .details_json = rule.details, .failed = rule.failed };
        }
    }
    return .{ .text = try std.fmt.allocPrint(arena, "{s} {s}", .{ name, args }) };
}

const Fake = struct {
    arena: Allocator,
    calls: std.ArrayList(u8) = .empty,
    results: std.ArrayList(Result) = .empty,

    fn catalog(fake: *Fake) catalog_module.Catalog {
        return .{ .context = fake, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(_: *anyopaque) []const Tool {
        return &TOOLS;
    }

    fn start(context: *anyopaque, name: []const u8, args_json: []const u8, structured: bool, stop: *const std.atomic.Value(bool)) catalog_module.StartError!CallId {
        _ = structured;
        _ = stop;
        const fake: *Fake = @ptrCast(@alignCast(context));
        try fake.calls.print(fake.arena, "{s} {s}\n", .{ name, args_json });
        const id: CallId = @fromBackingInt(@intCast(fake.results.items.len));
        try fake.results.append(fake.arena, try answer(fake.arena, name, args_json));
        return id;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const fake: *Fake = @ptrCast(@alignCast(context));
        const r = fake.results.items[@backingInt(id)];
        return .{ .text = try arena.dupe(u8, r.text), .details_json = try arena.dupe(u8, r.details_json), .failed = r.failed };
    }
};

/// The coordination interface of a test: it keeps the last call and answers with details.
const Desk = struct {
    arena: Allocator,
    seen: []const u8 = "",

    fn coordination(desk: *Desk) helpers.Coordination {
        return .{ .context = desk, .call = call };
    }

    fn call(context: *anyopaque, arena: Allocator, helper: helpers.Helper, args_json: []const u8) Allocator.Error!Result {
        const desk: *Desk = @ptrCast(@alignCast(context));
        desk.seen = try std.fmt.allocPrint(desk.arena, "{s} {s}", .{ @tagName(helper), args_json });
        return .{ .text = try arena.dupe(u8, "sent"), .details_json = try arena.dupe(u8, "{\"id\":3,\"state\":\"queued\"}") };
    }
};

/// A script, the text it gives and, when not null, the calls it makes ("name args" lines).
const Case = struct { source: []const u8, text: []const u8, calls: ?[]const u8 = null };

/// Runs each case on a fresh fake; every case that differs is printed, then the count fails.
fn expect_cases(cases: []const Case) !void {
    var differ: u32 = 0;
    for (cases) |c| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var fake: Fake = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        const result = try codemode.run(testing.allocator, arena, fake.catalog(), c.source, .{ .stop = &stop });
        const same_text = std.mem.eql(u8, c.text, result.text);
        const same_calls = if (c.calls) |calls| std.mem.eql(u8, calls, fake.calls.items) else true;
        if (same_text and same_calls) continue;
        differ += 1;
        std.debug.print("helpers case differs: {s}\n  want: {f}\n  got:  {f}\n  calls want: {f}\n  calls got:  {f}\n", .{
            c.source,
            std.zig.fmtString(c.text),
            std.zig.fmtString(result.text),
            std.zig.fmtString(c.calls orelse ""),
            std.zig.fmtString(fake.calls.items),
        });
    }
    try testing.expectEqual(@as(u32, 0), differ);
}

test "codemode helpers: pick keeps the fields of each item" {
    try expect_cases(&.{
        .{ .source = "local r = pick({items={{path='a',line=1,text='x',col=3}}, total=9}, {'text'}) return tostring(r)..' | '..json.encode(r)", .text = "a:1 text=x | {\"items\":[{\"line\":1,\"path\":\"a\",\"text\":\"x\"}],\"shown\":1,\"text\":\"a:1 text=x\",\"total\":9,\"truncated\":false}" },
        .{ .source = "return tostring(pick({{a=1},{a=2},{a=3}}, 'a', 2))", .text = "a=1\na=2\n[1 more: max=2]" },
        .{ .source = "return tostring(pick({ok=true, passed=3}, {'ok'}))", .text = "ok=true" },
        .{ .source = "return tostring(pick({items={}, truncated=true}, {'a'}).truncated)", .text = "true" },
        .{ .source = "return select(2, pcall(pick, 'x', {'a'}))", .text = helpers.PICK_USAGE },
        .{ .source = "return select(2, pcall(pick, {}, {}))", .text = helpers.PICK_USAGE ++ "; give the fields to keep" },
        .{ .source = "return select(2, pcall(pick, {}, {'a'}, 0))", .text = "pick: max is an integer from 1" },
        .{ .source = "return select(2, pcall(pick, {5}, {'a'}))", .text = helpers.PICK_USAGE ++ "; item 1 is a number" },
        .{ .source = "return select(2, pcall(pick, {items={{a=1}}}, {'zz'}))", .text = "pick: unknown field zz; fields: a, after, before, col, def, depth, kind, label, last, line, parent, path, signature, source, symbol, symbol_kind, text" },
        .{ .source = "return tostring(pick(json.null, {'path'}).total)", .text = "0" },
        .{ .source = "return tostring(pick({items={}, more=json.null}, {'a'}).truncated)", .text = "true" },
    });
}

test "codemode helpers: lines, read_json and jsonl read exact bytes" {
    try expect_cases(&.{
        .{ .source = "local t = {} for l, n in lines('a.txt') do t[#t+1] = n..'='..l end return table.concat(t, ',')", .text = "1=l1,2=l2,3=l3", .calls = "read {\"path\":\"a.txt\",\"raw\":true}\n" },
        .{ .source = "local t = {} for l in lines('x\\ny') do t[#t+1] = l end return table.concat(t, ',')", .text = "x,y", .calls = "" },
        .{ .source = "return select(2, pcall(lines, 'missing'))", .text = "lines(missing): missing: no such file" },
        .{ .source = "return select(2, pcall(lines, 5))", .text = "lines(number): a path string is required" },
        .{ .source = "return select(2, pcall(read_json, nil))", .text = "read_json(nil): a path string is required" },
        .{ .source = "local ok, e = pcall(function() return read_all('') end) return e", .text = "[string \"codemode\"]:1: read_all(): a path string is required" },
        .{ .source = "return json.encode(read_json('b.json'))", .text = "{\"k\":[1,2]}" },
        .{ .source = "return (select(2, pcall(read_json, 'c.jsonl')):match('^read_json%(c.jsonl%): '))", .text = "read_json(c.jsonl): " },
        .{ .source = "local j = jsonl('c.jsonl') return json.encode(j[1])..' '..json.encode(j[2])", .text = "{\"a\":1} [2]" },
        .{ .source = "local n = 0 local ok, e = pcall(function() for v in jsonl('c.jsonl') do n = n + 1 end end) return n..' '..e:match('jsonl.*')", .text = "2 jsonl(c.jsonl) line 4: JSON decode failed" },
    });
}

test "codemode helpers: read_lines gives the numbered lines and the lines past the end" {
    try expect_cases(&.{
        .{ .source = "return read_lines{path='a.txt', lines={3, '1-2', 5}}", .text = "     1\tl1\n     2\tl2\n     3\tl3\n[past the end (3 lines): 5]", .calls = "read {\"path\":\"a.txt\",\"raw\":true}\n" },
        .{ .source = "return read_lines{path='a.txt', lines=' 2 - 3 '}", .text = "     2\tl2\n     3\tl3" },
        .{ .source = "return select(2, pcall(read_lines, {path='a.txt', lines={0}}))", .text = "read_lines: 0 is no line or range; lines={12, \"40-45\"}" },
        .{ .source = "return select(2, pcall(read_lines, {path='a.txt', lines='3-1'}))", .text = "read_lines: 3-1 is no line or range; lines={12, \"40-45\"}" },
        .{ .source = "return select(2, pcall(read_lines, {path='a.txt', lines='1-401'}))", .text = "read_lines: more than 400 lines; ask for fewer" },
        .{ .source = "return select(2, pcall(read_lines, {path='', lines=1}))", .text = "read_lines{path=\"src/a.c\", lines={12, \"40-45\"}}: path is a file" },
        .{ .source = "return select(2, pcall(read_lines, {path='a.txt'}))", .text = "read_lines: lines is required; fields: path, lines" },
        .{ .source = "return select(2, pcall(read_lines, 'a.txt'))", .text = "read_lines{...}: give a table with fields path, lines" },
        .{ .source = "local t = {path='a.txt', lines=1, zz=1} return select(2, pcall(read_lines, t))", .text = "read_lines: unknown field zz; fields: path, lines" },
        .{ .source = "local t = {path='a.txt', 1} return select(2, pcall(read_lines, t))", .text = "read_lines: every argument needs a name, as in {path=...}; fields: path, lines" },
    });
}

test "codemode helpers: around reads a window around each match" {
    try expect_cases(&.{
        .{
            .source = "return around{path='a.zig', pattern='near', before=1, after=2}",
            .text = "read {\"limit\":4,\"offset\":4,\"path\":\"a.zig\"}\n…\nread {\"limit\":4,\"offset\":29,\"path\":\"a.zig\"}",
            .calls = "grep {\"limit\":20,\"path\":\"a.zig\",\"pattern\":\"near\"}\nread {\"limit\":4,\"offset\":4,\"path\":\"a.zig\"}\nread {\"limit\":4,\"offset\":29,\"path\":\"a.zig\"}\n",
        },
        .{ .source = "return around{path='a.zig', pattern='none'}", .text = "No matches" },
        .{ .source = "return select(2, pcall(around, 5))", .text = "around{path=\"src/a.odin\", pattern=[=[name]=], before=3, after=12, max=20}" },
        .{ .source = "return select(2, pcall(around, {path='a.zig', pattern='near', before={}}))", .text = "around: before is a count of lines (3)" },
        // called from Lua code, a helper's error names the line of the call
        .{ .source = "local ok, e = pcall(function()\n  return around{path='a.zig', pattern='near', max='x'}\nend) return e", .text = "[string \"codemode\"]:2: around: max is a count of lines (20)" },
    });
}

test "codemode helpers: region reads the definition that holds the line" {
    try expect_cases(&.{
        .{ .source = "local r = region{path='a.zig', line=6} return tostring(r)..' | '..r.items[1].name", .text = "function alpha · a.zig:5-7 · 3 lines | alpha", .calls = "read {\"path\":\"a.zig\",\"region\":6}\n" },
        .{ .source = "return select(2, pcall(region, {path='a.zig', line=90}))", .text = "region: a.zig:90 is outside every definition" },
        .{ .source = "return select(2, pcall(region, {path='a.zig', line=0}))", .text = "region: line is a line number from 1; region{path=\"src/a.odin\", line=120}" },
        .{ .source = "return select(2, pcall(region, 'a.zig'))", .text = "region{path=\"src/a.odin\", line=120}" },
    });
}

test "codemode helpers: outline lists the definitions and keeps the kinds asked for" {
    try expect_cases(&.{
        .{ .source = "local r = outline{path='a.zig'} return tostring(r)..' | '..#r.items", .text = "summary: 3 definitions in a.zig (7 lines, zig) | 3", .calls = "read {\"outline\":true,\"path\":\"a.zig\"}\n" },
        .{ .source = "local r = outline{path='a.zig', kinds={'function','method'}} return tostring(r)..'|'..#r.items", .text = "\"a.zig\"[2]{lines,kind,name}:\n  2-2,method,go\n  5-7,function,alpha\n|2" },
        .{ .source = "return tostring(outline{path='a.zig', kinds='test'})", .text = "a.zig: no definition of those kinds\n" },
        // Only the first group has the field header.
        .{ .source = "return tostring(outline{path='src', kinds='function'})", .text = "\"src/a.zig\"[1]{lines,kind,name}:\n  5-7,function,alpha\n\"src/b.zig\"[1]:\n  1-3,function,beta\n" },
        .{ .source = "return select(2, pcall(outline, {path='a.zig', kinds='fn'}))", .text = "outline: unknown kind fn; kinds: function, method, procedure, type, class, constant, test, module, macro, heading, struct, enum, union, interface, variable, section" },
    });
}

test "codemode helpers: refs lists each use with its kind and definition, and sums them per file" {
    try expect_cases(&.{
        .{
            .source = "local r = refs{name='go', path='src'} return tostring(r)",
            // The head; rows path:line:col kind[ in Def]: text; a use on its definition's line is
            // the definition, a ( after the name a call.
            .text = "refs of go (tree-sitter, by name): 3 in 2 of 2 files\na.zig:2:8 definition: fn go() u32 {\na.zig:6:7 call in alpha: S.go();\nb.zig:1:11 use: const x = go;",
            .calls = "grep {\"limit\":5000,\"path\":\"src\",\"pattern\":\"\\\\bgo\\\\b\"}\ngrep {\"expand\":\"definition\",\"limit\":5000,\"path\":\"src\",\"pattern\":\"\\\\bgo\\\\b\"}\n",
        },
        // The summary: per file, most first; the source is tree-sitter with no language server.
        .{ .source = "return refs{name='go', path='src'}.summary", .text = "3 references of go in 2 files (tree-sitter): a.zig 2 (1 def, 1 call, 0 use); b.zig 1 (0 def, 0 call, 1 use)" },
        .{ .source = "local r = refs{name='go', path='src'} return r.source..' '..r.items[2].symbol..' '..r.by_file[1].path", .text = "tree-sitter alpha a.zig" },
        .{ .source = "return select(2, pcall(refs, {name='S.go'}))", .text = "refs{name=\"parse_args\", path=\"src\"}: name is one identifier" },
        .{ .source = "return select(2, pcall(refs, {name=''}))", .text = "refs{name=\"parse_args\", path=\"src\"}: name is one identifier" },
        // The structured fields: the files searched, none skipped, a complete search.
        .{ .source = "local r = refs{name='go', path='src'} return r.files..' '..#r.skipped..' '..tostring(r.partial)", .text = "2 0 false" },
        .{ .source = "return select(2, pcall(refs, {path='src'}))", .text = "refs: name is required; fields: name, path" },
    });
}

test "codemode helpers: where groups the hits by their definitions, bodies when few" {
    try expect_cases(&.{
        .{
            // The head, one row per definition with its hit lines, its body (3 definitions or
            // fewer), then the hits outside every definition.
            .source = "local r = where{text='go', path='.'} return tostring(r)..'|'..#r.items..' '..r.items[1].kind..' '..#r.outside",
            .text = "where \"go\": 3 hits in 1 definition (tree-sitter), 1 outside any\nalpha (function) a.zig:5-7\n  hits at line 6, 7\n     5\tfn alpha() void {\n     6\t    go();\n     7\tgo\noutside any definition:\nb.zig:1: go|1 function 1",
            .calls = "grep {\"limit\":2000,\"literal\":true,\"path\":\".\",\"pattern\":\"go\"}\ngrep {\"expand\":\"definition\",\"limit\":2000,\"literal\":true,\"path\":\".\",\"pattern\":\"go\"}\nread {\"limit\":3,\"offset\":5,\"path\":\"a.zig\"}\n",
        },
        // More than 3 definitions: the signature and the hit lines, no body; max= cuts the list.
        .{
            .source = "return tostring(where{text='four', max=2})",
            .text = "where \"four\": 4 hits in 4 definitions (tree-sitter)\nf1 (function) a.zig:1-2\n  fn f1() void\n  2: four\nf2 (function) a.zig:3-4\n  fn f2() void\n  4: four\n… 2 more definitions (max= or path= narrows; structured=true gives all)",
        },
        .{ .source = "return tostring(where{text='none'})", .text = "No matches" },
        .{ .source = "return select(2, pcall(where, {text=''}))", .text = "where{text=\"no such file\", path=\"src\"}: text is the literal text to find" },
    });
}

test "codemode helpers: fmt, signature and contract" {
    try expect_cases(&.{
        .{ .source = "return fmt('%d-%s', 1, 'a')", .text = "1-a" },
        .{ .source = "return signature('pick')", .text = helpers.PICK_USAGE ++ " -> {items, shown, text, total?, truncated}" },
        .{ .source = "return signature('read')", .text = "tools.read{offset?:integer, path:string}: Read a file." },
        .{ .source = "return signature('tools.read')", .text = "tools.read{offset?:integer, path:string}: Read a file." },
        .{ .source = "return select(2, pcall(signature, 5))", .text = "signature(\"read\"): give a tool or helper name" },
        .{ .source = "return select(2, pcall(signature, 'nope'))", .text = "signature(nope): no tool or helper of that name" },
        .{ .source = "local c = contract('tail') return c.kind..' '..table.concat(c.fields, ',')..' '..tostring(c.positional)", .text = "helper path,n,match,regex false" },
        .{ .source = "local c = contract('lines') return c.kind..' '..#c.fields..' '..tostring(c.positional)", .text = "helper 0 true" },
        .{ .source = "local c = contract('read') return c.kind..' '..c.name..' '..table.concat(c.fields, ',')..' '..table.concat(c.required, ',')", .text = "tool tools.read offset,path path" },
        .{ .source = "return select(2, pcall(contract))", .text = "contract(\"read\"): give a tool or helper name" },
    });
}

test "codemode helpers: check runs the check tool, the others say they are not available" {
    try expect_cases(&.{
        .{ .source = "local ok, t, items = check{paths={'a.zig'}} return tostring(ok)..' '..t..' '..#items", .text = "false 1 error 1", .calls = "check {\"paths\":[\"a.zig\"]}\n" },
        .{ .source = "local ok = check('a.zig') return tostring(ok)", .text = "false", .calls = "check {\"paths\":[\"a.zig\"]}\n" },
        .{ .source = "return select(2, pcall(tests, {}))", .text = "tests: not available in this server yet (no tests tool)" },
        .{ .source = "return select(2, pcall(gate, {}))", .text = "gate: not available in this server yet (no gate tool)" },
        .{ .source = "return select(2, pcall(headless, {}))", .text = "headless: not available in this server yet (no headless tool)" },
    });
}

const STEPS_USAGE = "steps{{\"build\", \"make\"}, {\"test\", \"make test\", seconds=600}, \"make lint\", seconds=N}: name and command per step";

test "codemode helpers: steps runs each command until one fails" {
    try expect_cases(&.{
        .{
            .source = "return tostring(steps{{'build', 'make', seconds=60}, 'make lint'})",
            .text = "steps: ok (2 steps)\nbuild ok · exit 0\nmake ok · exit 0",
            .calls = "bash {\"command\":\"make\",\"timeout\":60}\nbash {\"command\":\"make lint\"}\n",
        },
        .{
            .source = "local r = steps{{'t', 'make fail'}, 'make'} return tostring(r)..' | '..tostring(r.ok)..' '..r.failed..' '..r.not_run[1]",
            .text = "steps: FAIL at t (1 of 2 steps ran)\nt FAIL · exit 2\n  err1\n  err2\nmake not run | false t make",
            .calls = "bash {\"command\":\"make fail\"}\n",
        },
        .{ .source = "return tostring(steps{{name='n', run='make'}})", .text = "steps: ok (1 steps)\nn ok · exit 0" },
        .{ .source = "return select(2, pcall(steps, {}))", .text = STEPS_USAGE },
        .{ .source = "local s = {'make', zzz=1} return select(2, pcall(steps, s))", .text = "steps: unknown field zzz; " ++ STEPS_USAGE },
        .{ .source = "return select(2, pcall(steps, {{name='x'}}))", .text = "steps: step 1 has no command; " ++ STEPS_USAGE },
        .{ .source = "return select(2, pcall(steps, {5}))", .text = STEPS_USAGE },
    });
}

test "codemode helpers: tail, wait_for and procs read a log and the processes" {
    try expect_cases(&.{
        .{
            .source = "local r = tail('run.log') return tostring(r)..' | '..r.total",
            .text = "    11\talpha\n    12\tbeta | 12",
            .calls = "bash {\"command\":\"[ -f 'run.log' ] || { echo \\\"no such file: \\\"'run.log'; exit 2; }; awk 'END{print NR}' 'run.log' && tail -n 30 'run.log'\"}\n",
        },
        .{
            .source = "return tostring(tail{path='run.log', n=5, match='foo'})",
            .text = "     4\tfoo one\n     9\tfoo two",
            .calls = "bash {\"command\":\"[ -f 'run.log' ] || { echo \\\"no such file: \\\"'run.log'; exit 2; }; grep -nF -e 'foo' -- 'run.log' | tail -n 5\"}\n",
        },
        .{ .source = "return select(2, pcall(tail, {path='run.log', n=0}))", .text = "tail: n is a count of lines (30)" },
        .{ .source = "return select(2, pcall(tail, {}))", .text = "tail: path is required; fields: path, n, match, regex" },
        .{ .source = "return select(2, pcall(tail, {path=5}))", .text = "tail: path is a file path" },
        // a key one edit from a field that is not given is taken as that field
        .{ .source = "local t = {pth='run.log'} return tostring(tail(t))", .text = "    11\talpha\n    12\tbeta" },
        .{
            .source = "local r = wait_for{path='/tmp/run.log', match='ready'} return tostring(r)..' | '..r.line..' '..r.reason..' '..r.seconds",
            .text = "found after 2 s: 7:ready now\nlog a\nlog b | 7:ready now matched 2",
            .calls = "bash {\"command\":\"s=$(date +%s); while :; do if grep -F -e 'ready' -q -- '/tmp/run.log' 2>/dev/null; then echo \\\"__FOUND__ $(( $(date +%s) - s ))\\\"; break; fi; if [ $(( $(date +%s) - s )) -ge 120 ]; then echo \\\"__TIMEOUT__ $(( $(date +%s) - s ))\\\"; break; fi; sleep 2; done; grep -F -e 'ready' -n -m 1 -- '/tmp/run.log' 2>/dev/null | sed \\\"s/^/__LINE__ /\\\"; tail -n 20 '/tmp/run.log' 2>/dev/null\",\"timeout\":150}\n",
        },
        .{
            .source = "return tostring(wait_for{command='make', match='done', seconds=5, every=0.5})",
            .text = "found after 2 s: 7:ready now\nlog a\nlog b",
            .calls = "bash {\"command\":\"s=$(date +%s); while :; do if out=$( (make) 2>&1 ); printf \\\"%s\\\\n\\\" \\\"$out\\\" | grep -F -e 'done' -q; then echo \\\"__FOUND__ $(( $(date +%s) - s ))\\\"; break; fi; if [ $(( $(date +%s) - s )) -ge 5 ]; then echo \\\"__TIMEOUT__ $(( $(date +%s) - s ))\\\"; break; fi; sleep 0.5; done; printf \\\"%s\\\\n\\\" \\\"$out\\\" | grep -F -e 'done' -n -m 1 | sed \\\"s/^/__LINE__ /\\\"; printf \\\"%s\\\\n\\\" \\\"$out\\\" | tail -n 20\",\"timeout\":35}\n",
        },
        .{
            .source = "return tostring(wait_for{pid=42, seconds=3})",
            .text = "pid 42 ended after 2 s\nlog a\nlog b",
            .calls = "bash {\"command\":\"s=$(date +%s); while :; do if ! ps -p 42 >/dev/null 2>&1; then echo \\\"__FOUND__ $(( $(date +%s) - s ))\\\"; break; fi; if [ $(( $(date +%s) - s )) -ge 3 ]; then echo \\\"__TIMEOUT__ $(( $(date +%s) - s ))\\\"; break; fi; sleep 2; done; ps -o pid=,etime=,args= -p 42\",\"timeout\":33}\n",
        },
        .{ .source = "local r = wait_for{path='a', match='x', seconds=1} return tostring(r)..' | '..tostring(r.found)..' '..r.reason", .text = "not found after 1 s\nlog a | false timeout" },
        .{ .source = "return select(2, pcall(wait_for, {path='a', command='b', match='x'}))", .text = "wait_for: give one of path, command or pid: wait_for{path=\"/tmp/run.log\", match=\"EXIT\"}" },
        .{ .source = "return select(2, pcall(wait_for, {path='a'}))", .text = "wait_for: match is required with path or command (the text to wait for)" },
        .{ .source = "return select(2, pcall(wait_for, {pid='x'}))", .text = "wait_for: pid is a process id (a whole number from 1)" },
        .{ .source = "return select(2, pcall(wait_for, {seconds=-1}))", .text = "wait_for: seconds is a whole count (120), every a positive finite number (2)" },
        .{ .source = "return select(2, pcall(wait_for, {path='a', match='x', every=0}))", .text = "wait_for: seconds is a whole count (120), every a positive finite number (2)" },
        .{ .source = "return select(2, pcall(wait_for, {path='a', match='x', fail='y'}))", .text = "wait_for: fail/progress/idle_seconds/max_seconds require an owned job" },
        .{ .source = "return select(2, pcall(wait_for, {job='j1', match='x', max_seconds=5, seconds=10}))", .text = "wait_for: max_seconds is a whole count >= seconds; extensions and positive idle_seconds require progress (regex with an integer capture)" },
        .{ .source = "return select(2, pcall(wait_for, {job='j1', match='x', progress=''}))", .text = "wait_for: progress is a regex with an integer capture" },
        .{ .source = "return select(2, pcall(wait_for, {job='j1', match='x', command='c'}))", .text = "wait_for: job is an owned background job id; command and pid cannot bind it" },
        .{ .source = "return select(2, pcall(wait_for, {job='j1'}))", .text = "wait_for: nonempty match is required with job" },
        .{ .source = "return select(2, pcall(wait_for, {job='j1', match='ready'}))", .text = "wait_for: job is not available in this server yet (no owned background jobs)" },
        .{
            .source = "local r = procs() return tostring(r)..' | '..#r.items..' '..r.items[2].rss_kb",
            .text = "    pid    ppid      elapsed       rss  command\n    101       1     01:02:03     2048 KB  /usr/bin/ymir --serve\n    202     101        00:05      512 KB  sleep 30 | 2 512",
            .calls = "bash {\"command\":\"ps -eo pid=,ppid=,etime=,rss=,args=\"}\n",
        },
        .{ .source = "return #procs('sleep').items", .text = "1" },
        .{ .source = "return procs{match='^/usr', regex=true}.items[1].pid", .text = "101" },
        .{ .source = "return tostring(procs('nothing'))", .text = "no process holds nothing" },
        .{ .source = "local t = {mtch='nothing'} return tostring(procs(t))..' '..tostring(t.match)", .text = "no process holds nothing nil" },
        .{ .source = "local t = {zzz='x'} return select(2, pcall(procs, t))", .text = "procs: unknown field zzz; fields: match, regex" },
        // a text result takes the string methods
        .{ .source = "return pick({{a='q'}}, {'a'}):replace('q', 'z')", .text = "a=z" },
    });
}

test "codemode helpers: parallel, await and outcome" {
    try expect_cases(&.{
        .{ .source = "return json.encode(parallel{function() return 1 end, function() return 'b' end})", .text = "[1,\"b\"]" },
        .{ .source = "return json.encode(parallel{})", .text = "[]" },
        .{ .source = "return select(2, pcall(parallel, 'x'))", .text = "parallel requires a dense callback list" },
        .{ .source = "return select(2, pcall(parallel, {1}))", .text = "parallel requires a dense callback list" },
        .{ .source = "return select(2, pcall(parallel, {[2]=print}))", .text = "parallel requires a dense callback list" },
        .{ .source = "return await(5)..' '..await(function() return 6 end)", .text = "5 6" },
        .{ .source = "return tostring(outcome())", .text = "nil" },
        .{ .source = "tools.bash{command='make'} return outcome().exit", .text = "0" },
        .{ .source = "tools.read{path='x'} return tostring(outcome() == json.null)", .text = "true" },
        .{ .source = "return outcome({outcome='Found'})", .text = "Found" },
    });
}

test "codemode helpers: tools.NAME of a helper is the helper; a tool keeps its name" {
    try expect_cases(&.{
        .{ .source = "return tostring(tools.pick == pick)..' '..tostring(tools.tail == tail)", .text = "true true" },
        .{ .source = "return tostring(tools.msg == msg)..' '..tostring(tools.check == check)", .text = "false false" },
    });
}

test "codemode helpers: the coordination helpers bind through the interface passed in" {
    const names = [_][]const u8{ "wait", "start", "plan", "close", "review", "msg", "query", "me", "parent", "children", "siblings", "db", "transcript" };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    try testing.expectEqual(names.len, helpers.COORDINATION.len);
    for (names) |name| {
        var fake: Fake = .{ .arena = arena };
        const source = try std.fmt.allocPrint(arena, "return select(2, pcall({s}, {{}}))", .{name});
        const result = try codemode.run(testing.allocator, arena, fake.catalog(), source, .{ .stop = &stop });
        // a built-in helper names the script line that called it
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "[string \"codemode\"]:1: {s}: not available in this server yet", .{name}), result.text);
    }
    var desk: Desk = .{ .arena = arena };
    var fake: Fake = .{ .arena = arena };
    const result = try codemode.run(testing.allocator, arena, fake.catalog(), "local r = msg{to='w1', text='hi'} return r.id..' '..r.state..' '..json.encode(outcome())", .{ .stop = &stop, .coordination = desk.coordination() });
    try testing.expectEqualStrings("3 queued {\"id\":3,\"state\":\"queued\"}", result.text);
    try testing.expectEqualStrings("msg {\"text\":\"hi\",\"to\":\"w1\"}", desk.seen);
    try testing.expectEqualStrings("", fake.calls.items);
}

test "codemode helpers: an empty list of a helper is [], a plain empty table is {}" {
    try expect_cases(&.{
        .{ .source = "return json.encode(pick({items={}}, {'a'}).items)..' '..json.encode(parallel{})..' '..json.encode({})", .text = "[] [] {}" },
        // in tool arguments an empty table is an empty list; the script's table does not change
        .{ .source = "local a = {} tools.read{path='z', steps={{accept=a}}} return json.encode(a)", .text = "{}", .calls = "read {\"path\":\"z\",\"steps\":[{\"accept\":[]}]}\n" },
    });
}

test "codemode helpers: is_field takes each named field and expect, nothing else" {
    for (std.enums.values(helpers.Helper)) |helper| {
        try testing.expect(helpers.is_field(helper, "expect"));
        const fields = helpers.SPECS.get(helper).fields orelse continue;
        for (fields) |field| try testing.expect(helpers.is_field(helper, field));
    }
    try testing.expect(!helpers.is_field(.tail, "pth"));
    try testing.expect(!helpers.is_field(.tail, "path "));
    try testing.expect(!helpers.is_field(.pick, "path"));
    try testing.expect(!helpers.is_field(.me, "id"));
}
