//! The field check of a strict catalog tool: its schema lists every field it takes. Before the
//! call, a field one typo from a schema field is taken as that field, a missing required field
//! fails the call, and an unknown field is dropped from the call with a note that names the
//! fields (an error for plan). The coordination tools (subagent, msg, plan, claim) also get their
//! likely intent fixed first: an alias moved to its field, a default set, a mistake named. The
//! fixes go into the script's table, so it shows what the call took.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const helpers = @import("helpers.zig");
const surface = @import("surface.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const LuaFailure = value.Error;
const NIL = value.NIL;

/// The most named fields of one strict call.
const FIELDS_MAX = 64;
/// A name longer than this is no typo of a field.
const TYPO_LEN_MAX = 40;
/// The fields intent may add to a call (action, kind, text).
const INTENT_FIELDS_MAX = 4;
/// The most problems one error names.
const PROBLEMS_MAX = FIELDS_MAX + 8;

/// The fields whose slip changes what a call does: an unknown field near one of them is a typo
/// even when the call ignores other unknown fields.
const BEHAVIOR = [_][]const u8{
    "lines",
    "line",
    "replace",
    "before",
    "after",
    "find",
    "with",
    "path",
    "paths",
    "command",
    "edits",
    "content",
    "append",
    "pattern",
    "action",
    "text",
    "query",
    "task",
    "kind",
    "verdict",
    "id",
    "ids",
    "step",
    "to",
    "timeout",
    "seconds",
    "limit",
    "name",
    "model",
};

/// The tools whose intent is fixed before the field check.
pub const Intent = enum { msg, plan, claim };

/// The tools that refuse an unknown field instead of dropping it: a dropped field changes
/// what they do (read{first=...} reads a whole page, an edit flag is not applied).
const Refuses = enum { plan, read, edit };

/// The field names shown on a `grep{}` field refusal.
pub const GREP_FIELDS_TEXT =
    "pattern, path, glob, regex, extract, multiline, kinds, context, body, binary, huge";
/// The field names shown on a `read{}` field refusal (unified + catalog fields, primary first).
pub const READ_FIELDS_TEXT =
    "path, lines, paths, qid, json, jsonl, tail, outline, symbol, symbols";

/// The field names shown on an `edit{}` field refusal (positional + multi-file fields).
pub const EDIT_FIELDS_TEXT =
    "path, lines, line, last, replace, before, after, edits, seen, glob, paths, qid, find, " ++
    "with, regex, kinds, steps, max_files, expect, dry, huge";
const DisplayTool = enum { read, edit };

/// The displayed field list for bare tools whose codemode surface extends their catalog schema.
pub fn display_fields(name: []const u8) ?[]const u8 {
    return switch (std.meta.stringToEnum(DisplayTool, name) orelse return null) {
        .read => READ_FIELDS_TEXT,
        .edit => EDIT_FIELDS_TEXT,
    };
}

/// The tools that take fields their schema does not name. The schema is the model's request
/// text and stays as it is; codemode scripts route these on the unified/native paths.
const Unlisted = enum {
    read,
    grep,
    edit,

    fn fields(tool: Unlisted) []const []const u8 {
        return switch (tool) {
            .read => &.{
                "whole",       "lines",     "json", "jsonl", "tail", "paths", "qid", "match",
                "match_regex", "max_bytes",
            },
            .grep => &.{},
            .edit => &.{ "lines", "line", "last", "replace", "before", "after", "seen", "dry" },
        };
    }
};
/// Unambiguous safe aliases accepted on file tools when the canonical field is absent.
const FieldAlias = enum {
    file,
    full,

    fn canonical(alias: FieldAlias) []const u8 {
        return switch (alias) {
            .file => "path",
            .full => "whole",
        };
    }
};

const FIELD_ALIASES = std.StaticStringMap(FieldAlias).initComptime(.{
    .{ "file", .file },
    .{ "full", .full },
});

/// The call options every tool takes besides its schema fields.
pub const CallOption = enum { expect, always };

/// What the check gives the call: the note for the result text ("": none) and the fields
/// the call does not send.
pub const Fixed = struct {
    note: []const u8 = "",
    dropped: []const []const u8 = &.{},
};

/// One field of the call. `from`: the script's field this value is, or "" for a value the
/// check made.
const Entry = struct { key: []const u8, val: Value, from: []const u8 };

const Fields = struct {
    items: [FIELDS_MAX]Entry = undefined,
    len: u32 = 0,

    fn index(f: *const Fields, key: []const u8) ?u32 {
        for (f.items[0..f.len], 0..) |e, i| {
            if (std.mem.eql(u8, e.key, key)) return @intCast(i);
        }
        return null;
    }

    fn get(f: *const Fields, key: []const u8) Value {
        const i = f.index(key) orelse return NIL;
        return f.items[i].val;
    }

    fn present(f: *const Fields, key: []const u8) bool {
        return f.get(key).kind != .nil;
    }

    fn remove(f: *Fields, key: []const u8) void {
        const i = f.index(key) orelse return;
        f.items[i] = f.items[f.len - 1];
        f.len -= 1;
    }

    /// Sets key to e's value; a nil value removes it. The count never grows past the
    /// script's fields plus the ones intent makes (at most 3).
    fn set(f: *Fields, key: []const u8, val: Value, from: []const u8) void {
        if (val.kind == .nil) return f.remove(key);
        if (f.index(key)) |i| {
            f.items[i] = .{ .key = key, .val = val, .from = from };
            return;
        }
        assert(f.len < FIELDS_MAX);
        f.items[f.len] = .{ .key = key, .val = val, .from = from };
        f.len += 1;
    }

    fn move(f: *Fields, to: []const u8, from_key: []const u8) void {
        const i = f.index(from_key) orelse return f.remove(to);
        const e = f.items[i];
        f.remove(from_key);
        f.set(to, e.val, e.from);
    }

    fn from_of(f: *const Fields, key: []const u8) []const u8 {
        const i = f.index(key) orelse return "";
        return f.items[i].from;
    }
};

/// Checks and fixes the fields of `t` (null: no table, as {}) for the strict tool `name`.
/// Raises the problems as one error, after the fixes went into `t`.
pub fn check(ev: *Eval, name: []const u8, schema_json: []const u8, t: ?TableId) LuaFailure!Fixed {
    return check_schema(ev, name, try helpers.schema_fields(ev.arena, schema_json), t);
}

/// The parsed schema fields of the strict tools one run calls, by catalog index. An entry keeps
/// its own copy of the schema text and serves only those exact bytes: a tool whose schema
/// changed (a catalog or MCP update) parses again, so a hit is never stale. The entries are at
/// most one per catalog tool; a changed schema replaces its entry.
pub const SchemaCache = struct {
    entries: std.hash_map.Auto(u32, Cached) = .empty,

    const Cached = struct { schema_json: []const u8, fields: ?helpers.SchemaFields };

    /// The fields of `schema_json`, the schema of tool `index` (null: no properties object).
    /// A hit allocates nothing; `arena` outlives the cache.
    pub fn get(
        cache: *SchemaCache,
        arena: Allocator,
        index: u32,
        schema_json: []const u8,
    ) Allocator.Error!?helpers.SchemaFields {
        if (cache.entries.getPtr(index)) |entry| {
            if (std.mem.eql(u8, entry.schema_json, schema_json)) return entry.fields;
        }
        // The fields point into the copy, not into the catalog's text that may go away.
        const owned = try arena.dupe(u8, schema_json);
        const fields = try helpers.schema_fields(arena, owned);
        try cache.entries.put(arena, index, .{ .schema_json = owned, .fields = fields });
        return fields;
    }
};

/// `check` with the schema already parsed (SchemaCache.get); null: no properties object.
pub fn check_schema(
    ev: *Eval,
    name: []const u8,
    parsed: ?helpers.SchemaFields,
    t: ?TableId,
) LuaFailure!Fixed {
    const intent_tool = std.meta.stringToEnum(Intent, name);
    const schema = parsed orelse return .{};
    var fields: Fields = .{};
    if (t) |table| {
        try positional(ev, table, schema);
        var key = NIL;
        // A table has fewer than 2^32 keys: the loop ends at its last one.
        while (value.table_next(&ev.o, table, key)) |next| {
            if (next.k.kind == .nil) break;
            key = next.k;
            // A list item fails later, as every tool call's does.
            if (next.k.kind != .string) continue;
            const k = try ev.arena.dupe(u8, value.as_str(&ev.o, next.k));
            if (is_option(k)) continue;
            if (fields.len == FIELDS_MAX - INTENT_FIELDS_MAX) return eval.throw(
                ev,
                try ev.arena.print(
                    "{s}: more than {d} fields",
                    .{ name, FIELDS_MAX - INTENT_FIELDS_MAX },
                ),
            );
            fields.set(k, next.v, k);
        }
    }
    const original = fields;
    var problems: std.ArrayList([]const u8) = try .initCapacity(ev.arena, PROBLEMS_MAX);
    if (intent_tool) |tool| try intent(ev, tool, &fields, &problems);
    // The native plan tool also accepts the older forms without action.
    if (intent_tool == .plan and contains(schema.required, "action") and
        !fields.present("action") and !fields.present("acton"))
    {
        const Action = enum { create, step, show };
        const default: Action = if (fields.present("steps")) .create else if (fields.present("step"))
            .step
        else
            .show;
        fields.set("action", try text_value(ev, @tagName(default)), "");
    }
    var taken: std.ArrayList([]const u8) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    const lenient = std.meta.stringToEnum(Refuses, name) == null;
    const unlisted: []const []const u8 = if (std.meta.stringToEnum(Unlisted, name)) |tool|
        tool.fields()
    else
        &.{};
    try check_fields(ev.arena, &fields, schema, unlisted, lenient, &problems, &taken, &ignored);
    if (t) |table| try apply(ev, table, &original, &fields);
    const list = display_fields(name) orelse try std.mem.join(ev.arena, ", ", schema.names);
    if (problems.items.len > 0) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "{s}: {s}; fields: {s}",
                .{ name, try std.mem.join(ev.arena, "; ", problems.items), list },
            ),
        );
    }
    var note: std.ArrayList(u8) = .empty;
    if (taken.items.len > 0) try note.print(
        ev.arena,
        "(took {s})",
        .{try std.mem.join(ev.arena, ", ", taken.items)},
    );
    if (ignored.items.len > 0) {
        if (note.items.len > 0) try note.append(ev.arena, '\n');
        try note.print(
            ev.arena,
            "(ignored unknown field{s}{s}; fields: {s})",
            .{
                if (ignored.items.len > 1) "s " else " ",
                try std.mem.join(ev.arena, ", ", ignored.items),
                list,
            },
        );
    }
    return .{ .note = note.items, .dropped = ignored.items };
}

