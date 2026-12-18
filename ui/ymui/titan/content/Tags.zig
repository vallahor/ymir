//! Bounded, caller-owned text for a tags input.
const Tags = @This();
const std = @import("std");
const assert = std.debug.assert;

pub const COUNT_MAX = 16;
pub const BYTES_MAX = 64;
pub const AddError = error{ EmptyTag, LongTag, DuplicateTag, TagsFull, InvalidUtf8 };

bytes: [COUNT_MAX][BYTES_MAX]u8,
lengths: [COUNT_MAX]u8,
count: u8,

pub const empty: Tags = .{ .bytes = undefined, .lengths = undefined, .count = 0 };

pub fn at(tags: *const Tags, index: u8) []const u8 {
    assert(tags.count <= COUNT_MAX);
    assert(index < tags.count);
    return tags.bytes[index][0..tags.lengths[index]];
}

pub fn add(tags: *Tags, text: []const u8) AddError!void {
    assert(tags.count <= COUNT_MAX);
    if (text.len == 0) return error.EmptyTag;
    if (text.len > BYTES_MAX) return error.LongTag;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    for (0..tags.count) |index| {
        if (std.mem.eql(u8, tags.at(@intCast(index)), text)) return error.DuplicateTag;
    }
    if (tags.count == COUNT_MAX) return error.TagsFull;
    @memcpy(tags.bytes[tags.count][0..text.len], text);
    tags.lengths[tags.count] = @intCast(text.len);
    tags.count += 1;
}

pub fn remove(tags: *Tags, index: u8) void {
    assert(tags.count <= COUNT_MAX);
    assert(index < tags.count);
    tags.count -= 1;
    @memmove(tags.bytes[index..tags.count], tags.bytes[index + 1 .. tags.count + 1]);
    @memmove(tags.lengths[index..tags.count], tags.lengths[index + 1 .. tags.count + 1]);
}
