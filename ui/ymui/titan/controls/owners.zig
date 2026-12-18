//! Exclusive kit looks. Use distinct enum names: `.tab` is also a key and a semantic role.
//! Shared looks (e.g. `.icon` and `.subtle`) and components without a private look have no entry.
//! Paths are relative to `ui/`. The style table defines the looks; only the owners consume them.
pub const Look = enum { tabs_item_look, toggle_track_look };

pub fn owner(look: Look) []const u8 {
    return switch (look) {
        .tabs_item_look => "ymui/titan/containers/tabs.zig",
        .toggle_track_look => "ymui/titan/controls/kit_toggle.zig",
    };
}