/// One positional value (t[1], no t[2]) and one required field not given: the value is that
/// field, as read{"a.c"} for read{path="a.c"}.
fn positional(ev: *Eval, t: TableId, schema: helpers.SchemaFields) LuaFailure!void {
    if (schema.required.len != 1) return;
    const one: Value = .{ .kind = .int, .u = .{ .i = 1 } };
    const two: Value = .{ .kind = .int, .u = .{ .i = 2 } };
    const v = value.raw_get(&ev.o, t, one);
    if (v.kind == .nil or value.raw_get(&ev.o, t, two).kind != .nil) return;
    if (value.raw_get_str(&ev.o, t, schema.required[0]).kind != .nil) return;
    try value.raw_set_str(&ev.o, ev.arena, t, schema.required[0], v);
    try value.raw_set(&ev.o, ev.arena, t, one, NIL);
}

/// Parse a call option (expect, always): a key every call takes besides its fields.
pub fn parse_option(key: []const u8) ?CallOption {
    return std.meta.stringToEnum(CallOption, key);
}

/// A call option (expect, always): a key every call takes besides its fields.
pub fn is_option(key: []const u8) bool {
    return parse_option(key) != null;
}

/// The fixes into the script's table: a field gone is removed; a moved or made field is set.
fn apply(ev: *Eval, t: TableId, original: *const Fields, fields: *const Fields) LuaFailure!void {
    for (original.items[0..original.len]) |e| {
        if (fields.index(e.key) == null) try value.raw_set_str(&ev.o, ev.arena, t, e.key, NIL);
    }
    for (fields.items[0..fields.len]) |e| {
        if (std.mem.eql(u8, e.from, e.key)) continue;
        try value.raw_set_str(&ev.o, ev.arena, t, e.key, e.val);
    }
}

