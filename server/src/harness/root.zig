//! The harness tools: read, write, edit, bash, grep, find and ls, their result shaping, the
//! warm shells and the background jobs. Callers reach them through `catalog.Catalog`.

pub const catalog = @import("catalog.zig");
pub const model_text = @import("model_text.zig");
pub const files = @import("files.zig");
pub const outcome = @import("outcome.zig");
pub const procs = @import("procs.zig");

test {
    _ = catalog;
    _ = model_text;
    _ = files;
    _ = outcome;
    _ = procs;
    _ = @import("procs_test.zig");
}
