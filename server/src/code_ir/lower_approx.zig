//! The approximate CodeIr frontend: lowers a file with no installed grammar by text alone
//! (#1584, `docs/architecture/code-ir-design.md` section 5 item 2). The comment and string
//! markers come from the `lower.approx` rule of `imports.zon` (embedded default, runtime override
//! from `~/.ymir/` and `<repo>/.ymir/`); a language with no rule reads as code only. Defs come
//! from the line finder, imports from the text import reader, and calls and refs from one
//! scan of identifier runs outside comments and strings. Nothing here is proved: the header
//! says `proved = false` and `test_known = false`, so every `test_block` is null.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Wyhash = std.hash.Wyhash;

const CodeIr = @import("CodeIr.zig");
const builder_mod = @import("builder.zig");
const validate_mod = @import("validate.zig");
const materialize = @import("materialize.zig");
const universal = @import("../syntax/universal.zig");
const import_config = @import("../syntax/import_config.zig");
const line_finder = @import("../scout/line_finder.zig");
const Finder = @import("../scout/finder.zig");

const Builder = builder_mod.Builder;
const FrontendVTable = builder_mod.FrontendVTable;
const ApproxRule = import_config.ApproxRule;
const ImportConfig = import_config.ImportConfig;
const LangRule = import_config.LangRule;

pub const Error = builder_mod.Error;

/// The row cap of one file for each of calls, refs, strings and comments, as the tree
/// frontends cap their rows. Calls and refs past the cap set the header truncation flags.
pub const ROWS_PER_FILE_MAX: u32 = 16_384;

const GRAMMAR_SEED: u64 = 0x61_70_70_72_6f_78; // "approx"
const SCHEMA_SEED: u64 = 0x73_63_68_65_6d_61; // "schema"
const NO_WORD: u32 = std.math.maxInt(u32);
/// The version of the text scan rules; a change of the scan that changes rows bumps it, so
/// `schema_hash` drops buffers of the old scan.
const SCAN_VERSION: u32 = 3;

pub const Input = struct {
    path: []const u8,
    content: []const u8,
    /// The language id that keys `imports.zon` (`lang_of(config, path)`); "" when none is known.
    lang: []const u8,
    /// The loaded config with its runtime overrides; null reads the embedded default.
    config: ?*const ImportConfig = null,
};

/// The frontend state of one `FrontendVTable.lower` call. `flags` receives the header flags
/// that the caller passes to `Builder.finish`.
pub const Context = struct {
    arena: Allocator,
    input: Input,
    flags: CodeIr.HeaderFlags = .{},
};

/// The language id of `path` for the `imports.zon` lookup ("" when none is known): the id of
/// the grammar tables when `imports.zon` has a rule for it, else the rule whose `.extensions`
/// holds the extension of `path`, so a language added in `imports.zon` alone is found.
pub fn lang_of(config: ?*const ImportConfig, path: []const u8) []const u8 {
    const known = universal.language_for_path(path).id;
    if (known.len > 0 and lang_rule(config, known) != null) return known;
    const extension = std.fs.path.extension(path);
    if (extension.len == 0) return known;
    const by_extension = if (config) |loaded|
        lang_of_extension_loaded(loaded, extension)
    else
        lang_of_extension_default(extension);
    return by_extension orelse known;
}

fn lang_of_extension_default(extension: []const u8) ?[]const u8 {
    for (import_config.DEFAULT_CONFIG.languages) |rule| {
        if (has_extension(rule.extensions, extension)) return rule.lang;
    }
    return null;
}

/// The map order is not fixed: of the rules that hold `extension`, the least lang id wins, so
/// the result does not depend on the order of the merge.
fn lang_of_extension_loaded(config: *const ImportConfig, extension: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var rules = config.rules.valueIterator();
    while (rules.next()) |rule| {
        if (!has_extension(rule.extensions, extension)) continue;
        if (found) |least| {
            if (std.mem.order(u8, rule.lang, least) != .lt) continue;
        }
        found = rule.lang;
    }
    return found;
}

fn has_extension(extensions: []const []const u8, extension: []const u8) bool {
    for (extensions) |item| {
        if (std.mem.eql(u8, item, extension)) return true;
    }
    return false;
}

pub fn frontend_vtable() FrontendVTable {
    return .{ .frontend = .approximate, .lower = lower_frontend };
}

fn lower_frontend(
    context: *anyopaque,
    gpa: Allocator,
    builder: *Builder,
) FrontendVTable.LowerError!void {
    const state: *Context = @ptrCast(@alignCast(context));
    state.flags = try encode(state.arena, gpa, builder, state.input);
}