/// The schema check: typos taken, unknown fields ignored or refused, required
/// fields named with their choices.
fn check_fields(
    arena: Allocator,
    fields: *Fields,
    schema: helpers.SchemaFields,
    unlisted: []const []const u8,
    lenient: bool,
    problems: *std.ArrayList([]const u8),
    taken: *std.ArrayList([]const u8),
    ignored: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var unknown: [FIELDS_MAX][]const u8 = undefined;
    var unknown_count: usize = 0;
    for (fields.items[0..fields.len]) |e| {
        if (contains(schema.names, e.key) or contains(unlisted, e.key)) continue;
        unknown[unknown_count] = e.key;
        unknown_count += 1;
    }
    std.mem.sort([]const u8, unknown[0..unknown_count], {}, text_less);
    for (unknown[0..unknown_count]) |k| {
        const want = typo_of(k, schema.names, schema.required, !lenient);
        if (want.len > 0 and !fields.present(want)) {
            fields.move(want, k);
            try taken.append(arena, try arena.print("{s} as {s}", .{ k, want }));
        } else if (want.len > 0) {
            try problems.append(
                arena,
                try arena.print(
                    "unknown field {s} (did you mean {s}? it is given too)",
                    .{ k, want },
                ),
            );
        } else if (lenient) {
            try ignored.append(arena, k);
        } else {
            try problems.append(arena, try arena.print("unknown field {s}", .{k}));
        }
    }
    for (schema.required) |k| {
        if (fields.present(k)) continue;
        const choices = try choices_of(arena, schema, k);
        try problems.append(arena, if (choices.len > 0)
            try arena.print("{s} is required ({s})", .{ k, choices })
        else
            try arena.print("{s} is required", .{k}));
    }
}

