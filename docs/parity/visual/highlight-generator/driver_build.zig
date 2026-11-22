//! Stage at the root of a disposable server export, beside its normal build file.
const std = @import("std");

pub fn build(b: *std.Build) void {
    @import("build.zig").build(b);
    // Keep the pinned module's C libraries, grammar queries and build options. Only the
    // entry point differs. The dedicated step does not depend on the normal install step.
    const server = b.modules.get("ymir_server").?;
    server.root_source_file = b.path("server/src/visual_highlights.zig");
    const exe = b.addExecutable(.{ .name = "visual-highlights", .root_module = server });
    b.step("sidecar", "Build the frozen scene highlight driver").dependOn(
        &b.addInstallArtifact(exe, .{}).step,
    );
}
