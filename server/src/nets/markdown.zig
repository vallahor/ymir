//! The Markdown form of a net (docs/workers.md, "The Markdown format"): the parser turns the text
//! into a `Net` or into its refusals with their md lines, and the printer writes the one
//! canonical text of a `Net`. The parser is one loop over the lines with a part state; it does
//! not recurse. Names stay text (an open set); handlers and limits are enums.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Handler = @import("handlers.zig").Handler;
const LuaParser = @import("../lua/parser.zig");

pub const FILE_BYTES_MAX: u32 = 65536;
pub const NET_NAME_BYTES_MAX: u32 = 64;
pub const NAME_BYTES_MAX: u32 = 32;
pub const PURPOSE_BYTES_MAX: u32 = 1024;
pub const PLACES_MAX: u32 = 64;
pub const TRANSITIONS_MAX: u32 = 64;
pub const CAPACITY_MAX: u32 = 4096;
pub const WEIGHT_MAX: u32 = 64;
pub const BLOCK_BYTES_MAX: u32 = 8192;
/// The refusals of one file, in line order.
pub const REFUSALS_MAX: u32 = 32;
/// The refusals kept before the sort by line; the first `REFUSALS_MAX` of them are returned.
const REFUSALS_COLLECT_MAX: u32 = 1024;
/// The digits of a table number: 100000 is the largest maximum.
const NUMBER_DIGITS_MAX: u32 = 6;
/// A place with no capacity: only the token limit holds.
pub const CAPACITY_NONE: u16 = 0;

pub const PlaceIndex = enum(u8) { _ };
pub const TransitionIndex = enum(u8) { _ };

/// The limits of `## Limits`, in the order of the limits table.
pub const Limit = enum(u8) {
    tokens,
    token_bytes,
    open,
    firings_per_second,
    history,

    pub fn default(limit: Limit) u32 {
        return switch (limit) {
            .tokens => 256,
            .token_bytes => 4096,
            .open => 8,
            .firings_per_second => 10,
            .history => 10000,
        };
    }

    pub fn max(limit: Limit) u32 {
        return switch (limit) {
            .tokens => 4096,
            .token_bytes => 65536,
            .open => 32,
            .firings_per_second => 100,
            .history => 100000,
        };
    }
};

pub const LIMIT_ORDER = [_]Limit{ .tokens, .token_bytes, .open, .firings_per_second, .history };
pub const Limits = [LIMIT_ORDER.len]u32;
pub const LIMITS_DEFAULT: Limits = .{ 256, 4096, 8, 10, 10000 };

comptime {
    for (LIMIT_ORDER, 0..) |limit, index| {
        assert(@backingInt(limit) == index);
        assert(LIMITS_DEFAULT[index] == limit.default());
        assert(limit.default() <= limit.max());
    }
    assert(PLACES_MAX <= std.math.maxInt(u8));
}

pub const Place = struct {
    name: []const u8,
    capacity: u16 = CAPACITY_NONE,
    /// "": none.
    note: []const u8 = "",
    /// The place takes messages (`## Inbox`): the note of its inbox row, "" for none; null:
    /// it takes none.
    inbox: ?[]const u8 = null,
};

pub const Arc = struct {
    place: PlaceIndex,
    weight: u8 = 1,
};

pub const Transition = struct {
    name: []const u8,
    input: []const Arc,
    output: []const PlaceIndex,
    handler: Handler,
    /// "": none.
    note: []const u8 = "",
    /// The block texts, each line with its LF; "": no block.
    when: []const u8 = "",
    run: []const u8 = "",
    done: []const u8 = "",
};

/// One net in the form that the parser gives and the printer takes. The slices live in the
/// arena of the parse.
pub const Net = struct {
    name: []const u8,
    /// Its lines joined by LF, with no LF at the end.
    purpose: []const u8,
    limits: Limits = LIMITS_DEFAULT,
    places: []const Place,
    transitions: []const Transition,
    /// The `init` block; "": none.
    init: []const u8 = "",
    /// The notes with their last LF; "": none.
    notes: []const u8 = "",
};

/// The kinds of refusal, in the order of the refusals table of docs/workers.md.
pub const RefusalKind = enum {
    title,
    net_name,
    part_expected,
    part_unknown,
    purpose,
    header,
    cell_count,
    cell_bar,
    name_bad,
    name_keyword,
    place_twice,
    transition_twice,
    inbox_twice,
    capacity,
    place_unknown,
    arc_twice,
    weight,
    input_none,
    place_unused,
    handler_unknown,
    block_unknown,
    block_twice,
    block_order,
    run_needed,
    lua_done,
    lua_run_needed,
    block_empty,
    block_long,
    block_no_end,
    block_syntax,
    limit_unknown,
    limit_range,
    places_many,
    transitions_many,
    tab,
    not_utf8,
    file_long,
};

