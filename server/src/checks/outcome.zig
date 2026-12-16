//! A check's outcome and its spelling at the tool boundary.
const std = @import("std");
const Outcome = @This();

tag: Tag,
count: usize = 0,

pub const Tag = enum { unknown, clean, diagnostics, failed, cancelled, timeout };

pub fn wire(outcome: Outcome) Wire {
    return .{
        .outcome = switch (outcome.tag) {
            .unknown => "Unknown",
            .clean => "Clean",
            .diagnostics => "Diagnostics",
            .failed => "Failed",
            .cancelled => "Cancelled",
            .timeout => "Timeout",
        },
        .count = outcome.count,
    };
}

const Wire = struct { outcome: []const u8, count: usize };

pub fn tag_from_wire(name: []const u8) ?Tag {
    const longest = "Diagnostics".len;
    if (name.len > longest) return null;
    var buffer: [longest]u8 = undefined;
    const lower = buffer[0..name.len];
    std.ascii.lowerString(lower, name);
    return std.meta.stringToEnum(Tag, lower);
}
