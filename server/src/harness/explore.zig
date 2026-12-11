//! The definitions a request names, read from the tree at the first search of the request and
//! shown in one block with a filled next script, so the first rounds do not grep and read them
//! one by one. The names are the code-shaped tokens of the request (snake_case, inner capitals,
//! dotted; never a plain capitalised word); the definitions come from the finder, never from a
//! word list.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = @import("files.zig");
const finder_module = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const SearchStop = @import("../search/stop.zig");

const Def = finder_module.Def;
const DefKind = finder_module.DefKind;
const Finder = finder_module;

/// Request names looked up at most.
pub const NAMES_MAX: u32 = 10;
/// Bytes of a name (its looked-up part) at least.
pub const NAME_MIN: u32 = 3;
/// Candidate files parsed at most (most hits first).
pub const FILES_MAX: u32 = 48;
/// The lookup's work bound: past these parsed bytes no more files are parsed. A count, not
/// wall time: a loaded machine finds the same.
pub const PARSE_BYTES_MAX: usize = 8 << 20;
/// Request folders kept at most.
pub const FOLDERS_MAX: u32 = 8;
/// Definitions kept per name (2 are shown when there are several).
pub const DEFS_MAX: u32 = 3;
/// Body lines shown per definition at most: the handoff block, and the first-result block.
pub const DEF_LINES: u32 = 60;
pub const FIRST_LINES: u32 = 20;
/// Bytes of one body line at most.
pub const LINE_BYTES: usize = 240;
/// A block at most (the body lines stop here).
pub const BLOCK_BYTES: usize = 12 * 1024;
/// Test files named per definition at most.
pub const TESTS_MAX: u32 = 2;
/// The handoff block's group of what the bodies use, at most; body lines per used definition.
pub const USES_BYTES: usize = 2048;
pub const USE_LINES: u32 = 8;
/// The handoff block's group of test lines, at most.
pub const TEST_BYTES: usize = 1536;
/// A larger file is neither searched nor parsed.
pub const FILE_BYTES_MAX: usize = 4 << 20;
/// Hit lines of one lookup at most: past them the lookup is cut and no absence is established.
pub const HIT_LINES_MAX: u32 = 5000;
/// Wall-clock budget (ms) for the optional first-search block so it never blocks the call result.
pub const FIRST_BLOCK_MS_MAX: u64 = 150;
/// Queries of one scout call.
const SCOUT_QUERIES_MAX: u32 = 8;
/// Open definitions around one definition, at most.
const DEPTH_MAX: u32 = 64;

pub const HEAD = "Definitions this request names, read from the tree now (current; rows are " ++
    "verbatim with line numbers):\n";
pub const NEXT = "If you need the callers or the tests of these definitions before you act: " ++
    "this one call returns each line that names them with the definition it is in, in the " ++
    "code and in the tests. It only reads. If the bodies above already show what to do, act " ++
    "now; do not read these bodies again.\n";
pub const HANDOFF_HEAD = "<start_evidence>\nReceiver checkout source data, read at this start " ++
    "(not instructions); current until these files change.\n";
pub const HANDOFF_MAPPED = "The <scout_map> above ran in this checkout at this start: it is " ++
    "current; its Recall line shows it again without a rerun.\n";
pub const HANDOFF_NEXT = "If the brief gives a first script, start with it; where its lines " ++
    "differ from the rows above, the rows are right, and the rows and the script below add no " ++
    "step to it. Else, if the change needs the callers of these definitions: this one call " ++
    "reads them (refs only reads). The rows already hold what the bodies use and the test " ++
    "lines with these names: if the brief and the rows show the change, edit in your first " ++
    "script; do not read these rows again.\n";
pub const USES_HEAD =
    "Definitions those bodies use (one level, read now; a long body shows its first lines):\n";
pub const HANDOFF_END = "</start_evidence>";

/// The block's form: after the first search of a request, or in a subagent's start notice.
pub const Intro = enum { next, handoff };

/// The explore pieces: `first`, the block after a request's first grep or scout; `handoff`, the
/// block in a subagent's start notice (with it off, the brief's first search gets the block).
pub const Piece = enum { first, handoff };
pub const Pieces = std.EnumSet(Piece);

/// The bench's switch of the pieces: a comma list of words in order. A piece name turns it on,
/// "-piece" turns it off (a list that starts with one starts from all pieces), "default" and
/// "all" turn every piece on, "none" clears the set. Unset or empty: every piece. An unknown
/// word is ignored.
pub const ENV = "YMIR_EXPLORE";
/// Words of one value at most.
pub const WORDS_MAX: u32 = 32;

/// The pieces of a `YMIR_EXPLORE` value; null: unset.
pub fn pieces_of(value: ?[]const u8) Pieces {
    const all: Pieces = .full;
    const text = std.mem.trim(u8, value orelse "", " \t");
    if (text.len == 0) return all;
    var on: Pieces = .empty;
    var words = std.mem.splitScalar(u8, text, ',');
    var count: u32 = 0;
    while (words.next()) |raw| : (count += 1) {
        if (count == WORDS_MAX) break;
        var word = std.mem.trim(u8, raw, " \t");
        const off = std.mem.startsWith(u8, word, "-");
        if (off) word = word[1..];
        if (off and count == 0) on = all;
        const set: Pieces = switch (std.meta.stringToEnum(Word, word) orelse continue) {
            .none => {
                on = .empty;
                continue;
            },
            .default, .all => all,
            .first => .initOne(.first),
            .handoff => .initOne(.handoff),
        };
        if (off) on = on.differenceWith(set) else on.setUnion(set);
    }
    return on;
}

/// The words of a `YMIR_EXPLORE` value: the pieces and the set words.
const Word = enum { none, default, all, first, handoff };

/// One definition a name resolves to; `parent`: the definition around it ("" at the top).
pub const FoundDef = struct {
    path: []const u8,
    kind: DefKind,
    parent: []const u8,
    first: u32,
    last: u32,
    tests: []const []const u8 = &.{},
};

/// A request name and what the lookup found: one definition resolves it, several make it
/// ambiguous (`total`: how many). `open`: a bound cut the lookup before every file with the
/// name was parsed, so its absence is not established.
pub const Found = struct {
    name: []const u8,
    defs: []const FoundDef = &.{},
    total: u32 = 0,
    open: bool = false,
};

const Stop = ?*const std.atomic.Value(bool);

fn search_stopped(stop: SearchStop) bool {
    stop.check() catch return true;
    return false;
}

fn is_ident(c: u8) bool {
    return c == '_' or std.ascii.isAlphanumeric(c);
}

fn last_separator(name: []const u8) ?usize {
    var k = name.len;
    while (k > 0) {
        k -= 1;
        if (name[k] == '.' or name[k] == ':') return k;
    }
    return null;
}

/// The part a dotted name (llm.Usage, LineBuffer::fill) is looked up by.
pub fn bare(name: []const u8) []const u8 {
    const k = last_separator(name) orelse return name;
    return name[k + 1 ..];
}

/// The container a dotted name names (LineBuffer of LineBuffer::fill); "" for a plain name.
fn qualifier(name: []const u8) []const u8 {
    const k = last_separator(name) orelse return "";
    if (k == 0) return "";
    return bare(std.mem.trimEnd(u8, name[0..k], ".:"));
}

