//! Temporary exceptions to phase 2 rule I5. Never add a new widget here.
const std = @import("std");

const Site = struct {
    /// The file name with no folder: the folder and its separator differ by module and host.
    file: []const u8,
    function: []const u8,

    pub fn matches(site: Site, src: std.lang.SourceLocation) bool {
        return std.mem.eql(u8, std.fs.path.basename(src.file), site.file) and
            std.mem.eql(u8, src.fn_name, site.function);
    }
};

// The rich-block cell renderer shares one label source across chart rows and series.
// Its callers need stable row and series keys, not a hash of the displayed value.
pub const cell_text: Site = .{ .file = "rich_block_view.zig", .function = "cell_text" };

pub const positional: Site = .{ .file = "elements.zig", .function = "position_src" };

// Separate trees under these legacy scopes restart child position at zero. The root
// scopes need names at their mounts (I4). Do not exempt named ids or other callers.
pub const POSITIONAL_PARENTS = [_]Site{
    .{ .file = "app.zig", .function = "draw_window" },
    .{ .file = "app.zig", .function = "draw_popup" },
    .{ .file = "palette.zig", .function = "draw_model_popup" },
    .{ .file = "timeline_view.zig", .function = "draw" },
    .{ .file = "timeline_view.zig", .function = "draw_fence" },
};