/// The enum values of field k, as "a, b"; "" when it has none.
pub fn choices_of(
    arena: Allocator,
    schema: helpers.SchemaFields,
    k: []const u8,
) Allocator.Error![]const u8 {
    const property = schema.properties.get(k) orelse return "";
    if (property != .object) return "";
    const values = property.object.get("enum") orelse return "";
    if (values != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (values.array.items) |v| {
        const start = out.items.len;
        switch (v) {
            .string => |s| try out.appendSlice(arena, s),
            .integer => |n| try out.print(arena, "{d}", .{n}),
            .float => |x| try out.print(arena, "{d}", .{x}),
            else => continue,
        }
        if (start > 0) try out.insertSlice(arena, start, ", ");
    }
    return out.items;
}

/// The check of a helper that refuses an unknown field. `problems` gets one entry for each
/// key of `t` that is no field of `fields` and no call option, in the order of the names: the
/// key, and the field it is a typo of.
pub fn unknown_fields(
    ev: *Eval,
    t: TableId,
    fields: []const []const u8,
    problems: *std.ArrayList([]const u8),
) LuaFailure!void {
    var unknown: [FIELDS_MAX][]const u8 = undefined;
    var count: usize = 0;
    var more = false;
    var key = NIL;
    // A table has fewer than 2^32 keys: the loop ends at its last one.
    while (value.table_next(&ev.o, t, key)) |next| {
        if (next.k.kind == .nil) break;
        key = next.k;
        if (next.k.kind != .string) continue;
        const k = value.as_str(&ev.o, next.k);
        if (contains(fields, k) or is_option(k)) continue;
        if (count == FIELDS_MAX) {
            more = true;
            break;
        }
        unknown[count] = try ev.arena.dupe(u8, k);
        count += 1;
    }
    std.mem.sort([]const u8, unknown[0..count], {}, text_less);
    for (unknown[0..count]) |k| {
        const near = typo_of(k, fields, &.{}, true);
        try problems.append(ev.arena, if (near.len > 0)
            try ev.arena.print("unknown field {s} (did you mean {s}?)", .{ k, near })
        else
            try ev.arena.print("unknown field {s}", .{k}));
    }
    if (more) try problems.append(
        ev.arena,
        try ev.arena.print("more than {d} unknown fields", .{FIELDS_MAX}),
    );
}

/// The one error of a field check of a helper with a surface: "NAME: problem; problem;
/// fields: a, b".
pub fn refusal(
    arena: Allocator,
    helper: surface.Helper,
    problems: []const []const u8,
    fields: []const []const u8,
) Allocator.Error![]const u8 {
    return refusal_named(arena, @tagName(helper), problems, fields);
}

/// `refusal` for a call whose name is not in `surface.Helper`: a verb of a namespace, or a
/// helper whose fields another module owns.
pub fn refusal_named(
    arena: Allocator,
    name: []const u8,
    problems: []const []const u8,
    fields: []const []const u8,
) Allocator.Error![]const u8 {
    assert(problems.len > 0);
    return arena.print("{s}: {s}; fields: {s}", .{
        name,
        try std.mem.join(arena, "; ", problems),
        try std.mem.join(arena, ", ", fields),
    });
}

/// The field k is a typo of (comand, pth), or "". any: every field may be the one
/// meant; else only the required and behavior fields.
pub fn typo_of(
    k: []const u8,
    valid: []const []const u8,
    required: []const []const u8,
    any: bool,
) []const u8 {
    if (FIELD_ALIASES.get(k)) |alias| {
        const canon = alias.canonical();
        if (!contains(valid, k) and contains(valid, canon)) return canon;
    }
    if (k.len > TYPO_LEN_MAX) return "";
    var lower_k: [TYPO_LEN_MAX]u8 = undefined;
    const lk = lower_k[0..k.len];
    std.ascii.lowerString(lk, k);
    for (valid) |v| {
        if (!(any or contains(required, v) or contains(&BEHAVIOR, v)) or std.mem.eql(
            u8,
            k,
            v,
        )) continue;
        if (v.len > TYPO_LEN_MAX) continue;
        var lower_v: [TYPO_LEN_MAX]u8 = undefined;
        const lv = lower_v[0..v.len];
        std.ascii.lowerString(lv, v);
        const d = distance(lk, lv);
        if (d == 0 or (d <= 1 and v.len >= 4) or (d <= 2 and v.len >= 6) or
            swapped(lk, lv)) return v;
    }
    return "";
}

/// s is t with two neighbour bytes swapped (di for id, verdcit for verdict).
fn swapped(s: []const u8, t: []const u8) bool {
    if (s.len != t.len or s.len < 2) return false;
    var i: usize = 0;
    while (i < s.len and s[i] == t[i]) i += 1;
    return i + 1 < s.len and s[i] == t[i + 1] and s[i + 1] == t[i] and std.mem.eql(
        u8,
        s[i + 2 ..],
        t[i + 2 ..],
    );
}

/// The edit distance of s and t in bytes; both are at most TYPO_LEN_MAX long.
fn distance(s: []const u8, t: []const u8) usize {
    assert(s.len <= TYPO_LEN_MAX and t.len <= TYPO_LEN_MAX);
    var prev: [TYPO_LEN_MAX + 1]usize = undefined;
    var cur: [TYPO_LEN_MAX + 1]usize = undefined;
    for (0..t.len + 1) |j| prev[j] = j;
    for (1..s.len + 1) |i| {
        cur[0] = i;
        for (1..t.len + 1) |j| {
            const change: usize = if (s[i - 1] == t[j - 1]) 0 else 1;
            cur[j] = @min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + change);
        }
        prev = cur;
    }
    return prev[t.len];
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, name)) return true;
    }
    return false;
}

