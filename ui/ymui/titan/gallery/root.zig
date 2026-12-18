//! Titan gallery, wave demos, conformance runner, and component integration tests.
const std = @import("std");

pub const gallery = @import("gallery.zig");
pub const GalleryKit = @import("gallery_kit.zig");
pub const conformance = @import("conformance.zig");
pub const ComponentsPage = @import("ComponentsPage.zig");
pub const elements_chat = @import("elements_chat.zig");
pub const Wave7Arrangement = @import("Wave7Arrangement.zig");
pub const Wave7Dates = @import("Wave7Dates.zig");
pub const Wave7Editing = @import("Wave7Editing.zig");
pub const Wave7Fields = @import("Wave7Fields.zig");
pub const Wave7Navigation = @import("Wave7Navigation.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("a11y_test.zig");
    _ = @import("capture_test.zig");
    _ = @import("component_test.zig");
    _ = @import("components_test.zig");
    _ = @import("elements_test.zig");
    _ = @import("frame_test.zig");
    _ = @import("gallery_test.zig");
    _ = @import("gallery_wave7_test.zig");
    _ = @import("kit_test.zig");
    _ = @import("popup_drag_test.zig");
    _ = @import("themes_test.zig");
    _ = @import("view_test.zig");
}
