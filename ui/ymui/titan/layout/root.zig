//! Titan Layer 3 subtree cache and Layer 4 virtualization (`ui/ymui/titan/layout/`,
//! docs/design/levi.md §5.3–5.4).

pub const cached = @import("cached.zig");
pub const List = @import("List.zig");
pub const MeasuredList = @import("MeasuredList.zig");
pub const ScrollArea = @import("ScrollArea.zig");

pub const CachedKey = cached.CachedKey;
pub const SubtreeCacheStats = cached.Stats;

test {
    _ = cached;
    _ = List;
    _ = MeasuredList;
    _ = ScrollArea;
    _ = @import("list_test.zig");
    _ = @import("scroll_area_test.zig");
}
