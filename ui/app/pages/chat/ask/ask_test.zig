//! The rules of the ask_user card's drafts: picks, typed text, the rich kinds and the reply.

const std = @import("std");
const ask = @import("ask.zig");

const testing = std.testing;

/// Text typed into a draft's field.
fn type_into(draft: *ask.Draft, bytes: []const u8) void {
    @memcpy(draft.text_bytes[draft.text_len..][0..bytes.len], bytes);
    draft.text_len += @intCast(bytes.len);
}

fn drafts_of(arena: std.mem.Allocator, questions: []const ask.Question) ![]ask.Draft {
    const drafts = try arena.alloc(ask.Draft, questions.len);
    for (questions, drafts) |q, *draft| draft.* = try ask.draft_init(arena, q);
    return drafts;
}

// reference: src/agent/ask_test.odin:6 (test_ask_draft_rules). The reference makes empty
// drafts; draft_init gives the same state here (no option is recommended).
test "ask: a pick answers, typing replaces it, multi toggles, no options takes text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const qs = (try ask.parse(arena,
        \\ymir.ask_user {"questions":[{"question":"q","options":[{"label":"A"},{"label":"B"}],
        \\"allow_other":true},{"question":"m","options":[{"label":"X"},{"label":"Y"},
        \\{"label":"Z"}],"multi":true},{"question":"free","options":[]}]}
    )) orelse return error.NotAsk;
    const ds = try drafts_of(arena, qs);

    try testing.expect(!ask.answered(qs[0], &ds[0]));
    try testing.expect(ask.toggle(qs[0], &ds[0], 1));
    try testing.expect(ask.answered(qs[0], &ds[0]));
    try testing.expect(ask.toggle(qs[0], &ds[0], 0));
    try testing.expectEqualStrings("A", try ask.answer_text(arena, qs[0], &ds[0]));
    type_into(&ds[0], "   ");
    ask.typed(qs[0], &ds[0]);
    try testing.expect(ask.is_picked(&ds[0], 0));
    type_into(&ds[0], "own");
    ask.typed(qs[0], &ds[0]);
    try testing.expect(!ask.is_picked(&ds[0], 0) and ask.answered(qs[0], &ds[0]));
    try testing.expectEqualStrings("own", try ask.answer_text(arena, qs[0], &ds[0]));
    _ = ask.toggle(qs[0], &ds[0], 1);
    try testing.expectEqual(0, ds[0].text_len);

    try testing.expect(!ask.toggle(qs[1], &ds[1], 2));
    _ = ask.toggle(qs[1], &ds[1], 0);
    _ = ask.toggle(qs[1], &ds[1], 2);
    try testing.expectEqualStrings("X", try ask.answer_text(arena, qs[1], &ds[1]));
    _ = ask.toggle(qs[1], &ds[1], 2);
    type_into(&ds[1], "ignored");
    ask.typed(qs[1], &ds[1]);
    try testing.expect(ask.is_picked(&ds[1], 0) and ask.is_picked(&ds[1], 2));
    try testing.expect(!ask.toggle(qs[1], &ds[1], 7));
    try testing.expect(!ask.is_picked(&ds[1], 7));

    try testing.expect(qs[2].allow_other and !ask.answered(qs[2], &ds[2]));
    type_into(&ds[2], " free text\n");
    try testing.expect(ask.answered(qs[2], &ds[2]));

    const expected = "{\"answers\":[{\"picked\":[1],\"text\":\"\"}," ++
        "{\"picked\":[0,2],\"text\":\"\"},{\"picked\":[],\"text\":\"free text\"}]}";
    try testing.expectEqualStrings(expected, try ask.reply(arena, qs, ds));
}

