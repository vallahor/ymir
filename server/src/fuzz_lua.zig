//! Zig `std.testing.fuzz` targets for the regex engine, grep syntax checker, Lua 5.4 VM,
//! JSON codec, and TOON formatter.
//! Run smoke corpus: `zig build test_server_lua` (or `zig build fuzz_lua`).
//! Run coverage-guided fuzzer: `zig build fuzz_lua --fuzz`.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const Allocator = std.mem.Allocator;

const pike = @import("regex/pike.zig");
const regex = @import("regex/regex.zig");
const regex_call = @import("regex/call.zig");
const grep_syntax = @import("regex/grep_syntax.zig");
const lua_engine = @import("lua/engine.zig");
const lua_host = @import("lua/host.zig");
const lua_json = @import("lua/support/json.zig");
const lua_parser = @import("lua/parser.zig");

const PATTERN_MAX: usize = 192;
const TEXT_MAX: usize = 256;
const REPL_MAX: usize = 96;
const SOURCE_MAX: usize = 512;
const FUZZ_MEM_LIMIT: usize = 256 * 1024;

const REGEX_CORPUS: []const []const u8 = &.{
    "abc\x00hello abc world\x00$0!\x00",
    "(?<k>[a-z]+)=([0-9]+)\x00a=1 b=22\x00${k}:$2\x00",
    "(?i)(?m)^(?=[a-z])(?<=^|\\s)[A-z0-9_]+(?!\\d)\x00Foo\nBar1\nBaz\x00[$0]\x00",
    "(?x: a # comment\n + b )(?-x: c )\x00aaab c\x00X\x00",
    "[[:^alpha:]][[:digit:]][0a-z-9]\x00123-z\x00_\x00",
    "(?:a|ab)*?c\x00aaabac\x00!\x00",
    "(?<!foo)bar(?=baz)\x00foobar barbaz\x00OK\x00",
    "([a-z])|()\x00éa\x00[$1]\x00",
    "^\x00a\nb\nc\x00>\x00",
    "\\b\\w+\\b\x00hello_world café 123\x00<$0>\x00",
    "(?P<n>\\d+)-(?P=n)\x0012-12\x00$1\x00",
    "[z-a]\x00abc\x00\x00",
    "((((((a))))))\x00a\x00$1$6\x00",
    "(?s).*\x00line1\nline2\x00x\x00",
    "\\b[a-z]{3}\x00foobar\x00X\x00",
    "\\b\x00foo bar café\x00|\x00",
    "\\B\x00foo bar\x00|\x00",
    "(?<=a+|bb)c\x00aaac bbc xc\x00!\x00",
    "(?<!foo|bar)baz\x00foobaz barbaz quxbaz\x00!\x00",
    "(?=(a+))a+b\x00aaab\x00$1\x00",
    "(?i)[kKsS\\u{212A}\\u{017F}\\u{03C3}\\u{03C2}\\u{01C5}]\x00kK\u{212A}sS\u{017F}\u{03C3}\u{03A3}\u{03C2}\u{01C4}\u{01C5}\u{01C6}\x00*\x00",
    "a(b)?c\x00ac abc\x00[$1]\x00",
    "%b()\x00(a(b)c) d\x00X\x00",
    "%f[%a]%w+\x00123abc 456def\x00!\x00",
    "()(%w+)()\x00hello world\x00%2\x00",
    "(?x)(foo # comment\n)\x00foo\x00$1\x00",
    "(?i)[À-ÿ]\x00\u{0100}É\x00*\x00",
    "(?i)[ÿ-Ā]\x00Ÿ\x00*\x00",
    "ab|a.*$\x00abc\x00X\x00",
    "(a.*$)+\x00abc\x00X\x00",
    "(a.*$)b?\x00abc\x00X\x00",
    "a(b)|(a.*$)\x00ab\x00$1:$2\x00",
    "foo)bar\x00foo)bar\x00X\x00",
    "foo[bar\x00foobar\x00X\x00",
    "foo{1,2\x00foo\x00X\x00",
    "foo\\\x00foo\x00X\x00",
    "[a-\\d]\x00abcd\x00X\x00",
    "[0-[:digit:]]\x000123\x00X\x00",
    "a(|)(b)\x00ab\x00%1:%2\x00",
    "(?i)foo(?-i)bar\x00FOObar FOOBAR\x00X\x00",
    "(?b)\\u{0161}\x00a\x00X\x00",
    "(?b)\\xff\x00a\xff\x00X\x00",
    "b\x00aa\x80b\x00X\x00",
    "(?s).(?<=a)\x00a\x00X\x00b",
    "(?x) a # comment\n b\x00ab\x00X\x00",
    "[[:digit:]]+\x0012345\x00X\x00",
    "\\x41\x00A\x00X\x00",
    "foo{,3}\x00fo foo\x00X\x00",
};

