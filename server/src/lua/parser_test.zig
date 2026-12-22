//! Parser tests. Tests cite the Lua 5.4 reference manual by section. The expected messages are
//! those of Lua 5.4's luaL_loadbuffer (LUAI_MAXCCALLS 64).
const std = @import("std");
const testing = std.testing;
const ast = @import("ast.zig");
const Parser = @import("parser.zig");

/// Parses src with the default options: "" expects acceptance, else this exact message.
fn expect_message(src: []const u8, want: []const u8) !void {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    const ok = try p.parse(src, .{});
    const got = if (ok) "" else p.err().message;
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("source {f}\n  want {f}\n  got  {f}\n", .{
            std.zig.fmtString(src[0..@min(src.len, 120)]),
            std.zig.fmtString(want),
            std.zig.fmtString(got),
        });
        return error.TestUnexpectedResult;
    }
}

// Section 3.1 (lexical conventions) and 3.3/3.4 syntax errors: messages, lines and "near" tokens.
const VM_CASES = [_]struct { []const u8, []const u8 }{
    .{ "x = ", "[string \"codemode\"]:1: unexpected symbol near <eof>" },
    .{ "x = 1 +", "[string \"codemode\"]:1: unexpected symbol near <eof>" },
    .{ "local", "[string \"codemode\"]:1: <name> expected near <eof>" },
    .{ "local function", "[string \"codemode\"]:1: <name> expected near <eof>" },
    .{ "f(", "[string \"codemode\"]:1: unexpected symbol near <eof>" },
    .{ "f(1,", "[string \"codemode\"]:1: unexpected symbol near <eof>" },
    .{ "a.b:c", "[string \"codemode\"]:1: function arguments expected near <eof>" },
    .{ "if x then", "[string \"codemode\"]:1: 'end' expected near <eof>" },
    .{ "if x then else", "[string \"codemode\"]:1: 'end' expected near <eof>" },
    .{ "while true do", "[string \"codemode\"]:1: 'end' expected near <eof>" },
    .{ "repeat until", "[string \"codemode\"]:1: unexpected symbol near <eof>" },
    .{ "for i = 1 do end", "[string \"codemode\"]:1: ',' expected near 'do'" },
    .{ "for i do end", "[string \"codemode\"]:1: '=' or 'in' expected near 'do'" },
    .{ "for a, b = 1, 2 do end", "[string \"codemode\"]:1: 'in' expected near '='" },
    .{ "function f(a,", "[string \"codemode\"]:1: <name> or '...' expected near <eof>" },
    .{ "function f(..., a) end", "[string \"codemode\"]:1: ')' expected near ','" },
    .{ "return return", "[string \"codemode\"]:1: unexpected symbol near 'return'" },
    .{ "x = }", "[string \"codemode\"]:1: unexpected symbol near '}'" },
    .{ "x = {1, 2", "[string \"codemode\"]:1: '}' expected near <eof>" },
    .{ "x = {[1] = }", "[string \"codemode\"]:1: unexpected symbol near '}'" },
    .{ "goto", "[string \"codemode\"]:1: <name> expected near <eof>" },
    .{ "::a", "[string \"codemode\"]:1: '::' expected near <eof>" },
    .{ "::a:: ::a::", "[string \"codemode\"]:1: label 'a' already defined on line 1" },
    .{ "x = 'abc", "[string \"codemode\"]:1: unfinished string near <eof>" },
    .{ "x = \"abc\ndef\"", "[string \"codemode\"]:1: unfinished string near '\"abc'" },
    .{
        "x = [[abc",
        "[string \"codemode\"]:1: unfinished long string (starting at line 1) near <eof>",
    },
    .{
        "x = [==[abc]=]",
        "[string \"codemode\"]:1: unfinished long string (starting at line 1) near <eof>",
    },
    .{
        "--[[ comment",
        "[string \"codemode\"]:1: unfinished long comment (starting at line 1) near <eof>",
    },
    .{ "x = '\\q'", "[string \"codemode\"]:1: invalid escape sequence near ''\\q'" },
    .{ "x = '\\x4'", "[string \"codemode\"]:1: hexadecimal digit expected near ''\\x4''" },
    .{ "x = '\\300'", "[string \"codemode\"]:1: decimal escape too large near ''\\300''" },
    .{
        "x = '\\u{110000000}'",
        "[string \"codemode\"]:1: UTF-8 value too large near ''\\u{110000000'",
    },
    .{ "x = '\\u{7FFFFFFF}'", "" },
    .{
        "x = '\\u{80000000}'",
        "[string \"codemode\"]:1: UTF-8 value too large near ''\\u{80000000'",
    },
    .{ "x = 3x", "[string \"codemode\"]:1: malformed number near '3x'" },
    .{ "x = 0x", "[string \"codemode\"]:1: malformed number near '0x'" },
    .{ "x = 1e", "[string \"codemode\"]:1: malformed number near '1e'" },
    .{ "x = 1..2", "[string \"codemode\"]:1: malformed number near '1..2'" },
    .{ "x = 0x1p", "[string \"codemode\"]:1: malformed number near '0x1p'" },
    .{ "x = [=x", "[string \"codemode\"]:1: invalid long string delimiter near '[='" },
    .{ "x = @", "[string \"codemode\"]:1: unexpected symbol near '@'" },
    .{ "x = '\\z  \n  abc'", "" },
    .{ "x = a ~= b == c", "" },
    .{ "x = ...", "" },
    .{
        "function f() return ... end",
        "[string \"codemode\"]:1: cannot use '...' outside a vararg function near '...'",
    },
    .{ "f() = 1", "[string \"codemode\"]:1: syntax error near '='" },
    .{ "a, f() = 1, 2", "[string \"codemode\"]:1: syntax error near '='" },
    .{ "(a) = 1", "[string \"codemode\"]:1: syntax error near '='" },
    .{ "a.b, c[1] = 1", "" },
    .{ "x = not", "[string \"codemode\"]:1: unexpected symbol near <eof>" },
    .{ "local x <foo> = 1", "[string \"codemode\"]:1: unknown attribute 'foo'" },
    .{
        "local x <const> = 1; x = 2",
        "[string \"codemode\"]:1: attempt to assign to const variable 'x'",
    },
    .{
        "local x <close>, y <close> = 1, 2",
        "[string \"codemode\"]:1: multiple to-be-closed variables in local list",
    },
    .{
        "local x <const> = 1; function f() x = 2 end",
        "[string \"codemode\"]:1: attempt to assign to const variable 'x'",
    },
    .{ "do local x <close> = nil end", "" },
    .{ "goto l1", "[string \"codemode\"]:1: no visible label 'l1' for <goto> at line 1" },
    .{ "do goto l1 end ::l1::", "" },
    .{
        "goto l1; local a; ::l1:: print(a)",
        "[string \"codemode\"]:1: <goto l1> at line 1 jumps into the scope of local 'a'",
    },
    .{ "goto l1; local a; ::l1::", "" },
    .{ "do goto l1; local a; ::l1:: end", "" },
    .{ "break", "[string \"codemode\"]:1: break outside loop at line 1" },
    .{ "if x then break end", "[string \"codemode\"]:1: break outside loop at line 1" },
    .{ "while x do break end", "" },
    .{ "::a:: ::a::", "[string \"codemode\"]:1: label 'a' already defined on line 1" },
    .{ "::a:: do ::a:: end", "[string \"codemode\"]:1: label 'a' already defined on line 1" },
    .{ "repeat local x until x", "" },
    .{
        "repeat goto l; local x; ::l:: until x",
        "[string \"codemode\"]:1: <goto l> at line 1 jumps into the scope of local 'x'",
    },
    .{ "x = 1\n\n\ny = 2 +\n\n", "[string \"codemode\"]:6: unexpected symbol near <eof>" },
    .{ "f{} 'x' [[y]] .z", "[string \"codemode\"]:1: syntax error near <eof>" },
    .{ "a.b.c.d = 1; a[1][2] = 3; a:b():c()", "" },
    .{ "local a <const> = 2^53; local b <const> = a // 0", "" },
    .{ "x = '\\0'", "" },
    .{ "\x00", "[string \"codemode\"]:1: unexpected symbol" },
    .{ "x = 1 \x00", "[string \"codemode\"]:1: unexpected symbol" },
    .{ "x = 9223372036854775808", "" },
    .{ "x = 0xffffffffffffffffff", "" },
    .{ "x = 1e400", "" },
    .{ "return 1;", "" },
    .{ "return 1; x = 2", "[string \"codemode\"]:1: <eof> expected near 'x'" },
    .{ "x = function() end end", "[string \"codemode\"]:1: <eof> expected near 'end'" },
    .{ "local t = {f = function() end, [1] = 2; 3}", "" },
    .{ "for k, v in pairs(t) do end", "" },
    .{ "for i = 1, 10, 2 do local i = i end", "" },
    .{ "x = - - 1 ^ 2 ^ -3 .. 'a' .. 'b'", "" },
    .{ "x = 1 < 2 == true ~= false and nil or #t & ~1 | 2 ~ 3 << 4 >> 5 // 6 % 7", "" },
};

