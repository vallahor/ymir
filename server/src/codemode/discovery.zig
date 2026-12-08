//! Per-session dedup of signature() and contract(). The first lookup of a name in a session
//! gives the full text; the same lookup in a later run of the session, before a fold, gives a
//! one-line reference to the earlier text. Repeats in one run give the full text: a script may
//! compare them. A fold drops the history the earlier text was in: reset_on_fold() makes the
//! next lookups full again.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const Lookup = enum { signature, contract };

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
    generations: [ENTRIES_MAX]u32 = @splat(0),
    len: u32 = 0,
    next: u32 = 0,

    /// A new run of the session; its generation.
    pub fn begin_run(dedup: *DiscoveryDedup) u32 {
        dedup.generation +%= 1;
        if (dedup.generation == 0) dedup.generation = 1;
        return dedup.generation;
    }

    /// The lookup of `name` in the run `generation`.
    pub fn lookup(dedup: *DiscoveryDedup, kind: Lookup, name: []const u8, generation: u32) Verdict {
        assert(generation != 0);
        const key = key_of(kind, name);
        for (dedup.keys[0..dedup.len], dedup.generations[0..dedup.len]) |k, g| {
            if (k == key) return if (g == generation) .full else .seen;
        }
        dedup.keys[dedup.next] = key;
        dedup.generations[dedup.next] = generation;
        dedup.next = (dedup.next + 1) % ENTRIES_MAX;
        dedup.len = @min(dedup.len + 1, ENTRIES_MAX);
        return .full;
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

    pub fn lookup(link: Link, kind: Lookup, name: []const u8) Verdict {
        link.mutex.lockUncancelable(link.io);
        defer link.mutex.unlock(link.io);
        return link.dedup.lookup(kind, name, link.generation);
    }
};

/// The one line that stands for a text an earlier run of the session gave.
pub fn compact_ref(arena: Allocator, kind: Lookup, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{s}(\"{s}\"): unchanged; an earlier codemode call of this session shows it in full. " ++
            "{s}(\"{s}\", {{full=true}}) shows it again.",
        .{ @tagName(kind), name, @tagName(kind), name },
    );
}
