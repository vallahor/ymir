//! The codemode case generator: the cases of the parity run's registry set, from the
//! reference's helper registry.
//!
//!   codemode_cases REPO REV [OUT]
//!
//! REPO is the reference checkout and REV its commit. The program reads two files of REV with
//! `git show`: the helper registry (src/cm_lib/help.odin: the HELP texts that signature() gives,
//! and HELPER_ARGS_JSON, the argument variants that contract() gives) and the codemode tool
//! description (src/agent_core/codemode.odin). It writes OUT (default
//! tools/codemode_cases.jsonl), one JSON case per line, in a fixed order:
//!   sig/NAME          signature("NAME") for each HELP entry
//!   contract/NAME     contract("NAME") for each HELP entry
//!   call/NAME/vK      variant K with its required fields only (the normal form)
//!   call/NAME/vK+F    variant K with its required fields and the optional field F
//!   err/NAME/unknown  an unknown field (zz)
//!   err/NAME/vK-F     variant K without the required field F
//!   err/NAME/type-F   the first required field F with a value of a wrong type
//! The file starts with one line per helper: helper, help (the HELP text: the description line
//! of the helper) and desc (the first line of the codemode tool description that names the
//! helper, or ""). Each case line has id, helper, form, field (or "") and code. A field
//! "seconds" is always 1 and in each form of a helper that has it, so that no wait is longer
//! than one second. The scout probe cases (id scout/PROBE, with their own tree) are not in the
//! registry: the lines of OUT that hold them stay, at the end.
//! Exit 0 when OUT is written, 1 when a source cannot be read or parsed, 2 on a usage error.
const std = @import("std");
const common = @import("common.zig");
const Io = std.Io;

const USAGE = "usage: codemode_cases REPO REV [OUT]\n";
const OUT_DEFAULT = "tools/codemode_cases.jsonl";
const HELP_FILE = "src/cm_lib/help.odin";
const DESC_FILE = "src/agent_core/codemode.odin";
const DESC_PARTS = [_][]const u8{
    "CODEMODE_DESC_HEAD", "CODEMODE_LSP_LINE", "CODEMODE_TS_LINE", "CODEMODE_DELEGATE",
    "CODEMODE_DESC_TAIL",
};
/// The most terms (strings and names joined by "+") of one description part.
const TERMS_MAX = 100;
/// The most HELP entries, helpers with a contract and description lines.
const ITEMS_MAX = 10_000;
const KEPT_MARK = "\"id\":\"scout/";

/// The value of a field by its name.
const BY_NAME = std.StaticStringMap([]const u8).initComptime(.{
    .{ "path", "\"src/a.go\"" },         .{ "paths", "{\"src/a.go\"}" },
    .{ "from", "\"runs\"" },             .{ "sql", "\"SELECT 1\"" },
    .{ "name", "\"Add\"" },              .{ "pid", "1" },
    .{ "verdict", "\"approve\"" },       .{ "status", "\"pass\"" },
    .{ "seconds", "1" },                 .{ "wait", "1" },
    .{ "lines", "{1}" },                 .{ "ids", "{\"w0\"}" },
    .{ "id", "\"w0\"" },                 .{ "steps", "{\"one\"}" },
    .{ "step", "1" },                    .{ "plan", "1" },
    .{ "text", "\"parity\"" },           .{ "task", "\"parity task\"" },
    .{ "title", "\"parity\"" },          .{ "summary", "\"parity\"" },
    .{ "where", "{state=\"running\"}" }, .{ "select", "{\"id\"}" },
    .{ "order", "\"id\"" },              .{ "limit", "1" },
    .{ "group", "\"state\"" },           .{ "of", "\"session\"" },
    .{ "mail", "true" },                 .{ "checks", "\"claimed\"" },
    .{ "state", "\"todo\"" },            .{ "match", "\"x\"" },
    .{ "sql_args", "{}" },
});

/// The value kind of a type name of the HELP text; any other type is a string.
const ValueKind = enum { number, boolean };
const VALUE_KINDS = std.StaticStringMap(ValueKind).initComptime(.{
    .{ "integer", .number }, .{ "number", .number }, .{ "boolean", .boolean },
});