test "errors match the VM" {
    for (VM_CASES) |c| try expect_message(c[0], c[1]);
}

const Family = enum { paren, do, concat, func, assign, top, inner, up };

// lparser.c enterlevel (LUAI_MAXCCALLS 64) near and over the limit; lparser.c limits: 200
// locals per function, 255 upvalues (section 3.5).
const FAMILY_CASES = [_]struct { Family, u32, []const u8 }{
    .{ .paren, 20, "" },
    .{ .paren, 30, "" },
    .{ .paren, 31, "" },
    .{ .paren, 32, "" },
    .{ .paren, 33, "" },
    .{ .paren, 60, "" },
    .{ .paren, 62, "C stack overflow" },
    .{ .paren, 63, "C stack overflow" },
    .{ .paren, 64, "C stack overflow" },
    .{ .paren, 65, "C stack overflow" },
    .{ .paren, 100, "C stack overflow" },
    .{ .paren, 250, "C stack overflow" },
    .{ .do, 20, "" },
    .{ .do, 30, "" },
    .{ .do, 31, "" },
    .{ .do, 32, "" },
    .{ .do, 33, "" },
    .{ .do, 60, "" },
    .{ .do, 62, "" },
    .{ .do, 63, "" },
    .{ .do, 64, "C stack overflow" },
    .{ .do, 65, "C stack overflow" },
    .{ .do, 100, "C stack overflow" },
    .{ .do, 250, "C stack overflow" },
    .{ .concat, 20, "" },
    .{ .concat, 30, "" },
    .{ .concat, 31, "" },
    .{ .concat, 32, "" },
    .{ .concat, 33, "" },
    .{ .concat, 60, "" },
    .{ .concat, 62, "C stack overflow" },
    .{ .concat, 63, "C stack overflow" },
    .{ .concat, 64, "C stack overflow" },
    .{ .concat, 65, "C stack overflow" },
    .{ .concat, 100, "C stack overflow" },
    .{ .concat, 250, "C stack overflow" },
    .{ .func, 20, "" },
    .{ .func, 30, "" },
    .{ .func, 31, "C stack overflow" },
    .{ .func, 32, "C stack overflow" },
    .{ .func, 33, "C stack overflow" },
    .{ .func, 60, "C stack overflow" },
    .{ .func, 62, "C stack overflow" },
    .{ .func, 63, "C stack overflow" },
    .{ .func, 64, "C stack overflow" },
    .{ .func, 65, "C stack overflow" },
    .{ .func, 100, "C stack overflow" },
    .{ .func, 250, "C stack overflow" },
    .{ .assign, 20, "" },
    .{ .assign, 30, "" },
    .{ .assign, 31, "" },
    .{ .assign, 32, "" },
    .{ .assign, 33, "" },
    .{ .assign, 60, "" },
    .{ .assign, 62, "C stack overflow" },
    .{ .assign, 63, "C stack overflow" },
    .{ .assign, 64, "C stack overflow" },
    .{ .assign, 65, "C stack overflow" },
    .{ .assign, 100, "C stack overflow" },
    .{ .assign, 250, "C stack overflow" },
    .{ .top, 199, "" },
    .{ .top, 200, "" },
    .{
        .top,
        201,
        "[string \"codemode\"]:202: too many local variables (limit is 200) in main function " ++
            "near <eof>",
    },
    .{ .inner, 199, "" },
    .{ .inner, 200, "" },
    .{
        .inner,
        201,
        "[string \"codemode\"]:203: too many local variables (limit is 200) in function at line " ++
            "1 near 'end'",
    },
    .{ .up, 254, "" },
    .{
        .up,
        255,
        "[string \"codemode\"]:258: too many upvalues (limit is 255) in function at line 258 " ++
            "near 'end'",
    },
    .{
        .up,
        256,
        "[string \"codemode\"]:259: too many upvalues (limit is 255) in function at line 259 " ++
            "near '+'",
    },
};

