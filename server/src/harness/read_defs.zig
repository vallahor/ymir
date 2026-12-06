//! The definition forms of read and grep. read{symbol=} or read{symbols=[...]}: each name's
//! definition (one match: its numbered lines; several: the list; none: the nearest names); a
//! folder path searches the files under it that hold the name. read{outline=true}: the
//! definitions of a file, or of the files under a folder. read{region=N}: the definition that
//! holds line N. read{symbol=, callers=true}: also the definitions under the working folder that
//! call it, by name. grep{expand="definition"}: each match row ends with its enclosing
//! definition. Every definition comes from the context's one finder; a context without one uses
//! the line finder's guesses.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const missing_path = @import("missing.zig");
const model_text = @import("model_text.zig");
const finder_module = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

const Def = finder_module.Def;
const DefKind = finder_module.DefKind;
const Finder = finder_module;
const Result = catalog.Result;
const Args = files.Args;

/// Candidate files one name search parses; more makes the search fail as incomplete.
pub const CANDIDATES_MAX: u32 = 200;
/// Bytes an eager mention can read from one source file.
pub const EAGER_FILE_BYTES_MAX: u32 = 1 << 20;
/// Matches one ambiguous name lists.
pub const LIST_MAX: u32 = 30;
/// Files one folder outline shows.
pub const OUTLINE_FILES_MAX: u32 = 20;
/// Calling definitions one callers search lists.
pub const CALLERS_MAX: u32 = 30;
/// Names one read takes.
pub const NAMES_MAX: u32 = 64;
/// Nearest names one miss lists.
const NEAREST_MAX: u32 = 8;
/// Nesting levels the parent names track; a deeper definition gets the deepest tracked parent.
const DEPTH_MAX: u32 = 32;
/// Bytes of one signature.
const SIGNATURE_BYTES_MAX: usize = 160;

const NO_GRAMMAR_NOTE = "  [no grammar: a line-based guess]";
const NO_GRAMMAR_LABEL = "no grammar: line-based guesses";

/// grep's `expand` values.
pub const Expand = enum { none, definition };

/// One definition with its file and its place among the file's definitions.
pub const Entry = struct {
    path: []const u8,
    name: []const u8,
    /// The name of the definition that holds it; "" at the top.
    parent: []const u8,
    kind: DefKind,
    first: u32,
    last: u32,
    depth: u32,
    /// The index of its file in the caller's source list.
    source: u32 = 0,
    /// The comment lines right above `first` that document it.
    doc: u32 = 0,
    signature: []const u8 = "",
    label: []const u8 = "",
};

/// One file with its lines and definitions.
const Source = struct {
    full: []const u8,
    shown: []const u8,
    data: []const u8,
    lines: []const []const u8,
    entries: []const Entry,
    /// The id of the grammar that read the file; null: the line finder guessed.
    language: ?[]const u8,
};

/// One definition as the structured result shows it.
const Item = struct {
    /// Null: a list of one file's definitions, which names its file once.
    path: ?[]const u8,
    name: []const u8,
    kind: DefKind,
    /// The first line with the doc above the definition.
    first: u32,
    last: u32,
    /// The line of the declaration itself.
    line: u32,
    signature: []const u8,
    label: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    depth: u32,
    text: ?[]const u8 = null,
};

/// An empty label, parent or text is left out.
fn item_of(entry: Entry, text: ?[]const u8) Item {
    return .{
        .path = entry.path,
        .name = entry.name,
        .kind = entry.kind,
        .first = eager_first(entry),
        .last = entry.last,
        .line = entry.first,
        .signature = entry.signature,
        .label = if (entry.label.len > 0) entry.label else null,
        .parent = if (entry.parent.len > 0) entry.parent else null,
        .depth = entry.depth,
        .text = if (text) |body| (if (body.len > 0) body else null) else null,
    };
}

fn eager_first(entry: Entry) u32 {
    return entry.first - @min(entry.doc, entry.first -| 1);
}

fn items_of(arena: Allocator, entries: []const Entry) Allocator.Error![]const Item {
    const items = try arena.alloc(Item, entries.len);
    for (entries, items) |entry, *item| item.* = item_of(entry, null);
    return items;
}

/// One file's definitions as json=true gives them: a bare list with no paths.
fn file_items_json(arena: Allocator, entries: []const Entry) Allocator.Error![]const u8 {
    const items = try arena.alloc(Item, entries.len);
    for (entries, items) |entry, *item| {
        item.* = item_of(entry, null);
        item.path = null;
    }
    return to_json(arena, items);
}

fn to_json(
    arena: Allocator,
    // TODO: Outline and lookup shapes differ. Give each a named response type.
    value: anytype,
) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(
        arena,
        value,
        .{ .emit_null_optional_fields = false },
    ) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The read call asks for a definition form.
pub fn wanted(args: Args) bool {
    if (args.boolean("body") or args.get("kinds") != null) return true;
    if (args.boolean("skeleton") or args.boolean("callees") or args.boolean("callers"))
        return true;
    return args.get("symbol") != null or args.get(
        "symbols",
    ) != null or args.boolean("outline") or args.get("region") != null;
}

/// The definitions of `defs` (in line order) with their parents and depths.
pub fn entries_of(
    arena: Allocator,
    shown: []const u8,
    defs: []const Def,
    source: u32,
) Allocator.Error![]const Entry {
    const out = try arena.alloc(Entry, defs.len);
    var stack: [DEPTH_MAX]u32 = undefined;
    var depth: u32 = 0;
    for (defs, out, 0..) |d, *entry, index| {
        assert(depth <= stack.len);
        if (depth > 0) assert(stack[depth - 1] < index);
        while (depth > 0) {
            const top = defs[stack[depth - 1]];
            if (top.first <= d.first and d.last <= top.last) break;
            depth -= 1;
        }
        entry.* = .{
            .path = shown,
            .name = d.name,
            .parent = if (depth > 0) defs[stack[depth - 1]].name else "",
            .kind = d.kind,
            .first = d.first,
            .last = d.last,
            .depth = depth,
            .source = source,
            .doc = d.doc,
            .signature = d.signature,
            .label = d.label,
        };
        if (depth < DEPTH_MAX) {
            stack[depth] = @intCast(index);
            depth += 1;
        }
    }
    return out;
}

fn source_of(
    arena: Allocator,
    finder: Finder,
    full: []const u8,
    shown: []const u8,
    data: []const u8,
    index: u32,
    /// Signatures and labels too: a structured or eager answer shows them.
    metadata: bool,
) Allocator.Error!Source {
    // A file that no finder knows gets the line-based guesses of any language.
    const parsed = if (metadata)
        try finder.defs_with_metadata(arena, full, data)
    else
        try finder.defs(arena, full, data);
    const language = finder.language(full);
    // A finder that names languages: a file with none gets the line-based guesses, with the
    // comment lines above each as its doc, and not a per-syntax line finder.
    const guess = language == null and finder.vtable.language != null;
    const defs = if (guess) null else parsed;
    return .{
        .full = full,
        .shown = shown,
        .data = data,
        .lines = try line_finder.split_lines(arena, data),
        .entries = try entries_of(
            arena,
            shown,
            defs orelse try line_finder.guess_defs(arena, data),
            index,
        ),
        .language = language,
    };
}

fn write_qualified(w: *Writer, entry: Entry) Writer.Error!void {
    if (entry.parent.len > 0) try w.print("{s}.", .{entry.parent});
    try w.writeAll(entry.name);
}

/// `Parent.Name (kind) path:first-last`: one definition in a list.
fn write_entry(w: *Writer, entry: Entry) Writer.Error!void {
    try write_qualified(w, entry);
    try w.print(" ({t}) {s}:{d}-{d}", .{ entry.kind, entry.path, entry.first, entry.last });
}

/// `Parent.Name · path:first-last · N lines`, then ` + K doc lines` when it has a doc comment:
/// the line above a definition's lines.
fn write_head(w: *Writer, entry: Entry) Writer.Error!void {
    const count = entry.last - entry.first + 1;
    try write_qualified(w, entry);
    try w.print(
        " · {s}:{d}-{d} · {d} {s}",
        .{ entry.path, entry.first, entry.last, count, if (count == 1) "line" else "lines" },
    );
    if (entry.doc > 0)
        try w.print(" + {d} doc {s}", .{ entry.doc, if (entry.doc == 1) "line" else "lines" });
}

/// The declaration line of a definition, trimmed, without a last `{`.
pub fn signature(lines: []const []const u8, first: u32) []const u8 {
    if (first == 0 or first > lines.len) return "";
    var text = std.mem.trim(u8, lines[first - 1], " \t\r");
    if (std.mem.endsWith(u8, text, "{")) text = std.mem.trimEnd(u8, text[0 .. text.len - 1], " \t");
    return files.utf8_prefix(text, SIGNATURE_BYTES_MAX);
}

/// The innermost definition that holds `line`, or null. `with_doc`: its doc comment holds it too.
pub fn innermost(entries: []const Entry, line: u32, with_doc: bool) ?Entry {
    var found: ?Entry = null;
    for (entries) |entry| {
        const first = if (with_doc) entry.first - @min(entry.doc, entry.first) else entry.first;
        if (first > line or line > entry.last) continue;
        if (found) |f| {
            if (entry.first >= f.first and entry.last <= f.last) found = entry;
        } else found = entry;
    }
    return found;
}

fn bare_of(symbol: []const u8) []const u8 {
    const dot = std.mem.findScalarLast(u8, symbol, '.') orelse return symbol;
    if (dot + 1 >= symbol.len) return symbol;
    return symbol[dot + 1 ..];
}

const Found = struct {
    at: []const u32,
    /// No name equals the symbol: the names that hold it.
    partial: bool,
};

/// The passes of `find`, in order: the first one with a hit answers.
const FindPass = enum { exact, any_case, parent_exact, parent_any_case, heading };

/// The definitions named `symbol` ("Name", or "Parent.Name" when Name alone has none): exact,
/// else in any case, else by the heading text without inline Markdown. None: the names that
/// hold the name in any case (and whose parent holds the Parent), `partial` when some do.
fn find(arena: Allocator, all: []const Entry, symbol: []const u8) Allocator.Error!Found {
    var at: std.ArrayList(u32) = .empty;
    const dot = std.mem.findScalarLast(u8, symbol, '.');
    for (std.enums.values(FindPass)) |pass| {
        switch (pass) {
            .exact, .any_case => for (all, 0..) |entry, index| {
                if (same_name(entry.name, symbol, pass == .any_case))
                    try at.append(arena, @intCast(index));
            },
            .parent_exact, .parent_any_case => {
                const d = dot orelse continue;
                if (d == 0) continue;
                const fold = pass == .parent_any_case;
                for (all, 0..) |entry, index| {
                    if (!same_name(entry.name, symbol[d + 1 ..], fold)) continue;
                    if (!same_name(entry.parent, symbol[0..d], fold)) continue;
                    try at.append(arena, @intCast(index));
                }
            },
            .heading => {
                const query = try plain_name(arena, symbol);
                if (query.len > 0) for (all, 0..) |entry, index| {
                    if (std.ascii.eqlIgnoreCase(try plain_name(arena, entry.name), query))
                        try at.append(arena, @intCast(index));
                };
            },
        }
        if (at.items.len > 0) return .{ .at = at.items, .partial = false };
    }
    const name = try plain_name(arena, if (dot) |d| symbol[d + 1 ..] else symbol);
    const parent = if (dot) |d| symbol[0..d] else "";
    if (name.len == 0) return .{ .at = at.items, .partial = false };
    for (all, 0..) |entry, index| {
        const entry_name = try plain_name(arena, entry.name);
        if (std.ascii.findIgnoreCase(entry_name, name) == null) continue;
        if (parent.len > 0 and std.ascii.findIgnoreCase(entry.parent, parent) == null) continue;
        try at.append(arena, @intCast(index));
    }
    return .{ .at = at.items, .partial = at.items.len > 0 };
}

fn same_name(a: []const u8, b: []const u8, fold: bool) bool {
    return if (fold) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// Names close to `symbol` (its part after the last `.`, in any case), closest first: an edit
/// distance of at most 2 or a third of its length; one name that holds the other (3 bytes or
/// more) counts as distance 1.
fn nearest(arena: Allocator, all: []const Entry, symbol: []const u8) Allocator.Error![]const u32 {
    const dot = std.mem.findScalarLast(u8, symbol, '.');
    const query = try std.ascii.allocLowerString(arena, symbol[if (dot) |at| at + 1 else 0..]);
    const score_max = @max(2, @divFloor(query.len, 3));
    const Hit = struct {
        at: u32,
        score: usize,
        fn less(_: void, a: @This(), b: @This()) bool {
            return a.score < b.score;
        }
    };
    var hits: std.ArrayList(Hit) = .empty;
    for (all, 0..) |entry, index| {
        const name = try std.ascii.allocLowerString(arena, try plain_name(arena, entry.name));
        var score = name_distance(name, query);
        if (query.len >= 3) {
            const holds = std.mem.find(u8, name, query) != null or
                (name.len >= 3 and std.mem.find(u8, query, name) != null);
            if (holds) score = @min(score, 1);
        }
        if (score <= score_max) try hits.append(arena, .{ .at = @intCast(index), .score = score });
    }
    // A stable sort: equal distances keep the file order.
    std.mem.sort(Hit, hits.items, {}, Hit.less);
    const out = try arena.alloc(u32, @min(hits.items.len, NEAREST_MAX));
    for (out, hits.items[0..out.len]) |*at, hit| at.* = hit.at;
    return out;
}

/// Bytes of each name the nearest search compares.
const NEAREST_BYTES_MAX: usize = 64;

/// The edit distance of the first NEAREST_BYTES_MAX bytes of `a` and `b`.
pub fn name_distance(a_in: []const u8, b_in: []const u8) usize {
    const a = a_in[0..@min(a_in.len, NEAREST_BYTES_MAX)];
    const b = b_in[0..@min(b_in.len, NEAREST_BYTES_MAX)];
    var row: [NEAREST_BYTES_MAX + 1]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (1..a.len + 1) |i| {
        var diagonal = row[0];
        row[0] = i;
        for (1..b.len + 1) |j| {
            const up = row[j];
            const change: usize = if (a[i - 1] == b[j - 1]) 0 else 1;
            row[j] = @min(row[j] + 1, row[j - 1] + 1, diagonal + change);
            diagonal = up;
        }
    }
    return row[b.len];
}

/// A heading name without inline Markdown: `code`, [text](url), [text][ref], ![alt](src),
/// *em* and **strong** give their text, and a closing " ##" goes. Other names stay.
pub fn plain_name(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, name, "`*[") == null and !std.mem.endsWith(u8, name, "#"))
        return name;
    var out: std.ArrayList(u8) = try .initCapacity(arena, name.len);
    var index: usize = 0;
    while (index < name.len) : (index += 1) {
        const c = name[index];
        const next: u8 = if (index + 1 < name.len) name[index + 1] else 0;
        switch (c) {
            '`', '*', '[' => {},
            '!' => if (next != '[') out.appendAssumeCapacity(c),
            ']' => if (next == '(' or next == '[') {
                const close: u8 = if (next == '(') ')' else ']';
                if (std.mem.findScalar(u8, name[index + 1 ..], close)) |at| index += 1 + at;
            },
            else => out.appendAssumeCapacity(c),
        }
    }
    const spaces = " \t\r\n\x0b\x0c";
    var text = std.mem.trim(u8, out.items, spaces);
    const without_hashes = std.mem.trimEnd(u8, text, "#");
    const cut = without_hashes.len < text.len and without_hashes.len > 0;
    if (cut and without_hashes[without_hashes.len - 1] == ' ')
        text = std.mem.trim(u8, without_hashes, spaces);
    return text;
}

/// The names of `symbol=` and `symbols=` (an array, or one comma-separated string), trimmed,
/// without empty ones; null: more than NAMES_MAX.
fn names_of(arena: Allocator, args: Args) Allocator.Error!?[]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (args.string("symbol")) |symbol| {
        const trimmed = std.mem.trim(u8, symbol, " \t");
        if (trimmed.len > 0) try names.append(arena, trimmed);
    }
    if (args.get("symbols")) |value| {
        switch (value) {
            .array => |array| for (array.items) |item| switch (item) {
                .string => |text| try add_name(arena, &names, text),
                else => {},
            },
            .string => |text| {
                var parts = std.mem.splitScalar(u8, text, ',');
                while (parts.next()) |part| try add_name(arena, &names, part);
            },
            else => {},
        }
    }
    if (names.items.len > NAMES_MAX) return null;
    return names.items;
}

fn add_name(
    arena: Allocator,
    names: *std.ArrayList([]const u8),
    text: []const u8,
) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return;
    for (names.items) |name| {
        if (std.mem.eql(u8, name, trimmed)) return;
    }
    try names.append(arena, trimmed);
}

/// `json=true`: the text is the structured result's JSON (an eager mention reads it so).
pub fn read(
    arena: Allocator,
    context: *const files.Context,
    args: Args,
    structured: bool,
) Allocator.Error!Result {
    if (structured or !args.boolean("json"))
        return read_form(arena, context, args, structured, false, null);
    return read_json(arena, context, args, null);
}

/// A gated eager mention reads exact paths and shares one source budget with its prompt.
pub fn read_mention(
    arena: Allocator,
    context: *const files.Context,
    args: Args,
    source_left: *u32,
) Allocator.Error!Result {
    return read_json(arena, context, args, source_left);
}

fn read_json(
    arena: Allocator,
    context: *const files.Context,
    args: Args,
    source_left: ?*u32,
) Allocator.Error!Result {
    return read_form(arena, context, args, true, true, source_left);
}

/// `bare`: json=true, where a list of definitions is the details JSON itself.
fn read_form(
    arena: Allocator,
    context: *const files.Context,
    args: Args,
    structured: bool,
    bare: bool,
    source_left: ?*u32,
) Allocator.Error!Result {
    var support: ?OutlineSupport = null;
    var result = try read_answer(arena, context, args, structured, bare, source_left, &support);
    // A failure keeps its text: its details (an incomplete search) are not the JSON answer.
    if (bare and !result.failed and result.details_json.len > 0) {
        result.text = result.details_json;
        result.details_json = "";
    }
    const found = support orelse return result;
    return with_support(arena, result, found, structured, bare);
}

/// `support`: set when the file has no usable outline or its custom query is invalid.
fn read_answer(
    arena: Allocator,
    context: *const files.Context,
    args: Args,
    structured: bool,
    bare: bool,
    source_left: ?*u32,
    support: *?OutlineSupport,
) Allocator.Error!Result {
    var lines_state: line_finder.LineFinder = .{};
    const finder = context.finder orelse lines_state.finder();
    const asked = try names_of(arena, args);
    const full = try files.resolve(arena, context, args.string("path") orelse ".");
    const shown = try files.display_read(arena, context, full);
    const stat = Io.Dir.cwd().statFile(context.io, full, .{}) catch |err| {
        // An eager mention reads exact paths: it never widens a missing one.
        if (source_left == null) {
            const shape = shape_of(args, structured, false);
            if (try recover(arena, context, finder, args, full, asked, shape)) |found| return found;
        }
        return files.open_error(arena, context, "read", full, err);
    };
    const names = asked orelse return files.fail(
        arena,
        "read takes at most {d} symbols",
        .{NAMES_MAX},
    );
    // A folder that does not open reads as a file that does not open, as the reference's stat.
    if (stat.kind == .directory) files.open_check(context.io, full, .directory) catch |err|
        return files.open_error(arena, context, "read", full, err);
    const kind = stat.kind;
    const region = args.int("region");
    var unknown: ?[]const u8 = null;
    const selection = outline_kinds(args, &unknown) orelse return kinds_failure(arena, unknown);
    const shape = shape_of(args, structured, bare);
    const body = args.boolean("body");
    const bodies: KindSelection = if (body) selection else .{};
    if (bodies.count > 0 and (source_left != null or names.len > 0 or kind == .directory)) {
        return kind_union(
            arena,
            context,
            finder,
            full,
            names,
            bodies,
            structured,
            bare,
            source_left,
            kind == .directory,
        );
    }
    if (kind == .directory) {
        if (names.len > 0) return name_search(
            arena,
            context,
            finder,
            full,
            names,
            shape,
            source_left,
            bare,
        );
        if (body or region != null) return files.fail(arena, "{s} is a folder: body and region need a file; " ++
            "outline=true lists its files' definitions, symbol= searches it", .{shown});
        return folder_outline(arena, context, finder, full, selection.set, structured, bare);
    }
    const data = if (source_left) |left| switch (try read_source(arena, context, full, left)) {
        .bytes => |bytes| bytes,
        .failure => |failure| return failure,
    } else files.load(arena, context, full, files.FILE_BYTES_MAX) catch |err|
        return files.file_error(arena, shown, err);
    if (data.len > files.FILE_BYTES_MAX) return files.file_error(arena, shown, error.FileTooBig);
    if (try files.is_binary(arena, data))
        return files.fail(arena, "{s} is a binary file ({d} bytes)", .{ shown, data.len });
    // An outline shows the type of a member variable from its label.
    const outline_answer = names.len == 0 and !body and region == null;
    // A region answer and a skeleton show whole declarations, as the finder takes them with
    // metadata.
    const metadata = source_left != null or structured or outline_answer or region != null or
        shape.skeleton;
    const source = try source_of(arena, finder, full, shown, data, 0, metadata);
    if (TreeFinder.invalid_outline_fallback(finder, full)) |fallback| {
        support.* = .{
            .state = .invalid_custom_query,
            .fallback = fallback != .guesses,
            .hint = switch (fallback) {
                .guesses => "invalid custom outline query; only line-based guesses remain; " ++
                    "fix the local SCM; symbol absence is not established",
                .product => "invalid custom outline query; using the product outline; " ++
                    "fix the local SCM",
                .internal => try arena.print(
                    "invalid custom {s} outline query; using the internal outline; " ++
                        "fix the local SCM",
                    .{source.language orelse ""},
                ),
                .product_or_internal => "invalid custom outline query; " ++
                    "using the product/internal outline; fix the local SCM",
            },
        };
    } else if (source.language == null) support.* = try outline_support(arena, full);
    if (names.len > 0 or body) {
        const sources = try arena.dupe(Source, &.{source});
        const all_bodies = body and bodies.count == 0 and names.len == 0 and source_left == null;
        return answer(
            arena,
            context,
            finder,
            names,
            if (all_bodies) .{ .set = .full } else bodies,
            sources,
            source.entries,
            shown,
            shape,
            false,
        );
    }
    if (region) |line| return region_answer(arena, source, line, structured, bare);
    var outline = source;
    outline.entries = try keep_kinds(arena, source.entries, selection.set);
    return outline_file(arena, outline, structured, bare);
}

fn kinds_failure(arena: Allocator, unknown: ?[]const u8) Allocator.Error!Result {
    if (unknown) |word|
        return files.fail(arena, "unknown kind \"{s}\"; kinds: " ++ KIND_NAMES, .{word});
    return files.fail(
        arena,
        "read: kinds must name definition kinds, as in kinds=[\"function\",\"method\"]",
        .{},
    );
}

fn shape_of(args: Args, structured: bool, bare: bool) Shape {
    const single_symbol = args.string("symbol") != null and args.get("symbols") == null;
    return .{
        .callers = args.boolean("callers"),
        .callees = single_symbol and args.boolean("callees"),
        .skeleton = single_symbol and args.boolean("skeleton"),
        .structured = structured,
        .bare = bare,
        .bare_symbol = bare and single_symbol and !args.boolean("body"),
        .single_symbol = single_symbol,
    };
}

const EagerSource = union(enum) { bytes: []const u8, failure: Result };

fn read_source(
    arena: Allocator,
    context: *const files.Context,
    full: []const u8,
    left: *u32,
) Allocator.Error!EagerSource {
    if (left.* == 0) return .{ .failure = .{
        .text = "aggregate source-byte budget exhausted; source not supplied",
        .failed = true,
    } };
    const limit = @min(EAGER_FILE_BYTES_MAX, left.*);
    const data = files.load(arena, context, full, limit) catch |err| switch (err) {
        error.StreamTooLong => {
            left.* -|= limit + 1;
            return .{ .failure = try files.fail(
                arena,
                "large source {s} exceeds {d} byte read budget; source not supplied",
                .{ files.display(context, full), limit },
            ) };
        },
        else => return .{ .failure = try files.open_error(arena, context, "read", full, err) },
    };
    assert(data.len <= limit);
    left.* -= @intCast(data.len);
    return .{ .bytes = data };
}

