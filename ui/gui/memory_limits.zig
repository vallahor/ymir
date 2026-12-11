//! The memory that a reset keeps for its next use. Past it the reset frees the blocks, so a
//! spike (the snapshot of a large session) does not stay resident after it.

/// A frame of the app loop: the host messages of one pass (at most 256 events of a few KiB)
/// and the work of one frame fit; a session snapshot decodes past it once and goes.
pub const FRAME_ARENA_KEPT_BYTES: usize = 1024 * 1024;