const LUA_CORPUS: []const []const u8 = &.{
    "return 1 + 2 * 3",
    "local s = [=tag[hello [=[world]=] end]=tag]; return #s",
    "local ok, v = pcall(function() return json.decode('[1,2,{\"a\":true}]') end); return ok, v",
    "return re.gsub('foo123bar', '(?<w>[a-z]+)(\\d+)', '${w}:$2')",
    "return re.find_all('a1 b2 c3', '([a-z])(\\d)')",
    "local t = {1, 2, 3}; table.insert(t, 2, 9); return table.concat(t, ',')",
    "return string.format('%q %08x %.2f %%', 'a\"b\\nc', 255, 3.14159)",
    "return utf8.len('olá 🌍'), utf8.codepoint('é', 1)",
    "local f = function(...) return select('#', ...), select(2, ...) end; return f(10, nil, 30)",
    "local mt = {__add = function(a,b) return a.v + b.v end}; local x = setmetatable({v=2}, mt); return x + setmetatable({v=5}, mt)",
    "local a, b = 10, 3; return a // b, a & b, a | b, a ~ b, a << 2, a >> 1",
    "local r = {}; for i = 1, 5 do r[i] = function() return i end end; return r[1](), r[5]()",
    "return string.gsub('hello world', '(%w+)', function(w) return w:upper() end)",
    "return string.pack('<I2s1', 42, 'hi')",
    "local x = try(json.decode('{bad')); return x",
    "return re.gsub('foo bar', '\\\\b', '|'), re.find_all('ac abc', 'a(b)?c')",
    "local n=0; for _ in re.gmatch('ac abc', 'a(b)?c') do n=n+1 end; return n",
    "return string.rep('', 1<<40), string.format('%q %a %g', 'a\\0b', 1.5, 1e-7)",
    "return string.gsub('a(b(c))d', '%b()', 'X'), string.match('123abc', '%f[%a](%w+)')",
    "return { nan = 0/0, inf = 1/0, ninf = -1/0, z = -0.0, ok = true }",
    "for p,c in utf8.codes(utf8.char(0xD800), true) do return p,c end",
    "return string.sub('hello', 2000000, math.mininteger), string.format('%s', 'a\\0b')",
    "return pcall(string.format, '%.5s', 'a\\0bcde')",
};

const JSON_CORPUS: []const []const u8 = &.{
    "{}",
    "[]",
    "{\"a\":[1,2.5,-0,true,false,null,\"\\u0041\\uD83D\\uDE00\"]}",
    "[[[[[[[[[[[[[[[[[[[[1]]]]]]]]]]]]]]]]]]]]",
    "\"\\uD800\"",
    "\"unterminated",
    "1e309",
    "{\"a\":1,\"a\":2}",
    "[1,2,3,]",
    "\xef\xbb\xbf{}",
};

