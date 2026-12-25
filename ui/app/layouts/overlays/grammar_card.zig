//! The card of the project's tree-sitter grammars (`x-ymir/grammars/status`): its languages with
//! their file counts, the grammars to install with their sizes, and why they help. On the first
//! open of a session it shows only when a language with files has a missing grammar and the
//! project's `grammar_offer` is not `never`; the `/grammars` command shows it always.
//!
//! The card of the first open is a notice: it floats above the composer and takes no key, so
//! the prompt keeps the keys; its buttons install all, choose, hide it (not now) or hide it for
//! this project (`never`). The card that the user asked for takes every key while it shows:
//! `a` installs all the missing grammars, `c` chooses them (Up, Down, Space, Enter), `l` or
//! Escape hides it, `n` hides it for this project. The choose mode takes the keys in both
//! cases. An install shows each grammar's step (`x-ymir/grammar.progress`) and a failure in one
//! line each.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");

const wire = ymir_client.wire;
const Context = titan.Context;
const elements = titan.elements;
const Error = titan.context.Error;
const assert = std.debug.assert;

/// The languages one card keeps; more do not show.
pub const LANGUAGES_MAX = 32;
/// A longer grammar id or extension shows its start.
pub const NAME_BYTES_MAX = 32;
/// A longer failure line shows its start.
pub const NOTE_BYTES_MAX = 160;
/// The width of the card in characters, at most; a narrow frame gives less.
const WIDTH_CHARS = 88;
/// The bytes of one row's text.
const ROW_BYTES_MAX = 256;
/// The projects the card remembers as settled in one run.
const PROJECTS_MAX = 32;

pub const ABOUT = "Grammars help the harness (outline, symbols, references) and the " ++
    "syntax highlight.";

/// Why the census was asked for: the session's first open, or the user's `grammars` row.
pub const Reason = enum(u8) { open, asked };

pub const Mode = enum(u8) { hidden, offer, choose, progress };

/// A missing grammar's install: `none` before it is asked for.
pub const Step = enum(u8) { none, queued, running, installed, failed };

/// What a key of the card asks of the server.
pub const Answer = enum(u8) {
    /// `x-ymir/grammars/install` of the queued grammars.
    install,
    /// The card hides for this run.
    later,
    /// `grammar_offer` `never` at the project scope.
    never,
};

pub const Language = struct {
    name_bytes: [NAME_BYTES_MAX]u8 = undefined,
    name_len: u8 = 0,
    status: wire.GrammarStatus = .unknown,
    files: u32 = 0,
    /// The download size of a pinned grammar; 0: not known.
    bytes: u32 = 0,
    /// Chosen in the `choose` mode.
    chosen: bool = false,
    step: Step = .none,
    note_bytes: [NOTE_BYTES_MAX]u8 = undefined,
    note_len: u8 = 0,

    pub fn name(language: *const Language) []const u8 {
        return language.name_bytes[0..language.name_len];
    }

    pub fn note(language: *const Language) []const u8 {
        return language.note_bytes[0..language.note_len];
    }

    /// A missing grammar that an install may take.
    fn installable(language: *const Language) bool {
        if (language.status != .missing) return false;
        return language.step == .none or language.step == .failed;
    }
};

