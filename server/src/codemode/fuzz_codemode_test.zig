//! Zig `std.testing.fuzz` targets for full codemode runtime, static schema check,
//! lazy collection fusion, data_helpers algebraic invariants, try()/pcall(), and nil-chaining.
//! Run smoke corpus: `zig build test_server_unit -Dfixtures=false -Dfilter="fuzz: codemode"`.
//! Run coverage-guided fuzzer: `zig build fuzz_codemode --fuzz`.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const Allocator = std.mem.Allocator;

const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

const SOURCE_MAX: usize = 512;
const FUZZ_MEM_LIMIT: usize = 512 * 1024;
const FUZZ_CALLS_MAX: u32 = 16;

const FuzzCatalog = struct {
    gpa: Allocator,
    pending: std.ArrayList(Result) = .empty,

    const TOOLS = [_]Tool{
        .{ .name = "read", .description = "", .schema_json = "{}", .effect = .read, .path_scoped = true },
        .{ .name = "write", .description = "", .schema_json = "{}", .effect = .write },
        .{ .name = "edit", .description = "", .schema_json = "{}", .effect = .write },
        .{ .name = "grep", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "files", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "symbols", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "db", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "check", .description = "", .schema_json = "{}", .effect = .read },
        .{ .name = "tests", .description = "", .schema_json = "{}", .effect = .process },
        .{ .name = "run", .description = "", .schema_json = "{}", .effect = .process },
    };

    fn deinit(self: *FuzzCatalog) void {
        for (self.pending.items) |r| self.gpa.free(r.text);
        self.pending.deinit(self.gpa);
    }

    fn catalog(self: *FuzzCatalog) catalog_module.Catalog {
        return .{ .context = self, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(_: *anyopaque) []const Tool {
        return &TOOLS;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const self: *FuzzCatalog = @ptrCast(@alignCast(context));
        const failed = stop.load(.acquire) or std.mem.find(u8, args_json, "\"fail\":true") != null;
        const details: []const u8 = if (!options.structured)
            ""
        else if (failed)
            "{\"ok\":false,\"error\":\"forced failure\"}"
        else if (std.mem.eql(u8, name, "files"))
            "{\"rows\":[{\"path\":\"src/a.zig\",\"lines\":120,\"bytes\":3400,\"ext\":\"zig\"},{\"path\":\"src/b.zig\",\"lines\":450,\"bytes\":9800,\"ext\":\"zig\"},{\"path\":\"docs/readme.md\",\"lines\":40,\"bytes\":1200,\"ext\":\"md\"}],\"count\":3,\"total\":3,\"more\":false}"
        else if (std.mem.eql(u8, name, "grep"))
            "{\"rows\":[{\"path\":\"src/a.zig\",\"line\":10,\"text\":\"pub fn alpha() void {}\",\"match\":\"alpha\"},{\"path\":\"src/b.zig\",\"line\":22,\"text\":\"pub fn beta() void {}\",\"match\":\"beta\"}],\"paths\":[\"src/a.zig\",\"src/b.zig\"],\"count\":2,\"total\":2,\"more\":false}"
        else if (std.mem.eql(u8, name, "symbols"))
            "{\"rows\":[{\"path\":\"src/a.zig\",\"line\":10,\"end_line\":15,\"lines\":6,\"name\":\"alpha\",\"kind\":\"function\",\"enclosing\":\"\"},{\"path\":\"src/b.zig\",\"line\":22,\"end_line\":30,\"lines\":9,\"name\":\"beta\",\"kind\":\"function\",\"enclosing\":\"\"}],\"count\":2,\"total\":2,\"more\":false}"
        else if (std.mem.eql(u8, name, "read"))
            "{\"path\":\"src/a.zig\",\"content\":\"line1\\nline2\\n\",\"lines\":[\"line1\",\"line2\"],\"total\":2,\"first\":1,\"last\":2}"
        else if (std.mem.eql(u8, name, "edit"))
            "{\"ok\":true,\"files_changed\":1,\"edits_applied\":1,\"changed_paths\":[\"src/a.zig\"]}"
        else
            "{\"ok\":true,\"rows\":[],\"count\":0,\"total\":0}";
        const text = try self.gpa.dupe(u8, if (failed) "forced failure" else "ok");
        errdefer self.gpa.free(text);
        const id: CallId = @fromBackingInt(@intCast(self.pending.items.len));
        try self.pending.append(self.gpa, .{
            .text = text,
            .details_json = details,
            .failed = failed,
        });
        return id;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const self: *FuzzCatalog = @ptrCast(@alignCast(context));
        const r = self.pending.items[@backingInt(id)];
        return .{
            .text = try arena.dupe(u8, r.text),
            .details_json = r.details_json,
            .failed = r.failed,
        };
    }
};

const CODEMODE_CORPUS: []const []const u8 = &.{
    "return { f = files{path='src'}:where{lines={gt=100}}:sort_by('-lines'):select{'path','lines'} }",
    "return { agg = files{}:agg('ext', {n='count', total='sum(lines)', big='count_if(lines>100)'}, '-n') }",
    "local a = files{}; local b = symbols{}; return { j = a:join_by(b, 'path'), lj = a:left_join(b, 'path'), sj = a:semi_join(b, 'path'), aj = a:anti_join(b, 'path') }",
    "local r = try(files{fail=true}:where{ext='zig'}:agg('ext', {n='count'})); return { ok = r.ok, err = r.error }",
    "local x = nil; return { n = x:where{a=1}:map('b'):count(), fb = x:or_else(42) }",
    "local rows = {{a='foo', n=1}, {a='bar', n=2}, {a='FOO_bar', n=3}}; return { lk = rows:where{a={like='%foo%'}}, nlk = rows:where{a={not_like='b%'}}, bw = rows:where{n={between={1,2}}} }",
    "return { m = re.match('hello 123', '(?<w>[a-z]+) (?<d>\\d+)'), g = re.gsub('a1 b2', '(\\w)(\\d)', '$2:$1') }",
    "local ok, err = pcall(function() return grep{pattern='[invalid'} end); return { ok = ok, err = err }",
    "local xs = ({'a', 'b', 'a', 'c'}):uniq():sort_by():join(','); return { xs = xs }",
    "local s = '  hello world  '; return { t = s:trim(), p = s:trim():starts_with('hel'), r = s:trim():replace('world', 'zig') }",
    "local d = try(json.decode('{\"k\":[1,2,3]}')):or_else({}); return { e = json.encode(d) }",
    "return { top = symbols{}:top('kind', 5), any = symbols{}:any{kind='function'}, none = symbols{}:none{kind='class'} }",
    "return { e = try(edit{path='src/a.zig', lines={5, 1}, replace='x', seen=true, dry=true}).ok }",
    "return { s = ({1, 2.5, true, 'x', nil}):slice(1, 5), r = try(({rows={{path='src/a.zig', name='alpha'}}}):rename('1bad', {dry=true})).ok }",
    "return { rz = try(read{path='src/a.zig', offset=1, limit=0}).ok, rn = try(read{path='src/a.zig', offset=-1, limit=-5}).ok }",
    "return { nan = 0/0, inf = 1/0, neg0 = -0.0, kept = 'ok' }",
    "return { a = ({{a='x', b=nil, p='z'}, {a=nil, b='1', p='a'}}):agg({'a','b'}, {c='count', mn='min(p)', mx='max(p)'}) }",
    "return { s = files{}:select{'path'}:where{lines={gt=100}}:count() }",
};

fn fuzz_codemode_one(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var src_buf: [SOURCE_MAX]u8 = undefined;
    const src_len = smith.slice(&src_buf);
    const source = src_buf[0..src_len];

    var cat: FuzzCatalog = .{ .gpa = gpa };
    defer cat.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var stop: std.atomic.Value(bool) = .init(false);

    _ = codemode.run(gpa, arena.allocator(), cat.catalog(), source, .{
        .stop = &stop,
        .mem_limit = FUZZ_MEM_LIMIT,
        .calls_max = FUZZ_CALLS_MAX,
    }) catch {};
}

fn fuzz_data_helpers_invariants_one(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    const row_count: u8 = smith.valueRangeAtMost(u8, 0, 12);
    const op_idx: u8 = smith.valueRangeAtMost(u8, 0, 15);
    const cmp_val: i8 = smith.valueRangeAtMost(i8, -3, 10);

    var script_buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&script_buf);

    try w.writeAll("local rows = {\n");
    const tags = [_][]const u8{ "alpha", "Alpha_1", "beta", "gamma_beta", "", "a%b_c" };
    for (0..row_count) |i| {
        const n = smith.valueRangeAtMost(i8, -2, 8);
        const tag_idx = smith.valueRangeAtMost(u8, 0, @intCast(tags.len));
        const has_nil = tag_idx == tags.len;
        const flag = smith.value(bool);
        if (has_nil) {
            try w.print("  {{ id = {d}, n = {d}, tag = nil, flag = {s} }},\n", .{
                i + 1,
                n,
                if (flag) "true" else "false",
            });
        } else {
            try w.print("  {{ id = {d}, n = {d}, tag = \"{s}\", flag = {s} }},\n", .{
                i + 1,
                n,
                tags[tag_idx],
                if (flag) "true" else "false",
            });
        }
    }
    try w.writeAll("}\n");
    try w.writeAll("local right = { { id = 1, r = 'x' }, { id = 2, r = 'y' }, { id = 2, r = 'z' }, { id = 99, r = 'w' } }\n");

    const preds = [_][]const u8{
        "n = { gt = ",
        "n = { ge = ",
        "n = { lt = ",
        "n = { le = ",
        "n = { ne = ",
        "n = ",
        "tag = { contains = 'a' }",
        "tag = { not_contains = 'a' }",
        "tag = { icontains = 'alpha' }",
        "tag = { prefix = 'al' }",
        "tag = { not_prefix = 'al' }",
        "tag = { suffix = 'beta' }",
        "tag = { like = '%alpha%' }",
        "tag = { not_like = 'b%' }",
        "tag = { null = true }",
        "tag = { null = false }",
    };

    try w.writeAll("local pred = { ");
    if (op_idx <= 4) {
        try w.print("{s}{d} }}", .{ preds[op_idx], cmp_val });
    } else if (op_idx == 5) {
        try w.print("n = {d}", .{cmp_val});
    } else {
        try w.writeAll(preds[op_idx]);
    }
    try w.writeAll(" }\n");

    try w.writeAll(
        \\local w_cnt = rows:where(pred):count()
        \\local r_cnt = rows:reject(pred):count()
        \\assert(w_cnt + r_cnt == #rows, "where + reject must partition rows: " .. w_cnt .. "+" .. r_cnt .. "~=" .. #rows)
        \\assert(rows:any(pred) == (w_cnt > 0), "any(pred) must match where():count() > 0")
        \\assert(rows:none(pred) == (w_cnt == 0), "none(pred) must match where():count() == 0")
        \\assert(rows:every(pred) == (w_cnt == #rows), "every(pred) must match where():count() == #rows")
        \\local sorted = rows:sort_by("n")
        \\assert(#sorted == #rows, "sort_by preserves count")
        \\for i = 2, #sorted do
        \\  assert(sorted[i - 1].n <= sorted[i].n, "sort_by ascending order violated")
        \\end
        \\local sj = rows:semi_join(right, "id")
        \\local aj = rows:anti_join(right, "id")
        \\assert(#sj + #aj == #rows, "semi_join + anti_join must partition left rows")
        \\local lj = rows:left_join(right, "id")
        \\assert(#lj >= #rows, "left_join must produce at least #rows rows")
        \\local u = rows:uniq("n")
        \\assert(#u <= #rows, "uniq must not grow rows")
        \\local ag = rows:agg(nil, { total = "count", s = "sum(n)" })
        \\assert(#ag == 1 and ag[1].total == #rows, "ungrouped agg count must match #rows")
        \\return { ok = true, n = #rows }
    );

    var cat: FuzzCatalog = .{ .gpa = gpa };
    defer cat.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var stop: std.atomic.Value(bool) = .init(false);

    const res = try codemode.run(gpa, arena.allocator(), cat.catalog(), w.buffered(), .{
        .stop = &stop,
        .mem_limit = FUZZ_MEM_LIMIT,
        .calls_max = FUZZ_CALLS_MAX,
    });
    if (res.failed) {
        std.debug.print("\nFUZZ INVARIANT FAILED:\n{s}\nSCRIPT:\n{s}\n", .{ res.text, w.buffered() });
        return error.FuzzInvariantFailed;
    }
}
fn fuzz_codemode_combined_one(_: void, smith: *Smith) anyerror!void {
    if ((smith.value(u8) & 1) == 0) {
        try fuzz_codemode_one({}, smith);
    } else {
        try fuzz_data_helpers_invariants_one({}, smith);
    }
}

test "fuzz: codemode combined runtime and data_helpers invariants" {
    try testing.fuzz({}, fuzz_codemode_combined_one, .{ .corpus = CODEMODE_CORPUS });
}

test "fuzz: codemode run arbitrary and corpus scripts" {
    try testing.fuzz({}, fuzz_codemode_one, .{ .corpus = CODEMODE_CORPUS });
}

test "fuzz: codemode data_helpers algebraic invariants" {
    try testing.fuzz({}, fuzz_data_helpers_invariants_one, .{});
}
