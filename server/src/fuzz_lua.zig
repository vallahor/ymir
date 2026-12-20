//! Zig `std.testing.fuzz` targets for the regex engine, grep syntax checker, Lua 5.4 VM,
//! JSON codec, and TOON formatter.
//! Run smoke corpus: `zig build test_server_lua` (or `zig build fuzz_lua`).
//! Run coverage-guided fuzzer: `zig build fuzz_lua --fuzz`.
const std = @import("std");
const testing = std.testing;
const Smith = testing.Smith;
const Allocator = std.mem.Allocator;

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
    // 3. regex.Matcher compile + is_match must never panic or leak.
    if (regex.Matcher.compile(gpa, pattern, .{
        .hash_comments = (mode & 4) != 0,
        .dotall = (mode & 32) != 0,
    })) |m_val| {
        var matcher = m_val;
        defer matcher.deinit();
        _ = matcher.is_match(text) catch {};
    } else |_| {}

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

fn fuzz_combined_one(_: void, smith: *Smith) anyerror!void {
    switch (smith.value(u8) % 3) {
        0 => try fuzz_regex_one({}, smith),
        1 => try fuzz_lua_one({}, smith),
        else => try fuzz_json_one({}, smith),
    }
}

test "fuzz: combined regex, lua 5.4 vm, and json" {
    try testing.fuzz({}, fuzz_combined_one, .{ .corpus = REGEX_CORPUS ++ LUA_CORPUS ++ JSON_CORPUS });
}

test "fuzz: regex compile, exec, call, and grep_syntax" {
    try testing.fuzz({}, fuzz_regex_one, .{ .corpus = REGEX_CORPUS });
}

test "fuzz: lua 5.4 parser and vm eval" {
    try testing.fuzz({}, fuzz_lua_one, .{ .corpus = LUA_CORPUS });
}

test "fuzz: json preflight, decode, and encode" {
    try testing.fuzz({}, fuzz_json_one, .{ .corpus = JSON_CORPUS });
}