pub const GrammarCard = struct {
    mode: Mode = .hidden,
    /// The census of an open waits for `link.perform`, after the frame's intent.
    census_wanted: bool = false,
    /// The project of the last open (`project_key`).
    project: u64 = 0,
    /// The projects that need no offer in this run: the user answered, or nothing is missing.
    /// At the limit the oldest one goes, so that project can get the offer again.
    settled: [PROJECTS_MAX]u64 = @splat(0),
    settled_count: u8 = 0,
    languages: [LANGUAGES_MAX]Language = undefined,
    count: u8 = 0,
    /// The census stopped at a limit, or the card kept LANGUAGES_MAX languages.
    truncated: bool = false,
    /// The cursor of the `choose` mode: an index among the installable languages.
    cursor: u8 = 0,
    /// Why the card shows: the first open makes it a notice that takes no key.
    reason: Reason = .asked,

    /// An open waits for the census of `root`, the project folder. False when the card shows or
    /// the project is settled. A census that does not end settles nothing: the next open asks.
    pub fn take_census_wanted(card: *GrammarCard, root: []const u8) bool {
        const wanted = card.census_wanted;
        card.census_wanted = false;
        if (!wanted) return false;
        card.project = project_key(root);
        return !card.visible() and !card.is_settled();
    }

    /// The project folder `root` gets no offer in this run.
    pub fn settle_project(card: *GrammarCard, root: []const u8) void {
        card.project = project_key(root);
        card.settle();
    }

    /// The card's project gets no more offers in this run.
    pub fn settle(card: *GrammarCard) void {
        if (card.is_settled()) return;
        if (card.settled_count == PROJECTS_MAX) {
            @memmove(card.settled[0 .. PROJECTS_MAX - 1], card.settled[1..]);
            card.settled_count -= 1;
        }
        card.settled[card.settled_count] = card.project;
        card.settled_count += 1;
        assert(card.settled_count <= PROJECTS_MAX);
    }

    fn is_settled(card: *const GrammarCard) bool {
        const kept = card.settled[0..card.settled_count];
        return std.mem.findScalar(u64, kept, card.project) != null;
    }

    fn project_key(root: []const u8) u64 {
        return std.hash.Wyhash.hash(0, root);
    }

    pub fn visible(card: *const GrammarCard) bool {
        return card.mode != .hidden;
    }

    /// The card of the first open, in its offer or its install: it floats above the composer,
    /// takes no key and answers by its buttons.
    pub fn notice(card: *const GrammarCard) bool {
        if (card.reason != .open) return false;
        return card.mode == .offer or card.mode == .progress;
    }

    pub fn listed(card: *const GrammarCard) []const Language {
        return card.languages[0..card.count];
    }

    /// Keeps the languages with files of `census`. The card shows when the user asked, or when
    /// a grammar is missing and the project did not say `never`.
    pub fn fill(
        card: *GrammarCard,
        census: wire.GrammarsStatusResult,
        reason: Reason,
        never: bool,
    ) void {
        card.count = 0;
        card.cursor = 0;
        card.reason = reason;
        card.truncated = census.truncated;
        for (census.languages) |language| {
            if (language.files <= 0) continue;
            if (card.count == LANGUAGES_MAX) {
                card.truncated = true;
                break;
            }
            const slot = &card.languages[card.count];
            slot.* = .{
                .status = language.status,
                .files = clamp(language.files),
                .bytes = clamp(language.bytes orelse 0),
            };
            const kept = language.name[0..@min(language.name.len, NAME_BYTES_MAX)];
            @memcpy(slot.name_bytes[0..kept.len], kept);
            slot.name_len = @intCast(kept.len);
            card.count += 1;
        }
        assert(card.count <= LANGUAGES_MAX);
        card.mode = switch (reason) {
            .asked => .offer,
            .open => if (!never and card.installable_count() > 0) .offer else .hidden,
        };
        // A census that failed has no language and says that it stopped: the next open asks again.
        const failed = card.count == 0 and card.truncated;
        if (reason == .open and card.mode == .hidden and !failed) card.settle();
    }

    pub fn installable_count(card: *const GrammarCard) u32 {
        var count: u32 = 0;
        for (card.listed()) |*language| {
            if (language.installable()) count += 1;
        }
        return count;
    }

    /// The ids of the grammars the install takes (step `queued`), names in the card's storage.
    pub fn queued_ids(
        card: *const GrammarCard,
        buffer: *[LANGUAGES_MAX][]const u8,
    ) []const []const u8 {
        var count: usize = 0;
        for (card.listed()) |*language| {
            if (language.step != .queued) continue;
            buffer[count] = language.name();
            count += 1;
        }
        return buffer[0..count];
    }

    /// The install was refused: the queued grammars wait for another choice.
    pub fn refused(card: *GrammarCard) void {
        for (card.languages[0..card.count]) |*language| {
            if (language.step == .queued) language.step = .none;
        }
        card.mode = .offer;
    }

    /// One grammar's step of a running install.
    pub fn progress(card: *GrammarCard, data: wire.GrammarProgressData) void {
        const language = card.find(data.id) orelse return;
        language.step = switch (data.state) {
            .running => .running,
            .installed => .installed,
            .failed => .failed,
        };
        if (data.state == .installed) language.status = .installed;
        set_note(language, data.note orelse "");
    }

    /// The end of an install: each grammar's last step.
    pub fn ended(card: *GrammarCard, data: wire.GrammarsInstalledData) void {
        for (data.installed) |id| {
            const language = card.find(id) orelse continue;
            language.step = .installed;
            language.status = .installed;
            set_note(language, "");
        }
        for (data.failed) |failure| {
            const language = card.find(failure.id) orelse continue;
            language.step = .failed;
            set_note(language, failure.note);
        }
    }

    fn find(card: *GrammarCard, id: []const u8) ?*Language {
        for (card.languages[0..card.count]) |*language| {
            if (std.mem.eql(u8, language.name(), id)) return language;
        }
        return null;
    }

    /// The keys of the card, before the frame's elements see them: it takes them all.
    pub fn take_keys(card: *GrammarCard, ctx: *Context) ?Answer {
        var answer: ?Answer = null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| {
                    ctx.handle(event, @src());
                    if (answer != null or !card.visible()) continue;
                    if (!key.mods.is_none() and !key.mods.shift) continue;
                    answer = card.press(key);
                },
                .paste => ctx.handle(event, @src()),
                else => {},
            }
        }
        return answer;
    }

    fn press(card: *GrammarCard, key: titan.event.Key) ?Answer {
        const letter: u21 = if (key.code == .codepoint) key.codepoint else 0;
        switch (card.mode) {
            .hidden => return null,
            .offer => {
                if (key.code == .escape or letter == 'l') return card.choose_offer(.later);
                if (letter == 'n') return card.choose_offer(.never);
                if (letter == 'a') return card.choose_offer(.all);
                if (letter == 'c') return card.choose_offer(.choose);
                return null;
            },
            .choose => {
                const count = card.installable_count();
                assert(count > 0);
                switch (key.code) {
                    .escape => card.mode = .offer,
                    .up => card.cursor -|= 1,
                    .down => card.cursor = @intCast(@min(card.cursor + 1, count - 1)),
                    .enter => return card.start(),
                    .codepoint => if (letter == ' ') {
                        const language = card.installable_at(card.cursor);
                        language.chosen = !language.chosen;
                    },
                    else => {},
                }
                return null;
            },
            .progress => {
                if (key.code == .escape or key.code == .enter) card.mode = .hidden;
                return null;
            },
        }
    }

    /// A choice of the offer, by a key or by a button.
    fn choose_offer(card: *GrammarCard, choice: OfferChoice) ?Answer {
        assert(card.mode == .offer);
        if (choice == .later or choice == .never) card.settle();
        switch (choice) {
            .later => {
                card.mode = .hidden;
                return .later;
            },
            .never => {
                card.mode = .hidden;
                return .never;
            },
            .all => {
                for (card.languages[0..card.count]) |*language| {
                    language.chosen = language.installable();
                }
                return card.start();
            },
            .choose => {
                if (card.installable_count() == 0) return null;
                for (card.languages[0..card.count]) |*language| language.chosen = false;
                card.cursor = 0;
                card.mode = .choose;
                return null;
            },
        }
    }

    /// The chosen grammars wait for the install; none chosen: nothing starts.
    fn start(card: *GrammarCard) ?Answer {
        var queued: u32 = 0;
        for (card.languages[0..card.count]) |*language| {
            if (!language.chosen or !language.installable()) continue;
            language.step = .queued;
            set_note(language, "");
            queued += 1;
        }
        if (queued == 0) return null;
        card.settle();
        card.mode = .progress;
        return .install;
    }

    fn installable_at(card: *GrammarCard, position: u32) *Language {
        var seen: u32 = 0;
        for (card.languages[0..card.count]) |*language| {
            if (!language.installable()) continue;
            if (seen == position) return language;
            seen += 1;
        }
        unreachable;
    }

    /// The card's elements: the heading, why grammars help, a row per language, the failures,
    /// and a line of the keys; a notice has its buttons in place of the keys. Returns the
    /// answer of a button.
    pub fn draw(card: *GrammarCard, ctx: *Context) Error!?Answer {
        const pixels = ctx.metrics.unit == .pixel;
        const char_width = ctx.text_size(.ui, "x").width;
        const width = @min(char_width * WIDTH_CHARS, ctx.metrics.size.width - 2 * char_width);
        const sem = titan.themes.tokens_of(&ctx.options.theme);
        const column = try elements.open(ctx).begin_and_close(ctx, elements.div().at(@src())
            .flex_col().tag("grammar_card").gap(.menu_row_gap).w(.{ .fixed = width })
            .overflow_x_hidden());
        defer column.end(ctx);
        if (pixels) {
            var hdr_tree = elements.open(ctx);
            const hdr = try hdr_tree.begin_free(ctx, elements.div().at(@src()).tag("grammar_header")
                .w(.grow).pb(.xs).gap(.sm).items_center()
                .border(.thin).border_color(.border_variant).overlay_border()
                .border_sides(.{ .left = false, .right = false, .top = false }));
            defer hdr.end(ctx);
            _ = try titan.label(ctx, @src(), titan.command.Icon.package.glyph(), .{
                .icon = .package,
                .color = .accent_text,
                .wrap = .none,
            });
            _ = try titan.label(ctx, @src(), card.heading(), .{
                .role = .bold,
                .color = .strong,
                .wrap = .none,
            });
            var chip_buf: [24]u8 = undefined;
            const miss = card.installable_count();
            const status_pill = if (card.mode == .progress)
                (if (miss == 0) "installed" else "installing…")
            else
                std.mem.print(&chip_buf, "{d} missing", .{miss}) catch "missing";
            var badge_tree = elements.open(ctx);
            const badge_bg = if (miss == 0) sem.badge_success_bg else sem.badge_neutral_bg;
            const badge_bd = if (miss == 0) sem.badge_success_border else sem.badge_neutral_border;
            try badge_tree.lower(ctx, elements.div().at(@src()).px(.xs).rounded(.group)
                .bg(.surface).fill_override(badge_bg)
                .border(.thin).border_color(if (miss == 0) .success else .border)
                .border_override(badge_bd).overlay_border()
                .child(elements.text(status_pill).text_role(.small)
                .text_color(if (miss == 0) .success else .muted).whitespace_nowrap()));
            badge_tree.close();
        } else {
            _ = try titan.label(ctx, @src(), card.heading(), .{
                .role = .bold,
                .color = .warning,
                .wrap = .none,
            });
        }
        _ = try titan.label(ctx, @src(), ABOUT, .{ .color = .muted, .wrap = .words });
        var position: u32 = 0;
        for (card.listed(), 0..) |*language, index| {
            var buffer: [ROW_BYTES_MAX]u8 = undefined;
            const text = row_text(&buffer, language, card.mode == .choose);
            if (card.mode == .choose and language.installable()) {
                _ = try titan.list_item(ctx, @src(), text, .{
                    .key = .{ .number = @intCast(index) },
                    .selected = position == card.cursor,
                });
                position += 1;
            } else if (pixels) {
                var row_tree = elements.open(ctx);
                const row_box = try row_tree.begin_free(ctx, elements.div().at(@src())
                    .key(index).tag("grammar_row").w(.grow).px(.sm).py(.xs).gap(.sm)
                    .items_center().bg(.input).border(.thin).border_color(.border_variant)
                    .overlay_border().rounded(.group));
                defer row_box.end(ctx);
                const icon: titan.command.Icon = switch (language.status) {
                    .builtin, .installed => .circle_check,
                    .unknown => .package,
                    .missing => switch (language.step) {
                        .installed => .circle_check,
                        .running => .loader_circle,
                        .failed => .circle_alert,
                        .none, .queued => .package,
                    },
                };
                const icon_color: titan.command.ColorToken = switch (language.status) {
                    .builtin, .installed => .success,
                    .unknown => .faint_text,
                    .missing => switch (language.step) {
                        .installed => .success,
                        .running => .accent_text,
                        .failed => .danger,
                        .none, .queued => .muted,
                    },
                };
                _ = try titan.label(ctx, @src(), icon.glyph(), .{
                    .key = .{ .number = @intCast(index) },
                    .icon = icon,
                    .color = icon_color,
                    .wrap = .none,
                });
                _ = try titan.label(ctx, @src(), text, .{
                    .key = .{ .number = @intCast(index) },
                    .role = .mono,
                    .color = .text,
                    .wrap = .none,
                });
            } else {
                _ = try titan.label(ctx, @src(), text, .{
                    .key = .{ .number = @intCast(index) },
                    .wrap = .none,
                });
            }
        }
        for (card.listed(), 0..) |*language, index| {
            if (language.step != .failed) continue;
            var buffer: [ROW_BYTES_MAX]u8 = undefined;
            const line = std.mem.print(
                &buffer,
                "{s}: {s}",
                .{ language.name(), language.note() },
            ) catch language.note();
            _ = try titan.label(ctx, @src(), line, .{
                .key = .{ .number = @intCast(index) },
                .color = .danger,
                .wrap = .none,
            });
        }
        if (card.truncated) {
            const cut_line = "The count stopped at a limit: more languages may be in the project.";
            _ = try titan.label(ctx, @src(), cut_line, .{ .color = .faint, .wrap = .none });
        }
        const answer = if (card.notice())
            try card.draw_buttons(ctx)
        else blk: {
            _ = try titan.label(ctx, @src(), card.hint(), .{ .color = .faint, .wrap = .none });
            break :blk null;
        };
        return answer;
    }

    /// The notice's buttons: install all, choose, not now and never in the offer; close in
    /// the install.
    fn draw_buttons(card: *GrammarCard, ctx: *Context) Error!?Answer {
        assert(card.notice());
        var answer: ?Answer = null;
        const pixels = ctx.metrics.unit == .pixel;
        const row = try elements.open(ctx).begin_and_close(ctx, elements.div().at(@src())
            .tag("grammar_buttons").w(.grow).pt(if (pixels) .xs else .none).gap(.sm)
            .items_center());
        defer row.end(ctx);
        switch (card.mode) {
            .offer => {
                const installable = card.installable_count() > 0;
                for (OFFER_BUTTONS) |button| {
                    if (!installable and (button.choice == .all or button.choice == .choose)) {
                        continue;
                    }
                    const variant: titan.Button.Variant = switch (button.choice) {
                        .all => .primary,
                        .choose => .secondary,
                        .later, .never => .subtle,
                    };
                    const pressed = try titan.Button.wide(ctx, @src(), button.text, .{
                        .key = .{ .number = @backingInt(button.choice) },
                        .tag = button.tag,
                        .variant = variant,
                    });
                    // One answer per frame: the first pressed button's.
                    if (pressed and answer == null and card.mode == .offer) {
                        answer = card.choose_offer(button.choice);
                    }
                }
            },
            .progress => {
                if (try titan.Button.wide(ctx, @src(), "Close", .{
                    .tag = "grammar_close",
                    .variant = if (card.installable_count() == 0) .primary else .secondary,
                })) {
                    card.mode = .hidden;
                }
            },
            .hidden, .choose => unreachable,
        }
        return answer;
    }

    fn heading(card: *const GrammarCard) []const u8 {
        return switch (card.mode) {
            .hidden, .offer => if (card.installable_count() > 0)
                "Install the missing grammars?"
            else
                "The grammars of this project",
            .choose => "Choose the grammars to install",
            .progress => "Installing grammars",
        };
    }

    fn hint(card: *const GrammarCard) []const u8 {
        return switch (card.mode) {
            .hidden, .offer => if (card.installable_count() > 0)
                "a install all · c choose · l not now · n never for this project"
            else
                "l close · n never for this project",
            .choose => "↑↓ move · Space choose · Enter install · Esc back",
            .progress => "Esc close",
        };
    }

    /// The lines the card takes in the frame flow (the inline style), with its border.
    pub fn frame_lines(card: *const GrammarCard) u16 {
        // The border, the heading, the about line and the hint.
        var lines: u32 = 5 + card.count;
        for (card.listed()) |*language| {
            if (language.step == .failed) lines += 1;
        }
        if (card.truncated) lines += 1;
        return @intCast(lines);
    }

    /// The trap: the keys no element of the card took go nowhere else.
    pub fn swallow_keys(card: *const GrammarCard, ctx: *Context) void {
        _ = card;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key, .paste => ctx.handle(event, @src()),
                else => {},
            }
        }
    }
};

