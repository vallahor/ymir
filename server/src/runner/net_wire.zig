//! Minimal stub for `x-ymir/net/*` wire handlers while lane R-WIRE removes the wire routes.
//! The net engine (`server/src/nets/`) was removed in lane R-ENGINE.

const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("../wire/protocol.zig");
const store = @import("../store/store.zig");
const Coordinator = @import("../workers/tools.zig");

pub const LIST_LIMIT_DEFAULT: u32 = 50;
pub const LIST_LIMIT_MAX: u32 = 200;
pub const LOG_LIMIT_DEFAULT: u32 = 50;
pub const LOG_LIMIT_MAX: u32 = 500;

pub const Error = error{OutOfMemory};

pub const GetOutcome = union(enum) {
    found: protocol.XNetGetResult,
    not_found,
};

pub const EditOutcome = union(enum) {
    replied: struct {
        result: protocol.XNetEditResult,
        event: ?protocol.XNetUpdatedData = null,
    },
    not_found,
};

pub const ControlOutcome = union(enum) {
    replied: struct {
        result: protocol.XNetControlResult,
        event: ?protocol.XNetUpdatedData = null,
    },
    not_found,
    conflict: []const u8,
};

pub fn list(
    _: store.Db,
    _: Allocator,
    _: ?protocol.XNetRunState,
    _: u32,
) Error!protocol.XNetListResult {
    return .{ .runs = &.{} };
}

pub fn get(
    _: Allocator,
    _: Allocator,
    _: store.Db,
    _: []const u8,
    _: u32,
) Error!GetOutcome {
    return .not_found;
}

pub fn edit(
    _: Allocator,
    _: Allocator,
    _: store.Db,
    _: protocol.XNetEditParams,
    _: []const u8,
    _: i64,
) Error!EditOutcome {
    return .not_found;
}

pub fn control(
    _: Allocator,
    _: Allocator,
    _: store.Db,
    _: protocol.XNetControlParams,
    _: []const u8,
    _: i64,
    _: ?*Coordinator,
) Error!ControlOutcome {
    return .not_found;
}
