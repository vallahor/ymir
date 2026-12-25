//! The grammar card through the ymui testing renderer: it shows when a grammar is missing. On the
//! first open it is a notice that leaves the keys to the prompt, and its buttons answer; the card
//! that the user asked for takes the keys. Its answers ask for the install (all or the chosen
//! ones), hide it (not now) or write `never` for the project; `never` keeps it hidden on open,
//! the `/grammars` command asks for it, and the install's events show each grammar's step and
//! its failure.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../../app.zig");
const link = @import("../../services/link.zig");
const grammar_card_file = @import("grammar_card.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const App = app_file.App;
const Intent = app_file.Intent;
const gpa = testing.allocator;

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .idle },
};

/// Zig and Lua are built in, json and python are missing, `.txt` has no grammar, and c has no
/// files (the card does not list it).
const CENSUS: wire.GrammarsStatusResult = .{
    .languages = &.{
        .{ .name = "zig", .status = .builtin, .files = 10 },
        .{ .name = "lua", .status = .builtin, .files = 3 },
        .{ .name = "json", .status = .missing, .files = 2, .version = "v1", .bytes = 47_396 },
        .{ .name = "python", .status = .missing, .files = 1, .version = "v2", .bytes = 3_477_543 },
        .{ .name = "txt", .status = .unknown, .files = 4 },
        .{ .name = "c", .status = .missing, .files = 0, .version = "v3", .bytes = 3_896_777 },
    },
    .files = 20,
};

const Screen = struct {
    app: App = undefined,
    ctx: *Context = undefined,
    t: Testing = undefined,
    arena: std.heap.ArenaAllocator = undefined,

    fn init(screen: *Screen) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        try screen.app.set_sessions(&sessions);
        try screen.app.set_current("s_alpha");
        screen.app.focus = .composer;
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, .cells(100, 24));
        screen.arena = .init(gpa);
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.arena.deinit();
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    /// The census of the first open, with the project's `grammar_offer`.
    fn offer(screen: *Screen, never: bool) !void {
        screen.app.grammars.fill(CENSUS, .open, never);
        try screen.settle();
    }

    /// The card that the `/grammars` command asked for: it takes the keys.
    fn ask(screen: *Screen) !void {
        screen.app.grammars.fill(CENSUS, .asked, false);
        try screen.settle();
    }

    /// An event line of the server through `link.apply`.
    fn apply(screen: *Screen, line: []const u8) !void {
        const arena = screen.arena.allocator();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const event = try std.json.parseFromSliceLeaky(wire.Event, arena, line, options);
        _ = try link.apply(&screen.app, arena, .{ .event = event });
    }

    fn install_ids(screen: *Screen) ![]const []const u8 {
        var buffer: [grammar_card_file.LANGUAGES_MAX][]const u8 = undefined;
        const params = link.install_params(&screen.app, "s_alpha", &buffer) orelse
            return error.TestUnexpectedResult;
        try testing.expectEqualStrings("s_alpha", params.session);
        return screen.arena.allocator().dupe([]const u8, params.ids);
    }
};

fn expect_ids(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

test "grammar card: the card asked for shows its languages, takes every key; a installs all" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.ask();
    const card = &screen.app.grammars;
    try testing.expect(card.visible());
    try testing.expect(screen.ctx.find_tag("grammar_card") != null);
    // The languages with files, in the census order: c has none.
    try testing.expectEqual(@as(usize, 5), card.listed().len);
    try testing.expectEqualStrings("txt", card.listed()[4].name());
    try testing.expectEqual(@as(u32, 2), card.installable_count());
    // The trap: a key the card does not know goes nowhere else.
    try screen.t.type_char('x');
    try screen.settle();
    try testing.expectEqualStrings("", screen.app.composer.text());
    try testing.expectEqual(Intent.none, screen.app.take_intent());

    try screen.t.type_char('a');
    try screen.settle();
    try testing.expectEqual(Intent.grammars_install, screen.app.take_intent());
    try expect_ids(&.{ "json", "python" }, try screen.install_ids());
    try testing.expectEqual(grammar_card_file.Mode.progress, card.mode);
}