// outline -------------------------------------------------------------------------------------

const KindSet = std.EnumSet(DefKind);
const OUTLINE_KINDS = kinds: {
    const tags = std.enums.values(DefKind);
    var pairs: [tags.len]struct { []const u8, DefKind } = undefined;
    for (tags, &pairs) |tag, *pair| pair.* = .{ @tagName(tag), tag };
    break :kinds std.StaticStringMap(DefKind).initComptime(pairs);
};

/// The other words a model writes for a kind. A function filter also takes procedures.
const KIND_ALIASES = std.StaticStringMap(DefKind).initComptime(.{
    .{ "proc", .function },       .{ "procs", .function },  .{ "procedure", .function },
    .{ "procedures", .function }, .{ "func", .function },   .{ "funcs", .function },
    .{ "fn", .function },         .{ "def", .function },    .{ "functions", .function },
    .{ "const", .constant },      .{ "consts", .constant }, .{ "methods", .method },
});

/// The kinds the error of an unknown kind names.
const KIND_NAMES = "class, constant, enum, function, interface, macro, method, module, " ++
    "section, struct, type, union, variable";

/// The kind a word names, in any case, as an alias or as a plural ("classes", "structs").
fn outline_kind(word: []const u8) ?DefKind {
    var buffer: [32]u8 = undefined;
    if (word.len > buffer.len) return null;
    const lower = std.ascii.lowerString(&buffer, word);
    if (KIND_ALIASES.get(lower)) |kind| return kind;
    if (OUTLINE_KINDS.get(lower)) |kind| return kind;
    if (std.mem.endsWith(u8, lower, "s")) {
        if (OUTLINE_KINDS.get(lower[0 .. lower.len - 1])) |kind| return kind;
    }
    if (std.mem.endsWith(u8, lower, "es")) {
        if (OUTLINE_KINDS.get(lower[0 .. lower.len - 2])) |kind| return kind;
    }
    return null;
}

const KindSelection = struct {
    set: KindSet = .empty,
    order: [std.enums.values(DefKind).len]DefKind = undefined,
    count: u32 = 0,

    fn insert(selection: *KindSelection, kind: DefKind) void {
        if (selection.set.contains(kind)) return;
        selection.set.insert(kind);
        selection.order[selection.count] = kind;
        selection.count += 1;
    }
};

/// The kinds of a read's `kinds` argument; null for a value that is not a word or a list of
/// words. An unknown word goes to `unknown`.
fn outline_kinds(args: Args, unknown: *?[]const u8) ?KindSelection {
    const v = args.get("kinds") orelse return .{};
    var kinds: KindSelection = .{};
    switch (v) {
        .string => |name| kinds.insert(outline_kind(name) orelse {
            unknown.* = name;
            return null;
        }),
        .array => |list| for (list.items) |item| {
            if (item != .string) return null;
            kinds.insert(outline_kind(item.string) orelse {
                unknown.* = item.string;
                return null;
            });
        },
        else => return null,
    }
    return kinds;
}

fn keep_kinds(
    arena: Allocator,
    entries: []const Entry,
    kinds: KindSet,
) Allocator.Error![]const Entry {
    if (kinds.count() == 0) return entries;
    var kept: std.ArrayList(Entry) = .empty;
    for (entries) |entry| {
        if (kind_wanted(kinds, entry.kind)) try kept.append(arena, entry);
    }
    return kept.items;
}

/// One row per definition in line order, each at the same indent: the parent of a nested one
/// is not shown.
fn write_rows(w: *Writer, entries: []const Entry, typed: bool) Writer.Error!void {
    for (entries) |entry| {
        try w.writeAll("  ");
        try w.print("{d}-{d},{t},", .{ entry.first, entry.last, entry.kind });
        try model_text.cell(w, entry.name);
        if (typed) {
            try w.writeByte(',');
            try model_text.raw(w, member_type(entry));
        }
        try w.writeByte('\n');
    }
}

/// The type of a member variable: its label (or signature) after the name ("x int"); else "".
fn member_type(entry: Entry) []const u8 {
    if (entry.kind != .variable or entry.parent.len == 0) return "";
    const text = if (entry.label.len > 0) entry.label else entry.signature;
    if (!std.mem.startsWith(u8, text, entry.name)) return "";
    const rest = text[entry.name.len..];
    if (!std.mem.startsWith(u8, rest, " ")) return "";
    return std.mem.trim(u8, rest, " \t\r\n");
}

/// The outline header names a type column when one row has a type.
fn any_typed(entries: []const Entry) bool {
    for (entries) |entry| {
        if (member_type(entry).len > 0) return true;
    }
    return false;
}

fn outline_fields(typed: bool) []const u8 {
    return if (typed) "{lines,kind,name,type:raw}" else "{lines,kind,name}";
}

fn outline_file(
    arena: Allocator,
    source: Source,
    structured: bool,
    bare: bool,
) Allocator.Error!Result {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_outline(w, source, source.lines.len) catch return error.OutOfMemory;
    if (bare) return .{
        .text = out.written(),
        .details_json = try file_items_json(arena, source.entries),
    };
    const details = if (structured) try to_json(
        arena,
        .{ .path = source.shown, .items = try items_of(arena, source.entries) },
    ) else "";
    return .{ .text = out.written(), .details_json = details };
}

/// A long source read without a range shows its outline when a grammar has definitions.
pub fn long_outline(
    arena: Allocator,
    finder: Finder,
    full: []const u8,
    shown: []const u8,
    data: []const u8,
) Allocator.Error!?Result {
    if (finder.language(full) == null) return null;
    const source = try source_of(arena, finder, full, shown, data, 0, true);
    if (source.entries.len == 0) return null;
    var out: Io.Writer.Allocating = .init(arena);
    out.writer.print(
        "[{s} is {d} KB, {d} lines: its outline; full=true reads it all, " ++
            "symbols=[...] the definitions, offset/limit a range]\n",
        .{ shown, @divFloor(data.len, 1024), source.lines.len },
    ) catch return error.OutOfMemory;
    write_outline(&out.writer, source, 0) catch return error.OutOfMemory;
    return .{ .text = out.written() };
}

fn write_outline(w: *Writer, source: Source, lines: usize) Writer.Error!void {
    const count = source.entries.len;
    try w.print("summary: {d} {s} in {s} (", .{ count, if (count == 1)
        "definition"
    else
        "definitions", source.shown });
    if (lines > 0) try w.print("{d} lines, ", .{lines});
    const typed = any_typed(source.entries);
    try w.print(
        "{s})\nshown: all\nsymbols[{d}]{s}:\n",
        .{ source.language orelse NO_GRAMMAR_LABEL, count, outline_fields(typed) },
    );
    try write_rows(w, source.entries, typed);
}

fn folder_outline(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    full: []const u8,
    kinds: KindSet,
    structured: bool,
    bare: bool,
) Allocator.Error!Result {
    const walked = try files.walk_matching(arena, context, full, "**/*");
    if (walked.failure) |failure| return failure;
    if (walked.unlisted) |unlisted| return files.unlisted_failure(arena, unlisted);
    const prefix = try files.walk_prefix(arena, context, full);
    var shown_files: std.ArrayList([]const Entry) = .empty;
    var all: std.ArrayList(Entry) = .empty;
    var bytes: usize = 0;
    // The code files read, and all the code files under the folder (more when a cap cut the list).
    var read_count: usize = 0;
    var code_total: usize = 0;
    // Find shows at most 5000 candidates. Sort those paths before the outline caps.
    const candidates = walked.files.items[0..@min(5000, walked.files.items.len)];
    std.mem.sort([]const u8, candidates, {}, less_path);
    for (candidates, 0..) |relative, index| {
        if (read_count >= OUTLINE_FILES_MAX or bytes > files.READ_TEXT_MAX) {
            code_total = read_count;
            for (candidates[index..]) |rest| {
                if (finder.knows(rest)) code_total += 1;
            }
            break;
        }
        var scratch_state: std.heap.ArenaAllocator = .init(arena);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const file_full = try std.fs.path.join(scratch, &.{ full, relative });
        const data = files.load(
            scratch,
            context,
            file_full,
            files.GREP_FILE_BYTES_MAX,
        ) catch continue;
        if (data.len > files.GREP_FILE_BYTES_MAX or files.has_nul(data)) continue;
        // The labels give the type column of member variables.
        const found = try finder.defs_with_metadata(scratch, file_full, data);
        const defs = found orelse continue;
        read_count += 1;
        if (defs.len == 0) continue;
        const shown = try std.mem.concat(arena, u8, &.{ prefix, relative });
        const entries = try keep_kinds(scratch, try entries_of(scratch, shown, defs, 0), kinds);
        if (entries.len == 0) continue;
        // The names live in `scratch`: keep copies.
        const kept = try arena.alloc(Entry, entries.len);
        for (entries, kept) |entry, *copy| {
            copy.* = entry;
            copy.name = try arena.dupe(u8, entry.name);
            copy.parent = try arena.dupe(u8, entry.parent);
            copy.signature = try arena.dupe(u8, entry.signature);
            copy.label = try arena.dupe(u8, entry.label);
            bytes += entry.name.len + 24;
        }
        bytes += shown.len + 24;
        try shown_files.append(arena, kept);
        try all.appendSlice(arena, kept);
    }
    const shown_dir = try files.display_read(arena, context, full);
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_folder_outline(
        w,
        shown_dir,
        shown_files.items,
        all.items.len,
        read_count,
        code_total,
    ) catch return error.OutOfMemory;
    if (bare) return .{ .text = out.written(), .details_json = try to_json(
        arena,
        try items_of(arena, all.items),
    ) };
    const details = if (structured) try to_json(arena, .{ .path = shown_dir, .items = try items_of(
        arena,
        all.items,
    ), .truncated = walked.truncated or code_total > read_count }) else "";
    return .{ .text = out.written(), .details_json = details };
}

/// `read_count`: the code files read; `code_total`: the code files under the folder when a cap
/// stopped the reads, else 0.
fn write_folder_outline(
    w: *Writer,
    shown_dir: []const u8,
    groups: []const []const Entry,
    total: usize,
    read_count: usize,
    code_total: usize,
) Writer.Error!void {
    try w.print("summary: {d} {s} in {d} {s} under {s}\n", .{
        total,     if (total == 1) "definition" else "definitions", groups.len,
        if (groups.len == 1)
            "file"
        else
            "files",
        shown_dir,
    });
    if (code_total > read_count) {
        try w.print(
            "shown: {d} of {d} code files (path= a subfolder or a file narrows)\n",
            .{ read_count, code_total },
        );
    } else try w.writeAll("shown: all\n");
    var typed = false;
    for (groups) |entries| typed = typed or any_typed(entries);
    for (groups, 0..) |entries, index| {
        try model_text.key(w, entries[0].path);
        try w.print("[{d}]", .{entries.len});
        if (index == 0) try w.writeAll(outline_fields(typed));
        try w.writeAll(":\n");
        try write_rows(w, entries, typed);
    }
}

// region --------------------------------------------------------------------------------------

fn region_answer(
    arena: Allocator,
    source: Source,
    line: i64,
    structured: bool,
    bare: bool,
) Allocator.Error!Result {
    const at: u32 = if (line < 1) 0 else @intCast(@min(line, std.math.maxInt(u32)));
    const found = innermost(source.entries, at, false);
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (found) |entry| {
        write_head(w, entry) catch return error.OutOfMemory;
        w.print("{s}\n  {s}", .{
            if (source.language == null) NO_GRAMMAR_NOTE else "",
            entry.signature,
        }) catch return error.OutOfMemory;
    } else if (source.language == null) {
        w.print(
            "{s}:{d} is outside the line-based guesses; absence is not established",
            .{ source.shown, at },
        ) catch return error.OutOfMemory;
    } else {
        w.print(
            "{s}:{d} is outside every definition ({d} in the file; outline=true lists them)",
            .{ source.shown, at, source.entries.len },
        ) catch return error.OutOfMemory;
    }
    var details: []const u8 = "";
    if (bare) {
        const entries: []const Entry = if (found) |entry|
            try arena.dupe(Entry, &.{entry})
        else
            &.{};
        details = try file_items_json(arena, entries);
    } else if (structured) {
        const items: []const Item = if (found) |entry|
            try arena.dupe(Item, &.{item_of(entry, null)})
        else
            &.{};
        details = try to_json(arena, .{ .path = source.shown, .items = items });
    }
    return .{ .text = out.written(), .details_json = details };
}

// symbols -------------------------------------------------------------------------------------

/// The files under `full` (a folder) that hold one of the names, each read by the finder.
fn name_search(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    full: []const u8,
    names: []const []const u8,
    shape: Shape,
    source_left: ?*u32,
    bare: bool,
) Allocator.Error!Result {
    var sources: std.ArrayList(Source) = .empty;
    var all: std.ArrayList(Entry) = .empty;
    var guessed: ?[]const u8 = null;
    const failure = try collect(
        arena,
        context,
        finder,
        full,
        names,
        shape,
        source_left,
        &sources,
        &all,
        &guessed,
    );
    if (failure) |why| return incomplete_search(arena, why);
    // Guesses do not establish absence: with no exact match the search is incomplete.
    if (guessed) |guess| {
        var found = false;
        for (names) |name| {
            const at = try find(arena, all.items, name);
            if (at.at.len > 0 and !at.partial) found = true;
        }
        if (!found) return incomplete_search(arena, guess);
    }
    const scope = try files.display_read(arena, context, full);
    var where: Io.Writer.Allocating = .init(arena);
    write_where(
        &where.writer,
        scope,
        sources.items.len,
        names,
    ) catch return error.OutOfMemory;
    var tree = shape;
    tree.tree = true;
    var result = try answer(
        arena,
        context,
        finder,
        names,
        .{},
        sources.items,
        all.items,
        where.written(),
        tree,
        false,
    );
    // The first file with definitions from line-based guesses gives the hint and the details.
    for (sources.items) |source| {
        if (source.language != null or source.entries.len == 0) continue;
        const support = try outline_support(arena, source.full);
        result = try with_support(arena, result, support, shape.structured, bare);
        break;
    }
    // The text notes the guesses; a JSON payload keeps its shape.
    if (guessed) |guess| {
        if (!bare and !result.failed and result.text.len > 0) result.text = try arena.print(
            "{s}\n(note: incomplete symbol search: {s}; other definitions may be missed)",
            .{ std.mem.trimEnd(u8, result.text, "\n"), guess },
        );
    }
    return result;
}

/// Files one kind union lists in a folder; a longer listing fails as truncated.
const UNION_LISTING_MAX: u32 = 1000;

const UNION_SCOPE_NOTE = "Installed structural definitions only; unrecognized/non-code files " ++
    "omitted. Directory listing respects normal ignore rules.";