pub const Error = error{ OutOfMemory, NoHelpBlock, NoHelpEntry, NoArgsJson, BadArgsJson } ||
    DescError;
const DescError = error{ NoPart, NoStringEnd, NoTerm, TooManyItems };

/// The reason of a failed generation, for the error line.
pub const Diagnostic = struct {
    part: []const u8 = "",
};

const Help = struct {
    name: []const u8,
    text: []const u8,
};

pub const Generated = struct {
    text: []const u8,
    cases: usize,
    helpers: usize,
};

/// The HELP entries in order, from the lines `\t{"NAME", "TEXT"},` (TEXT is an escaped string).
fn parse_helps(arena: std.mem.Allocator, help_src: []const u8) Error![]Help {
    const head = "\nHELP := [?]Help {\n";
    const start = std.mem.find(u8, help_src, head) orelse return error.NoHelpBlock;
    const body = start + head.len;
    const end = std.mem.findPos(u8, help_src, body, "\n}\n") orelse return error.NoHelpBlock;
    var helps: std.ArrayList(Help) = .empty;
    var lines = std.mem.tokenizeScalar(u8, help_src[body..end], '\n');
    while (lines.next()) |line| {
        const prefix = "\t{\"";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const name_end = std.mem.findScalarPos(u8, line, prefix.len, '"') orelse continue;
        if (name_end == prefix.len) continue;
        const rest = line[name_end..];
        if (!std.mem.startsWith(u8, rest, "\", \"")) continue;
        const text = rest[4..];
        if (!std.mem.endsWith(u8, text, "\"},")) continue;
        if (helps.items.len >= ITEMS_MAX) return error.TooManyItems;
        try helps.append(arena, .{
            .name = line[prefix.len..name_end],
            .text = try unescape(arena, text[0 .. text.len - 3]),
        });
    }
    if (helps.items.len == 0) return error.NoHelpEntry;
    return helps.items;
}

/// `\n`, `\t`, `\"` and `\\` as their bytes; any other escape stays as it is.
fn unescape(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            out.appendAssumeCapacity(s[i]);
            continue;
        }
        const byte: ?u8 = switch (s[i + 1]) {
            'n' => '\n',
            't' => '\t',
            '"' => '"',
            '\\' => '\\',
            else => null,
        };
        if (byte) |b| out.appendAssumeCapacity(b) else out.appendSliceAssumeCapacity(s[i..][0..2]);
        i += 1;
    }
    return out.items;
}

/// The description lines: the raw strings of the description's parts. A part's definition is
/// a sum of raw strings, quoted strings and names; only the raw strings hold lines.
fn parse_desc_lines(
    arena: std.mem.Allocator,
    desc_src: []const u8,
    diagnostic: *Diagnostic,
) (DescError || error{OutOfMemory})![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (DESC_PARTS) |part| {
        diagnostic.part = part;
        const head = try std.mem.concat(arena, u8, &.{ "\n", part, " :: " });
        const head_at = std.mem.find(u8, desc_src, head) orelse return error.NoPart;
        var at = head_at + head.len;
        for (0..TERMS_MAX) |_| {
            const c: u8 = if (at < desc_src.len) desc_src[at] else 0;
            if (c == '`' or c == '"') {
                const close = std.mem.findScalarPos(u8, desc_src, at + 1, c) orelse
                    return error.NoStringEnd;
                if (c == '`') {
                    var it = std.mem.tokenizeScalar(u8, desc_src[at + 1 .. close], '\n');
                    while (it.next()) |line| {
                        if (lines.items.len >= ITEMS_MAX) return error.TooManyItems;
                        try lines.append(arena, line);
                    }
                }
                at = close + 1;
            } else {
                const first = at;
                while (at < desc_src.len and common.is_word(desc_src[at])) at += 1;
                if (at == first) return error.NoTerm;
            }
            if (at + 1 >= desc_src.len or desc_src[at] != ' ' or desc_src[at + 1] != '+') break;
            at += 2;
            while (at < desc_src.len and common.is_space(desc_src[at])) at += 1;
        }
    }
    return lines.items;
}