fn text_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

// ---- intent: the likely meaning of a coordination call

fn is_str(ev: *Eval, f: *const Fields, key: []const u8, s: []const u8) bool {
    const v = f.get(key);
    return v.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, v), s);
}

fn truth(v: Value) bool {
    return value.truthy(v);
}

fn first_truthy(f: *const Fields, keys: []const []const u8) Value {
    for (keys) |k| {
        const v = f.get(k);
        if (truth(v)) return v;
    }
    return NIL;
}

/// "P1", "1": the plan or step number meant; another value as it is.
fn as_number(ev: *Eval, v: Value) Value {
    if (v.kind != .string) return v;
    var s = value.as_str(&ev.o, v);
    if (s.len > 0 and (s[0] == 'P' or s[0] == 'p')) s = s[1..];
    // Nine digits fit a 32-bit number.
    if (s.len == 0 or s.len > 9) return v;
    var n: i64 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return v;
        n = n * 10 + (ch - '0');
    }
    return value.int_value(n);
}

/// Lua's tostring of a field value; a table gives "table".
fn val_text(ev: *Eval, v: Value) Allocator.Error![]const u8 {
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return switch (v.kind) {
        .nil => "nil",
        .bool, .int, .float => try ev.arena.dupe(u8, value.basic_tostring(&ev.o, &buf, v)),
        .string => try ev.arena.dupe(u8, value.as_str(&ev.o, v)),
        else => "table",
    };
}