fn family_source(b: *std.ArrayList(u8), family: Family, n: u32) !void {
    const gpa = testing.allocator;
    b.clearRetainingCapacity();
    switch (family) {
        .paren => {
            try b.appendSlice(gpa, "x = ");
            try b.appendNTimes(gpa, '(', n);
            try b.append(gpa, '1');
            try b.appendNTimes(gpa, ')', n);
        },
        .do => {
            for (0..n) |_| try b.appendSlice(gpa, "do ");
            for (0..n) |_| try b.appendSlice(gpa, "end ");
        },
        .concat => {
            try b.appendSlice(gpa, "x = 'a'");
            for (0..n) |_| try b.appendSlice(gpa, " .. 'a'");
        },
        .func => {
            try b.appendSlice(gpa, "x = ");
            for (0..n) |_| try b.appendSlice(gpa, "function() return ");
            try b.append(gpa, '1');
            for (0..n) |_| try b.appendSlice(gpa, " end");
        },
        .assign => {
            try b.append(gpa, 'a');
            for (0..n) |_| try b.appendSlice(gpa, ", a");
            try b.appendSlice(gpa, " = 1");
        },
        .top => for (0..n) |i| try b.print(gpa, "local v{d}\n", .{i}),
        .inner => {
            try b.appendSlice(gpa, "x = function()\n");
            for (0..n) |i| try b.print(gpa, "local v{d}\n", .{i});
            try b.appendSlice(gpa, "end");
        },
        .up => {
            // Globals cost the inner function one upvalue (_ENV); n locals over two functions.
            try b.appendSlice(gpa, "local function a()\n");
            for (0..150) |i| try b.print(gpa, "local v{d}\n", .{i});
            try b.appendSlice(gpa, "local function b()\n");
            for (150..n) |i| try b.print(gpa, "local v{d}\n", .{i});
            try b.appendSlice(gpa, "return function() return v0");
            for (1..n) |i| try b.print(gpa, " + v{d}", .{i});
            try b.appendSlice(gpa, " + g end end end");
        },
    }
}