pub const Refusal = struct {
    /// The md line; 0 is the whole file.
    line: u32,
    kind: RefusalKind,
    /// The text of the refusal, as the refusals table gives it.
    text: []const u8,

    fn before(context: void, a: Refusal, b: Refusal) bool {
        _ = context;
        return a.line < b.line;
    }
};

pub const Parsed = union(enum) {
    net: Net,
    /// At most `REFUSALS_MAX`, in line order; never empty.
    refused: []const Refusal,
};

const Part = enum(u8) {
    purpose,
    limits,
    places,
    inbox,
    transitions,
    code,
    notes,

    fn title(part: Part) []const u8 {
        return switch (part) {
            .purpose => "Purpose",
            .limits => "Limits",
            .places => "Places",
            .inbox => "Inbox",
            .transitions => "Transitions",
            .code => "Code",
            .notes => "Notes",
        };
    }

    fn needed(part: Part) bool {
        return switch (part) {
            .purpose, .places, .transitions => true,
            .limits, .inbox, .code, .notes => false,
        };
    }
};

const PARTS = std.StaticStringMap(Part).initComptime(.{
    .{ "Purpose", .purpose },
    .{ "Limits", .limits },
    .{ "Places", .places },
    .{ "Inbox", .inbox },
    .{ "Transitions", .transitions },
    .{ "Code", .code },
    .{ "Notes", .notes },
});

pub const LUA_KEYWORDS = std.StaticStringMap(void).initComptime(.{
    .{"and"},   .{"break"}, .{"do"},       .{"else"},  .{"elseif"}, .{"end"},
    .{"false"}, .{"for"},   .{"function"}, .{"goto"},  .{"if"},     .{"in"},
    .{"local"}, .{"nil"},   .{"not"},      .{"or"},    .{"repeat"}, .{"return"},
    .{"then"},  .{"true"},  .{"until"},    .{"while"},
});

const BlockKind = enum(u8) { when, run, done };
/// `init`, then three blocks per transition.
const BLOCK_KEYS: u32 = 1 + TRANSITIONS_MAX * 3;

const TITLE_PREFIX = "# net ";
const HEADING_PREFIX = "## ";
const FENCE = "```";
const BLOCK_OPEN = "```lua ";
const HANDLERS_TEXT = "use bash, check, worker, msg, ask_user, wait, timer or lua";

const PLACES_HEADER = "| place | capacity | note |";
const TRANSITIONS_HEADER = "| transition | in | out | handler | note |";
const LIMITS_HEADER = "| limit | value |";
const INBOX_HEADER = "| place | note |";
const INBOX_COLUMNS = [_][]const u8{ "place", "note" };
const PLACES_COLUMNS = [_][]const u8{ "place", "capacity", "note" };
const TRANSITIONS_COLUMNS = [_][]const u8{ "transition", "in", "out", "handler", "note" };
const LIMITS_COLUMNS = [_][]const u8{ "limit", "value" };

pub const Error = Allocator.Error;

/// Parses the Markdown text of a net. The result and its slices live in `arena`.
pub fn parse(arena: Allocator, source: []const u8) Error!Parsed {
    var parser: Parser = .{ .arena = arena, .text = "", .lines = &.{} };
    if (source.len > FILE_BYTES_MAX) {
        try parser.refuse(0, .file_long, "the file has more than 65536 bytes");
        return parser.finish();
    }
    if (!std.unicode.utf8ValidateSlice(source)) {
        try parser.refuse(0, .not_utf8, "the file is not UTF-8");
        return parser.finish();
    }
    defer parser.deinit_lua();
    parser.text = try without_cr(arena, source);
    parser.lines = try split_lines(arena, parser.text);
    try parser.run();
    return parser.finish();
}

const Row = struct {
    line: u32,
    handler_known: bool,
};