fn text_value(ev: *Eval, s: []const u8) Allocator.Error!Value {
    return value.str_copy(&ev.o, ev.arena, s);
}

/// The fixes a coordination call likely means, and the mistakes it makes (added to problems).
fn intent(
    ev: *Eval,
    tool: Intent,
    f: *Fields,
    problems: *std.ArrayList([]const u8),
) LuaFailure!void {
    const arena = ev.arena;
    switch (tool) {
        .plan => {
            if (f.present("id") and !f.present("plan")) f.move("plan", "id");
            f.set("plan", as_number(ev, f.get("plan")), number_from(ev, f, "plan"));
            f.set("step", as_number(ev, f.get("step")), number_from(ev, f, "step"));
            if (is_str(ev, f, "action", "list") and f.present("plan")) f.set(
                "action",
                try text_value(ev, "show"),
                "",
            );
            if (f.present("criteria")) {
                try problems.append(
                    arena,
                    "no field criteria: the host closes a step from the child's typed " ++
                        "done{} result",
                );
                f.remove("criteria");
            }
            if (is_str(ev, f, "action", "entry")) try plan_entry(ev, f, problems);
        },
        .claim => {
            if (!f.present("action") and f.present("paths")) f.set(
                "action",
                try text_value(ev, "claim"),
                "",
            );
        },
        .msg => {
            if (!f.present("to") or is_str(ev, f, "to", "")) {
                if (is_str(ev, f, "action", "progress")) {
                    try problems.append(
                        arena,
                        "progress goes to your orchestrator: " ++
                            "msg{action=\"progress\", to=\"orchestrator\", text=\"...\"}",
                    );
                } else if (is_str(ev, f, "action", "send") or is_str(ev, f, "action", "call")) {
                    try problems.append(
                        arena,
                        "to is required: \"orchestrator\", parent().id, a subagent id or name, " ++
                            "\"*\" (your tree) or an array of ids",
                    );
                }
            }
        },
    }
}

/// The `from` of a number field after as_number: the script's field when the value stays.
fn number_from(ev: *Eval, f: *const Fields, key: []const u8) []const u8 {
    const v = f.get(key);
    if (v.kind == .string and as_number(ev, v).kind == .int) return "";
    return f.from_of(key);
}