test "nesting and variable limits match the VM" {
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    for (FAMILY_CASES) |c| {
        try family_source(&b, c[0], c[1]);
        try expect_message(b.items, c[2]);
    }
}

// Keep numeric loop variables read-only. Generic loop variables follow Lua 5.4 section 3.3.5.
// reference: src/lua_parse/lua_parse_test.odin:122
test "numeric loop variables are read-only" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{
            "for i = 1, 3 do i = 2 end",
            "[string \"codemode\"]:1: attempt to assign to const variable 'i'",
        },
        .{ "for k, v in pairs(t) do\n  v = 1\nend", "" },
        .{
            "for i = 1, 2 do x, i = 1, 2 end",
            "[string \"codemode\"]:1: attempt to assign to const variable 'i'",
        },
        .{
            "for i = 1, 2 do local f = function() i = 1 end end",
            "[string \"codemode\"]:1: attempt to assign to const variable 'i'",
        },
        .{
            "for i = 1, 2 do function i() end end",
            "[string \"codemode\"]:1: attempt to assign to const variable 'i'",
        },
        .{ "for i = 1, 2 do local i = i; i = i + 1 end", "" },
        .{ "for i = 1, 2 do for i = 1, 2 do end end i = 3", "" },
        .{ "for i = 1, 2 do t[i] = i; i.x = 1 end", "" },
    };
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    for (cases) |c| {
        try expect_message(c[0], c[1]);
        if (c[1].len > 0) {
            try testing.expect(!try p.parse(c[0], .{}));
            try testing.expect(p.err().loop_const);
        }
        // The Lua 5.4 rule: accepted.
        try testing.expect(try p.parse(c[0], .{ .loop_const = false }));
    }
}

