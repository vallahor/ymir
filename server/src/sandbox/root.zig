//! The sandbox layer: profiles, the OS backends (Seatbelt, bwrap, the pass-through), the one
//! start API for agent processes, the network allowlist and its proxy.

pub const profile = @import("profile.zig");
pub const Profile = profile.Profile;
pub const seatbelt = @import("seatbelt.zig");
pub const bwrap = @import("bwrap.zig");
pub const guard = @import("guard.zig");
pub const Guard = guard.Guard;
pub const net = @import("net.zig");
pub const proxy = @import("proxy.zig");
pub const Proxy = proxy.Proxy;
pub const relay = @import("relay.zig");

test {
    _ = profile;
    _ = seatbelt;
    _ = bwrap;
    _ = guard;
    _ = net;
    _ = proxy;
    _ = relay;
    _ = @import("macos_test.zig");
}
