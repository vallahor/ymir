//! Hash the named inputs of one retained row. Never hash a slice address or struct padding.
const std = @import("std");

pub fn hash(inputs: anytype) u64 {
    var state = std.hash.Wyhash.init(0);
    inline for (@typeInfo(@TypeOf(inputs)).@"struct".field_names) |name| {
        const field = @field(inputs, name);
        switch (@TypeOf(field)) {
            []const u8 => {
                std.hash.autoHash(&state, field.len);
                state.update(field);
            },
            f32 => std.hash.autoHash(&state, @as(u32, @bitCast(field))),
            else => std.hash.autoHash(&state, field),
        }
    }
    return state.final();
}
