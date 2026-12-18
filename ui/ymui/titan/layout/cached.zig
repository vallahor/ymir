//! Layer 3 Subtree Cache (`titan.cached`, docs/design/levi.md §5.3).
//! On a valid hit, skips `body`, emits a pinned Levi proxy leaf with stored outer geometry,
//! and replays recorded render commands, hit zones, probes, focus tab stops, and a11y nodes
//! shifted by exact origin delta while touching all accessed `state.zig` keys.
//! On a miss or automatic bypass (animation, caret/IME, pointer capture, floating layer, or
//! state mutation), executes `body` and records into the bounded zero-alloc replay arena.

const ymui = @import("ymui");
const levi = @import("levi");

pub const CachedKey = ymui.subtree_cache.CachedKey;
pub const Stats = ymui.subtree_cache.Stats;
pub const InteractiveStamp = ymui.subtree_cache.InteractiveStamp;
pub const Constraints = levi.Constraints;
pub const CachedReturnError = ymui.subtree_cache.CachedReturnError;

/// Runs `body(ctx, args)` behind Layer 3 subtree caching.
pub fn cached(
    ctx: *ymui.Context,
    key: CachedKey,
    comptime body: anytype,
    args: anytype,
) CachedReturnError(@TypeOf(body))!void {
    return ymui.subtree_cache.cached(ctx, key, body, args);
}
