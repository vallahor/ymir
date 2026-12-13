//! Tree-sitter syntax primitives: grammar registry, AST query engine, and declarative AST rules.

pub const ts = @import("ts.zig");
pub const grammars = @import("grammars.zig");
pub const ast_query = @import("ast_query.zig");
pub const ast_rules = @import("ast_rules.zig");

test {
    _ = ts;
    _ = grammars;
    _ = ast_query;
    _ = ast_rules;
    _ = @import("ast_rules_test.zig");
}