/// Lowers `input` into one CodeIr buffer that `gpa` owns; `arena` holds the work memory.
pub fn lower(gpa: Allocator, arena: Allocator, input: Input) Error![]align(8) u8 {
    var builder: Builder = .empty;
    defer builder.deinit(arena);
    var context: Context = .{ .arena = arena, .input = input };
    const vtable = frontend_vtable();
    vtable.lower(&context, arena, &builder) catch |err| switch (err) {
        error.NotLowered => unreachable, // `encode` never refuses a file.
        else => |rest| return rest,
    };
    assert(!context.flags.proved);
    return builder.finish(gpa, .{
        .frontend = vtable.frontend,
        .flags = context.flags,
        .schema_hash = schema_hash(input.config, input.lang, input.path),
        .grammar_hash = grammar_hash(input.lang),
        .content = input.content,
    });
}

/// The identity of the approximate frontend for one language: no grammar, so no ABI.
pub fn grammar_hash(lang: []const u8) u64 {
    var hasher: Wyhash = .init(GRAMMAR_SEED);
    hash_bytes(&hasher, @tagName(CodeIr.Frontend.approximate));
    hash_bytes(&hasher, lang);
    return hasher.final();
}

/// The format version, the frontend, the merged rule of `lang` (approx markers and import
/// rules) and the line finder that reads the defs of `path`.
pub fn schema_hash(config: ?*const ImportConfig, lang: []const u8, path: []const u8) u64 {
    var hasher: Wyhash = .init(SCHEMA_SEED);
    hasher.update(std.mem.asBytes(&CodeIr.FORMAT_VERSION));
    hasher.update(std.mem.asBytes(&SCAN_VERSION));
    hash_bytes(&hasher, @tagName(CodeIr.Frontend.approximate));
    hash_bytes(&hasher, lang);
    hash_value(&hasher, ?LangRule, lang_rule(config, lang));
    hash_value(&hasher, ?line_finder.Syntax, line_finder.syntax_of(path));
    return hasher.final();
}

fn lang_rule(config: ?*const ImportConfig, lang: []const u8) ?LangRule {
    if (config) |loaded| return loaded.get(lang);
    return ImportConfig.default_rule(lang);
}

/// The approx markers of `lang`; a language with no rule has none (all text is code).
pub fn approx_rule(config: ?*const ImportConfig, lang: []const u8) ApproxRule {
    const rule = lang_rule(config, lang) orelse return .{};
    return rule.lower.approx;
}

fn hash_bytes(hasher: *Wyhash, bytes: []const u8) void {
    const len: u64 = bytes.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(bytes);
}

/// Hashes a config value field by field. The recursion follows the type, so its depth is the
/// fixed nesting depth of the config types.
fn hash_value(hasher: *Wyhash, comptime T: type, value: T) void {
    switch (@typeInfo(T)) {
        .bool => hasher.update(&.{@intFromBool(value)}),
        .int => hasher.update(std.mem.asBytes(&value)),
        .@"enum" => hash_bytes(hasher, @tagName(value)),
        .optional => |info| {
            if (value) |child| {
                hasher.update(&.{1});
                hash_value(hasher, info.child, child);
            } else {
                hasher.update(&.{0});
            }
        },
        .pointer => |info| {
            comptime assert(info.size == .slice);
            if (info.child == u8) {
                hash_bytes(hasher, value);
            } else {
                const len: u64 = value.len;
                hasher.update(std.mem.asBytes(&len));
                for (value) |item| hash_value(hasher, info.child, item);
            }
        },
        .@"struct" => |info| {
            inline for (info.field_names, info.field_types) |name, Field| {
                hash_value(hasher, Field, @field(value, name));
            }
        },
        else => @compileError("hash_value: unsupported config type " ++ @typeName(T)),
    }
}

const SpanKind = enum(u8) { line_comment, block_comment, string };

/// A comment or string range; `end` is past the last byte (a line comment stops before `\r`).
const Span = struct { start: u32, end: u32, kind: SpanKind };

/// One identifier run outside comments and strings. `chain_start` begins the dotted chain
/// that ends at this word (`M.lookup`); `qualifier_end` ends the chain before the separator.
/// `call`: `(` follows the word and the word is not a control keyword (`if (`).
const Word = struct {
    start: u32,
    end: u32,
    chain_start: u32,
    qualifier_end: u32,
    call: bool,
};

const Scan = struct {
    spans: []const Span,
    words: []const Word,
    words_truncated: bool,
    /// A word past the cap opened a call.
    calls_truncated: bool,
};