/// body=true with kinds on a folder, with names or in an eager mention: one snapshot per file,
/// and the named definitions and the definitions of the kinds as one union in file order. Only
/// grammar definitions count: a scope that is not complete fails whole and supplies no source.
fn kind_union(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    full: []const u8,
    names: []const []const u8,
    bodies: KindSelection,
    structured: bool,
    bare: bool,
    source_left: ?*u32,
    folder: bool,
) Allocator.Error!Result {
    assert(bodies.count > 0);
    const scope = try files.display_read(arena, context, full);
    var paths: std.ArrayList([]const u8) = .empty;
    var omitted: u32 = 0;
    if (folder) {
        const walked = try files.walk_for(arena, context, full);
        if (walked.truncated or walked.files.items.len > UNION_LISTING_MAX) return files.fail(
            arena,
            "incomplete kind scope: file listing was truncated; narrow the directory; " ++
                "source not supplied",
            .{},
        );
        for (walked.files.items) |relative| {
            const file_full = try std.fs.path.join(arena, &.{ full, relative });
            if (finder.language(file_full) == null and hint_language(relative) == null) {
                omitted += 1;
                continue;
            }
            if (paths.items.len == OUTLINE_FILES_MAX) return files.fail(
                arena,
                "incomplete kind scope: more than {d} code files; narrow the directory; " ++
                    "source not supplied",
                .{OUTLINE_FILES_MAX},
            );
            try paths.append(arena, file_full);
        }
        std.mem.sort([]const u8, paths.items, {}, less_path);
    } else try paths.append(arena, full);
    assert(paths.items.len <= OUTLINE_FILES_MAX);

    // A read that is not an eager mention reads each file whole, with no shared budget.
    var unlimited: u32 = std.math.maxInt(u32);
    const left = source_left orelse &unlimited;
    var sources: std.ArrayList(Source) = .empty;
    var all: std.ArrayList(Entry) = .empty;
    for (paths.items) |file_full| {
        const shown = try files.display_read(arena, context, file_full);
        if (finder.language(file_full) == null) return files.fail(
            arena,
            "unavailable structural kind scope at {s}: {s}; source not supplied",
            .{ shown, try kind_scope_hint(arena, file_full) },
        );
        const data = switch (try read_source(arena, context, file_full, left)) {
            .bytes => |bytes| bytes,
            .failure => |failure| return files.fail(
                arena,
                "incomplete kind scope: {s}",
                .{failure.text},
            ),
        };
        if (files.has_nul(data))
            return files.fail(arena, "binary candidate {s}; source not supplied", .{shown});
        const defs = try finder.defs_with_metadata(arena, file_full, data) orelse
            return files.fail(
                arena,
                "unavailable structural definitions at {s}; line-based guesses are not kind " ++
                    "results; source not supplied",
                .{file_full},
            );
        const index: u32 = @intCast(sources.items.len);
        const source: Source = .{
            .full = file_full,
            .shown = shown,
            .data = data,
            .lines = try line_finder.split_lines(arena, data),
            .entries = try entries_of(arena, shown, defs, index),
            .language = finder.language(file_full),
        };
        try sources.append(arena, source);
        try all.appendSlice(arena, source.entries);
    }

    const selected = try arena.alloc(bool, all.items.len);
    @memset(selected, false);
    for (names) |name| {
        const found = try find(arena, all.items, name);
        if (found.at.len != 1 or found.partial) return files.fail(
            arena,
            "missing or ambiguous exact declaration \"{s}\" in kind union; source not supplied",
            .{name},
        );
        selected[found.at[0]] = true;
    }
    for (bodies.order[0..bodies.count]) |wanted_kind| {
        var one: KindSet = .empty;
        one.insert(wanted_kind);
        var present = false;
        for (all.items, selected) |entry, *pick| {
            if (kind_wanted(one, entry.kind)) {
                pick.* = true;
                present = true;
            }
        }
        if (!present) return files.fail(
            arena,
            "no structural definitions of kind \"{t}\" in bounded scope {s}; source not supplied",
            .{ wanted_kind, scope },
        );
    }
    var kept: std.ArrayList(Entry) = .empty;
    for (all.items, selected) |entry, pick| {
        if (pick) try kept.append(arena, entry);
    }
    const shape: Shape = .{
        .callers = false,
        .callees = false,
        .skeleton = false,
        .structured = structured or bare,
    };
    var result = try answer(
        arena,
        context,
        finder,
        &.{},
        .{ .set = .full },
        sources.items,
        kept.items,
        scope,
        shape,
        true,
    );
    if (bare and !result.failed and result.details_json.len > 0) {
        const object = result.details_json;
        assert(object[object.len - 1] == '}');
        const scope_json = std.json.Stringify.valueAlloc(arena, .{
            .code_files = paths.items.len,
            .omitted_unrecognized_files = omitted,
            .note = UNION_SCOPE_NOTE,
        }, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        result.details_json = try std.mem.concat(
            arena,
            u8,
            &.{ object[0 .. object.len - 1], ",\"scope\":", scope_json, "}" },
        );
    }
    return result;
}

fn less_path(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// A language that the kind-scope hint names when no outline gives the definitions: its grammar
/// id, whether its grammar (built in, or pinned for a download) comes with an outline query, and
/// the extensions and file names it reads. A built-in grammar with no outline query (bash, toml,
/// make) gets the same hint as a pinned one: no upstream outline, not a missing install.
const HintLanguage = struct {
    id: []const u8,
    outline: bool,
    extensions: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
};

const HINT_LANGUAGES = [_]HintLanguage{
    .{ .id = "bash", .outline = false, .extensions = &.{
        "sh", "bash", "zsh", "bashrc", "zshrc", "bats", "envrc", "profile",
    }, .names = &.{ "PKGBUILD", "APKBUILD" } },
    .{ .id = "toml", .outline = false, .extensions = &.{"toml"}, .names = &.{
        "Cargo.lock", "Pipfile", "uv.lock", "poetry.lock",
    } },
    .{ .id = "perl", .outline = false, .extensions = &.{ "pl", "pm", "t" } },
    .{ .id = "gitignore", .outline = false, .names = &.{
        ".gitignore", ".dockerignore",   ".containerignore", ".cursorignore",
        ".npmignore", ".prettierignore", ".eslintignore",
    } },
    .{ .id = "gitattributes", .outline = false, .names = &.{".gitattributes"} },
    .{ .id = "gitconfig", .outline = false, .names = &.{
        ".gitconfig", ".gitmodules", "config.worktree",
    } },
    .{ .id = "html", .outline = true, .extensions = &.{ "html", "htm", "shtml" } },
    .{ .id = "java", .outline = true, .extensions = &.{"java"} },
    .{ .id = "php", .outline = true, .extensions = &.{ "php", "phtml", "phpt" } },
    .{ .id = "ruby", .outline = true, .extensions = &.{
        "rb", "rbi", "rake", "ru", "thor", "gemspec", "jbuilder", "rabl", "rxml", "builder",
    }, .names = &.{
        "Gemfile",   "Guardfile",   "Rakefile",   "Capfile",  "Steepfile", "Podfile",
        "Brewfile",  "Vagrantfile", "Puppetfile", "Fastfile", "Appfile",   "Matchfile",
        "Berksfile", "Thorfile",    "Dangerfile", ".irbrc",   ".pryrc",    ".simplecov",
    } },
    .{ .id = "csharp", .outline = true, .extensions = &.{"cs"} },
    .{ .id = "kotlin", .outline = true, .extensions = &.{ "kt", "kts" } },
    .{ .id = "swift", .outline = true, .extensions = &.{ "swift", "swiftinterface" } },
    .{ .id = "zig", .outline = true, .extensions = &.{ "zig", "zon" } },
    .{ .id = "go", .outline = true, .extensions = &.{"go"} },
    .{ .id = "rust", .outline = true, .extensions = &.{"rs"} },
    .{ .id = "cpp", .outline = true, .extensions = &.{
        "cpp", "cc", "cxx", "c++", "hpp", "hh", "hxx", "h++", "ipp", "tpp", "inl",
    } },
    .{ .id = "css", .outline = true, .extensions = &.{"css"} },
    .{ .id = "yaml", .outline = true, .extensions = &.{ "yml", "yaml" } },
    .{ .id = "dockerfile", .outline = false, .names = &.{ "Dockerfile", "Containerfile" } },
    .{ .id = "make", .outline = false, .extensions = &.{ "mk", "mak" }, .names = &.{
        "Makefile", "makefile", "GNUmakefile",
    } },
    .{ .id = "sql", .outline = false, .extensions = &.{"sql"} },
    .{ .id = "nix", .outline = false, .extensions = &.{"nix"} },
    .{ .id = "elixir", .outline = false, .extensions = &.{ "ex", "exs" } },
    .{ .id = "haskell", .outline = false, .extensions = &.{ "hs", "lhs" } },
    .{ .id = "scala", .outline = false, .extensions = &.{ "scala", "sbt", "sc" } },
};

/// The hint language of a path: by its file name, or by its extension in any case.
fn hint_language(path: []const u8) ?HintLanguage {
    const base = std.fs.path.basename(path);
    const dot = std.mem.findScalarLast(u8, base, '.');
    const extension = if (dot) |at| base[at + 1 ..] else "";
    for (HINT_LANGUAGES) |language| {
        for (language.names) |name| {
            if (std.mem.eql(u8, name, base)) return language;
        }
        if (extension.len == 0) continue;
        for (language.extensions) |known| {
            if (std.ascii.eqlIgnoreCase(known, extension)) return language;
        }
    }
    return null;
}

/// Why no grammar gives the definitions of a file: a pinned grammar with an outline that is not
/// installed, a built-in or pinned grammar with no outline, or no grammar.
const OutlineState = enum {
    missing_install,
    no_upstream_outline,
    invalid_custom_query,
    unavailable,
};
const OutlineSupport = struct { state: OutlineState, hint: []const u8, fallback: bool = false };

fn outline_support(arena: Allocator, path: []const u8) Allocator.Error!OutlineSupport {
    const language = hint_language(path) orelse return .{
        .state = .unavailable,
        .hint = "no usable outline for this file; use LSP or text search; line-based guesses " ++
            "do not establish symbol absence",
    };
    if (language.outline) return .{ .state = .missing_install, .hint = try arena.print(
        "{s} grammar is not installed; fix: ask the user to press Install for {s} on the " ++
            "grammar notice above the composer; line-based guesses do not establish symbol absence",
        .{ language.id, language.id },
    ) };
    return .{ .state = .no_upstream_outline, .hint = try arena.print(
        "{s} has no pinned upstream outline; use LSP or text search; line-based guesses do not " ++
            "establish symbol absence",
        .{language.id},
    ) };
}

fn kind_scope_hint(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return (try outline_support(arena, path)).hint;
}

/// A file read over line-based guesses: a hint line after the text (json=true keeps its
/// list), and the outline state as the details. A structured read keeps its data shape.
fn with_support(
    arena: Allocator,
    result: Result,
    support: OutlineSupport,
    structured: bool,
    bare: bool,
) Allocator.Error!Result {
    var out = result;
    if (!bare) out.text = try arena.print("{s}\nhint: {s}\n", .{ result.text, support.hint });
    if (structured and !bare) return out;
    const Details = struct {
        outline: struct { state: OutlineState, fallback: bool, hint: []const u8 },
    };
    out.details_json = try to_json(arena, Details{ .outline = .{
        .state = support.state,
        .fallback = support.fallback,
        .hint = support.hint,
    } });
    return out;
}

/// The files under `full` that hold one of `names`, appended to `sources` and their definitions
/// to `all`. A result: the search is incomplete. A candidate with only line-based guesses sets
/// `guessed` once and the search goes on; with no `guessed` it ends the search.
fn collect(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    full: []const u8,
    names: []const []const u8,
    shape: Shape,
    source_left: ?*u32,
    sources: *std.ArrayList(Source),
    all: *std.ArrayList(Entry),
    guessed: ?*?[]const u8,
) Allocator.Error!?[]const u8 {
    const walked = try files.walk_for(arena, context, full);
    // A folder the walk cannot open, or a file it cannot read, would hide its definitions.
    if (walked.unlisted) |unlisted| return (try files.unlisted_failure(arena, unlisted)).text;
    const prefix = try files.walk_prefix(arena, context, full);
    // Discovery first, as a grep for each name: the files with a line that holds a name, in
    // any case. The match count is checked before the candidate count.
    const Candidate = struct { relative: []const u8, data: []const u8 };
    var candidates: std.ArrayList(Candidate) = .empty;
    var over_candidates = false;
    const line_counts = try arena.alloc(u32, names.len);
    @memset(line_counts, 0);
    for (walked.files.items) |relative| {
        var scratch_state: std.heap.ArenaAllocator = .init(arena);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const file_full = try std.fs.path.join(arena, &.{ full, relative });
        // Discovery nominates paths only. The bounded read supplies the eager snapshot.
        const loaded = files.load(scratch, context, file_full, files.GREP_FILE_BYTES_MAX);
        const probe = loaded catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => continue,
            else => |cause| {
                if (context.library_root != null or files.is_link(context.io, file_full)) continue;
                return try arena.print(
                    "cannot read {s}: {s}",
                    .{ file_full, missing_path.word(cause) },
                );
            },
        };
        if (source_left == null and
            (probe.len > files.GREP_FILE_BYTES_MAX or files.has_nul(probe))) continue;
        if (!holds_any(probe, names)) continue;
        for (names, line_counts) |name, *count| {
            count.* += matching_lines(probe, bare_of(name));
            if (count.* > MATCHING_LINES_MAX) return "incomplete candidate search: " ++
                "matching-line limit reached; narrow the path or symbols";
        }
        if (candidates.items.len == CANDIDATES_MAX) over_candidates = true;
        if (over_candidates) continue;
        try candidates.append(arena, .{
            .relative = relative,
            .data = if (source_left == null) try arena.dupe(u8, probe) else "",
        });
    }
    if (over_candidates) return try arena.print(
        "incomplete search: more than {d} candidate files; narrow the path or symbols",
        .{CANDIDATES_MAX},
    );
    for (candidates.items) |candidate| {
        const relative = candidate.relative;
        const file_full = try std.fs.path.join(arena, &.{ full, relative });
        const shown = try std.mem.concat(arena, u8, &.{ prefix, relative });
        const data = if (source_left) |left| switch (try read_source(arena, context, file_full, left)) {
            .bytes => |bytes| data: {
                if (files.has_nul(bytes))
                    return try arena.print("binary candidate {s}; source not supplied", .{shown});
                break :data bytes;
            },
            .failure => |failure| return try arena.print(
                "cannot read candidate {s}: {s}",
                .{ shown, failure.text },
            ),
        } else candidate.data;
        const source = try source_of(
            arena,
            finder,
            file_full,
            shown,
            data,
            @intCast(sources.items.len),
            source_left != null or shape.structured or shape.skeleton,
        );
        if (source.language == null) {
            const guess = try arena.print("candidate {s} has only line-based guesses; symbol " ++
                "absence is not established; {s}", .{ shown, try kind_scope_hint(arena, shown) });
            const first = guessed orelse return guess;
            if (first.* == null) first.* = guess;
        }
        try sources.append(arena, source);
        try all.appendSlice(arena, source.entries);
    }
    return null;
}

// missing-file recovery -----------------------------------------------------------------------

/// The parents a missing path climbs to find a folder that exists.
const PATH_DEPTH_MAX = 256;

/// A missing file with symbols names what to find, not a file to open. Search the nearest
/// folder that exists, then the project, each only for the names not found yet; the answer
/// names the real files. Null: no recovery (no names, or the path leaves the project).
fn recover(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    args: Args,
    full: []const u8,
    asked: ?[]const []const u8,
    shape: Shape,
) Allocator.Error!?Result {
    if (asked) |names| {
        if (names.len == 0) return null;
    }
    const dirs = (try missing_dirs(arena, context, full)) orelse return null;
    assert(dirs.len >= 1 and dirs.len <= 2);
    const path = args.string("path") orelse "";
    const names = asked orelse &.{};
    if (asked == null or names.len > LIST_MAX) return try files.fail(
        arena,
        "{s} does not exist; recovery accepts at most {d} symbols per call",
        .{ path, LIST_MAX },
    );
    var unknown: ?[]const u8 = null;
    if (outline_kinds(args, &unknown) == null) return try kinds_failure(arena, unknown);

    var sources: std.ArrayList(Source) = .empty;
    var all: std.ArrayList(Entry) = .empty;
    var picks: std.ArrayList(Pick) = .empty;
    var many: std.ArrayList(Miss) = .empty;
    var searched: std.ArrayList([]const u8) = .empty;
    var pending = names;
    for (dirs) |dir| {
        if (cancelled(context)) return try recovery_cancelled(arena, path);
        const shown = try files.display_read(arena, context, dir);
        if (try scope_refusal(arena, context, dir)) |why| return try files.fail(
            arena,
            "{s} does not exist; recovery search in {s} blocked: {s}",
            .{ path, shown, why },
        );
        try searched.append(arena, shown);
        const start = all.items.len;
        const failure = try collect(
            arena,
            context,
            finder,
            dir,
            pending,
            shape,
            null,
            &sources,
            &all,
            null,
        );
        if (failure) |why| return try files.fail(
            arena,
            "{s} does not exist; recovery search failed: {s}",
            .{ path, why },
        );
        const scope = all.items[start..];
        var next: std.ArrayList([]const u8) = .empty;
        for (pending) |name| {
            const found = try find(arena, scope, name);
            if (found.partial or found.at.len == 0) {
                try next.append(arena, name);
            } else if (found.at.len == 1) {
                const entry = scope[found.at[0]];
                if (!has_pick(picks.items, entry))
                    try picks.append(arena, .{ .entry = entry, .asked = "" });
            } else {
                const near = try arena.alloc(u32, @min(found.at.len, LIST_MAX));
                for (near, found.at[0..near.len]) |*at, index| at.* = @intCast(start + index);
                try many.append(arena, .{
                    .name = name,
                    .near = near,
                    .total = found.at.len,
                    .partial = false,
                });
            }
        }
        pending = next.items;
        if (pending.len == 0) break;
    }
    if (cancelled(context)) return try recovery_cancelled(arena, path);
    const joined = try std.mem.join(arena, " then ", searched.items);
    const missing = try arena.alloc(Miss, pending.len);
    for (pending, missing) |name, *miss|
        miss.* = .{ .name = name, .near = &.{}, .total = 0, .partial = false };
    const shaped = args.boolean("skeleton") or args.boolean("callees") or args.boolean("callers");
    const one = names.len == 1 and picks.items.len == 1;
    var result = if (one and !args.boolean("json") and shaped) shaped: {
        // The callers search covers the working folder, also when the definition is in a
        // smaller folder.
        if (args.boolean("callers")) {
            if (try scope_refusal(arena, context, context.root)) |why| return try files.fail(
                arena,
                "{s} does not exist; recovery callers search blocked: {s}",
                .{ path, why },
            );
        }
        // The shapes read the one file that holds the definition, as a read of that file does.
        const entry = picks.items[0].entry;
        const source = sources.items[entry.source];
        const qualified = if (entry.parent.len > 0)
            try std.mem.concat(arena, u8, &.{ entry.parent, ".", entry.name })
        else
            entry.name;
        break :shaped try answer(
            arena,
            context,
            finder,
            &.{qualified},
            .{},
            sources.items,
            source.entries,
            source.shown,
            shape,
            false,
        );
    } else try recovered_answer(
        arena,
        sources.items,
        all.items,
        picks.items,
        many.items,
        missing,
        try arena.print("recovery search under {s}", .{joined}),
        shape.structured,
    );
    // A cancelled search does not establish absence.
    if (cancelled(context)) return try recovery_cancelled(arena, path);
    if (result.details_json.len > 0) {
        const recovery = std.json.Stringify.valueAlloc(arena, .{
            .missing_path = path,
            .searched = searched.items,
            .file_limit = CANDIDATES_MAX,
        }, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        const object = result.details_json;
        assert(object[object.len - 1] == '}');
        result.details_json = try std.mem.concat(
            arena,
            u8,
            &.{ object[0 .. object.len - 1], ",\"recovery\":", recovery, "}" },
        );
    }
    if (!args.boolean("json")) result.text = try arena.print(
        "Requested file {s} does not exist; searched {s} for its symbols (up to {d} candidate " ++
            "files per scope).\n{s}",
        .{ path, joined, CANDIDATES_MAX, result.text },
    );
    return result;
}

fn cancelled(context: *const files.Context) bool {
    const flag = context.stop orelse return false;
    return flag.load(.acquire);
}

fn recovery_cancelled(arena: Allocator, path: []const u8) Allocator.Error!Result {
    return files.fail(arena, "missing-file recovery cancelled for {s}", .{path});
}

/// The read scope's reason to refuse a search of `dir`; null: allowed, or no scope.
fn scope_refusal(
    arena: Allocator,
    context: *const files.Context,
    dir: []const u8,
) Allocator.Error!?[]const u8 {
    const scope = context.read_scope orelse return null;
    const why = try scope.check(scope.context, arena, dir);
    return if (why.len > 0) why else null;
}

fn recovered_answer(
    arena: Allocator,
    sources: []const Source,
    all: []const Entry,
    picks: []const Pick,
    many: []const Miss,
    missing: []const Miss,
    where: []const u8,
    structured: bool,
) Allocator.Error!Result {
    if (structured) return answer_json(arena, sources, all, picks, many, missing, null);
    var out: Io.Writer.Allocating = .init(arena);
    write_answer(&out.writer, sources, all, picks, many, missing, where, false, true) catch
        return error.OutOfMemory;
    const failed = picks.len == 0 and many.len == 0;
    const text = out.written();
    return .{ .text = if (failed) std.mem.trimEnd(u8, text, "\n") else text, .failed = failed };
}

/// The folders a missing path's symbols are searched in: its nearest folder that exists, then
/// the project root (the git root above the working folder, else that folder). Null: the path
/// exists or cannot be checked, or that folder is not a folder or lies outside the project.
fn missing_dirs(
    arena: Allocator,
    context: *const files.Context,
    full: []const u8,
) Allocator.Error!?[]const []const u8 {
    if (context.library_root != null) return null;
    if (!std.fs.path.isAbsolute(full)) return null;
    const io = context.io;
    const cwd = Io.Dir.cwd();
    if (cwd.statFile(io, full, .{})) |_| return null else |err| switch (err) {
        error.FileNotFound => {},
        else => return null,
    }
    const real_root = cwd.realPathFileAlloc(io, context.root, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const root = try project_root(arena, io, real_root);
    var dir = full;
    const kind = for (0..PATH_DEPTH_MAX) |_| {
        dir = std.fs.path.dirname(dir) orelse return null;
        if (cwd.statFile(io, dir, .{})) |stat| break stat.kind else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return null,
        }
    } else return null;
    if (kind != .directory) return null;
    const real_dir = cwd.realPathFileAlloc(io, dir, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (std.mem.eql(u8, real_dir, root)) return try arena.dupe([]const u8, &.{root});
    const inside = real_dir.len > root.len and std.mem.startsWith(u8, real_dir, root) and
        std.fs.path.isSep(real_dir[root.len]);
    if (!inside) return null;
    return try arena.dupe([]const u8, &.{ real_dir, root });
}

/// The folder above `dir` (or `dir`) that holds `.git`; `dir` when none does.
fn project_root(arena: Allocator, io: Io, dir: []const u8) Allocator.Error![]const u8 {
    var at = dir;
    for (0..PATH_DEPTH_MAX) |_| {
        const git = try std.fs.path.join(arena, &.{ at, ".git" });
        // Any entry named .git marks the root: a folder, or the file of a worktree.
        if (Io.Dir.cwd().statFile(io, git, .{})) |_| return at else |err| switch (err) {
            else => {},
        }
        at = std.fs.path.dirname(at) orelse break;
    }
    return dir;
}

fn incomplete_search(arena: Allocator, why: []const u8) Allocator.Error!Result {
    var result = try files.fail(arena, "incomplete symbol search: {s}; absence is not " ++
        "established; narrow the path or use LSP/text search", .{why});
    // The keys in the order of the reference wire item (it sorts them), so a direct call's
    // item shows the same bytes.
    const Details = struct { hint: []const u8, incomplete: bool };
    result.details_json = try to_json(arena, Details{ .hint = result.text, .incomplete = true });
    result.wire_details = result.details_json;
    return result;
}

/// The lines one name's candidate search counts at most, as grep's line limit; more: the
/// search is incomplete.
const MATCHING_LINES_MAX: u32 = 5000;

/// A name, in any case, is in `data` (grep's literal, case-blind candidate search).
fn holds_any(data: []const u8, names: []const []const u8) bool {
    for (names) |name| {
        if (std.ascii.findIgnoreCase(data, bare_of(name)) != null) return true;
    }
    return false;
}

/// The lines of `data` that hold `name` in any case.
fn matching_lines(data: []const u8, name: []const u8) u32 {
    assert(name.len > 0);
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.ascii.findIgnoreCase(line, name) != null) count += 1;
    }
    return count;
}

fn write_where(
    w: *Writer,
    shown_dir: []const u8,
    count: usize,
    names: []const []const u8,
) Writer.Error!void {
    if (count == 0) {
        try w.print("{s} (no file holds ", .{shown_dir});
    } else try w.print("the {d} {s} under {s} that hold ", .{ count, if (count == 1)
        "file"
    else
        "files", shown_dir });
    for (names, 0..) |name, index| {
        if (index > 0) try w.writeAll(" or ");
        try w.print("\"{s}\"", .{bare_of(name)});
    }
    if (count == 0) try w.writeByte(')');
}

const Pick = struct {
    entry: Entry,
    /// The name asked when it matched only in part; "" exact.
    asked: []const u8,
};

const Miss = struct {
    name: []const u8,
    /// ambiguous: the matches (at most LIST_MAX); missing: the nearest names.
    near: []const u32,
    total: usize,
    partial: bool,
};

const Shape = struct {
    callers: bool,
    callees: bool,
    skeleton: bool,
    structured: bool,
    /// json=true: the answer is the JSON text.
    bare: bool = false,
    /// json=true with one symbol: its matches as a bare list, or the text failure.
    bare_symbol: bool = false,
    /// symbol= with no symbols=: a miss in a file guessed by lines is one line.
    single_symbol: bool = false,
    /// The sources are a folder's candidates: a missing name never reads as a guess miss.
    tree: bool = false,
};

fn answer(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    names: []const []const u8,
    bodies: KindSelection,
    sources: []const Source,
    all: []const Entry,
    where: []const u8,
    shape: Shape,
    /// A body inside another picked body is listed too (a kind union).
    keep_nested: bool,
) Allocator.Error!Result {
    var picks: std.ArrayList(Pick) = .empty;
    var many: std.ArrayList(Miss) = .empty;
    var missing: std.ArrayList(Miss) = .empty;
    for (names) |name| {
        const found = try find(arena, all, name);
        switch (found.at.len) {
            0 => try missing.append(arena, .{ .name = name, .near = try nearest(
                arena,
                all,
                name,
            ), .total = all.len, .partial = false }),
            1 => {
                const entry = all[found.at[0]];
                if (has_pick(picks.items, entry)) continue;
                try picks.append(arena, .{ .entry = entry, .asked = if (found.partial)
                    name
                else
                    "" });
            },
            else => try many.append(arena, .{ .name = name, .near = found.at[0..@min(
                found.at.len,
                LIST_MAX,
            )], .total = found.at.len, .partial = found.partial }),
        }
    }
    const named = picks.items.len;
    var last_body: ?Entry = null;
    for (all) |entry| {
        if (!kind_wanted(bodies.set, entry.kind)) continue;
        if (has_pick(picks.items, entry)) continue;
        if (!keep_nested and names.len == 0) {
            if (last_body) |parent| {
                if (entry.source == parent.source and entry.first >= parent.first and
                    entry.last <= parent.last) continue;
            }
        }
        try picks.append(arena, .{ .entry = entry, .asked = "" });
        last_body = entry;
    }
    const kinds_only = !keep_nested and names.len == 0 and bodies.count > 0;
    if (kinds_only and picks.items.len == 0 and !shape.structured and sources.len == 1) {
        var kinds: Io.Writer.Allocating = .init(arena);
        for (bodies.order[0..bodies.count], 0..) |kind, index| {
            if (index > 0) kinds.writer.writeAll(", ") catch return error.OutOfMemory;
            kinds.writer.writeAll(@tagName(kind)) catch return error.OutOfMemory;
        }
        if (sources[0].language == null) return .{ .text = try arena.print(
            "{s}: no line-based guess of kind {s}; absence is not established",
            .{ where, kinds.written() },
        ) };
        return .{ .text = try arena.print(
            "{s}: no definition of kind {s} ({d} definitions; outline=true lists them)",
            .{ where, kinds.written(), all.len },
        ) };
    }
    const caller_list: ?Callers = if (shape.callers and picks.items.len == 1)
        try find_callers(arena, context, finder, picks.items[0].entry.name)
    else
        null;
    if (caller_list != null) assert(picks.items.len == 1);
    assert(named + many.items.len + missing.items.len <= names.len);
    const guessed = !shape.tree and guessed_only(sources);
    if (shape.single_symbol and guessed and missing.items.len == 1 and names.len == 1) {
        return files.fail(arena, "symbol \"{s}\" not resolved by line-based guesses in {s}; " ++
            "absence is not established; use LSP or text search", .{ names[0], where });
    }
    if (shape.bare_symbol and names.len == 1) {
        const found = try find(arena, all, names[0]);
        if (found.at.len > 0) return .{
            .text = "",
            .details_json = try to_json(arena, try picked(arena, all, found.at)),
        };
    } else if (shape.structured) {
        var result = try answer_json(
            arena,
            sources,
            all,
            picks.items,
            many.items,
            missing.items,
            caller_list,
        );
        // json=true answers with the JSON also when no name was found (reference
        // src/harness/read_tags.odin:582 tags_out).
        if (shape.bare) result.failed = false;
        return result;
    }

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (shape.skeleton and names.len == 1 and picks.items.len == 1) {
        const entry = picks.items[0].entry;
        write_skeleton(w, sources[entry.source], entry) catch return error.OutOfMemory;
    } else {
        write_answer(
            w,
            sources,
            all,
            picks.items,
            many.items,
            missing.items,
            where,
            guessed,
            !shape.tree,
        ) catch return error.OutOfMemory;
    }
    if (shape.callees and names.len == 1 and picks.items.len == 1) {
        const entry = picks.items[0].entry;
        try write_callees(w, arena, finder, sources[entry.source], entry);
    }
    if (caller_list) |found|
        write_callers(w, found, picks.items[0].entry.name) catch return error.OutOfMemory;
    const failed = picks.items.len == 0 and many.items.len == 0;
    const text = out.written();
    return .{ .text = if (failed) std.mem.trimEnd(u8, text, "\n") else text, .failed = failed };
}

const Callee = struct {
    call: u32,
    definition: u32,

    fn before(_: void, first: Callee, second: Callee) bool {
        if (first.call != second.call) return first.call < second.call;
        return first.definition < second.definition;
    }
};

fn write_callees(
    w: *Writer,
    arena: Allocator,
    finder: Finder,
    source: Source,
    entry: Entry,
) Allocator.Error!void {
    const calls = try finder.calls(arena, source.full, source.data) orelse {
        w.writeAll("callees unavailable: outline queries do not provide call references; " ++
            "use a configured LSP for semantic navigation\n") catch return error.OutOfMemory;
        return;
    };
    var first_call: std.StringHashMapUnmanaged(u32) = .empty;
    for (calls, 0..) |call, index| {
        if (call.line < entry.first or call.line > entry.last) continue;
        const at = try first_call.getOrPut(arena, call.name);
        if (!at.found_existing) at.value_ptr.* = @intCast(index);
    }
    var callees: std.ArrayList(Callee) = .empty;
    for (source.entries, 0..) |candidate, index| {
        const call = first_call.get(candidate.name) orelse continue;
        if (candidate.first == entry.first and std.mem.eql(u8, candidate.name, entry.name)) continue;
        try callees.append(arena, .{ .call = call, .definition = @intCast(index) });
    }
    if (callees.items.len == 0) {
        w.print("calls no definition of {s}\n", .{entry.name}) catch return error.OutOfMemory;
        return;
    }
    std.mem.sort(Callee, callees.items, {}, Callee.before);
    w.print("calls in {s} ({d}; symbols=[...] reads their bodies):\n", .{
        source.shown,
        callees.items.len,
    }) catch return error.OutOfMemory;
    for (callees.items) |callee| {
        const definition = source.entries[callee.definition];
        w.print("  {d}-{d}  {s}", .{
            definition.first,
            definition.last,
            signature(source.lines, definition.first),
        }) catch return error.OutOfMemory;
        if (definition.parent.len > 0) {
            w.print("  (in {s})", .{definition.parent}) catch return error.OutOfMemory;
        }
        w.writeByte('\n') catch return error.OutOfMemory;
    }
}

const SKELETON_LINES_MAX = 400;

/// Keep the definition's own lines; show each direct child's declaration instead of its body.
fn write_skeleton(w: *Writer, source: Source, entry: Entry) Writer.Error!void {
    try write_head(w, entry);
    if (source.language == null) try w.writeAll(NO_GRAMMAR_NOTE);
    try w.writeAll(" [skeleton: children by declaration, bodies elided]\n");
    const last: u32 = @intCast(@min(entry.last, source.lines.len));
    var line = entry.first - @min(entry.doc, entry.first -| 1);
    var remaining: u32 = SKELETON_LINES_MAX;
    var has_child = false;
    for (source.entries) |child| {
        if (child.first <= entry.first) continue;
        if (child.first > last) break;
        if (child.depth != entry.depth + 1 or !std.mem.eql(u8, child.parent, entry.name)) continue;
        has_child = true;
        const first = child.first - @min(child.doc, child.first -| 1);
        while (line < first and remaining > 0) : (line += 1) {
            try skeleton_line(w, source, line);
            remaining -= 1;
        }
        if (remaining == 0) return w.print("… cut at {d} lines\n", .{SKELETON_LINES_MAX});
        const raw = source.lines[child.first - 1];
        const indent = raw[0 .. raw.len - std.mem.trimStart(u8, raw, " \t").len];
        try w.print("{d:>6}\t{s}{s}", .{
            child.first,
            files.utf8_prefix(indent, files.LINE_BYTES_MAX),
            child.signature,
        });
        if (child.last > child.first) {
            try w.writeAll("  … ");
            try skeleton_range(w, child.first + 1, child.last);
        }
        try w.writeByte('\n');
        remaining -= 1;
        line = @max(line, child.last + 1);
    }
    const end = if (has_child) last else @min(entry.first, last);
    while (line <= end and remaining > 0) : (line += 1) {
        try skeleton_line(w, source, line);
        remaining -= 1;
    }
    if (line <= end) try w.print("… cut at {d} lines\n", .{SKELETON_LINES_MAX});
    if (!has_child and last > entry.first) {
        try w.writeAll("\t… body elided (");
        try skeleton_range(w, entry.first + 1, last);
        try w.writeAll(")\n");
    }
}

fn skeleton_line(w: *Writer, source: Source, line: u32) Writer.Error!void {
    assert(line > 0);
    assert(line <= source.lines.len);
    const line_text = source.lines[line - 1];
    try w.print("{d:>6}\t{s}\n", .{ line, files.utf8_prefix(line_text, files.LINE_BYTES_MAX) });
}

fn skeleton_range(w: *Writer, first: u32, last: u32) Writer.Error!void {
    assert(first <= last);
    if (first == last) return w.print("{d}", .{last});
    try w.print("{d}-{d}", .{ first, last });
}

fn has_pick(picks: []const Pick, entry: Entry) bool {
    for (picks) |pick| {
        if (pick.entry.source == entry.source and pick.entry.first == entry.first and
            std.mem.eql(u8, pick.entry.name, entry.name)) return true;
    }
    return false;
}

/// A kind body search for functions also takes the procedures.
fn kind_wanted(bodies: KindSet, kind: DefKind) bool {
    if (bodies.contains(kind)) return true;
    return kind == .procedure and bodies.contains(.function);
}

/// The head and the lines of one definition with its doc comment, each line as `%6d\t` and the
/// text; a line starts only while the text written so far is at most `budget` bytes. Returns
/// the bytes written.
fn write_body(
    w: *Writer,
    source: Source,
    pick: Pick,
    note: bool,
    budget: usize,
) Writer.Error!usize {
    var count: Io.Writer.Discarding = .init(&.{});
    try write_body_head(&count.writer, source, pick, note);
    try write_body_head(w, source, pick, note);
    const entry = pick.entry;
    const first = entry.first - @min(entry.doc, entry.first -| 1);
    const end: u32 = @intCast(@min(entry.last, source.lines.len));
    var last = first -| 1;
    while (last < end) {
        if (count.fullCount() > budget) break;
        last += 1;
        try write_body_line(&count.writer, source.lines[last - 1], last);
        try write_body_line(w, source.lines[last - 1], last);
    }
    if (last < end) {
        try write_body_cut(&count.writer, first, last, end);
        try write_body_cut(w, first, last, end);
    }
    return @intCast(count.fullCount());
}

fn write_body_head(w: *Writer, source: Source, pick: Pick, note: bool) Writer.Error!void {
    try write_head(w, pick.entry);
    if (pick.asked.len > 0) try w.print("  [no exact \"{s}\"]", .{pick.asked});
    if (note and source.language == null) try w.writeAll(NO_GRAMMAR_NOTE);
    try w.writeByte('\n');
}

fn write_body_line(w: *Writer, raw: []const u8, line: u32) Writer.Error!void {
    const text = std.mem.trimEnd(u8, raw, "\r");
    try w.print("{d:>6}\t", .{line});
    if (text.len > files.LINE_BYTES_MAX) {
        try w.print(
            "{s}… [line cut: {d} of {d} bytes shown]\n",
            .{ files.utf8_prefix(text, files.LINE_BYTES_MAX), files.LINE_BYTES_MAX, text.len },
        );
    } else try w.print("{s}\n", .{text});
}

fn write_body_cut(w: *Writer, first: u32, last: u32, end: u32) Writer.Error!void {
    try write_body_cut_cap(w, files.READ_TEXT_MAX, first, last, end);
}

fn write_body_cut_cap(
    w: *Writer,
    cap_bytes: usize,
    first: u32,
    last: u32,
    end: u32,
) Writer.Error!void {
    try w.print("[cut at the {d} KB read cap: lines {d}-{d} shown, {d} of {d} left out; " ++
        "read on with offset={d}]\n", .{
        cap_bytes / 1024, first, last, end - last, end - first + 1, last + 1,
    });
}

fn write_body_line_cut(
    w: *Writer,
    cap_lines: u32,
    first: u32,
    last: u32,
    end: u32,
) Writer.Error!void {
    try w.print("[cut at {d} lines: lines {d}-{d} shown, {d} of {d} left out; " ++
        "read on with offset={d}]\n", .{
        cap_lines, first, last, end - last, end - first + 1, last + 1,
    });
}

fn many_head(w: *Writer, miss: Miss) Writer.Error!void {
    if (miss.partial) {
        try w.print(
            "no definition named \"{s}\"; {d} names hold it (symbol= one of them):\n",
            .{ miss.name, miss.total },
        );
    } else try w.print(
        "{d} definitions of \"{s}\"; name one with Parent.Name or path=\n",
        .{ miss.total, miss.name },
    );
}

fn write_answer(
    w: *Writer,
    sources: []const Source,
    all: []const Entry,
    picks: []const Pick,
    many: []const Miss,
    missing: []const Miss,
    where: []const u8,
    /// The one source was guessed by lines: a missing name is not resolved, not absent.
    guessed: bool,
    /// A body of line-based guesses says so in its head (not in a folder search).
    note: bool,
) Writer.Error!void {
    var used: usize = 0;
    var cut = picks.len;
    // The first body is cut at the cap; a later one goes whole, or with the rest to the list.
    for (picks, 0..) |pick, index| {
        const source = sources[pick.entry.source];
        if (index > 0) {
            var count: Io.Writer.Discarding = .init(&.{});
            const bytes =
                try write_body(&count.writer, source, pick, note, std.math.maxInt(usize));
            if (used + bytes > files.READ_TEXT_MAX) {
                cut = index;
                break;
            }
            try w.writeByte('\n');
        }
        const budget = if (index == 0) files.READ_TEXT_MAX else std.math.maxInt(usize);
        used += try write_body(w, source, pick, note, budget);
    }
    if (cut < picks.len) {
        try w.print(
            "\n[{d} more definitions over the {d} KB read cap: read them with symbols=[...] or " ++
                "offset/limit]\n",
            .{ picks.len - cut, files.READ_TEXT_MAX / 1024 },
        );
        for (picks[cut..]) |pick| {
            try write_entry(w, pick.entry);
            try w.writeByte('\n');
        }
    }
    var wrote = picks.len > 0;
    for (many) |miss| {
        if (wrote) try w.writeByte('\n');
        wrote = true;
        try many_head(w, miss);
        for (miss.near) |at| {
            try write_entry(w, all[at]);
            try w.writeByte('\n');
        }
        if (miss.total > miss.near.len) try w.print("[{d} more]\n", .{miss.total - miss.near.len});
    }
    for (missing) |miss| {
        if (wrote) try w.writeByte('\n');
        wrote = true;
        if (guessed) {
            try w.print(
                "symbol \"{s}\" not resolved by line-based guesses in {s} ({d} guesses; absence " ++
                    "is not established)",
                .{ miss.name, where, miss.total },
            );
        } else try w.print(
            "no definition \"{s}\" in {s} ({d} definitions)",
            .{ miss.name, where, miss.total },
        );
        if (miss.near.len > 0) {
            try w.writeAll("; nearest:");
            for (miss.near) |at| {
                try w.writeByte('\n');
                try write_entry(w, all[at]);
            }
        } else try w.writeAll("; outline=true lists a file's definitions");
        try w.print("\nhint: codemode where{{text=\"{s}\"}}: the definitions that hold it\n", .{
            miss.name,
        });
    }
}

/// Every source was guessed by lines (and there is one at least).
fn guessed_only(sources: []const Source) bool {
    if (sources.len == 0) return false;
    for (sources) |source| {
        if (source.language != null) return false;
    }
    return true;
}

fn answer_json(
    arena: Allocator,
    sources: []const Source,
    all: []const Entry,
    picks: []const Pick,
    many: []const Miss,
    missing: []const Miss,
    callers: ?Callers,
) Allocator.Error!Result {
    var items: std.ArrayList(Item) = .empty;
    var more: std.ArrayList(Item) = .empty;
    var used: usize = 0;
    // The bodies with their docs until the cap; the first body that crosses it moves the rest
    // to `more`.
    for (picks) |pick| {
        const entry = pick.entry;
        const source = sources[entry.source];
        const end: u32 = @intCast(@min(entry.last, source.lines.len));
        const first = eager_first(entry);
        const lines = if (first >= 1 and first <= end) source.lines[first - 1 .. end] else &.{};
        const first_capture = items.items.len == 0;
        const capture = eager_capture(lines, first_capture);
        const bytes = raw_body_bytes(lines[0..capture]);
        const over = !first_capture and used + bytes > files.READ_TEXT_MAX;
        if (over or more.items.len > 0) {
            try more.append(arena, item_of(entry, null));
            continue;
        }
        used += bytes;
        const text = try std.mem.join(arena, "\n", lines[0..capture]);
        try items.append(arena, item_of(entry, text));
    }
    const Named = struct { name: []const u8, items: []const Item };
    const ambiguous = try arena.alloc(Named, many.len);
    for (many, ambiguous) |miss, *named|
        named.* = .{ .name = miss.name, .items = try picked(arena, all, miss.near) };
    const Nearest = struct { name: []const u8, nearest: []const Item };
    const absent = try arena.alloc(Nearest, missing.len);
    for (missing, absent) |miss, *named|
        named.* = .{ .name = miss.name, .nearest = try picked(arena, all, miss.near) };
    const details = try to_json(arena, .{
        .items = items.items,
        .more = if (more.items.len > 0) more.items else null,
        .ambiguous = if (ambiguous.len > 0) ambiguous else null,
        .missing = if (absent.len > 0) absent else null,
        .callers = if (callers) |found| try callers_json(arena, found) else null,
    });
    var summary: Io.Writer.Allocating = .init(arena);
    summary.writer.print(
        "{d} definitions, {d} ambiguous, {d} missing\n",
        .{ items.items.len + more.items.len, many.len, missing.len },
    ) catch return error.OutOfMemory;
    return .{ .text = summary.written(), .details_json = details, .failed = picks.len == 0 and
        many.len == 0 };
}

fn raw_body_bytes(lines: []const []const u8) usize {
    var bytes = lines.len -| 1;
    for (lines) |line| bytes += line.len;
    return bytes;
}

/// The first body can cross the cap by one line. Keep its full declared range in metadata.
fn eager_capture(lines: []const []const u8, first: bool) usize {
    if (!first) return lines.len;
    var bytes: usize = 0;
    for (lines, 0..) |line, index| {
        if (bytes > files.READ_TEXT_MAX) return index;
        bytes += line.len + @intFromBool(index > 0);
    }
    return lines.len;
}

fn picked(arena: Allocator, all: []const Entry, at: []const u32) Allocator.Error![]const Item {
    const items = try arena.alloc(Item, at.len);
    for (at, items) |index, *item| item.* = item_of(all[index], null);
    return items;
}

// callers -------------------------------------------------------------------------------------

const Caller = struct {
    /// The calling definition; null: the top level of the file.
    entry: ?Entry,
    path: []const u8,
    lines: std.ArrayList(u32) = .empty,
};

const Callers = struct {
    list: []Caller,
    calls: u32,
    candidates: u32,
    searched: u32,
    /// Some candidate could not be searched, or a limit cut the search.
    partial: bool,
    /// Why the candidate files are not known; the search did not run.
    failure: ?[]const u8 = null,
};

/// The definitions under the working folder that call `name`: the files that hold the name
/// (the first CANDIDATES_MAX are searched), their call references (by name), grouped by the
/// enclosing definition. Calls outside every definition group under the file's top level.
fn find_callers(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    name: []const u8,
) Allocator.Error!Callers {
    const root = context.library_root orelse context.root;
    const walked = try files.walk_for(arena, context, root);
    var found: Callers = .{
        .list = &.{},
        .calls = 0,
        .candidates = 0,
        .searched = 0,
        .partial = false,
    };
    if (walked.truncated) {
        found.failure = try arena.print(
            "incomplete candidate search: the walk stopped at {d} files; narrow the path or " ++
                "symbols",
            .{files.WALK_FILES_MAX},
        );
        return found;
    }
    var list: std.ArrayList(Caller) = .empty;
    for (walked.files.items) |relative| {
        var scratch_state: std.heap.ArenaAllocator = .init(arena);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const file_full = try std.fs.path.join(scratch, &.{ root, relative });
        const data = files.load(
            scratch,
            context,
            file_full,
            files.GREP_FILE_BYTES_MAX,
        ) catch continue;
        if (data.len > files.GREP_FILE_BYTES_MAX or files.has_nul(data)) continue;
        if (std.mem.find(u8, data, name) == null) continue;
        found.candidates += 1;
        if (found.candidates > CANDIDATES_MAX) {
            found.partial = true;
            continue;
        }
        const refs = (try finder.refs(scratch, file_full, data, name)) orelse {
            found.partial = true;
            continue;
        };
        found.searched += 1;
        if (refs.len >= finder_module.REFS_MAX) found.partial = true;
        const defs = (try finder.defs(scratch, file_full, data)) orelse &.{};
        const path = try files.display_read(arena, context, file_full);
        const entries = try entries_of(scratch, path, defs, 0);
        for (refs) |ref| {
            if (ref.kind != .call) continue;
            found.calls += 1;
            const at = innermost(entries, ref.line, false);
            const group = for (list.items) |*caller| {
                if (!std.mem.eql(u8, caller.path, path)) continue;
                if (at) |entry| {
                    const known = caller.entry orelse continue;
                    if (known.first == entry.first and std.mem.eql(u8, known.name, entry.name))
                        break caller;
                } else if (caller.entry == null) break caller;
            } else blk: {
                var entry = at;
                if (entry) |*kept| {
                    kept.name = try arena.dupe(u8, kept.name);
                    kept.parent = try arena.dupe(u8, kept.parent);
                }
                try list.append(arena, .{ .entry = entry, .path = path });
                break :blk &list.items[list.items.len - 1];
            };
            try group.lines.append(arena, ref.line);
        }
    }
    found.list = list.items;
    return found;
}

fn write_callers(w: *Writer, found: Callers, name: []const u8) Writer.Error!void {
    if (found.failure) |failure| {
        try w.print("caller search partial: {s}; absence is not established\n", .{failure});
        return;
    }
    if (found.partial) {
        try w.print("caller search partial: {d} of {d} candidate files support call references; " ++
            "candidate/reference limits or missing call captures can hide callers; outlines " ++
            "alone cannot prove callers absent; use a configured LSP for semantic navigation\n", .{
            found.searched,
            found.candidates,
        });
    }
    if (found.calls == 0) {
        if (!found.partial) try w.print(
            "no calls of {s} found (by name, in {d} {s} holding it)\n",
            .{ name, found.candidates, if (found.candidates == 1) "file" else "files" },
        );
        return;
    }
    try w.print("callers of {s}: {d} {s} in {d} {s} (by name, tree-sitter):\n", .{
        name,           found.calls,
        if (found.calls == 1)
            "call"
        else
            "calls",
        found.list.len, if (found.list.len == 1) "definition" else "definitions",
    });
    for (found.list, 0..) |caller, index| {
        if (index == CALLERS_MAX) {
            try w.print("[{d} more]\n", .{found.list.len - index});
            break;
        }
        try w.writeAll("  ");
        // The top level reads as a definition entry over the lines of its calls.
        if (caller.entry) |entry| try write_entry(w, entry) else try w.print(
            "(top level) (file) {s}:{d}-{d}",
            .{ caller.path, caller.lines.items[0], caller.lines.items[caller.lines.items.len - 1] },
        );
        try w.writeAll(": line ");
        for (caller.lines.items, 0..) |line, at| {
            if (at > 0) try w.writeAll(", ");
            try w.print("{d}", .{line});
        }
        try w.writeByte('\n');
    }
}

fn callers_json(arena: Allocator, found: Callers) Allocator.Error![]const CallerItem {
    const items = try arena.alloc(CallerItem, @min(found.list.len, CALLERS_MAX));
    for (items, found.list[0..items.len]) |*item, caller| {
        item.* = .{ .path = caller.path, .def = if (caller.entry) |entry|
            item_of(entry, null)
        else
            null, .lines = caller.lines.items };
    }
    return items;
}

const CallerItem = struct { path: []const u8, def: ?Item, lines: []const u32 };

// grep ----------------------------------------------------------------------------------------

/// The definitions of one grep file, for the rows' enclosing definitions.
pub const FileDefs = struct {
    entries: []const Entry,
    lines: []const []const u8,
};

/// The definitions of a file for grep's expand; null when the finder does not know the file.
pub fn file_defs(
    scratch: Allocator,
    finder: Finder,
    full: []const u8,
    data: []const u8,
) Allocator.Error!?FileDefs {
    return file_defs_stamped(scratch, finder, full, data, null);
}

/// Without a stamp from the admitted file handle, parse without caching.
pub fn file_defs_stamped(
    scratch: Allocator,
    finder: Finder,
    full: []const u8,
    data: []const u8,
    stamp: ?@import("defs_cache.zig").Stamp,
) Allocator.Error!?FileDefs {
    const defs = (try TreeFinder.cached_defs(finder, scratch, full, data, stamp)) orelse return null;
    return .{ .entries = try entries_of(
        scratch,
        "",
        defs,
        0,
    ), .lines = try line_finder.split_lines(scratch, data) };
}

/// Keep only the outermost definitions hit in one file, in the order matches find them.
pub fn keep_grep_body(arena: Allocator, picks: *std.ArrayList(Entry), entry: Entry) Allocator.Error!void {
    var index: usize = 0;
    while (index < picks.items.len) {
        const prior = picks.items[index];
        if (prior.first <= entry.first and entry.last <= prior.last) return;
        if (entry.first <= prior.first and prior.last <= entry.last) {
            _ = picks.orderedRemove(index);
        } else {
            index += 1;
        }
    }
    try picks.append(arena, entry);
}

/// Per-definition line cap and total byte budget for automatic grep bodies.
pub const AUTO_BODY_LINES_MAX: u32 = 60;
pub const AUTO_BODY_BYTES_MAX: usize = 16 * 1024;

/// Render each file's selected definitions before its source arena is freed.
pub const GrepBodies = struct {
    report: Io.Writer.Allocating,
    items: std.ArrayList(BodyItem) = .empty,
    more: std.ArrayList(BodyItem) = .empty,
    remaining: usize = files.READ_TEXT_MAX,
    cap_bytes: usize = files.READ_TEXT_MAX,
    line_cap: u32 = 0,
    shown: u32 = 0,

    const BodyItem = struct {
        path: []const u8,
        name: []const u8,
        kind: DefKind,
        first: u32,
        last: u32,
        line: u32,
        signature: []const u8,
        parent: ?[]const u8,
        depth: u32,
        text: ?[]const u8 = null,
    };

    pub fn add(
        bodies: *GrepBodies,
        arena: Allocator,
        scratch: Allocator,
        path: []const u8,
        lines: []const []const u8,
        picks: []const Entry,
        structured: bool,
    ) Allocator.Error!void {
        for (picks) |found| {
            var entry = found;
            entry.path = path;
            const first = entry.first - @min(entry.doc, entry.first -| 1);
            var item: BodyItem = .{
                .path = path,
                .name = try arena.dupe(u8, entry.name),
                .kind = entry.kind,
                .first = first,
                .last = entry.last,
                .line = entry.first,
                .signature = try arena.dupe(u8, entry.signature),
                .parent = if (entry.parent.len > 0) try arena.dupe(u8, entry.parent) else null,
                .depth = entry.depth,
            };
            var one: Io.Writer.Allocating = .init(scratch);
            defer one.deinit();
            if (bodies.more.items.len == 0) {
                render(
                    &one,
                    lines,
                    entry,
                    first,
                    bodies.remaining,
                    bodies.cap_bytes,
                    bodies.line_cap,
                    structured,
                ) catch
                    return error.OutOfMemory;
                if (bodies.shown == 0 or one.written().len <= bodies.remaining) {
                    if (structured) {
                        if (one.written().len > 0) item.text = try arena.dupe(u8, one.written());
                        try bodies.items.append(arena, item);
                    } else {
                        if (bodies.shown > 0) {
                            bodies.report.writer.writeByte('\n') catch return error.OutOfMemory;
                        }
                        bodies.report.writer.writeAll(one.written()) catch return error.OutOfMemory;
                    }
                    bodies.shown += 1;
                    bodies.remaining -|= one.written().len;
                    continue;
                }
            }
            try bodies.more.append(arena, item);
        }
    }

    /// Count the rendered bytes. The first body can go over the cap by one line.
    fn render(
        out: *Io.Writer.Allocating,
        lines: []const []const u8,
        entry: Entry,
        first: u32,
        budget: usize,
        cap_bytes: usize,
        line_cap: u32,
        structured: bool,
    ) Writer.Error!void {
        const w = &out.writer;
        if (!structured) {
            try write_head(w, entry);
            try w.writeByte('\n');
        }
        const end: u32 = @intCast(@min(entry.last, lines.len));
        const limit: u32 = if (line_cap > 0) @min(end, first -| 1 +| line_cap) else end;
        var last = first - 1;
        while (last < limit and out.written().len <= budget) {
            last += 1;
            const raw = lines[last - 1];
            if (structured) {
                if (last > first) try w.writeByte('\n');
                try w.writeAll(std.mem.trimEnd(u8, raw, "\r"));
            } else try write_body_line(w, raw, last);
        }
        if (!structured and last < end) {
            if (line_cap > 0 and last == limit and out.written().len <= budget) {
                try write_body_line_cut(w, line_cap, first, last, end);
            } else {
                try write_body_cut_cap(w, cap_bytes, first, last, end);
            }
        }
    }

    pub fn write(bodies: *const GrepBodies, w: *Writer) Writer.Error!void {
        try w.writeAll(bodies.report.writer.buffered());
        if (bodies.more.items.len == 0) return;
        try w.print(
            "\n[{d} more definitions over the {d} KB read cap: read them with " ++
                "symbols=[...] or offset/limit]\n",
            .{ bodies.more.items.len, bodies.cap_bytes / 1024 },
        );
        for (bodies.more.items) |item| {
            try write_entry(w, .{
                .path = item.path,
                .name = item.name,
                .parent = item.parent orelse "",
                .kind = item.kind,
                .first = item.line,
                .last = item.last,
                .depth = item.depth,
            });
            try w.writeByte('\n');
        }
    }

    pub fn json(bodies: *const GrepBodies, arena: Allocator, outside: []const []const u8) Allocator.Error![]const u8 {
        return to_json(arena, .{
            .items = bodies.items.items,
            .more = if (bodies.more.items.len > 0) bodies.more.items else null,
            .outside = outside,
        });
    }
};

/// The largest file whose references refs reads.
pub const REFS_FILE_BYTES_MAX: u64 = 4 << 20;

/// Why refs cannot read the references of a file with a parse.
pub const RefsSkip = enum { no_grammar, too_large, unreadable, binary, parse_refused };

/// Why refs skips the file `full`; null: a grammar reads it and its parse succeeds. The checks
/// in order: a grammar, the size, the read, a NUL in the first bytes, the parse.
pub fn refs_skip(
    scratch: Allocator,
    context: *const files.Context,
    finder: Finder,
    full: []const u8,
) Allocator.Error!?RefsSkip {
    if (finder.language(full) == null) return .no_grammar;
    const stat = Io.Dir.cwd().statFile(context.io, full, .{}) catch return .unreadable;
    if (stat.size > REFS_FILE_BYTES_MAX) return .too_large;
    const data = files.load(scratch, context, full, REFS_FILE_BYTES_MAX) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    // The file grew after its stat.
    if (data.len > REFS_FILE_BYTES_MAX) return .too_large;
    if (files.has_nul(data)) return .binary;
    if (!finder.parses(full, data)) return .parse_refused;
    return null;
}

/// A grep row's enclosing definition, its texts in `arena`.
pub const Enclosing =
    struct { name: []const u8, kind: DefKind, first: u32, last: u32, signature: []const u8 };

pub const Expanded = struct { suffix: []const u8, def: Enclosing };

/// The row suffix `  [in Name first-last: signature]` of a match line and its definition;
/// null: the line is outside every definition and its doc comment.
pub fn enclosing(arena: Allocator, defs: FileDefs, line: u32) Allocator.Error!?Expanded {
    const entry = innermost(defs.entries, line, true) orelse return null;
    var name: Io.Writer.Allocating = .init(arena);
    write_qualified(&name.writer, entry) catch return error.OutOfMemory;
    const qualified = name.written();
    // The declaration up to its body, as the definition finder took it (attributes and a
    // header over several lines included); none when it says no more than the name.
    const text = entry.signature;
    const suffix = if (!std.mem.eql(u8, text, entry.name))
        try arena.print("  [in {s} {d}-{d}: {s}]", .{ qualified, entry.first, entry.last, text })
    else
        try arena.print("  [in {s} {d}-{d}]", .{ qualified, entry.first, entry.last });
    return .{ .suffix = suffix, .def = .{
        .name = qualified,
        .kind = entry.kind,
        .first = entry.first,
        .last = entry.last,
        .signature = try arena.dupe(u8, text),
    } };
}

/// The row suffix `  [in Name first-last]` of a match line; null: the line is outside every
/// definition and its doc comment.
pub fn nav_tag(arena: Allocator, defs: FileDefs, line: u32) Allocator.Error!?[]const u8 {
    const nav = (try nav_line(arena, defs, line)) orelse return null;
    return try std.mem.concat(arena, u8, &.{ "  ", nav });
}

/// `[in Name first-last]`: the innermost definition that holds `line` with its doc comment;
/// null: the line is outside every definition.
pub fn nav_line(arena: Allocator, defs: FileDefs, line: u32) Allocator.Error!?[]const u8 {
    const entry = innermost(defs.entries, line, true) orelse return null;
    var out: Io.Writer.Allocating = .init(arena);
    out.writer.writeAll("[in ") catch return error.OutOfMemory;
    write_qualified(&out.writer, entry) catch return error.OutOfMemory;
    out.writer.print(" {d}-{d}]", .{ entry.first, entry.last }) catch return error.OutOfMemory;
    return out.written();
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buffer: [Io.Dir.max_path_bytes]u8 = undefined,
    context: files.Context = undefined,
    trees: TreeFinder,
    arena_state: std.heap.ArenaAllocator,

    fn init(fixture: *Fixture) !void {
        fixture.* = .{
            .tmp = testing.tmpDir(.{}),
            .trees = .{ .io = testing.io },
            .arena_state = .init(testing.allocator),
        };
        const length = try fixture.tmp.dir.realPath(testing.io, &fixture.root_buffer);
        fixture.context = .{
            .io = testing.io,
            .root = fixture.root_buffer[0..length],
            .finder = fixture.trees.finder(),
        };
        try fixture.put("src/a.zig",
            \\const std = @import("std");
            \\
            \\pub fn run(a: u32) u32 {
            \\    return a + 1;
            \\}
            \\
            \\const S = struct {
            \\    fn go() u32 {
            \\        return run(1);
            \\    }
            \\};
            \\
        );
        try fixture.put("src/b.zig", "fn caller() void {\n    _ = run(2);\n}\n");
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.trees.deinit();
        fixture.tmp.cleanup();
    }

    const Tool = fn (Allocator, *const files.Context, Args, bool) Allocator.Error!Result;

    fn call(
        fixture: *Fixture,
        comptime tool: Tool,
        args_json: []const u8,
        structured: bool,
    ) !Result {
        const arena = fixture.arena_state.allocator();
        return tool(arena, &fixture.context, Args.parse(arena, args_json), structured);
    }

    fn grep(fixture: *Fixture, args_json: []const u8, structured: bool) !Result {
        const arena = fixture.arena_state.allocator();
        const args = Args.parse(arena, args_json);
        // grep and find take a search: the walk alone here.
        const Search = @typeInfo(@TypeOf(files.grep)).@"fn".param_types[4].?;
        const search: Search = .{ .stop = .{ .io = testing.io } };
        return files.grep(arena, &fixture.context, args, structured, search);
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent|
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

test "read defs: outline=true lists a file's definitions, a nested one at the same indent" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(files.read, "{\"path\":\"src/a.zig\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        \\summary: 4 definitions in src/a.zig (11 lines, zig)
        \\shown: all
        \\symbols[4]{lines,kind,name}:
        \\  1-1,variable,std
        \\  3-5,function,run
        \\  7-11,variable,S
        \\  8-10,method,go
        \\
    , result.text);
}

test "read defs: a missing file has the same spelling hint in an outline and a region" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{
        \\{"path":"src/a.odin","outline":true}
        ,
        \\{"path":"src/a.odin","region":4}
        ,
    }) |args| {
        const result = try fixture.call(files.read, args, false);
        try testing.expect(result.failed);
        try testing.expectEqualStrings("cannot read src/a.odin: Not_Exist\n" ++
            "Nearest folder that exists: src. Close names there: a.zig, b.zig.", result.text);
    }
}