/// A choice of the offer.
const OfferChoice = enum(u8) { all, choose, later, never };

const OfferButton = struct {
    choice: OfferChoice,
    text: []const u8,
    tag: []const u8,
};

const OFFER_BUTTONS = [_]OfferButton{
    .{ .choice = .all, .text = "Install all", .tag = "grammar_install" },
    .{ .choice = .choose, .text = "Choose", .tag = "grammar_choose" },
    .{ .choice = .later, .text = "Not now", .tag = "grammar_later" },
    .{ .choice = .never, .text = "Never for this project", .tag = "grammar_never" },
};

fn clamp(value: i64) u32 {
    return @intCast(std.math.clamp(value, 0, std.math.maxInt(u32)));
}

fn set_note(language: *Language, note: []const u8) void {
    const kept = note[0..@min(note.len, NOTE_BYTES_MAX)];
    @memcpy(language.note_bytes[0..kept.len], kept);
    language.note_len = @intCast(kept.len);
}

/// A language's row: its name, its file count and its grammar's state; in the `choose` mode a
/// box marks the chosen ones.
pub fn row_text(buffer: *[ROW_BYTES_MAX]u8, language: *const Language, choosing: bool) []const u8 {
    var size_buffer: [32]u8 = undefined;
    const state: []const u8 = switch (language.status) {
        .builtin => "built in",
        .installed => "installed",
        .unknown => "no grammar",
        .missing => switch (language.step) {
            .none => size_text(&size_buffer, language.bytes),
            .queued => "waiting",
            .running => "installing",
            .installed => "installed",
            .failed => "failed",
        },
    };
    const mark: []const u8 = if (!choosing)
        ""
    else if (!language.installable())
        "    "
    else if (language.chosen)
        "[x] "
    else
        "[ ] ";
    const files_word: []const u8 = if (language.files == 1) "file" else "files";
    return std.mem.print(buffer, "{s}{s:<12} {d:>6} {s:<6} {s}", .{
        mark,
        language.name(),
        language.files,
        files_word,
        state,
    }) catch language.name();
}