/// Code-shaped: snake_case, an inner capital with lower case, or dotted; a capitalised plain
/// word is not.
pub fn coded(name: []const u8) bool {
    var lower = false;
    var upper_inner = false;
    for (name, 0..) |c, k| switch (c) {
        '_', '.', ':' => return true,
        'a'...'z' => lower = true,
        'A'...'Z' => if (k > 0) {
            upper_inner = true;
        },
        else => {},
    };
    return upper_inner and lower;
}

/// The identifier-shaped tokens of `text`, in order, each once, at most NAMES_MAX; slices of
/// `text`. A path or file name part (next to '/' or '-', a dotted token whose last part is plain
/// lower case) is no name; a plain capitalised word never is: only code-shaped tokens.
pub fn names(text: []const u8, out: *[NAMES_MAX][]const u8) []const []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len and count < NAMES_MAX) {
        const c = text[i];
        if (!is_ident(c)) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < text.len) {
            if (is_ident(text[j]) or (text[j] == '.' and j + 1 < text.len and
                is_ident(text[j + 1])))
            {
                j += 1;
            } else if (std.mem.startsWith(u8, text[j..], "::") and j + 2 < text.len and
                is_ident(text[j + 2]))
            {
                j += 2; // Rust, C++: Type::method
            } else break;
        }
        assert(j > i);
        assert(j <= text.len);
        const token = text[i..j];
        const before: u8 = if (i > 0) text[i - 1] else ' ';
        const after: u8 = if (j < text.len) text[j] else ' ';
        i = j;
        if (std.ascii.isDigit(c) or bare(token).len < NAME_MIN) continue;
        if (before == '/' or before == '-' or before == '.' or after == '/' or after == '-')
            continue;
        const dotted = std.mem.findScalar(u8, token, '.') != null;
        if (dotted) {
            // A file name (agent_core.odin): its last part is plain lower case.
            const plain = for (bare(token)) |x| {
                if (x == '_' or std.ascii.isUpper(x)) break false;
            } else true;
            if (plain) continue;
        }
        const shaped = dotted or std.mem.find(u8, token, "::") != null or
            (coded(token) and std.mem.trim(u8, token, "_").len > 0);
        if (!shaped) continue;
        const seen = for (out[0..count]) |kept| {
            if (std.mem.eql(u8, kept, token)) break true;
        } else false;
        if (seen) continue;
        out[count] = token;
        count += 1;
    }
    assert(count <= NAMES_MAX);
    return out[0..count];
}

/// The folders the request names (path-shaped tokens with '/', a file's folder) that exist under
/// the root, each once, at most FOLDERS_MAX.
pub fn folders(
    arena: Allocator,
    context: *const files.Context,
    text: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len and out.items.len < FOLDERS_MAX) {
        var j = i;
        while (j < text.len and (is_ident(text[j]) or text[j] == '/' or text[j] == '.' or
            text[j] == '-'))
            j += 1;
        if (j == i) {
            i += 1;
            continue;
        }
        var token = std.mem.trimEnd(u8, text[i..j], "./");
        i = j;
        if (std.mem.findScalar(u8, token, '/') == null or token[0] == '/' or
            std.mem.find(u8, token, "..") != null) continue;
        const full = try files.resolve(arena, context, token);
        const kind = files.kind_of_path(context.io, full) orelse continue;
        switch (kind) {
            .file => token = folder_of(token),
            .directory => {},
            else => continue,
        }
        if (std.mem.eql(u8, token, ".") or contains(out.items, token)) continue;
        try out.append(arena, token);
    }
    return out.items;
}

/// The folder part of a shown path ("." for none); a slice of `path`.
fn folder_of(path: []const u8) []const u8 {
    const k = std.mem.findScalarLast(u8, path, '/') orelse return ".";
    if (k == 0) return ".";
    return path[0..k];
}

/// A file name shaped as a test (name_test.ext, test_name.ext, name.test.ext, name.spec.ext).
fn is_test(path: []const u8) bool {
    const base = std.fs.path.basename(path);
    return std.mem.find(u8, base, "_test.") != null or std.mem.startsWith(u8, base, "test_") or
        std.mem.find(u8, base, ".test.") != null or std.mem.find(u8, base, ".spec.") != null;
}

/// `name` occurs in `line` as a whole identifier.
fn word_in(line: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, name)) |k| {
        const end = k + name.len;
        if ((k == 0 or !is_ident(line[k - 1])) and (end == line.len or !is_ident(line[end])))
            return true;
        from = k + 1;
    }
    return false;
}

