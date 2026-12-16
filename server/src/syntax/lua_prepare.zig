//! Prepares Ymir codemode Lua source for standard tree-sitter-lua parsing and highlighting.
//!
//! Ymir's Lua runtime (`server/src/lua/lexer.zig`, `server/src/codemode/repair.zig`) accepts two
//! forms that stock tree-sitter-lua does not:
//! 1. Tagged long brackets (`[=tag[...]=tag]` and `--[=tag[...]=tag]`).
//! 2. Short strings with stray backslashes or raw line breaks (in `.codemode` mode).
//!
//! `prepare` normalizes those into valid standard Lua 5.4 source alongside an exact monotonic
//! byte-boundary map back to the original bytes and the list of long bracket tokens (including
//! any unclosed streaming tail). Both `lua_display_wire` and `highlight` consume this one path.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Lexer = @import("../lua/lexer.zig");
const repair = @import("../codemode/repair.zig");
const protocol = @import("../wire/protocol.zig");

/// Maximum prepared output bytes before tagged-bracket rewriting falls back to pass-through.
pub const OUTPUT_MAX: u32 = 2 << 20;

/// How `prepare` treats short-string escapes.
pub const Mode = enum(u8) {
    /// Standard Lua source (`.lua` files, markdown fences): normalizes tagged long brackets and
    /// tracks long tokens without rewriting short-string escapes.
    standard,
    /// Codemode script: also runs `repair.escapes` so stray backslashes and raw line breaks in
    /// quoted strings parse as the runtime executes them.
    codemode,
};

pub const LongKind = enum(u8) {
    string,
    comment,

    pub fn highlight_role(kind: LongKind) protocol.HighlightRole {
        return switch (kind) {
            .string => .string,
            .comment => .comment,
        };
    }
};

/// A Lua long bracket token in original `source` byte coordinates (standard `[=*[` or tagged
/// `[=tag[`, string or `--` comment).
pub const LongToken = struct {
    start: u32,
    end: u32,
    kind: LongKind,
    /// False when no matching closer follows (e.g. a streaming script): the token runs to EOF.
    closed: bool,
};

/// An unclosed long bracket at the end of a prepared script (for streaming highlights).
pub const Unclosed = struct {
    /// Byte offset in `Prepared.text` where the unclosed token begins.
    prepared_start: u32,
    /// Byte offset in original `source` where the unclosed token begins.
    source_start: u32,
    kind: LongKind,
};

/// Standard Lua 5.4 text ready for tree-sitter-lua, plus its boundary map back to `source`.
pub const Prepared = struct {
    /// Standard Lua text for tree-sitter; slices `source` directly when untouched.
    text: []const u8,
    /// Monotonic byte-boundary map: `positions[i]` is the byte offset in `source` corresponding
    /// to boundary `i` in `text` (`positions.len == text.len + 1`). Empty when `text` has a
    /// 1:1 byte-offset identity with `source` (untouched or same-length delimiter rewrites only).
    positions: []const u32,
    /// All long bracket tokens in `source` in original byte coordinates.
    long_tokens: []const LongToken,
    /// Non-null when `source` ends inside an unclosed long bracket.
    unclosed: ?Unclosed = null,

    /// The prefix of `text` safe for tree-sitter parsing: cuts before any unclosed long bracket
    /// so tree-sitter error recovery never colors streaming string or comment text as code.
    pub fn parse_slice(self: Prepared) []const u8 {
        if (self.unclosed) |u| return self.text[0..u.prepared_start];
        return self.text;
    }

    /// Maps byte boundary `at` in `self.text` back to the matching byte boundary in `source`.
    pub fn source_offset(self: Prepared, at: u32) u32 {
        assert(at <= self.text.len);
        if (self.positions.len == 0) return at;
        assert(at < self.positions.len);
        return self.positions[at];
    }
};