/// The first line with a call of the helper, else the first line that names it as a word.
fn desc_of(arena: std.mem.Allocator, lines: []const []const u8, name: []const u8) ![]const u8 {
    const brace = try std.mem.concat(arena, u8, &.{ name, "{" });
    const paren = try std.mem.concat(arena, u8, &.{ name, "(" });
    for (lines) |line| {
        if (std.mem.find(u8, line, brace) != null or std.mem.find(u8, line, paren) != null)
            return line;
    }
    for (lines) |line| {
        if (has_word(line, name)) return line;
    }
    return "";
}

/// Lua's `%f[%w_.]NAME%f[^%w_]`: name with no word byte or dot before it and no word byte after.
fn has_word(line: []const u8, name: []const u8) bool {
    if (name.len == 0) return false;
    if (!common.is_word(name[0]) and name[0] != '.') return false;
    var from: usize = 0;
    while (std.mem.findPos(u8, line, from, name)) |at| : (from = at + 1) {
        const before_ok = at == 0 or !(common.is_word(line[at - 1]) or line[at - 1] == '.');
        const end = at + name.len;
        const after_ok = end == line.len or !common.is_word(line[end]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn is_type_byte(c: u8) bool {
    return common.is_word(c) or c == '[' or c == ']';
}

/// The type of a field in the HELP text: `[{,%s]FIELD%??:([%w_%[%]]+)`, first match.
fn type_of(help: []const u8, field: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < help.len) : (i += 1) {
        const c = help[i];
        if (c != '{' and c != ',' and !common.is_space(c)) continue;
        if (!std.mem.startsWith(u8, help[i + 1 ..], field)) continue;
        var j = i + 1 + field.len;
        if (j < help.len and help[j] == '?') j += 1;
        if (j >= help.len or help[j] != ':') continue;
        j += 1;
        const start = j;
        while (j < help.len and is_type_byte(help[j])) j += 1;
        if (j > start) return help[start..j];
    }
    return null;
}

/// The value of a field: by its name, else by its type in the HELP text, else a string.
fn value_of(arena: std.mem.Allocator, help: []const u8, field: []const u8) ![]const u8 {
    if (BY_NAME.get(field)) |v| return v;
    const t = type_of(help, field) orelse "string";
    const elem: ?[]const u8 = if (std.mem.endsWith(u8, t, "[]")) t[0 .. t.len - 2] else null;
    const base = elem orelse t;
    const v: []const u8 = if (VALUE_KINDS.get(base)) |kind| switch (kind) {
        .number => "1",
        .boolean => "true",
    } else "\"x\"";
    if (elem == null) return v;
    return std.mem.concat(arena, u8, &.{ "{", v, "}" });
}

fn wrong_value(arena: std.mem.Allocator, help: []const u8, field: []const u8) ![]const u8 {
    const v = try value_of(arena, help, field);
    const table_or_true = (v.len > 0 and v[0] == '{') or std.mem.eql(u8, v, "true");
    return if (table_or_true) "\"x\"" else "{}";
}

/// The code of a call: pcall, then each of its first three values on its own line.
fn call_code(arena: std.mem.Allocator, name: []const u8, fields: []const []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{
        "local function show(v)\n  if type(v) == \"table\" or type(v) == \"string\" then " ++
            "text(v) else text(tostring(v)) end\nend\n",
        "local a, b, c = pcall(",
        name,
        ", {",
        try std.mem.join(arena, ", ", fields),
        "})\nshow(a)\nshow(b)\nshow(c)",
    });
}

const Emitter = struct {
    arena: std.mem.Allocator,
    desc_lines: []const []const u8,
    out: std.ArrayList([]const u8) = .empty,
    heads: std.ArrayList([]const u8) = .empty,
    described: std.StringHashMapUnmanaged(void) = .empty,

    fn emit(
        e: *Emitter,
        id: []const u8,
        helper: []const u8,
        form: []const u8,
        field: []const u8,
        help: []const u8,
        code: []const u8,
    ) !void {
        const arena = e.arena;
        if (!e.described.contains(helper)) {
            try e.described.put(arena, helper, {});
            const desc = try desc_of(arena, e.desc_lines, helper);
            try e.heads.append(arena, try std.mem.concat(arena, u8, &.{
                "{\"helper\":", try common.json_string(arena, helper),
                ",\"help\":",   try common.json_string(arena, help),
                ",\"desc\":",   try common.json_string(arena, desc),
                "}",
            }));
        }
        try e.out.append(arena, try std.mem.concat(arena, u8, &.{
            "{\"id\":",     try common.json_string(arena, id),
            ",\"helper\":", try common.json_string(arena, helper),
            ",\"form\":",   try common.json_string(arena, form),
            ",\"field\":",  try common.json_string(arena, field),
            ",\"code\":",   try common.json_string(arena, code),
            "}",
        }));
    }
};

fn string_items(v: ?std.json.Value) []const std.json.Value {
    const value = v orelse return &.{};
    return switch (value) {
        .array => |a| a.items,
        else => &.{},
    };
}

fn field_list(arena: std.mem.Allocator, items: []const std.json.Value) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (items) |item| switch (item) {
        .string => |s| try list.append(arena, s),
        else => return error.BadArgsJson,
    };
    return list.items;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

/// The fields of a call: each with its value, and "seconds = 1" when the variant has seconds.
fn with_values(
    arena: std.mem.Allocator,
    help: []const u8,
    list: []const []const u8,
    has_seconds: bool,
) ![]const []const u8 {
    var fields: std.ArrayList([]const u8) = .empty;
    for (list) |f| {
        try fields.append(arena, try std.mem.concat(arena, u8, &.{
            f, " = ", try value_of(arena, help, f),
        }));
    }
    if (has_seconds) try fields.append(arena, "seconds = 1");
    return fields.items;
}

/// The text of OUT from the two sources and the old OUT (its scout probe lines stay).
pub fn generate(
    arena: std.mem.Allocator,
    help_src: []const u8,
    desc_src: []const u8,
    old_out: ?[]const u8,
    diagnostic: *Diagnostic,
) Error!Generated {
    const helps = try parse_helps(arena, help_src);
    const args_head = "\nHELPER_ARGS_JSON :: `";
    const args_at = std.mem.find(u8, help_src, args_head) orelse return error.NoArgsJson;
    const args_start = args_at + args_head.len;
    const args_end = std.mem.findScalarPos(u8, help_src, args_start, '`') orelse
        return error.NoArgsJson;
    const args_value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        help_src[args_start..args_end],
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadArgsJson,
    };
    const args = switch (args_value) {
        .object => |o| o,
        else => return error.BadArgsJson,
    };
    var e: Emitter = .{
        .arena = arena,
        .desc_lines = try parse_desc_lines(arena, desc_src, diagnostic),
    };
    for (helps) |h| {
        const code = try std.mem.concat(arena, u8, &.{
            "text(signature(", try common.lua_quoted(arena, h.name), "))",
        });
        const id = try std.mem.concat(arena, u8, &.{ "sig/", h.name });
        try e.emit(id, h.name, "signature", "", h.text, code);
    }
    for (helps) |h| {
        const code = try std.mem.concat(arena, u8, &.{
            "text(tostring(contract(", try common.lua_quoted(arena, h.name), ")))",
        });
        const id = try std.mem.concat(arena, u8, &.{ "contract/", h.name });
        try e.emit(id, h.name, "contract", "", h.text, code);
    }
    // The helpers with an argument contract and no HELP text come after the HELP entries, by name.
    var calls: std.ArrayList(Help) = .empty;
    try calls.appendSlice(arena, helps);
    var extra: std.ArrayList([]const u8) = .empty;
    for (args.keys()) |name| {
        var in_help = false;
        for (helps) |h| in_help = in_help or std.mem.eql(u8, h.name, name);
        if (!in_help) try extra.append(arena, name);
    }
    std.mem.sort([]const u8, extra.items, {}, common.less);
    for (extra.items) |name| try calls.append(arena, .{ .name = name, .text = "" });
    for (calls.items) |h| {
        const a = args.get(h.name) orelse continue;
        const a_object = switch (a) {
            .object => |o| o,
            else => return error.BadArgsJson,
        };
        const variants = string_items(a_object.get("variants"));
        if (variants.len == 0) return error.BadArgsJson;
        for (variants, 1..) |variant, k| {
            const v = switch (variant) {
                .object => |o| o,
                else => return error.BadArgsJson,
            };
            const fields = try field_list(arena, string_items(v.get("fields")));
            const required_given = v.get("required");
            const required: []const []const u8 = if (required_given) |r|
                try field_list(arena, string_items(r))
            else if (fields.len > 0) fields[0..1] else &.{};
            const has_seconds = contains(fields, "seconds");
            const vk = try arena.print("v{d}", .{k});
            try e.emit(
                try arena.print("call/{s}/{s}", .{ h.name, vk }),
                h.name,
                "call",
                "",
                h.text,
                try call_code(arena, h.name, try with_values(arena, h.text, required, has_seconds)),
            );
            for (fields) |f| {
                if (contains(required, f) or std.mem.eql(u8, f, "seconds")) continue;
                const list = try std.mem.concat(arena, []const u8, &.{ required, &.{f} });
                try e.emit(
                    try arena.print("call/{s}/{s}+{s}", .{ h.name, vk, f }),
                    h.name,
                    "optional",
                    f,
                    h.text,
                    try call_code(arena, h.name, try with_values(arena, h.text, list, has_seconds)),
                );
            }
            const missing_from: []const []const u8 = if (required_given != null) required else &.{};
            for (missing_from, 0..) |f, i| {
                var list: std.ArrayList([]const u8) = .empty;
                for (required, 0..) |g, j| {
                    if (j != i) try list.append(arena, g);
                }
                try e.emit(
                    try arena.print("err/{s}/{s}-{s}", .{ h.name, vk, f }),
                    h.name,
                    "missing",
                    f,
                    h.text,
                    try call_code(
                        arena,
                        h.name,
                        try with_values(arena, h.text, list.items, has_seconds),
                    ),
                );
            }
        }
        const first_variant = switch (variants[0]) {
            .object => |o| o,
            else => return error.BadArgsJson,
        };
        const first_required = try field_list(
            arena,
            string_items(first_variant.get("required")),
        );
        var base: std.ArrayList([]const u8) = .empty;
        for (first_required) |f| {
            try base.append(arena, try std.mem.concat(arena, u8, &.{
                f, " = ", try value_of(arena, h.text, f),
            }));
        }
        const unknown = try std.mem.concat(arena, []const u8, &.{ base.items, &.{"zz = 1"} });
        try e.emit(
            try arena.print("err/{s}/unknown", .{h.name}),
            h.name,
            "unknown",
            "zz",
            h.text,
            try call_code(arena, h.name, unknown),
        );
        if (first_required.len > 0) {
            const first = first_required[0];
            base.items[0] = try std.mem.concat(arena, u8, &.{
                first, " = ", try wrong_value(arena, h.text, first),
            });
            try e.emit(
                try arena.print("err/{s}/type-{s}", .{ h.name, first }),
                h.name,
                "type",
                first,
                h.text,
                try call_code(arena, h.name, base.items),
            );
        }
    }
    if (old_out) |old| {
        var it = std.mem.splitScalar(u8, old, '\n');
        while (it.next()) |line| {
            if (std.mem.find(u8, line, KEPT_MARK) != null) try e.out.append(arena, line);
        }
    }
    const text = try std.mem.concat(arena, u8, &.{
        try std.mem.join(arena, "\n", e.heads.items),
        "\n",
        try std.mem.join(arena, "\n", e.out.items),
        "\n",
    });
    return .{ .text = text, .cases = e.out.items.len, .helpers = helps.len };
}

