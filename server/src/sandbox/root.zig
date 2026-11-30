//! The sandbox layer: profiles, the OS backends (Seatbelt, bwrap, the pass-through), the one
//! start API for agent processes, the network allowlist and its proxy.

pub const Profile = @import("profile.zig");
pub const seatbelt = @import("seatbelt.zig");
pub const bwrap = @import("bwrap.zig");
pub const guard = @import("guard.zig");
pub const Guard = guard.Guard;
pub const net = @import("net.zig");
pub const Proxy = @import("proxy.zig");
pub const relay = @import("relay.zig");
pub const level = @import("level.zig");

test {
    _ = Profile;
    _ = seatbelt;
    _ = bwrap;
    _ = guard;
    _ = net;
    _ = Proxy;
    _ = relay;
    _ = level;
    if (comptime @import("builtin").os.tag == .macos) {
        _ = @import("macos_test.zig");
    }
}