const Parser = struct {
    arena: Allocator,
    text: []const u8,
    lines: []const []const u8,
    refusals: std.ArrayList(Refusal) = .empty,
    name: []const u8 = "",
    purpose: []const u8 = "",
    limits: Limits = LIMITS_DEFAULT,
    places: std.ArrayList(Place) = .empty,
    place_lines: std.ArrayList(u32) = .empty,
    place_rows: u32 = 0,
    transitions: std.ArrayList(Transition) = .empty,
    rows: std.ArrayList(Row) = .empty,
    transition_rows: u32 = 0,
    transitions_read: bool = false,
    init: []const u8 = "",
    notes: []const u8 = "",
    block_seen: [BLOCK_KEYS]bool = @splat(false),
    block_key_last: ?u32 = null,
    lua_parser: LuaParser = undefined,
    lua_parser_ready: bool = false,
    lua_source: std.ArrayList(u8) = .empty,

    fn deinit_lua(parser: *Parser) void {
        if (parser.lua_parser_ready) {
            parser.lua_parser.deinit();
            parser.lua_parser_ready = false;
        }
    }

    fn refuse(parser: *Parser, line: u32, kind: RefusalKind, text: []const u8) Error!void {
        if (parser.refusals.items.len < REFUSALS_COLLECT_MAX) {
            try parser.refusals.append(parser.arena, .{ .line = line, .kind = kind, .text = text });
        }
    }

    fn finish(parser: *Parser) Parsed {
        const refusals = parser.refusals.items;
        if (refusals.len > 0) {
            std.sort.insertion(Refusal, refusals, {}, Refusal.before);
            return .{ .refused = refusals[0..@min(refusals.len, REFUSALS_MAX)] };
        }
        return .{ .net = .{
            .name = parser.name,
            .purpose = parser.purpose,
            .limits = parser.limits,
            .places = parser.places.items,
            .transitions = parser.transitions.items,
            .init = parser.init,
            .notes = parser.notes,
        } };
    }

    fn run(parser: *Parser) Error!void {
        const lines = parser.lines;
        const first = if (lines.len > 0) lines[0] else "";
        try parser.tabs(1, first);
        if (!std.mem.startsWith(u8, first, TITLE_PREFIX)) {
            return parser.refuse(1, .title, "the first line must be \"# net NAME\"");
        }
        parser.name = first[TITLE_PREFIX.len..];
        if (!name_ok(parser.name, NET_NAME_BYTES_MAX, true)) {
            try parser.refuse(1, .net_name, "the net name must match [a-z][a-z0-9_-]* and " ++
                "have at most 64 bytes");
        }
        var index: usize = 1;
        var next: u8 = 0;
        while (index < lines.len) {
            const line = lines[index];
            const number = line_number(index);
            if (line.len == 0) {
                index += 1;
                continue;
            }
            try parser.tabs(number, line);
            const part = heading_part(line) orelse {
                if (std.mem.startsWith(u8, line, HEADING_PREFIX)) {
                    const text = try parser.arena.print("unknown part \"{s}\"", .{line});
                    return parser.refuse(number, .part_unknown, text);
                }
                return parser.refuse_expected(number, expected_part(next), line);
            };
            const ordinal = @backingInt(part);
            if (ordinal < next or ordinal > @backingInt(expected_part(next))) {
                return parser.refuse_expected(number, expected_part(next), line);
            }
            index = switch (part) {
                .purpose => try parser.read_purpose(index + 1, number),
                .limits, .places, .inbox, .transitions => try parser.read_table(
                    part,
                    index + 1,
                    number,
                ),
                .code => try parser.read_code(index + 1),
                .notes => try parser.read_notes(index + 1),
            };
            next = ordinal + 1;
        }
        if (next <= @backingInt(Part.transitions)) {
            return parser.refuse_expected(line_number(lines.len -| 1), expected_part(next), "");
        }
        try parser.check_ends();
    }

    fn refuse_expected(parser: *Parser, number: u32, part: Part, line: []const u8) Error!void {
        const text = try parser.arena.print("expected \"## {s}\", found \"{s}\"", .{
            part.title(),
            line,
        });
        return parser.refuse(number, .part_expected, text);
    }

    fn tabs(parser: *Parser, number: u32, line: []const u8) Error!void {
        if (std.mem.findScalar(u8, line, '\t') != null) {
            try parser.refuse(number, .tab, "a tab is not allowed here");
        }
    }

    fn read_purpose(parser: *Parser, index: usize, heading: u32) Error!usize {
        const lines = parser.lines;
        var i = index;
        while (i < lines.len and lines[i].len == 0) i += 1;
        const start = i;
        while (i < lines.len and lines[i].len > 0 and !is_heading(lines[i])) : (i += 1) {
            try parser.tabs(line_number(i), lines[i]);
        }
        const end = i;
        var extra = false;
        while (i < lines.len and !is_heading(lines[i])) : (i += 1) {
            if (lines[i].len > 0) {
                try parser.tabs(line_number(i), lines[i]);
                extra = true;
            }
        }
        const purpose = try std.mem.join(parser.arena, "\n", lines[start..end]);
        if (start == end or extra or purpose.len > PURPOSE_BYTES_MAX) {
            try parser.refuse(heading, .purpose, "the purpose must be one paragraph of at most " ++
                "1024 bytes");
        }
        parser.purpose = purpose;
        return i;
    }

    fn read_table(parser: *Parser, part: Part, index: usize, heading: u32) Error!usize {
        const header, const columns = switch (part) {
            .limits => .{ LIMITS_HEADER, &LIMITS_COLUMNS },
            .places => .{ PLACES_HEADER, &PLACES_COLUMNS },
            .inbox => .{ INBOX_HEADER, &INBOX_COLUMNS },
            .transitions => .{ TRANSITIONS_HEADER, &TRANSITIONS_COLUMNS },
            .purpose, .code, .notes => unreachable,
        };
        const header_text = try parser.arena.print("the header must be \"{s}\"", .{header});
        const lines = parser.lines;
        var i = index;
        var row: u32 = 0;
        var broken = false;
        while (i < lines.len and !is_heading(lines[i])) : (i += 1) {
            const line = lines[i];
            if (line.len == 0) continue;
            const number = line_number(i);
            try parser.tabs(number, line);
            if (broken) continue;
            defer row += 1;
            if (std.mem.find(u8, line, "\\|") != null) {
                try parser.refuse(number, .cell_bar, "a cell cannot hold \"|\"");
                continue;
            }
            const cells = try split_cells(parser.arena, line);
            if (row == 0 and !cells_equal(cells, columns)) {
                try parser.refuse(number, .header, header_text);
                broken = true;
            } else if (row == 1 and !separator_ok(cells, columns.len)) {
                try parser.refuse(number, .header, header_text);
                broken = true;
            } else if (row >= 2 and cells.len != columns.len) {
                const text = try parser.arena.print("a row must have {d} cells, found {d}", .{
                    columns.len,
                    cells.len,
                });
                try parser.refuse(number, .cell_count, text);
            } else if (row >= 2) switch (part) {
                .limits => try parser.limit_row(number, cells),
                .places => try parser.place_row(number, cells),
                .inbox => try parser.inbox_row(number, cells),
                .transitions => try parser.transition_row(number, cells),
                .purpose, .code, .notes => unreachable,
            };
        }
        if (row < 2 and !broken) try parser.refuse(heading, .header, header_text);
        if (part == .transitions) parser.transitions_read = !broken;
        if (part == .places and parser.place_rows > PLACES_MAX) {
            const text = try parser.arena.print("too many places: {d} (at most 64)", .{
                parser.place_rows,
            });
            try parser.refuse(heading, .places_many, text);
        }
        if (part == .transitions and parser.transition_rows > TRANSITIONS_MAX) {
            const text = try parser.arena.print("too many transitions: {d} (at most 64)", .{
                parser.transition_rows,
            });
            try parser.refuse(heading, .transitions_many, text);
        }
        return i;
    }

    fn name_checked(parser: *Parser, number: u32, name: []const u8) Error!bool {
        if (!name_ok(name, NAME_BYTES_MAX, false)) {
            const text = try parser.arena.print("the name \"{s}\" must match [a-z][a-z0-9_]* " ++
                "and have at most 32 bytes", .{name});
            try parser.refuse(number, .name_bad, text);
            return false;
        }
        if (LUA_KEYWORDS.has(name)) {
            const text = try parser.arena.print("the name \"{s}\" is a Lua keyword", .{name});
            try parser.refuse(number, .name_keyword, text);
            return false;
        }
        return true;
    }

    fn limit_row(parser: *Parser, number: u32, cells: []const []const u8) Error!void {
        const limit = std.meta.stringToEnum(Limit, cells[0]) orelse {
            const text = try parser.arena.print("unknown limit \"{s}\"", .{cells[0]});
            return parser.refuse(number, .limit_unknown, text);
        };
        const value = number_in(cells[1], 1, limit.max()) orelse {
            const text = try parser.arena.print("the limit \"{s}\" must be 1 to {d}", .{
                cells[0],
                limit.max(),
            });
            return parser.refuse(number, .limit_range, text);
        };
        parser.limits[@backingInt(limit)] = value;
    }

    fn place_row(parser: *Parser, number: u32, cells: []const []const u8) Error!void {
        parser.place_rows += 1;
        const name = cells[0];
        if (!try parser.name_checked(number, name)) return;
        if (parser.place_of(name) != null) {
            const text = try parser.arena.print("the place \"{s}\" is defined twice", .{name});
            return parser.refuse(number, .place_twice, text);
        }
        var capacity: u16 = CAPACITY_NONE;
        if (!std.mem.eql(u8, cells[1], "-")) {
            if (number_in(cells[1], 1, CAPACITY_MAX)) |value| {
                capacity = @intCast(value);
            } else {
                try parser.refuse(number, .capacity, "the capacity must be an integer 1 to " ++
                    "4096, or -");
            }
        }
        if (parser.places.items.len >= PLACES_MAX) return;
        try parser.places.append(parser.arena, .{
            .name = name,
            .capacity = capacity,
            .note = note_of(cells[2]),
        });
        try parser.place_lines.append(parser.arena, number);
    }

    /// A row of `## Inbox`: the place takes messages (docs/workers.md, "The Markdown format").
    fn inbox_row(parser: *Parser, number: u32, cells: []const []const u8) Error!void {
        const name = cells[0];
        const found = parser.place_of(name) orelse {
            const text = try parser.arena.print("unknown place \"{s}\"", .{name});
            return parser.refuse(number, .place_unknown, text);
        };
        const place = &parser.places.items[@backingInt(found)];
        if (place.inbox != null) {
            const text = try parser.arena.print("the place \"{s}\" is in the inbox twice", .{name});
            return parser.refuse(number, .inbox_twice, text);
        }
        place.inbox = note_of(cells[1]);
    }

    fn transition_row(parser: *Parser, number: u32, cells: []const []const u8) Error!void {
        parser.transition_rows += 1;
        const name = cells[0];
        if (!try parser.name_checked(number, name)) return;
        if (parser.transition_of(name) != null) {
            const text = try parser.arena.print("the transition \"{s}\" is defined twice", .{name});
            return parser.refuse(number, .transition_twice, text);
        }
        var input: std.ArrayList(Arc) = .empty;
        if (cells[1].len == 0 or std.mem.eql(u8, cells[1], "-")) {
            try parser.refuse(number, .input_none, "a transition needs at least one input place");
        } else {
            var arcs = std.mem.splitScalar(u8, cells[1], ',');
            while (arcs.next()) |arc| try parser.read_arc(number, trim(arc), &input);
        }
        var output: std.ArrayList(PlaceIndex) = .empty;
        if (!std.mem.eql(u8, cells[2], "-")) {
            var places = std.mem.splitScalar(u8, cells[2], ',');
            while (places.next()) |raw| {
                const place = trim(raw);
                if (parser.place_of(place)) |found| {
                    try output.append(parser.arena, found);
                } else {
                    const text = try parser.arena.print("unknown place \"{s}\"", .{place});
                    try parser.refuse(number, .place_unknown, text);
                }
            }
        }
        const handler = std.meta.stringToEnum(Handler, cells[3]);
        if (handler == null) {
            const text = try parser.arena.print("unknown handler \"{s}\"; " ++ HANDLERS_TEXT, .{
                cells[3],
            });
            try parser.refuse(number, .handler_unknown, text);
        }
        if (parser.transitions.items.len >= TRANSITIONS_MAX) return;
        try parser.transitions.append(parser.arena, .{
            .name = name,
            .input = input.items,
            .output = output.items,
            .handler = handler orelse .lua,
            .note = note_of(cells[4]),
        });
        try parser.rows.append(parser.arena, .{ .line = number, .handler_known = handler != null });
    }

    fn read_arc(
        parser: *Parser,
        number: u32,
        arc: []const u8,
        input: *std.ArrayList(Arc),
    ) Error!void {
        var name = arc;
        var weight: u8 = 1;
        if (std.mem.cutScalar(u8, arc, '*')) |pieces| {
            name = pieces[0];
            const value = number_in(pieces[1], 2, WEIGHT_MAX) orelse {
                const text = try parser.arena.print("the weight of \"{s}\" must be 2 to 64", .{
                    arc,
                });
                return parser.refuse(number, .weight, text);
            };
            weight = @intCast(value);
        }
        const place = parser.place_of(name) orelse {
            const text = try parser.arena.print("unknown place \"{s}\"", .{name});
            return parser.refuse(number, .place_unknown, text);
        };
        for (input.items) |earlier| {
            if (earlier.place == place) {
                const text = try parser.arena.print("the place \"{s}\" is listed twice in one " ++
                    "cell; use a weight ({s}*2)", .{ name, name });
                return parser.refuse(number, .arc_twice, text);
            }
        }
        try input.append(parser.arena, .{ .place = place, .weight = weight });
    }

    fn read_code(parser: *Parser, index: usize) Error!usize {
        const lines = parser.lines;
        var i = index;
        while (i < lines.len and !is_heading(lines[i])) {
            const line = lines[i];
            const number = line_number(i);
            if (line.len == 0) {
                i += 1;
                continue;
            }
            try parser.tabs(number, line);
            if (!std.mem.startsWith(u8, line, BLOCK_OPEN)) {
                try parser.refuse_expected(number, .notes, line);
                i += 1;
                continue;
            }
            var end = i + 1;
            while (end < lines.len and !std.mem.startsWith(u8, lines[end], FENCE)) end += 1;
            if (end == lines.len or !std.mem.eql(u8, lines[end], FENCE)) {
                try parser.refuse(number, .block_no_end, "the Lua block has no end");
                return lines.len;
            }
            var text: std.ArrayList(u8) = .empty;
            for (lines[i + 1 .. end]) |block_line| {
                try text.appendSlice(parser.arena, block_line);
                try text.append(parser.arena, '\n');
            }
            try parser.read_block(number, line[BLOCK_OPEN.len..], text.items);
            i = end + 1;
        }
        return i;
    }

    fn read_block(parser: *Parser, number: u32, name: []const u8, text: []const u8) Error!void {
        var key: u32 = 0;
        var kind: BlockKind = .run;
        var transition: usize = 0;
        if (!std.mem.eql(u8, name, "init")) {
            const dot = std.mem.findScalarLast(u8, name, '.') orelse
                return parser.refuse_block(number, .block_unknown, name, "names no transition");
            kind = std.meta.stringToEnum(BlockKind, name[dot + 1 ..]) orelse
                return parser.refuse_block(number, .block_unknown, name, "names no transition");
            const found = parser.transition_of(name[0..dot]) orelse
                return parser.refuse_block(number, .block_unknown, name, "names no transition");
            transition = @backingInt(found);
            key = 1 + @as(u32, @intCast(transition)) * 3 + @backingInt(kind);
        }
        if (parser.block_seen[key]) {
            return parser.refuse_block(number, .block_twice, name, "is defined twice");
        }
        parser.block_seen[key] = true;
        if (text.len == 0) return parser.refuse_block(number, .block_empty, name, "is empty");
        if (text.len > BLOCK_BYTES_MAX) {
            return parser.refuse_block(number, .block_long, name, "has more than 8192 bytes");
        }
        if (parser.block_key_last) |last| {
            if (key < last) try parser.refuse_block(number, .block_order, name, "is out of order");
        }
        parser.block_key_last = key;
        try parser.check_block_syntax(number, name, text);
        if (key == 0) {
            parser.init = text;
            return;
        }
        const target = &parser.transitions.items[transition];
        switch (kind) {
            .when => target.when = text,
            .run => target.run = text,
            .done => if (target.handler == .lua and parser.rows.items[transition].handler_known) {
                try parser.refuse(number, .lua_done, "a lua transition has no done block");
            } else {
                target.done = text;
            },
        }
    }

    /// Checks Lua 5.4 syntax of one block. Prepends `number` line breaks so the Lua parser's
    /// line number matches the md line of the error directly.
    fn check_block_syntax(
        parser: *Parser,
        number: u32,
        name: []const u8,
        text: []const u8,
    ) Error!void {
        assert(number >= 1);
        assert(text.len > 0 and text.len <= BLOCK_BYTES_MAX);
        if (!parser.lua_parser_ready) {
            parser.lua_parser.init(parser.arena);
            parser.lua_parser_ready = true;
        }
        const lp = &parser.lua_parser;
        parser.lua_source.clearRetainingCapacity();
        try parser.lua_source.ensureTotalCapacity(parser.arena, number + text.len);
        parser.lua_source.appendNTimesAssumeCapacity('\n', number);
        parser.lua_source.appendSliceAssumeCapacity(text);
        if (try lp.parse(parser.lua_source.items, .{ .chunk = "=block" })) return;
        const lua_err = lp.err();
        const err_line: u32 = @intCast(@max(lua_err.line, 1));
        var prefix_buf: [32]u8 = undefined;
        const prefix = std.mem.print(&prefix_buf, "block:{d}: ", .{lua_err.line}) catch "";
        const message = if (prefix.len > 0 and std.mem.startsWith(u8, lua_err.message, prefix))
            lua_err.message[prefix.len..]
        else
            lua_err.message;
        const refusal = try parser.arena.print(
            "the block \"{s}\" does not compile: {s}",
            .{ name, message },
        );
        try parser.refuse(err_line, .block_syntax, refusal);
    }

    fn refuse_block(
        parser: *Parser,
        number: u32,
        kind: RefusalKind,
        name: []const u8,
        what: []const u8,
    ) Error!void {
        const text = try parser.arena.print("the block \"{s}\" {s}", .{ name, what });
        return parser.refuse(number, kind, text);
    }

    /// The notes: all the bytes after the heading and its blank line, with one LF at the end.
    fn read_notes(parser: *Parser, index: usize) Error!usize {
        const lines = parser.lines;
        var start = index;
        if (start < lines.len and lines[start].len == 0) start += 1;
        if (start < lines.len) {
            const offset = @intFromPtr(lines[start].ptr) - @intFromPtr(parser.text.ptr);
            const body = std.mem.trimEnd(u8, parser.text[offset..], "\n");
            if (body.len > 0) parser.notes = try std.mem.concat(parser.arena, u8, &.{ body, "\n" });
        }
        return lines.len;
    }

    fn check_ends(parser: *Parser) Error!void {
        const transitions = parser.transitions.items;
        if (parser.transitions_read) {
            for (parser.places.items, parser.place_lines.items, 0..) |place, number, index| {
                const self: PlaceIndex = @fromBackingInt(@as(u8, @intCast(index)));
                if (!place_used(transitions, self)) {
                    const text = try parser.arena.print("the place \"{s}\" is not used by any " ++
                        "transition", .{place.name});
                    try parser.refuse(number, .place_unused, text);
                }
            }
        }
        for (transitions, parser.rows.items, 0..) |transition, row, index| {
            const run_key: u32 = 1 + @as(u32, @intCast(index)) * 3 + @backingInt(BlockKind.run);
            if (!row.handler_known or parser.block_seen[run_key]) continue;
            if (transition.handler != .lua) {
                const text = try parser.arena.print("the transition \"{s}\" needs a block " ++
                    "\"{s}.run\"", .{ transition.name, transition.name });
                try parser.refuse(row.line, .run_needed, text);
            } else if (transition.input.len != 1 or transition.input[0].weight != 1) {
                const text = try parser.arena.print("the lua transition \"{s}\" needs a run " ++
                    "block", .{transition.name});
                try parser.refuse(row.line, .lua_run_needed, text);
            }
        }
    }

    fn place_of(parser: *const Parser, name: []const u8) ?PlaceIndex {
        for (parser.places.items, 0..) |place, index| {
            if (std.mem.eql(u8, place.name, name)) return @fromBackingInt(@as(u8, @intCast(index)));
        }
        return null;
    }

    fn transition_of(parser: *const Parser, name: []const u8) ?TransitionIndex {
        for (parser.transitions.items, 0..) |transition, index| {
            if (std.mem.eql(u8, transition.name, name)) {
                return @fromBackingInt(@as(u8, @intCast(index)));
            }
        }
        return null;
    }
};