fn error_text(arena: std.mem.Allocator, err: Error, diagnostic: Diagnostic) ![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoHelpBlock => "no HELP block",
        error.NoHelpEntry => "no HELP entry",
        error.NoArgsJson => "no HELPER_ARGS_JSON",
        error.BadArgsJson => "HELPER_ARGS_JSON is not the argument contract JSON",
        error.NoPart => arena.print("no {s}", .{diagnostic.part}),
        error.NoStringEnd => arena.print("no end of a string in {s}", .{diagnostic.part}),
        error.NoTerm => arena.print("no term in {s}", .{diagnostic.part}),
        error.TooManyItems => arena.print("more than {d} entries or lines", .{ITEMS_MAX}),
    };
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    if (args.len < 3 or args.len > 4) {
        try output.print_err(USAGE, .{});
        return 2;
    }
    const repo = args[1];
    const rev = args[2];
    const out_path = if (args.len == 4) args[3] else OUT_DEFAULT;
    var sources: [2][]const u8 = undefined;
    for (&sources, [_][]const u8{ HELP_FILE, DESC_FILE }) |*source, file| {
        const spec = try std.mem.concat(arena, u8, &.{ rev, ":", file });
        const r = try common.run(arena, io, &.{ "git", "-C", repo, "show", spec }, .{
            .timeout_seconds = 60,
        });
        if (!r.ok()) {
            try output.print_err("error: git show {s}: {s}\n", .{ file, r.stderr });
            return 1;
        }
        source.* = r.stdout;
    }
    const old_out = try common.read_or_null(arena, io, Io.Dir.cwd(), out_path);
    var diagnostic: Diagnostic = .{};
    const generated = generate(arena, sources[0], sources[1], old_out, &diagnostic) catch |err| {
        try output.print_err("error: {s}\n", .{try error_text(arena, err, diagnostic)});
        return 1;
    };
    Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = generated.text }) catch |err| {
        try output.print_err("error: {s}: {t}\n", .{ out_path, err });
        return 1;
    };
    try output.print("codemode_cases: {d} cases from {d} helpers to {s}\n", .{
        generated.cases,
        generated.helpers,
        out_path,
    });
    return 0;
}