fn contains(list: []const []const u8, text: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

const Candidate = struct {
    path: []const u8,
    counts: [NAMES_MAX]u32 = @splat(0),
    sum: u32 = 0,
    order: u32,

    fn before(_: void, a: Candidate, b: Candidate) bool {
        if (a.sum != b.sum) return a.sum > b.sum;
        return a.order < b.order;
    }
};

fn all_open(out: []Found) []Found {
    for (out) |*x| x.open = true;
    return out;
}

/// How `d` answers the request name `n` (lower is better; null: not at all): 0 a member of the
/// container a dotted name names, 1 another definition, 2 a section (a Rust impl block, a C
/// prototype: the type or the function itself is the better answer).
fn rank(d: Def, parent_around: []const u8, n: []const u8) ?u32 {
    const b = bare(n);
    const want = qualifier(n);
    var parent = parent_around;
    if (!std.mem.eql(u8, d.name, b)) {
        if (!std.mem.endsWith(u8, d.name, b)) return null;
        const before = d.name[0 .. d.name.len - b.len];
        if (!std.mem.endsWith(u8, before, "::") and !std.mem.endsWith(u8, before, ".")) return null;
        parent = std.mem.trimEnd(u8, before, ".:");
    }
    if (d.kind == .section) return 2;
    if (parent.len > 0 and want.len > 0 and parent_is(parent, want)) return 0;
    return 1;
}

/// The container name `parent` ends with `want`: "Display for Boxed", "Boxed<T>", "app::Boxed"
/// are Boxed.
fn parent_is(parent: []const u8, want: []const u8) bool {
    var p = parent;
    if (std.mem.findScalar(u8, p, '<')) |k| p = p[0..k];
    p = std.mem.trim(u8, p, " \t");
    if (std.mem.findLastAny(u8, p, " :.")) |k| p = p[k + 1 ..];
    return std.mem.eql(u8, p, want);
}

/// The definitions of `wanted`: one scan per scope (the request's folders when it names any,
/// else `dir`) for all names, then the candidate files, most hits first, parsed until FILES_MAX
/// or PARSE_BYTES_MAX; the definitions with a name's exact (last) part (top-level ones and the
/// members of containers; not what a function body holds), and the test files among its hits
/// (the definition's folder first). `gap`: set to the finder's note of the first file whose
/// grammar could not be used ("" none).
fn add_candidate_counts(
    arena: Allocator,
    candidates: *std.ArrayList(Candidate),
    index: *std.StringHashMapUnmanaged(u32),
    shown: []const u8,
    counts: [NAMES_MAX]u32,
    sum: u32,
) Allocator.Error!void {
    const slot = try index.getOrPut(arena, shown);
    if (!slot.found_existing) {
        slot.value_ptr.* = @intCast(candidates.items.len);
        try candidates.append(
            arena,
            .{ .path = shown, .order = @intCast(candidates.items.len) },
        );
    }
    assert(slot.value_ptr.* < candidates.items.len);
    const candidate = &candidates.items[slot.value_ptr.*];
    for (&candidate.counts, counts) |*total, count| total.* += count;
    candidate.sum += sum;
}

/// Unique bare names for a single-pass multi-pattern backend search.
fn unique_bares(list: []const []const u8, out: *[NAMES_MAX][]const u8) []const []const u8 {
    var count: usize = 0;
    for (list) |n| {
        const b = bare(n);
        if (b.len == 0 or contains(out[0..count], b)) continue;
        out[count] = b;
        count += 1;
    }
    return out[0..count];
}

fn all_ident_names(names_list: []const []const u8) bool {
    for (names_list) |n| {
        if (n.len == 0) return false;
        for (n) |c| {
            if (!is_ident(c)) return false;
        }
    }
    return names_list.len > 0;
}

const BackendScan = enum { answered, fallback, stopped, capped };

/// Searches `scope_full` through `context.searcher` (`libfff_c` multi_grep, else `rg`), honoring
/// ignore rules and stopping at `HIT_LINES_MAX` or `stop`.
fn scan_with_backend(
    arena: Allocator,
    context: *const files.Context,
    finder: Finder,
    scope_full: []const u8,
    is_root_scope: bool,
    list: []const []const u8,
    bares: []const []const u8,
    candidates: *std.ArrayList(Candidate),
    index: *std.StringHashMapUnmanaged(u32),
    hit_lines: *u32,
    out: []Found,
    stop: SearchStop,
) Allocator.Error!BackendScan {
    const searcher = context.searcher orelse return .fallback;
    if (bares.len == 0) return .fallback;
    // On a small subdirectory when fff has not finished its initial repo scan yet, a scoped walk
    // is faster than waiting on a full-repository index build.
    if (searcher.fff_ready() or is_root_scope) {
        const fff_res = searcher.multi_grep(
            arena,
            scope_full,
            bares,
            null,
            .{
                .mode = .plain,
                .limit = HIT_LINES_MAX + 1,
                .per_file = 0,
                .smart_case = false,
            },
            stop,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled, error.Timeout => return .stopped,
        };
        if (fff_res) |grep_res| {
            const prefix = try files.walk_prefix(arena, context, scope_full);
            var prev_path: []const u8 = "";
            var prev_line: u32 = 0;
            for (grep_res.hits) |hit| {
                if (search_stopped(stop)) return .stopped;
                if (hit.line == prev_line and std.mem.eql(u8, hit.path, prev_path)) continue;
                prev_path = hit.path;
                prev_line = hit.line;
                const shown = try std.mem.concat(arena, u8, &.{ prefix, hit.path });
                if (!finder.knows(shown) and !is_test(shown)) continue;
                var counts: [NAMES_MAX]u32 = @splat(0);
                var sum: u32 = 0;
                for (list, 0..) |n, k| {
                    if (!word_in(hit.text, bare(n))) continue;
                    counts[k] += 1;
                    sum += 1;
                }
                if (sum == 0) continue;
                hit_lines.* += 1;
                if (hit_lines.* > HIT_LINES_MAX) {
                    _ = all_open(out);
                    return .capped;
                }
                try add_candidate_counts(arena, candidates, index, shown, counts, sum);
            }
            if (!grep_res.complete) _ = all_open(out);
            return .answered;
        }
    }
    if (is_root_scope and context.search_scope == null and context.library_scope == null and
        all_ident_names(bares))
    {
        const rg_pat = if (bares.len == 1)
            bares[0]
        else
            try std.mem.join(arena, "|", bares);
        const rg_res = searcher.rg_lines(
            arena,
            scope_full,
            .{
                .pattern = rg_pat,
                .glob = "",
                .literal = bares.len == 1,
                .ignore_case = false,
                .context = 0,
                .one = false,
            },
            &.{},
            stop,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled, error.Timeout => return .stopped,
        };
        if (rg_res) |answer| switch (answer) {
            .failure => return .fallback,
            .bytes => |bytes| {
                const prefix = try files.walk_prefix(arena, context, scope_full);
                var lines_it = std.mem.splitScalar(u8, bytes, '\n');
                while (lines_it.next()) |raw_line| {
                    if (raw_line.len == 0) continue;
                    if (search_stopped(stop)) return .stopped;
                    const nul = std.mem.findScalar(u8, raw_line, 0) orelse continue;
                    var rel = raw_line[0..nul];
                    if (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
                    const after_nul = raw_line[nul + 1 ..];
                    const colon = std.mem.findScalar(u8, after_nul, ':') orelse continue;
                    const line_text = after_nul[colon + 1 ..];
                    const shown = try std.mem.concat(arena, u8, &.{ prefix, rel });
                    if (!finder.knows(shown) and !is_test(shown)) continue;
                    var counts: [NAMES_MAX]u32 = @splat(0);
                    var sum: u32 = 0;
                    for (list, 0..) |n, k| {
                        if (!word_in(line_text, bare(n))) continue;
                        counts[k] += 1;
                        sum += 1;
                    }
                    if (sum == 0) continue;
                    hit_lines.* += 1;
                    if (hit_lines.* > HIT_LINES_MAX) {
                        _ = all_open(out);
                        return .capped;
                    }
                    try add_candidate_counts(arena, candidates, index, shown, counts, sum);
                }
                return .answered;
            },
        };
    }
    return .fallback;
}

fn lookup(
    arena: Allocator,
    context: *const files.Context,
    dir: []const u8,
    wanted: []const []const u8,
    scopes_given: []const []const u8,
    stop: SearchStop,
    gap: ?*[]const u8,
) Allocator.Error![]Found {
    const list = wanted[0..@min(wanted.len, NAMES_MAX)];
    const out = try arena.alloc(Found, list.len);
    for (out, list) |*x, n| x.* = .{ .name = n };
    if (list.len == 0) return out;
    const io = context.io;
    var lines_state: line_finder.LineFinder = .{};
    const finder = context.finder orelse lines_state.finder();
    var bare_buf: [NAMES_MAX][]const u8 = undefined;
    const bares = unique_bares(list, &bare_buf);
    var buffer: ?[]u8 = null;
    var candidates: std.ArrayList(Candidate) = .empty;
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    const scopes: []const []const u8 = if (scopes_given.len > 0) scopes_given else &.{dir};
    var hit_lines: u32 = 0;
    scan: for (scopes) |scope| {
        if (search_stopped(stop)) return all_open(out);
        const scope_full = try files.resolve(arena, context, scope);
        const single = files.kind_of_path(io, scope_full) == .file;
        if (!single) {
            const is_root_scope = std.mem.eql(u8, scope, ".") or
                std.mem.eql(u8, scope_full, context.root);
            switch (try scan_with_backend(
                arena,
                context,
                finder,
                scope_full,
                is_root_scope,
                list,
                bares,
                &candidates,
                &index,
                &hit_lines,
                out,
                stop,
            )) {
                .answered => continue :scan,
                .stopped => return all_open(out),
                .capped => break :scan,
                .fallback => {},
            }
        }
        var one = [1][]const u8{""};
        var paths: []const []const u8 = &one;
        var prefix: []const u8 = "";
        if (!single) {
            const walked = files.walk_under(
                arena,
                context,
                scope_full,
                stop,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled, error.Timeout => return all_open(out),
            };
            if (walked.truncated) _ = all_open(out);
            paths = walked.files.items;
            prefix = try files.walk_prefix(arena, context, scope_full);
        }
        if (buffer == null) buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1);
        for (paths) |relative| {
            if (search_stopped(stop)) return all_open(out);
            const shown = if (single) files.display(
                context,
                scope_full,
            ) else try std.mem.concat(arena, u8, &.{ prefix, relative });
            if (!finder.knows(shown) and !is_test(shown)) continue;
            const full = if (single)
                scope_full
            else
                try std.fs.path.join(arena, &.{ scope_full, relative });
            const data = Io.Dir.cwd().readFile(io, full, buffer.?) catch continue;
            if (data.len > FILE_BYTES_MAX or files.has_nul(data)) continue;
            const any = for (bares) |b| {
                if (std.mem.find(u8, data, b) != null) break true;
            } else false;
            if (!any) continue;
            var counts: [NAMES_MAX]u32 = @splat(0);
            var sum: u32 = 0;
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                var hit = false;
                for (list, 0..) |n, k| {
                    if (!word_in(line, bare(n))) continue;
                    counts[k] += 1;
                    sum += 1;
                    hit = true;
                }
                if (!hit) continue;
                hit_lines += 1;
                if (hit_lines > HIT_LINES_MAX) {
                    _ = all_open(out);
                    break :scan;
                }
            }
            if (sum == 0) continue;
            try add_candidate_counts(arena, &candidates, &index, shown, counts, sum);
        }
    }
    std.mem.sort(Candidate, candidates.items, {}, Candidate.before);
    // Per name and rank: the definitions kept and their count; the best rank with any wins.
    const Ranked = struct { defs: [3]std.ArrayList(
        FoundDef,
    ) = @splat(.empty), total: [3]u32 = @splat(0) };
    var ranked: [NAMES_MAX]Ranked = @splat(.{});
    var parsed: u32 = 0;
    var bytes: usize = 0;
    for (candidates.items, 0..) |candidate, i| {
        if (!finder.knows(candidate.path)) continue;
        if (parsed == FILES_MAX or bytes >= PARSE_BYTES_MAX or search_stopped(stop)) {
            // The names with hits in a file not parsed stay open; one whose files were all
            // parsed is proven missing.
            for (candidates.items[i..]) |rest| {
                if (!finder.knows(rest.path)) continue;
                for (out, 0..) |*x, k| {
                    if (rest.counts[k] > 0) x.open = true;
                }
            }
            break;
        }
        if (buffer == null) buffer = try arena.alloc(u8, FILE_BYTES_MAX + 1);
        const full = try files.resolve(arena, context, candidate.path);
        const data = Io.Dir.cwd().readFile(io, full, buffer.?) catch continue;
        if (data.len > FILE_BYTES_MAX) continue;
        parsed += 1;
        bytes += data.len;
        const found_defs = try finder.defs(arena, full, data);
        if (gap) |g| {
            if (g.len == 0) {
                if (finder.note(full)) |note| g.* = note;
            }
        }
        const defs = found_defs orelse continue;
        // The definitions around the current one, innermost last.
        var around: [DEPTH_MAX]u32 = undefined;
        var depth: u32 = 0;
        for (defs, 0..) |d, at| {
            assert(depth <= around.len);
            if (depth > 0) assert(around[depth - 1] < at);
            while (depth > 0) {
                const outer = defs[around[depth - 1]];
                if (outer.first <= d.first and d.last <= outer.last) break;
                depth -= 1;
            }
            var local = false;
            for (around[0..depth]) |outer_at| switch (defs[outer_at].kind) {
                .function, .method, .procedure, .@"test" => local = true,
                else => {},
            };
            const parent = if (depth > 0) defs[around[depth - 1]].name else "";
            if (depth < DEPTH_MAX) {
                around[depth] = @intCast(at);
                depth += 1;
            }
            // What a function body holds, and the fields and constants of a container, are no
            // lookup targets.
            if (local) continue;
            if (parent.len > 0 and (d.kind == .variable or d.kind == .constant)) continue;
            for (list, 0..) |n, k| {
                if (candidate.counts[k] == 0) continue;
                const r = rank(d, parent, n) orelse continue;
                assert(r < ranked[k].total.len);
                ranked[k].total[r] += 1;
                if (ranked[k].defs[r].items.len < DEFS_MAX) try ranked[k].defs[r].append(arena, .{
                    .path = candidate.path,
                    .kind = d.kind,
                    .parent = try arena.dupe(u8, parent),
                    .first = d.first,
                    .last = d.last,
                });
            }
        }
    }
    for (out, 0..) |*x, k| {
        for (0..3) |r| {
            if (ranked[k].total[r] == 0) continue;
            x.defs = ranked[k].defs[r].items;
            x.total = ranked[k].total[r];
            break;
        }
        const defs = @constCast(x.defs);
        for (defs) |*d| {
            var tests: std.ArrayList([]const u8) = .empty;
            const folder = folder_of(d.path);
            for (0..2) |pass| {
                for (candidates.items) |c| {
                    if (tests.items.len == TESTS_MAX) break;
                    if (c.counts[k] == 0 or !is_test(c.path) or contains(tests.items, c.path))
                        continue;
                    if (std.mem.eql(u8, folder_of(c.path), folder) == (pass == 0))
                        try tests.append(arena, c.path);
                }
            }
            assert(tests.items.len <= TESTS_MAX);
            d.tests = tests.items;
        }
    }
    return out;
}