// Section 9 (complete syntax) on one chunk; section 3.5 (visibility): slots, upvalues and
// their chain.
test "scopes and upvalues" {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    const src = "local a, b = 1\nlocal function f(x, ...)\n  local c\n  return function() " ++
        "return a + c + x + g end\nend\n";
    try testing.expect(try p.parse(src, .{}));
    const a = &p.ast;
    try testing.expectEqual(2, a.get(a.body, .list).len);
    // protos: 1 main, 2 f, 3 the inner function
    try testing.expectEqual(4, a.protos.items.len);
    const inner = a.protos.items[3];
    const ups = a.upvals.items[inner.upvals.start..][0..inner.upvals.len];
    const want = [_][]const u8{ "a", "c", "x", "_ENV" };
    try testing.expectEqual(want.len, ups.len);
    for (ups, want) |u, w| try testing.expectEqualStrings(w, a.name_text(u.name));
    try testing.expect(
        !ups[0].from_local and ups[1].from_local and ups[2].from_local and !ups[3].from_local,
    );
    const va = a.vars.items[ups[0].variable];
    try testing.expectEqualStrings("a", a.name_text(va.name));
    try testing.expect(va.flags.captured);
    try testing.expect(
        a.protos.items[2].vararg and !a.protos.items[3].vararg and a.protos.items[1].vararg,
    );
    try testing.expectEqual(1, a.protos.items[2].params.len); // x; '...' is not a parameter
}

/// The first value of the last statement (a local declaration).
fn value_of(p: *Parser, src: []const u8) !ast.Full {
    try testing.expect(try p.parse(src, .{}));
    const a = &p.ast;
    const stmts = a.span_ids(a.get(a.body, .list));
    const decl = a.full(stmts[stmts.len - 1]);
    try testing.expectEqual(.local_decl, decl.kind);
    return a.full(a.span_ids(decl.list)[0]);
}

fn as_float(n: ast.Full) f64 {
    return @bitCast(n.v);
}

fn as_int(n: ast.Full) i64 {
    return @bitCast(n.v);
}

// lcode.c constant folding (manual 3.4.1 arithmetic, 3.4.2 bitwise) and compile-time constants
// (3.3.7 <const>).
test "constant folding" {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    var n = try value_of(&p, "local k <const> = 2 ^ 3 + 1\nlocal x = k * 2");
    try testing.expect(n.kind == .float and as_float(n) == 18 and n.flags.folded);
    try testing.expectEqual(.compile_const, p.ast.vars.items[1].attrib);
    n = try value_of(&p, "local x = 7 // 2 + 7 % -3 + (1 << 63 >> 63) + ~0");
    try testing.expect(n.kind == .int and as_int(n) == 3 + -2 + 1 + -1);
    n = try value_of(&p, "local x = -7 // 2.0");
    try testing.expect(n.kind == .float and as_float(n) == -4);
    n = try value_of(&p, "local x = 1 // 0");
    try testing.expect(n.kind == .binary and n.op == .idiv);
    n = try value_of(&p, "local x = -0.0");
    try testing.expect(n.kind == .unary);
    n = try value_of(&p, "local x = 3 & 1.5");
    try testing.expect(n.kind == .binary);
    n = try value_of(&p, "local x = 'a' .. 'b' .. \"\\65\"");
    try testing.expect(n.kind == .string and n.flags.folded);
    try testing.expectEqualStrings("abA", p.ast.str_text(@intCast(n.v)));
    n = try value_of(&p, "local x = not nil");
    try testing.expect(n.kind == .true);
    n = try value_of(&p, "local x = math.maxinteger + 1");
    try testing.expect(n.kind == .binary);
    n = try value_of(&p, "local x = 9223372036854775807 + 1");
    try testing.expect(n.kind == .int and as_int(n) == std.math.minInt(i64));
}

