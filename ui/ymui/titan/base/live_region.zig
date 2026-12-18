//! LiveRegion: the announcements a screen reader speaks without a focus move. A control queues
//! text with a politeness; the accessibility bridge takes the next announcement each frame.
//! Assertive text goes before polite text, the same text again is silent, empty text says
//! nothing, and the queue holds `ANNOUNCEMENTS_MAX` entries: at the limit the oldest polite
//! entry (else the oldest entry) goes. Storage is fixed, so no call allocates.

const std = @import("std");
const assert = std.debug.assert;

/// How an announcement interrupts speech: `polite` waits, `assertive` interrupts.
pub const Politeness = enum(u8) { polite, assertive };

/// The most announcements that wait for the bridge.
pub const ANNOUNCEMENTS_MAX: u32 = 16;
/// The most bytes of one announcement.
pub const TEXT_BYTES_MAX: u32 = 256;

pub const Error = error{TextTooLong};

/// One announcement; `sequence` grows by one per queued announcement and never resets.
pub const Announcement = struct {
    sequence: u64 = 0,
    politeness: Politeness = .polite,
    len: u16 = 0,
    bytes: [TEXT_BYTES_MAX]u8 = undefined,

    pub fn text(announcement: *const Announcement) []const u8 {
        assert(announcement.len <= TEXT_BYTES_MAX);
        return announcement.bytes[0..announcement.len];
    }

    fn make(sequence: u64, politeness: Politeness, content: []const u8) Announcement {
        assert(content.len <= TEXT_BYTES_MAX);
        var out: Announcement = .{ .sequence = sequence, .politeness = politeness };
        out.len = @intCast(content.len);
        @memcpy(out.bytes[0..content.len], content);
        return out;
    }
};

/// What `announce` did.
pub const Announced = union(enum) {
    /// The text was queued with this sequence number.
    queued: u64,
    /// The same text with the same politeness waits or was the last one spoken.
    duplicate,
    /// Empty text says nothing.
    empty,
};

pub const LiveRegion = struct {
    pending: [ANNOUNCEMENTS_MAX]Announcement = undefined,
    pending_len: u32 = 0,
    /// The last announcement the bridge took, per politeness: the text of the live node.
    spoken: std.EnumArray(Politeness, Announcement) = .initFill(.{}),
    sequence: u64 = 0,
    /// Announcements dropped at the limit, for diagnostics.
    dropped: u32 = 0,

    pub const empty: LiveRegion = .{};

    /// Queues `content`; see `Announced`. Text over `TEXT_BYTES_MAX` is `error.TextTooLong`.
    pub fn announce(
        region: *LiveRegion,
        content: []const u8,
        politeness: Politeness,
    ) Error!Announced {
        if (content.len > TEXT_BYTES_MAX) return error.TextTooLong;
        if (content.len == 0) return .empty;
        if (region.is_duplicate(content, politeness)) return .duplicate;
        if (region.pending_len == ANNOUNCEMENTS_MAX) {
            region.remove(region.drop_index());
            region.dropped +|= 1;
        }
        assert(region.pending_len < ANNOUNCEMENTS_MAX);
        region.sequence += 1;
        region.pending[region.pending_len] = .make(region.sequence, politeness, content);
        region.pending_len += 1;
        return .{ .queued = region.sequence };
    }

    /// The next announcement for the bridge: the oldest assertive one, else the oldest polite
    /// one. It becomes the spoken text of its politeness.
    pub fn next(region: *LiveRegion) ?Announcement {
        if (region.pending_len == 0) return null;
        var index: u32 = 0;
        for (region.pending[0..region.pending_len], 0..) |*entry, i| {
            if (entry.politeness == .assertive) {
                index = @intCast(i);
                break;
            }
        }
        const out = region.pending[index];
        region.remove(index);
        region.spoken.set(out.politeness, out);
        return out;
    }

    /// The text the live node of `politeness` shows now.
    pub fn current(region: *const LiveRegion, politeness: Politeness) []const u8 {
        return region.spoken.getPtrConst(politeness).text();
    }

    pub fn pending_count(region: *const LiveRegion) u32 {
        return region.pending_len;
    }

    /// Drops the waiting announcements and the spoken texts; the sequence keeps counting, so a
    /// bridge still sees the next announcement as new.
    pub fn clear(region: *LiveRegion) void {
        region.pending_len = 0;
        region.spoken = .initFill(.{});
    }

    fn is_duplicate(region: *const LiveRegion, content: []const u8, politeness: Politeness) bool {
        var index = region.pending_len;
        while (index > 0) {
            index -= 1;
            const entry = &region.pending[index];
            if (entry.politeness == politeness) return std.mem.eql(u8, entry.text(), content);
        }
        return std.mem.eql(u8, region.current(politeness), content);
    }

    fn drop_index(region: *const LiveRegion) u32 {
        assert(region.pending_len > 0);
        for (region.pending[0..region.pending_len], 0..) |*entry, i| {
            if (entry.politeness == .polite) return @intCast(i);
        }
        return 0;
    }

    fn remove(region: *LiveRegion, index: u32) void {
        assert(index < region.pending_len);
        const tail = region.pending[index + 1 .. region.pending_len];
        for (tail, index..) |entry, i| region.pending[i] = entry;
        region.pending_len -= 1;
    }
};

