//! Leaf test root for wire, SQLite store, spend, vault, platform, process, and loop.
//! Kept independent of tree-sitter, stb_png, fixture binaries, codemode, runner, and host.

test {
    _ = @import("catalog/model_catalog.zig");
    _ = @import("store/sqlite.zig");
    _ = @import("store/store.zig");
    _ = @import("store/ymir_db.zig");
    _ = @import("store/private.zig");
    _ = @import("store/plan_profile.zig");
    _ = @import("spend/prices.zig");
    _ = @import("spend/usage_ledger.zig");
    _ = @import("spend/usage_summary.zig");
    _ = @import("spend/usage_summary_test.zig");
    _ = @import("zip_pack.zig");
    _ = @import("wire/scan.zig");
    _ = @import("wire/codec.zig");
    _ = @import("wire/document.zig");
    _ = @import("wire/members.zig");
    _ = @import("wire/frame.zig");
    _ = @import("wire/ids.zig");
    _ = @import("wire/methods.zig");
    _ = @import("wire/errors.zig");
    _ = @import("wire/protocol.zig");
    _ = @import("wire/event.zig");
    _ = @import("wire/envelope.zig");
    _ = @import("wire/golden_test.zig");
    _ = @import("platform/sleep_assertion.zig");
    _ = @import("platform/paths.zig");
    _ = @import("platform/glob.zig");
    _ = @import("platform/shell_words.zig");
    _ = @import("platform/project.zig");
    _ = @import("platform/lifeline.zig");
    _ = @import("platform/harden.zig");
    _ = @import("platform/file_lock.zig");
    _ = @import("clock.zig");
    _ = @import("loop/root.zig");
    _ = @import("process/root.zig");
    _ = @import("vault/root.zig");
}
