//! Native VT500 escape parser, Unicode grapheme/width tables, and in-memory terminal model.

pub const unicode = @import("unicode.zig");
pub const parser = @import("parser.zig");
pub const terminal = @import("terminal.zig");

pub const Parser = parser.Parser;
pub const CSI = parser.CSI;
pub const Esc = parser.Esc;
pub const Action = parser.Action;
pub const Terminal = terminal.Terminal;
pub const Style = terminal.Style;
pub const Cell = terminal.Cell;
pub const sgr = terminal.sgr;

test {
    _ = unicode;
    _ = parser;
    _ = terminal;
}