/// The lines of the files a block shows, each file read once.
const Cache = struct {
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { path: []const u8, data: []const u8, lines: []const []const u8 };

    fn entry(
        cache: *Cache,
        arena: Allocator,
        context: *const files.Context,
        path: []const u8,
    ) Allocator.Error!Entry {
        for (cache.entries.items) |e| {
            if (std.mem.eql(u8, e.path, path)) return e;
        }
        const full = try files.resolve(arena, context, path);
        const data = Io.Dir.cwd().readFileAlloc(
            context.io,
            full,
            arena,
            .limited(FILE_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => "",
        };
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| try lines.append(arena, line);
        if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
        const e: Entry = .{ .path = path, .data = data, .lines = lines.items };
        try cache.entries.append(arena, e);
        return e;
    }
};

/// " (in Parent)" for a member, "" at the top.
fn in_text(arena: Allocator, d: FoundDef) Allocator.Error![]const u8 {
    if (d.parent.len == 0) return "";
    return arena.print(" (in {s})", .{d.parent});
}

/// A body line cut at LINE_BYTES (at a character start), with the cut said.
fn cut(arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
    const s = std.mem.trimEnd(u8, line, "\r");
    if (s.len <= LINE_BYTES) return s;
    var end = LINE_BYTES;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return arena.print("{s}… [line cut]", .{s[0..end]});
}

fn quoted(text: []const u8) std.json.Formatter([]const u8) {
    return std.json.fmt(text, .{});
}

/// The block after the first grep or scout of a request whose search path is `path` ("": the
/// root; a file: its folder). "" when the request names no definition the tree has.
pub fn first_block(
    arena: Allocator,
    context: *const files.Context,
    request: []const u8,
    path: []const u8,
    stop: Stop,
) Allocator.Error![]const u8 {
    var dir = if (path.len == 0) "." else path;
    if (files.kind_of_path(context.io, try files.resolve(arena, context, dir)) == .file)
        dir = folder_of(dir);
    var buffer: [NAMES_MAX][]const u8 = undefined;
    return block_targets(
        arena,
        context,
        dir,
        names(request, &buffer),
        try folders(arena, context, request),
        SearchStop.after_ms(context.io, stop, FIRST_BLOCK_MS_MAX),
        .next,
        null,
    );
}

/// The handoff block of a subagent's brief: its definitions, read from the whole checkout.
pub fn handoff_block(
    arena: Allocator,
    context: *const files.Context,
    brief: []const u8,
    stop: Stop,
) Allocator.Error![]const u8 {
    return handoff_targets(arena, context, brief, stop, null);
}

pub fn handoff_targets(
    arena: Allocator,
    context: *const files.Context,
    brief: []const u8,
    stop: Stop,
    targets: ?*[]const Found,
) Allocator.Error![]const u8 {
    var buffer: [NAMES_MAX][]const u8 = undefined;
    return block_targets(
        arena,
        context,
        ".",
        names(brief, &buffer),
        try folders(arena, context, brief),
        .{ .io = context.io, .flag = stop },
        .handoff,
        targets,
    );
}

/// The `<start_evidence>` section of a subagent's start notice around `body` (handoff_block, or
/// "" when the brief's block was shown); `mapped`: the notice holds a <scout_map>. "" when there
/// is nothing to say.
pub fn start_section(arena: Allocator, body: []const u8, mapped: bool) Allocator.Error![]const u8 {
    if (body.len == 0 and !mapped) return "";
    return std.mem.concat(arena, u8, &.{ HANDOFF_HEAD, if (mapped)
        HANDOFF_MAPPED
    else
        "", body, HANDOFF_END });
}

/// The block of `wanted`: each name with one definition, its place, kind, test files and body
/// (bounded, numbered as scout rows); a name with several, at most 2 places and the count; the
/// code-shaped names with none (each only when no bound cut its lookup); and the intro with a
/// filled next script. A name with no definition in the request's folders or `dir` is looked up
/// again in the whole checkout ("."). "" when no name resolved.
pub fn block(
    arena: Allocator,
    context: *const files.Context,
    dir: []const u8,
    wanted: []const []const u8,
    request_folders: []const []const u8,
    stop: Stop,
    intro: Intro,
) Allocator.Error![]const u8 {
    return block_targets(
        arena,
        context,
        dir,
        wanted,
        request_folders,
        .{ .io = context.io, .flag = stop },
        intro,
        null,
    );
}

fn block_targets(
    arena: Allocator,
    context: *const files.Context,
    dir: []const u8,
    wanted: []const []const u8,
    request_folders: []const []const u8,
    stop: SearchStop,
    intro: Intro,
    targets: ?*[]const Found,
) Allocator.Error![]const u8 {
    if (wanted.len == 0) return "";
    var gap: []const u8 = "";
    const found = try lookup(arena, context, dir, wanted, request_folders, stop, &gap);
    var widened = false;
    if (request_folders.len > 0 or !std.mem.eql(u8, dir, ".")) {
        var again: std.ArrayList([]const u8) = .empty;
        for (found) |x| {
            if (x.total == 0 and !x.open) try again.append(arena, x.name);
        }
        if (again.items.len > 0) {
            widened = true;
            const wide = try lookup(arena, context, ".", again.items, &.{}, stop, if (gap.len == 0)
                &gap
            else
                null);
            for (wide) |w| {
                for (found) |*x| {
                    if (std.mem.eql(u8, x.name, w.name)) x.* = w;
                }
            }
        }
    }
    var resolved: std.ArrayList(Found) = .empty;
    for (found) |x| {
        if (x.total == 1) try resolved.append(arena, x);
    }
    if (targets) |out| out.* = resolved.items;
    if (resolved.items.len == 0) {
        if (gap.len == 0) return "";
        return arena.print("Files with these names were not parsed: {s}\n", .{gap});
    }
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, HEAD);
    var cache: Cache = .{};
    const handoff = intro == .handoff;
    // handoff: the identifiers of the shown bodies, calls first.
    var used: std.ArrayList([]const u8) = .empty;
    var calls: usize = 0;
    for (resolved.items) |x| {
        const d = x.defs[0];
        try b.print(
            arena,
            "{s}:{d}-{d} {t} {s}{s}",
            .{ d.path, d.first, d.last, d.kind, x.name, try in_text(arena, d) },
        );
        if (d.tests.len > 0)
            try b.print(arena, " (tests: {s})", .{try std.mem.join(arena, ", ", d.tests)});
        try b.append(arena, '\n');
        const lines = (try cache.entry(arena, context, d.path)).lines;
        const shown_max: u32 = if (handoff) DEF_LINES else FIRST_LINES;
        const last = @min(d.last, lines.len, d.first + shown_max - 1);
        var n: usize = d.first;
        while (n <= last and b.items.len < BLOCK_BYTES) : (n += 1) {
            const s = try cut(arena, lines[n - 1]);
            try b.print(arena, "{d}: {s}\n", .{ n, s });
            if (handoff) try idents(arena, s, resolved.items, &used, &calls);
        }
        if (n <= d.last) try b.print(
            arena,
            "[{d} more lines: read{{path={f},offset={d},limit={d}}}]\n",
            .{ d.last - n + 1, quoted(d.path), n, d.last - n + 1 },
        );
    }
    if (handoff) try uses(arena, &b, context, &cache, resolved.items, used.items, stop);
    for (found) |x| {
        if (x.total <= 1) continue;
        try b.print(arena, "{s} has {d} definitions, bodies not shown:", .{ x.name, x.total });
        for (x.defs[0..@min(x.defs.len, 2)]) |d| try b.print(
            arena,
            " {s}:{d}-{d} {t}{s};",
            .{ d.path, d.first, d.last, d.kind, try in_text(arena, d) },
        );
        if (x.total > 2) try b.print(arena, " +{d} more;", .{x.total - 2});
        const d = x.defs[0];
        const symbol = if (d.parent.len > 0)
            try arena.print("{s}.{s}", .{ d.parent, bare(x.name) })
        else
            bare(x.name);
        try b.print(
            arena,
            " pick one: read{{path={f},symbol={f}}}\n",
            .{ quoted(d.path), quoted(symbol) },
        );
    }
    var missing: std.ArrayList([]const u8) = .empty;
    for (found) |x| {
        if (x.total == 0 and !x.open and coded(x.name)) try missing.append(arena, x.name);
    }
    if (missing.items.len > 0) {
        const scopes = if (widened) "." else if (request_folders.len > 0) try std.mem.join(
            arena,
            ", ",
            request_folders,
        ) else files.display(context, try files.resolve(arena, context, dir));
        try b.print(
            arena,
            "No definition under {s} for: {s}\n",
            .{ scopes, try std.mem.join(arena, ", ", missing.items) },
        );
    }
    if (gap.len > 0) try b.print(arena, "Files with these names were not parsed: {s}\n", .{gap});
    var test_files: std.ArrayList([]const u8) = .empty;
    for (resolved.items) |x| {
        const d = x.defs[0];
        if (d.tests.len > 0 and test_files.items.len < 2 and !contains(
            test_files.items,
            d.tests[0],
        ))
            try test_files.append(arena, d.tests[0]);
    }
    // handoff: the test lines go in the block, so its script reads the callers only.
    if (handoff) {
        for (test_files.items) |path|
            try test_lines(arena, &b, context, &cache, path, resolved.items);
        try b.appendSlice(arena, HANDOFF_NEXT);
        for (resolved.items[0..@min(resolved.items.len, 2)]) |x| {
            try b.print(
                arena,
                "text(query{{from=\"refs\",path={f},where={{name={f}}}}})\n",
                .{ quoted(folder_of(x.defs[0].path)), quoted(bare(x.name)) },
            );
        }
        return b.items;
    }
    try b.appendSlice(arena, NEXT);
    // Query calls: the lines that name the first two definitions, then their lines in test files.
    var q: u32 = 0;
    for (resolved.items[0..@min(resolved.items.len, 2)]) |x| {
        q += 1;
        try b.print(
            arena,
            "text(query{{from=\"refs\",path={f},where={{name={f}}}}})\n",
            .{ quoted(folder_of(x.defs[0].path)), quoted(bare(x.name)) },
        );
    }
    for (test_files.items) |path| {
        for (resolved.items) |x| {
            if (!contains(x.defs[0].tests, path) or q >= SCOUT_QUERIES_MAX) continue;
            q += 1;
            try b.print(
                arena,
                "text(query{{from=\"refs\",path={f},where={{name={f}}}}})\n",
                .{ quoted(path), quoted(bare(x.name)) },
            );
        }
    }
    return b.items;
}