test "read defs: kinds filters file and folder outlines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "src/a.zig", "src" }) |path| {
        const args = try testing.allocator.print(
            "{{\"path\":\"{s}\",\"outline\":true,\"kinds\":[\"method\"]}}",
            .{path},
        );
        defer testing.allocator.free(args);
        const result = try fixture.call(files.read, args, true);
        try testing.expect(std.mem.find(u8, result.text, "method,go") != null);
        try testing.expect(std.mem.find(u8, result.text, "function,run") == null);
        try testing.expect(std.mem.find(u8, result.details_json, "\"name\":\"run\"") == null);
    }
}

test "read defs: outline=true on a folder groups the definitions per file" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(files.read, "{\"path\":\"src\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        \\summary: 5 definitions in 2 files under src
        \\shown: all
        \\"src/a.zig"[4]{lines,kind,name}:
        \\  1-1,variable,std
        \\  3-5,function,run
        \\  7-11,variable,S
        \\  8-10,method,go
        \\"src/b.zig"[1]:
        \\  1-3,function,caller
        \\
    , result.text);
    // A file with no definitions is read but has no group.
    try fixture.put("src/c.zig", "\n");
    const empty = try fixture.call(files.read, "{\"path\":\"src/c.zig\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        "summary: 0 definitions in src/c.zig (1 lines, zig)\nshown: " ++
            "all\nsymbols[0]{lines,kind,name}:\n",
        empty.text,
    );
    // Past 20 code files: the files read of all the code files, and no group for a file the
    // finder does not read.
    for (0..22) |index| {
        var path_buffer: [32]u8 = undefined;
        try fixture.put(
            try std.mem.print(&path_buffer, "src/d{d:0>2}.zig", .{index}),
            "fn d() void {}\n",
        );
    }
    try fixture.put("src/notes.bin", "x\n");
    const capped = try fixture.call(files.read, "{\"path\":\"src\",\"outline\":true}", false);
    try testing.expect(std.mem.startsWith(u8, capped.text, "summary: 22 definitions in 19 files " ++
        "under src\nshown: 20 of 25 code files (path= a subfolder or a file narrows)\n\"src/a." ++
        "zig\"[4]{lines,kind,name}:\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, capped.text, "{lines,kind,name}"));
    // Files come in path order, not walk order: a file after a subfolder's files.
    try fixture.put("order/z.zig", "fn z() void {}\n");
    try fixture.put("order/lib/m.zig", "fn m() void {}\n");
    try fixture.put("order/a.zig", "fn a() void {}\n");
    const ordered = try fixture.call(files.read, "{\"path\":\"order\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        \\summary: 3 definitions in 3 files under order
        \\shown: all
        \\"order/a.zig"[1]{lines,kind,name}:
        \\  1-1,function,a
        \\"order/lib/m.zig"[1]:
        \\  1-1,function,m
        \\"order/z.zig"[1]:
        \\  1-1,function,z
        \\
    , ordered.text);
}

test "read defs: symbol= shows the definition's numbered lines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"S.go\"}",
        false,
    );
    try testing.expectEqualStrings("S.go · src/a.zig:8-10 · 3 lines\n     8\t    fn go() u32 " ++
        "{\n     9\t        return run(1);\n    10\t    }\n", result.text);
}

