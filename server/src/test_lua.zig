//! Leaf test root for the native Lua 5.4 VM, regex engine, and script runner.
//! Kept independent of sqlite, tree-sitter, codemode, harness, runner, and host for fast rebuilds.

test {
    _ = @import("script.zig");
    _ = @import("lua/script_lib.zig");
    _ = @import("lua/ast.zig");
    _ = @import("lua/lexer.zig");
    _ = @import("lua/parser.zig");
    _ = @import("lua/value.zig");
    _ = @import("lua/eval.zig");
    _ = @import("lua/eval_ast.zig");
    _ = @import("lua/engine.zig");
    _ = @import("lua/origin.zig");
    @import("std").testing.refAllDecls(@import("lua/table_meta.zig"));
    _ = @import("lua/support/text.zig");
    _ = @import("lua/support/json.zig");
    _ = @import("lua/support/unicode_print.zig");
    _ = @import("lua/parser_test.zig");
    _ = @import("lua/load.zig");
    _ = @import("lua/support/io.zig");
    _ = @import("lua/support/os_date.zig");
    _ = @import("lua/toon.zig");
    _ = @import("lua/lib_string.zig");
    _ = @import("lua/support/regex.zig");
    _ = @import("regex/match.zig");
    _ = @import("regex/call.zig");
    _ = @import("regex/regex.zig");
    _ = @import("regex/pike.zig");
    _ = @import("regex/grep_syntax.zig");
    _ = @import("fuzz_lua.zig");
}
