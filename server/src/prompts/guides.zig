//! Static guide note prose and enum-indexed lookup tables for guide, phase, composite, and
//! route hints. Pure data with zero runtime dependencies.

const std = @import("std");
const texts = @import("texts.zig");

pub const Kind = enum {
    /// A grep whose matches lie in at most 3 definitions of at most 2 files: read them by name.
    body,
    /// A bash command that sleeps 5 s or more: wait_for.
    wait,
    /// 2 or more subagent status or activity calls in one batch: subagent.status{activity=true}.
    subagents,
    /// A shell grep, rg, find, ls or cat under a library root: the path tool's call in the root
    /// form.
    root,
    /// A literal grep whose hits need reading and no read in the batch: one scout call with the
    /// bodies.
    search,
    /// A read-only call with one read op directly after another read-only call with one read op.
    single_read,
    /// A first sliced read (offset/limit or lines=) on a <= 800-line file not read whole or edited.
    sliced_read,
    /// A single-file edit{path, find=...} whose matched lines were already shown by read{}.
    old_text_edit,
    /// A subagent start with query_skip while a session scout id covers its task: the clone.
    clone,
    /// A read of a source file before the first edit whose sibling test file is not read: name it.
    tests,
    /// One change repeated in several files: edit{steps=...} (an extra line).
    edits,
    /// tests{} ran twice in a row with no intervening edit or write.
    repeat_tests,
    /// Main started 2+ loose lanes or a 2nd lane while one runs outside a workflow.
    route_loose,
    /// Main edited a checkout file with no open inline stage and no live child for it.
    route_inline,
    /// done{}/deliver{} refused with ResultRefusal or empty pass_schema fields.
    route_result,
    /// Parent called done{}/ended its turn while children are still live.
    route_children,
    /// A call refused with RouteRefusal or InputRefusal.
    route_refused,
    /// 2+ subagent.status{} calls in one batch or status within 30 s of start with no mail.
    route_status,
    /// A subagent start verb used query_skip while a session scout covers its task.
    route_clone,
    /// A code/fix/integrate child ended pass with no review/eval started.
    route_review,
    /// A cleanup was refused with CleanupRefusal.not_merged_not_saved.
    route_cleanup,

    pub fn is_route(kind: Kind) bool {
        return switch (kind) {
            .route_loose,
            .route_inline,
            .route_result,
            .route_children,
            .route_refused,
            .route_status,
            .route_clone,
            .route_review,
            .route_cleanup,
            => true,
            else => false,
        };
    }
};

/// The start of a guide line in a tool result.
pub const PREFIX = "[ymir guide] ";

/// The embedded texts; `text` gives the one of this session.
pub const TEXT = texts.embedded_array(Kind, .guides, "");

pub fn text(kind: Kind) []const u8 {
    return texts.get_tag(.guides, "", Kind, kind);
}

pub const Phase = enum {
    none,
    /// No change yet.
    explore,
    /// A change after the last verification.
    changed,
    /// A verification failed after a change.
    failed,
    /// The same verification failed again after a fix, at the same first error location.
    hard,
    /// A verification passed after the last change; it is not the done call.
    checked,
    /// The done call, or a declared check that covers the changed files, passed after the last
    /// change.
    done,
};

/// The head of each phase's line; `line` fills in the session's values.
pub const PHASE_TEXT = phases: {
    @setEvalBranchQuota(100_000);
    var out: std.enums.EnumArray(Phase, []const u8) = .initFill("");
    for (std.enums.values(Phase)) |phase| {
        if (phase == .none) continue;
        out.set(phase, texts.embedded(
            .guides,
            @field(texts.Key(.guides), "phase_" ++ @tagName(phase)),
        ));
    }
    break :phases out;
};

pub fn phase_text(phase: Phase) []const u8 {
    return switch (phase) {
        .none => "",
        inline else => |tag| texts.get(
            .guides,
            @field(texts.Key(.guides), "phase_" ++ @tagName(tag)),
        ),
    };
}

/// The line that a streak of read-only calls gets, after `prefix`.
pub fn read_streak(
    arena: std.mem.Allocator,
    prefix: []const u8,
    calls: u32,
) std.mem.Allocator.Error![]const u8 {
    const line = try texts.render_alloc(arena, texts.get(.guides, .read_streak), &.{
        .{ .name = "calls", .text = try arena.print("{d}", .{calls}) },
    });
    return std.mem.concat(arena, u8, &.{ prefix, line });
}

/// The embedded text; `why` gives the one of this session.
pub const WHY = texts.embedded(.guides, .why);
/// The why line's clause of the `expect` outcome piece.
pub const WHY_EXPECT = texts.embedded(.guides, .why_expect);
pub const DONE_MARK = "Done when:";
/// The start of the source block a failed verification may carry: its paths are no failures.
pub const CONTEXT_HEAD = "Source at the failures:";
/// The changed line when every changed file is a doc: no tests cover a doc.
pub const DOCS_ONLY = texts.embedded(.guides, .docs_only);

pub const Composite = enum {
    /// A compile check failed.
    c1,
    /// A test failed with a frame outside the test file.
    c2,
    /// A test failed again after a fix, in the same file at another line.
    c4,
    /// A compile check passed after a change.
    c7,
    /// Every changed file is a test file and no tests ran.
    c9,
};

/// Each composite's introduction; its snippet follows on the next line.
pub const COMPOSITE_TEXT = texts.embedded_array(Composite, .guides, "composite_");

pub fn composite_text(composite: Composite) []const u8 {
    return texts.get_tag(.guides, "composite_", Composite, composite);
}

/// The resume line of a kept run that a failed check stopped.
pub const RESUME_MARK = "resume: run r";

/// Consecutive read-only call milestones for edit-capable agents.
pub const READ_STREAK_MILESTONES = [_]u32{ 8, 15, 25 };

/// Returns true on progressive read-only streak thresholds (8, 15, 25, 35, 45, ...).
pub fn read_streak_milestone(streak: u32) bool {
    for (READ_STREAK_MILESTONES) |milestone| {
        if (streak == milestone) return true;
    }
    return streak > 25 and (streak - 25) % 10 == 0;
}