fn fuzz_regex_one(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var pat_buf: [PATTERN_MAX]u8 = undefined;
    var txt_buf: [TEXT_MAX]u8 = undefined;
    var rep_buf: [REPL_MAX]u8 = undefined;
    var flg_buf: [8]u8 = undefined;

    const pat_len = smith.slice(&pat_buf);
    const txt_len = smith.slice(&txt_buf);
    const rep_len = smith.slice(&rep_buf);
    const flg_len = smith.slice(&flg_buf);
    const mode = smith.value(u8);

    const pattern = pat_buf[0..pat_len];
    const text = txt_buf[0..txt_len];
    const repl = rep_buf[0..rep_len];
    const flags = flg_buf[0..flg_len];

    // 1. grep_syntax.check must never panic on any byte sequence.
    _ = grep_syntax.check(pattern, (mode & 1) != 0, (mode & 2) != 0);

    // 2. extract_group_names must never panic or leak.
    _ = regex.extract_group_names(gpa, pattern, flags, .{
        .hash_comments = (mode & 4) != 0,
        .dotall = (mode & 32) != 0,
    }) catch {};
    // 3. regex.Matcher compile + is_match must agree with regex.exec_cached_options.
    const opts: regex.ExecOptions = .{
        .hash_comments = (mode & 4) != 0,
        .dotall = (mode & 32) != 0,
    };
    if (regex.Matcher.compile(gpa, pattern, opts)) |m_val| {
        var matcher = m_val;
        defer matcher.deinit();
        if (matcher.is_match(text)) |m_hit| {
            var exec_out: std.ArrayList(i64) = .empty;
            defer exec_out.deinit(gpa);
            if (regex.exec_cached_options(
                gpa,
                text,
                pattern,
                "",
                0,
                1,
                &exec_out,
                false,
                regex.INTS_MAX,
                -1,
                null,
                opts,
            )) |_| {
                errdefer std.debug.print(
                    "FUZZ_MISMATCH[Matcher]: pat={any} text={any} opts={any} m_hit={} exec_len={d}\n",
                    .{ pattern, text, opts, m_hit, exec_out.items.len },
                );
                try testing.expectEqual(m_hit, exec_out.items.len > 0);
            } else |_| {}
        } else |_| {}
    } else |_| {}

    // 3b. Differential oracle: pike optimized + fast paths vs unoptimized + plain Pike VM
    // across start, mid, and end-of-subject positions (including invalid UTF-8 and byte mode).
    {
        var arena_opt: std.heap.ArenaAllocator = .init(gpa);
        defer arena_opt.deinit();
        var arena_raw: std.heap.ArenaAllocator = .init(gpa);
        defer arena_raw.deinit();
        const pike_flags: pike.Flags = .{
            .case_insensitive = (mode & 1) != 0,
            .ignore_whitespace = (mode & 2) != 0,
            .hash_comments = (mode & 4) != 0,
            .unicode = (mode & 8) != 0,
            .dotall = (mode & 32) != 0,
            .multiline = (mode & 64) != 0,
        };
        if (pike.create(arena_opt.allocator(), pattern, pike_flags)) |prog_opt| {
            if (pike.create_unoptimized(arena_raw.allocator(), pattern, pike_flags)) |prog_raw| {
                const run_budget: usize = 64 * 1024;
                var m_fast = pike.Machine.init(gpa, &prog_opt, run_budget) catch return;
                defer m_fast.deinit(gpa);
                var m_plain = pike.Machine.init(gpa, &prog_opt, run_budget) catch return;
                defer m_plain.deinit(gpa);
                var m_raw = pike.Machine.init(gpa, &prog_raw, run_budget) catch return;
                defer m_raw.deinit(gpa);
                const starts = [_]usize{ 0, text.len / 2, text.len };
                for (starts) |pos| {
                    // Valid UTF-8 boundary check only when unicode mode requires starting on a char.
                    const r_fast = pike.run(gpa, &m_fast, &prog_opt, text, pos, pike_flags.unicode) catch continue;
                    const r_plain = pike.run_plain(gpa, &m_plain, &prog_opt, text, pos, pike_flags.unicode) catch continue;
                    errdefer std.debug.print(
                        "FUZZ_MISMATCH[pike]: pat={any} text={any} pos={d} flags={any} fast={}({any}) plain={}({any})\n",
                        .{ pattern, text, pos, pike_flags, r_fast.matched, r_fast.saved[0..4], r_plain.matched, r_plain.saved[0..4] },
                    );
                    try testing.expectEqual(r_plain.matched, r_fast.matched);
                    if (r_plain.matched) {
                        try testing.expectEqualSlices(i64, &r_plain.saved, &r_fast.saved);
                    }
                    const r_raw = pike.run_plain(gpa, &m_raw, &prog_raw, text, pos, pike_flags.unicode) catch continue;
                    errdefer std.debug.print(
                        "FUZZ_MISMATCH[opt]: pat={any} text={any} pos={d} flags={any} opt={}({any}) raw={}({any})\n",
                        .{ pattern, text, pos, pike_flags, r_fast.matched, r_fast.saved[0..4], r_raw.matched, r_raw.saved[0..4] },
                    );
                    try testing.expectEqual(r_raw.matched, r_fast.matched);
                    if (r_raw.matched) {
                        try testing.expectEqualSlices(i64, &r_raw.saved, &r_fast.saved);
                    }
                }
            } else |_| {}
        } else |_| {}
    }
    // 4. regex_call.run across ops ('f', 'g', 'G', 's', 'l') in regex and Lua-pattern modes.
    const ops = [_]u8{ 'f', 'g', 'G', 's', 'l' };
    const op = ops[mode % ops.len];
    const is_lua = (mode & 8) != 0;
    const req: regex_call.Request = .{
        .op = op,
        .lua = is_lua,
        .flags = if (is_lua) "" else flags,
        .n = if ((mode & 16) != 0) "8" else "",
        .pattern = pattern,
        .repl = repl,
        .s = text,
    };
    var res: regex_call.Result = .{};
    defer res.deinit(gpa);
    var diag: regex_call.Diagnostics = .{};
    if (regex_call.run(gpa, req, &res, &diag)) |_| {
        // Invariant: every returned capture span must be either (-1, -1) or within [0, text.len].
        try testing.expect(res.ints.items.len % 2 == 0);
        var i: usize = 0;
        while (i + 1 < res.ints.items.len) : (i += 2) {
            const a = res.ints.items[i];
            const b = res.ints.items[i + 1];
            if (a == -1 and b == -1) continue;
            if (is_lua and (b == -2 or b == -3)) {
                try testing.expect(a >= 0);
                try testing.expect(@as(usize, @intCast(a)) <= text.len);
                continue;
            }
            errdefer std.debug.print(
                "FUZZ_MISMATCH[span]: lua={} op={c} pat={any} text={any} a={d} b={d}\n",
                .{ is_lua, op, pattern, text, a, b },
            );
            try testing.expect(a >= 0);
            try testing.expect(b >= a);
            try testing.expect(@as(usize, @intCast(b)) <= text.len);
        }
    } else |_| {}
}