const ScanToken = struct {
    /// Token start in `escaped` (at `--` for comments, at `[` for strings).
    esc_start: u32,
    /// Opening `[` offset in `escaped`.
    esc_bracket: u32,
    /// First byte after opening delimiter in `escaped`.
    esc_body: u32,
    /// Byte offset right after closing delimiter in `escaped` (or `escaped.len` if unclosed).
    esc_end: u32,
    kind: LongKind,
    closed: bool,
    /// Replacement `=` count for a closed tagged long bracket; null if no rewrite is needed.
    rewrite_level: ?u32 = null,
    /// Byte length of `[=tag[` / `]=tag]` when `rewrite_level != null`.
    orig_delim_len: u32 = 0,
};

/// The boundary map of `repaired`, which is `code` with bytes inserted (`repair.escapes`):
/// repaired boundary `i` is code boundary `positions[i]`. Null when `repaired` is not `code`
/// with bytes inserted.
pub fn escape_positions(
    gpa: Allocator,
    code: []const u8,
    repaired: []const u8,
) Allocator.Error!?[]u32 {
    if (repaired.len < code.len or repaired.len >= std.math.maxInt(u32)) return null;
    const positions = try gpa.alloc(u32, repaired.len + 1);
    errdefer gpa.free(positions);
    positions[0] = 0;
    var at: u32 = 0;
    for (repaired, 1..) |c, i| {
        if (at < code.len and code[at] == c) at += 1;
        positions[i] = at;
    }
    if (at != code.len) {
        gpa.free(positions);
        return null;
    }
    return positions;
}

/// Transforms `source` into standard Lua 5.4 ready for tree-sitter-lua.
pub fn prepare(arena: Allocator, source: []const u8, mode: Mode) Allocator.Error!Prepared {
    assert(source.len <= std.math.maxInt(u32));
    if (source.len == 0) {
        return .{ .text = source, .positions = &.{}, .long_tokens = &.{}, .unclosed = null };
    }
    const escaped_raw = switch (mode) {
        .standard => source,
        .codemode => try repair.escapes(arena, source),
    };
    const esc_positions: []const u32 = if (escaped_raw.ptr == source.ptr)
        &.{}
    else
        (try escape_positions(arena, source, escaped_raw)) orelse &.{};
    const escaped = if (escaped_raw.ptr != source.ptr and esc_positions.len == 0)
        source
    else
        escaped_raw;
    assert(escaped.len <= std.math.maxInt(u32));

    var scanned: std.ArrayList(ScanToken) = .empty;
    var any_rewrite = false;
    var any_grew = false;
    var total_len: usize = escaped.len;
    var at: usize = 0;
    while (at < escaped.len) {
        switch (escaped[at]) {
            '-' => {
                if (at + 1 >= escaped.len or escaped[at + 1] != '-') {
                    at += 1;
                    continue;
                }
                const bracket = at + 2;
                if (bracket < escaped.len and escaped[bracket] == '[') {
                    if (Lexer.scan_long_open(escaped, bracket)) |open| {
                        const tok = scan_long_token(escaped, at, bracket, open, .comment);
                        try scanned.append(arena, tok);
                        if (tok.rewrite_level) |level| {
                            any_rewrite = true;
                            const new_delim: usize = @as(usize, level) + 2;
                            if (new_delim > tok.orig_delim_len) {
                                any_grew = true;
                                total_len += 2 * (new_delim - tok.orig_delim_len);
                            }
                        }
                        at = tok.esc_end;
                        continue;
                    }
                }
                at = std.mem.findScalarPos(u8, escaped, at, '\n') orelse escaped.len;
            },
            '[' => {
                const open = Lexer.scan_long_open(escaped, at) orelse {
                    at += 1;
                    continue;
                };
                const tok = scan_long_token(escaped, at, at, open, .string);
                try scanned.append(arena, tok);
                if (tok.rewrite_level) |level| {
                    any_rewrite = true;
                    const new_delim: usize = @as(usize, level) + 2;
                    if (new_delim > tok.orig_delim_len) {
                        any_grew = true;
                        total_len += 2 * (new_delim - tok.orig_delim_len);
                    }
                }
                at = tok.esc_end;
            },
            '\'', '"' => at = short_string_end(escaped, at),
            else => at += 1,
        }
    }

    const long_tokens = try arena.alloc(LongToken, scanned.items.len);
    for (scanned.items, 0..) |tok, idx| {
        const start = orig_of(esc_positions, tok.esc_start);
        const end = orig_of(esc_positions, tok.esc_end);
        assert(start < end);
        assert(end <= source.len);
        long_tokens[idx] = .{
            .start = start,
            .end = end,
            .kind = tok.kind,
            .closed = tok.closed,
        };
    }

    if (!any_rewrite or total_len > OUTPUT_MAX) {
        const unclosed: ?Unclosed = if (scanned.items.len > 0 and
            !scanned.items[scanned.items.len - 1].closed)
        blk: {
            const last = scanned.items[scanned.items.len - 1];
            break :blk .{
                .prepared_start = last.esc_start,
                .source_start = orig_of(esc_positions, last.esc_start),
                .kind = last.kind,
            };
        } else null;
        return .{
            .text = escaped,
            .positions = esc_positions,
            .long_tokens = long_tokens,
            .unclosed = unclosed,
        };
    }

    return try emit_rewritten(
        arena,
        source.len,
        escaped,
        esc_positions,
        scanned.items,
        long_tokens,
        total_len,
        any_grew,
    );
}

