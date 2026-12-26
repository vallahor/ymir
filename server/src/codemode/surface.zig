//! The call surface of the codemode helpers that this folder owns: the request fields of read{},
//! grep{}, edit{} and http{}, the keys that their results hold, and the check of a
//! `helper{key=...}` snippet in a text that a model reads. The field lists of the routes come
//! from the enums here, so a field has one spelling and a text cannot name a field that no
//! route takes.
const std = @import("std");
const assert = std.debug.assert;

/// The words that a Lua 5.4 script cannot write as a bare table key: `{until=1}` does not parse.
pub const LuaKeyword = enum {
    @"and",
    @"break",
    do,
    @"else",
    elseif,
    end,
    false,
    @"for",
    function,
    goto,
    @"if",
    in,
    local,
    nil,
    not,
    @"or",
    repeat,
    @"return",
    then,
    true,
    until,
    @"while",
};

pub fn is_lua_reserved(word: []const u8) bool {
    return std.meta.stringToEnum(LuaKeyword, word) != null;
}

/// The helpers whose calls a model-facing text shows as `helper{...}`.
pub const Helper = enum {
    read,
    grep,
    edit,
    http,
    img,
    files,
    symbols,
    db,
    git,
    subagent,

    /// The call names a verb after a dot: `subagent.review{}`. A text shows git as
    /// `git{args={...}}`, with no verb.
    pub fn has_verb(helper: Helper) bool {
        return switch (helper) {
            .subagent => true,
            .read, .grep, .edit, .http, .img, .files, .symbols, .db, .git => false,
        };
    }

    /// True when the table of the helper takes the field `name`; null: the fields of the
    /// helper are in another module (`helpers.SPECS`, `git/ops.zig`, `help.ARGUMENTS`).
    pub fn takes(helper: Helper, name: []const u8) ?bool {
        return switch (helper) {
            .read => std.meta.stringToEnum(ReadField, name) != null,
            .grep => std.meta.stringToEnum(GrepField, name) != null,
            .edit => std.meta.stringToEnum(EditField, name) != null,
            .http => std.meta.stringToEnum(HttpField, name) != null,
            .img => std.meta.stringToEnum(ImgField, name) != null,
            .files, .symbols, .db, .git, .subagent => null,
        };
    }
};

/// A key that the table of each helper takes: it shapes the result, it is not a field.
pub const CallOption = enum { expect, always, structured };

/// How a helper takes a field name.
pub const FieldClass = enum {
    /// The usage line and the field errors name it.
    advertised,
    /// A second name of an advertised field: the helper takes it, the field errors do not
    /// name it.
    alias,
    /// A name of an older route. An old call still runs with it; no text shows it. It can be a
    /// Lua reserved word, which a script writes as `["in"]`.
    legacy,
    /// A call option: how the call treats its result, not what it asks for.
    option,
};

/// The named fields of read{}.
pub const ReadField = enum {
    path,
    paths,
    qid,
    offset,
    limit,
    whole,
    lines,
    json,
    jsonl,
    outline,
    symbol,
    symbols,
    region,
    tail,
    match,
    match_regex,
    max_bytes,
    huge,
    full,

    pub fn class(field: ReadField) FieldClass {
        return switch (field) {
            .full => .alias,
            .path, .paths, .qid, .offset, .limit, .whole => .advertised,
            .lines, .json, .jsonl, .outline, .symbol, .symbols => .advertised,
            .region, .tail, .match, .match_regex, .max_bytes, .huge => .advertised,
        };
    }

    fn is_advertised(field: ReadField) bool {
        return field.class() == .advertised;
    }

    fn is_alias(field: ReadField) bool {
        return field.class() == .alias;
    }
};