/// Adds the nodes of `input` to `builder` and returns the header flags.
fn encode(
    arena: Allocator,
    gpa: Allocator,
    builder: *Builder,
    input: Input,
) Error!CodeIr.HeaderFlags {
    const content = input.content;
    if (content.len > CodeIr.BUFFER_BYTES_MAX) return error.TooLarge;
    const rule = approx_rule(input.config, input.lang);
    const scanned = try scan(arena, content, rule);
    const line_starts = try builder_mod.line_starts_of(arena, content);

    const lf_defs = if (line_finder.syntax_of(input.path)) |syntax|
        try line_finder.defs(arena, syntax, content)
    else
        try line_finder.guess_defs(arena, content);
    const fb_syms = try universal.fallback_extract_symbols(arena, input.path, content);
    const merged_syms = if (lf_defs.len > 0)
        try universal.merge_symbol_rows_by_line(
            arena,
            fb_syms,
            try universal.extract_symbols(arena, input.path, content, lf_defs, .unknown),
        )
    else
        fb_syms;
    var def_names: std.ArrayList(u32) = .empty;
    try def_names.ensureTotalCapacity(arena, merged_syms.len);
    for (merged_syms) |sym| {
        const def: Finder.Def = .{
            .name = sym.name,
            .kind = sym.kind,
            .first = sym.line,
            .last = sym.end_line,
            .signature = sym.signature,
        };
        const name_at = offset_in(content, def.name);
        if (name_at) |at| {
            // A def that the line finder saw inside a comment or a string is not code.
            if (span_at(scanned.spans, at) != null) continue;
            def_names.appendAssumeCapacity(at);
        }
        try add_def(gpa, builder, content, line_starts, def);
    }
    std.mem.sort(u32, def_names.items, {}, std.sort.asc(u32));

    const imports = try universal.fallback_extract_imports(arena, input.path, content);
    for (imports) |row| {
        const start = offset_in(content, row.text) orelse
            line_start(line_starts, content.len, row.line);
        // An import line inside a comment or a string is not code.
        if (span_at(scanned.spans, start) != null) continue;
        _ = try builder.leaf(gpa, .{
            .tag = .import,
            .sub = @backingInt(row.kind),
            .name = try builder.intern(gpa, row.target),
            .start_byte = start,
            .end_byte = start,
            .data = .{ .a = @backingInt(try builder.intern(gpa, row.alias)) },
        });
    }

    // The scan caps the words, so the calls (a subset of the words) stay under the cap.
    const flags: CodeIr.HeaderFlags = .{
        .refs_truncated = scanned.words_truncated,
        .calls_truncated = scanned.calls_truncated,
    };
    for (scanned.words) |word| {
        if (!word.call) continue;
        // The name of a def at its own def site (`def foo(x)`) is not a call.
        if (is_def_site(def_names.items, word.start)) continue;
        const callee = try builder.intern(gpa, content[word.chain_start..word.end]);
        _ = try builder.leaf(gpa, .{
            .tag = .call,
            .name = callee,
            .start_byte = word.chain_start,
            .end_byte = word.chain_start,
            // No alias resolution: the resolved callee is the callee text.
            .data = .{ .a = @backingInt(callee), .b = @backingInt(CodeIr.NodeIndex.none) },
        });
    }
    for (scanned.words) |word| {
        const kind: universal.RefKind = if (is_def_site(def_names.items, word.start))
            .definition
        else if (word.call) .call else .use;
        const qualifier = content[word.chain_start..word.qualifier_end];
        _ = try builder.leaf(gpa, .{
            .tag = .ref,
            .flags = .{ .is_member = qualifier.len > 0 },
            .sub = @backingInt(kind),
            .name = try builder.intern(gpa, content[word.start..word.end]),
            .start_byte = word.start,
            .end_byte = word.start,
            .data = .{ .a = @backingInt(try builder.intern(gpa, qualifier)) },
        });
    }
    try add_spans(gpa, builder, content, scanned.spans, .string);
    try add_spans(gpa, builder, content, scanned.spans, .line_comment);
    assert(!flags.proved);
    assert(!flags.test_known);
    return flags;
}

fn order_u32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

/// Whether a def name starts at byte `start`; `def_names` is sorted.
fn is_def_site(def_names: []const u32, start: u32) bool {
    return std.sort.binarySearch(u32, def_names, start, order_u32) != null;
}

fn add_def(
    gpa: Allocator,
    builder: *Builder,
    content: []const u8,
    line_starts: []const u32,
    def: Finder.Def,
) Error!void {
    assert(def.first >= 1);
    const start = line_start(line_starts, content.len, def.first);
    const last = @max(def.first, def.last);
    const end = @max(start, line_start(line_starts, content.len, last + 1));
    var record = [CodeIr.DEF_EXTRA_WORDS]u32{ end, 0, 0, 0 };
    if (def.signature.len == 0) {
        // No signature from the finder: the def line is its signature.
        const head = std.mem.trim(u8, materialize.line_text_at(content, start), " \t\r");
        const head_at = offset_in(content, head) orelse start;
        record[1] = head_at;
        record[2] = @intCast(head.len);
    } else if (offset_in(content, def.signature)) |at| {
        record[1] = at;
        record[2] = @intCast(def.signature.len);
    } else {
        record[1] = CodeIr.SIGNATURE_IN_STRING;
        record[3] = @backingInt(try builder.intern(gpa, def.signature));
    }
    const extra = try builder.add_extra(gpa, &record);
    _ = try builder.leaf(gpa, .{
        .tag = .def,
        .sub = @backingInt(def.kind),
        .name = try builder.intern(gpa, def.name),
        .start_byte = start,
        .end_byte = end,
        .data = .{ .a = last, .b = @backingInt(extra) },
    });
}