// reference: src/agent_core/code_outline_test.odin:47
// Classify each point and keep the empty entries in their original positions.
test "reference code outline answer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.odin",
        .data = "package a\n\n// helper doubles n.\nhelper :: proc(n: int) -> int {\n" ++
            "\treturn n * 2\n}\n\nuse :: proc() {\n\tx := helper(3) // helper here\n\t_ = x\n}\n",
    });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &root_buffer);
    var trees: TreeFinder = .{ .io = testing.io };
    defer trees.deinit();
    const context: files.Context = .{
        .io = testing.io,
        .root = root_buffer[0..length],
        .finder = trees.finder(),
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const items = "[{\"path\":\"a.odin\",\"line\":4,\"col\":1}," ++
        "{\"path\":\"a.odin\",\"line\":9,\"col\":7},{\"path\":\"a.odin\",\"line\":9,\"col\":20}," ++
        "{\"path\":\"a.odin\",\"line\":3,\"col\":4}," ++
        "{\"path\":\"missing.odin\",\"line\":1,\"col\":1}," ++
        "{\"path\":\"a.odin\",\"line\":99,\"col\":1}]";
    const result = try @import("code_outline.zig").run(
        arena_state.allocator(),
        &context,
        "{\"items\":" ++ items ++ "}",
    );
    try testing.expect(!result.failed);
    try testing.expectEqualStrings(
        "[{\"kind\":\"definition\",\"symbol\":\"helper\",\"symbol_kind\":\"function\"," ++
            "\"first\":4,\"last\":6}," ++
            "{\"kind\":\"call\",\"symbol\":\"use\",\"symbol_kind\":\"function\"," ++
            "\"first\":8,\"last\":11}," ++
            "{\"kind\":\"comment\",\"symbol\":\"use\",\"symbol_kind\":\"function\"," ++
            "\"first\":8,\"last\":11},{\"kind\":\"comment\"},{},{}]",
        result.text,
    );
}

test "read defs: a range read names the definition it starts in, a whole read names none" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const ranged = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"offset\":9,\"limit\":1}",
        false,
    );
    try testing.expectEqualStrings("[in S.go 8-10]", ranged.nav);
    const whole = try fixture.call(files.read, "{\"path\":\"src/a.zig\"}", false);
    try testing.expectEqualStrings("", whole.nav);
}

test "read defs: symbols= on a folder finds each name in the files that hold it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src\",\"symbols\":[\"caller\",\"S.go\"]}",
        true,
    );
    try testing.expectEqualStrings(
        \\{"items":[{"path":"src/b.zig","name":"caller","kind":"function","first":1,"last":3,"line":1,"signature":"fn caller() void","label":"fn caller","depth":0,"text":"fn caller() void {\n    _ = run(2);\n}"},{"path":"src/a.zig","name":"go","kind":"method","first":8,"last":10,"line":8,"signature":"fn go() u32","label":"fn go","parent":"S","depth":1,"text":"    fn go() u32 {\n        return run(1);\n    }"}]}
    , result.details_json);
}

test "read defs: json=true gives the details JSON as the text" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const args = "{\"path\":\"src/a.zig\",\"symbols\":[\"run\"],\"json\":true}";
    const result = try fixture.call(files.read, args, false);
    try testing.expect(!result.failed);
    const arena = fixture.arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.text, .{});
    const items = parsed.object.get("items").?.array.items;
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("run", items[0].object.get("name").?.string);
    try testing.expectEqual(3, items[0].object.get("first").?.integer);
    try testing.expectEqual(5, items[0].object.get("last").?.integer);
}

test "read defs: body=true with kinds takes every definition of those kinds with its text" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // An Odin struct is a struct; a Zig `const S = struct` is a variable, as its declaration
    // node says, so a kind union takes only the Odin one.
    try fixture.put("src/d.odin", "package d\n\nS :: struct {\n    x: int,\n}\n");
    const args = "{\"path\":\"src\",\"kinds\":[\"struct\"],\"body\":true,\"json\":true}";
    const result = try fixture.call(files.read, args, false);
    try testing.expect(!result.failed);
    const arena = fixture.arena_state.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.text, .{});
    const items = parsed.object.get("items").?.array.items;
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("S", items[0].object.get("name").?.string);
    const body = items[0].object.get("text").?.string;
    try testing.expect(std.mem.startsWith(u8, body, "S :: struct {"));
    try testing.expect(std.mem.find(u8, body, "x: int,") != null);
    const zig = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"kinds\":[\"struct\"],\"body\":true}",
        false,
    );
    try testing.expectEqualStrings(
        "src/a.zig: no definition of kind struct (4 definitions; outline=true lists them)",
        zig.text,
    );
    // A kind union fails whole when a file in the path is binary.
    try fixture.put("src/c.zig", "\x00binary");
    const binary = try fixture.call(files.read, args, false);
    try testing.expect(binary.failed);
    try testing.expectEqualStrings("binary candidate src/c.zig; source not supplied", binary.text);
}

test "read defs: a missing symbol fails with the nearest names" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"runner\"}",
        false,
    );
    try testing.expect(result.failed);
    try testing.expectEqualStrings(
        "no definition \"runner\" in src/a.zig (4 definitions); nearest:\nrun (function) " ++
            "src/a.zig:3-5\nhint: codemode where{text=\"runner\"}: the definitions that hold it",
        result.text,
    );
}

test "read defs: region=N names the innermost definition that holds the line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(files.read, "{\"path\":\"src/a.zig\",\"region\":9}", false);
    try testing.expectEqualStrings(
        "S.go · src/a.zig:8-10 · 3 lines\n  fn go() u32",
        result.text,
    );
}

test "read defs: a skeleton keeps a declaration and elides child bodies" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const skeleton = try fixture.call(
        files.read,
        \\{"path":"src/a.zig","symbol":"S","skeleton":true}
    ,
        false,
    );
    try testing.expect(!skeleton.failed);
    try testing.expectEqualStrings(
        "S · src/a.zig:7-11 · 5 lines [skeleton: children by declaration, bodies elided]\n" ++
            "     7\tconst S = struct {\n     8\t    fn go() u32  … 9-10\n    11\t};\n",
        skeleton.text,
    );
    const leaf = try fixture.call(
        files.read,
        \\{"path":"src","symbol":"run","skeleton":true,"callees":true}
    ,
        false,
    );
    try testing.expect(!leaf.failed);
    try testing.expectEqualStrings(
        "run · src/a.zig:3-5 · 3 lines [skeleton: children by declaration, bodies elided]\n" ++
            "     3\tpub fn run(a: u32) u32 {\n\t… body elided (4-5)\n" ++
            "callees unavailable: outline queries do not provide call references; " ++
            "use a configured LSP for semantic navigation\n",
        leaf.text,
    );
}

test "read defs: callees list definitions once in first-call order" {
    const Captures = struct {
        fn calls(
            _: *anyopaque,
            _: Allocator,
            _: []const u8,
            _: []const u8,
        ) Allocator.Error!?[]const finder_module.CallRef {
            return &.{
                .{ .line = 1, .byte = 0, .name = "unrelated" },
                .{ .line = 2, .byte = 25, .name = "go" },
                .{ .line = 2, .byte = 31, .name = "leaf" },
                .{ .line = 2, .byte = 39, .name = "go" },
                .{ .line = 2, .byte = 45, .name = "run" },
            };
        }
    };
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var vtable = fixture.context.finder.?.vtable.*;
    vtable.calls = Captures.calls;
    fixture.context.finder.?.vtable = &vtable;
    try fixture.put("src/c.zig",
        \\fn unrelated() void {}
        \\fn run() void { S.go(); leaf(); S.go(); run(); }
        \\fn leaf() void {}
        \\const S = struct {
        \\    fn go() void {
        \\        leaf();
        \\    }
        \\};
        \\
    );
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/c.zig\",\"symbol\":\"run\",\"callees\":true}",
        false,
    );
    try testing.expect(!result.failed);
    try testing.expectEqualStrings(
        "run · src/c.zig:2-2 · 1 line\n     2\tfn run() void { S.go(); leaf(); S.go(); run(); }\n" ++
            "calls in src/c.zig (2; symbols=[...] reads their bodies):\n" ++
            "  5-7  fn go() void  (in S)\n" ++
            "  3-3  fn leaf() void {}\n",
        result.text,
    );
}

test "read defs: full reads a long file as lines, and body reads definitions" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(arena, "fn run() u32 {\n    return 17;\n}\n");
    const comment = "// Use this line to make the source longer than the outline threshold.\n";
    for (0..512) |_| try data.appendSlice(arena, comment);
    try fixture.put("src/long.zig", data.items);
    const outline = try fixture.call(files.read, "{\"path\":\"src/long.zig\"}", false);
    try testing.expect(!outline.failed);
    try testing.expect(std.mem.startsWith(u8, outline.text, "[src/long.zig is "));
    try testing.expect(std.mem.find(u8, outline.text, "full=true reads it all") != null);
    const full = try fixture.call(files.read, "{\"path\":\"src/long.zig\",\"full\":true}", false);
    try testing.expect(!full.failed);
    try testing.expect(std.mem.find(u8, full.text, "return 17;") != null);
    try testing.expect(std.mem.find(u8, full.text, comment[0 .. comment.len - 1]) != null);
    const body = try fixture.call(files.read, "{\"path\":\"src/long.zig\",\"body\":true}", false);
    try testing.expect(!body.failed);
    try testing.expectEqualStrings(
        "run · src/long.zig:1-3 · 3 lines\n     1\tfn run() u32 {\n     2\t    return 17;\n     3\t}\n",
        body.text,
    );
    const page = try fixture.call(
        files.read,
        \\{"path":"src/long.zig","raw":true,"byte":15,"offset":2,"limit":1}
    ,
        true,
    );
    try testing.expect(!page.failed);
    try testing.expect(std.mem.find(u8, page.details_json, "return 17;") != null);
}

test "read defs: callers=true lists the definitions that call the symbol" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"run\",\"callers\":true}",
        false,
    );
    try testing.expect(std.mem.endsWith(u8, result.text,
        \\callers of run: 2 calls in 2 definitions (by name, tree-sitter):
        \\  S.go (method) src/a.zig:8-10: line 9
        \\  caller (function) src/b.zig:1-3: line 2
        \\
    ));
}

test "read defs: callers=true follows the doc formats for the top level, no call, the caps and a partial search" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A call outside every definition counts under (top level).
    try fixture.put("src/c.zig", "comptime {\n    _ = run(3);\n    _ = run(4);\n}\n");
    const top = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"run\",\"callers\":true}",
        false,
    );
    try testing.expect(
        std.mem.endsWith(u8, top.text, "  (top level) (file) src/c.zig:2-3: line 2, 3\n"),
    );
    // No call: the no-calls line, with the count of the files that hold the name.
    const none = try fixture.call(
        files.read,
        "{\"path\":\"src/b.zig\",\"symbol\":\"caller\",\"callers\":true}",
        false,
    );
    try testing.expect(
        std.mem.endsWith(
            u8,
            none.text,
            "no calls of caller found (by name, in 1 file holding it)\n",
        ),
    );
    // More than 30 calling definitions: 30 rows, then [K more].
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    for (0..32) |index|
        try many.print(testing.allocator, "fn f{d}() void {{\n    caller();\n}}\n", .{index});
    try fixture.put("src/many.zig", many.items);
    const capped = try fixture.call(
        files.read,
        "{\"path\":\"src/b.zig\",\"symbol\":\"caller\",\"callers\":true}",
        false,
    );
    try testing.expect(std.mem.find(
        u8,
        capped.text,
        "callers of caller: 32 calls in 32 definitions (by name, tree-sitter):\n",
    ) != null);
    try testing.expect(
        std.mem.endsWith(
            u8,
            capped.text,
            "  f29 (function) src/many.zig:88-90: line 89\n[2 more]\n",
        ),
    );
    // More than 200 files hold the name: the first 200 are searched, and the partial line says so.
    for (0..CANDIDATES_MAX) |index| {
        var path_buffer: [32]u8 = undefined;
        try fixture.put(
            try std.mem.print(&path_buffer, "many/{d:0>4}.zig", .{index}),
            "fn w() void {\n    caller();\n}\n",
        );
    }
    const partial = try fixture.call(
        files.read,
        "{\"path\":\"src/b.zig\",\"symbol\":\"caller\",\"callers\":true}",
        false,
    );
    try testing.expect(std.mem.find(u8, partial.text, "caller search partial: 200 of 202 " ++
        "candidate files support call references; candidate/reference limits or missing call " ++
        "captures can hide callers; outlines alone cannot prove callers absent; use a " ++
        "configured LSP for semantic navigation\n") != null);
}

test "read defs: grep body uses ignoreCase, removes repeats and keeps outside matches" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/bodies.zig",
        \\// needle outside
        \\
        \\const S = struct {
        \\    fn run() void {
        \\        // needle once
        \\        // needle again
        \\    }
        \\}; // needle outer
        \\
    );
    const arguments =
        \\{"path":"src/bodies.zig","pattern":"NEEDLE","ignoreCase":true,"body":true}
    ;
    const plain = try fixture.grep(arguments, false);
    try testing.expect(!plain.failed);
    try testing.expectEqualStrings(
        "S · src/bodies.zig:3-8 · 6 lines\n" ++
            "     3\tconst S = struct {\n     4\t    fn run() void {\n" ++
            "     5\t        // needle once\n     6\t        // needle again\n" ++
            "     7\t    }\n     8\t}; // needle outer\n\n" ++
            "[1 matches outside every definition]\nsrc/bodies.zig:1:// needle outside\n",
        plain.text,
    );
    const output = try fixture.grep(arguments, true);
    try testing.expect(!output.failed);
    const arena = fixture.arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, output.details_json, .{});
    const items = value.object.get("items").?.array.items;
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("S", items[0].object.get("name").?.string);
    try testing.expectEqual(3, items[0].object.get("line").?.integer);
    try testing.expectEqualStrings("const S = struct", items[0].object.get("signature").?.string);
    try testing.expectEqualStrings(
        "src/bodies.zig:1:// needle outside",
        value.object.get("outside").?.array.items[0].string,
    );
    const off = try fixture.grep(
        \\{"path":"src/bodies.zig","pattern":"needle","body":true,"expand":"none","limit":1}
    , false);
    try testing.expect(!off.failed);
    try testing.expect(std.mem.find(u8, off.text, "1:// needle outside\n") != null);
    try testing.expect(std.mem.find(u8, off.text, "outside every definition") == null);
}

test "read defs: grep expand=definition ends each row with its enclosing definition" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const result = try fixture.grep(
        "{\"pattern\":\"run(\",\"literal\":true,\"expand\":\"definition\"}",
        true,
    );
    try testing.expectEqualStrings(
        \\src/a.zig:3:pub fn run(a: u32) u32 {  [in run 3-5: pub fn run(a: u32) u32]
        \\src/a.zig:9:        return run(1);  [in S.go 8-10: fn go() u32]
        \\src/b.zig:2:    _ = run(2);  [in caller 1-3: fn caller() void]
        \\
    , result.text);
    try testing.expect(std.mem.find(u8, result.details_json, "\"def\":{\"name\":\"S.go\"," ++
        "\"kind\":\"method\",\"first\":8,\"last\":10,\"signature\":\"fn go() u32\"}") != null);
}