fn emit_rewritten(
    arena: Allocator,
    source_len: usize,
    escaped: []const u8,
    esc_positions: []const u32,
    scanned: []const ScanToken,
    long_tokens: []const LongToken,
    total_len: usize,
    any_grew: bool,
) Allocator.Error!Prepared {
    assert(total_len <= OUTPUT_MAX);
    const out = try arena.alloc(u8, total_len);
    const pos: ?[]u32 = if (any_grew) try arena.alloc(u32, total_len + 1) else null;
    if (pos) |p| p[0] = 0;

    var out_at: usize = 0;
    var copied: usize = 0;
    var unclosed: ?Unclosed = null;

    for (scanned) |tok| {
        if (!tok.closed) {
            copy_slice(out, pos, &out_at, escaped, esc_positions, copied, tok.esc_start);
            copied = tok.esc_start;
            unclosed = .{
                .prepared_start = @intCast(out_at),
                .source_start = orig_of(esc_positions, tok.esc_start),
                .kind = tok.kind,
            };
            break;
        }
        const level = tok.rewrite_level orelse continue;
        // Copy everything before `[=tag[` (including `--` for a tagged comment).
        copy_slice(out, pos, &out_at, escaped, esc_positions, copied, tok.esc_bracket);
        const orig_delim = tok.orig_delim_len;
        const close_start = tok.esc_end - orig_delim;
        assert(close_start >= tok.esc_body);
        emit_delim(out, pos, &out_at, esc_positions, tok.esc_bracket, orig_delim, '[', level);
        copy_slice(out, pos, &out_at, escaped, esc_positions, tok.esc_body, close_start);
        emit_delim(out, pos, &out_at, esc_positions, close_start, orig_delim, ']', level);
        copied = tok.esc_end;
    }
    copy_slice(out, pos, &out_at, escaped, esc_positions, copied, escaped.len);
    assert(out_at == total_len);
    if (pos) |p| assert(p[total_len] == source_len);

    return .{
        .text = out,
        .positions = pos orelse esc_positions,
        .long_tokens = long_tokens,
        .unclosed = unclosed,
    };
}

