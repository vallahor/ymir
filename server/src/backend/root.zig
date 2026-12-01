//! Agent backends: official clients of external products driven with Ymir's codemode as
//! the only tool, built strictly bottom-up by layer.

pub const descriptor = @import("descriptor.zig");
pub const child = @import("child.zig");

test {
    _ = descriptor;
    _ = child;
}