test "read defs: grep expand=definition writes a match outside every definition without a tag, its JSON lists 20" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "fn inside() void {\n    // mark\n}\n");
    for (0..22) |_| try text.appendSlice(testing.allocator, "// mark\n");
    try fixture.put("src/m.zig", text.items);
    const result = try fixture.grep(
        "{\"pattern\":\"mark\",\"literal\":true,\"path\":\"src/m.zig\",\"expand\":\"definition\"}",
        true,
    );
    // One file: the lines carry no path; only the match inside a definition has a tag.
    try testing.expect(std.mem.startsWith(
        u8,
        result.text,
        "2:    // mark  [in inside 1-3: fn inside() void]\n4:// mark\n",
    ));
    try testing.expectEqual(@as(usize, 23), std.mem.count(u8, result.text, "// mark"));
    try testing.expect(std.mem.endsWith(u8, result.text, "\n25:// mark\n"));
    // JSON: an outside array of 20 next to items.
    try testing.expect(
        std.mem.find(u8, result.details_json, "\"outside\":[\"src/m.zig:4:// mark\",") != null,
    );
    try testing.expectEqual(@as(usize, 20), std.mem.count(u8, result.details_json, "\"src/m.zig:"));
}

/// A finder that knows the language of every file but whose parse always fails.
const RefusingFinder = struct {
    var state: u8 = 0;

    fn finder() Finder {
        return .{
            .context = &state,
            .vtable = &.{ .defs = defs, .refs = refs, .language = language, .parses = parses },
        };
    }

    fn defs(
        _: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!?[]const Def {
        return null;
    }

    fn refs(
        _: *anyopaque,
        _: Allocator,
        _: []const u8,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!?[]const finder_module.Ref {
        return null;
    }

    fn language(_: *anyopaque, _: []const u8) ?[]const u8 {
        return "zig";
    }

    fn parses(_: *anyopaque, _: []const u8, _: []const u8) bool {
        return false;
    }
};

fn skip_of(fixture: *Fixture, finder: Finder, path: []const u8) !?RefsSkip {
    const arena = fixture.arena_state.allocator();
    return refs_skip(
        arena,
        &fixture.context,
        finder,
        try std.fs.path.join(arena, &.{ fixture.context.root, path }),
    );
}

test "read defs: refs_skip is null for a file a grammar parses" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(null, try skip_of(&fixture, fixture.context.finder.?, "src/a.zig"));
    // A NUL after the first 8192 bytes is not a binary file.
    const late = try fixture.arena_state.allocator().alloc(u8, files.BINARY_PROBE + 1);
    @memset(late, ' ');
    late[files.BINARY_PROBE] = 0;
    try fixture.put("late.zig", late);
    try testing.expectEqual(null, try skip_of(&fixture, fixture.context.finder.?, "late.zig"));
}

test "read defs: a missing file with symbols searches its folder, then the project" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put("src/local/real.odin", "package p\nLocal :: proc() -> int { return 11 }\n" ++
        "Shared :: proc() -> int { return 12 }\nRemote_helper :: proc() {}\n");
    try fixture.put("src/other/real.odin", "package p\nRemote :: proc() -> int { return 22 }\n" ++
        "Shared :: proc() -> int { return 23 }\n");
    try fixture.put(
        "src/other/duplicate.odin",
        "package p\nRemote :: proc() -> int { return 33 }\n",
    );
    try fixture.put("src/local/a.odin", "package p\nA :: proc() {\n\tFoo :: proc() {}\n}\n");
    try fixture.put("src/other/b.odin", "package p\nB :: proc() {\n\tFoo :: proc() {}\n}\n");
    try fixture.put(".ignore", "ignored/\n");
    try fixture.put("ignored/secret.odin", "package p\nHidden :: proc() -> int { return 44 }\n");
    try fixture.put(".hidden/secret.odin", "package p\nHidden :: proc() -> int { return 55 }\n");
    const Case = struct { args: []const u8, want: []const u8, absent: []const u8, failed: bool };
    const local = "{\"path\":\"src/local/guess.odin\",";
    const cases = [_]Case{
        .{
            .args = local ++ "\"symbol\":\"Local\"}",
            .want = "Local · src/local/real.odin:2",
            .absent = "then .",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Shared\"}",
            .want = "return 12",
            .absent = "return 23",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Remote\"}",
            .want = "2 definitions of \"Remote\"",
            .absent = "return 22",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbols\":[\"Local\",\"Remote\",\"Absent\"]}",
            .want = "no definition \"Absent\"",
            .absent = "return 33",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Absent\"}",
            .want = "no definition \"Absent\"",
            .absent = "resolved from",
            .failed = true,
        },
        .{
            .args = local ++ "\"symbols\":[\"Remote_helper\",\"Remote_missing\"]}",
            .want = "no definition \"Remote_missing\"",
            .absent = "no exact",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbols\":[\"Remote_helper\",\"Rem\"]}",
            .want = "no definition \"Rem\"",
            .absent = "no exact",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbols\":[\"Foo\",\"B.Foo\"]}",
            .want = "B.Foo · src/other/b.odin",
            .absent = "definitions of \"Foo\"",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Hidden\"}",
            .want = "no definition \"Hidden\"",
            .absent = "return 44",
            .failed = true,
        },
        .{
            .args = "{\"path\":\"src/wrong/guess.odin\",\"symbol\":\"Local\"}",
            .want = "Local · src/local/real.odin:2",
            .absent = "resolved from",
            .failed = false,
        },
        .{
            .args = local ++ "\"symbol\":\"Local\",\"skeleton\":true}",
            .want = "[skeleton:",
            .absent = "then .",
            .failed = false,
        },
    };
    for (cases) |case| {
        const result = try fixture.call(files.read, case.args, false);
        errdefer std.debug.print("{s}\n{s}\n", .{ case.args, result.text });
        try testing.expectEqual(case.failed, result.failed);
        try testing.expect(std.mem.find(u8, result.text, "does not exist") != null);
        try testing.expect(std.mem.find(u8, result.text, case.want) != null);
        try testing.expect(std.mem.find(u8, result.text, case.absent) == null);
    }
    // The text names the scopes searched and the file limit.
    const note = try fixture.call(files.read, local ++ "\"symbol\":\"Remote\"}", false);
    try testing.expect(std.mem.startsWith(u8, note.text, "Requested file src/local/guess.odin " ++
        "does not exist; searched src/local then . for its symbols (up to 200 candidate files " ++
        "per scope).\n"));
    // Structured recovery keeps the body and the real path, with the missing path and scopes.
    const structured_args = local ++ "\"symbol\":\"Local\",\"json\":true}";
    const structured = try fixture.call(files.read, structured_args, false);
    try testing.expect(!structured.failed);
    const head = "{\"items\":[{\"path\":\"src/local/real.odin\"";
    try testing.expect(std.mem.startsWith(u8, structured.text, head));
    try testing.expect(std.mem.find(u8, structured.text, "return 11") != null);
    try testing.expect(std.mem.endsWith(u8, structured.text, ",\"recovery\":{\"missing_path\":" ++
        "\"src/local/guess.odin\",\"searched\":[\"src/local\"],\"file_limit\":200}}"));
    // No symbols: a missing file is not searched for. An existing file stays its own scope.
    const plain = try fixture.call(files.read, "{\"path\":\"src/wrong/real.odin\"}", false);
    try testing.expect(plain.failed);
    try testing.expect(std.mem.find(u8, plain.text, "return 22") == null);
    const existing_args = "{\"path\":\"src/local/real.odin\",\"symbol\":\"Remote\"}";
    const existing = try fixture.call(files.read, existing_args, false);
    try testing.expect(std.mem.find(u8, existing.text, "searched") == null);
    try testing.expect(std.mem.find(u8, existing.text, "return 22") == null);
    // An eager mention reads exact paths: it never widens a missing one.
    var left: u32 = 1 << 20;
    const arena = fixture.arena_state.allocator();
    const mention = try read_mention(arena, &fixture.context, Args.parse(arena, local ++
        "\"symbols\":[\"Local\"]}"), &left);
    try testing.expect(mention.failed);
    try testing.expect(std.mem.find(u8, mention.text, "return 11") == null);
    try testing.expect(std.mem.find(u8, mention.text, "searched") == null);
    // A cancelled search does not report absence.
    var stop: std.atomic.Value(bool) = .init(true);
    fixture.context.stop = &stop;
    const cancelled_read = try fixture.call(files.read, local ++ "\"symbol\":\"Local\"}", false);
    fixture.context.stop = null;
    try testing.expect(cancelled_read.failed);
    try testing.expectEqualStrings(
        "missing-file recovery cancelled for src/local/guess.odin",
        cancelled_read.text,
    );
    // A path outside the project, or a link out of it, is never widened.
    try fixture.tmp.dir.createDirPath(testing.io, "project/.git");
    try fixture.tmp.dir.createDirPath(testing.io, "outside");
    try fixture.tmp.dir.symLink(testing.io, "../outside", "project/link", .{
        .is_directory = true,
    });
    const outer_root = fixture.context.root;
    fixture.context.root = try std.fs.path.join(arena, &.{ outer_root, "project" });
    defer fixture.context.root = outer_root;
    const absolute = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}/outside/missing.odin\"," ++
        "\"symbol\":\"Local\"}}", .{outer_root});
    const relative = "{\"path\":\"../outside/missing.odin\",\"symbol\":\"Local\"}";
    const linked = "{\"path\":\"link/missing.odin\",\"symbol\":\"Local\"}";
    for ([_][]const u8{ absolute, relative, linked }) |args| {
        const outside = try fixture.call(files.read, args, false);
        try testing.expect(outside.failed);
        try testing.expect(std.mem.find(u8, outside.text, "searched") == null);
    }
}

fn local_only(context: *anyopaque, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    _ = context;
    _ = arena;
    return if (std.mem.endsWith(u8, path, "/local")) "" else "native read lock";
}

test "read defs: a missing file's project search and its callers search pass the read scope" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.put("remote.odin", "package p\nRemote :: proc() -> int { return 9876 }\n");
    try fixture.put("local/real.odin", "package p\nLocal :: proc() {}\n");
    fixture.context.read_scope = .{ .context = &fixture, .check = local_only };
    const remote = "{\"path\":\"local/guess.odin\",\"symbol\":\"Remote\"}";
    const blocked = try fixture.call(files.read, remote, false);
    try testing.expect(blocked.failed);
    try testing.expectEqualStrings(
        "local/guess.odin does not exist; recovery search in . blocked: native read lock",
        blocked.text,
    );
    const callers = "{\"path\":\"local/guess.odin\",\"symbol\":\"Local\",\"callers\":true}";
    const callers_blocked = try fixture.call(files.read, callers, false);
    try testing.expect(callers_blocked.failed);
    try testing.expectEqualStrings(
        "local/guess.odin does not exist; recovery callers search blocked: native read lock",
        callers_blocked.text,
    );
}

test "read defs: a file read over line-based guesses names its outline state" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const HINT_BASH = "bash has no pinned upstream outline; use LSP or text search; " ++
        "line-based guesses do not establish symbol absence";
    const DETAILS_BASH = "{\"outline\":{\"state\":\"no_upstream_outline\",\"fallback\":false," ++
        "\"hint\":\"" ++ HINT_BASH ++ "\"}}";
    try fixture.put("run.sh", "#!/bin/sh\n\n# Build it.\nbuild() {\n  make all\n}\n\n" ++
        "function clean {\n  rm -rf out\n}\n");
    try fixture.put("b.kt", "fun known() {}\n");
    try fixture.put("notes.txt", "fn known() {}\n");
    try fixture.put("conf.toml", "[server]\nport = 8080\n");
    // The outline, then the hint; the comment above a guess is its doc.
    const outline = try fixture.call(files.read, "{\"path\":\"run.sh\",\"outline\":true}", false);
    try testing.expectEqualStrings(
        "summary: 2 definitions in run.sh (10 lines, no grammar: line-based guesses)\n" ++
            "shown: all\nsymbols[2]{lines,kind,name}:\n  4-6,function,build\n" ++
            "  8-10,function,clean\n\nhint: " ++ HINT_BASH ++ "\n",
        outline.text,
    );
    try testing.expectEqualStrings(DETAILS_BASH, outline.details_json);
    const bodies = try fixture.call(
        files.read,
        "{\"path\":\"run.sh\",\"kinds\":[\"function\"],\"body\":true}",
        false,
    );
    try testing.expectEqualStrings(
        "build · run.sh:4-6 · 3 lines + 1 doc line  [no grammar: a line-based guess]\n" ++
            "     3\t# Build it.\n     4\tbuild() {\n     5\t  make all\n     6\t}\n\n" ++
            "clean · run.sh:8-10 · 3 lines  [no grammar: a line-based guess]\n" ++
            "     8\tfunction clean {\n     9\t  rm -rf out\n    10\t}\n\nhint: " ++
            HINT_BASH ++ "\n",
        bodies.text,
    );
    // json=true keeps the list as the text; the details carry the state.
    const listed = try fixture.call(
        files.read,
        "{\"path\":\"run.sh\",\"outline\":true,\"json\":true}",
        false,
    );
    try testing.expect(!listed.failed);
    try testing.expect(std.mem.startsWith(u8, listed.text, "["));
    try testing.expectEqualStrings(DETAILS_BASH, listed.details_json);
    // A pinned grammar with an outline that is not installed: a miss is not an absence.
    const missed = try fixture.call(files.read, "{\"path\":\"b.kt\",\"symbol\":\"absent\"}", false);
    try testing.expect(missed.failed);
    try testing.expect(std.mem.find(u8, missed.text, "absence is not established") != null);
    try testing.expect(std.mem.endsWith(u8, missed.text, "\nhint: kotlin grammar is not " ++
        "installed; fix: ask the user to press Install for kotlin on the grammar notice above " ++
        "the composer; line-based guesses do not establish symbol absence\n"));
    try testing.expect(
        std.mem.find(u8, missed.details_json, "\"state\":\"missing_install\"") != null,
    );
    // symbol= that no guess resolves: one line, then the hint; symbols= lists the misses.
    // toml is built in with no outline query: the hint of a grammar with no upstream outline.
    const toml = try fixture.call(
        files.read,
        "{\"path\":\"conf.toml\",\"symbol\":\"server\"}",
        false,
    );
    try testing.expect(toml.failed);
    try testing.expectEqualStrings(
        "symbol \"server\" not resolved by line-based guesses in conf.toml; absence is not " ++
            "established; use LSP or text search\nhint: toml has no pinned upstream outline; " ++
            "use LSP or text search; line-based guesses do not establish symbol absence\n",
        toml.text,
    );
    const tomls = try fixture.call(
        files.read,
        "{\"path\":\"conf.toml\",\"symbols\":[\"server\"]}",
        false,
    );
    try testing.expect(std.mem.startsWith(u8, tomls.text, "symbol \"server\" not resolved by " ++
        "line-based guesses in conf.toml (0 guesses; absence is not established)"));
    // No pinned grammar at all.
    const plain = try fixture.call(files.read, "{\"path\":\"notes.txt\",\"outline\":true}", false);
    try testing.expect(std.mem.endsWith(u8, plain.text, "\nhint: no usable outline for this " ++
        "file; use LSP or text search; line-based guesses do not establish symbol absence\n"));
    try testing.expect(std.mem.find(u8, plain.details_json, "\"state\":\"unavailable\"") != null);
    // A file a grammar reads: a real miss, with no outline state.
    const real = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"symbol\":\"absent\"}",
        false,
    );
    try testing.expect(real.failed);
    try testing.expect(std.mem.startsWith(u8, real.text, "no definition"));
    try testing.expectEqualStrings("", real.details_json);
    // A structured read keeps its data shape; the text still has the hint.
    const shaped = try fixture.call(files.read, "{\"path\":\"run.sh\",\"outline\":true}", true);
    try testing.expect(std.mem.endsWith(u8, shaped.text, "\nhint: " ++ HINT_BASH ++ "\n"));
    try testing.expect(std.mem.startsWith(u8, shaped.details_json, "{\"path\":"));
}

test "read defs: kinds with no match in a file, and a kind union over line-based guesses" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("lib/m.swift", "func run() {\n    go()\n}\n");
    const grammar = try fixture.call(
        files.read,
        "{\"path\":\"src/a.zig\",\"kinds\":[\"enum\",\"union\"],\"body\":true}",
        false,
    );
    try testing.expect(!grammar.failed);
    try testing.expectEqualStrings(
        "src/a.zig: no definition of kind enum, union (4 definitions; outline=true lists them)",
        grammar.text,
    );
    const guessed = try fixture.call(
        files.read,
        "{\"path\":\"lib/m.swift\",\"kinds\":[\"class\"],\"body\":true}",
        false,
    );
    try testing.expect(!guessed.failed);
    try testing.expectEqualStrings(
        "lib/m.swift: no line-based guess of kind class; absence is not established\nhint: " ++
            "swift grammar is not installed; fix: ask the user to press Install for swift on " ++
            "the grammar notice above the composer; line-based guesses do not establish " ++
            "symbol absence\n",
        guessed.text,
    );
    // An eager mention is a kind union: a file with no grammar fails it with the hint.
    var left: u32 = 1 << 20;
    const arena = fixture.arena_state.allocator();
    const kind_args = "{\"path\":\"lib/m.swift\",\"kinds\":[\"function\"],\"body\":true}";
    const args = Args.parse(arena, kind_args);
    const union_result = try read_mention(arena, &fixture.context, args, &left);
    try testing.expect(union_result.failed);
    try testing.expectEqualStrings("unavailable structural kind scope at lib/m.swift: swift " ++
        "grammar is not installed; fix: ask the user to press Install for swift on the grammar " ++
        "notice above the composer; line-based guesses do not establish symbol absence; source " ++
        "not supplied", union_result.text);
}

test "read defs: kind union bounds: one copy, a file with no grammar, the code-file limit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("union/a.lua", "function first() -- UNION_SOURCE\n return 1\nend\n");
    try fixture.put("union/notes.txt", "not structurally indexed");
    // A name and a kind that select the same definition give it once; the text file is omitted.
    var budget: u32 = 4 * EAGER_FILE_BYTES_MAX;
    const both = try read_mention(arena, &fixture.context, Args.parse(
        arena,
        "{\"path\":\"union/\",\"symbols\":[\"first\"],\"kinds\":[\"functions\"],\"body\":true," ++
            "\"json\":true}",
    ), &budget);
    try testing.expect(!both.failed);
    try testing.expectEqual(1, std.mem.count(u8, both.text, "\"name\":\"first\""));
    try testing.expect(std.mem.find(u8, both.text, "UNION_SOURCE") != null);
    try testing.expect(std.mem.endsWith(u8, both.text, ",\"scope\":{\"code_files\":1," ++
        "\"omitted_unrecognized_files\":1,\"note\":\"Installed structural definitions only; " ++
        "unrecognized/non-code files omitted. Directory listing respects normal ignore " ++
        "rules.\"}}"));
    // A file of a known language with no grammar fails the union; no source is supplied.
    try fixture.put("union/missing.kt", "class Missing {}\n");
    var unlimited: u32 = std.math.maxInt(u32);
    const kotlin = try read_mention(arena, &fixture.context, Args.parse(
        arena,
        "{\"path\":\"union/\",\"kinds\":[\"function\"],\"body\":true,\"json\":true}",
    ), &unlimited);
    try testing.expect(kotlin.failed);
    try testing.expect(std.mem.find(u8, kotlin.text, "UNION_SOURCE") == null);
    try testing.expectEqualStrings("unavailable structural kind scope at union/missing.kt: " ++
        "kotlin grammar is not installed; fix: ask the user to press Install for kotlin on the " ++
        "grammar notice above the composer; line-based guesses do not establish symbol absence; " ++
        "source not supplied", kotlin.text);
    // More code files than a folder outline shows: the scope is incomplete.
    var name_buffer: [32]u8 = undefined;
    for (0..OUTLINE_FILES_MAX + 1) |index| {
        const name = try std.mem.print(&name_buffer, "many/f{d}.lua", .{index});
        try fixture.put(name, "function helper() end\n");
    }
    unlimited = std.math.maxInt(u32);
    const many = try read_mention(arena, &fixture.context, Args.parse(
        arena,
        "{\"path\":\"many/\",\"kinds\":[\"function\"],\"body\":true,\"json\":true}",
    ), &unlimited);
    try testing.expect(many.failed);
    try testing.expectEqualStrings("incomplete kind scope: more than 20 code files; narrow the " ++
        "directory; source not supplied", many.text);
    // A read that is not a mention takes the same union on a folder.
    const folder = try fixture.call(
        files.read,
        "{\"path\":\"many\",\"kinds\":[\"function\"],\"body\":true}",
        false,
    );
    try testing.expectEqualStrings(many.text, folder.text);
}

test "read defs: a missing file's recovery search over the candidate limit is incomplete" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var name_buffer: [32]u8 = undefined;
    for (0..CANDIDATES_MAX + 1) |index| {
        const name = try std.mem.print(&name_buffer, "many/{d:0>4}.odin", .{index});
        try fixture.put(name, "package p\nTarget :: proc() {}\n");
    }
    const args = "{\"path\":\"many/guess.odin\",\"symbol\":\"Target\"}";
    const result = try fixture.call(files.read, args, false);
    try testing.expect(result.failed);
    try testing.expect(std.mem.find(u8, result.text, "does not exist; recovery search failed: " ++
        "incomplete search") != null);
    try testing.expect(std.mem.find(u8, result.text, "Target ·") == null);
    // Enough references to fill the line limit before a declaration in a later file.
    const references = try fixture.arena_state.allocator().alloc(u8, 20 * 5001);
    for (0..5001) |index| @memcpy(references[index * 20 ..][0..20], "// Target reference\n");
    try fixture.put("lines/a.odin", references);
    try fixture.put("lines/z.odin", "package p\nTarget :: proc() {}\n");
    const lines_args = "{\"path\":\"lines/guess.odin\",\"symbol\":\"Target\"}";
    const lines = try fixture.call(files.read, lines_args, false);
    try testing.expect(lines.failed);
    const limit = "incomplete candidate search: matching-line limit reached; narrow the path " ++
        "or symbols";
    const lines_failure = "lines/guess.odin does not exist; recovery search failed: " ++ limit;
    try testing.expectEqualStrings(lines_failure, lines.text);
    // A folder's symbol search fails whole, as an incomplete search.
    const folder_args = "{\"path\":\"lines\",\"symbol\":\"Target\"}";
    const folder = try fixture.call(files.read, folder_args, false);
    try testing.expect(folder.failed);
    try testing.expectEqualStrings("incomplete symbol search: " ++ limit ++ "; absence is not " ++
        "established; narrow the path or use LSP/text search", folder.text);
    // At the limit the search is complete.
    try fixture.put("lines/a.odin", references[0 .. 20 * 4999]);
    const complete = try fixture.call(files.read, lines_args, false);
    try testing.expect(!complete.failed);
    try testing.expect(std.mem.find(u8, complete.text, "Target · lines/z.odin:2") != null);
}

test "read defs: a candidate with only line-based guesses leaves a symbol search incomplete" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("g/a.foo", "Target here\n");
    try fixture.put("g/b.zig", "fn Target() void {}\n");
    try fixture.put("h/a.foo", "Target here\n");
    const guess = "only line-based guesses; symbol absence is not established; no usable " ++
        "outline for this file; use LSP or text search; line-based guesses do not establish " ++
        "symbol absence";
    // Found in a parsed file: the answer, with a note in the text.
    const found = try fixture.call(files.read, "{\"path\":\"g\",\"symbol\":\"Target\"}", false);
    try testing.expect(!found.failed);
    try testing.expectEqualStrings("Target · g/b.zig:1-1 · 1 line\n" ++
        "     1\tfn Target() void {}\n(note: incomplete symbol search: candidate g/a.foo " ++
        "has " ++ guess ++ "; other definitions may be missed)", found.text);
    // json=true keeps the payload's shape.
    const json_args = "{\"path\":\"g\",\"symbols\":[\"Target\"],\"json\":true}";
    const json = try fixture.call(files.read, json_args, false);
    try testing.expect(!json.failed);
    try testing.expect(std.mem.find(u8, json.text, "(note:") == null);
    // Not found: the search is incomplete, not a miss.
    const absent = try fixture.call(files.read, "{\"path\":\"h\",\"symbol\":\"Target\"}", false);
    try testing.expect(absent.failed);
    try testing.expectEqualStrings("incomplete symbol search: candidate h/a.foo has " ++ guess ++
        "; absence is not established; narrow the path or use LSP/text search", absent.text);
    // A missing file's recovery search ends at the first guessed candidate.
    const missing_args = "{\"path\":\"h/gone.zig\",\"symbol\":\"Target\"}";
    const missing = try fixture.call(files.read, missing_args, false);
    try testing.expect(missing.failed);
    try testing.expectEqualStrings("h/gone.zig does not exist; recovery search failed: " ++
        "candidate h/a.foo has " ++ guess, missing.text);
}