/// "to install, 3.8 MB": the download size of a missing grammar.
fn size_text(buffer: *[32]u8, bytes: u32) []const u8 {
    if (bytes == 0) return "to install";
    const megabytes = bytes / 1_000_000;
    if (megabytes > 0) {
        const tenths = (bytes / 100_000) % 10;
        return std.mem.print(buffer, "to install, {d}.{d} MB", .{ megabytes, tenths }) catch
            "to install";
    }
    const kilobytes = @max(1, bytes / 1_000);
    return std.mem.print(buffer, "to install, {d} kB", .{kilobytes}) catch "to install";
}

const testing = std.testing;

test "grammar card: the size and the row of a missing grammar" {
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("to install, 3.8 MB", size_text(&buffer, 3_896_777));
    try testing.expectEqualStrings("to install, 47 kB", size_text(&buffer, 47_396));
    try testing.expectEqualStrings("to install", size_text(&buffer, 0));
    var language: Language = .{ .status = .missing, .files = 1, .bytes = 47_396 };
    @memcpy(language.name_bytes[0..4], "json");
    language.name_len = 4;
    var row: [ROW_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "json              1 file   to install, 47 kB",
        row_text(&row, &language, false),
    );
    language.chosen = true;
    try testing.expectEqualStrings(
        "[x] json              1 file   to install, 47 kB",
        row_text(&row, &language, true),
    );
}