/// plan{action="entry"}: the text under the names models write for it, the kind an entry
/// with none is, and the mistakes of an entry.
fn plan_entry(ev: *Eval, f: *Fields, problems: *std.ArrayList([]const u8)) LuaFailure!void {
    const arena = ev.arena;
    if (!f.present("text") or is_str(ev, f, "text", "")) {
        const alt = first_truthy(f, &.{ "body", "summary", "message", "note" });
        if (alt.kind == .string) f.set("text", alt, "");
    }
    for ([_][]const u8{ "body", "message", "note" }) |k| f.remove(k);
    if (f.present("text")) f.remove("summary");
    if (!f.present("kind")) f.set(
        "kind",
        try text_value(ev, if (f.present("verdict")) "review" else "report"),
        "",
    );
    if (f.present("state")) {
        const step = first_truthy(f, &.{"step"});
        const plan = first_truthy(f, &.{"plan"});
        const plan_text = if (truth(plan)) try arena.print(
            " of plan {s}",
            .{try val_text(ev, plan)},
        ) else "";
        try problems.append(
            arena,
            try arena.print(
                "state belongs to step {s}{s}, not an entry: the host closes it from the " ++
                    "child's typed done{{}} result; an entry only records text",
                .{ if (truth(step)) try val_text(ev, step) else "N", plan_text },
            ),
        );
        f.remove("state");
    }
    const review = is_str(ev, f, "kind", "review");
    // A review of a run on no step goes on the reviewer's run.
    if (!f.present("step") and !(review and !f.present("plan"))) try problems.append(
        arena,
        "entry needs step",
    );
    if (review and !is_str(ev, f, "verdict", "approve") and !is_str(
        ev,
        f,
        "verdict",
        "changes",
    )) try problems.append(arena, "a review entry needs verdict=approve or verdict=changes");
    if (f.present("kind") and !review and f.present("verdict")) try problems.append(
        arena,
        "verdict belongs to kind=review only",
    );
    if (!f.present("kind")) try problems.append(arena, "entry needs kind=report|review|task|fix");
    const text = f.get("text");
    var blank = true;
    if (text.kind == .string) {
        for (value.as_str(&ev.o, text)) |ch| {
            if (ch != ' ' and ch != '\n' and ch != '\t' and ch != '\r') {
                blank = false;
                break;
            }
        }
    }
    if (blank) try problems.append(arena, "entry needs text");
}

test "typo_of: a swap, one edit, and no near field" {
    const valid = [_][]const u8{ "action", "id", "task", "text" };
    try std.testing.expectEqualStrings("task", typo_of("taks", &valid, &.{"action"}, false));
    try std.testing.expectEqualStrings("action", typo_of("acton", &valid, &.{"action"}, false));
    try std.testing.expectEqualStrings("", typo_of("zzz", &valid, &.{"action"}, false));
    // Distance 2 needs a field of 6 or more bytes; distance 1 one of 4 or more.
    try std.testing.expectEqualStrings("action", typo_of("acton_", &valid, &.{}, true));
    try std.testing.expectEqualStrings("", typo_of("tx", &valid, &.{}, true));
    try std.testing.expectEqualStrings("text", typo_of("tex", &valid, &.{}, true));
    try std.testing.expectEqualStrings("", typo_of("tsxx", &valid, &.{}, true));
}

test "tool_fields: READ_FIELDS_TEXT omits full and whole and typo_of maps full to whole" {
    try std.testing.expect(std.mem.find(u8, READ_FIELDS_TEXT, "full") == null);
    try std.testing.expect(std.mem.find(u8, READ_FIELDS_TEXT, "whole") == null);
    const unified = [_][]const u8{ "path", "paths", "whole", "lines" };
    try std.testing.expectEqualStrings("whole", typo_of("full", &unified, &.{}, true));
    // When full is valid (legacy catalog read), typo_of does not rewrite it.
    const legacy = [_][]const u8{ "path", "full", "whole" };
    try std.testing.expectEqualStrings("", typo_of("full", &legacy, &.{}, true));
}