/// The named fields of grep{}, on its two routes.
pub const GrepField = enum {
    pattern,
    patterns,
    path,
    paths,
    glob,
    ext,
    regex,
    case,
    icase,
    count,
    depth,
    max,
    limit,
    context,
    lines,
    extract,
    multiline,
    kinds,
    binary,
    huge,
    exclude,
    expand,
    body,
    where,
    select,
    order,
    group,
    agg,
    literal,
    ignoreCase,
    in,
    list,
    expect,
    always,

    pub fn class(field: GrepField) FieldClass {
        return switch (field) {
            .pattern, .patterns, .path, .paths, .glob, .ext, .regex => .advertised,
            .case, .icase, .count, .depth, .max, .limit, .context, .lines => .advertised,
            .extract, .multiline, .kinds, .binary, .huge, .exclude => .advertised,
            .expand, .body, .where, .select, .order, .group, .agg => .advertised,
            .literal => .alias,
            .ignoreCase, .in, .list => .legacy,
            .expect, .always => .option,
        };
    }

    /// Only the native search takes the field: its presence sends the call there. `body` and
    /// `context` send the call there by their value, so they are not in this set.
    pub fn is_native_only(field: GrepField) bool {
        return switch (field) {
            .expand, .ignoreCase, .in, .list => true,
            .pattern, .patterns, .path, .paths, .glob, .ext, .regex => false,
            .case, .icase, .count, .depth, .max, .limit, .context, .lines => false,
            .extract, .multiline, .kinds, .binary, .huge, .exclude => false,
            .body, .where, .select, .order, .group, .agg, .literal, .expect, .always => false,
        };
    }

    /// A field of the request that the two routes share.
    fn is_request(field: GrepField) bool {
        return switch (field) {
            .pattern, .patterns, .path, .paths, .glob, .ext, .regex => true,
            .case, .icase, .count, .depth, .max, .limit, .context, .lines => true,
            .extract, .multiline, .kinds, .binary, .huge, .exclude => true,
            .expand, .body, .where, .select, .order, .group, .agg => false,
            .literal, .ignoreCase, .in, .list, .expect, .always => false,
        };
    }

    fn is_advertised(field: GrepField) bool {
        return field.class() == .advertised;
    }
};

/// The named fields of edit{}, for one file by position and for many files by text.
pub const EditField = enum {
    mode,
    path,
    file,
    lines,
    line,
    last,
    replace,
    before,
    after,
    edits,
    seen,
    force,
    glob,
    paths,
    qid,
    find,
    with,
    regex,
    kinds,
    steps,
    expect,
    max_files,
    huge,
    dry,

    pub fn class(field: EditField) FieldClass {
        return switch (field) {
            .file => .alias,
            .expect => .option,
            .mode, .path, .lines, .line, .last, .replace, .before, .after => .advertised,
            .edits, .seen, .force, .glob, .paths, .qid, .find, .with => .advertised,
            .regex, .kinds, .steps, .max_files, .huge, .dry => .advertised,
        };
    }
};

/// The named fields of http{}.
pub const HttpField = enum {
    method,
    url,
    headers,
    query,
    body,
    body_kind,
    json,
    credential_bindings,
    credentials,
    auth,
    timeout_ms,
    max_response_bytes,

    pub fn class(_: HttpField) FieldClass {
        return .advertised;
    }
};

/// The named fields of img{}.
pub const ImgField = enum {
    path,
    paths,
    label,
    labels,
    max_side,
    attach,
    tile,
    crop,
    crops,
    compare,
    mode,
    threshold,
    sample,
    palette,
    contrast,

    pub fn class(_: ImgField) FieldClass {
        return .advertised;
    }
};
/// The visual/numeric comparison modes accepted by `img{compare=..., mode=...}`.
pub const ImgCompareMode = enum {
    both,
    side_by_side,
    diff,
    metrics,
};

fn any_field(comptime Field: type) fn (Field) bool {
    return struct {
        fn keep(_: Field) bool {
            return true;
        }
    }.keep;
}

fn count_where(comptime Field: type, comptime keep: fn (Field) bool) usize {
    var count: usize = 0;
    for (std.enums.values(Field)) |field| {
        if (keep(field)) count += 1;
    }
    return count;
}