test "grammar card: the install's events show each step and a failure in one line" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.ask();
    try screen.t.type_char('a');
    try screen.settle();
    _ = screen.app.take_intent();
    try screen.apply(
        \\{"session":"s_alpha","type":"x-ymir/grammar.progress","data":{"id":"json","state":"running"}}
    );
    const card = &screen.app.grammars;
    try testing.expectEqual(grammar_card_file.Step.running, card.listed()[2].step);
    try testing.expectEqual(grammar_card_file.Step.queued, card.listed()[3].step);
    try screen.apply(
        \\{"session":"s_alpha","type":"x-ymir/grammars.installed","data":{"installed":["json"],
        \\"failed":[{"id":"python","note":"grammar python: no C compiler found"}]}}
    );
    try testing.expectEqual(grammar_card_file.Step.installed, card.listed()[2].step);
    try testing.expectEqual(wire.GrammarStatus.installed, card.listed()[2].status);
    try testing.expectEqual(grammar_card_file.Step.failed, card.listed()[3].step);
    try testing.expectEqualStrings("grammar python: no C compiler found", card.listed()[3].note());
    try testing.expectEqualStrings("grammars: 1 installed, 1 failed", screen.app.composer.notice());
    try screen.settle();
    // Escape closes the card of the ended install.
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!card.visible());
}

test "grammar card: c chooses the grammars; Enter with none chosen starts nothing" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.ask();
    try screen.t.type_char('c');
    try screen.settle();
    try testing.expectEqual(grammar_card_file.Mode.choose, screen.app.grammars.mode);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try testing.expectEqual(grammar_card_file.Mode.choose, screen.app.grammars.mode);
    // Down to python, Space chooses it, Enter installs it alone.
    try screen.t.press_key(.down, .{});
    try screen.t.type_char(' ');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(Intent.grammars_install, screen.app.take_intent());
    try expect_ids(&.{"python"}, try screen.install_ids());
}

test "grammar card: n writes never at the project scope and hides the card" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.ask();
    try screen.t.type_char('n');
    try screen.settle();
    try testing.expectEqual(Intent.grammars_never, screen.app.take_intent());
    try testing.expect(!screen.app.grammars.visible());
    const params = link.never_params("s_alpha");
    try testing.expectEqual(wire.WriteScope.project, params.scope);
    try testing.expectEqualStrings("grammar_offer", params.key.?);
    try testing.expectEqualStrings("never", params.value.?.string);
}

test "grammar card: l and Escape hide it for now with no request" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.ask();
    try screen.t.type_char('l');
    try screen.settle();
    try testing.expect(!screen.app.grammars.visible());
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try screen.ask();
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expect(!screen.app.grammars.visible());
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

test "grammar card: never keeps it hidden on open; nothing missing shows nothing; asked, it shows" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const card = &screen.app.grammars;
    try testing.expect(link.offer_never(&.{
        .{ .key = "grammar_offer", .value = .{ .string = "never" } },
    }));
    try testing.expect(!link.offer_never(&.{
        .{ .key = "grammar_offer", .value = .{ .string = "ask" } },
    }));
    try testing.expect(!link.offer_never(&.{}));
    try screen.offer(true);
    try testing.expect(!card.visible());
    try testing.expect(screen.ctx.find_tag("grammar_card") == null);
    const installed: wire.GrammarsStatusResult = .{
        .languages = &.{.{ .name = "zig", .status = .builtin, .files = 3 }},
    };
    card.fill(installed, .open, false);
    try testing.expect(!card.visible());
    card.fill(CENSUS, .asked, true);
    try screen.settle();
    try testing.expect(card.visible());
    try testing.expect(screen.ctx.find_tag("grammar_card") != null);
}