fn place_used(transitions: []const Transition, place: PlaceIndex) bool {
    for (transitions) |transition| {
        for (transition.input) |arc| if (arc.place == place) return true;
        for (transition.output) |output| if (output == place) return true;
    }
    return false;
}

fn line_number(index: usize) u32 {
    assert(index < FILE_BYTES_MAX + 1);
    return @intCast(index + 1);
}

fn is_heading(line: []const u8) bool {
    return std.mem.startsWith(u8, line, HEADING_PREFIX);
}

fn heading_part(line: []const u8) ?Part {
    if (!is_heading(line)) return null;
    return PARTS.get(line[HEADING_PREFIX.len..]);
}

/// The part that the next heading must name: the first needed part from `next` on, or the
/// next part when no needed part is left.
fn expected_part(next: u8) Part {
    assert(next <= @backingInt(Part.notes));
    var ordinal = next;
    while (ordinal <= @backingInt(Part.transitions)) : (ordinal += 1) {
        const part: Part = @fromBackingInt(ordinal);
        if (part.needed()) return part;
    }
    return @fromBackingInt(next);
}

/// A net name: a-z first, then a-z, 0-9, _ and -, at most NET_NAME_BYTES_MAX bytes.
pub fn net_name_ok(name: []const u8) bool {
    return name_ok(name, NET_NAME_BYTES_MAX, true);
}