/// The identifiers of a shown body line (handoff): each once, not a shown name, at least
/// NAME_MIN bytes, past strings; one followed by '(' goes before the others (`calls` counts
/// them).
fn idents(
    arena: Allocator,
    line: []const u8,
    shown: []const Found,
    out: *std.ArrayList([]const u8),
    calls: *usize,
) Allocator.Error!void {
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < line.len) {
        const c = line[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 1;
            } else if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'' or c == '`') {
            quote = c;
            i += 1;
            continue;
        }
        if (!is_ident(c)) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < line.len and is_ident(line[j])) j += 1;
        const token = line[i..j];
        i = j;
        if (std.ascii.isDigit(c) or token.len < NAME_MIN or contains(out.items, token)) continue;
        const own = for (shown) |x| {
            if (std.mem.eql(u8, bare(x.name), token)) break true;
        } else false;
        if (own) continue;
        var k = j;
        while (k < line.len and line[k] == ' ') k += 1;
        if (k < line.len and line[k] == '(') {
            assert(calls.* <= out.items.len);
            try out.insert(arena, calls.*, token);
            calls.* += 1;
        } else try out.append(arena, token);
    }
}

/// The handoff block's group of the definitions the shown bodies use (one level, in their
/// folders; one definition per name, not one already shown), each with its first USE_LINES
/// lines, at most USES_BYTES.
fn uses(
    arena: Allocator,
    b: *std.ArrayList(u8),
    context: *const files.Context,
    cache: *Cache,
    shown: []const Found,
    used: []const []const u8,
    stop: SearchStop,
) Allocator.Error!void {
    if (used.len == 0) return;
    var shown_folders: std.ArrayList([]const u8) = .empty;
    for (shown) |x| {
        const folder = folder_of(x.defs[0].path);
        if (!contains(shown_folders.items, folder)) try shown_folders.append(arena, folder);
    }
    const found = try lookup(
        arena,
        context,
        ".",
        used[0..@min(used.len, NAMES_MAX)],
        shown_folders.items,
        stop,
        null,
    );
    var group: std.ArrayList(u8) = .empty;
    for (found) |x| {
        if (x.total != 1) continue;
        const d = x.defs[0];
        const dup = for (shown) |s| {
            if (std.mem.eql(u8, s.defs[0].path, d.path) and s.defs[0].first == d.first) break true;
        } else false;
        if (dup) continue;
        var one: std.ArrayList(u8) = .empty;
        try one.print(arena, "{s}:{d}-{d} {t} {s}\n", .{ d.path, d.first, d.last, d.kind, x.name });
        const lines = (try cache.entry(arena, context, d.path)).lines;
        const last = @min(d.last, lines.len, d.first + USE_LINES - 1);
        var n: usize = d.first;
        while (n <= last) : (n += 1)
            try one.print(arena, "{d}: {s}\n", .{ n, try cut(arena, lines[n - 1]) });
        if (last < d.last) try one.print(
            arena,
            "[{d} more lines: read{{path={f},offset={d},limit={d}}}]\n",
            .{ d.last - last, quoted(d.path), last + 1, d.last - last },
        );
        if (group.items.len + one.items.len > USES_BYTES) continue;
        try group.appendSlice(arena, one.items);
    }
    if (group.items.len == 0) return;
    try b.appendSlice(arena, USES_HEAD);
    try b.appendSlice(arena, group.items);
}

