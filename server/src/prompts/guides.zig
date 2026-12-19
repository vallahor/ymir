//! Static guide note prose and enum-indexed lookup tables for guide, phase, composite, and
//! route hints. Pure data with zero runtime dependencies.

const std = @import("std");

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
    /// A second sliced read (offset/limit or lines=) on the same <= 800-line file in one session.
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

pub const TEXT = std.enums.EnumArray(Kind, []const u8).init(.{
    .body = "If the next step reads these definitions: one call reads them by name. A grep with " ++
        "body=true returns the definitions with its matches, in the same call; reads change " ++
        "nothing.",
    .wait = "If this command waits for a job or a file: wait_for returns as soon as the line " ++
        "appears and stops at its timeout; a fixed sleep always waits the whole time.",
    .subagents = "If you check several subagents: subagent.status{activity=true} gives one line " ++
        "per running subagent of yours, in one call. It only reads.",
    .root = "If the shell command failed or you look into this library folder again: this call " ++
        "does the same by its root path NAME:REL and needs no shell or absolute path. It only " ++
        "reads.",
    .search = "If you will read the code around them: one call returns each hit with the whole " ++
        "definition it is in, so there are no offsets to work out. It only reads. Limit: the " ++
        "result has a size budget; a long body is cut at a line, later bodies are left out, " ++
        "and the result says so.",
    .single_read = "The last 2 scripts only read files. Put every read you can name in one " ++
        "script; read{paths={...}} returns each file whole up to 400 lines:",
    .sliced_read = "These reads cut one file into parts. read{path} returns it whole up to " ++
        "800 lines in one call; a re-read of an unchanged file returns only the new lines.",
    .old_text_edit = "read{} already showed these lines: edit{path, lines={a,b}, " ++
        "replace=...} names them by number, so no old text is typed or matched.",
    .clone = "This start passes no code evidence, so the subagent begins from the brief " ++
        "only. %s (%s) is already in this session: a clone hands it to the next subagent " ++
        "without a " ++
        "rerun. Limit: a clone is the stored result; the subagent sees which files changed " ++
        "since.",
    .tests = "If you will change %s: its tests are in %s. One call reads them with your next " ++
        "reads; read alone later, they cost a round. Reads change nothing.",
    .edits = "If these edits are one change repeated in several files (a call replaced, plus " ++
        "the line it needs, such as an import): one edit{} call reads each file once, " ++
        "applies the steps in order and writes it once. Nothing is written when expect " ++
        "differs from the total. Limit: an insert is a whole line next to the statement of " ++
        "the first match of its regex (last=true: the last); a file without a match is not " ++
        "changed and is listed in missing.",
    .repeat_tests = "tests{} ran twice in a row with no edit in between. All tests in those " ++
        "packages already ran and passed (or see the prior failure output); do not re-run tests{} " ++
        "without an edit.",
    .route_loose = "These lanes belong together: use workflow.start{name=\"lane\", args={...}} " ++
        "or workflow.start{code=[=[local a=subagent.%s{task=args.a, accept=args.accept_a}; " ++
        "local r=subagent.review{of=a.run}]=], args={...}} " ++
        "(or agent.orchestrator{goal=...} for an open-ended goal).",
    .route_inline = "You are doing a %s stage by hand: subagent.%s{inline=true, task=...} " ++
        "returns its checklist and the fields deliver{} needs; then deliver{verb=\"%s\", ...}.",
    .route_result = "The %s result needs: %s. Form: %s{status=\"pass\", summary=..., " ++
        "checks={{cmd=..., exit=0}}, result={%s}}.",
    .route_children = "Your subagents %s still run; their ends come as mail. Next: " ++
        "subagent.wait{ids={%s}}; or subagent.cancel{id=...} for one you no longer need.",
    .route_refused = "Refused (%s). The allowed call: %s",
    .route_status = "Each end arrives as mail with its typed result; a status call before that " ++
        "returns nothing new. subagent.list{} gives one row per subagent in one call; " ++
        "wait{mail=true} waits for the next end.",
    .route_clone = "This start passes no code evidence, so the subagent begins from the brief " ++
        "only. %s (%s) is already in this session: a clone hands it to the next subagent " ++
        "without a rerun. Limit: a clone is the stored result; the subagent sees which files " ++
        "changed since.",
    .route_review = "%s (%s) passed its checks. A merge needs a review: " ++
        "subagent.review{of=\"%s\"}; or put both in one workflow next time.",
    .route_cleanup = "%s holds commits that are not in main. Save first: " ++
        "subagent.handoff{id=\"%s\"} (writes a bundle), then " ++
        "subagent.cleanup{ids={\"%s\"}}.",
});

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
pub const PHASE_TEXT = std.enums.EnumArray(Phase, []const u8).init(.{
    .none = "",
    .explore = "No change yet. Next: the remaining reads in one call. Edit when you can name " ++
        "the place, the existing code it reuses and the done check. For a question, answer " ++
        "once each figure is confirmed by a read; a figure that a result of this turn gives " ++
        "needs no second count.",
    .changed = "Changed since the last verification: ",
    .failed = "The verification failed",
    .hard = "Hard step: state the cause you now believe and the observation that would refute " ++
        "it, before the next edit.",
    .checked = "A verification passed after the last edit",
    .done = "Done: ",
});

pub const WHY = "Why one call: each extra round trip re-reads the whole context. Safe: the " ++
    "edits are already applied; reads run first; effects run in script order and do not run " ++
    "after a failure";
/// The why line's clause of the `expect` outcome piece.
pub const WHY_EXPECT = "; a failure the script does not read stops what comes after it";
pub const DONE_MARK = "Done when:";
/// The start of the source block a failed verification may carry: its paths are no failures.
pub const CONTEXT_HEAD = "Source at the failures:";
/// The changed line when every changed file is a doc: no tests cover a doc.
pub const DOCS_ONLY = "Every changed file is a doc: no tests to run. If the request names a " ++
    "check for them, run it once; else answer.";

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
pub const COMPOSITE_TEXT = std.enums.EnumArray(Composite, []const u8).init(.{
    .c1 = "If the fix is clear from the check output: one call with the fix, the same check, " ++
        "then the tests. On a failed check the script prints the report, reads the failing " ++
        "lines, then revert(m) undoes the fix, so the next call starts from the file as it is " ++
        "now.",
    .c2 = "If this output does not show the cause: one call reads the failing assertion, the " ++
        "code under test (the first frame outside the test file) and the places that set the " ++
        "asserted value. Reads change nothing; the fix comes in the next call.",
    .c4 = "If you have candidate fixes for the same lines: one call tries each with the test " ++
        "that failed and keeps the first that passes; revert(m) puts the file back after a " ++
        "failed try, so if none passes, the file is as it is now.",
    .c7 = "The check passed after the last edit, so it does not run again. One call: the tests " ++
        "the request names, then the packages of the changed files only after those pass. " ++
        "After the last pass, answer.",
    .c9 = "If the new test reproduces a bug that is not fixed yet: one call sees it fail, " ++
        "applies the fix and sees it pass. With expect=\"fail\", a pass before the fix stops " ++
        "the script before the edit.",
});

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

pub const READ_STREAK_FMT =
    "{d} consecutive read-only calls with no edit, delegation, or answer yet. " ++
    "If you already located the cause or target, act now (edit, start a workflow, or answer); " ++
    "if user scope is ambiguous, call ask_user{{}} now instead of reading more files.";