/// The names of the fields of `Field` that `keep` takes, in the order of the enum.
fn names_where(
    comptime Field: type,
    comptime keep: fn (Field) bool,
) [count_where(Field, keep)][]const u8 {
    comptime {
        var names: [count_where(Field, keep)][]const u8 = undefined;
        var index: usize = 0;
        for (std.enums.values(Field)) |field| {
            if (!keep(field)) continue;
            names[index] = @tagName(field);
            index += 1;
        }
        assert(index == names.len);
        return names;
    }
}

/// The fields that a field error of read{} names.
pub const READ_REQUEST_FIELDS = names_where(ReadField, ReadField.is_advertised);
pub const READ_ALIASES = names_where(ReadField, ReadField.is_alias);
/// Each field name that read{} takes.
pub const READ_ACCEPTED = READ_REQUEST_FIELDS ++ READ_ALIASES;

/// The request fields that the two routes of grep{} share.
pub const GREP_REQUEST_FIELDS = names_where(GrepField, GrepField.is_request);
/// The fields that a field error of grep{} names: the request fields, then the two of the
/// native search.
pub const GREP_FIELDS = names_where(GrepField, GrepField.is_advertised);
/// Each field name that grep{} takes: the named ones, the old native names and the call options.
pub const GREP_ACCEPTED = names_where(GrepField, any_field(GrepField));
/// The fields whose presence sends a grep{} call to the native search.
pub const NATIVE_GREP_KEYS = names_where(GrepField, GrepField.is_native_only);

/// Each field name that edit{} takes.
pub const EDIT_REQUEST_FIELDS = names_where(EditField, any_field(EditField));

/// Each field name that http{} takes.
pub const HTTP_FIELDS = names_where(HttpField, any_field(HttpField));
/// Each field name that img{} takes.
pub const IMG_FIELDS = names_where(ImgField, any_field(ImgField));

/// A field that a text can show is a name that a Lua table constructor takes as it is.
fn refuse_reserved_fields(comptime Field: type) void {
    for (std.enums.values(Field)) |field| {
        if (field.class() == .legacy) continue;
        if (is_lua_reserved(@tagName(field))) @compileError(
            @typeName(Field) ++ "." ++ @tagName(field) ++
                " is a Lua reserved word: a script cannot write it as a bare key",
        );
    }
}

comptime {
    // `stringToEnum` sorts the keyword set for each field name.
    @setEvalBranchQuota(200_000);
    for (.{ ReadField, GrepField, EditField, HttpField, ImgField }) |Field| refuse_reserved_fields(Field);
    assert(GREP_FIELDS.len == GREP_REQUEST_FIELDS.len + 7);
    assert(READ_ACCEPTED.len == @typeInfo(ReadField).@"enum".field_names.len);
}

// ---- result shapes

/// The keys of a result table that a contract names.
pub const ResultKey = enum {
    text,
    content,
    lines,
    total,
    items,
    rows,
    count,
    more,
    paths,
    qid,
    data,
    ok,
    @"error",
};

/// What a read{} or grep{} call returns, by the mode of the call.
pub const Shape = enum {
    /// read{path}: the whole file.
    read_whole,
    /// read{path, lines={a,b}} and read{path, offset, limit}: one range of lines.
    read_slice,
    /// read{path, lines={{a,b},{c,d}}}: two or more ranges of one file.
    read_ranges,
    /// read{path, tail=N}.
    read_tail,
    /// read{path, match="..."}.
    read_match,
    /// read{path, region={...}}.
    read_region,
    /// read{path, outline=true}.
    read_outline,
    /// read{path, symbol="..."} and read{path, symbols={...}}: definitions by name.
    read_symbol,
    /// read{path, json=true}.
    read_json,
    /// read{path, jsonl=true}.
    read_jsonl,
    /// read{paths={...}} and read{qid}: one item for each file.
    read_batch,
    /// grep{} with hits as rows.
    grep_result,
    /// grep{count=true} on the native search: the rows are counts, and no total is given.
    grep_count,
    /// grep{} on a route that gives no rows: a native option that the row search does not
    /// take, or a catalog without a workspace root.
    grep_text,
    /// A call that failed under expect="any": the error as data.
    failure,
};