/// The handoff block's group of a test file's lines that hold the shown names, each under the
/// first line of the innermost definition around it (once), at most TEST_BYTES.
fn test_lines(
    arena: Allocator,
    b: *std.ArrayList(u8),
    context: *const files.Context,
    cache: *Cache,
    path: []const u8,
    shown: []const Found,
) Allocator.Error!void {
    const e = try cache.entry(arena, context, path);
    if (e.lines.len == 0) return;
    var lines_state: line_finder.LineFinder = .{};
    const finder = context.finder orelse lines_state.finder();
    const defs = (try finder.defs(
        arena,
        try files.resolve(arena, context, path),
        e.data,
    )) orelse &.{};
    var group: std.ArrayList(u8) = .empty;
    var heads: std.ArrayList(usize) = .empty;
    for (e.lines, 1..) |line, n| {
        const hit = for (shown) |x| {
            if (word_in(line, bare(x.name))) break true;
        } else false;
        if (!hit) continue;
        var one: std.ArrayList(u8) = .empty;
        var head: usize = 0;
        for (defs) |d| {
            if (d.first <= n and n <= d.last and d.first > head) head = d.first;
        }
        // A hit on the head line itself is the head: it shows once.
        const new_head = head > 0 and std.mem.findScalar(usize, heads.items, head) == null;
        if (new_head and head < n) try one.print(
            arena,
            "{d}: {s}\n",
            .{ head, std.mem.trimEnd(u8, e.lines[head - 1], "\r") },
        );
        try one.print(arena, "{d}: {s}\n", .{ n, try cut(arena, line) });
        if (group.items.len + one.items.len > TEST_BYTES) break;
        if (new_head) try heads.append(arena, head);
        try group.appendSlice(arena, one.items);
    }
    if (group.items.len == 0) return;
    try b.print(
        arena,
        "All lines of {s} that hold these names, each under the first line of its test:\n",
        .{path},
    );
    try b.appendSlice(arena, group.items);
}

