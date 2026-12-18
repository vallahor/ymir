//! Titan gallery conformance runner (re-exports L1 `ymui.conformance` bound to `Gallery`).
const std = @import("std");
const ymui = @import("ymui");
const gallery_file = @import("gallery.zig");

const Context = ymui.Context;
const Gallery = gallery_file.Gallery;
const Script = ymui.testing.Script;

pub const Step = ymui.conformance.Step;
pub const gallery_trace = @embedFile("../testdata/gallery_script.txt");
pub const gallery_clipboard = ymui.conformance.gallery_clipboard;
pub const gallery_script = ymui.conformance.gallery_script;
pub const first_difference = ymui.conformance.first_difference;

/// Runs the gallery script on `r`, whose events come from `script`, and writes the trace.
pub fn run_gallery(ctx: *Context, r: anytype, script: *Script, writer: *std.Io.Writer) !void {
    var gallery: Gallery = .{};
    return ymui.conformance.run_gallery_view(&gallery, ctx, r, script, writer);
}