const FILE_KEYS = [_]ResultKey{ .text, .content, .lines, .total };

/// The keys that a result of `shape` holds, each with a value that is not nil.
pub fn result_keys(shape: Shape) []const ResultKey {
    return switch (shape) {
        .read_whole, .read_slice, .read_tail, .read_match => &FILE_KEYS,
        .read_ranges, .read_region => &.{ .text, .total },
        .read_outline, .read_symbol => &.{ .text, .items, .total },
        .read_json => &.{ .text, .content, .data, .total },
        .read_jsonl => &.{ .text, .content, .rows, .items, .total },
        .read_batch => &.{ .text, .items, .paths },
        .grep_result => &.{ .text, .rows, .count, .more, .paths, .total, .qid },
        .grep_count => &.{ .text, .rows, .count, .more, .paths, .qid },
        .grep_text => &.{.text},
        .failure => &.{ .ok, .text, .@"error" },
    };
}

// ---- snippets

/// One `helper{...}` call in a text.
pub const Call = struct {
    helper: Helper,
    /// The verb of `subagent.<verb>{}`, else empty. A placeholder keeps its
    /// angle brackets: `<verb>`.
    verb: []const u8,
    /// The call as the text shows it, from the helper name to the last brace.
    text: []const u8,
    /// The text between the outer braces; to the end of the text when `closed` is false.
    body: []const u8,
    /// The outer braces close.
    closed: bool,

    /// The verb stands for each verb: `subagent.<verb>{}`.
    pub fn any_verb(call: Call) bool {
        return call.verb.len > 0 and call.verb[0] == '<';
    }

    pub fn keys(call: Call) Keys {
        return .{ .body = table_text(call.body) };
    }
};

/// What is wrong with a snippet.
pub const Problem = union(enum) {
    /// The text is not one `helper{...}` call.
    not_a_call,
    /// The name before the brace is not a helper, or it has a verb where the helper takes none.
    unknown_helper: []const u8,
    /// The braces of the call do not close.
    unclosed,
    /// A key of the call's table that the helper does not take.
    unknown_field: []const u8,
    /// A key written as a bare name that is a Lua reserved word: the script does not parse.
    reserved_key: []const u8,
};

/// One key of a table constructor in a snippet.
pub const Key = struct {
    name: []const u8,
    /// A key of the call's own table, not of a table inside it.
    top: bool,
    /// Written as a name (`key=`), not as `["key"]=`.
    bare: bool,
};

fn is_name_start(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn is_name_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn skip_spaces(text: []const u8, from: usize) usize {
    var index = from;
    while (index < text.len and std.ascii.isWhitespace(text[index])) index += 1;
    return index;
}

/// The index after the Lua string that starts at `from`: a quoted string on one line, or a
/// long bracket. `from` when no string that closes starts there, so a lone quote in prose is
/// a plain byte.
fn skip_string(text: []const u8, from: usize) usize {
    assert(from < text.len);
    const first = text[from];
    if (first == '"' or first == '\'') {
        var index = from + 1;
        while (index < text.len) : (index += 1) {
            const byte = text[index];
            if (byte == '\n') return from;
            if (byte == '\\') {
                index += 1;
                continue;
            }
            if (byte == first) return index + 1;
        }
        return from;
    }
    if (first != '[') return from;
    var level: usize = 0;
    while (from + 1 + level < text.len and text[from + 1 + level] == '=') level += 1;
    const open_end = from + 1 + level;
    if (open_end >= text.len or text[open_end] != '[') return from;
    var index = open_end + 1;
    while (std.mem.findScalarPos(u8, text, index, ']')) |close| {
        const tail = close + 1 + level;
        if (tail < text.len and text[tail] == ']' and
            std.mem.allEqual(u8, text[close + 1 .. tail], '='))
        {
            return tail + 1;
        }
        index = close + 1;
    }
    return from;
}

/// The index of the brace that closes the one at `open`; null: it does not close.
fn closing_brace(text: []const u8, open: usize) ?usize {
    assert(text[open] == '{');
    var depth: usize = 0;
    var index = open;
    while (index < text.len) {
        const after = skip_string(text, index);
        if (after != index) {
            index = after;
            continue;
        }
        switch (text[index]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return index;
            },
            else => {},
        }
        index += 1;
    }
    return null;
}

