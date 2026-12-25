//! CodeIr: the lowered syntax facts of one file in one relocatable buffer, generic over every
//! grammar (built in or installed) and every outline query. Design:
//! `docs/architecture/code-ir-design.md`.
const std = @import("std");

pub const CodeIr = @import("CodeIr.zig");
pub const binary_fuse = @import("binary_fuse.zig");
pub const builder = @import("builder.zig");
pub const validate = @import("validate.zig");
pub const materialize = @import("materialize.zig");
pub const query_eval = @import("query_eval.zig");
pub const lower_v0 = @import("lower_v0.zig");
pub const lower_ts = @import("lower_ts.zig");
pub const lower_approx = @import("lower_approx.zig");
pub const disk_cache = @import("disk_cache.zig");
pub const prewarm = @import("prewarm.zig");
pub const roaring = @import("roaring.zig");
pub const repo_index = @import("repo_index.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("code_ir_test.zig");
}