/// Adds the string spans (`kind == .string`) or the comment spans (any comment kind), each up
/// to `ROWS_PER_FILE_MAX`.
fn add_spans(
    gpa: Allocator,
    builder: *Builder,
    content: []const u8,
    spans: []const Span,
    kind: SpanKind,
) Error!void {
    var count: u32 = 0;
    for (spans) |span| {
        if (count >= ROWS_PER_FILE_MAX) break;
        switch (span.kind) {
            .string => {
                if (kind != .string) continue;
                assert(span.end >= span.start + 2);
                const value = content[span.start + 1 .. span.end - 1];
                _ = try builder.leaf(gpa, .{
                    .tag = .string,
                    .start_byte = span.start,
                    .end_byte = span.start,
                    .data = .{
                        .a = @backingInt(try builder.intern(gpa, value)),
                        .b = span.end,
                    },
                });
            },
            .line_comment, .block_comment => {
                if (kind == .string) continue;
                const comment_kind: universal.CommentKind =
                    if (span.kind == .line_comment) .line else .block;
                _ = try builder.leaf(gpa, .{
                    .tag = .comment,
                    .sub = @backingInt(comment_kind),
                    .start_byte = span.start,
                    .end_byte = span.start,
                    .data = .{ .a = span.end },
                });
            },
        }
        count += 1;
    }
}

/// One pass over `content`: comment and string spans by the markers of `rule`, and the
/// identifier runs between them. Each step moves `at` forward, so the loop ends.
fn scan(arena: Allocator, content: []const u8, rule: ApproxRule) Allocator.Error!Scan {
    assert(content.len <= CodeIr.BUFFER_BYTES_MAX);
    const len: u32 = @intCast(content.len);
    var spans: std.ArrayList(Span) = .empty;
    var words: std.ArrayList(Word) = .empty;
    var words_truncated = false;
    var calls_truncated = false;
    // A quote with no close before the end of the file reads as code, and so does every
    // later quote of that byte: this keeps the scan linear.
    var unclosed: [256]bool = @splat(false);
    var chain_start: u32 = 0;
    var chain_end: u32 = NO_WORD;
    var at: u32 = 0;
    while (at < len) {
        const rest = content[at..];
        if (rule.block_comment_open.len > 0 and
            std.mem.startsWith(u8, rest, rule.block_comment_open))
        {
            const end = block_comment_end(content, at, rule);
            try spans.append(arena, .{ .start = at, .end = end, .kind = .block_comment });
            at = end;
            continue;
        }
        if (starts_with_any(rest, rule.line_comments)) {
            const end = line_comment_end(content, at);
            try spans.append(arena, .{
                .start = at,
                .end = trim_carriage_return(content, at, end),
                .kind = .line_comment,
            });
            at = @max(end, at + 1);
            continue;
        }
        const byte = content[at];
        if (!unclosed[byte] and std.mem.findScalar(u8, rule.string_quotes, byte) != null) {
            if (string_end(content, at)) |end| {
                try spans.append(arena, .{ .start = at, .end = end, .kind = .string });
                at = end;
                continue;
            }
            unclosed[byte] = true;
        }
        if (is_word_start(byte)) {
            const end = word_end(content, at);
            const chained = chain_end != NO_WORD and is_separator(content[chain_end..at]);
            if (!chained) chain_start = at;
            const qualifier_end = if (chained) chain_end else at;
            const call = opens_call(content, end) and
                !universal.is_control_keyword(content[at..end]);
            if (words.items.len < ROWS_PER_FILE_MAX) {
                try words.append(arena, .{
                    .start = at,
                    .end = end,
                    .chain_start = chain_start,
                    .qualifier_end = qualifier_end,
                    .call = call,
                });
            } else {
                words_truncated = true;
                if (call) calls_truncated = true;
            }
            chain_end = end;
            at = end;
            continue;
        }
        if (std.ascii.isDigit(byte)) {
            at = number_end(content, at);
            continue;
        }
        at += 1;
    }
    assert(at == len);
    return .{
        .spans = spans.items,
        .words = words.items,
        .words_truncated = words_truncated,
        .calls_truncated = calls_truncated,
    };
}