// More folding cases: lcode.c validop, luaO_rawarith and lvm.c rules.
test "constant folding edges" {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    var n = try value_of(&p, "local x = 0x7fffffffffffffff * 2");
    try testing.expect(n.kind == .int and as_int(n) == -2);
    n = try value_of(&p, "local x = math.mininteger // -1");
    try testing.expect(n.kind == .binary); // a global read: not a constant
    n = try value_of(&p, "local x = (-9223372036854775807 - 1) // -1");
    try testing.expect(n.kind == .int and as_int(n) == std.math.minInt(i64));
    n = try value_of(&p, "local x = 5 % 0");
    try testing.expect(n.kind == .binary); // division by zero stays for the run time
    n = try value_of(&p, "local x = 5.5 % -2");
    try testing.expect(n.kind == .float and as_float(n) == -0.5);
    n = try value_of(&p, "local x = 1 - 1.0");
    try testing.expect(n.kind == .binary); // a zero float result is not folded
    n = try value_of(&p, "local x = 0/0");
    try testing.expect(n.kind == .binary);
    n = try value_of(&p, "local x = 1 << 64");
    try testing.expect(n.kind == .int and as_int(n) == 0);
    n = try value_of(&p, "local x = 1 >> -1");
    try testing.expect(n.kind == .int and as_int(n) == 2);
    n = try value_of(&p, "local x = 2.0 | 1");
    try testing.expect(n.kind == .int and as_int(n) == 3);
    n = try value_of(&p, "local x = 2 ^ 2");
    try testing.expect(n.kind == .float and as_float(n) == 4);
    // The constant fold uses the C library's pow; Zig's std.math.pow differs in the last bit here.
    n = try value_of(&p, "local x = (2 / 7) ^ (7 / 3)");
    try testing.expect(n.kind == .float and as_float(n) == 5.376602089864076e-2);
    n = try value_of(&p, "local x = 7 / 2");
    try testing.expect(n.kind == .float and as_float(n) == 3.5);
    n = try value_of(&p, "local x = - -3");
    try testing.expect(n.kind == .int and as_int(n) == 3);
    n = try value_of(&p, "local x = ~5.0");
    try testing.expect(n.kind == .int and as_int(n) == -6);
    n = try value_of(&p, "local x = not 0");
    try testing.expect(n.kind == .false);
    n = try value_of(&p, "local x = 'a' + 1");
    try testing.expect(n.kind == .binary); // string coercion happens at run time
    // A folded `..` is not a compile-time constant for <const> (lcode.c does not fold it).
    _ = try value_of(&p, "local s <const> = 'a' .. 'b'\nlocal y = 1");
    try testing.expectEqual(.constant, p.ast.vars.items[1].attrib);
    _ = try value_of(&p, "local s <const> = 'ab'\nlocal y = 1");
    try testing.expectEqual(.compile_const, p.ast.vars.items[1].attrib);
}

// One Parser parses several chunks; its arena is reused.
test "arena reuse" {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    for (0..3) |_| {
        try testing.expect(
            try p.parse("local x = {1, 2, 3}\nfor i, v in ipairs(x) do text(v) end", .{}),
        );
    }
    try testing.expect(!try p.parse("x = ", .{}));
    try testing.expect(try p.parse("return 1", .{}));
}

// Section 3.3.1 joins a line that starts with `(` to the call above it; this parser starts a new
// statement when the parenthesis takes a method, a field or a call.
test "a parenthesis that starts a line and takes a suffix starts a statement" {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    const cases = [_]struct { []const u8, usize }{
        .{ "f(1)\n({1, 2}):map(g)", 2 },
        .{ "local x = y\n(x or {}):map(g)", 2 },
        .{ "f(1) -- note\n(function() return ')' end)()", 2 },
        .{ "f(1)\n([=e[)]=e]):upper()", 2 },
        .{ "f(1)\n(\"a\\\")\" --[[ ) ]] .. 'b'):upper()", 2 },
        .{ "f\n(1)", 1 },
        .{ "f\n(1) x = 2", 2 },
        .{ "f(1)({1}):map(g)", 1 },
        .{ "f\n  :map(g)\n  :first()", 1 },
    };
    for (cases) |case| {
        errdefer std.debug.print("source {s}\n", .{case[0]});
        try testing.expect(try p.parse(case[0], .{}));
        try testing.expectEqual(case[1], p.ast.get(p.ast.body, .list).len);
    }
}

// The source and node bounds.
test "refusal" {
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    try testing.expectEqual(null, try Parser.refusal(&p, "return 1", .{}));
    try testing.expectEqualStrings(
        "[string \"codemode\"]:1: unexpected symbol near <eof>",
        (try Parser.refusal(&p, "x = ", .{})).?,
    );
    const big = try testing.allocator.alloc(u8, ast.SOURCE_MAX + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try testing.expectEqualStrings("source exceeds 1 MiB", (try Parser.refusal(&p, big, .{})).?);
}

test "chunk id" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("[string \"codemode\"]", try Parser.chunk_id(a, "codemode"));
    try testing.expectEqualStrings("[string \"a...\"]", try Parser.chunk_id(a, "a\nb"));
    try testing.expectEqualStrings("x", try Parser.chunk_id(a, "=x"));
    try testing.expectEqualStrings("f.lua", try Parser.chunk_id(a, "@f.lua"));
}