// reference: src/agent/ask_test.odin:52 (test_ask_refs_and_quotes, the parse part; the
// session quote search is not in this file).
test "ask: context and refs; a ref with nothing to show is dropped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const qs = (try ask.parse(arena,
        \\ymir.ask_user {"questions":[{"question":"q","context":"  You said **SQLite**. ",
        \\"refs":[{"quote":"only sqlite, for now","note":"your request"},{"note":"empty"},
        \\{"file":"bench.txt:40"}],"options":[{"label":"A","refs":[{"image":"/tmp/a.png"}]},
        \\{"label":"B"}]}]}
    )) orelse return error.NotAsk;
    const q = qs[0];
    try testing.expectEqualStrings("You said **SQLite**.", q.why);
    try testing.expectEqual(2, q.refs.len);
    try testing.expectEqualStrings("your request", q.refs[0].note);
    try testing.expectEqualStrings("bench.txt:40", q.refs[1].file);
    try testing.expectEqualStrings("/tmp/a.png", q.options[0].refs[0].image);
    try testing.expectEqual(0, q.options[1].refs.len);
}

// reference: src/agent/ask_test.odin:117 (test_ask_rich): a recommended option is preselected;
// confirm gets Yes and No; a number steps in range; a rank reorders; a follow-up shows only for
// its answer; "You decide" and "remember" go in the reply; more than 64 options work.
test "ask: the rich kinds, a follow-up, You decide and remember in the reply" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head =
        \\ymir.ask_user {"questions":[
        \\    {"question":"db","key":"db","recommendation":"fits","options":[{"label":"SQLite",
        \\    "recommended":true,"section":"Local","preview":{"kind":"code","text":"open(x)",
        \\    "lang":"odin"}},{"label":"Postgres","section":"Server"}]},
        \\    {"question":"ok?","kind":"confirm"},
        \\    {"question":"port","kind":"number","min":1000,"max":2000,"step":10,"default":1500,
        \\    "unit":"ms"},
        \\    {"question":"order","kind":"rank","options":[{"label":"a"},{"label":"b"},
        \\    {"label":"c"}]},
        \\    {"question":"pg version","show_if":{"question":0,"answers":["Postgres"]},
        \\    "options":[{"label":"16"}]},
        \\    {"question":"many","options":[
    ;
    const many = comptime many: {
        var text: []const u8 = "";
        for (0..99) |_| text = text ++ "{\"label\":\"x\"},";
        break :many text;
    };
    const full = head ++ many ++ "{\"label\":\"last\"}]}]}";
    const qs = (try ask.parse(arena, full)) orelse return error.NotAsk;
    try testing.expectEqual(6, qs.len);
    const ds = try drafts_of(arena, qs);
    try testing.expect(ask.is_picked(&ds[0], 0) and ask.answered(qs[0], &ds[0]));
    try testing.expectEqual(ask.PreviewKind.code, qs[0].options[0].preview.kind);
    try testing.expectEqualStrings("Local", qs[0].options[0].section);
    try testing.expect(qs[1].kind == .confirm and qs[1].options.len == 2);
    try testing.expectEqualStrings("Yes", qs[1].options[0].label);
    try testing.expectEqual(1500, ds[2].number);
    ask.step(qs[2], &ds[2], 1);
    try testing.expectEqualStrings("1510 ms", try ask.answer_text(arena, qs[2], &ds[2]));
    ask.move(&ds[3], 2, 0);
    try testing.expectEqualStrings("c > a > b", try ask.answer_text(arena, qs[3], &ds[3]));
    try testing.expect(!ask.visible(qs, ds, 4));
    _ = ask.toggle(qs[0], &ds[0], 1);
    try testing.expect(ask.visible(qs, ds, 4));
    _ = ask.toggle(qs[0], &ds[0], 0);
    try testing.expectEqual(100, qs[5].options.len);
    try testing.expect(ask.toggle(qs[5], &ds[5], 99) and ask.is_picked(&ds[5], 99));
    _ = ask.toggle(qs[1], &ds[1], 0);
    ds[1].delegated = true;
    ds[0].remember = true;
    const value = try ask.reply(arena, qs, ds);
    const remembered = "{\"picked\":[0],\"text\":\"\",\"remember\":true}";
    try testing.expect(std.mem.find(u8, value, remembered) != null);
    try testing.expect(std.mem.find(u8, value, "\"delegated\":true") != null);
    try testing.expect(std.mem.find(u8, value, "\"skipped\":true") != null);
    try testing.expect(std.mem.find(u8, value, "\"order\":[2,0,1]") != null);
}

// reference: src/agent/ask.odin:138 (ask_parse): a plain select title and a title whose JSON
// does not parse are no questions.
test "ask: a plain select and broken JSON are no questions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try ask.parse(arena, "Pick a branch"));
    try testing.expectEqual(null, try ask.parse(arena, "ymir.ask_user {\"questions\":["));
    try testing.expectEqual(null, try ask.parse(arena, "ymir.ask_user {\"questions\":[]}"));
}

// no reference test: git grep -n -l 'ask_plain' a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:700 (ask_plain)
test "ask: plain strips bold, underline and inline code markers" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "Use SQLite in db.zig now",
        ask.plain_slice("Use **SQLite** in `db.zig` __now__", &buf),
    );
    try testing.expectEqualStrings(
        "keep *single* and _single_",
        ask.plain_slice("keep *single* and _single_", &buf),
    );
    var tiny: [4]u8 = undefined;
    try testing.expectEqualStrings("abcd", ask.plain_slice("**abcdef**", &tiny));
}

