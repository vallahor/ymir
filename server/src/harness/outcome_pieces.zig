//! The outcome pieces: the parts of the codemode and agent output that teach and report call
//! outcomes. Each piece can be turned off for a bench control arm (`YMIR_OUTCOME`); a session
//! without the variable runs with the default pieces.
//!   expect:    the expect= and always= fields of codemode calls: a failure the script does not
//!              read stops the run; the description's Outcomes line; the guide's why clause
//!   ctx:       source lines around the failures of a verification (no producer in this server)
//!   pass:      a tests{} or headless{} run that passed after a change says so
//!   tpl:       the verify-and-read template line without the guide (no producer here)
//!   dedupe:    a range already shown is named, not sent again (no producer here)
//!   revert:    mark{}, revert(m) and e:revert() in codemode; on with composite too
//!   trace:     a codemode run with effects ends with its execution trace
//!   near:      edit's near=LINE picks the match of a repeated oldText closest to that line
//!   guide:     the phase guide's text after each tool batch
//!   staged:    an edits item that matches only the original file applies there
//!   order:     the description's call-order clause names the script order and the early reads
//!   resume:    a stopped codemode run is kept for a resume{} call
//!   composite: with guide, the filled snippets in place of the line's "Next ..." part
const std = @import("std");

pub const Piece = enum {
    expect,
    ctx,
    pass,
    tpl,
    dedupe,
    revert,
    trace,
    near,
    guide,
    staged,
    order,
    @"resume",
    composite,
};
pub const Pieces = std.EnumSet(Piece);

/// The pass piece's line: a tests{} or headless{} run passed after an edit or write of the
/// session.
pub const PASS_LINE = "Passed after the last change: no further verification of these files " ++
    "is needed here.";
/// The pass piece's line after a clean check{}: a compile check is not the tests, so it names no
/// next step.
pub const CHECK_PASS_LINE = "Passed after the last change: this check does not need to run " ++
    "again. A compile check is not the tests.";

/// The bench's switch of the pieces: a comma list of words in order. A piece name turns it on,
/// "-piece" turns it off (the set starts empty, also for a list that starts with "-piece"),
/// "default" adds the default pieces, "all" every piece, "none" clears the set. Unset or empty:
/// the default pieces. An unknown word is ignored.
pub const ENV = "YMIR_OUTCOME";
/// Words of one value at most.
pub const WORDS_MAX: u32 = 32;

/// The pieces a session runs with when `YMIR_OUTCOME` is unset; dedupe and revert are opt-in.
pub const DEFAULT: Pieces = .initMany(&.{
    .expect,    .ctx,   .pass,   .tpl,   .trace,
    .near,      .guide, .staged, .order, .@"resume",
    .composite,
});

/// The words of a `YMIR_OUTCOME` value besides the piece names.
const Word = enum { none, default, all };

/// The pieces of a `YMIR_OUTCOME` value; null: unset.
pub fn pieces_of(value: ?[]const u8) Pieces {
    const text = std.mem.trim(u8, value orelse "", &std.ascii.whitespace);
    if (text.len == 0) return DEFAULT;
    var on: Pieces = .empty;
    var words = std.mem.splitScalar(u8, text, ',');
    var count: u32 = 0;
    while (words.next()) |raw| : (count += 1) {
        if (count == WORDS_MAX) break;
        var word = std.mem.trim(u8, raw, &std.ascii.whitespace);
        const off = std.mem.startsWith(u8, word, "-");
        if (off) word = word[1..];
        const piece = std.meta.stringToEnum(Piece, word);
        const kind = std.meta.stringToEnum(Word, word);
        if (piece == null and kind == null) continue;
        const set: Pieces = if (piece) |one| .initOne(one) else switch (kind.?) {
            .none => {
                on = .empty;
                continue;
            },
            .default => DEFAULT,
            .all => .full,
        };
        if (off) on = on.differenceWith(set) else on.setUnion(set);
    }
    return on;
}

/// codemode's mark{} and revert(m): their own piece, or the composites that use them.
pub fn revert_on(pieces: Pieces) bool {
    return pieces.contains(.revert) or pieces.contains(.composite);
}