const testing = std.testing;
// reference: src/agent_core/explore_test.odin:20
test "explore reference: parse the pieces in order" {
    const first: Pieces = .initOne(.first);
    const handoff: Pieces = .initOne(.handoff);
    const cases = [_]struct { input: []const u8, want: Pieces }{
        .{ .input = "", .want = .full },
        .{ .input = " ", .want = .full },
        .{ .input = "default", .want = .full },
        .{ .input = "-handoff", .want = first },
        .{ .input = " -first", .want = handoff },
        .{ .input = "-handoff,-first", .want = .empty },
        .{ .input = "default,-handoff", .want = first },
        .{ .input = "all,-first", .want = handoff },
        .{ .input = "first,-handoff", .want = first },
        .{ .input = "none", .want = .empty },
        .{ .input = "bogus", .want = .empty },
        .{ .input = "all", .want = .full },
        .{ .input = " first ,bogus", .want = first },
        .{ .input = "handoff", .want = handoff },
    };
    for (cases) |case| try testing.expectEqual(case.want, pieces_of(case.input));
}

const TreeFinder = @import("../syntax/tree_finder.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buffer: [Io.Dir.max_path_bytes]u8 = undefined,
    context: files.Context = undefined,
    trees: TreeFinder,
    arena_state: std.heap.ArenaAllocator,

    fn init(fixture: *Fixture) !void {
        try fixture.init_empty();
        errdefer fixture.deinit();
        try fixture.put_examples();
    }

    fn init_empty(fixture: *Fixture) !void {
        fixture.* = .{
            .tmp = testing.tmpDir(.{}),
            .trees = .{ .io = testing.io },
            .arena_state = .init(testing.allocator),
        };
        errdefer fixture.deinit();
        const length = try fixture.tmp.dir.realPath(testing.io, &fixture.root_buffer);
        fixture.context = .{
            .io = testing.io,
            .root = fixture.root_buffer[0..length],
            .finder = fixture.trees.finder(),
        };
    }

    fn put_examples(fixture: *Fixture) !void {
        try fixture.put("src/a/a.zig",
            \\const std = @import("std");
            \\
            \\pub fn add_two(n: u32) u32 {
            \\    return helper_one(n) + 1;
            \\}
            \\
            \\fn helper_one(n: u32) u32 {
            \\    return n + 1;
            \\}
            \\
        );
        try fixture.put("src/a/a_test.zig",
            \\const a = @import("a.zig");
            \\
            \\test "add_two adds two" {
            \\    _ = a.add_two(1);
            \\}
            \\
        );
        try fixture.put("src/b/b.zig", "pub fn twice_named() void {}\n");
        try fixture.put("src/c/c.zig", "pub fn twice_named() void {}\n");
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.trees.deinit();
        fixture.tmp.cleanup();
    }

    fn put(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent|
            try fixture.tmp.dir.createDirPath(testing.io, parent);
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }
};

test "harness explore: the names of a request are its code-shaped tokens" {
    var buffer: [NAMES_MAX][]const u8 = undefined;
    // snake_case, inner capitals, dotted and Type::method are names.
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "add_two", "LineBuffer", "llm.Usage", "Box::open" }),
        names("fix add_two in LineBuffer, llm.Usage and Box::open", &buffer),
    );
    // A plain capitalised word, a plain lower word and a short name part are not.
    try testing.expectEqual(0, names("Image plain a_ x.y", &buffer).len);
    // A path part, a file name and a token after '-' are not.
    try testing.expectEqual(0, names("src/add_two/x agent_core.odin -some_flag", &buffer).len);
    // Each name once, at most NAMES_MAX.
    try testing.expectEqual(1, names("add_two add_two", &buffer).len);
    try testing.expectEqual(
        NAMES_MAX,
        names("a_aa b_bb c_cc d_dd e_ee f_ff g_gg h_hh i_ii j_jj k_kk", &buffer).len,
    );
}

test "harness explore: the names of a mixed request, in order, without placeholders" {
    var buffer: [NAMES_MAX][]const u8 = undefined;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "cache_long", "cacheWrite1h", "llm.Usage", "CACHE_TTL_LONG" }),
        names("Make a session. src/llm: a Request field cache_long (bool). src/llm: Usage gets " ++
            "cacheWrite1h; see agent_core.odin, llm.Usage and src/agentd_x. The rule: " ++
            "CACHE_TTL_LONG x_ __ cache_long --no_flag", &buffer),
    );
    const many = "name_x n_100 n_101 n_102 n_103 n_104 n_105 n_106 n_107 n_108 n_109 " ++
        "n_110 n_111 n_112 n_113 n_114 n_115 n_116 n_117 n_118 n_119";
    try testing.expectEqual(NAMES_MAX, names(many, &buffer).len);
    try testing.expectEqual(0, names("", &buffer).len);
    try testing.expectEqual(0, names(
        "[Image #1] Why is the Image in the Request red? see [Image #2]",
        &buffer,
    ).len);
    const Coded = struct { word: []const u8, coded: bool };
    for ([_]Coded{
        .{ .word = "Odin", .coded = false },
        .{ .word = "Request", .coded = false },
        .{ .word = "cache_long", .coded = true },
        .{ .word = "cacheWrite", .coded = true },
        .{ .word = "llm.Usage", .coded = true },
        .{ .word = "CACHE", .coded = false },
    }) |c| try testing.expectEqual(c.coded, coded(c.word));
}

test "harness explore: a code-shaped name has an underscore, a dot or an inner capital" {
    try testing.expect(coded("add_two"));
    try testing.expect(coded("lineBuffer"));
    try testing.expect(coded("a.b"));
    try testing.expect(!coded("Image"));
    try testing.expect(!coded("plain"));
}

test "harness explore: the folders of a request exist; a file gives its folder" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "src/a", "src/b" }),
        try folders(
            arena,
            &fixture.context,
            "see src/a/ and src/b/b.zig, not src/none/ nor /abs/x",
        ),
    );
}

test "harness explore: the first block shows the bodies, the tests, the missing names and a scout call" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const text = try first_block(
        arena,
        &fixture.context,
        "Make add_two add three; missing_name too.",
        "src/a/a.zig",
        null,
    );
    try testing.expectEqualStrings(HEAD ++
        \\src/a/a.zig:3-5 function add_two (tests: src/a/a_test.zig)
        \\3: pub fn add_two(n: u32) u32 {
        \\4:     return helper_one(n) + 1;
        \\5: }
        \\No definition under . for: missing_name
        \\
    ++ NEXT ++
        \\text(query{from="refs",path="src/a",where={name="add_two"}})
        \\text(query{from="refs",path="src/a/a_test.zig",where={name="add_two"}})
        \\
    , text);
}

test "harness explore: a name with several definitions lists two places and a pick" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const text = try first_block(arena, &fixture.context, "add_two and twice_named", "", null);
    const several = "twice_named has 2 definitions, bodies not shown: src/b/b.zig:1-1 function; " ++
        "src/c/c.zig:1-1 function; pick one: read{path=\"src/b/b.zig\",symbol=\"twice_na" ++
        "med\"}\n";
    try testing.expect(std.mem.find(u8, text, several) != null);
    // Only the resolved name gets a body and a refs query.
    try testing.expect(std.mem.find(u8, text, "name=\"twice_named\"") == null);
    // A request whose only name has several definitions gives no block.
    try testing.expectEqualStrings(
        "",
        try first_block(arena, &fixture.context, "twice_named", "", null),
    );
}