fn scan_long_token(
    escaped: []const u8,
    start: usize,
    bracket: usize,
    open: Lexer.LongOpen,
    kind: LongKind,
) ScanToken {
    const close_end = Lexer.skip_long_close(escaped, open);
    const closed = close_end != null;
    const end = close_end orelse escaped.len;
    var rewrite_level: ?u32 = null;
    var orig_delim_len: u32 = 0;
    if (closed) {
        switch (open.delim) {
            .level => {},
            .tag => |tag| {
                const delim_len: u32 = @intCast(open.body - bracket);
                assert(delim_len == 3 + @as(u32, tag.len));
                const close_start = end - delim_len;
                const body = escaped[open.body..close_start];
                const wanted: usize = 1 + @as(usize, tag.len);
                rewrite_level = @intCast(conflict_free_level(body, wanted));
                orig_delim_len = delim_len;
            },
        }
    }
    return .{
        .esc_start = @intCast(start),
        .esc_bracket = @intCast(bracket),
        .esc_body = @intCast(open.body),
        .esc_end = @intCast(end),
        .kind = kind,
        .closed = closed,
        .rewrite_level = rewrite_level,
        .orig_delim_len = orig_delim_len,
    };
}

/// Smallest standard long-bracket level `>= wanted` that cannot close prematurely inside `body`
/// (nor at the boundary between `body` and the closer `]=^level]`). Prefers `wanted` itself when
/// conflict-free so `[=tag[` rewrites 1:1 in byte length to `[=^wanted[`.
fn conflict_free_level(body: []const u8, wanted: usize) usize {
    var wanted_conflicts = false;
    var max_conflict: usize = 0;
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, body, at, ']')) |close| {
        var next = close + 1;
        while (next < body.len and body[next] == '=') next += 1;
        const eq = next - close - 1;
        if (next == body.len or body[next] == ']') {
            if (eq == wanted) wanted_conflicts = true;
            if (eq > max_conflict) max_conflict = eq;
        }
        if (next == body.len) break;
        at = next;
    }
    const level = if (!wanted_conflicts) wanted else @max(wanted, max_conflict + 1);
    assert(level >= wanted);
    return level;
}

fn copy_slice(
    out: []u8,
    pos: ?[]u32,
    out_at: *usize,
    escaped: []const u8,
    esc_positions: []const u32,
    from: usize,
    to: usize,
) void {
    assert(from <= to);
    assert(to <= escaped.len);
    const len = to - from;
    if (len == 0) return;
    @memcpy(out[out_at.*..][0..len], escaped[from..to]);
    if (pos) |p| {
        for (0..len) |i| {
            p[out_at.* + i + 1] = orig_of(esc_positions, @intCast(from + i + 1));
        }
    }
    out_at.* += len;
}

fn emit_delim(
    out: []u8,
    pos: ?[]u32,
    out_at: *usize,
    esc_positions: []const u32,
    esc_delim_start: u32,
    orig_delim_len: u32,
    bracket: u8,
    level: u32,
) void {
    const new_len: usize = @as(usize, level) + 2;
    assert(new_len >= orig_delim_len);
    out[out_at.*] = bracket;
    @memset(out[out_at.* + 1 ..][0..level], '=');
    out[out_at.* + 1 + level] = bracket;
    if (pos) |p| {
        for (1..new_len + 1) |j| {
            const clamped: u32 = @intCast(@min(j, orig_delim_len));
            p[out_at.* + j] = orig_of(esc_positions, esc_delim_start + clamped);
        }
    }
    out_at.* += new_len;
}

fn orig_of(esc_positions: []const u32, esc_at: u32) u32 {
    if (esc_positions.len == 0) return esc_at;
    assert(esc_at < esc_positions.len);
    return esc_positions[esc_at];
}

/// Index right after the short string opening at `open`, or at the line break / EOF that leaves
/// it unfinished. A backslash skips the following byte (including a repaired `\\\n`).
fn short_string_end(source: []const u8, open: usize) usize {
    const quote = source[open];
    assert(quote == '\'' or quote == '"');
    var at = open + 1;
    while (at < source.len) {
        const c = source[at];
        if (c == quote) return at + 1;
        if (c == '\n') return at;
        if (c == '\\') {
            if (at + 1 < source.len) {
                at += 2;
                continue;
            }
            return source.len;
        }
        at += 1;
    }
    return source.len;
}