fn starts_with_any(text: []const u8, markers: []const []const u8) bool {
    for (markers) |marker| {
        if (marker.len > 0 and std.mem.startsWith(u8, text, marker)) return true;
    }
    return false;
}

/// The end of the block comment that opens at `at`: past the close marker, else the end of
/// the line with no close marker set, else the end of the file.
fn block_comment_end(content: []const u8, at: u32, rule: ApproxRule) u32 {
    const open_end = at + @as(u32, @intCast(rule.block_comment_open.len));
    assert(open_end <= content.len);
    const close = rule.block_comment_close;
    if (close.len == 0) return line_comment_end(content, open_end);
    const found = std.mem.findPos(u8, content, open_end, close) orelse return @intCast(content.len);
    return @intCast(found + close.len);
}

fn line_comment_end(content: []const u8, at: u32) u32 {
    const found = std.mem.findScalarPos(u8, content, at, '\n') orelse content.len;
    return @intCast(found);
}

fn trim_carriage_return(content: []const u8, start: u32, end: u32) u32 {
    if (end > start and content[end - 1] == '\r') return end - 1;
    return end;
}

/// The end of the string that opens at `at`, past its close quote; a backslash escapes the
/// next byte. Null: no close quote before the end of the file.
fn string_end(content: []const u8, at: u32) ?u32 {
    const quote = content[at];
    var index: usize = at + 1;
    while (index < content.len) {
        const byte = content[index];
        if (byte == '\\') {
            index += 2;
            continue;
        }
        if (byte == quote) return @intCast(index + 1);
        index += 1;
    }
    return null;
}

fn is_word_start(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte >= 0x80;
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

fn word_end(content: []const u8, at: u32) u32 {
    var index: usize = at;
    while (index < content.len and is_word_byte(content[index])) index += 1;
    assert(index > at);
    return @intCast(index);
}

/// A number literal, its suffix and its fraction (`0x1F`, `1.5e3`, `10_000u`). A dot is
/// part of the number only before a digit, so `0..len` and `xs[0].save` keep their words.
fn number_end(content: []const u8, at: u32) u32 {
    var index: usize = at;
    while (index < content.len) {
        const byte = content[index];
        const fraction = byte == '.' and index + 1 < content.len and
            std.ascii.isDigit(content[index + 1]);
        if (!is_word_byte(byte) and !fraction) break;
        index += 1;
    }
    assert(index > at);
    return @intCast(index);
}

/// A member separator between two words of one chain.
fn is_separator(between: []const u8) bool {
    return std.mem.eql(u8, between, ".") or std.mem.eql(u8, between, "::");
}

/// Whether `(` follows the word that ends at `end`, after blanks on the same line.
fn opens_call(content: []const u8, end: u32) bool {
    var index: usize = end;
    while (index < content.len and (content[index] == ' ' or content[index] == '\t')) {
        index += 1;
    }
    return index < content.len and content[index] == '(';
}

/// The span that holds byte `offset`, if any; `spans` is sorted by start and does not overlap.
fn span_at(spans: []const Span, offset: u32) ?Span {
    var low: usize = 0;
    var high: usize = spans.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (spans[middle].start <= offset) low = middle + 1 else high = middle;
    }
    if (low == 0) return null;
    const span = spans[low - 1];
    if (offset < span.end) return span;
    return null;
}

/// The byte offset of `slice` in `content` when `slice` points into it.
fn offset_in(content: []const u8, slice: []const u8) ?u32 {
    const base = @intFromPtr(content.ptr);
    const at = @intFromPtr(slice.ptr);
    if (at < base or at + slice.len > base + content.len) return null;
    return @intCast(at - base);
}

/// The first byte of 1-based `line`; past the last line: the end of the content.
fn line_start(line_starts: []const u32, content_len: usize, line: u32) u32 {
    assert(line_starts.len > 0);
    assert(content_len <= CodeIr.BUFFER_BYTES_MAX);
    if (line == 0) return 0;
    if (line > line_starts.len) return @intCast(content_len);
    return line_starts[line - 1];
}

// ---------------------------------------------------------------------------------------------
// Tests

const testing = std.testing;

const HASKELL_SAMPLE =
    \\module Main where
    \\
    \\import qualified Data.Map as M
    \\import Data.List (sortBy)
    \\
    \\{- hidden_block (x) -}
    \\-- hidden_line (y)
    \\greet :: String -> String
    \\greet name = "hello hidden_string (z) " ++ name
    \\
    \\main :: IO ()
    \\main = do
    \\  putStrLn (greet "world")
    \\  print (M.lookup 1 table)
    \\
;