test "titan: live region speaks assertive first, drops duplicates and keeps the sequence" {
    var region: LiveRegion = .empty;
    try std.testing.expectEqual(Announced{ .queued = 1 }, try region.announce("Saved", .polite));
    try std.testing.expectEqual(Announced.duplicate, try region.announce("Saved", .polite));
    try std.testing.expectEqual(Announced.empty, try region.announce("", .assertive));
    const failed = try region.announce("Failed", .assertive);
    try std.testing.expectEqual(Announced{ .queued = 2 }, failed);
    try std.testing.expectEqual(2, region.pending_count());

    const first = region.next().?;
    try std.testing.expectEqualStrings("Failed", first.text());
    try std.testing.expectEqual(2, first.sequence);
    try std.testing.expectEqualStrings("Saved", region.next().?.text());
    try std.testing.expect(region.next() == null);
    try std.testing.expectEqualStrings("Saved", region.current(.polite));
    // The text just spoken is silent again; another politeness is not.
    try std.testing.expectEqual(Announced.duplicate, try region.announce("Saved", .polite));
    try std.testing.expectEqual(Announced{ .queued = 3 }, try region.announce("Saved", .assertive));

    region.clear();
    try std.testing.expectEqual(0, region.pending_count());
    try std.testing.expectEqualStrings("", region.current(.polite));
    try std.testing.expectEqual(Announced{ .queued = 4 }, try region.announce("Saved", .polite));
    const long: [TEXT_BYTES_MAX + 1]u8 = @splat('a');
    try std.testing.expectError(error.TextTooLong, region.announce(&long, .polite));
}

test "titan: live region drops the oldest polite announcement at the limit" {
    var region: LiveRegion = .empty;
    _ = try region.announce("alert", .assertive);
    var buffer: [8]u8 = undefined;
    for (0..ANNOUNCEMENTS_MAX - 1) |i| {
        _ = try region.announce(try std.mem.print(&buffer, "p{d}", .{i}), .polite);
    }
    try std.testing.expectEqual(ANNOUNCEMENTS_MAX, region.pending_count());
    _ = try region.announce("last", .polite);
    try std.testing.expectEqual(ANNOUNCEMENTS_MAX, region.pending_count());
    try std.testing.expectEqual(1, region.dropped);
    try std.testing.expectEqualStrings("alert", region.next().?.text());
    try std.testing.expectEqualStrings("p1", region.next().?.text());
}