test "lua_prepare: tagged long strings and comments rewrite 1:1 to standard Lua" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src =
        \\local a = [=edit[const x = 1; local y = [=[ok]=]]=edit]
        \\--[=note[comment with and in keywords]=note]
        \\local b = "[=edit[not a long string"
    ;
    const prep = try prepare(arena, src, .codemode);
    try testing.expectEqual(src.len, prep.text.len);
    try testing.expectEqual(@as(usize, 0), prep.positions.len);
    try testing.expect(prep.unclosed == null);
    try testing.expectEqual(@as(usize, 2), prep.long_tokens.len);
    try testing.expectEqual(LongKind.string, prep.long_tokens[0].kind);
    try testing.expectEqual(LongKind.comment, prep.long_tokens[1].kind);
    try testing.expect(
        std.mem.find(u8, prep.text, "[=====[const x = 1; local y = [=[ok]=]]=====]") != null,
    );
    try testing.expect(
        std.mem.find(u8, prep.text, "--[=====[comment with and in keywords]=====]") != null,
    );
    try testing.expect(std.mem.find(u8, prep.text, "\"[=edit[not a long string\"") != null);
}

test "lua_prepare: conflicting body expands delimiter level and preserves exact boundary map" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // tag "a" -> wanted level 2 (`]==]`), which appears inside body and at body end (`]==`).
    const src = "local p = \"a\\.b\"\nlocal x = [=a[has ]==] and trailing ]==]=a]\nlocal y = 1";
    const prep = try prepare(arena, src, .codemode);
    try testing.expect(prep.unclosed == null);
    try testing.expect(prep.positions.len == prep.text.len + 1);
    try testing.expectEqual(@as(u32, 0), prep.positions[0]);
    try testing.expectEqual(@as(u32, @intCast(src.len)), prep.positions[prep.text.len]);
    try testing.expect(std.mem.find(u8, prep.text, "[===[has ]==] and trailing ]==]===]") != null);
    // Verify the rewritten long bracket closes at the exact expected end under the Lua lexer.
    const open_at = std.mem.find(u8, prep.text, "[===[") orelse return error.MissingOpen;
    const open = Lexer.scan_long_open(prep.text, open_at) orelse return error.BadOpen;
    const close_end = Lexer.skip_long_close(prep.text, open) orelse return error.Unclosed;
    const orig_open = std.mem.find(u8, src, "[=a[") orelse return error.MissingOrig;
    const orig_end = (std.mem.find(u8, src, "]=a]") orelse return error.MissingOrigEnd) + 4;
    try testing.expectEqual(@as(u32, @intCast(orig_open)), prep.source_offset(@intCast(open_at)));
    try testing.expectEqual(@as(u32, @intCast(orig_end)), prep.source_offset(@intCast(close_end)));
    // Token after the rewritten string maps back to exact original offset.
    const y_prep = std.mem.find(u8, prep.text, "local y") orelse return error.MissingY;
    const y_orig = std.mem.find(u8, src, "local y") orelse return error.MissingOrigY;
    try testing.expectEqual(@as(u32, @intCast(y_orig)), prep.source_offset(@intCast(y_prep)));
}

test "lua_prepare: unclosed streaming tagged bracket truncates parse_slice and keeps token" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = "local x = [=a[ok]=a]\nlocal y = [=edit[const z = 1 and true";
    const prep = try prepare(arena, src, .codemode);
    const unclosed = prep.unclosed orelse return error.ExpectedUnclosed;
    try testing.expectEqual(LongKind.string, unclosed.kind);
    const orig_unclosed = std.mem.find(u8, src, "[=edit[") orelse return error.MissingEdit;
    try testing.expectEqual(@as(u32, @intCast(orig_unclosed)), unclosed.source_start);
    try testing.expectEqualStrings("local x = [==[ok]==]\nlocal y = ", prep.parse_slice());
    try testing.expectEqual(@as(usize, 2), prep.long_tokens.len);
    try testing.expect(!prep.long_tokens[1].closed);
    try testing.expectEqual(@as(u32, @intCast(src.len)), prep.long_tokens[1].end);
}