test "grammar card: each project asks until it is settled; an unmatched slash prefix submits text" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    // The census of an open takes no intent: a key's intent of the same frame stays.
    const card = &app.grammars;
    app.offer_grammars();
    try testing.expectEqual(Intent.none, app.take_intent());
    try testing.expect(card.take_census_wanted("/a"));
    try testing.expect(!card.take_census_wanted("/a"));
    // No census came (a switch canceled it), or it failed: the next open asks again.
    app.offer_grammars();
    try testing.expect(card.take_census_wanted("/a"));
    card.fill(.{ .languages = &.{}, .files = 0, .truncated = true }, .open, false);
    app.offer_grammars();
    try testing.expect(card.take_census_wanted("/a"));
    // Nothing is missing: this project is settled, another one is not.
    card.fill(.{
        .languages = &.{.{ .name = "zig", .status = .builtin, .files = 3 }},
        .files = 3,
    }, .open, false);
    app.offer_grammars();
    try testing.expect(!card.take_census_wanted("/a"));
    app.offer_grammars();
    try testing.expect(card.take_census_wanted("/b"));
    // The offer of /b hides when the folder changes, with no answer: /b asks again.
    card.fill(CENSUS, .open, false);
    try testing.expect(card.visible());
    app.set_project_root("/a");
    try testing.expect(!card.visible());
    app.offer_grammars();
    try testing.expect(card.take_census_wanted("/b"));
    try screen.t.type_char('/');
    try screen.settle();
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    try screen.t.write_text("gramm");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    try testing.expectEqualStrings("/gramm", app.composer.text());
    try testing.expectEqual(Intent{ .submit = .queue }, app.take_intent());
    try testing.expect(!card.take_census_wanted("/b"));
}

test "grammar card: the first open's card is a notice: the prompt keeps the keys, buttons answer" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const card = &screen.app.grammars;
    screen.app.offer_grammars();
    try testing.expect(card.take_census_wanted(screen.app.project_root()));
    try screen.offer(false);
    try testing.expect(card.notice());
    try testing.expect(screen.ctx.find_tag("grammar_card") != null);
    // The keys go to the prompt, also the card's letters and Escape.
    try screen.t.write_text("an");
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqualStrings("an", screen.app.composer.text());
    try testing.expect(card.visible());
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    // Not now hides it with no request.
    try screen.t.click_tag(screen.ctx, "grammar_later");
    try screen.settle();
    try testing.expect(!card.visible());
    screen.app.offer_grammars();
    try testing.expect(!card.take_census_wanted(screen.app.project_root()));
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    // Never writes the project's never.
    try screen.offer(false);
    try screen.t.click_tag(screen.ctx, "grammar_never");
    try screen.settle();
    try testing.expect(!card.visible());
    try testing.expectEqual(Intent.grammars_never, screen.app.take_intent());
    // Choose takes the keys until Escape, which comes back to the notice.
    try screen.offer(false);
    try screen.t.click_tag(screen.ctx, "grammar_choose");
    try screen.settle();
    try testing.expectEqual(grammar_card_file.Mode.choose, card.mode);
    try testing.expect(!card.notice());
    try screen.t.type_char('x');
    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqualStrings("an", screen.app.composer.text());
    try testing.expect(card.notice());
    // Install all: the install's steps show in the notice; the prompt keeps the keys; Close
    // hides it.
    try screen.t.click_tag(screen.ctx, "grammar_install");
    try screen.settle();
    try testing.expectEqual(Intent.grammars_install, screen.app.take_intent());
    try expect_ids(&.{ "json", "python" }, try screen.install_ids());
    try testing.expectEqual(grammar_card_file.Mode.progress, card.mode);
    try screen.t.type_char('!');
    try screen.settle();
    try testing.expectEqualStrings("an!", screen.app.composer.text());
    try screen.t.click_tag(screen.ctx, "grammar_close");
    try screen.settle();
    try testing.expect(!card.visible());
}

test "grammar card: pixel mode renders structured header, missing badge, and bordered rows" {
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&sessions);
    try app.set_current("s_alpha");
    app.focus = .composer;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t_view = Testing.init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t_view.deinit();
    app.grammars.fill(CENSUS, .open, false);
    _ = try t_view.settle(ctx, &app);
    try testing.expect(ctx.find_tag("grammar_card") != null);
    try testing.expect(ctx.find_tag("grammar_header") != null);
    try testing.expect(ctx.find_tag("grammar_row") != null);
    try testing.expect(ctx.find_tag("grammar_buttons") != null);
    try testing.expect(std.mem.find(u8, t_view.recorded(), "2 missing") != null);
}
