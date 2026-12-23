//! Leaf test root for tree-sitter grammars, AST queries/rules, highlighting, and census.
//! Links tree-sitter only; independent of stb_png, fixture binaries, agent, runner, and host.

test {
    _ = @import("syntax/root.zig");
    _ = @import("syntax/highlight.zig");
    _ = @import("syntax/highlight_test.zig");
    _ = @import("syntax/census.zig");
    _ = @import("syntax/installer.zig");
    _ = @import("syntax/licences.zig");
    _ = @import("syntax/lua_display.zig");
    _ = @import("syntax/lua_display_test.zig");
    _ = @import("syntax/lua_display_wire.zig");
    _ = @import("syntax/lua_prepare.zig");
    _ = @import("syntax/test_blocks.zig");
    _ = @import("syntax/tree_finder.zig");
    _ = @import("syntax/universal.zig");
    _ = @import("syntax/universal_test.zig");
    _ = @import("scout/finder.zig");
    _ = @import("scout/line_finder.zig");
}