fn fuzz_lua_one(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var src_buf: [SOURCE_MAX]u8 = undefined;
    const src_len = smith.slice(&src_buf);
    const source = src_buf[0..src_len];

    // Parser-only refusal pass must never panic or leak.
    var parser: lua_parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    _ = try parser.refusal(source, .{ .chunk = "=fuzz" });

    // Full native Lua 5.4 VM execution with tight memory cap and discarding sink.
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var writer_host: lua_host.WriterHost = .{
        .text = &sink.writer,
        .console = &sink.writer,
        .err = &sink.writer,
    };
    _ = lua_engine.run(gpa, writer_host.host(), source, .{
        .chunk = "=fuzz",
        .mem_limit = FUZZ_MEM_LIMIT,
    }) catch {};
}

fn fuzz_json_one(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var buf: [TEXT_MAX]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];

    // 1. JSON preflight + string literal validator must never panic.
    _ = lua_json.preflight(input);
    var utf8_arena: std.heap.ArenaAllocator = .init(gpa);
    defer utf8_arena.deinit();
    _ = try lua_json.valid_utf8(utf8_arena.allocator(), input);
    _ = lua_json.truncated_at_eof(input);
    // 2. Roundtrip json.decode -> json.encode via Lua VM.
    var script_buf: [TEXT_MAX * 2 + 128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&script_buf);
    w.writeAll("local ok, v = pcall(json.decode, [==fuzz==[") catch return;
    // Avoid closing the raw literal inside the fuzzed payload.
    for (input) |ch| {
        if (ch == ']' or ch == 0) {
            w.writeByte(' ') catch return;
        } else {
            w.writeByte(ch) catch return;
        }
    }
    w.writeAll("]==fuzz==]); if ok and v ~= nil then return pcall(json.encode, v) end") catch return;

    var sink: std.Io.Writer.Discarding = .init(&.{});
    var writer_host: lua_host.WriterHost = .{
        .text = &sink.writer,
        .console = &sink.writer,
        .err = &sink.writer,
    };
    _ = lua_engine.run(gpa, writer_host.host(), w.buffered(), .{
        .chunk = "=fuzz_json",
        .mem_limit = FUZZ_MEM_LIMIT,
    }) catch {};
}

