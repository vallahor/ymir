//! Titan content: content views: markdown, code, diff, tables, charts.
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const Rope = @import("rope.zig");
pub const code_editor = @import("code_editor.zig");
pub const CodeEditor = code_editor.CodeEditor;
pub const EditorState = code_editor.EditorState;

test {
    std.testing.refAllDecls(@This());
    _ = Rope;
    _ = code_editor;
}