const Rows = struct {
    symbols: []const universal.SymbolRow,
    calls: []const universal.CallRow,
    refs: []const universal.RefRow,
    imports: []const universal.ImportRow,
    strings: []const universal.StringRow,
    comments: []const universal.CommentRow,
};

fn rows_of(arena: Allocator, bytes: []align(8) const u8, input: Input) !Rows {
    try validate_mod.validate(arena, bytes);
    const view: CodeIr.View = .init(bytes);
    const source: materialize.SourceView = .{ .path = input.path, .content = input.content };
    return .{
        .symbols = try materialize.symbols(arena, view, source),
        .calls = try materialize.calls(arena, view, source),
        .refs = try materialize.refs(arena, view, source),
        .imports = try materialize.imports(arena, view, source),
        .strings = try materialize.strings(arena, view, source),
        .comments = try materialize.comments(arena, view, source),
    };
}

fn header_of(bytes: []align(8) const u8) *const CodeIr.Header {
    return @ptrCast(bytes.ptr);
}

fn has_ref(refs: []const universal.RefRow, name: []const u8) bool {
    for (refs) |row| {
        if (std.mem.eql(u8, row.name, name)) return true;
    }
    return false;
}

fn has_call(calls: []const universal.CallRow, callee: []const u8) bool {
    for (calls) |row| {
        if (std.mem.eql(u8, row.callee, callee)) return true;
    }
    return false;
}

test "lower_approx: Haskell sample lowers to valid rows that are not proved" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input: Input = .{ .path = "src/Main.hs", .content = HASKELL_SAMPLE, .lang = "haskell" };
    const bytes = try lower(testing.allocator, arena, input);
    defer testing.allocator.free(bytes);
    const header = header_of(bytes);
    try testing.expectEqual(@backingInt(CodeIr.Frontend.approximate), header.frontend);
    try testing.expect(!header.header_flags().proved);
    try testing.expect(!header.header_flags().test_known);
    try testing.expect(!header.header_flags().refs_truncated);
    try testing.expectEqual(grammar_hash("haskell"), header.grammar_hash);
    try testing.expect(header.grammar_hash != grammar_hash("elixir"));

    const rows = try rows_of(arena, bytes, input);
    var greet_def = false;
    var main_def = false;
    for (rows.symbols) |row| {
        try testing.expectEqual(null, row.test_block);
        if (std.mem.eql(u8, row.name, "greet")) greet_def = true;
        if (std.mem.eql(u8, row.name, "main")) main_def = true;
    }
    try testing.expect(greet_def);
    try testing.expect(main_def);

    try testing.expectEqual(2, rows.imports.len);
    try testing.expectEqualStrings("Data.List (sortBy)", rows.imports[1].target);
    try testing.expectEqual(null, rows.imports[0].test_block);

    try testing.expect(has_call(rows.calls, "putStrLn"));
    try testing.expect(has_call(rows.calls, "print"));
    for (rows.calls) |row| try testing.expectEqual(null, row.test_block);

    for ([_][]const u8{ "hidden_block", "hidden_line", "hidden_string", "x", "y", "z" }) |name| {
        try testing.expect(!has_ref(rows.refs, name));
        try testing.expect(!has_call(rows.calls, name));
    }
    var lookup_seen = false;
    var greet_definition = false;
    for (rows.refs) |row| {
        try testing.expectEqual(null, row.test_block);
        if (std.mem.eql(u8, row.name, "lookup")) {
            lookup_seen = true;
            try testing.expect(row.is_member);
            try testing.expectEqualStrings("M", row.qualifier);
        }
        if (std.mem.eql(u8, row.name, "greet") and row.kind == .definition) greet_definition = true;
    }
    try testing.expect(lookup_seen);
    try testing.expect(greet_definition);

    try testing.expectEqual(2, rows.strings.len);
    try testing.expectEqualStrings("hello hidden_string (z) ", rows.strings[0].value);
    try testing.expectEqualStrings("world", rows.strings[1].value);

    try testing.expectEqual(2, rows.comments.len);
    try testing.expectEqual(universal.CommentKind.block, rows.comments[0].kind);
    try testing.expectEqualStrings("{- hidden_block (x) -}", rows.comments[0].text);
    try testing.expectEqual(universal.CommentKind.line, rows.comments[1].kind);
    try testing.expectEqualStrings("-- hidden_line (y)", rows.comments[1].text);
}