// no reference test: git grep -n -l 'ask_row_answer\|ask_pairs' a0301b53d -- 'src/gui/*test*'
// reference: src/agent/ask.odin:572 (ask_pairs), src/gui/app_ask.odin:707 (ask_row_answer)
test "ask: parse_pairs and row_answer handle Q/A, continuations, legacy and dismissal" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const multi =
        "The user answered:\n" ++
        "Q: Which **db**?\n" ++
        "A: SQLite\n" ++
        "  with WAL\n" ++
        "Q: Port?\n" ++
        "A: 5432\n";
    const pairs = try ask.parse_pairs(arena, multi);
    try testing.expectEqual(2, pairs.len);
    try testing.expectEqualStrings("Which **db**?", pairs[0].question);
    try testing.expectEqualStrings("SQLite\nwith WAL", pairs[0].answer);
    try testing.expectEqualStrings("Port?", pairs[1].question);
    try testing.expectEqualStrings("5432", pairs[1].answer);
    try testing.expect(ask.has_pairs(multi));

    var sum_buf: [128]u8 = undefined;
    var sw: std.Io.Writer = .fixed(&sum_buf);
    try ask.row_answer(&sw, multi);
    try testing.expectEqualStrings("SQLite with WAL · 5432", sw.buffered());

    const legacy = "User chose: Postgres";
    const legacy_pairs = try ask.parse_pairs(arena, legacy);
    try testing.expectEqual(1, legacy_pairs.len);
    try testing.expectEqualStrings("", legacy_pairs[0].question);
    try testing.expectEqualStrings("Postgres", legacy_pairs[0].answer);
    sw = .fixed(&sum_buf);
    try ask.row_answer(&sw, legacy);
    try testing.expectEqualStrings("Postgres", sw.buffered());

    const dismissed = "User dismissed the dialog";
    try testing.expect(!ask.has_pairs(dismissed));
    try testing.expectEqual(0, (try ask.parse_pairs(arena, dismissed)).len);
    sw = .fixed(&sum_buf);
    try ask.row_answer(&sw, dismissed);
    try testing.expectEqualStrings("", sw.buffered());
}

// no reference test: git grep -n -l 'ask_shown_opts' a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:743 (ask_shown_opts)
test "ask: shown_options filters label, description and section, and preserves rank order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const qs = (try ask.parse(arena,
        \\ymir.ask_user {"questions":[
        \\  {"question":"pick","options":[
        \\    {"label":"SQLite","description":"embedded file","section":"Local"},
        \\    {"label":"Postgres","description":"client server","section":"Remote"},
        \\    {"label":"DuckDB","description":"analytics","section":"Local"}
        \\  ]},
        \\  {"question":"rank","kind":"rank","options":[
        \\    {"label":"first"},{"label":"second"},{"label":"third"}
        \\  ]}
        \\]}
    )) orelse return error.NotAsk;
    const ds = try drafts_of(arena, qs);

    var out: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, ask.shown_options(qs[0], &ds[0], "", &out));
    try testing.expectEqualSlices(u32, &.{ 0, 2 }, ask.shown_options(qs[0], &ds[0], "LOCAL", &out));
    try testing.expectEqualSlices(u32, &.{1}, ask.shown_options(qs[0], &ds[0], "server", &out));
    try testing.expectEqualSlices(u32, &.{}, ask.shown_options(qs[0], &ds[0], "missing", &out));

    ask.move(&ds[1], 2, 0);
    try testing.expectEqualSlices(
        u32,
        &.{ 2, 0, 1 },
        ask.shown_options(qs[1], &ds[1], "ignored", &out),
    );
}

