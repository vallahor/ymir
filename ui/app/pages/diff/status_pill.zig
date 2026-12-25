//! The pill with the change letter of a file (`M`, `A`, `D`, `R`). The Diff, Git and Files views
//! draw it, so that a status has one letter and one tone in all of them.

const titan = @import("titan");
const wire = @import("ymir_client").wire;

const Badge = titan.components.Badge;
const Element = titan.elements.Element;
const div = titan.elements.div;

/// Each pill has the width of the widest letter, so that the paths beside it share one x.
pub fn new(ctx: *titan.Context, status: wire.VcsFileStatus) Element {
    if (ctx.metrics.unit == .pixel) {
        const padding: f32 = @floatFromInt(ctx.metrics.space(.xs));
        const width = @ceil(ctx.text_advance(.small, "M")) + 2 * padding;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const Spec = struct { []const u8, titan.command.ColorToken, titan.command.Rgba };
        const letter, const color, const rgba = switch (status) {
            .added => Spec{ "A", .success, tokens.success },
            .deleted => Spec{ "D", .danger, tokens.danger },
            .renamed => Spec{ "R", .warning, tokens.tool },
            .modified => Spec{ "M", .warning, tokens.tool },
        };
        return div().w(.{ .fixed = width }).items_center().justify_center().child(
            titan.elements.text(letter).text_role(.mono).text_color(color).ink(rgba)
                .whitespace_nowrap(),
        );
    }
    const padding: f32 = @floatFromInt(ctx.metrics.space(.md));
    const width = @ceil(ctx.text_advance(.small, "M")) + 2 * padding;
    return div().w(.{ .fixed = width }).items_center().justify_center().child(switch (status) {
        .added => Badge.new("A", .success),
        .deleted => Badge.new("D", .danger),
        .renamed => Badge.new("R", .warning),
        .modified => Badge.new("M", .warning),
    });
}