test "read defs: refs_skip of a file with no grammar" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("notes.txt", "run\n");
    try testing.expectEqual(
        RefsSkip.no_grammar,
        (try skip_of(&fixture, fixture.context.finder.?, "notes.txt")).?,
    );
}

test "read defs: refs_skip of a file over 4 MiB" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const big = try fixture.arena_state.allocator().alloc(u8, REFS_FILE_BYTES_MAX + 1);
    @memset(big, 'a');
    try fixture.put("big.zig", big);
    try testing.expectEqual(
        RefsSkip.too_large,
        (try skip_of(&fixture, fixture.context.finder.?, "big.zig")).?,
    );
    // A file of exactly 4 MiB is read: its NUL is the next check.
    big[0] = 0;
    try fixture.put("limit.zig", big[0..REFS_FILE_BYTES_MAX]);
    try testing.expectEqual(
        RefsSkip.binary,
        (try skip_of(&fixture, fixture.context.finder.?, "limit.zig")).?,
    );
}

test "read defs: refs_skip of a file that cannot be read" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(
        RefsSkip.unreadable,
        (try skip_of(&fixture, fixture.context.finder.?, "src/missing.zig")).?,
    );
    try fixture.tmp.dir.createDirPath(testing.io, "folder.zig");
    try testing.expectEqual(
        RefsSkip.unreadable,
        (try skip_of(&fixture, fixture.context.finder.?, "folder.zig")).?,
    );
}

test "read defs: refs_skip of a file with a NUL in its first 8192 bytes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("bin.zig", "const a = 1;\x00");
    try testing.expectEqual(
        RefsSkip.binary,
        (try skip_of(&fixture, fixture.context.finder.?, "bin.zig")).?,
    );
}

test "read defs: refs_skip of a file the parser refuses" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(
        RefsSkip.parse_refused,
        (try skip_of(&fixture, RefusingFinder.finder(), "src/a.zig")).?,
    );
}

test "read defs: grep expand=definition names the matched files refs cannot parse" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("src/notes.txt", "run here\n");
    const result = try fixture.grep(
        "{\"pattern\":\"run\",\"path\":\"src\",\"expand\":\"definition\"}",
        true,
    );
    try testing.expect(
        std.mem.find(u8, result.details_json, "\"unparsed\":[\"src/notes.txt\"]") != null,
    );
}
/// The files of the symbols and kinds reads: Odin, Python, TypeScript, C and a language with
/// no grammar, in the root, a sub folder and lib/.
fn put_lang_files(fixture: *Fixture) !void {
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    try fixture.put("sub/b.odin", "package p\n\nhelper_two :: proc() {\n\tinner :: proc() {}\n" ++
        "}\n\nThing :: struct {}\n");
    try fixture.put("lib/m.py", "import os\n\n# Doc of top.\ndef top(a):\n    return a\n\n\n" ++
        "class Box:\n    \"\"\"A box.\"\"\"\n\n    def get(self):\n        return 1\n\n" ++
        "    def put(self, x):\n        pass\n");
    try fixture.put("lib/m.ts", "// Doc of add.\nfunction add(a: number, b: number): number {\n" ++
        "  return a + b;\n}\n\nclass Shape {\n  area(): number {\n    return 0;\n  }\n}\n\n" ++
        "interface Named {\n  name: string;\n}\n");
    try fixture.put("lib/m.c", "#include <stdio.h>\n\n// Doc of sum.\nint sum(int a, int b) {\n" ++
        "\treturn a + b;\n}\n\nstruct point {\n\tint x;\n};\n\nstatic void helper(void) {}\n");
    try fixture.put("lib/m.swift", "// m\n\nfunc main() {\n\trun()\n}\n\nfunc run() {\n}\n");
}

test "read defs: json=true items and the nearest names match the reference" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try put_lang_files(&fixture);
    // One symbol: its matches as a bare list, the doc line first, the declaration line apart.
    const one = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbol\":\"helper\",\"json\":true}",
        false,
    );
    try testing.expect(!one.failed);
    try testing.expectEqualStrings(
        "[{\"path\":\"a.odin\",\"name\":\"helper\",\"kind\":\"function\",\"first\":3,\"last\":6," ++
            "\"line\":4,\"signature\":\"helper :: proc(n: int) -> int\"," ++
            "\"label\":\"helper proc\"," ++
            "\"depth\":0}]",
        one.text,
    );
    // A missing name keeps its nearest names by edit distance.
    const missing = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbols\":[\"helper\",\"helpr\"],\"json\":true}",
        false,
    );
    try testing.expect(!missing.failed);
    try testing.expect(std.mem.find(
        u8,
        missing.text,
        "\"missing\":[{\"name\":\"helpr\",\"nearest\":[{\"path\":\"a.odin\",\"name\":\"helper\"",
    ) != null);
    // The text form names them too, then the where hint.
    const text = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"helpr\"}", false);
    try testing.expect(text.failed);
    try testing.expect(std.mem.find(u8, text.text, "no definition \"helpr\" in a.odin") != null);
    try testing.expect(std.mem.find(
        u8,
        text.text,
        "nearest:\nhelper (function) a.odin:4-6\nhint: codemode where{text=\"helpr\"}",
    ) != null);
    // A missing symbol with json=true fails with the text, not an empty list.
    const json_missing = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"symbol\":\"helpr\",\"json\":true}",
        false,
    );
    try testing.expect(json_missing.failed);
    try testing.expect(std.mem.startsWith(u8, json_missing.text, "no definition \"helpr\""));
    // An outline is a bare list without paths; a region one item or none.
    const outline = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"outline\":true,\"json\":true}",
        false,
    );
    const outline_head = "[{\"name\":\"helper\",\"kind\":\"function\"";
    try testing.expect(std.mem.startsWith(u8, outline.text, outline_head));
    const region = try fixture.call(
        files.read,
        "{\"path\":\"a.odin\",\"region\":7,\"json\":true}",
        false,
    );
    try testing.expectEqualStrings("[]", region.text);
}

test "read defs: symbols, kinds, outline and body across languages, folders and JSON" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try put_lang_files(&fixture);
    // The cases of the reference: Odin, Python, TypeScript and C have built-in grammars; the
    // Swift file has none (line-based guesses).
    const Case = struct { args: []const u8, bad: bool, want: []const []const u8 };
    const cases = [_]Case{
        // case 1
        .{
            .args = "{\"path\":\"a.odin\",\"symbols\":[\"helper\",\"Thing\"]}",
            .bad = false,
            .want = &.{
                "helper · a.odin:4-6 · 3 lines + 1 doc line\n     3\t// Doc of helper." ++
                    "\n",
                "     6\t}\n\nThing · a.odin:8-10 · 3 lines\n     8\tThing :: struct {" ++
                    "\n",
            },
        },
        // case 5
        .{
            .args = "{\"path\":\"lib/m.ts\",\"symbols\":[\"add\",\"Shape.area\"]}",
            .bad = false,
            .want = &.{
                "add · lib/m.ts:2-4 · 3 lines + 1 doc line\n     1\t// Doc of add.\n",
                "Shape.area · lib/m.ts:7-9 · 3 lines\n     7\t  area(): number {\n",
            },
        },
        // case 6
        .{
            .args = "{\"path\":\"lib/m.ts\",\"kinds\":[\"function\",\"class\"],\"body\":true}",
            .bad = false,
            .want = &.{
                "add · lib/m.ts:2-4",
                "Shape · lib/m.ts:6-10 · 5 lines\n     6\tclass Shape {\n     7\t  area" ++
                    "(): number {\n",
            },
        },
        // case 7
        .{
            .args = "{\"path\":\"lib/m.ts\",\"kinds\":[\"interface\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in lib/m.ts (14 lines, typescript)\n",
                "  12-14,interface,Named\n",
            },
        },
        // case 9
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"function\"],\"body\":true}",
            .bad = false,
            .want = &.{
                "sum · lib/m.c:4-6",
                "helper · lib/m.c:12-12",
            },
        },
        // case 13
        .{
            .args = "{\"path\":\"lib/m.swift\",\"symbols\":[\"run\",\"main\"]}",
            .bad = false,
            .want = &.{
                "run · lib/m.swift:7-8 · 2 lines  [no grammar: a line-based guess]\n" ++
                    "     7\tfunc run() {\n",
                "main · lib/m.swift:3-5",
            },
        },
        // case 14
        .{
            .args = "{\"path\":\"lib/m.swift\",\"kinds\":[\"function\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 2 definitions in lib/m.swift (8 lines, no grammar: line-based guesses)\n",
            },
        },
        // case 15
        .{
            .args = "{\"path\":\"lib\",\"symbols\":[\"nowhere\"]}",
            .bad = true,
            .want = &.{
                "no definition \"nowhere\" in lib (no file holds \"nowhere\")",
            },
        },
        // case 16
        .{
            .args = "{\"path\":\"a.odin\",\"kinds\":[\"widget\"],\"outline\":true}",
            .bad = true,
            .want = &.{
                "unknown kind \"widget\"; kinds: class, constant, enum, function, interfa" ++
                    "ce, macro, method, module, section, struct, type, union, variable",
            },
        },
        // case 17
        .{
            .args = "{\"path\":\"a.odin\",\"body\":true}",
            .bad = false,
            .want = &.{
                "helper · a.odin:4-6",
                "Thing · a.odin:8-10",
            },
        },
        // case 18
        .{
            .args = "{\"path\":\"lib/m.py\",\"body\":true}",
            .bad = false,
            .want = &.{
                "top · lib/m.py:4-5",
                "Box · lib/m.py:8-15",
            },
        },
        // case 19
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"functions\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 2 definitions in lib/m.c",
            },
        },
        // case 20
        .{
            .args = "{\"path\":\"a.odin\",\"kinds\":[\"procs\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in a.odin (10 lines, odin)\n",
                "  4-6,function,helper\n",
            },
        },
        // case 21
        .{
            .args = "{\"path\":\"lib/m.py\",\"kinds\":[\"Classes\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "  8-15,class,Box\n",
            },
        },
        // case 22
        .{
            .args = "{\"path\":\"a.odin\",\"symbols\":[\"nope\",\"zilch\"]}",
            .bad = true,
            .want = &.{
                "no definition \"nope\" in a.odin (3 definitions)",
                "no definition \"zilch\"",
            },
        },
        // case 24
        .{
            .args = "{\"path\":\"lib\",\"body\":true}",
            .bad = true,
            .want = &.{
                "is a folder",
            },
        },
        // case 26
        .{
            .args = "{\"path\":\".\",\"symbols\":[\"Thing\"],\"json\":true}",
            .bad = false,
            .want = &.{
                "{\"items\":[],\"ambiguous\":[{\"name\":\"Thing\",\"items\":[{\"path\":\"" ++
                    "a.odin\",\"name\":\"Thing\"",
            },
        },
        // The Python and C cases.
        .{
            .args = "{\"path\":\"lib/m.py\",\"symbols\":[\"top\",\"Box.put\",\"nope\"]}",
            .bad = false,
            .want = &.{
                "top · lib/m.py:4-5 · 2 lines + 1 doc line\n     3\t# Doc of top.\n",
                "Box.put · lib/m.py:14-15 · 2 lines\n    14\t    def put(self, x):\n",
                "no definition \"nope\" in lib/m.py (4 definitions); nearest:\n" ++
                    "top (function) lib/m.py:4-5",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.py\",\"kinds\":[\"class\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in lib/m.py (15 lines, python)\nshown: all\n" ++
                    "symbols[1]{lines,kind,name}:\n  8-15,class,Box\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.py\",\"kinds\":[\"method\"],\"body\":true}",
            .bad = false,
            .want = &.{
                "Box.get · lib/m.py:11-12 · 2 lines\n    11\t",
                "Box.put · lib/m.py:14-15 · 2 lines\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.c\",\"symbols\":[\"sum\",\"helper\"]}",
            .bad = false,
            .want = &.{
                "sum · lib/m.c:4-6 · 3 lines + 1 doc line\n     3\t// Doc of sum.\n",
                "helper · lib/m.c:12-12 · 1 line\n    12\tstatic void helper(void) {}\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"struct\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 1 definition in lib/m.c (12 lines, c)\n",
                "  8-10,struct,point\n",
            },
        },
        .{
            .args = "{\"path\":\".\",\"symbols\":[\"helper\",\"sum\",\"Thing\"]}",
            .bad = false,
            .want = &.{
                "sum · lib/m.c:4-6 · 3 lines + 1 doc line\n",
                "2 definitions of \"helper\"; name one with Parent.Name or path=\n" ++
                    "helper (function) a.odin:4-6\nhelper (function) lib/m.c:12-12\n",
                "2 definitions of \"Thing\"",
            },
        },
        .{
            .args = "{\"path\":\"lib\",\"symbols\":[\"Box.get\",\"Shape\"]}",
            .bad = false,
            .want = &.{
                "Box.get · lib/m.py:11-12 · 2 lines\n",
                "Shape · lib/m.ts:6-10 · 5 lines\n",
            },
        },
        .{
            .args = "{\"path\":\"lib\",\"kinds\":[\"function\"],\"outline\":true}",
            .bad = false,
            .want = &.{
                "summary: 4 definitions in 3 files under lib\nshown: all\n",
                "\"lib/m.c\"[2]{lines,kind,name}:\n  4-6,function,sum\n" ++
                    "  12-12,function,helper\n",
                "\"lib/m.py\"[1]:\n  4-5,function,top\n",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.py\",\"symbols\":[\"top\",\"nope\"],\"json\":true}",
            .bad = false,
            .want = &.{
                "{\"items\":[{\"path\":\"lib/m.py\",\"name\":\"top\",\"kind\":\"function\"," ++
                    "\"first\":3,\"last\":5,\"line\":4,\"signature\":\"def top(a):\"," ++
                    "\"label\":\"def top\",\"depth\":0,\"text\":\"# Doc of top.\\ndef top(a):" ++
                    "\\n    return a\"}],\"missing\":[{\"name\":\"nope\",\"nearest\":[{\"path\":" ++
                    "\"lib/m.py\",\"name\":\"top\"",
            },
        },
        .{
            .args = "{\"path\":\"lib/m.c\",\"kinds\":[\"function\"],\"body\":true,\"json\":true}",
            .bad = false,
            .want = &.{
                "\"name\":\"sum\"",
                "\"text\":\"// Doc of sum.\\nint sum(int a, int b) {\\n\\treturn a + b;\\n}\"",
                "\"name\":\"helper\"",
            },
        },
    };
    for (cases) |case| {
        const result = try fixture.call(files.read, case.args, false);
        errdefer std.debug.print("{s}\n<<{s}>>\n", .{ case.args, result.text });
        try testing.expectEqual(case.bad, result.failed);
        var at: usize = 0;
        for (case.want) |want| {
            const found = std.mem.find(u8, result.text[at..], want) orelse
                return error.TestUnexpectedResult;
            at += found + want.len;
        }
    }
}

// reference: src/harness/read_tags_support_test.odin:37
test "reference test_read_folder_incomplete_is_not_miss" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var name_buffer: [32]u8 = undefined;
    for (0..CANDIDATES_MAX + 1) |index| {
        const name = try std.mem.print(&name_buffer, "many/f{d:0>3}.odin", .{index});
        try fixture.put(name, "package a\nneedle :: proc() {}\n");
    }
    const many_args = [_][]const u8{
        "{\"path\":\"many\",\"symbol\":\"needle\"}",
        "{\"path\":\"many\",\"symbols\":[\"needle\"]}",
        "{\"path\":\"many\",\"symbol\":\"needle\",\"skeleton\":true}",
    };
    for (many_args) |args| {
        const many = try fixture.call(files.read, args, false);
        try testing.expect(many.failed);
        try testing.expect(std.mem.find(u8, many.text, "incomplete symbol search") != null);
        try testing.expect(std.mem.find(u8, many.details_json, "\"incomplete\":true") != null);
    }
    try fixture.put("fallback/a.swift", "// needle\n");
    const fallback = try fixture.call(
        files.read,
        "{\"path\":\"fallback\",\"symbol\":\"needle\"}",
        false,
    );
    try testing.expect(fallback.failed);
    try testing.expect(std.mem.find(u8, fallback.text, "absence is not established") != null);
    // A candidate with only line-based guesses beside the file that holds the definition.
    try fixture.put("guessed/a_test.swift", "// needle is used here\n");
    try fixture.put("guessed/b.swift", "func needle() {}\n");
    const guessed_args = [_][]const u8{
        "{\"path\":\"guessed\",\"symbol\":\"needle\"}",
        "{\"path\":\"guessed\",\"symbols\":[\"needle\"]}",
        "{\"path\":\"guessed\",\"symbol\":\"needle\",\"skeleton\":true}",
    };
    for (guessed_args) |args| {
        const guessed = try fixture.call(files.read, args, false);
        try testing.expect(!guessed.failed);
        try testing.expect(std.mem.find(u8, guessed.text, "func needle") != null);
        try testing.expect(std.mem.find(u8, guessed.text, "(note: incomplete symbol search: " ++
            "candidate guessed/a_test.swift has only line-based guesses") != null);
    }
    // A name a guessed candidate holds but none defines keeps the error.
    const here = try fixture.call(files.read, "{\"path\":\"guessed\",\"symbol\":\"here\"}", false);
    try testing.expect(here.failed);
    try testing.expect(std.mem.find(u8, here.text, "incomplete symbol search") != null);
    var stop: std.atomic.Value(bool) = .init(true);
    fixture.context.stop = &stop;
    const cancelled_read = try fixture.call(files.read, many_args[1], false);
    try testing.expect(cancelled_read.failed);
    try testing.expect(
        std.mem.find(u8, cancelled_read.details_json, "\"incomplete\":true") != null,
    );
}

test "read defs: a kinds body read over the read cap lists the rest with their ranges" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // The reference's fixture: 40 procedures of about 2 KB each.
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(arena, "package big\n");
    for (0..40) |index| {
        try big.print(arena, "\nbig_{d:0>2} :: proc() {{\n", .{index});
        for (0..40) |_| try big.appendSlice(
            arena,
            "\tx := \"padding padding padding padding padding\"\n",
        );
        try big.appendSlice(arena, "}\n");
    }
    try fixture.put("big.odin", big.items);
    const body_args = "{\"path\":\"big.odin\",\"kinds\":[\"function\"],\"body\":true}";
    const body = try fixture.call(files.read, body_args, false);
    try testing.expect(!body.failed);
    try testing.expect(body.text.len <= files.READ_TEXT_MAX + 4096);
    try testing.expect(std.mem.find(u8, body.text, "big_00 · big.odin:3-44 · 42 lines\n") != null);
    const note = std.mem.find(u8, body.text, " more definitions over the 50 KB read cap: " ++
        "read them with symbols=[...] or offset/limit]\nbig_") orelse 0;
    try testing.expect(note > 0);
    try testing.expect(std.mem.endsWith(u8, body.text, "big_39 (function) big.odin:1680-1721\n"));
    const named_args = "{\"path\":\"big.odin\",\"symbols\":[\"big_00\",\"big_39\"],\"json\":true}";
    const named = try fixture.call(files.read, named_args, false);
    try testing.expect(std.mem.find(u8, named.text, "\"name\":\"big_39\"") != null);
    try testing.expect(std.mem.find(u8, named.text, "\"more\"") == null);
    const listed_args = "{\"path\":\"big.odin\",\"kinds\":[\"function\"],\"body\":true," ++
        "\"json\":true}";
    const listed = try fixture.call(files.read, listed_args, false);
    // JSON escapes add to the text.
    try testing.expect(std.mem.find(
        u8,
        listed.text,
        ",\"more\":[{\"path\":\"big.odin\",\"name\":\"big_",
    ) != null);
    try testing.expect(listed.text.len <= files.READ_TEXT_MAX * 5 / 4);
    // A file over the outline size with a grammar: the outline.
    const outline = try fixture.call(files.read, "{\"path\":\"big.odin\"}", false);
    try testing.expect(std.mem.startsWith(u8, outline.text, "[big.odin is "));
    try testing.expect(std.mem.find(u8, outline.text, " KB, 1721 lines: its outline; full=true " ++
        "reads it all, symbols=[...] the definitions, offset/limit a range]\nsummary: 40 " ++
        "definitions in big.odin (odin)\nshown: all\nsymbols[40]{lines,kind,name}:\n" ++
        "  3-44,function,big_00\n") != null);
    // full=true, an offset or a file with no grammar: the lines.
    try fixture.put("big.txt", big.items);
    const line_args = [_][]const u8{
        "{\"path\":\"big.odin\",\"full\":true}",
        "{\"path\":\"big.odin\",\"offset\":1}",
        "{\"path\":\"big.txt\"}",
    };
    for (line_args) |args| {
        const lines = try fixture.call(files.read, args, false);
        try testing.expect(
            std.mem.find(u8, lines.text, "{line\ttext:raw}:\n  1\tpackage big\n") != null,
        );
    }
}

// reference: src/harness/read_tags_support_test.odin:10-28
test "reference test_read_outline_support_and_misses: receiver cases" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package a\nknown :: proc() {}\n");
    try fixture.put("b.kt", "fun known() {}\n");
    try fixture.put("c.sh", "known() { :; }\n");
    const miss = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"absent\"}", false);
    try testing.expect(miss.failed);
    try testing.expect(std.mem.startsWith(u8, miss.text, "no definition"));
    // A usable outline's real miss is not a capability failure.
    try testing.expectEqualStrings("", miss.details_json);
    const kotlin = try fixture.call(files.read, "{\"path\":\"b.kt\",\"symbol\":\"absent\"}", false);
    try testing.expect(kotlin.failed);
    try testing.expect(std.mem.find(u8, kotlin.text, "absence is not established") != null);
    try testing.expect(
        std.mem.find(u8, kotlin.details_json, "\"state\":\"missing_install\"") != null,
    );
    const shell_args = "{\"path\":\"c.sh\",\"outline\":true,\"json\":true}";
    const shell = try fixture.call(files.read, shell_args, false);
    try testing.expect(!shell.failed);
    try testing.expect(std.mem.startsWith(u8, shell.text, "["));
    try testing.expect(
        std.mem.find(u8, shell.details_json, "\"state\":\"no_upstream_outline\"") != null,
    );
}

test "read defs: a byte cut names the total and the next offset, a long line its length" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const lines = try arena.alloc(u8, 101 * 1000);
    for (0..1000) |index| {
        @memset(lines[index * 101 ..][0..100], 'y');
        lines[index * 101 + 100] = '\n';
    }
    try fixture.put("a", lines);
    const page = try fixture.call(files.read, "{\"path\":\"a\"}", false);
    try testing.expect(!page.failed);
    try testing.expect(std.mem.find(u8, page.text, " of 1000\ntext[") != null);
    try testing.expect(
        std.mem.find(u8, page.text, "[output cut at 51200 bytes; read on with offset=") != null,
    );
    const long = try arena.alloc(u8, 3000);
    @memset(long, 'z');
    try fixture.put("b", long);
    const cut = try fixture.call(files.read, "{\"path\":\"b\"}", false);
    try testing.expect(std.mem.find(u8, cut.text, "… [line cut: 2000 of 3000 bytes shown]\n" ++
        "[1 long lines cut at 2000 bytes; codemode read_all(path) gives the exact bytes]\n") != null);
}