/// The field check of `keys` (each set to 1) against `schema`, as one text.
fn field_check_text(
    arena: Allocator,
    schema: helpers.SchemaFields,
    keys: []const []const u8,
    lenient: bool,
) Allocator.Error![]const u8 {
    var fields: Fields = .{};
    for (keys) |k| fields.set(k, value.int_value(1), k);
    var problems: std.ArrayList([]const u8) = .empty;
    var taken: std.ArrayList([]const u8) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    try check_fields(arena, &fields, schema, &.{}, lenient, &problems, &taken, &ignored);
    return arena.print("problems={s} taken={s} ignored={s}", .{
        try std.mem.join(arena, "; ", problems.items),
        try std.mem.join(arena, ", ", taken.items),
        try std.mem.join(arena, ", ", ignored.items),
    });
}

fn expect_same_fields(
    arena: Allocator,
    want: helpers.SchemaFields,
    got: helpers.SchemaFields,
) !void {
    try std.testing.expectEqual(want.names.len, got.names.len);
    for (want.names, got.names) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expectEqual(want.required.len, got.required.len);
    for (want.required, got.required) |w, g| try std.testing.expectEqualStrings(w, g);
    for (want.names) |k| {
        try std.testing.expectEqualStrings(
            try choices_of(arena, want, k),
            try choices_of(arena, got, k),
        );
    }
}

test "tool_fields: cached schema fields check like parsed ones and follow a changed schema" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first =
        \\{"type":"object","properties":{"path":{"type":"string"},
        \\"mode":{"type":"string","enum":["fast","full"]},"limit":{"type":"integer"}},
        \\"required":["path","mode"]}
    ;
    const second =
        \\{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}
    ;
    var cache: SchemaCache = .{};
    const parsed = (try helpers.schema_fields(arena, first)).?;
    const miss = (try cache.get(arena, 0, first)).?;
    try expect_same_fields(arena, parsed, miss);
    const hit = (try cache.get(arena, 0, first)).?;
    // A hit gives the entry's own lists: no parse ran.
    try std.testing.expectEqual(miss.names.ptr, hit.names.ptr);
    const cases = [_]struct { keys: []const []const u8, lenient: bool }{
        .{ .keys = &.{ "pth", "colour" }, .lenient = true },
        .{ .keys = &.{ "pth", "colour" }, .lenient = false },
        .{ .keys = &.{ "path", "path_", "mode" }, .lenient = true },
        .{ .keys = &.{}, .lenient = true },
        .{ .keys = &.{ "path", "mode", "limit" }, .lenient = false },
    };
    for (cases) |c| {
        try std.testing.expectEqualStrings(
            try field_check_text(arena, parsed, c.keys, c.lenient),
            try field_check_text(arena, hit, c.keys, c.lenient),
        );
    }
    try std.testing.expectEqualStrings(
        "problems=mode is required (fast, full) taken=pth as path ignored=colour",
        try field_check_text(arena, hit, &.{ "pth", "colour" }, true),
    );
    // The same text at another address is still a hit.
    const copy = try arena.dupe(u8, first);
    try std.testing.expectEqual(miss.names.ptr, (try cache.get(arena, 0, copy)).?.names.ptr);
    // New bytes at the same address and length parse again: "limit" becomes "lines".
    const at = std.mem.find(u8, copy, "limit").?;
    @memcpy(copy[at..][0.."lines".len], "lines");
    const rewritten = (try cache.get(arena, 0, copy)).?;
    try std.testing.expect(rewritten.names.ptr != miss.names.ptr);
    try expect_same_fields(arena, (try helpers.schema_fields(arena, copy)).?, rewritten);
    try std.testing.expect(contains(rewritten.names, "lines"));
    try std.testing.expect(!contains(rewritten.names, "limit"));
    // A changed schema at the same index parses again.
    const changed = (try cache.get(arena, 0, second)).?;
    try expect_same_fields(arena, (try helpers.schema_fields(arena, second)).?, changed);
    try std.testing.expectEqualStrings(
        "problems=query is required taken= ignored=path",
        try field_check_text(arena, changed, &.{"path"}, true),
    );
    // A schema with no properties object is no strict schema, on a miss and on a hit.
    try std.testing.expect((try cache.get(arena, 1, "{}")) == null);
    try std.testing.expect((try cache.get(arena, 1, "{}")) == null);
    try std.testing.expectEqual(@as(u32, 2), cache.entries.count());
}