const testing = std.testing;

const TEST_HELP = "package cm_lib\n\nHELP := [?]Help {\n" ++
    "\t{\"wait\", \"wait{ids?:string[], seconds?:number, mail?:boolean} -> {text}: " ++
    "waits.\\nmore\"},\n" ++
    "\t{\"note\", \"note{text:string, tag:string, pin?:boolean, n?:integer[]}: " ++
    "a \\\"note\\\" \\\\q.\"},\n" ++
    "\tnot an entry\n}\n\n" ++
    "HELPER_ARGS_JSON :: `{\"wait\":{\"variants\":[{\"fields\":" ++
    "[\"ids\",\"seconds\",\"mail\"]}]},\n" ++
    "\"note\":{\"variants\":[{\"fields\":[\"text\",\"tag\",\"pin\",\"n\"]," ++
    "\"required\":[\"text\",\"tag\"]}]},\n" ++
    "\"zeta\":{\"variants\":[{\"fields\":[\"k\"],\"required\":[]}]}}`\n";

const TEST_DESC =
    \\package agent_core
    \\
    \\CODEMODE_DESC_HEAD :: `Head line with wait{ids} and more.
    \\Second line.` + "quoted `ignored`" + CODEMODE_NAME
    \\CODEMODE_LSP_LINE :: `the note helper writes`
    \\CODEMODE_TS_LINE :: ``
    \\CODEMODE_DELEGATE :: `x.zeta stays a member; zeta_more too`
    \\CODEMODE_DESC_TAIL :: `Tail.`
    \\