// reference: src/harness/bounded_read_test.odin:232
test "read defs: bounded_read defaults, errors, direct cancel ignored, batch cancel before start" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // This reference directory has only the file "a".
    try fixture.tmp.dir.deleteTree(testing.io, "src");
    try fixture.put("a", "first\r\nsecond\n");
    // A checkout of its own: the miss hint looks for the same name in it, not in the live one.
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    // A direct read never checks the cancel flag; a batch checks it before the start.
    var stop: std.atomic.Value(bool) = .init(true);
    fixture.context.stop = &stop;
    const whole = "path: a\nlines: 1-2 of 2\ntext[2\t]{line\ttext:raw}:\n  1\tfirst\n  2\tsecond\n";
    const Case = struct { args: []const u8, failed: bool, text: []const u8 };
    const cases = [_]Case{
        .{ .args = "{\"path\":\"a\"}", .failed = false, .text = whole },
        .{
            .args = "{\"path\":\"a\",\"offset\":1.9,\"limit\":1.1}",
            .failed = false,
            .text = "path: a\nlines: 1-1 of 2\ntext[1\t]{line\ttext:raw}:\n  1\tfirst\n",
        },
        .{ .args = "{\"path\":\"a\",\"offset\":\"bad\",\"limit\":\"bad\"}", .failed = false, .text = whole },
        .{
            .args = "{\"path\":\".\"}",
            .failed = true,
            .text = ". is a folder, not a file: list it with ls{path=...} or " ++
                "find{pattern=\"dir/**/*.ext\"}",
        },
    };
    for (cases) |case| {
        const result = try fixture.call(files.read, case.args, false);
        try testing.expectEqual(case.failed, result.failed);
        try testing.expectEqualStrings(case.text, result.text);
    }
    const absent = try fixture.call(files.read, "{\"path\":\"absent\"}", false);
    try testing.expect(absent.failed);
    try testing.expectEqualStrings(
        "cannot read absent: Not_Exist\nNearest folder that exists: .. It has: a.",
        absent.text,
    );

    // Pre-cancelled batch: a single read call for "absent" never starts and returns
    // "cancelled before it started" (reference: src/harness/bounded_read_test.odin:250-257).
    const Native = @import("../agent/agent.zig");
    const History = @import("../agent/history.zig");
    const fake = @import("../providers/fake.zig");
    const Descriptor = @import("../providers/descriptor.zig").Descriptor;
    const FakeClock = @import("../clock.zig").FakeClock;
    const Harness = @import("harness.zig");
    const agent_tools = @import("agent_tools.zig");

    const PreCancel = struct {
        native: *Native,
        triggered: std.Io.Event = .unset,
        fn cancel(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.native.stop.store(true, .release);
            self.triggered.set(testing.io);
        }
    };
    const replies = [_]fake.Reply{
        .{ .script = .{
            .tool = "absent",
            .tool_name = "read",
            .tool_args = "{\"path\":\"absent\"}",
        } },
        .{ .script = .{ .text = "done" } },
    };
    var server = try fake.Server.init(testing.io, 0, &replies);
    defer server.deinit(testing.io, testing.allocator);
    var serving = try testing.io.concurrent(fake.Server.serve, .{ &server, testing.io, testing.allocator });
    defer serving.cancel(testing.io) catch |err| std.log.debug("bounded_read fake: {t}", .{err});
    var url_buf: [64]u8 = undefined;
    const descriptor: Descriptor = .{
        .id = "fake",
        .base_url = server.url(&url_buf),
        .auth = .bearer,
        .wire = .chat,
    };
    var clock: FakeClock = .{};
    clock.set_wall_ms(1_800_000_000_000);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = fixture.context.root,
        .home = fixture.context.root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = fixture.context.root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var native: Native = undefined;
    var pre_cancel: PreCancel = .{ .native = &native };
    native = .init(testing.allocator, testing.io, clock.clock(), .{
        .descriptor = &descriptor,
        .credential = .{ .secret = "test-key" },
        .model = "m",
        .session = "s_bounded_read",
        .parts = .{ .cwd = fixture.context.root, .date = "2026-12-01" },
        .secrets_refresh = .{ .context = &pre_cancel, .refresh_fn = PreCancel.cancel },
    });
    defer native.deinit();
    native.tools = agent_tools.of(&harness);
    const batch_agent = native.agent();
    try batch_agent.prompt(.{ .text = "read absent" });
    try pre_cancel.triggered.waitTimeout(testing.io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    try testing.expect(batch_agent.abort());
    try testing.expect(batch_agent.next() == null);
    const messages = native.history.items();
    try testing.expect(messages.len >= 3);
    const results = messages[2].blocks;
    try testing.expectEqual(@as(usize, 1), results.len);
    const first_line, _ = std.mem.cutScalar(u8, results[0].tool_result.parts[0].text, '\n') orelse
        .{ results[0].tool_result.parts[0].text, "" };
    try testing.expectEqualStrings(History.NOT_STARTED, first_line);
    try testing.expectEqualStrings("cancelled before it started", first_line);
    try testing.expect(results[0].tool_result.is_error);
}

test "read defs: a C struct field is a variable in the outline, a nested struct a struct" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("n.c", "struct outer {\n    struct inner {\n        int a;\n    } in;\n" ++
        "    int b;\n};\n\nint main(void) {\n    return 0;\n}\n");
    const outline = try fixture.call(files.read, "{\"path\":\"n.c\",\"outline\":true}", false);
    try testing.expectEqualStrings("summary: 6 definitions in n.c (10 lines, c)\nshown: all\n" ++
        "symbols[6]{lines,kind,name}:\n  1-6,struct,outer\n  2-4,variable,in\n" ++
        "  2-4,struct,inner\n  3-3,variable,a\n  5-5,variable,b\n  8-10,function,main\n", outline.text);
}
test "read defs: a member variable's outline row carries its type in a type column" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // The folder of the reference fixture holds only its two files.
    try fixture.tmp.dir.deleteTree(testing.io, "src");
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    try fixture.put("sub/b.odin", "package p\n\nhelper_two :: proc() {\n\tinner :: proc() {}\n}\n\n" ++
        "Thing :: struct {}\n");
    const one = try fixture.call(files.read, "{\"path\":\"a.odin\",\"outline\":true}", false);
    try testing.expectEqualStrings("summary: 3 definitions in a.odin (10 lines, odin)\nshown: all\n" ++
        "symbols[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n  8-10,struct,Thing,\n" ++
        "  9-9,variable,x,int\n", one.text);
    const folder = try fixture.call(files.read, "{\"path\":\".\",\"outline\":true}", false);
    try testing.expect(!folder.failed);
    // The whole text of the reference binary for the same folder.
    try testing.expectEqualStrings("summary: 6 definitions in 2 files under .\nshown: all\n" ++
        "\"a.odin\"[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n  8-10,struct,Thing,\n" ++
        "  9-9,variable,x,int\n\"sub/b.odin\"[3]:\n  3-5,function,helper_two,\n" ++
        "  4-4,function,inner,\n  7-7,struct,Thing,\n", folder.text);
}

// reference: src/harness/read_tags_test.odin:21
test "reference test_read_symbol" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.deleteTree(testing.io, "src");
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    try fixture.put("sub/b.odin", "package p\n\nhelper_two :: proc() {\n\tinner :: proc() {}\n" ++
        "}\n\nThing :: struct {}\n");
    const helper_args = "{\"path\":\"a.odin\",\"symbol\":\"helper\"}";
    const helper = try fixture.call(files.read, helper_args, false);
    try testing.expect(!helper.failed);
    try testing.expectEqualStrings("helper · a.odin:4-6 · 3 lines + 1 doc line\n" ++
        "     3\t// Doc of helper.\n     4\thelper :: proc(n: int) -> int {\n" ++
        "     5\t\treturn n * 2\n     6\t}\n", helper.text);
    const upper =
        try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"HELPER\"}", false);
    try testing.expect(!upper.failed);
    try testing.expectEqualStrings(helper.text, upper.text);
    const lower = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"thing\"}", false);
    try testing.expect(!lower.failed);
    try testing.expectEqualStrings("2 definitions of \"thing\"; name one with Parent.Name or " ++
        "path=\nThing (struct) a.odin:8-10\nThing (struct) sub/b.odin:7-7\n", lower.text);
    const exact = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"Thing\"}", false);
    try testing.expect(!exact.failed);
    try testing.expectEqualStrings("2 definitions of \"Thing\"; name one with Parent.Name or " ++
        "path=\nThing (struct) a.odin:8-10\nThing (struct) sub/b.odin:7-7\n", exact.text);
    const part = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"elp\"}", false);
    try testing.expect(!part.failed);
    try testing.expect(std.mem.startsWith(u8, part.text, "helper · a.odin:4-6 · 3 lines + " ++
        "1 doc line  [no exact \"elp\"]\n     3\t"));
    const held = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"help\"}", false);
    try testing.expect(!held.failed);
    try testing.expect(std.mem.startsWith(u8, held.text, "no definition named \"help\"; 2 names " ++
        "hold it (symbol= one of them):\nhelper (function) a.odin:4-6\n" ++
        "helper_two (function) sub/b.odin:3-5\n"));
    const nested = try fixture.call(files.read, "{\"path\":\"sub\",\"symbol\":\"helper_two.inner\"}", false);
    try testing.expect(!nested.failed);
    try testing.expect(std.mem.startsWith(u8, nested.text, "helper_two.inner · sub/b.odin:4-4 · 1 line\n     4\t"));
    const near = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"helpr\"}", false);
    try testing.expect(near.failed);
    try testing.expect(std.mem.find(u8, near.text, "no definition \"helpr\" in a.odin") != null);
    try testing.expect(std.mem.find(u8, near.text, "nearest:\nhelper (function) a.odin:4-6\n" ++
        "hint: codemode where{text=\"helpr\"}") != null);
    const nowhere = try fixture.call(files.read, "{\"path\":\".\",\"symbol\":\"nowhere\"}", false);
    try testing.expect(nowhere.failed);
    try testing.expect(std.mem.find(u8, nowhere.text, "no file holds") != null);
    const outline = try fixture.call(files.read, "{\"path\":\"a.odin\",\"outline\":true}", false);
    try testing.expectEqualStrings("summary: 3 definitions in a.odin (10 lines, odin)\n" ++
        "shown: all\nsymbols[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n" ++
        "  8-10,struct,Thing,\n  9-9,variable,x,int\n", outline.text);
    const region = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":5}", false);
    try testing.expectEqualStrings("helper · a.odin:4-6 · 3 lines + 1 doc line\n" ++
        "  helper :: proc(n: int) -> int", region.text);
    const outside = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":7}", false);
    try testing.expect(std.mem.find(u8, outside.text, "outside every definition") != null);
    const structured = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"helper\",\"json\":true}", false);
    try testing.expectEqualStrings("[{\"path\":\"a.odin\",\"name\":\"helper\",\"kind\":\"function\"," ++
        "\"first\":3,\"last\":6,\"line\":4,\"signature\":\"helper :: proc(n: int) -> int\"," ++
        "\"label\":\"helper proc\",\"depth\":0}]", structured.text);
    const folder = try fixture.call(files.read, "{\"path\":\".\",\"outline\":true}", false);
    try testing.expect(!folder.failed);
    try testing.expect(std.mem.startsWith(u8, folder.text, "summary: 6 definitions in 2 files under .\nshown: all\n" ++
        "\"a.odin\"[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n"));
    try testing.expect(std.mem.find(u8, folder.text, "\n\"sub/b.odin\"[3]:\n" ++
        "  3-5,function,helper_two,\n  4-4,function,inner,\n") != null);
    const folder_region = try fixture.call(files.read, "{\"path\":\"sub\",\"region\":3}", false);
    try testing.expect(folder_region.failed);
    try testing.expect(std.mem.find(u8, folder_region.text, "is a folder") != null);
    const body = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"Thing\",\"body\":true}", false);
    try testing.expect(!body.failed);
    try testing.expect(std.mem.startsWith(u8, body.text, "Thing · a.odin:8-10 · 3 lines\n"));
    const union_result = try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"Thing\",\"symbols\":[\"helper\"]}", false);
    try testing.expect(!union_result.failed);
    try testing.expect(std.mem.startsWith(u8, union_result.text, "Thing · a.odin:8-10"));
    try testing.expect(std.mem.find(u8, union_result.text, "\nhelper · a.odin:4-6") != null);
    const skeleton = try fixture.call(files.read, "{\"path\":\"a.odin\",\"skeleton\":true}", false);
    try testing.expect(!skeleton.failed);
    try testing.expect(std.mem.startsWith(u8, skeleton.text, "summary: 3 definitions in a.odin"));
}

test "read defs: skeleton=true without a symbol reads the outline" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    const outline = try fixture.call(files.read, "{\"path\":\"a.odin\",\"skeleton\":true}", false);
    try testing.expect(!outline.failed);
    try testing.expectEqualStrings("summary: 3 definitions in a.odin (10 lines, odin)\n" ++
        "shown: all\nsymbols[3]{lines,kind,name,type:raw}:\n  4-6,function,helper,\n" ++
        "  8-10,struct,Thing,\n  9-9,variable,x,int\n", outline.text);
}

test "read defs: a region read ends at the signature, with no newline after it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package p\n\n// Doc of helper.\nhelper :: proc(n: int) -> int {\n" ++
        "\treturn n * 2\n}\n\nThing :: struct {\n\tx: int,\n}\n");
    const inside = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":5}", false);
    try testing.expectEqualStrings("helper · a.odin:4-6 · 3 lines + 1 doc line\n" ++
        "  helper :: proc(n: int) -> int", inside.text);
    const outside = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":7}", false);
    try testing.expectEqualStrings("a.odin:7 is outside every definition (3 in the file; " ++
        "outline=true lists them)", outside.text);
}

test "read defs: a region read shows a header over several lines as one line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package p\n\nensure :: proc(\n\ts: int,\n\tlast := false,\n" ++
        ") -> int {\n\treturn s\n}\n");
    const result = try fixture.call(files.read, "{\"path\":\"a.odin\",\"region\":7}", false);
    try testing.expectEqualStrings("ensure · a.odin:3-8 · 6 lines\n" ++
        "  ensure :: proc( s: int, last := false, ) -> int", result.text);
}

test "read defs: a skeleton shows a child header over several lines as one line" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("b.zig", "pub const S = struct {\n    pub fn add(\n        a: u32,\n" ++
        "        b: u32,\n    ) u32 {\n        return a + b;\n    }\n};\n");
    const result = try fixture.call(
        files.read,
        "{\"path\":\"b.zig\",\"symbol\":\"S\",\"skeleton\":true}",
        false,
    );
    try testing.expectEqualStrings("S · b.zig:1-8 · 8 lines [skeleton: children by " ++
        "declaration, bodies elided]\n     1\tpub const S = struct {\n" ++
        "     2\t    pub fn add( a: u32, b: u32, ) u32  … 3-7\n     8\t};\n", result.text);
}

test "read defs: a decorated definition starts at its decorator, a doc comment stays apart" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("a.odin", "package a\n\n// Doc.\n@(private)\nhidden :: proc() {\n}\n");
    try fixture.put("b.py", "import functools\n\n@functools.cache\ndef cached(x):\n    return x\n");
    const odin = try fixture.call(files.read, "{\"path\":\"a.odin\",\"outline\":true}", false);
    try testing.expect(std.mem.find(u8, odin.text, "\n  4-6,function,hidden\n") != null);
    const hidden =
        try fixture.call(files.read, "{\"path\":\"a.odin\",\"symbol\":\"hidden\"}", false);
    try testing.expect(std.mem.startsWith(u8, hidden.text, "hidden · a.odin:4-6 · 3 lines + " ++
        "1 doc line\n     3\t// Doc.\n"));
    const python = try fixture.call(files.read, "{\"path\":\"b.py\",\"outline\":true}", false);
    try testing.expect(std.mem.find(u8, python.text, "\n  3-5,function,cached\n") != null);
    const cached = try fixture.call(files.read, "{\"path\":\"b.py\",\"symbol\":\"cached\"}", false);
    try testing.expect(std.mem.startsWith(u8, cached.text, "cached · b.py:3-5 · 3 lines\n" ++
        "     3\t@functools.cache\n"));
}

test "read defs: a symbol read stops at the 50 KB cap after the line that crosses it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, "\n\ndef huge():\n");
    for (0..2000) |_|
        try data.appendSlice(
            testing.allocator,
            "    x = 'padding padding padding padding padding'\n",
        );
    try fixture.put("big.py", data.items);
    const result = try fixture.call(files.read, "{\"path\":\"big.py\",\"symbol\":\"huge\"}", false);
    try testing.expect(std.mem.endsWith(u8, result.text, "\n   901\t    x = 'padding padding " ++
        "padding padding padding'\n[cut at the 50 KB read cap: lines 3-901 shown, 1102 of 2001 " ++
        "left out; read on with offset=902]\n"));
    data.clearRetainingCapacity();
    try data.appendSlice(testing.allocator, "package big\n\nhuge :: proc() {\n");
    for (0..2000) |_|
        try data.appendSlice(
            testing.allocator,
            "\tx := \"padding padding padding padding padding\"\n",
        );
    try data.appendSlice(testing.allocator, "}\n");
    try fixture.put("big.odin", data.items);
    const odin = try fixture.call(files.read, "{\"path\":\"big.odin\",\"symbol\":\"huge\"}", false);
    try testing.expect(std.mem.endsWith(u8, odin.text, "\n[cut at the 50 KB read cap: lines " ++
        "3-933 shown, 1071 of 2002 left out; read on with offset=934]\n"));
}

test "read defs: a folder symbol found in a file without a grammar ends with the grammar hint" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("guessed/a_test.swift", "// needle is used here\n");
    try fixture.put("guessed/b.swift", "func needle() {}\n");
    const hint = "hint: swift grammar is not installed; fix: ask the user to press Install for " ++
        "swift on the grammar notice above the composer; line-based guesses do not establish " ++
        "symbol absence";
    const note = "(note: incomplete symbol search: candidate guessed/a_test.swift has only " ++
        "line-based guesses; symbol absence is not established; swift grammar is not " ++
        "installed; fix: ask the user to press Install for swift on the grammar notice above " ++
        "the composer; line-based guesses do not establish symbol absence; other definitions " ++
        "may be missed)";
    const expected = "needle · guessed/b.swift:1-1 · 1 line\n     1\tfunc needle() {}\n\n" ++
        hint ++ "\n" ++ note;
    for ([_][]const u8{
        "{\"path\":\"guessed\",\"symbol\":\"needle\"}",
        "{\"path\":\"guessed\",\"symbols\":[\"needle\"]}",
    }) |args| {
        const result = try fixture.call(files.read, args, false);
        try testing.expectEqualStrings(expected, result.text);
    }
}

// reference: src/harness/prompt_read_test.odin:8
test "reference test_prompt_read_source_bounds" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.deleteTree(testing.io, "src");
    const arena = fx.arena_state.allocator();
    const src = "package a\nhelper :: proc() { /* BOUNDED_BODY */ }\n";
    try fx.put("a.odin", src);
    const full = try std.fs.path.join(arena, &.{ fx.context.root, "a.odin" });
    var budget: u32 = src.len - 1;
    const short = try read_source(arena, &fx.context, full, &budget);
    try testing.expect(short == .failure);
    try testing.expect(short.failure.text.len > 0);
    try testing.expectEqual(0, budget);
    const large = try arena.alloc(u8, src.len + EAGER_FILE_BYTES_MAX);
    @memcpy(large[0..src.len], src);
    @memset(large[src.len..], ' ');
    try fx.put("large.odin", large);
    budget = 4 * EAGER_FILE_BYTES_MAX;
    const folder_args = "{\"path\":\".\",\"symbols\":[\"helper\"],\"json\":true}";
    const folder = try read_mention(arena, &fx.context, Args.parse(arena, folder_args), &budget);
    try testing.expect(folder.failed);
    try testing.expect(std.mem.find(u8, folder.text, "incomplete symbol search") != null);
    try testing.expect(std.mem.find(u8, folder.text, "large source") != null);

    try fx.put("snapshot/a.odin", src);
    var local = fx.context;
    local.root = try std.fs.path.join(arena, &.{ fx.context.root, "snapshot" });
    const args = Args.parse(arena, "{\"path\":\"a.odin\",\"symbols\":[\"helper\"],\"json\":true}");
    var shape = shape_of(args, true, true);
    shape.tree = true;
    var sources: std.ArrayList(Source) = .empty;
    var defs: std.ArrayList(Entry) = .empty;
    const names: []const []const u8 = &.{"helper"};
    const finder = fx.trees.finder();
    budget = EAGER_FILE_BYTES_MAX;
    const failure = try collect(
        arena,
        &local,
        finder,
        local.root,
        names,
        shape,
        &budget,
        &sources,
        &defs,
        null,
    );
    try testing.expectEqual(null, failure);
    const replacement = try arena.alloc(u8, EAGER_FILE_BYTES_MAX + 2);
    replacement[0] = 0;
    @memset(replacement[1..], 'x');
    try fx.put("snapshot/a.odin", replacement);
    const snapshot = try answer(
        arena,
        &local,
        finder,
        names,
        .{},
        sources.items,
        defs.items,
        ".",
        shape,
        false,
    );
    try testing.expect(!snapshot.failed);
    try testing.expect(std.mem.find(u8, snapshot.details_json, "BOUNDED_BODY") != null);
    budget = EAGER_FILE_BYTES_MAX;
    const explicit = try read_mention(arena, &local, args, &budget);
    try testing.expect(explicit.failed);
    try testing.expect(std.mem.find(u8, explicit.text, "large source") != null);
}

// reference: src/harness/read_shape_test.odin:20
test "reference test_read_skeleton_callees" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.deleteTree(testing.io, "src");
    try fx.put("a.odin", "package a\n\ntwice :: proc(n: int) -> int {\n\treturn n * 2\n}\n" ++
        "\nouter :: proc(n: int) -> int {\n\tinner :: proc(k: int) -> int {\n" ++
        "\t\treturn twice(k)\n\t}\n\treturn inner(n) // twice\n}\n");
    try fx.put("s.py", "def norm(k):\n    return k\n\nclass Store:\n" ++
        "    def get(self, key):\n        return norm(key)\n\n" ++
        "    def put(self, key):\n        self.get(key)\n");
    try fx.put("r.ts", "function clamp(n: number) {\n  return n\n}\n" ++
        "export function run(n: number) {\n  return clamp(n) + 'clamp'.length\n}\n");
    const unavailable = "callees unavailable: outline queries do not provide call references; " ++
        "use a configured LSP for semantic navigation\n";
    const elided = " [skeleton: children by declaration, bodies elided]\n";
    const Case = struct {
        args: []const u8,
        prefix: []const u8,
        suffix: []const u8 = "",
        exact: bool = false,
        bad: bool = false,
    };
    const cases = [_]Case{
        .{
            .args = "{\"path\":\"a.odin\",\"symbol\":\"outer\",\"skeleton\":true}",
            .prefix = "outer · a.odin:7-12 · 6 lines" ++ elided ++
                "     7\touter :: proc(n: int) -> int {\n" ++
                "     8\t\tinner :: proc(k: int) -> int  … 9-10\n" ++
                "    11\t\treturn inner(n) // twice\n    12\t}\n",
            .exact = true,
        },
        .{
            .args = "{\"path\":\"a.odin\",\"symbol\":\"outer\",\"callees\":true}",
            .prefix = "outer · a.odin:7-12 · 6 lines\n     7\touter",
            .suffix = "    12\t}\n" ++ unavailable,
        },
        .{
            .args = "{\"path\":\"s.py\",\"symbol\":\"Store\",\"skeleton\":true,\"callees\":true}",
            .prefix = "Store · s.py:4-9 · 6 lines" ++ elided ++
                "     4\tclass Store:\n     5\t    def get(self, key):  … 6\n" ++
                "     7\t\n     8\t    def put(self, key):  … 9\n" ++ unavailable,
            .exact = true,
        },
        .{
            .args = "{\"path\":\"r.ts\",\"symbol\":\"run\",\"skeleton\":true,\"callees\":true}",
            .prefix = "run · r.ts:4-6 · 3 lines" ++ elided ++
                "     4\texport function run(n: number) {\n\t… body elided (5-6)\n" ++
                unavailable,
            .exact = true,
        },
        .{
            .args = "{\"path\":\"r.ts\",\"symbol\":\"clamp\",\"callees\":true}",
            .prefix = "",
            .suffix = unavailable,
        },
        .{
            .args = "{\"path\":\"s.py\",\"symbol\":\"nope\",\"skeleton\":true}",
            .prefix = "no definition \"nope\"",
            .bad = true,
        },
    };
    for (cases) |case| {
        const result = try fx.call(files.read, case.args, false);
        errdefer std.debug.print("{s}\n{s}\n", .{ case.args, result.text });
        try testing.expectEqual(case.bad, result.failed);
        if (case.exact) {
            try testing.expectEqualStrings(case.prefix, result.text);
        } else {
            try testing.expect(std.mem.startsWith(u8, result.text, case.prefix));
            try testing.expect(std.mem.endsWith(u8, result.text, case.suffix));
        }
    }
}