fn append_structured_regex(
    smith: *Smith,
    out: *std.ArrayList(u8),
    gpa: Allocator,
    groups: *u32,
    depth: u32,
) Allocator.Error!void {
    const atoms = [_][]const u8{
        "a",          "b",         "c",           "A",            "1",
        "\n",         " ",
        "é",
        "k",          "\u{212A}",  "s",           "\u{017F}",     ".",
        "^",          "$",         "\\A",         "\\z",          "\\b",
        "\\B",        "\\d",       "\\w",         "\\s",          "\\D",
        "\\W",        "\\S",       "\\x41",       "\\u{00e9}",    "\\xff",
        "[a-c]",      "[^a]",      "[[:digit:]]", "[[:^alpha:]]", ".*$",
        ".+$",        "(?i)",      "(?-i)",       "(?m)",         "(?-m)",
        "(?s)",       "(?-s)",     "\\p{L}",      "\\P{Nd}",      "\\p{Greek}",
        "\\p{ASCII}", "[\\p{L}_]", "foo",         "bar",          "baz",
    };
    const quants = [_][]const u8{
        "", "", "", "*", "+", "?", "*?", "+?", "??", "{1,2}", "{0,2}?", "{2}", "{1,}",
    };
    const count = smith.valueRangeAtMost(u8, 1, 4);
    for (0..count) |_| {
        const kind = smith.value(u8) % 12;
        if (kind < 8 or depth >= 3) {
            const atom = atoms[smith.value(u8) % atoms.len];
            try out.appendSlice(gpa, atom);
            if (!std.mem.startsWith(u8, atom, "(?") and !std.mem.endsWith(u8, atom, "$")) {
                try out.appendSlice(gpa, quants[smith.value(u8) % quants.len]);
            }
        } else {
            const gkind = smith.value(u8) % 7;
            switch (gkind) {
                0 => {
                    if (groups.* < 5) {
                        groups.* += 1;
                        try out.append(gpa, '(');
                    } else {
                        try out.appendSlice(gpa, "(?:");
                    }
                },
                1 => try out.appendSlice(gpa, "(?:"),
                2 => try out.appendSlice(gpa, "(?i:"),
                3 => try out.appendSlice(gpa, "(?-s:"),
                4 => try out.appendSlice(gpa, "(?="),
                5 => try out.appendSlice(gpa, "(?!"),
                else => try out.appendSlice(gpa, if (smith.value(bool)) "(?<=" else "(?<!"),
            }
            try append_structured_regex(smith, out, gpa, groups, depth + 1);
            try out.append(gpa, ')');
            if (gkind <= 3) try out.appendSlice(gpa, quants[smith.value(u8) % quants.len]);
        }
    }
    if (depth < 3 and smith.value(u8) % 4 == 0) {
        try out.append(gpa, '|');
        if (smith.value(u8) % 5 != 0) {
            try append_structured_regex(smith, out, gpa, groups, depth + 1);
        }
    }
}