// ---- fuzz: a bounded, seeded run on edited golden scripts and on random token sequences

const GOLDEN = @embedFile("../codemode/testdata/vm_golden.jsonl");
const FUZZ_SEED: u64 = 0x1a2b_3c4d_5e6f;
const FUZZ_CASES: u32 = 3000;
const FUZZ_LEN_MAX: usize = 1 << 12;
const FUZZ_EDITS_MAX: u32 = 4;
const FUZZ_TOKENS_MAX: u32 = 200;
const FUZZ_TOKENS = [_][]const u8{
    "local", "function", "end",    "if",       "then",     "else",  "elseif", "while", "do",
    "for",   "in",       "repeat", "until",    "return",   "break", "goto",   "::",    "x",
    "y",     "_ENV",     "self",   "(",        ")",        "{",     "}",      "[",     "]",
    "=",     "==",       "~=",     "<",        "<=",       ">",     ">=",     "+",     "-",
    "*",     "/",        "//",     "%",        "^",        "..",    "...",    "#",     "&",
    "|",     "~",        "<<",     ">>",       ",",        ";",     ":",      ".",     "1",
    "0x10",  "1.5e3",    "'s'",    "\"t\\n\"", "[[long]]", "--c\n", "nil",    "true",  "false",
    "and",   "or",       "not",    "<const>",  "<close>",  "\n",    "a.b",    "f()",   "t[1]",
};

/// One parse of `src`: a refusal has a message; an accepted parse has a body and every child
/// id and span inside the parse's lists.
fn fuzz_check(p: *Parser, src: []const u8) !void {
    if (!try p.parse(src, .{})) {
        try testing.expect(p.err().message.len > 0);
        return;
    }
    const nodes = p.ast.nodes.slice();
    const count = nodes.len;
    try testing.expect(p.ast.body != 0 and p.ast.body < count);
    const ids = p.ast.ids.items.len;
    for (1..count) |i| {
        const n = p.ast.full(@intCast(i));
        try testing.expect(n.a < count);
        try testing.expect(n.b < count);
        try testing.expect(n.c < count);
        try testing.expect(n.d < count);
        for ([_]ast.Span{ n.list, n.list2, n.vars }) |s| {
            try testing.expect(s.start + s.len <= ids);
        }
    }
}

test "lua parser fuzz: edited golden scripts and token sequences parse or fail with a message" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scripts: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, GOLDEN, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const Row = struct { code: []const u8 };
        const row =
            try std.json.parseFromSliceLeaky(Row, arena, line, .{ .ignore_unknown_fields = true });
        try scripts.append(arena, row.code);
    }
    try testing.expect(scripts.items.len > 0);
    var prng: std.Random.DefaultPrng = .init(FUZZ_SEED);
    const random = prng.random();
    var p: Parser = undefined;
    p.init(testing.allocator);
    defer p.deinit();
    var buffer: [FUZZ_LEN_MAX]u8 = undefined;
    var accepted: u32 = 0;
    for (0..FUZZ_CASES) |case| {
        var len: usize = 0;
        if (case % 2 == 0) {
            const script = scripts.items[random.uintLessThan(usize, scripts.items.len)];
            len = @min(script.len, buffer.len);
            @memcpy(buffer[0..len], script[0..len]);
            for (0..random.intRangeAtMost(u32, 1, FUZZ_EDITS_MAX)) |_| {
                len = fuzz_edit(random, &buffer, len);
            }
        } else {
            for (0..random.intRangeAtMost(u32, 1, FUZZ_TOKENS_MAX)) |_| {
                const token = FUZZ_TOKENS[random.uintLessThan(usize, FUZZ_TOKENS.len)];
                if (len + token.len + 1 > buffer.len) break;
                @memcpy(buffer[len..][0..token.len], token);
                buffer[len + token.len] = ' ';
                len += token.len + 1;
            }
        }
        errdefer std.debug.print(
            "fuzz case {d}: {f}\n",
            .{ case, std.zig.fmtString(buffer[0..len]) },
        );
        try fuzz_check(&p, buffer[0..len]);
        if (p.lx.err.kind == .none) accepted += 1;
    }
    // Both outcomes are reached: the edits keep some scripts valid and break others.
    try testing.expect(accepted > 0);
    try testing.expect(accepted < FUZZ_CASES);
}