fn name_ok(name: []const u8, bytes_max: u32, dash: bool) bool {
    if (name.len == 0 or name.len > bytes_max) return false;
    if (name[0] < 'a' or name[0] > 'z') return false;
    for (name[1..]) |byte| {
        const ok = switch (byte) {
            'a'...'z', '0'...'9', '_' => true,
            '-' => dash,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// A decimal integer of digits only, from `min` to `max`; null otherwise.
fn number_in(text: []const u8, min: u32, max: u32) ?u32 {
    if (text.len == 0 or text.len > NUMBER_DIGITS_MAX) return null;
    for (text) |byte| if (byte < '0' or byte > '9') return null;
    const value = std.fmt.parseInt(u32, text, 10) catch return null;
    if (value < min or value > max) return null;
    return value;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " ");
}

fn note_of(cell: []const u8) []const u8 {
    return if (std.mem.eql(u8, cell, "-")) "" else cell;
}

fn split_cells(arena: Allocator, line: []const u8) Error![]const []const u8 {
    var inner = line;
    if (std.mem.startsWith(u8, inner, "|")) inner = inner[1..];
    if (std.mem.endsWith(u8, inner, "|")) inner = inner[0 .. inner.len - 1];
    var cells: std.ArrayList([]const u8) = .empty;
    var pieces = std.mem.splitScalar(u8, inner, '|');
    while (pieces.next()) |cell| try cells.append(arena, trim(cell));
    return cells.items;
}

fn cells_equal(cells: []const []const u8, columns: []const []const u8) bool {
    if (cells.len != columns.len) return false;
    for (cells, columns) |cell, column| if (!std.mem.eql(u8, cell, column)) return false;
    return true;
}

/// A separator row: each cell is dashes with an optional colon at each end (`:---:`).
fn separator_ok(cells: []const []const u8, count: usize) bool {
    if (cells.len != count) return false;
    for (cells) |cell| {
        const dashes = std.mem.trim(u8, cell, ":");
        if (dashes.len == 0 or dashes.len + 2 < cell.len) return false;
        for (dashes) |byte| if (byte != '-') return false;
    }
    return true;
}

fn without_cr(arena: Allocator, source: []const u8) Error![]const u8 {
    const out = try arena.alloc(u8, source.len);
    var count: usize = 0;
    for (source, 0..) |byte, index| {
        if (byte == '\r' and index + 1 < source.len and source[index + 1] == '\n') continue;
        out[count] = byte;
        count += 1;
    }
    return out[0..count];
}

fn split_lines(arena: Allocator, text: []const u8) Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var rest = text;
    // Each pass takes at least one byte, so the loop ends within `text.len` passes.
    while (rest.len > 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        try lines.append(arena, rest[0..end]);
        rest = rest[@min(end + 1, rest.len)..];
    }
    return lines.items;
}

/// Writes the canonical text of `net` (docs/workers.md, "The canonical form").
pub fn print(net: *const Net, writer: *Writer) Writer.Error!void {
    try writer.print("# net {s}\n\n## Purpose\n\n{s}\n", .{ net.name, net.purpose });
    var limits_open = false;
    for (LIMIT_ORDER) |limit| {
        const value = net.limits[@backingInt(limit)];
        if (value == limit.default()) continue;
        if (!limits_open) {
            try writer.writeAll("\n## Limits\n\n" ++ LIMITS_HEADER ++ "\n|---|---|\n");
        }
        limits_open = true;
        try writer.print("| {t} | {d} |\n", .{ limit, value });
    }
    try writer.writeAll("\n## Places\n\n" ++ PLACES_HEADER ++ "\n|---|---|---|\n");
    for (net.places) |place| {
        try writer.print("| {s} | ", .{place.name});
        if (place.capacity == CAPACITY_NONE) {
            try writer.writeAll("-");
        } else {
            try writer.print("{d}", .{place.capacity});
        }
        try writer.print(" | {s} |\n", .{cell_text(place.note)});
    }
    var inbox_open = false;
    for (net.places) |place| {
        const note = place.inbox orelse continue;
        if (!inbox_open) try writer.writeAll("\n## Inbox\n\n" ++ INBOX_HEADER ++ "\n|---|---|\n");
        inbox_open = true;
        try writer.print("| {s} | {s} |\n", .{ place.name, cell_text(note) });
    }
    try writer.writeAll("\n## Transitions\n\n" ++ TRANSITIONS_HEADER ++
        "\n|---|---|---|---|---|\n");
    var blocks = net.init.len > 0;
    for (net.transitions) |transition| {
        try writer.print("| {s} | ", .{transition.name});
        for (transition.input, 0..) |arc, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.writeAll(net.places[@backingInt(arc.place)].name);
            if (arc.weight > 1) try writer.print("*{d}", .{arc.weight});
        }
        try writer.writeAll(" | ");
        if (transition.output.len == 0) try writer.writeAll("-");
        for (transition.output, 0..) |place, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.writeAll(net.places[@backingInt(place)].name);
        }
        try writer.print(" | {t} | {s} |\n", .{ transition.handler, cell_text(transition.note) });
        if (transition.when.len + transition.run.len + transition.done.len > 0) blocks = true;
    }
    if (blocks) {
        try writer.writeAll("\n## Code\n");
        if (net.init.len > 0) {
            try writer.print("\n" ++ BLOCK_OPEN ++ "init\n{s}" ++ FENCE ++ "\n", .{net.init});
        }
        for (net.transitions) |transition| {
            const texts = [_][]const u8{ transition.when, transition.run, transition.done };
            for (texts, [_][]const u8{ "when", "run", "done" }) |text, kind| {
                if (text.len == 0) continue;
                try writer.print("\n" ++ BLOCK_OPEN ++ "{s}.{s}\n{s}" ++ FENCE ++ "\n", .{
                    transition.name,
                    kind,
                    text,
                });
            }
        }
    }
    if (net.notes.len > 0) try writer.print("\n## Notes\n\n{s}", .{net.notes});
}

fn cell_text(text: []const u8) []const u8 {
    return if (text.len == 0) "-" else text;
}
