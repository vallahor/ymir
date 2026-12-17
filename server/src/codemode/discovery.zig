//! Per-session dedup of signature() and contract(). The first lookup of a name in a session
//! gives the full text; the same lookup in a later run of the session, before a fold, gives a
//! one-line reference to the earlier text. A lookup is known by its kind, its name and the hash
//! of the text it gave: a text that changed (a new schema, a new refusal) is full again. Repeats
//! in one run give the full text: a script may compare them. A fold drops the history the
//! earlier text was in: reset_on_fold() makes the next lookups full again.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const Lookup = enum { signature, contract, topic };

pub const Verdict = enum {
    /// Give the full text.
    full,
    /// An earlier run of the session gave it: give compact_ref.
    seen,
};

/// The lookups a session keeps; past it the oldest goes.
pub const ENTRIES_MAX = 64;

pub const DiscoveryDedup = struct {
    /// The run that looks up now; 0: no run began.
    generation: u32 = 0,
    keys: [ENTRIES_MAX]u64 = @splat(0),
    /// The hash of the text each lookup gave last.
    contents: [ENTRIES_MAX]u64 = @splat(0),
    generations: [ENTRIES_MAX]u32 = @splat(0),
    len: u32 = 0,
    next: u32 = 0,

    /// A new run of the session; its generation.
    pub fn begin_run(dedup: *DiscoveryDedup) u32 {
        dedup.generation +%= 1;
        if (dedup.generation == 0) dedup.generation = 1;
        return dedup.generation;
    }

    /// The lookup of `name` that gives `text`, in the run `generation`.
    pub fn lookup(
        dedup: *DiscoveryDedup,
        kind: Lookup,
        name: []const u8,
        text: []const u8,
        generation: u32,
    ) Verdict {
        assert(generation != 0);
        const key = key_of(kind, name);
        const content = std.hash.Wyhash.hash(0, text);
        for (0..dedup.len) |i| {
            if (dedup.keys[i] != key) continue;
            if (dedup.contents[i] != content) {
                // The text changed: the earlier one is stale.
                dedup.contents[i] = content;
                dedup.generations[i] = generation;
                return .full;
            }
            return if (dedup.generations[i] == generation) .full else .seen;
        }
        dedup.keys[dedup.next] = key;
        dedup.contents[dedup.next] = content;
        dedup.generations[dedup.next] = generation;
        dedup.next = (dedup.next + 1) % ENTRIES_MAX;
        dedup.len = @min(dedup.len + 1, ENTRIES_MAX);
        return .full;
    }
    /// Removes one `(kind, name)` entry so a subsequent lookup emits the full text again.
    pub fn forget(dedup: *DiscoveryDedup, kind: Lookup, name: []const u8) void {
        const key = key_of(kind, name);
        for (0..dedup.len) |i| {
            if (dedup.keys[i] == key) {
                dedup.keys[i] = 0;
                dedup.contents[i] = 0;
                dedup.generations[i] = 0;
            }
        }
    }

    /// Clears all entries recorded during `generation` (e.g. after a failed or truncated/spilled
    /// response so the model can fetch the full text again instead of seeing "unchanged").
    pub fn invalidate_generation(dedup: *DiscoveryDedup, generation: u32) void {
        if (generation == 0) return;
        for (0..dedup.len) |i| {
            if (dedup.generations[i] == generation) {
                dedup.keys[i] = 0;
                dedup.contents[i] = 0;
                dedup.generations[i] = 0;
            }
        }
    }

    /// A fold dropped the earlier texts: all lookups are full again.
    pub fn reset_on_fold(dedup: *DiscoveryDedup) void {
        dedup.* = .{ .generation = dedup.generation };
    }
};

fn key_of(kind: Lookup, name: []const u8) u64 {
    return std.hash.Wyhash.hash(@backingInt(kind), name);
}
/// The session's tracker and the run's generation, as the helpers reach them.
pub const Link = struct {
    mutex: *std.Io.Mutex,
    io: std.Io,
    dedup: *DiscoveryDedup,
    generation: u32,

    pub fn lookup(link: Link, kind: Lookup, name: []const u8, text: []const u8) Verdict {
        link.mutex.lockUncancelable(link.io);
        defer link.mutex.unlock(link.io);
        return link.dedup.lookup(kind, name, text, link.generation);
    }
};

/// The one line that stands for a text an earlier run of the session gave.
pub fn compact_ref(arena: Allocator, kind: Lookup, name: []const u8) Allocator.Error![]const u8 {
    if (kind == .topic) {
        return std.fmt.allocPrint(
            arena,
            "help{{load=\"{s}\"}}: already loaded earlier in this session; follow its card " ++
                "above (pass help{{load=\"{s}\", full=true}} to show again).",
            .{ name, name },
        );
    }
    return std.fmt.allocPrint(
        arena,
        "{s}(\"{s}\"): unchanged; an earlier codemode call of this session shows it in full. " ++
            "{s}(\"{s}\", {{full=true}}) shows it again.",
        .{ @tagName(kind), name, @tagName(kind), name },
    );
}
test "discovery: invalidate_generation rolls back spilled lookups without clearing older ones" {
    var dedup: DiscoveryDedup = .{};
    const g1 = dedup.begin_run();
    try std.testing.expectEqual(Verdict.full, dedup.lookup(.signature, "read", "sig-read", g1));
    const g2 = dedup.begin_run();
    try std.testing.expectEqual(Verdict.full, dedup.lookup(.signature, "http", "sig-http", g2));
    dedup.invalidate_generation(g2);
    const g3 = dedup.begin_run();
    // g1 entry remains seen; g2 entry was invalidated and returns full again.
    try std.testing.expectEqual(Verdict.seen, dedup.lookup(.signature, "read", "sig-read", g3));
    try std.testing.expectEqual(Verdict.full, dedup.lookup(.signature, "http", "sig-http", g3));
}

test {
    _ = @import("capability_search.zig");
    _ = @import("http_egress.zig");
    _ = @import("path_miss_guard.zig");
}