test "lower_approx: a language with no imports.zon rule reads as code only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = "// note(a)\nvalue = \"text\" + call(b)\n'unclosed \"also\n";
    const input: Input = .{
        .path = "notes.zzunknown",
        .content = content,
        .lang = lang_of(null, "notes.zzunknown"),
    };
    try testing.expectEqualStrings("", input.lang);
    const rule = approx_rule(null, input.lang);
    try testing.expectEqual(0, rule.line_comments.len);
    const bytes = try lower(testing.allocator, arena, input);
    defer testing.allocator.free(bytes);
    try testing.expect(!header_of(bytes).header_flags().proved);
    const rows = try rows_of(arena, bytes, input);
    try testing.expectEqual(0, rows.comments.len);
    try testing.expectEqual(0, rows.strings.len);
    try testing.expect(has_call(rows.calls, "note"));
    try testing.expect(has_call(rows.calls, "call"));
    try testing.expect(has_ref(rows.refs, "text"));
    try testing.expect(has_ref(rows.refs, "unclosed"));
}

test "lower_approx: a runtime imports.zon override changes the markers and the schema hash" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = "#  hidden_hash(a)\nf = 'hidden_quote(b)'\n";
    const input: Input = .{ .path = "src/F.hs", .content = content, .lang = "haskell" };
    const before_bytes = try lower(testing.allocator, arena, input);
    defer testing.allocator.free(before_bytes);
    const before = try rows_of(arena, before_bytes, input);
    try testing.expect(has_ref(before.refs, "hidden_hash"));
    try testing.expect(has_ref(before.refs, "hidden_quote"));

    var config = try ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    const override =
        \\.{ .languages = .{ .{ .lang = "haskell", .lower = .{ .approx = .{
        \\    .line_comments = .{"#"}, .string_quotes = "'" } } } } }
    ;
    try config.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try testing.expectEqual(0, faults.items.len);
    try testing.expectEqualStrings("'", approx_rule(&config, "haskell").string_quotes);

    var with_override = input;
    with_override.config = &config;
    const after_bytes = try lower(testing.allocator, arena, with_override);
    defer testing.allocator.free(after_bytes);
    const after = try rows_of(arena, after_bytes, with_override);
    try testing.expect(!has_ref(after.refs, "hidden_hash"));
    try testing.expect(!has_ref(after.refs, "hidden_quote"));
    try testing.expectEqual(1, after.comments.len);
    try testing.expectEqual(1, after.strings.len);
    try testing.expectEqualStrings("hidden_quote(b)", after.strings[0].value);
    try testing.expect(header_of(before_bytes).schema_hash != header_of(after_bytes).schema_hash);
    try testing.expectEqual(
        schema_hash(&config, "haskell", input.path),
        header_of(after_bytes).schema_hash,
    );
}

test "lower_approx: two runs give the same bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input: Input = .{ .path = "src/Main.hs", .content = HASKELL_SAMPLE, .lang = "haskell" };
    const first = try lower(testing.allocator, arena, input);
    defer testing.allocator.free(first);
    const second = try lower(testing.allocator, arena, input);
    defer testing.allocator.free(second);
    try testing.expectEqualSlices(u8, first, second);
}

fn lower_and_free(gpa: Allocator, input: Input) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const bytes = try lower(gpa, arena_state.allocator(), input);
    gpa.free(bytes);
}

test "lower_approx: every allocation failure returns an error and leaks nothing" {
    const input: Input = .{
        .path = "src/Small.hs",
        .content = "import Data.Maybe\n-- note\nf x = g (x) \"s\"\n",
        .lang = "haskell",
    };
    try testing.checkAllAllocationFailures(testing.allocator, lower_and_free, .{input});
}

test "lower_approx: the scan stops a quote with no close at the first such quote" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const rule: ApproxRule = .{ .string_quotes = "\"" };
    const scanned = try scan(arena_state.allocator(), "a \"b \"c\" d", rule);
    try testing.expectEqual(1, scanned.spans.len);
    try testing.expectEqual(2, scanned.spans[0].start);
    try testing.expectEqual(6, scanned.spans[0].end);
}

fn lower_rows(arena: Allocator, input: Input) !struct { bytes: []align(8) u8, rows: Rows } {
    const bytes = try lower(arena, arena, input);
    return .{ .bytes = bytes, .rows = try rows_of(arena, bytes, input) };
}

test "lower_approx: def sites and control keywords are not calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const content = "def foo(x)\n  if (x) bar(x)\n  while (y) return (z)\nend\n";
    const input: Input = .{ .path = "lib.zzunknown", .content = content, .lang = "" };
    const result = try lower_rows(arena_state.allocator(), input);
    try testing.expectEqual(1, result.rows.calls.len);
    try testing.expectEqualStrings("bar", result.rows.calls[0].callee);
    try testing.expectEqualStrings("bar", result.rows.calls[0].resolved_callee);
    var foo_definition = false;
    for (result.rows.refs) |row| {
        if (std.mem.eql(u8, row.name, "foo")) {
            try testing.expectEqual(universal.RefKind.definition, row.kind);
            foo_definition = true;
        }
        if (std.mem.eql(u8, row.name, "if")) {
            try testing.expectEqual(universal.RefKind.use, row.kind);
        }
    }
    try testing.expect(foo_definition);
}