;

test "codemode_cases: the cases of a registry fixture" {
    // no reference test: build tool moved from tools/codemode_cases.lua; proof:
    // codemode_cases-lua.txt vs codemode_cases-zig.txt
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    const old = "{\"id\":\"old\"}\n{\"id\":\"scout/a\",\"code\":\"x\"}\n";
    const g = try generate(arena, TEST_HELP, TEST_DESC, old, &diagnostic);
    try testing.expectEqual(2, g.helpers);
    try testing.expectEqual(18, g.cases);
    var lines = std.mem.splitScalar(u8, g.text, '\n');
    try testing.expectEqualStrings("{\"helper\":\"wait\",\"help\":\"wait{ids?:string[], " ++
        "seconds?:number, mail?:boolean} -> {text}: waits.\\nmore\",\"desc\":\"Head line " ++
        "with wait{ids} and more.\"}", lines.next().?);
    try testing.expectEqualStrings("{\"helper\":\"note\",\"help\":\"note{text:string, " ++
        "tag:string, pin?:boolean, n?:integer[]}: a \\\"note\\\" \\\\q.\",\"desc\":" ++
        "\"the note helper writes\"}", lines.next().?);
    try testing.expectEqualStrings(
        "{\"helper\":\"zeta\",\"help\":\"\",\"desc\":\"\"}",
        lines.next().?,
    );
    const ids = [_][]const u8{
        "sig/wait",         "sig/note",           "contract/wait",
        "contract/note",    "call/wait/v1",       "call/wait/v1+mail",
        "err/wait/unknown", "call/note/v1",       "call/note/v1+pin",
        "call/note/v1+n",   "err/note/v1-text",   "err/note/v1-tag",
        "err/note/unknown", "err/note/type-text", "call/zeta/v1",
        "call/zeta/v1+k",   "err/zeta/unknown",
    };
    var codes: [ids.len][]const u8 = undefined;
    for (ids, 0..) |id, i| {
        const line = lines.next().?;
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        try testing.expectEqualStrings(id, parsed.object.get("id").?.string);
        codes[i] = parsed.object.get("code").?.string;
    }
    try testing.expectEqualStrings("{\"id\":\"scout/a\",\"code\":\"x\"}", lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expectEqual(null, lines.next());
    try testing.expectEqualStrings("text(signature(\"wait\"))", codes[0]);
    try testing.expectEqualStrings("text(tostring(contract(\"note\")))", codes[3]);
    const show = "local function show(v)\n  if type(v) == \"table\" or type(v) == \"string\" " ++
        "then text(v) else text(tostring(v)) end\nend\n";
    // The first field is the base without a required list; seconds is always added.
    try testing.expectEqualStrings(show ++ "local a, b, c = pcall(wait, {ids = {\"w0\"}, " ++
        "seconds = 1})\nshow(a)\nshow(b)\nshow(c)", codes[4]);
    try testing.expectEqualStrings(show ++ "local a, b, c = pcall(wait, {ids = {\"w0\"}, " ++
        "mail = true, seconds = 1})\nshow(a)\nshow(b)\nshow(c)", codes[5]);
    try testing.expectEqualStrings(show ++ "local a, b, c = pcall(wait, {zz = 1})\n" ++
        "show(a)\nshow(b)\nshow(c)", codes[6]);
    try testing.expectEqualStrings(show ++ "local a, b, c = pcall(note, {text = \"parity\", " ++
        "tag = \"x\", n = {1}})\nshow(a)\nshow(b)\nshow(c)", codes[9]);
    try testing.expectEqualStrings(show ++ "local a, b, c = pcall(note, {tag = \"x\"})\n" ++
        "show(a)\nshow(b)\nshow(c)", codes[10]);
    try testing.expectEqualStrings(show ++ "local a, b, c = pcall(note, {text = {}, " ++
        "tag = \"x\"})\nshow(a)\nshow(b)\nshow(c)", codes[13]);
    try testing.expectEqualStrings(show ++ "local a, b, c = pcall(zeta, {})\n" ++
        "show(a)\nshow(b)\nshow(c)", codes[14]);
}

test "codemode_cases: a source without its parts fails with the reason" {
    // no reference test: build tool moved from tools/codemode_cases.lua; proof:
    // codemode_cases-lua.txt vs codemode_cases-zig.txt
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: Diagnostic = .{};
    try testing.expectError(error.NoHelpBlock, generate(arena, "x", TEST_DESC, null, &diagnostic));
    const no_tail = TEST_DESC[0..std.mem.find(u8, TEST_DESC, "CODEMODE_DESC_TAIL").?];
    try testing.expectError(error.NoPart, generate(arena, TEST_HELP, no_tail, null, &diagnostic));
    try testing.expectEqualStrings(
        "no CODEMODE_DESC_TAIL",
        try error_text(arena, error.NoPart, diagnostic),
    );
}