fn fuzz_regex_structured_one(_: void, smith: *Smith) anyerror!void {
    const gpa = testing.allocator;
    var pat_list: std.ArrayList(u8) = .empty;
    defer pat_list.deinit(gpa);
    var groups: u32 = 0;
    try append_structured_regex(smith, &pat_list, gpa, &groups, 0);
    const pattern = pat_list.items;
    if (pattern.len == 0 or pattern.len > PATTERN_MAX) return;

    const subj_pieces = [_][]const u8{
        "a",   "b",        "c",   "A",        "B",    "1",    " ", "\n", "ab", "abc", "axc",
        "foo", "bar",      "baz",
        "é",
        "É",
        "α",
        "漢",
        "k",   "\u{212A}", "s",   "\u{017F}", "\xff", "\x80",
    };
    var txt_list: std.ArrayList(u8) = .empty;
    defer txt_list.deinit(gpa);
    const pieces = smith.valueRangeAtMost(u8, 0, 12);
    for (0..pieces) |_| {
        try txt_list.appendSlice(gpa, subj_pieces[smith.value(u8) % subj_pieces.len]);
    }
    const text = txt_list.items;
    const mode = smith.value(u8);
    const flags: pike.Flags = .{
        .case_insensitive = (mode & 1) != 0,
        .ignore_whitespace = false,
        .hash_comments = false,
        .unicode = (mode & 2) != 0,
        .dotall = (mode & 4) != 0,
        .multiline = (mode & 8) != 0,
    };

    var arena_opt: std.heap.ArenaAllocator = .init(gpa);
    defer arena_opt.deinit();
    var arena_raw: std.heap.ArenaAllocator = .init(gpa);
    defer arena_raw.deinit();
    const prog_opt = pike.create(arena_opt.allocator(), pattern, flags) catch return;
    const prog_raw = pike.create_unoptimized(arena_raw.allocator(), pattern, flags) catch return;

    const run_budget: usize = 64 * 1024;
    var m_fast = pike.Machine.init(gpa, &prog_opt, run_budget) catch return;
    defer m_fast.deinit(gpa);
    var m_plain = pike.Machine.init(gpa, &prog_opt, run_budget) catch return;
    defer m_plain.deinit(gpa);
    var m_raw = pike.Machine.init(gpa, &prog_raw, run_budget) catch return;
    defer m_raw.deinit(gpa);

    const starts = [_]usize{ 0, text.len / 2, text.len };
    for (starts) |pos| {
        const r_fast = pike.run(gpa, &m_fast, &prog_opt, text, pos, flags.unicode) catch continue;
        const r_plain = pike.run_plain(gpa, &m_plain, &prog_opt, text, pos, flags.unicode) catch continue;
        errdefer std.debug.print(
            "STRUCT_MISMATCH[fast_vs_plain]: pat=\"{s}\" text={any} pos={d} flags={any} fast={}({any}) plain={}({any})\n",
            .{ pattern, text, pos, flags, r_fast.matched, r_fast.saved[0..6], r_plain.matched, r_plain.saved[0..6] },
        );
        try testing.expectEqual(r_plain.matched, r_fast.matched);
        if (r_plain.matched) {
            try testing.expectEqualSlices(i64, &r_plain.saved, &r_fast.saved);
        }
        const r_raw = pike.run_plain(gpa, &m_raw, &prog_raw, text, pos, flags.unicode) catch continue;
        errdefer std.debug.print(
            "STRUCT_MISMATCH[opt_vs_raw]: pat=\"{s}\" text={any} pos={d} flags={any} opt={}({any}) raw={}({any})\n",
            .{ pattern, text, pos, flags, r_fast.matched, r_fast.saved[0..6], r_raw.matched, r_raw.saved[0..6] },
        );
        try testing.expectEqual(r_raw.matched, r_fast.matched);
        if (r_raw.matched) {
            try testing.expectEqualSlices(i64, &r_raw.saved, &r_fast.saved);
        }
        if (pos == 0) {
            if (prog_opt.one_pass) |*op| {
                if (pike.onepass.run(op, prog_opt.no_capture, text)) |r_op| {
                    try testing.expectEqual(r_plain.matched, r_op.matched);
                    if (r_plain.matched) {
                        try testing.expectEqualSlices(i64, &r_plain.saved, &r_op.saved);
                    }
                }
            }
        }
    }
    // Also verify no_capture program agrees on match boolean at pos = 0.
    var arena_nc: std.heap.ArenaAllocator = .init(gpa);
    defer arena_nc.deinit();
    var nc_flags = flags;
    nc_flags.no_capture = true;
    if (pike.create(arena_nc.allocator(), pattern, nc_flags)) |prog_nc| {
        if (pike.Machine.init(gpa, &prog_nc, run_budget)) |m_nc_val| {
            var m_nc = m_nc_val;
            defer m_nc.deinit(gpa);
            if (pike.run(gpa, &m_nc, &prog_nc, text, 0, flags.unicode)) |r_nc| {
                if (pike.run_plain(gpa, &m_plain, &prog_opt, text, 0, flags.unicode)) |r_p0| {
                    try testing.expectEqual(r_p0.matched, r_nc.matched);
                } else |_| {}
            } else |_| {}
        } else |_| {}
    } else |_| {}
}

fn fuzz_combined_one(_: void, smith: *Smith) anyerror!void {
    switch (smith.value(u8) % 4) {
        0 => try fuzz_regex_one({}, smith),
        1 => try fuzz_regex_structured_one({}, smith),
        2 => try fuzz_lua_one({}, smith),
        else => try fuzz_json_one({}, smith),
    }
}

test "fuzz: combined regex, lua 5.4 vm, and json" {
    try testing.fuzz({}, fuzz_combined_one, .{ .corpus = REGEX_CORPUS ++ LUA_CORPUS ++ JSON_CORPUS });
}

test "fuzz: regex compile, exec, call, and grep_syntax" {
    try testing.fuzz({}, fuzz_regex_one, .{ .corpus = REGEX_CORPUS });
}

test "fuzz: regex structured differential oracle" {
    try testing.fuzz({}, fuzz_regex_structured_one, .{ .corpus = REGEX_CORPUS });
}

test "fuzz: lua 5.4 parser and vm eval" {
    try testing.fuzz({}, fuzz_lua_one, .{ .corpus = LUA_CORPUS });
}

test "fuzz: json preflight, decode, and encode" {
    try testing.fuzz({}, fuzz_json_one, .{ .corpus = JSON_CORPUS });
}