/// One random edit of `buffer[0..len]`: a byte changed, a range deleted or a range copied.
fn fuzz_edit(random: std.Random, buffer: *[FUZZ_LEN_MAX]u8, len: usize) usize {
    if (len == 0) {
        buffer[0] = random.int(u8);
        return 1;
    }
    const at = random.uintLessThan(usize, len);
    switch (random.uintLessThan(u8, 3)) {
        0 => {
            buffer[at] = random.int(u8);
            return len;
        },
        1 => {
            const n = random.intRangeAtMost(usize, 1, @min(len - at, 16));
            @memmove(buffer[at .. len - n], buffer[at + n .. len]);
            return len - n;
        },
        else => {
            const n = @min(random.intRangeAtMost(usize, 1, @min(len - at, 32)), buffer.len - len);
            const from = random.uintLessThan(usize, len - n + 1);
            var copy: [32]u8 = undefined;
            @memcpy(copy[0..n], buffer[from..][0..n]);
            @memmove(buffer[at + n .. len + n], buffer[at..len]);
            @memcpy(buffer[at..][0..n], copy[0..n]);
            return len + n;
        },
    }
}

test "lexer: tagged raw strings and comments" {
    const alloc = testing.allocator;
    const cases = [_]struct { src: []const u8, expected: []const u8 }{
        .{ .src = "return [=wf[hello]=wf]", .expected = "hello" },
        .{ .src = "return [=wf[\nhello\n]=wf]", .expected = "hello\n" },
        .{ .src = "return [=wf[\r\nline1\r\nline2]=wf]", .expected = "line1\nline2" },
        .{
            .src = "return [=outer[a [=[x]=] [==[y]==] [=inner[z]=inner] b]=outer]",
            .expected = "a [=[x]=] [==[y]==] [=inner[z]=inner] b",
        },
        .{
            .src = "return [=re[\\d+\\s+\\\\$]=re]",
            .expected = "\\d+\\s+\\\\$",
        },
        .{
            .src = "return [=lua[return a[b[1]]]=lua]",
            .expected = "return a[b[1]]",
        },
        .{
            .src = "return [=ab[x]=a]=ab]",
            .expected = "x]=a",
        },
        .{
            .src = "return [=ab[x]]=ab]",
            .expected = "x]",
        },
        .{
            .src = "return [=ab[x]=ab\n]=ab]",
            .expected = "x]=ab\n",
        },
        .{
            .src = "--[=c[ignored ]=other] ]=c]\nreturn [=a1_b2[ok]=a1_b2]",
            .expected = "ok",
        },
    };
    for (cases) |tc| {
        var p: Parser = undefined;
        p.init(alloc);
        defer p.deinit();
        try testing.expect(try p.parse(tc.src, .{}));
        try testing.expectEqual(@as(usize, 2), p.ast.strs.items.len);
        try testing.expectEqualStrings(tc.expected, p.ast.str_text(1));
    }

    const bad = [_]struct { src: []const u8, msg: []const u8 }{
        .{
            .src = "x = [=wf[unclosed ]=other]",
            .msg = "[string \"codemode\"]:1: unfinished long string " ++
                "(starting at line 1) near <eof>",
        },
        .{
            .src = "--[=wf[unclosed comment",
            .msg = "[string \"codemode\"]:1: unfinished long comment " ++
                "(starting at line 1) near <eof>",
        },
        .{
            .src = "x = [=123[bad]=123]",
            .msg = "[string \"codemode\"]:1: invalid long string delimiter near '[='",
        },
        .{
            .src = "x = [==tag[bad]==tag]",
            .msg = "[string \"codemode\"]:1: invalid long string delimiter near '[=='",
        },
        .{
            .src = "x = [=abcdefghijklmnopqrstuvwxyz0123456[too_long]" ++
                "=abcdefghijklmnopqrstuvwxyz0123456]",
            .msg = "[string \"codemode\"]:1: invalid long string delimiter near '[='",
        },
    };
    for (bad) |tc| {
        try expect_message(tc.src, tc.msg);
    }
}