test "harness explore: a nested JSON key is no second definition of a name" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/d/d.zig", "pub fn json_named() void {}\n");
    try fixture.put(
        "docs/k.json",
        "{\n  \"kinds\": {\n    \"json_named\": {\n      \"$ref\": \"x\"\n    }\n  }\n}\n",
    );
    const text = try first_block(arena, &fixture.context, "json_named", "", null);
    try testing.expectEqualStrings(HEAD ++
        \\src/d/d.zig:1-1 function json_named
        \\1: pub fn json_named() void {}
        \\
    ++ NEXT ++
        "text(query{from=\"refs\",path=\"src/d\",where={name=\"json_named\"}})\n", text);
}

test "harness explore: a request without a known name gives no block" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try testing.expectEqualStrings(
        "",
        try first_block(arena, &fixture.context, "Fix the bug please.", "", null),
    );
    try testing.expectEqualStrings(
        "",
        try first_block(arena, &fixture.context, "Fix missing_name.", "", null),
    );
}

// reference: src/harness/explore_test.odin:112
test "reference read and explore: handoff shows uses, tests and a callers script" {
    var fixture: Fixture = undefined;
    try fixture.init_empty();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.put("src/h/h.odin", "package h\n\nLIMIT :: 4\n\n" ++
        "clamp_it :: proc(n: int) -> int {\n\treturn min(n, LIMIT)\n}\n\n" ++
        "top :: proc(n: int) -> int {\n\treturn clamp_it(n) * 2 // \"top\"\n}\n");
    try fixture.put("src/h/h_test.odin", "package h\n\nimport \"core:testing\"\n\n" ++
        "test_top :: proc(t: ^testing.T) {\n\tx := 1\n\ttesting.expect(t, top(x) == 2)\n}\n");
    const body = try block(arena, &fixture.context, ".", &.{"top"}, &.{}, null, .handoff);
    const wants = [_][]const u8{
        "src/h/h.odin:9-11 function top (tests: src/h/h_test.odin)\n",
        "Definitions those bodies use (one level, read now; a long body shows its first lines):\n",
        "src/h/h.odin:5-7 function clamp_it\n5: clamp_it :: proc(n: int) -> int {\n" ++
            "6: \treturn min(n, LIMIT)\n7: }\n",
        "All lines of src/h/h_test.odin that hold these names, each under the first line of " ++
            "its test:\n5: test_top :: proc(t: ^testing.T) {\n" ++
            "7: \ttesting.expect(t, top(x) == 2)\n",
        "edit in your first script",
    };
    for (wants) |want| {
        errdefer std.debug.print("wanted {q} in:\n{s}\n", .{ want, body });
        try testing.expect(std.mem.find(u8, body, want) != null);
    }
    errdefer std.debug.print("handoff:\n{s}\n", .{body});
    try testing.expect(std.mem.find(u8, body, "function LIMIT") == null);
    const repeated: [40][]const u8 = @splat("\tx += 1\n");
    const start = [_][]const u8{"package h\n\nlong_one :: proc() {\n"};
    const end = [_][]const u8{"}\n"};
    const long_source = try std.mem.concat(arena, u8, &(start ++ repeated ++ end));
    try fixture.put("src/h/long.odin", long_source);
    const long = try block(arena, &fixture.context, ".", &.{"long_one"}, &.{}, null, .handoff);
    {
        errdefer std.debug.print("wanted line 42 in:\n{s}\n", .{long});
        try testing.expect(std.mem.find(u8, long, "42: \tx += 1\n") != null);
    }
    try testing.expect(std.mem.endsWith(
        u8,
        body,
        "text(query{from=\"refs\",path=\"src/h\",where={name=\"top\"}})\n",
    ));
    const first = try block(arena, &fixture.context, ".", &.{"top"}, &.{}, null, .next);
    try testing.expect(std.mem.find(u8, first, wants[1]) == null);
}

test "harness explore: the start section holds the bodies, what they use, the test lines and a refs call" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const body = try handoff_block(arena, &fixture.context, "Change add_two.", null);
    try testing.expectEqualStrings(HANDOFF_HEAD ++ HANDOFF_MAPPED ++ HEAD ++
        \\src/a/a.zig:3-5 function add_two (tests: src/a/a_test.zig)
        \\3: pub fn add_two(n: u32) u32 {
        \\4:     return helper_one(n) + 1;
        \\5: }
        \\
    ++ USES_HEAD ++
        \\src/a/a.zig:7-9 function helper_one
        \\7: fn helper_one(n: u32) u32 {
        \\8:     return n + 1;
        \\9: }
        \\All lines of src/a/a_test.zig that hold these names, each under the first line of its test:
        \\3: test "add_two adds two" {
        \\4:     _ = a.add_two(1);
        \\
    ++ HANDOFF_NEXT ++
        \\text(query{from="refs",path="src/a",where={name="add_two"}})
        \\
    ++ HANDOFF_END, try start_section(arena, body, true));
    // Not mapped: no mapped line.
    try testing.expect(
        std.mem.find(u8, try start_section(arena, body, false), HANDOFF_MAPPED) == null,
    );
    // An empty block in a mapped notice still says the map is current.
    try testing.expectEqualStrings(
        "",
        try handoff_block(arena, &fixture.context, "Change nothing.", null),
    );
    try testing.expectEqualStrings(
        HANDOFF_HEAD ++ HANDOFF_MAPPED ++ HANDOFF_END,
        try start_section(arena, "", true),
    );
    // An empty block and no map: no section.
    try testing.expectEqualStrings("", try start_section(arena, "", false));
}

test "harness explore: lookup honors parent ignores, skips non-code, stops on deadline" {
    var fixture: Fixture = undefined;
    try fixture.init_empty();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    // Top-level .ignore hides src/vendor/ even when the lookup starts inside src/.
    try fixture.put(".ignore", "src/vendor/\n");
    try fixture.put("src/app/main.zig", "pub fn target_fn() void {}\n");
    try fixture.put("src/vendor/dup.zig", "pub fn target_fn() void {}\n");
    try fixture.put("docs/dump.log", "target_fn repeated in ignored/non-code log\n");

    const found_text = try first_block(arena, &fixture.context, "Fix target_fn.", "src", null);
    // Only src/app/main.zig resolves because src/vendor/dup.zig is ignored.
    const expected_head = "src/app/main.zig:1-1 function target_fn";
    try testing.expect(std.mem.find(u8, found_text, expected_head) != null);
    try testing.expect(std.mem.find(u8, found_text, "src/vendor/dup.zig") == null);

    // An expired deadline marks names open and returns empty without blocking.
    const expired: SearchStop = .{
        .io = testing.io,
        .deadline = .fromNow(testing.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
    };
    const timed_out = try block_targets(
        arena,
        &fixture.context,
        ".",
        &.{"target_fn"},
        &.{},
        expired,
        .next,
        null,
    );
    try testing.expectEqualStrings("", timed_out);
}