/// The text of the table that the call takes. A format string writes each brace twice, so
/// its call reads as a table in a table: the keys are those of the inner one.
fn table_text(body: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{') return body;
    const close = closing_brace(trimmed, 0) orelse return body;
    if (close != trimmed.len - 1) return body;
    return trimmed[1..close];
}

const Head = struct {
    name: []const u8,
    verb: []const u8,
    /// The index of the brace that opens the table.
    open: usize,
};

/// The `name{` or `name.verb{` that starts at `from`.
fn head_at(text: []const u8, from: usize) ?Head {
    if (from >= text.len or !is_name_start(text[from])) return null;
    var index = from;
    while (index < text.len and is_name_byte(text[index])) index += 1;
    const name = text[from..index];
    var verb: []const u8 = "";
    if (index < text.len and text[index] == '.') {
        const verb_start = index + 1;
        index = verb_start;
        while (index < text.len and
            (is_name_byte(text[index]) or text[index] == '<' or text[index] == '>')) index += 1;
        verb = text[verb_start..index];
        if (verb.len == 0) return null;
    }
    if (index >= text.len or text[index] != '{') return null;
    return .{ .name = name, .verb = verb, .open = index };
}

fn call_of(text: []const u8, from: usize, head: Head, helper: Helper) Call {
    const close = closing_brace(text, head.open) orelse return .{
        .helper = helper,
        .verb = head.verb,
        .text = text[from..],
        .body = text[head.open + 1 ..],
        .closed = false,
    };
    return .{
        .helper = helper,
        .verb = head.verb,
        .text = text[from .. close + 1],
        .body = text[head.open + 1 .. close],
        .closed = true,
    };
}

/// The calls of the `Helper` set in a text, in order. A call in the table of another call is
/// not a call of its own.
pub const Calls = struct {
    text: []const u8,
    index: usize = 0,

    pub fn next(calls: *Calls) ?Call {
        const text = calls.text;
        while (calls.index < text.len) {
            const from = calls.index;
            calls.index += 1;
            if (from > 0 and (is_name_byte(text[from - 1]) or text[from - 1] == '.')) continue;
            const head = head_at(text, from) orelse continue;
            const helper = std.meta.stringToEnum(Helper, head.name) orelse continue;
            // `read.all{...}` is no call a text shows and `http.get(...)` takes no table.
            if (helper.has_verb() != (head.verb.len > 0)) continue;
            const call = call_of(text, from, head, helper);
            calls.index = from + call.text.len;
            return call;
        }
        return null;
    }
};

/// The keys of a table constructor: those of the table itself and those of each table in it.
/// It reads the forms of a script (`key=value`, `["key"]=value`) and of a usage line
/// (`key`, `key?`, `a|b`, `key?=value`).
pub const Keys = struct {
    body: []const u8,
    index: usize = 0,
    depth: usize = 0,
    /// The next token starts an item of a table.
    at_item: bool = true,

    pub fn next(keys: *Keys) ?Key {
        const body = keys.body;
        while (keys.index < body.len) {
            if (keys.at_item) {
                keys.at_item = false;
                if (keys.key_here()) |key| return key;
                continue;
            }
            const after = skip_string(body, keys.index);
            if (after != keys.index) {
                keys.index = after;
                continue;
            }
            switch (body[keys.index]) {
                '{' => {
                    keys.depth += 1;
                    keys.at_item = true;
                },
                '(', '[' => keys.depth += 1,
                '}', ')', ']' => keys.depth -|= 1,
                ',', ';' => keys.at_item = true,
                // A usage line gives the forms of one item side by side: `path|paths|qid`.
                '|' => keys.at_item = keys.depth == 0,
                else => {},
            }
            keys.index += 1;
        }
        return null;
    }

    fn assigns(body: []const u8, at: usize) bool {
        if (at >= body.len or body[at] != '=') return false;
        return at + 1 >= body.len or body[at + 1] != '=';
    }

    /// The key that starts the item at the index. Without one the index stays, and the
    /// caller reads the item as a value.
    fn key_here(keys: *Keys) ?Key {
        const body = keys.body;
        const start = skip_spaces(body, keys.index);
        keys.index = start;
        if (start >= body.len) return null;
        const top = keys.depth == 0;
        if (body[start] == '[') {
            const quote = start + 1;
            if (quote >= body.len) return null;
            const after = skip_string(body, quote);
            if (after == quote or after >= body.len or body[after] != ']') return null;
            if (body[quote] == '[') return null;
            const equals = skip_spaces(body, after + 1);
            if (!assigns(body, equals)) return null;
            keys.index = equals + 1;
            return .{ .name = body[quote + 1 .. after - 1], .top = top, .bare = false };
        }
        if (!is_name_start(body[start])) return null;
        var index = start;
        while (index < body.len and is_name_byte(body[index])) index += 1;
        const name = body[start..index];
        // A usage line marks an optional field: `tail?`.
        if (index < body.len and body[index] == '?') index += 1;
        const rest = skip_spaces(body, index);
        if (assigns(body, rest)) {
            keys.index = rest + 1;
            return .{ .name = name, .top = top, .bare = true };
        }
        // A usage line names a field with no value: `read{path, tail?}`.
        if (top and (rest >= body.len or body[rest] == ',' or body[rest] == '|')) {
            keys.index = rest;
            return .{ .name = name, .top = true, .bare = true };
        }
        return null;
    }
};

/// The first problem of the keys of `call`. A bare key that is a reserved word is a problem at
/// each depth. A key of the call's own table is a problem when the helper does not take it;
/// for a helper whose fields are in another module, only the reserved words are refused.
pub fn check_keys(call: Call) ?Problem {
    if (!call.closed) return .unclosed;
    var keys = call.keys();
    while (keys.next()) |key| {
        if (key.bare and is_lua_reserved(key.name)) return .{ .reserved_key = key.name };
        if (!key.top) continue;
        if (std.meta.stringToEnum(CallOption, key.name) != null) continue;
        const known = call.helper.takes(key.name) orelse continue;
        if (!known) return .{ .unknown_field = key.name };
    }
    return null;
}

/// The problem of `text` as one call of a helper; null: none. The fields of read{}, grep{},
/// edit{} and http{} are checked against this file. For the other helpers only the helper
/// name and the reserved words are checked: their fields are in other modules.
pub fn check_snippet(text: []const u8) ?Problem {
    const head = head_at(text, 0) orelse return .not_a_call;
    const helper = std.meta.stringToEnum(Helper, head.name) orelse
        return .{ .unknown_helper = head.name };
    if (helper.has_verb() != (head.verb.len > 0)) {
        return .{ .unknown_helper = text[0..head.open] };
    }
    const call = call_of(text, 0, head, helper);
    if (!call.closed) return .unclosed;
    if (call.text.len != text.len) return .not_a_call;
    return check_keys(call);
}

/// `text`, after the compiler checked it with `check_snippet`: a text that shows a call
/// wraps the call in this, and a field that the helper does not take stops the build.
pub fn snippet(comptime text: []const u8) []const u8 {
    comptime {
        // `stringToEnum` sorts its name set for each key of the snippet.
        @setEvalBranchQuota(2_000_000);
        const problem = check_snippet(text) orelse return text;
        @compileError(switch (problem) {
            .not_a_call => "the snippet is not one helper{...} call: ",
            .unclosed => "the braces of the snippet do not close: ",
            .unknown_helper => |name| "the snippet names no helper (" ++ name ++ "): ",
            .unknown_field => |name| "the helper does not take the field " ++ name ++ ": ",
            .reserved_key => |name| "the key " ++ name ++ " is a Lua reserved word: ",
        } ++ text);
    }
}

const testing = std.testing;

fn expect_names(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}

test "codemode surface: the derived field lists keep the order that the field errors show" {
    const read_fields = [_][]const u8{
        "path",   "paths", "qid",   "offset",      "limit",     "whole",
        "lines",  "json",  "jsonl", "outline",     "symbol",    "symbols",
        "region", "tail",  "match", "match_regex", "max_bytes", "huge",
    };
    try expect_names(&read_fields, &READ_REQUEST_FIELDS);
    try expect_names(&.{"full"}, &READ_ALIASES);
    try expect_names(&(read_fields ++ [_][]const u8{"full"}), &READ_ACCEPTED);

    const grep_request = [_][]const u8{
        "pattern", "patterns", "path",    "paths",   "glob",      "ext",
        "regex",   "case",     "icase",   "count",   "depth",     "max",
        "limit",   "context",  "lines",   "extract", "multiline", "kinds",
        "binary",  "huge",     "exclude",
    };
    const grep_fields = grep_request ++ [_][]const u8{
        "expand", "body", "where", "select", "order", "group", "agg",
    };
    try expect_names(&grep_request, &GREP_REQUEST_FIELDS);
    try expect_names(&grep_fields, &GREP_FIELDS);
    const grep_older = [_][]const u8{ "literal", "ignoreCase", "in", "list", "expect", "always" };
    try expect_names(&(grep_fields ++ grep_older), &GREP_ACCEPTED);
    try expect_names(&.{ "expand", "ignoreCase", "in", "list" }, &NATIVE_GREP_KEYS);

    try expect_names(&.{
        "mode",   "path",      "file", "lines", "line", "last", "replace", "before", "after", "edits",
        "seen",   "force",     "glob", "paths", "qid",  "find", "with",    "regex",  "kinds", "steps",
        "expect", "max_files", "huge", "dry",
    }, &EDIT_REQUEST_FIELDS);
    try expect_names(&.{
        "method",      "url",       "headers",    "query",
        "body",        "body_kind", "json",       "credential_bindings",
        "credentials", "auth",      "timeout_ms", "max_response_bytes",
    }, &HTTP_FIELDS);
}

test "codemode surface: a Lua reserved word is no advertised field and no bare key" {
    try testing.expectEqual(22, std.enums.values(LuaKeyword).len);
    for ([_][]const u8{ "and", "end", "in", "false", "goto", "while" }) |word| {
        try testing.expect(is_lua_reserved(word));
    }
    for ([_][]const u8{ "into", "ends", "In", "" }) |word| {
        try testing.expect(!is_lua_reserved(word));
    }
    // grep{} takes `in` from an older script, and no usage line or field error names it.
    try testing.expectEqual(FieldClass.legacy, GrepField.in.class());
    for (GREP_FIELDS) |name| try testing.expect(!is_lua_reserved(name));
    for (READ_REQUEST_FIELDS) |name| try testing.expect(!is_lua_reserved(name));
    for (EDIT_REQUEST_FIELDS) |name| try testing.expect(!is_lua_reserved(name));
    for (HTTP_FIELDS) |name| try testing.expect(!is_lua_reserved(name));

    const bare = check_snippet("grep{pattern=\"x\", in=\"src\"}") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("in", bare.reserved_key);
    try testing.expectEqual(null, check_snippet("grep{pattern=\"x\", [\"in\"]=\"src\"}"));
    // A reserved word is refused in a table of the call, and for a helper of another module.
    const nested = check_snippet("read{path=\"a\", region={end=3}}") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("end", nested.reserved_key);
    const foreign = check_snippet("subagent.code{task=\"t\", until=1}") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("until", foreign.reserved_key);
}

test "codemode surface: check_snippet takes each form of a call and names the first problem" {
    const good = [_][]const u8{
        "read{}",
        "read{path=\"a\", lines={1, 10}}",
        "read{path, lines?, whole?, ...}",
        "read{path|paths|qid, lines?={a,b}, tail?, json?|jsonl?, symbol?|symbols?, outline?}",
        "read{path=\"src/a.c\",outline=true|region={line=12}|symbols={\"A\",\"B\"}}",
        "read{path=\"a\", expect=\"any\"}",
        "read{{path=\"{s}\", lines={{{d}, {d}}}}}",
        "grep{pattern|patterns, path?, glob?, regex?=true, context?, body?}",
        "grep{pattern=\"a}b\", path=[=[x{]=]}",
        "edit{path=p, edits={{lines={a,b}, replace=[=[...]=]}}, seen=true}",
        "edit{glob=\"src/**/*.zig\", steps={{find=\"old\", with=\"new\"}}, expect=N}",
        "http{url=\"u\", method=\"GET\"}",
        "git{args={\"status\", \"-s\"}, dir?}",
        "git{\"status\", \"-s\"}",
        "subagent.review{of=1}",
        "subagent.<verb>{task}",
        "files{path?, where?, limit?}",
    };
    for (good) |text| {
        errdefer std.debug.print("snippet: {s}\n", .{text});
        try testing.expectEqual(null, check_snippet(text));
    }

    const unknown_field = check_snippet("read{path=\"a\", lins={1, 2}}") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("lins", unknown_field.unknown_field);
    const usage_field = check_snippet("grep{pattern, pth?}") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("pth", usage_field.unknown_field);
    const unknown_helper = check_snippet("reed{path=\"a\"}") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("reed", unknown_helper.unknown_helper);
    // A text shows git with no verb, and read takes no verb.
    const git_verb = check_snippet("git.diff{staged=true}") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("git.diff", git_verb.unknown_helper);
    const verb = check_snippet("read.all{path=\"a\"}") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("read.all", verb.unknown_helper);
    try testing.expectEqual(Problem.unclosed, check_snippet("read{path=\"a\""));
    try testing.expectEqual(Problem.not_a_call, check_snippet("read{path=\"a\"} and more"));
    try testing.expectEqual(Problem.not_a_call, check_snippet("a text with no call"));

    const checked = comptime snippet("read{path=\"a\", lines={1, 10}}");
    try testing.expectEqualStrings("read{path=\"a\", lines={1, 10}}", checked);
}

test "codemode surface: Calls gives each helper call of a text and Keys each key of its table" {
    const text = "Use read{path=\"a\"} then subagent.review{of=1}; workflow.run{x=1}, " ++
        "xread{a=1}, git.diff{staged=true}, git{dir=\".\"} and edit{path=\"b\", " ++
        "edits={{lines={1,2}, replace=\"z{\"}}, [\"seen\"]=true}.";
    var calls: Calls = .{ .text = text };
    const first = calls.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Helper.read, first.helper);
    try testing.expectEqualStrings("read{path=\"a\"}", first.text);
    const second = calls.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Helper.subagent, second.helper);
    try testing.expectEqualStrings("review", second.verb);
    try testing.expect(!second.any_verb());
    const git_call = calls.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Helper.git, git_call.helper);
    try testing.expectEqualStrings("git{dir=\".\"}", git_call.text);
    const third = calls.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Helper.edit, third.helper);
    try testing.expect(third.closed);
    try testing.expectEqual(null, calls.next());

    const Expected = struct { name: []const u8, top: bool, bare: bool };
    const expected = [_]Expected{
        .{ .name = "path", .top = true, .bare = true },
        .{ .name = "edits", .top = true, .bare = true },
        .{ .name = "lines", .top = false, .bare = true },
        .{ .name = "replace", .top = false, .bare = true },
        .{ .name = "seen", .top = true, .bare = false },
    };
    var keys = third.keys();
    for (expected) |want| {
        const key = keys.next() orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(want.name, key.name);
        try testing.expectEqual(want.top, key.top);
        try testing.expectEqual(want.bare, key.bare);
    }
    try testing.expectEqual(null, keys.next());
}