test "lower_approx: words past the cap set the refs and calls truncation flags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var filler: std.ArrayList(u8) = .empty;
    for (0..ROWS_PER_FILE_MAX) |_| try filler.appendSlice(arena, "a ");

    const call_past_cap = try std.mem.concat(arena, u8, &.{ filler.items, "f(x)\n" });
    const past: Input = .{ .path = "a.zzunknown", .content = call_past_cap, .lang = "" };
    const past_result = try lower_rows(arena, past);
    try testing.expect(header_of(past_result.bytes).header_flags().refs_truncated);
    try testing.expect(header_of(past_result.bytes).header_flags().calls_truncated);
    try testing.expectEqual(ROWS_PER_FILE_MAX, past_result.rows.refs.len);
    try testing.expectEqual(0, past_result.rows.calls.len);

    const call_first = try std.mem.concat(arena, u8, &.{ "f(x) ", filler.items });
    const first: Input = .{ .path = "a.zzunknown", .content = call_first, .lang = "" };
    const first_result = try lower_rows(arena, first);
    try testing.expect(header_of(first_result.bytes).header_flags().refs_truncated);
    try testing.expect(!header_of(first_result.bytes).header_flags().calls_truncated);
    try testing.expectEqual(1, first_result.rows.calls.len);
}

test "lower_approx: a def on the last line with no newline holds the rows of that line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const content = "module M where\ngreet :: Text -> wrap(Text)";
    const input: Input = .{ .path = "src/M.hs", .content = content, .lang = "haskell" };
    const result = try lower_rows(arena_state.allocator(), input);
    try testing.expect(has_call(result.rows.calls, "wrap"));
    for (result.rows.calls) |row| {
        if (std.mem.eql(u8, row.callee, "wrap")) {
            try testing.expectEqualStrings("greet", row.enclosing);
        }
    }
}

test "lower_approx: a dot after a number keeps the next word" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const content = "xs[0].save()\nfor i in 0..len do\nfor j in 1..=count do\nv = 1.5e3\n";
    const input: Input = .{ .path = "a.zzunknown", .content = content, .lang = "" };
    const result = try lower_rows(arena_state.allocator(), input);
    try testing.expect(has_call(result.rows.calls, "save"));
    try testing.expect(has_ref(result.rows.refs, "save"));
    try testing.expect(has_ref(result.rows.refs, "len"));
    try testing.expect(has_ref(result.rows.refs, "count"));
    try testing.expect(!has_ref(result.rows.refs, "e3"));
}

test "lower_approx: each language of imports.zon resolves from a path to its markers" {
    const paths = [_][]const u8{
        "a.gleam", "a.hs", "a.ex", "a.ml", "a.nix", "a.scala", "a.kt", "a.swift", "a.pl",
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const config = try ImportConfig.load_default(arena_state.allocator());
    for (paths) |path| {
        const lang = lang_of(null, path);
        try testing.expect(lang.len > 0);
        const rule = approx_rule(null, lang);
        try testing.expect(rule.string_quotes.len > 0);
        try testing.expect(rule.line_comments.len > 0 or rule.block_comment_open.len > 0);
        try testing.expectEqualStrings(lang, lang_of(&config, path));
    }
    try testing.expectEqualStrings("gleam", lang_of(null, "src/app.gleam"));
    try testing.expectEqualStrings("haskell", lang_of(null, "src/Main.hs"));
    try testing.expectEqualStrings("", lang_of(null, "README"));
}

test "lower_approx: a language that only an imports.zon override adds gets its markers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("", lang_of(null, "a.mylang"));
    var config = try ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    const override =
        \\.{ .languages = .{ .{ .lang = "mylang", .extensions = .{".mylang"},
        \\    .lower = .{ .approx = .{ .line_comments = .{";;"}, .string_quotes = "\"" } } } } }
    ;
    try config.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try testing.expectEqual(0, faults.items.len);
    const lang = lang_of(&config, "src/a.mylang");
    try testing.expectEqualStrings("mylang", lang);
    const content = ";; hidden_note(a)\nrun(\"hidden_text\")\n";
    const input: Input = .{
        .path = "src/a.mylang",
        .content = content,
        .lang = lang,
        .config = &config,
    };
    const result = try lower_rows(arena, input);
    try testing.expectEqual(1, result.rows.comments.len);
    try testing.expectEqual(1, result.rows.strings.len);
    try testing.expect(has_call(result.rows.calls, "run"));
    try testing.expect(!has_ref(result.rows.refs, "hidden_note"));
    try testing.expect(!has_ref(result.rows.refs, "hidden_text"));
}

test {
    testing.refAllDecls(@This());
}