// no reference test: git grep -n -l 'ask_preview_opt\|ask_preview_md' a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:763 (ask_preview_opt), :773 (ask_preview_md)
test "ask: preview_opt priority and preview_markdown formats all preview kinds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const qs = (try ask.parse(arena,
        \\ymir.ask_user {"questions":[{"question":"how","options":[
        \\  {"label":"Code","recommended":true,
        \\   "preview":{"kind":"code","lang":"zig","text":"const x = 1;\n"}},
        \\  {"label":"Diff","preview":{"kind":"diff","text":"-a\n+b"}},
        \\  {"label":"Cmd","preview":{"kind":"command","text":"zig build"}},
        \\  {"label":"Img","preview":{"kind":"image","path":"shot.png"}},
        \\  {"label":"Note","preview":{"kind":"text","text":"Plain note"}},
        \\  {"label":"Bare"}
        \\]}]}
    )) orelse return error.NotAsk;
    const q = qs[0];
    var d = try ask.draft_init(arena, q);

    // Recommended option is preselected and chosen when hi is null.
    try testing.expectEqual(@as(?u32, 0), ask.preview_opt(q, &d, null));
    // Highlighted option wins over picked/recommended.
    try testing.expectEqual(@as(?u32, 1), ask.preview_opt(q, &d, 1));
    // Highlighted option without preview yields null (no stale preview).
    try testing.expectEqual(@as(?u32, null), ask.preview_opt(q, &d, 5));
    // Picking an option with a preview shows it when hi is null.
    _ = ask.toggle(q, &d, 2);
    try testing.expectEqual(@as(?u32, 2), ask.preview_opt(q, &d, null));
    try testing.expect(ask.has_preview(q, 0) and !ask.has_preview(q, 5));

    try testing.expectEqualStrings(
        "**Code**\n```zig\nconst x = 1;\n```",
        try ask.preview_markdown(arena, q, 0),
    );
    try testing.expectEqualStrings(
        "**Diff**\n```diff\n-a\n+b\n```",
        try ask.preview_markdown(arena, q, 1),
    );
    try testing.expectEqualStrings(
        "**Cmd**\n```sh\nzig build\n```",
        try ask.preview_markdown(arena, q, 2),
    );
    try testing.expectEqualStrings(
        "![Img](shot.png)",
        try ask.preview_markdown(arena, q, 3),
    );
    try testing.expectEqualStrings(
        "Plain note",
        try ask.preview_markdown(arena, q, 4),
    );
    try testing.expectEqualStrings("", try ask.preview_markdown(arena, q, 5));
    try testing.expectEqualStrings("", try ask.preview_markdown(arena, q, null));
}
test "ask: plain string options and blank option labels stay non-empty" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const qs = (try ask.parse(
        arena,
        "ymir.ask_user " ++
            \\{"questions":[
            \\  {"question":"Pick one?","options":["A","B"]},
            \\  {"question":"Fallback?","options":[
            \\    {"label":"","description":"Only desc"},
            \\    {"label":"   "}
            \\  ]}
            \\]}
        ,
    )) orelse return error.NotAsk;
    try testing.expectEqual(@as(usize, 2), qs.len);
    try testing.expectEqual(@as(usize, 2), qs[0].options.len);
    try testing.expectEqualStrings("A", qs[0].options[0].label);
    try testing.expectEqualStrings("B", qs[0].options[1].label);
    try testing.expectEqualStrings("Only desc", qs[1].options[0].label);
    try testing.expectEqualStrings("", qs[1].options[0].description);
    try testing.expectEqualStrings("—", qs[1].options[1].label);
}