const testing = std.testing;

// reference: src/agent_core/payload_size_test.odin:166
test "reference: outcome pieces apply words in order" {
    const no_resume = DEFAULT.differenceWith(.initOne(.@"resume"));
    const no_composite = no_resume.differenceWith(.initOne(.composite));
    const cases = [_]struct { text: []const u8, expected: Pieces }{
        .{ .text = "", .expected = DEFAULT },
        .{ .text = " ", .expected = DEFAULT },
        .{ .text = "none", .expected = .empty },
        .{ .text = "guide,ctx", .expected = .initMany(&.{ .guide, .ctx }) },
        .{ .text = "default,-guide", .expected = DEFAULT.differenceWith(.initOne(.guide)) },
        .{ .text = "all,-dedupe,-revert", .expected = DEFAULT },
        .{ .text = "default,-resume", .expected = no_resume },
        .{ .text = "-composite", .expected = .empty },
        .{ .text = "default,-resume,-composite", .expected = no_composite },
        .{ .text = "none,resume", .expected = .initOne(.@"resume") },
        .{ .text = "all,none,dedupe", .expected = .initOne(.dedupe) },
        .{ .text = "bogus", .expected = .empty },
    };
    for (cases, 0..) |case, index| {
        if (index == 6) {
            try testing.expect(DEFAULT.contains(.@"resume"));
            try testing.expect(DEFAULT.contains(.composite));
        }
        errdefer std.debug.print("YMIR_OUTCOME={s}\n", .{case.text});
        try testing.expectEqual(case.expected, pieces_of(case.text));
    }
    try testing.expect(!DEFAULT.contains(.dedupe));
    try testing.expect(!DEFAULT.contains(.revert));
}

test "outcome pieces: the words of YMIR_OUTCOME in order" {
    try testing.expect(pieces_of(null).eql(DEFAULT));
    try testing.expect(pieces_of(" ").eql(DEFAULT));
    try testing.expect(!DEFAULT.contains(.dedupe));
    try testing.expect(!DEFAULT.contains(.revert));
    try testing.expect(pieces_of("none").eql(.empty));
    try testing.expect(pieces_of("all").eql(.full));
    try testing.expect(pieces_of("default,resume").eql(DEFAULT));
    const no_resume = DEFAULT.differenceWith(.initMany(&.{ .@"resume", .composite }));
    try testing.expect(pieces_of("default,-resume,-composite").eql(no_resume));
    try testing.expect(pieces_of("expect, order").eql(.initMany(&.{ .expect, .order })));
    try testing.expect(pieces_of("all,none,trace").eql(.initOne(.trace)));
    try testing.expect(pieces_of("nope").eql(.empty));
    try testing.expect(!revert_on(.empty));
    try testing.expect(revert_on(DEFAULT));
    try testing.expect(revert_on(.initOne(.revert)));
}

test "outcome pieces: a leading -piece starts from the empty set" {
    const no_guide = DEFAULT.differenceWith(.initOne(.guide));
    const cases = [_]struct { value: []const u8, want: Pieces }{
        .{ .value = "-guide", .want = .empty },
        .{ .value = "-guide,-trace", .want = .empty },
        .{ .value = "default,-guide", .want = no_guide },
        .{ .value = "guide", .want = .initOne(.guide) },
        .{ .value = "-guide,trace", .want = .initOne(.trace) },
        .{ .value = "", .want = DEFAULT },
        .{ .value = "nosuch", .want = .empty },
        .{ .value = "dedupe", .want = .initOne(.dedupe) },
        .{ .value = "-composite", .want = .empty },
        .{ .value = "all,-dedupe,-revert", .want = DEFAULT },
        .{ .value = "none,resume", .want = .initOne(.@"resume") },
        .{ .value = "-none,expect", .want = .initOne(.expect) },
    };
    for (cases) |case| {
        errdefer std.debug.print("YMIR_OUTCOME={s}\n", .{case.value});
        try testing.expect(pieces_of(case.value).eql(case.want));
    }
}
