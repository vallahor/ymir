//! One line that says how to do it right, for a Lua failure that matches a known slip: the
//! syntax of other languages, a bracket left open, a long string closed early, a name that is no
//! helper. The rules read the error message and the script; "" when no rule matches.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The helpers a hint names, in this order: the closest names and the full list of a name
/// that is near none. A fixed text list: it is what the model reads, not the helper table.
pub const HELPERS = [_][]const u8{
    "text",      "print",    "store",    "load",        "around",
    "outline",   "region",   "refs",     "where",       "claim",
    "check",     "tests",    "headless", "steps",       "gate",
    "git",       "git_data", "stacks",   "tail",        "wait_for",
    "procs",     "search",   "decision", "me",          "parent",
    "siblings",  "db",       "query",    "transcript",  "read_all",
    "read_json", "jsonl",    "lines",    "replace_all", "edit_files",
    "signature", "outcome",  "await",    "fmt",
};

/// File/volume fact helpers checked for close typos without altering the recorded HELPERS list.
const EXTRA_HELPERS = [_][]const u8{ "stat", "disk_free" };

/// The longest name the edit distance compares; a longer one is near no name.
const NAME_MAX = 64;
/// The closest names a hint gives.
const NEAR_MAX = 3;
/// The largest edit distance of a closest name.
const NEAR_DISTANCE_MAX = 3;
/// The log files a hint names.
const REDIRECTS_NAMED = 3;

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

/// The hint for `msg`, the parser's or the script's error, in `code`; `known`: the tool names.
/// The refusal of a script that names async or await (name_check.zig) and its hint.
pub const NATIVE_ASYNC_ERROR = "async and await are gone";
pub const NATIVE_ASYNC_HINT = "async/await is gone: call tools directly; independent calls " ++
    "already run in parallel.";

pub fn hint_for(
    arena: Allocator,
    code: []const u8,
    msg: []const u8,
    known: []const []const u8,
) Allocator.Error![]const u8 {
    if (has(msg, NATIVE_ASYNC_ERROR)) return NATIVE_ASYNC_HINT;
    if (has(msg, "git: unknown field ") or has(msg, "git_data: unknown field ")) {
        return "git{} includes a diff stat; git{staged=true, hunks=true} shows index-only " ++
            "changes; git{hunks=true, paths={\"src/a.c\"}} adds scoped patches. Use " ++
            "rev=\"HEAD\" for one commit or range=\"A..B\" for a range. stat/diff/patch are " ++
            "not fields; " ++
            "help(\"git\") or signature(\"git\") lists all fields and typed verbs.";
    }
    // range="HEAD" (one ref) or show= with log=: what the call meant takes another field
    if (has(
        msg,
        "give A..B or A...B",
    ) or (has(msg, "git: show takes only") and has(msg, "(got log"))) {
        return "git{paths={\"src/a.c\"}, hunks=true} is the uncommitted change against HEAD; " ++
            "rev=\"HEAD\" is one commit; range=\"A..B\" takes two refs; log=N is its own call " ++
            "(git{log=3}); show=\"REV:PATH\" reads a file at a commit.";
    }
    if (try query_hint(arena, code, msg)) |h| return h;
    const plan_error = has(msg, "plan: ") or has(msg, "plan.steps") or has(msg, "plan.checks");
    if (plan_error and (has(msg, "is not a supported field") or has(msg, "does not accept"))) {
        return "signature(\"plan\") lists action-specific fields. A create step is " ++
            "{title=\"...\" (required), summary?=\"...\", accept?={\"...\"} (a list)}, not " ++
            "description/acceptance/check/verify; updating step=N uses brief, not summary. No " ++
            "owner field: use who where supported. Entries do not close steps; the host " ++
            "closes a step from the child's typed done{} result.";
    }
    // r.lines on a text result: lines is the string method there, not line data
    if (has(msg, "string.lines: a string is required") and (has(code, ".lines or") or has(
        code,
        ".lines)",
    ) or has(code, ".lines;") or has(code, ".lines\n"))) {
        return "a text result's .lines is the string method (for l in r:lines() do); line data " ++
            "takes a plain structured read: read({path=..., offset=N, limit=M}, " ++
            "{structured=true}).lines (with symbol= its items give first and last).";
    }
    // the syntax of other languages: !x and a != b, if c do, const/let/var, // comments,
    // Python def/import, JS => arrows
    if (has(msg, "near '!'")) return "Lua has no !: write not x, and a ~= b for a != b.";
    if (has(msg, "near '/'")) {
        if (syntax_line(code, msg)) |named| {
            if (has(named.text, "//")) {
                return "Error: Lua syntax error (// comment).\n" ++
                    "Next step: replace // with -- for line comments in Lua.";
            }
        }
    }
    if (has(msg, "syntax error near") or has(msg, "expected near") or
        has(msg, "unexpected symbol near"))
    {
        if (syntax_line(code, msg)) |named| {
            const trimmed = std.mem.trim(u8, named.text, " \t\r");
            if (std.mem.startsWith(u8, trimmed, "const ") or
                std.mem.startsWith(u8, trimmed, "let ") or
                std.mem.startsWith(u8, trimmed, "var "))
            {
                return "Error: Lua syntax error (const/let/var declaration).\n" ++
                    "Next step: declare variables with local x = ... in Lua.";
            }
            if (std.mem.startsWith(u8, trimmed, "def ")) {
                return "Error: Lua syntax error (Python def).\n" ++
                    "Next step: define functions with local function name(args) ... end.";
            }
            if (std.mem.startsWith(u8, trimmed, "import ") or
                std.mem.startsWith(u8, trimmed, "from "))
            {
                return "Error: Lua syntax error (import is not Lua; no require/io/os).\n" ++
                    "Next step: call built-in helpers " ++
                    "(query{}, read{}, stat{}, disk_free{}) directly.";
            }
            if (has(trimmed, "=>")) {
                return "Error: Lua syntax error (arrow function =>).\n" ++
                    "Next step: write function(x) return ... end in Lua.";
            }
        }
    }
    if (has(msg, "function arguments expected")) return "a method takes its call: s:trim(), not " ++
        "s:trim (s.trim is the function, to test that it exists).";
    if (has(msg, "'then' expected near 'do'")) return "Lua's if takes then: if c then ... end " ++
        "(do goes with while and for).";
    if (has(msg, "unexpected symbol near '['")) return "a multi-line string opens with two " ++
        "brackets and closes with the same level: [=[ ... ]=].";
    if (has(msg, "invalid long string delimiter")) return "a long string opens with [, the =s, " ++
        "then [ again: [=[ ... ]=] (not [= ... ]=); its close has the same number of =s.";
    // a { or ( left open: the next statement (local, for, ...) or the end comes inside it
    if (has(msg, "unexpected symbol near '") or has(msg, "expected near '") or has(
        msg,
        "expected near <eof>",
    )) {
        if (open_bracket(code, msg)) |open| {
            const close: u8 = if (open.bracket == '{') '}' else ')';
            return arena.print(
                "the {c} that opens at line {d} ({s}{c}) is not closed before the error: close " ++
                    "it with {c} (as in edit{{path=p, old=[=[a]=], new=[=[b]=]}}).",
                .{ open.bracket, line_at(code, open.at), open.before, open.bracket, close },
            );
        }
    }
    // text(f(x)).text, text(f{...}).text: the statement's call closes, then a field of its result
    // follows
    if (has(msg, "syntax error near")) {
        if (syntax_line(code, msg)) |named| {
            if (call_then_field(std.mem.trim(u8, named.text, " \t\r"))) {
                return arena.print(
                    "line {d}: a field of a call's result alone is no statement: put the field " ++
                        "inside the call, text(f(x).text), not text(f(x)).text.",
                    .{named.n},
                );
            }
        }
    }
    // x += 1: Lua has no compound assignment
    if (has(msg, "syntax error near") or has(msg, "unexpected symbol")) {
        for ([_][]const u8{ "+=", "-=", "*=", "/=", "..=" }) |op| {
            if (has(code, op)) return arena.print(
                "Lua has no {s}: write x = x {s} y.",
                .{ op, op[0 .. op.len - 1] },
            );
        }
    }
    if (has(msg, "unfinished long string")) {
        const h = try long_hint(arena, code);
        if (h.len > 0) return h;
    }
    // A pattern ending in ] overlaps the first ]] closer: [[...['"]]] leaves one ] outside. The
    // string boundaries count, not quoted examples or comments.
    if (has(msg, "')' expected near ']'")) {
        if (syntax_line(code, msg)) |named| {
            var i: usize = 0;
            while (i < code.len) {
                const e = lua_skip(code, i);
                if (long_open(code, i)) |open| {
                    if (open.level == 0 and e < code.len and code[e] == ']' and
                        line_at(code, e) == named.n)
                    {
                        return arena.print(
                            "line {d}: [[...]] ends at the first ]]. If the final ] belongs to " ++
                                "the pattern, use [=[...]=] so it stays inside the string.",
                            .{named.n},
                        );
                    }
                }
                i = @max(i + 1, e);
            }
        }
    }
    // a long string closed early: its text held the closing bracket of its own level
    if (has(msg, "invalid long string delimiter") or has(msg, "'}' expected") or has(
        msg,
        "unfinished long string",
    ) or has(msg, "syntax error near")) {
        if (long_level(code)) |level| {
            const eq = try equals(arena, level + 1);
            return arena.print(
                "a long string ends at the first closing bracket of its own level (]{s}]), so " ++
                    "text that holds that bracket needs a higher level, one more = on both " ++
                    "sides: [{s}[ ... ]{s}]. Check the commas between table fields too.",
                .{ eq[1..], eq, eq },
            );
        }
    }
    // [[%]]+)]]: the line closes its long string more often than it opens one
    if (has(msg, "unexpected symbol")) {
        if (syntax_line(code, msg)) |named| {
            if (long_level(named.text)) |top| {
                for (0..top + 1) |level| {
                    const eq = try equals(arena, level);
                    const opens = std.mem.count(u8, named.text, try arena.print("[{s}[", .{eq}));
                    const closes = std.mem.count(u8, named.text, try arena.print("]{s}]", .{eq}));
                    if (opens > 0 and closes > opens) {
                        const up = try equals(arena, level + 1);
                        return arena.print(
                            "line {d}: the long string ends at its first ]{s}], which its own " ++
                                "text holds: use [{s}[ ... ]{s}].",
                            .{ named.n, eq, up, up },
                        );
                    }
                }
            }
        }
    }
    // local a = x, b = y: one local takes the names, then the values
    if (has(msg, "unexpected symbol near '='")) {
        if (syntax_line(code, msg)) |named| {
            if (std.mem.startsWith(u8, std.mem.trim(u8, named.text, " \t\r"), "local ") and has(
                named.text,
                ",",
            )) {
                return arena.print(
                    "line {d}: one local takes the names, then the values: local a, b = x, y " ++
                        "(or one local per line).",
                    .{named.n},
                );
            }
        }
    }
    // text(x) .. "y": a join alone is no statement
    if (has(msg, "unexpected symbol near '..'")) {
        return "a join alone is no statement: put the whole expression in the call, text(a .. " ++
            "b), or in a local, local s = a .. b.";
    }
    // text(f(x))): one ) too many on the line the parser names
    if (has(msg, "unexpected symbol near ')'") or has(msg, "syntax error near ')'")) {
        if (syntax_line(code, msg)) |named| {
            const opens = std.mem.count(u8, named.text, "(");
            const closes = std.mem.count(u8, named.text, ")");
            if (closes > opens) return arena.print(
                "line {d} has {d} ')' more than '(': drop the extra ')' (each call closes once).",
                .{ named.n, closes - opens },
            );
        }
    }
    // store(k, {1, 2, a = 3}), json.encode(t): JSON holds a list or named keys, and a list has no
    // holes
    if (has(msg, "object keys must be strings")) {
        return "a table for JSON (json.encode, store, tool arguments) is a list {a, b} or named " ++
            "keys {k = v}, not both: put the list under a name ({items = {a, b}, k = v}) or " ++
            "make number keys text (t[tostring(n)]).";
    }
    if (has(msg, "sparse JSON array")) {
        return "a list for JSON has no holes (no nil between t[1] and t[#t]): fill it in order, " ++
            "or use text keys (t[tostring(i)]) for keys such as t[i + 10].";
    }
    if (has(msg, "attempt to index a function value") and has(code, "string.lines(")) {
        return "string.lines(s) is an iterator, not a table, so it cannot be indexed. First " ++
            "line: local root; for l in string.lines(r) do root = l; break end.";
    }
    // #rows or rows[i] where rows = jsonl(p): an iterator is a function
    if (has(msg, "attempt to get length of a function value") or has(
        msg,
        "attempt to index a function value (local",
    ) or has(msg, "attempt to index a function value (global")) {
        return "jsonl, lines, string.lines and gmatch return an iterator (a function), not a " ++
            "table: collect it first (local t = {}; for v in jsonl(p) do t[#t + 1] = v end), " ++
            "then #t and t[i] work.";
    }
    // a loop of reads or edits over many files: one call does many (the call limit's message)
    if (has(msg, "tool call limit (")) {
        return "a script has a tool call limit: do many files in one call (grep{} over a " ++
            "folder, edit{find=..., with=..., glob=...}, one run{} with a loop), or " ++
            "split the list over scripts with store(key, value) and load(key).";
    }
    // return x .. y, then more statements: return is the last statement of a block
    if (has(msg, "<eof>") and has(msg, "expected") and has(code, "return")) {
        return "return must be the last statement of its block: emit a value with text(v) and " ++
            "go on, or move the return to the end of the script.";
    }
    // code pasted into a quoted string: its quotes and escapes end the string early
    if (has(msg, "expected") or has(msg, "unexpected symbol") or has(
        msg,
        "syntax error near",
    ) or has(msg, "unfinished string")) {
        if (has(code, "\\\"") or has(code, "\\n")) return "text that holds quotes, backslashes " ++
            "or several lines (code for old, new or content) goes in long brackets, not " ++
            "in quotes: new=[=[...]=] keeps it as it is, with real line breaks and no escapes.";
    }
    // git log --format=%h|%s unquoted: the shell runs %s as a command
    if (has(msg, ": %") and has(msg, "command not found")) {
        return "the shell split an unquoted format string: quote it, as in --format='%h %s' (| " ++
            "; & and spaces end a word).";
    }
    for (
        [_][]const u8{
            "plan",
            "msg",
        },
    ) |t| {
        if (has(msg, try arena.print("{s}: command not found", .{t}))) {
            return arena.print(
                "{s} is a script call, not a shell command: write it in Lua ({s}{{...}}).",
                .{ t, t },
            );
        }
    }
    // read_all(l) for each line of run/bash text reaches its last line, the facts line
    if (has(msg, "([exit ") and has(msg, "cannot read")) {
        return "that path is the \"[exit 0 · N ms]\" line that ends run{}/bash{} text: list " ++
            "files with grep{path=\"dir\", glob=\"*.ext\"} or skip lines " ++
            "that start with \"[exit\".";
    }
    if (std.mem.startsWith(u8, msg, "[exit ") or has(msg, "\n[exit ")) {
        // cmd > build/x.log 2>&1 failed: its "(no output)" is in the file
        if (has(msg, "(no output)")) {
            const logs = try redirect_paths(arena, code);
            if (logs.len > 0) return arena.print(
                "the command sent its output to a file, so the error shows none: read why it " ++
                    "failed with tail{{path={s}, n=30}} (or tail{{path=..., match=\"error\"}}).",
                .{logs},
            );
        }
        if (has(code, "run{") or has(code, "run(") or
            has(code, "tools.bash") or has(code, "async.bash")) return "a non-zero exit is an " ++
            "error: end the command with || true, or use local ok, out = pcall(run, " ++
            "{cmd=...}).";
    }
    for ([_][]const u8{ "io", "os", "require" }) |g| {
        if (has(msg, try arena.print("(global '{s}')", .{g}))) return "io, os and require do " ++
            "not exist: use read{}, write{} or run{}.";
    }
    // read{...}.lines: a text string's "lines" is string.lines, a function
    if (has(msg, "attempt to index a function value (field 'lines')") or has(
        msg,
        "attempt to index a nil value (field 'items')",
    )) {
        return "read{} returns text by default; pass {structured=true} as the " ++
            "second argument. Plain read has lines of strings, not {line,text} objects; " ++
            "symbol/outline/region read has items, no top-level lines/text; symbols or " ++
            "kinds+body add item.text. grep{} returns {rows, paths, qid, text}.";
    }
    // tools.raed{...}: the missing field names a tool the script wrote as tools.NAME or async.NAME
    if (quoted_after(msg, "a nil value (field '")) |name| {
        if (try unknown_tool_hint(arena, code, name, known)) |h| return h;
    }
    // s:trim_space(), s:startswith(x): string functions of other languages
    for (
        [_][]const u8{
            "attempt to call a nil value (method '",
            "attempt to call a nil value (field '",
        },
    ) |marker| {
        const name = quoted_after(msg, marker) orelse continue;
        const other = std.meta.stringToEnum(StringFunction, name) orelse continue;
        return switch (other) {
            .trim_space,
            .strip,
            .trim_left,
            .trim_right,
            .lstrip,
            .rstrip,
            => "Lua strings have string.trim(s) (both ends); one end: s:match('^%s*(.-)$') or " ++
                "s:match('^(.-)%s*$').",
            .startswith,
            .starts_with,
            .has_prefix,
            => "Lua has no startswith: s:sub(1, #p) == p, or s:find(p, 1, true) == 1.",
            .endswith,
            .ends_with,
            .has_suffix,
            => "Lua has no endswith: p == '' or s:sub(-#p) == p.",
            .contains,
            .includes,
            => "Lua has no contains: s:find(x, 1, true) ~= nil (plain, no pattern).",
            .split => SPLIT_HINT,
        };
    }
    // for x in list do: a for-in loop takes an iterator
    if (has(msg, "attempt to call a table value") and has(msg, "for iterator")) {
        return "a for-in loop takes an iterator, not a table: for _, v in ipairs(list) do (a " ++
            "list) or for k, v in pairs(t) do (keys).";
    }
    // check{...}.text: check returns ok first, then the text
    if (has(msg, "attempt to index a boolean value") and has(code, "check{")) {
        return "check{...} returns ok, report, items: local ok, report, items = check{...}; " ++
            "text(report); text(items). report is text, not a table; tests{...} returns one " ++
            "table with ok, text, failures and leaks.";
    }
    // for i, l in string.lines(s): the iterator gives one value per line
    if (has(msg, "a nil value (local '") and has(
        code,
        "in string.lines(",
    ) and has_lines_pair(code)) {
        return "string.lines(s) gives one value per line: for l in string.lines(s) do ... end " ++
            "(count lines with your own n = n + 1).";
    }
    // "x: " .. ok, where a call returned ok first (local ok, out = check{...})
    if (has(msg, "attempt to concatenate a boolean value")) {
        return "a boolean cannot join text: tostring(v) does; a call that returns ok first " ++
            "(local ok, out = check{...}, pcall) gives the text second.";
    }
    // reprot{...}, grep{...}: a global that is no helper
    if (quoted_after(
        msg,
        "attempt to call a nil value (global '",
    )) |name| return unknown_global_hint(arena, name, known);
    return "";
}

const SPLIT_HINT = "Lua has no split: for part in string.gmatch(s, '[^,]+') do ... end, or " ++
    "string.lines(s) for lines.";

/// String functions of other languages a script calls as a method or a field.
const StringFunction =
    enum {
        trim_space,
        strip,
        trim_left,
        trim_right,
        lstrip,
        rstrip,
        startswith,
        starts_with,
        has_prefix,
        endswith,
        ends_with,
        has_suffix,
        contains,
        includes,
        split,
    };

/// Global functions of other languages.
const OtherGlobal = enum { append, push, len, join, split };

/// `tools.NAME` or `async.NAME` the script wrote, where NAME is no tool: the closest tool or
/// helper; null when the script has no such call.
fn unknown_tool_hint(
    arena: Allocator,
    code: []const u8,
    name: []const u8,
    known: []const []const u8,
) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, name, "lsp_references") and contains(known, "lsp")) {
        return "there is no tool \"lsp_references\"; use " ++
            "lsp{action=\"references\", path=\"src/file.odin\", symbol=\"name\"}. " ++
            "Discover the source file first; path must not be a folder.";
    }
    const written = has(code, try arena.print("tools.{s}", .{name})) or has(
        code,
        try arena.print("async.{s}", .{name}),
    );
    if (!written) return null;
    var best: []const u8 = "";
    var best_distance: usize = std.math.maxInt(usize);
    for (known) |k| {
        const d = edit_distance(name, k);
        if (d < best_distance) {
            best = k;
            best_distance = d;
        }
    }
    for (HELPERS) |h| {
        const d = edit_distance(name, h);
        if (d < best_distance) {
            best = h;
            best_distance = d;
        }
    }
    // lsp_references: the tool its first word names (lsp), with the rest as an argument
    for (known) |k| {
        if (std.mem.startsWith(u8, name, k) and name.len > k.len and name[k.len] == '_') {
            best = k;
            best_distance = 0;
        }
    }
    if (best_distance > name.len / 2) return try arena.print(
        "there is no tool \"{s}\": ALL_TOOLS lists the tools, signature(name) shows a call's " ++
            "fields.",
        .{name},
    );
    if (contains(&HELPERS, best)) return try arena.print(
        "there is no tool \"{s}\"; the closest is {s}: call {s}{{...}} directly.",
        .{ name, best, best },
    );
    if (best.len > 0) return try arena.print(
        "there is no tool \"{s}\"; the closest is {s}: signature(\"{s}\") shows its arguments.",
        .{ name, best, best },
    );
    return null;
}

/// A called global that is nil: a tool called without `tools.`, a function of another language,
/// or the closest helpers and tools.
fn unknown_global_hint(
    arena: Allocator,
    name: []const u8,
    known: []const []const u8,
) Allocator.Error![]const u8 {
    if (contains(known, name)) return arena.print(
        "{s} is not bound in this script; call help(\"{s}\") or signature(\"{s}\") to inspect " ++
            "available calls.",
        .{ name, name, name },
    );
    if (std.meta.stringToEnum(OtherGlobal, name)) |other| return switch (other) {
        .append, .push => "Lua has no append: table.insert(t, v) or t[#t + 1] = v.",
        .len => "Lua has no len: #t gives the length of a list or a string.",
        .join => "Lua has no join: table.concat(list, sep).",
        .split => SPLIT_HINT,
    };
    var near: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    for (0..NEAR_DISTANCE_MAX + 1) |d| {
        for (HELPERS) |h| {
            if (count < NEAR_MAX and edit_distance(name, h) == d) {
                if (count > 0) try near.appendSlice(arena, ", ");
                try near.appendSlice(arena, h);
                count += 1;
            }
        }
        for (EXTRA_HELPERS) |h| {
            if (count < NEAR_MAX and edit_distance(name, h) == d) {
                if (count > 0) try near.appendSlice(arena, ", ");
                try near.appendSlice(arena, h);
                count += 1;
            }
        }
        for (known) |k| {
            if (count < NEAR_MAX and edit_distance(name, k) == d) {
                if (count > 0) try near.appendSlice(arena, ", ");
                try near.appendSlice(arena, k);
                count += 1;
            }
        }
    }
    if (count > 0) return arena.print(
        "there is no {s}; the closest: {s}. help(\"{s}\") or signature(name) shows a call's " ++
            "fields.",
        .{ name, near.items, name },
    );
    return arena.print(
        "there is no {s}: built-in helpers include {s}; call help(\"...\") to search all calls.",
        .{ name, try std.mem.join(arena, ", ", &HELPERS) },
    );
}

/// A line `for a, b in string.lines(...)`: two loop names where the iterator gives one.
fn has_lines_pair(code: []const u8) bool {
    var it = std.mem.splitScalar(u8, code, '\n');
    while (it.next()) |l| {
        const s = std.mem.trim(u8, l, " \t\r");
        if (!std.mem.startsWith(u8, s, "for ") or !has(s, " in string.lines(")) continue;
        const comma = std.mem.findScalar(u8, s, ',') orelse continue;
        const in = std.mem.find(u8, s, " in ") orelse continue;
        if (comma < in) return true;
    }
    return false;
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// The text between `marker` and the next `'` in `msg`; null: no marker or an empty name.
fn quoted_after(msg: []const u8, marker: []const u8) ?[]const u8 {
    const at = std.mem.find(u8, msg, marker) orelse return null;
    const rest = msg[at + marker.len ..];
    const end = std.mem.findScalar(u8, rest, '\'') orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

pub fn equals(arena: Allocator, n: usize) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, n);
    @memset(out, '=');
    return out;
}

/// The edit distance of two names; a name past NAME_MAX bytes is near no name.
pub fn edit_distance(a: []const u8, b: []const u8) usize {
    if (a.len > NAME_MAX or b.len > NAME_MAX) return std.math.maxInt(usize);
    var prev: [NAME_MAX + 1]usize = undefined;
    var cur: [NAME_MAX + 1]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (1..a.len + 1) |i| {
        cur[0] = i;
        for (1..b.len + 1) |j| {
            const cost: usize = if (a[i - 1] == b[j - 1]) 0 else 1;
            cur[j] = @min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    assert(prev[b.len] <= @max(a.len, b.len));
    return prev[b.len];
}

/// The 1-based line of byte `at`.
pub fn line_at(s: []const u8, at: usize) u32 {
    assert(at <= s.len);
    return @intCast(std.mem.count(u8, s[0..at], "\n") + 1);
}

const NamedLine = struct { n: u32, text: []const u8 };

/// The line a Lua error names (`"]:N:`): its number and text; null when the script has none.
fn syntax_line(code: []const u8, msg: []const u8) ?NamedLine {
    const marker = "\"]:";
    const at = std.mem.find(u8, msg, marker) orelse return null;
    var digits = msg[at + marker.len ..];
    if (std.mem.findScalar(u8, digits, ':')) |end| {
        if (end > 0) digits = digits[0..end];
    }
    const n = std.fmt.parseInt(u32, digits, 10) catch return null;
    var it = std.mem.splitScalar(u8, code, '\n');
    var k: u32 = 1;
    while (it.next()) |line| : (k += 1) {
        if (k == n) return .{ .n = n, .text = std.mem.trimEnd(u8, line, "\r") };
    }
    return null;
}

/// The index after a Lua string or comment that starts at `i`; `i` when none starts there.
pub fn lua_skip(code: []const u8, i: usize) usize {
    assert(i < code.len);
    if (std.mem.startsWith(u8, code[i..], "--")) {
        if (i + 2 < code.len and code[i + 2] == '[') {
            const e = long_end(code, i + 2);
            if (e != i + 2) return e;
        }
        return std.mem.findScalarPos(u8, code, i, '\n') orelse code.len;
    }
    if (code[i] == '\'' or code[i] == '"') {
        var j = i + 1;
        while (j < code.len and code[j] != code[i] and code[j] != '\n') {
            if (code[j] == '\\') j += 1;
            j += 1;
        }
        return @min(j + 1, code.len);
    }
    if (code[i] == '[') return long_end(code, i);
    return i;
}

/// The index after the long bracket `[=*[ ... ]=*]` at `i`; `i` when none opens there.
fn long_end(code: []const u8, i: usize) usize {
    const open = long_open(code, i) orelse return i;
    var at = open.body;
    while (std.mem.findScalarPos(u8, code, at, ']')) |close| {
        var k = close + 1;
        while (k < code.len and code[k] == '=') k += 1;
        if (k - close - 1 == open.level and k < code.len and code[k] == ']') return k + 1;
        at = close + 1;
    }
    return code.len;
}

pub const Open = struct { bracket: u8, at: usize, before: []const u8 };

/// The words that start a statement: a syntax error near one may come from a bracket left open.
const STATEMENT_WORDS = [_][]const u8{
    "local",
    "for",
    "if",
    "while",
    "return",
    "function",
    "repeat",
    "text",
};

/// The innermost { or ( still open where a syntax error stops at a statement word or at the
/// end: the bracket, its index and the name before it; null when none, or the error is elsewhere.
pub fn open_bracket(code: []const u8, msg: []const u8) ?Open {
    var upto = code.len;
    if (!has(msg, "near <eof>")) {
        const token = quoted_after(msg, "near '") orelse return null;
        if (!contains(&STATEMENT_WORDS, token)) return null;
        const named = syntax_line(code, msg) orelse return null;
        var start: usize = 0;
        var k: u32 = 1;
        while (k < named.n) : (k += 1) start = (std.mem.findScalarPos(
            u8,
            code,
            start,
            '\n',
        ) orelse return null) + 1;
        upto = start + (std.mem.find(u8, named.text, token) orelse return null);
    }
    assert(upto <= code.len);
    // The open brackets at `upto`: the depth, then the last opener at that depth stays open.
    var depth: usize = 0;
    var i: usize = 0;
    while (i < upto) {
        const e = lua_skip(code, i);
        if (e != i) {
            i = e;
            continue;
        }
        switch (code[i]) {
            '{', '(' => depth += 1,
            '}', ')' => depth -|= 1,
            else => {},
        }
        i += 1;
    }
    if (depth == 0) return null;
    var level: usize = 0;
    var last: usize = 0;
    i = 0;
    while (i < upto) {
        const e = lua_skip(code, i);
        if (e != i) {
            i = e;
            continue;
        }
        switch (code[i]) {
            '{', '(' => {
                level += 1;
                if (level == depth) last = i;
            },
            '}', ')' => level -|= 1,
            else => {},
        }
        i += 1;
    }
    // the second walk meets the depth of the first walk
    assert(code[last] == '{' or code[last] == '(');
    var b = last;
    while (b > 0 and is_name_byte(code[b - 1])) b -= 1;
    return .{ .bracket = code[last], .at = last, .before = code[b..last] };
}

fn is_name_byte(c: u8) bool {
    return c == '_' or c == '.' or std.ascii.isAlphanumeric(c);
}

/// `s` starts with a call (a name, then its (...) closed on the line) that a .field follows.
fn call_then_field(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len and
        (s[i] == '_' or s[i] == '.' or std.ascii.isAlphabetic(s[i]) or (i > 0 and std.ascii.isDigit(
            s[i],
        )))) i += 1;
    if (i == 0 or i >= s.len or s[i] != '(') return false;
    var depth: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '(', '{', '[' => depth += 1,
            ')', '}', ']' => {
                depth -|= 1;
                if (depth == 0) return i + 1 < s.len and s[i + 1] == '.';
            },
            '"', '\'' => {
                const q = s[i];
                i += 1;
                while (i < s.len and s[i] != q) : (i += 1) {
                    if (s[i] == '\\') i += 1;
                }
            },
            else => {},
        }
    }
    return false;
}

/// The highest level of a long bracket the code opens ([[ is 0, [=[ is 1); null: none.
fn long_level(code: []const u8) ?usize {
    var best: ?usize = null;
    for (0..code.len) |i| {
        const open = long_open(code, i) orelse continue;
        best = @max(best orelse 0, open.level);
    }
    return best;
}

const LongOpen = struct { level: usize, body: usize };

/// The long bracket that starts at `i`: its level and the index after it.
fn long_open(s: []const u8, i: usize) ?LongOpen {
    if (i >= s.len or s[i] != '[') return null;
    var j = i + 1;
    while (j < s.len and s[j] == '=') j += 1;
    if (j < s.len and s[j] == '[') return .{ .level = j - i - 1, .body = j + 1 };
    return null;
}

pub const Unfinished = struct { open: usize, level: usize, body: usize, comment: bool };

/// The first long string or comment the code never closes, as Lua's lexer reads it.
pub fn long_unfinished(arena: Allocator, s: []const u8) Allocator.Error!?Unfinished {
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        const is_comment = ch == '-' and i + 1 < s.len and s[i + 1] == '-';
        if (is_comment) i += 2;
        if (long_open(s, i)) |open| {
            if (is_comment or ch == '[') {
                const close = try arena.print("]{s}]", .{try equals(arena, open.level)});
                const e = std.mem.findPos(u8, s, open.body, close) orelse return .{
                    .open = i,
                    .level = open.level,
                    .body = open.body,
                    .comment = is_comment,
                };
                i = e + close.len;
                continue;
            }
        }
        if (is_comment) {
            while (i < s.len and s[i] != '\n') i += 1;
        } else if (ch == '"' or ch == '\'') {
            i += 1;
            while (i < s.len and s[i] != ch and s[i] != '\n') {
                if (s[i] == '\\') i += 1;
                i += 1;
            }
            i += 1;
        } else {
            i += 1;
        }
    }
    return null;
}

pub const Span = struct { start: usize, end: usize };

/// The first closer-like token after `body` for a long string of level `n` that no closer of
/// its own level ends: ]=^k] with k >= 1 and k != n, =^n] without its first ], ]=^n without its
/// last ] before } ) or ,. A long bracket of level >= 1 opened first makes it ambiguous: none.
pub fn long_slip(s: []const u8, body: usize, n: usize) ?Span {
    var i = body;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '[' => if (long_open(s, i)) |open| {
                if (open.level >= 1) return null;
            },
            ']' => {
                var j = i + 1;
                while (j < s.len and s[j] == '=') j += 1;
                const k = j - i - 1;
                if (k >= 1 and j < s.len and s[j] == ']' and k != n) return .{
                    .start = i,
                    .end = j + 1,
                };
                if (k >= 1 and k == n and j < s.len and
                    (s[j] == '}' or s[j] == ')' or s[j] == ',')) return .{ .start = i, .end = j };
                if (k >= 1) i = j - 1;
            },
            '=' => {
                if (n < 1 or (i > body and (s[i - 1] == '=' or s[i - 1] == ']'))) continue;
                var j = i;
                while (j < s.len and s[j] == '=') j += 1;
                if (j - i == n and j < s.len and s[j] == ']') return .{ .start = i, .end = j + 1 };
                i = j - 1;
            },
            else => {},
        }
    }
    return null;
}

/// The hint for an unfinished long string: the line and the closer to write; "": none found.
pub fn long_hint(arena: Allocator, code: []const u8) Allocator.Error![]const u8 {
    const open = try long_unfinished(arena, code) orelse return "";
    if (open.comment) return "";
    const eq = try equals(arena, open.level);
    if (long_slip(code, open.body, open.level)) |slip| {
        return arena.print(
            "line {d}: {s} does not close the [{s}[ string of line {d}: close it with ]{s}] " ++
                "(the same number of = on both sides).",
            .{
                line_at(code, slip.start),
                code[slip.start..slip.end],
                eq,
                line_at(code, open.open),
                eq,
            },
        );
    }
    return arena.print(
        "line {d} opens a [{s}[ long string that no ]{s}] closes, so the code ends inside it: " ++
            "end its text with ]{s}] (if the text holds ]{s}], use one more = on both sides).",
        .{ line_at(code, open.open), eq, eq, eq, eq },
    );
}

/// The files a script's shell commands write their output to (> f, >> f, &> f), quoted and
/// joined with " or "; "": none.
fn redirect_paths(arena: Allocator, code: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: u32 = 0;
    var i: usize = 0;
    while (i < code.len and n < REDIRECTS_NAMED) : (i += 1) {
        // -> in a comment is no redirect
        if (code[i] != '>' or (i > 0 and code[i - 1] == '-')) continue;
        var j = i + 1;
        if (j < code.len and code[j] == '>') j += 1;
        // 2>&1
        if (j < code.len and code[j] == '&') continue;
        while (j < code.len and code[j] == ' ') j += 1;
        var k = j;
        while (k < code.len and std.mem.findScalar(u8, " \t\n;|&)'\"]", code[k]) == null) k += 1;
        const path = code[j..k];
        if (path.len == 0 or std.mem.eql(u8, path, "/dev/null")) continue;
        if (!has(path, "/") and !has(path, ".")) continue;
        if (!(path[0] == '/' or path[0] == '.' or path[0] == '$' or
            std.ascii.isAlphabetic(path[0]))) continue;
        const quoted = try arena.print("\"{s}\"", .{path});
        if (has(out.items, quoted)) continue;
        if (n > 0) try out.appendSlice(arena, " or ");
        try out.appendSlice(arena, quoted);
        n += 1;
    }
    return out.items;
}

/// The longest script line an excerpt quotes, in bytes.
pub const EXCERPT_LINE_MAX: usize = 160;

/// The lines an error names: the line a { or ( opens at (`open`, 0: none), then the error's own
/// line marked with ">", as "\n> %4d | text". "" when the script has no such line.
pub fn error_excerpt(
    arena: Allocator,
    code: []const u8,
    open: u32,
    line: u32,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, code, '\n');
    var k: u32 = 1;
    while (it.next()) |raw| : (k += 1) {
        const text = std.mem.trimEnd(u8, raw, "\r");
        if (k == open and open != line) try quote(&out, arena, "  ", k, text);
        if (k == line) {
            try quote(&out, arena, "> ", k, text);
            break;
        }
    }
    return out.items;
}

fn quote(
    out: *std.ArrayList(u8),
    arena: Allocator,
    mark: []const u8,
    n: u32,
    text: []const u8,
) Allocator.Error!void {
    if (text.len <= EXCERPT_LINE_MAX) return out.print(
        arena,
        "\n{s}{d:>4} | {s}",
        .{ mark, n, text },
    );
    assert(text.len > EXCERPT_LINE_MAX);
    var cut: usize = EXCERPT_LINE_MAX;
    // not inside a UTF-8 sequence
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    try out.print(arena, "\n{s}{d:>4} | {s}…", .{ mark, n, text[0..cut] });
}

/// What used the time of a run that timed out.
pub const TimeoutKind = enum {
    /// The script's own Lua ran out of time: a loop or a filter over too much data.
    compute_lua,
    /// A tool, bash or MCP call the script waited on ran past the deadline.
    tool_hop,
    /// The run used all its time, the time the calls added to it included.
    wall_clock,
};

/// The facts of a run that timed out.
pub const TimeoutFacts = struct {
    /// A call ended after the run's deadline had passed.
    hop_overran: bool,
    /// The calls' own time or untimed calls moved the deadline past the script's limit.
    deadline_moved: bool,
};

pub fn timeout_kind(facts: TimeoutFacts) TimeoutKind {
    if (facts.hop_overran) return .tool_hop;
    if (facts.deadline_moved) return .wall_clock;
    return .compute_lua;
}

/// The `Error:` and `Next step:` lines of a run that timed out after `limit_s` seconds.
pub fn timeout_advice(
    arena: Allocator,
    kind: TimeoutKind,
    limit_s: u32,
) Allocator.Error![]const u8 {
    return switch (kind) {
        .compute_lua => std.fmt.allocPrint(arena, "Error: the script's own Lua used the " ++
            "{d} s limit (compute_lua).\nNext step: narrow the loop or filter in Lua: fewer " ++
            "items (pick(r, {{...}}, 50)), an early break, or a narrower path or pattern in " ++
            "the call.", .{limit_s}),
        .tool_hop => std.fmt.allocPrint(arena, "Error: a call the script waited on ran past " ++
            "the {d} s limit (tool_hop).\nNext step: give that call its own time " ++
            "(timeout=N or seconds=N, up to 1 h), or start it with background=true and " ++
            "wait_for{{...}} its log in a later call.", .{limit_s}),
        .wall_clock => std.fmt.allocPrint(arena, "Error: the run used all its time, the " ++
            "{d} s limit and the time its calls added (wall_clock).\nNext step: split the " ++
            "work into more codemode calls, or run the long step with background=true and " ++
            "wait_for{{...}}.", .{limit_s}),
    };
}

/// Formats a Lua syntax error into an actionable `Error:` + `Next step:` block.
pub fn syntax_error_prompt(
    arena: Allocator,
    message: []const u8,
    hint_text: []const u8,
) Allocator.Error![]const u8 {
    const first_nl = std.mem.findScalar(u8, message, '\n') orelse message.len;
    const headline = std.mem.trim(u8, message[0..first_nl], " \t\r");
    const step = if (hint_text.len > 0)
        hint_text
    else
        "fix the syntax at the marked line (check matching ()/{}/[=[...]=], Lua keywords " ++
            "then/do/end/not/~=/and/or, and quote reserved table keys as [\"key\"] = val), " ++
            "then retry.";
    return std.fmt.allocPrint(
        arena,
        "Error: Lua syntax error (no code ran): {s}\nNext step: {s}",
        .{ headline, step },
    );
}

/// Read-only shell wrappers in `tools.bash{command=...}` that native helpers cover directly.
pub const BashWrapper = enum {
    cat,
    head,
    tail,
    sed,
    ls,
    du,
    wc,
    stat,
    df,
    find,
    grep,
    jq,
    sqlite3,
    git_status,
    git_diff,
    git_log,
    git_show,
    git_blame,
    git_rev_parse,
    git_branch,
    git_tag,
    git_stash,
    git_add,
    git_commit,
    git_merge,
    git_cherry_pick,
    git_rebase,
    git_switch,
    git_restore,
    git_reset,
    git_fetch,
    git_pull,
    git_push,
    git_rm,
    git_mv,
    git_worktree,
};

pub const BashNudge = struct {
    kind: BashWrapper,
    text: []const u8,
};

const BASH_PARTS_MAX: usize = 256;
const BASH_WORDS_MAX: usize = 64;

const ShellBin = enum {
    cat,
    head,
    tail,
    sed,
    ls,
    du,
    wc,
    stat,
    df,
    find,
    fd,
    rg,
    grep,
    jq,
    sqlite3,
    git,
};

const SHELL_BINS = std.StaticStringMap(ShellBin).initComptime(.{
    .{ "cat", .cat },
    .{ "head", .head },
    .{ "tail", .tail },
    .{ "sed", .sed },
    .{ "ls", .ls },
    .{ "du", .du },
    .{ "wc", .wc },
    .{ "stat", .stat },
    .{ "df", .df },
    .{ "find", .find },
    .{ "fd", .fd },
    .{ "rg", .rg },
    .{ "grep", .grep },
    .{ "jq", .jq },
    .{ "sqlite3", .sqlite3 },
    .{ "git", .git },
});

const ShellPrefix = enum { env, command, time };

const SHELL_PREFIXES = std.StaticStringMap(ShellPrefix).initComptime(.{
    .{ "env", .env },
    .{ "command", .command },
    .{ "time", .time },
});

const GitSubcmd = enum {
    status,
    diff,
    log,
    show,
    blame,
    rev_parse,
    branch,
    tag,
    stash,
    add,
    commit,
    merge,
    cherry_pick,
    rebase,
    @"switch",
    checkout,
    restore,
    reset,
    fetch,
    pull,
    push,
    rm,
    mv,
    worktree,
};

const GIT_SUBCMDS = std.StaticStringMap(GitSubcmd).initComptime(.{
    .{ "status", .status },
    .{ "diff", .diff },
    .{ "log", .log },
    .{ "show", .show },
    .{ "blame", .blame },
    .{ "rev-parse", .rev_parse },
    .{ "branch", .branch },
    .{ "tag", .tag },
    .{ "stash", .stash },
    .{ "add", .add },
    .{ "commit", .commit },
    .{ "merge", .merge },
    .{ "cherry-pick", .cherry_pick },
    .{ "rebase", .rebase },
    .{ "switch", .@"switch" },
    .{ "checkout", .checkout },
    .{ "restore", .restore },
    .{ "reset", .reset },
    .{ "fetch", .fetch },
    .{ "pull", .pull },
    .{ "push", .push },
    .{ "rm", .rm },
    .{ "mv", .mv },
    .{ "worktree", .worktree },
});

const GitGlobalOpt = enum { value, flag };

const GIT_GLOBAL_OPTS = std.StaticStringMap(GitGlobalOpt).initComptime(.{
    .{ "-C", .value },
    .{ "-c", .value },
    .{ "--git-dir", .value },
    .{ "--work-tree", .value },
    .{ "--namespace", .value },
    .{ "--super-prefix", .value },
    .{ "--attr-source", .value },
    .{ "-p", .flag },
    .{ "--paginate", .flag },
    .{ "-P", .flag },
    .{ "--no-pager", .flag },
    .{ "--bare", .flag },
    .{ "--no-optional-locks", .flag },
    .{ "--no-advice", .flag },
});

const BashSegEnd = struct { end: usize, width: usize };

fn bash_seg_end(command: []const u8, start: usize) BashSegEnd {
    assert(start <= command.len);
    var i = start;
    var single = false;
    var double = false;
    while (i < command.len) : (i += 1) {
        const c = command[i];
        if (single) {
            if (c == '\'') single = false;
            continue;
        }
        if (double) {
            if (c == '\\' and i + 1 < command.len) {
                i += 1;
                continue;
            }
            if (c == '"') double = false;
            continue;
        }
        if (c == '\\' and i + 1 < command.len) {
            i += 1;
            continue;
        }
        if (c == '\'') {
            single = true;
            continue;
        }
        if (c == '"') {
            double = true;
            continue;
        }
        const next_same = i + 1 < command.len and command[i + 1] == c;
        switch (c) {
            ';', '\n' => return .{ .end = i, .width = 1 },
            '|' => return .{ .end = i, .width = if (next_same) 2 else 1 },
            '&' => if (next_same) return .{ .end = i, .width = 2 },
            else => {},
        }
    }
    return .{ .end = command.len, .width = 0 };
}

fn bash_words(arena: Allocator, segment: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < segment.len and out.items.len < BASH_WORDS_MAX) {
        while (i < segment.len and std.ascii.isWhitespace(segment[i])) : (i += 1) {}
        if (i >= segment.len) break;
        if (segment[i] == '#') break;
        var word: std.ArrayList(u8) = .empty;
        while (i < segment.len) {
            const c = segment[i];
            if (std.ascii.isWhitespace(c)) break;
            if (c == '\'') {
                i += 1;
                while (i < segment.len and segment[i] != '\'') : (i += 1) {
                    try word.append(arena, segment[i]);
                }
                if (i < segment.len) i += 1;
            } else if (c == '"') {
                i += 1;
                while (i < segment.len and segment[i] != '"') : (i += 1) {
                    if (segment[i] == '\\' and i + 1 < segment.len) i += 1;
                    try word.append(arena, segment[i]);
                }
                if (i < segment.len) i += 1;
            } else if (c == '\\' and i + 1 < segment.len) {
                i += 1;
                try word.append(arena, segment[i]);
                i += 1;
            } else {
                try word.append(arena, c);
                i += 1;
            }
        }
        try out.append(arena, word.items);
    }
    return out.items;
}

fn is_env_assign(word: []const u8) bool {
    const eq = std.mem.findScalar(u8, word, '=') orelse return false;
    if (eq == 0) return false;
    const first = word[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return false;
    for (word[1..eq]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn has_redirect_token(words: []const []const u8) bool {
    for (words) |w| {
        if (std.mem.startsWith(u8, w, ">") or std.mem.startsWith(u8, w, "<<")) return true;
        if (std.mem.find(u8, w, ">>") != null or std.mem.find(u8, w, "<<") != null) return true;
    }
    return false;
}

fn base_name(word: []const u8) []const u8 {
    if (std.mem.findScalarLast(u8, word, '/')) |slash| return word[slash + 1 ..];
    return word;
}

fn safe_path_arg(word: []const u8) []const u8 {
    if (word.len == 0 or word.len > 120) return "";
    for (word) |c| {
        if (c < 0x20 or c == '$' or c == '`' or c == '\n') return "";
    }
    return word;
}

fn parse_positive_int(text: []const u8) ?u32 {
    const trimmed = std.mem.trimStart(u8, text, "+");
    const n = std.fmt.parseInt(u32, trimmed, 10) catch return null;
    return if (n > 0) n else null;
}

fn nudge_segment(arena: Allocator, segment: []const u8) Allocator.Error!?BashNudge {
    const raw = try bash_words(arena, segment);
    var start: usize = 0;
    while (start < raw.len) {
        const w = raw[start];
        if (is_env_assign(w)) {
            start += 1;
            continue;
        }
        if (SHELL_PREFIXES.has(base_name(w))) {
            start += 1;
            while (start < raw.len and std.mem.startsWith(u8, raw[start], "-")) : (start += 1) {}
            continue;
        }
        break;
    }
    if (start >= raw.len) return null;
    const words = raw[start..];
    const bin = SHELL_BINS.get(base_name(words[0])) orelse return null;
    return switch (bin) {
        .cat => nudge_cat(arena, words),
        .head => nudge_head(arena, words),
        .tail => nudge_tail(arena, words),
        .sed => nudge_sed(arena, words),
        .ls => nudge_ls(arena, words),
        .du => nudge_du(arena, words),
        .wc => nudge_wc(arena, words),
        .stat => nudge_stat(arena, words),
        .df => nudge_df(arena, words),
        .find, .fd => nudge_find(arena, words),
        .rg, .grep => nudge_grep(arena, words),
        .jq => nudge_jq(arena, words),
        .sqlite3 => nudge_sqlite3(arena, words),
        .git => nudge_git(arena, words),
    };
}

fn first_positional(words: []const []const u8, value_flags: []const []const u8) []const u8 {
    var i: usize = 1;
    var after_sep = false;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (!after_sep) {
            if (std.mem.eql(u8, w, "--")) {
                after_sep = true;
                continue;
            }
            if (std.mem.startsWith(u8, w, "-") and w.len > 1) {
                for (value_flags) |vf| {
                    if (std.mem.eql(u8, w, vf)) {
                        i += 1;
                        break;
                    }
                }
                continue;
            }
        }
        if (std.mem.startsWith(u8, w, ">") or std.mem.startsWith(u8, w, "<")) continue;
        return safe_path_arg(w);
    }
    return "";
}

fn nudge_cat(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    if (has_redirect_token(words)) return null;
    const path = first_positional(words, &.{});
    if (path.len == 0) return null;
    return .{
        .kind = .cat,
        .text = try arena.print(
            "hint: avoid cat in bash. Next step: text(read{{path={f}, offset=1, limit=80}})",
            .{std.json.fmt(path, .{})},
        ),
    };
}

fn nudge_head(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    var n: u32 = 10;
    var path: []const u8 = "";
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (std.mem.eql(u8, w, "-n") and i + 1 < words.len) {
            if (parse_positive_int(words[i + 1])) |v| n = v;
            i += 1;
        } else if (std.mem.startsWith(u8, w, "-n") and w.len > 2) {
            if (parse_positive_int(w[2..])) |v| n = v;
        } else if (std.mem.startsWith(u8, w, "-") and w.len > 1) {
            if (parse_positive_int(w[1..])) |v| n = v;
        } else if (path.len == 0) {
            path = safe_path_arg(w);
        }
    }
    if (path.len == 0) return null;
    return .{
        .kind = .head,
        .text = try arena.print(
            "hint: avoid head in bash. Next step: " ++
                "text(read{{path={f}, offset=1, limit={d}}})",
            .{ std.json.fmt(path, .{}), n },
        ),
    };
}

fn nudge_tail(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    var n: u32 = 30;
    var path: []const u8 = "";
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (std.mem.eql(u8, w, "-f") or std.mem.eql(u8, w, "-F") or
            std.mem.eql(u8, w, "--follow")) return null;
        if (std.mem.eql(u8, w, "-n") and i + 1 < words.len) {
            if (parse_positive_int(words[i + 1])) |v| n = v;
            i += 1;
        } else if (std.mem.startsWith(u8, w, "-n") and w.len > 2) {
            if (parse_positive_int(w[2..])) |v| n = v;
        } else if (std.mem.startsWith(u8, w, "-") and w.len > 1) {
            if (parse_positive_int(w[1..])) |v| n = v;
        } else if (path.len == 0) {
            path = safe_path_arg(w);
        }
    }
    if (path.len == 0) return null;
    return .{
        .kind = .tail,
        .text = try arena.print(
            "hint: avoid tail in bash. Next step: text(tail{{path={f}, n={d}}})",
            .{ std.json.fmt(path, .{}), n },
        ),
    };
}

fn nudge_sed(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    var quiet = false;
    var in_place = false;
    var expr: []const u8 = "";
    var path: []const u8 = "";
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (std.mem.eql(u8, w, "-n")) {
            quiet = true;
        } else if (std.mem.eql(u8, w, "-i") or std.mem.startsWith(u8, w, "-i")) {
            in_place = true;
            if (std.mem.eql(u8, w, "-i") and i + 1 < words.len and words[i + 1].len == 0) i += 1;
        } else if ((std.mem.eql(u8, w, "-e") or std.mem.eql(u8, w, "-f")) and i + 1 < words.len) {
            if (expr.len == 0 and std.mem.eql(u8, w, "-e")) expr = words[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, w, "-") and w.len > 1) {
            continue;
        } else if (expr.len == 0) {
            expr = w;
        } else if (path.len == 0) {
            path = safe_path_arg(w);
        }
    }
    if (in_place) {
        const target = if (path.len > 0) path else "src/file.zig";
        return .{
            .kind = .sed,
            .text = try arena.print(
                "hint: avoid sed -i in bash. Next step: edit{{path={f}, " ++
                    "old=[=[...]=], new=[=[...]=]}} or " ++
                    "edit{{glob=..., find=..., with=...}}",
                .{std.json.fmt(target, .{})},
            ),
        };
    }
    if (quiet and expr.len > 1 and std.mem.endsWith(u8, expr, "p") and path.len > 0) {
        const range = expr[0 .. expr.len - 1];
        const comma = std.mem.findScalar(u8, range, ',');
        if (parse_positive_int(range[0 .. comma orelse range.len])) |a| {
            const b = if (comma) |at| (parse_positive_int(range[at + 1 ..]) orelse a) else a;
            if (b >= a) {
                return .{
                    .kind = .sed,
                    .text = try arena.print(
                        "hint: avoid sed in bash. Next step: text(read{{path={f}, " ++
                            "offset={d}, limit={d}}})",
                        .{ std.json.fmt(path, .{}), a, b - a + 1 },
                    ),
                };
            }
        }
    }
    if (path.len == 0) return null;
    return .{
        .kind = .sed,
        .text = try arena.print(
            "hint: avoid sed in bash. Next step: text(read{{path={f}, offset=1, limit=80}})",
            .{std.json.fmt(path, .{})},
        ),
    };
}

fn nudge_ls(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    const path = first_positional(words, &.{ "-I", "--ignore", "-w", "--width" });
    const target = if (path.len > 0) path else ".";
    return .{
        .kind = .ls,
        .text = try arena.print(
            "hint: avoid ls in bash. Next step: text(grep{{path={f}}}) or " ++
                "text(query{{from=\"files\", path={f}}})",
            .{ std.json.fmt(target, .{}), std.json.fmt(target, .{}) },
        ),
    };
}

fn nudge_du(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    const path = first_positional(words, &.{ "-d", "--max-depth", "--exclude" });
    const target = if (path.len > 0) path else ".";
    return .{
        .kind = .du,
        .text = try arena.print(
            "hint: avoid du in bash. Next step: text(stat{{path={f}}}.text) or " ++
                "text(query{{from=\"files\", path={f}}})",
            .{ std.json.fmt(target, .{}), std.json.fmt(target, .{}) },
        ),
    };
}

fn nudge_wc(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    var bytes_only = false;
    for (words[1..]) |w| {
        if (std.mem.eql(u8, w, "-c") or std.mem.eql(u8, w, "--bytes")) bytes_only = true;
    }
    const path = first_positional(words, &.{});
    if (path.len == 0) {
        return .{
            .kind = .wc,
            .text = "hint: avoid wc in bash. Next step: " ++
                "text(read({path=\"src/file.zig\", limit=1}, {structured=true}).total)",
        };
    }
    if (bytes_only) {
        return .{
            .kind = .wc,
            .text = try arena.print(
                "hint: avoid wc -c in bash. Next step: text(stat{{path={f}}}.size)",
                .{std.json.fmt(path, .{})},
            ),
        };
    }
    return .{
        .kind = .wc,
        .text = try arena.print(
            "hint: avoid wc in bash. Next step: " ++
                "text(read({{path={f}, limit=1}}, {{structured=true}}).total)",
            .{std.json.fmt(path, .{})},
        ),
    };
}

fn nudge_stat(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    const path = first_positional(words, &.{ "-f", "-c", "--format", "--printf" });
    const target = if (path.len > 0) path else "src/file.zig";
    return .{
        .kind = .stat,
        .text = try arena.print(
            "hint: avoid stat in bash. Next step: text(stat{{path={f}}}.text)",
            .{std.json.fmt(target, .{})},
        ),
    };
}

fn nudge_df(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    const path = first_positional(words, &.{ "-t", "-x", "-B", "--output" });
    if (path.len > 0) {
        return .{
            .kind = .df,
            .text = try arena.print(
                "hint: avoid df in bash. Next step: text(disk_free{{path={f}}}.text)",
                .{std.json.fmt(path, .{})},
            ),
        };
    }
    return .{
        .kind = .df,
        .text = "hint: avoid df in bash. Next step: text(disk_free{}.text)",
    };
}

fn nudge_find(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    const path = first_positional(words, &.{ "-name", "-iname", "-type", "-maxdepth", "-e" });
    const target = if (path.len > 0) path else ".";
    return .{
        .kind = .find,
        .text = try arena.print(
            "hint: avoid find/fd in bash. Next step: " ++
                "text(query{{from=\"files\", path={f}, glob=\"*.zig\"}})",
            .{std.json.fmt(target, .{})},
        ),
    };
}

fn nudge_grep(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    var pattern: []const u8 = "";
    var path: []const u8 = "";
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if ((std.mem.eql(u8, w, "-e") or std.mem.eql(u8, w, "-g") or
            std.mem.eql(u8, w, "--glob") or std.mem.eql(u8, w, "-t") or
            std.mem.eql(u8, w, "-m") or std.mem.eql(u8, w, "-C") or
            std.mem.eql(u8, w, "-A") or std.mem.eql(u8, w, "-B")) and i + 1 < words.len)
        {
            if (std.mem.eql(u8, w, "-e") and pattern.len == 0) {
                pattern = safe_path_arg(words[i + 1]);
            }
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, w, "-") and w.len > 1) continue;
        if (pattern.len == 0) {
            pattern = safe_path_arg(w);
        } else if (path.len == 0) {
            path = safe_path_arg(w);
        }
    }
    const pat = if (pattern.len > 0) pattern else "PATTERN";
    const dir = if (path.len > 0) path else ".";
    return .{
        .kind = .grep,
        .text = try arena.print(
            "hint: avoid grep/rg in bash. Next step: " ++
                "text(grep{{pattern={f}, path={f}}})",
            .{ std.json.fmt(pat, .{}), std.json.fmt(dir, .{}) },
        ),
    };
}

fn nudge_jq(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    var filter_seen = false;
    var path: []const u8 = "";
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if ((std.mem.eql(u8, w, "--arg") or std.mem.eql(u8, w, "--argjson")) and
            i + 2 < words.len)
        {
            i += 2;
            continue;
        }
        if (std.mem.eql(u8, w, "-f") and i + 1 < words.len) {
            filter_seen = true;
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, w, "-") and w.len > 1) continue;
        if (!filter_seen) {
            filter_seen = true;
        } else if (path.len == 0) {
            path = safe_path_arg(w);
        }
    }
    const target = if (path.len > 0) path else "config.json";
    return .{
        .kind = .jq,
        .text = try arena.print(
            "hint: avoid jq in bash. Next step: text(query{{from=\"json\", path={f}}}) or " ++
                "read_json({f})",
            .{ std.json.fmt(target, .{}), std.json.fmt(target, .{}) },
        ),
    };
}

fn nudge_sqlite3(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    const db_path = first_positional(words, &.{ "-cmd", "-separator", "-newline", ".mode" });
    const target = if (db_path.len > 0) db_path else "app.db";
    return .{
        .kind = .sqlite3,
        .text = try arena.print(
            "hint: avoid sqlite3 in bash. Next step: text(query{{db={f}, from=\"...\"}}) or " ++
                "text(db{{path={f}, sql=\"...\"}})",
            .{ std.json.fmt(target, .{}), std.json.fmt(target, .{}) },
        ),
    };
}

fn nudge_git(arena: Allocator, words: []const []const u8) Allocator.Error!?BashNudge {
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (GIT_GLOBAL_OPTS.get(w)) |opt| {
            if (opt == .value and i + 1 < words.len) i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, w, "--git-dir=") or
            std.mem.startsWith(u8, w, "--work-tree=") or
            (std.mem.startsWith(u8, w, "-C") and w.len > 2)) continue;
        break;
    }
    if (i >= words.len) return null;
    const sub = GIT_SUBCMDS.get(words[i]) orelse return null;
    const rest = words[i + 1 ..];
    return switch (sub) {
        .status => .{
            .kind = .git_status,
            .text = "hint: avoid git status in bash. Next step: text(query{from=\"status\"})",
        },
        .diff => blk: {
            var is_staged = false;
            for (rest) |arg| {
                if (std.mem.eql(u8, arg, "--")) break;
                if (std.mem.eql(u8, arg, "--cached") or std.mem.eql(u8, arg, "--staged")) {
                    is_staged = true;
                    break;
                }
            }
            if (is_staged) {
                break :blk .{
                    .kind = .git_diff,
                    .text = "hint: avoid git diff --cached in bash. Next step: " ++
                        "text(git{staged=true, hunks=true}) or " ++
                        "text(query{from=\"diff\", staged=true})",
                };
            }
            break :blk .{
                .kind = .git_diff,
                .text = "hint: avoid git diff in bash. Next step: " ++
                    "text(query{from=\"diff\", base=\"HEAD\"}) or text(git{hunks=true})",
            };
        },
        .log => .{
            .kind = .git_log,
            .text = "hint: avoid git log in bash. Next step: " ++
                "text(query{from=\"commits\", limit=20})",
        },
        .show => blk: {
            var spec: []const u8 = "";
            for (rest) |arg| {
                if (std.mem.startsWith(u8, arg, "-")) continue;
                spec = safe_path_arg(arg);
                break;
            }
            if (spec.len > 0 and std.mem.findScalar(u8, spec, ':') != null) {
                break :blk .{
                    .kind = .git_show,
                    .text = try arena.print(
                        "hint: avoid git show in bash. Next step: text(git{{show={f}}})",
                        .{std.json.fmt(spec, .{})},
                    ),
                };
            }
            const rev = if (spec.len > 0) spec else "HEAD";
            break :blk .{
                .kind = .git_show,
                .text = try arena.print(
                    "hint: avoid git show in bash. Next step: " ++
                        "text(query{{from=\"commits\", rev={f}}}) or text(git{{rev={f}}})",
                    .{ std.json.fmt(rev, .{}), std.json.fmt(rev, .{}) },
                ),
            };
        },
        .blame => blk: {
            var path: []const u8 = "";
            var k: usize = 0;
            while (k < rest.len) : (k += 1) {
                const arg = rest[k];
                if (std.mem.eql(u8, arg, "-L") and k + 1 < rest.len) {
                    k += 1;
                    continue;
                }
                if (std.mem.startsWith(u8, arg, "-")) continue;
                path = safe_path_arg(arg);
                break;
            }
            const target = if (path.len > 0) path else "src/file.zig";
            break :blk .{
                .kind = .git_blame,
                .text = try arena.print(
                    "hint: avoid git blame in bash. Next step: " ++
                        "text(query{{from=\"blame\", path={f}}})",
                    .{std.json.fmt(target, .{})},
                ),
            };
        },
        .rev_parse => .{
            .kind = .git_rev_parse,
            .text = "hint: avoid git rev-parse in bash. Next step: " ++
                "text(git.rev_parse{ref=\"HEAD\", short=true})",
        },
        .branch => .{
            .kind = .git_branch,
            .text = "hint: avoid git branch in bash. Next step: " ++
                "text(git.branches{}) or text(git.branch{action=\"create\", name=\"...\"})",
        },
        .tag => .{
            .kind = .git_tag,
            .text = "hint: avoid git tag in bash. Next step: " ++
                "text(git.tags{}) or text(git.tag{action=\"create\", name=\"v1.0.0\"})",
        },
        .stash => .{
            .kind = .git_stash,
            .text = "hint: avoid git stash in bash. Next step: " ++
                "text(git.stashes{}) or text(git.stash{action=\"push\", message=\"wip\"})",
        },
        .add => .{
            .kind = .git_add,
            .text = "hint: avoid git add in bash. Next step: " ++
                "text(git.add{paths={\"...\"}}) or text(git.add{all=true})",
        },
        .commit => .{
            .kind = .git_commit,
            .text = "hint: avoid git commit in bash. Next step: " ++
                "text(git.commit{message=\"...\"})",
        },
        .merge => .{
            .kind = .git_merge,
            .text = "hint: avoid git merge in bash. Next step: text(git.merge{ref=\"main\"})",
        },
        .cherry_pick => .{
            .kind = .git_cherry_pick,
            .text = "hint: avoid git cherry-pick in bash. Next step: " ++
                "text(git.cherry_pick{rev=\"SHA\"})",
        },
        .rebase => .{
            .kind = .git_rebase,
            .text = "hint: avoid git rebase in bash. Next step: text(git.rebase{onto=\"main\"})",
        },
        .@"switch", .checkout => .{
            .kind = .git_switch,
            .text = "hint: avoid git switch/checkout in bash. Next step: " ++
                "text(git.switch{branch=\"...\"}) or text(git.restore{paths={\"...\"}})",
        },
        .restore => .{
            .kind = .git_restore,
            .text = "hint: avoid git restore in bash. Next step: " ++
                "text(git.restore{paths={\"...\"}})",
        },
        .reset => .{
            .kind = .git_reset,
            .text = "hint: avoid git reset in bash. Next step: " ++
                "text(git.reset{mode=\"mixed\", ref=\"HEAD\"})",
        },
        .fetch => .{
            .kind = .git_fetch,
            .text = "hint: avoid git fetch in bash. Next step: text(git.fetch{remote=\"origin\"})",
        },
        .pull => .{
            .kind = .git_pull,
            .text = "hint: avoid git pull in bash. Next step: " ++
                "text(git.pull{remote=\"origin\", ff_only=true})",
        },
        .push => .{
            .kind = .git_push,
            .text = "hint: avoid git push in bash. Next step: text(git.push{remote=\"origin\"})",
        },
        .rm => .{
            .kind = .git_rm,
            .text = "hint: avoid git rm in bash. Next step: text(git.rm{paths={\"...\"}})",
        },
        .mv => .{
            .kind = .git_mv,
            .text = "hint: avoid git mv in bash. Next step: " ++
                "text(git.mv{source=\"a\", destination=\"b\"})",
        },
        .worktree => .{
            .kind = .git_worktree,
            .text = "hint: avoid manual git worktree in bash. Next step: " ++
                "subagent.code{task=..., accept={\"<check>\"}}",
        },
    };
}

/// Returns a concise `hint: ... Next step: <Lua>` replacement when `command` wraps a
/// read-only file, directory, disk, sqlite, or git query in `tools.bash{command=...}`.
pub fn bash_wrapper_nudge(arena: Allocator, command: []const u8) Allocator.Error!?BashNudge {
    var start: usize = 0;
    var parts: usize = 0;
    while (parts < BASH_PARTS_MAX and start < command.len) : (parts += 1) {
        const seg = bash_seg_end(command, start);
        if (try nudge_segment(arena, command[start..seg.end])) |nudge| return nudge;
        if (seg.width == 0) break;
        start = seg.end + seg.width;
    }
    return null;
}

const testing = std.testing;

fn hint(arena: Allocator, code: []const u8, msg: []const u8) ![]const u8 {
    return hint_for(arena, code, msg, &.{ "read", "edit", "bash" });
}

test "codemode hint: a bracket left open names its line and its close" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "the " ++
            "{ that opens at line 1 (edit{) is not closed before the error: close it with " ++
            "} (as in edit{path=p, old=[=[a]=], new=[=[b]=]}).",
        try hint(
            arena,
            "edit{path='a',\nlocal x = 1",
            "[string \"codemode\"]:2: unexpected symbol near 'local'",
        ),
    );
    try testing.expectEqualStrings(
        "the ( that opens at line 1 (text() is not closed before the error: close it with ) (as " ++
            "in edit{path=p, old=[=[a]=], new=[=[b]=]}).",
        try hint(arena, "text(\"a\"", "[string \"codemode\"]:1: ')' expected near <eof>"),
    );
    try testing.expect(
        open_bracket(
            "text(f(x))\nlocal y",
            "[string \"codemode\"]:2: syntax error near 'local'",
        ) == null,
    );
}

test "codemode hint: a field after a call's result and a compound assignment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "line 1: a field of a call's result alone is no statement: put the field inside the " ++
            "call, text(f(x).text), not text(f(x)).text.",
        try hint(arena, "text(f(x)).text", "[string \"codemode\"]:1: syntax error near '.'"),
    );
    try testing.expectEqualStrings(
        "Lua has no +=: write x = x + y.",
        try hint(arena, "x += 1", "[string \"codemode\"]:1: syntax error near '+'"),
    );
}

test "codemode hint: an unknown global names the closest bare globals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "there is no lenn; the closest: text, load, refs. help(\"lenn\") or signature(name) " ++
            "shows a call's fields.",
        try hint(
            arena,
            "text(lenn(\"x\"))",
            "[string \"codemode\"]:1: attempt to call a nil value (global 'lenn')",
        ),
    );
    try testing.expectEqualStrings(
        "read is not bound in this script; call help(\"read\") or signature(\"read\") to " ++
            "inspect available calls.",
        try hint(
            arena,
            "read{}",
            "[string \"codemode\"]:1: attempt to call a nil value (global 'read')",
        ),
    );
    try testing.expectEqualStrings(
        "Lua has no len: #t gives the length of a list or a string.",
        try hint(
            arena,
            "len(t)",
            "[string \"codemode\"]:1: attempt to call a nil value (global 'len')",
        ),
    );
    try testing.expectEqualStrings(
        "there is no tool \"raed\"; the closest is read: signature(\"read\") shows its arguments.",
        try hint(
            arena,
            "tools.raed{}",
            "[string \"codemode\"]:1: attempt to call a nil value (field 'raed')",
        ),
    );
}

test "codemode hint: an unknown global with no near name lists the helpers in a fixed order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "there is no zzqqxxyyww: built-in helpers include text, print, store, load, around, " ++
            "outline, " ++
            "region, refs, where, claim, check, tests, headless, steps, gate, git, git_data, " ++
            "stacks, tail, wait_for, procs, search, decision, me, " ++
            "parent, siblings, db, query, " ++
            "transcript, read_all, read_json, " ++
            "jsonl, lines, replace_all, edit_files, signature, outcome, await, fmt; " ++
            "call help(\"...\") to search all calls.",
        try hint(
            arena,
            "zzqqxxyyww()",
            "[string \"codemode\"]:1: attempt to call a nil value (global 'zzqqxxyyww')",
        ),
    );
}

test "codemode hint: a misspelt built-in names it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "there is no txt; the closest: text, git, fmt. help(\"txt\") or signature(name) " ++
            "shows a call's fields.",
        try hint(
            arena,
            "txt('a')",
            "[string \"codemode\"]:1: attempt to call a nil value (global 'txt')",
        ),
    );
}

test "codemode hint: a failed bash names the exit and the log; a long string closed at the wrong level" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "a non-zero exit is an error: end the command with || true, or use local ok, out = " ++
            "pcall(run, {cmd=...}).",
        try hint(arena, "run{cmd='false'}", "out\n[exit 1 · 2 ms]"),
    );
    try testing.expectEqualStrings(
        "the command sent its output to a file, so the error shows none: read why it failed " ++
            "with tail{path=\"build/x.log\", n=30} (or tail{path=..., match=\"error\"}).",
        try hint(
            arena,
            "tools.bash{command='make > build/x.log 2>&1'}",
            "(no output)\n[exit 2 · 2 ms]",
        ),
    );
    try testing.expectEqualStrings(
        "line 1: ]==] does not close the [=[ string of line 1: close it with ]=] (the same " ++
            "number of = on both sides).",
        try hint(
            arena,
            "x = [=[a]==]",
            "[string \"codemode\"]:1: unfinished long string (starting at line 1) near '<eof>'",
        ),
    );
    try testing.expectEqualStrings(
        "",
        try hint(arena, "x = 1", "[string \"codemode\"]:1: something else"),
    );
}

test "codemode hint: the excerpt quotes the open line, then the error line, cut at a character" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "\n     1 | f{\n>    3 | x",
        try error_excerpt(arena, "f{\na = 1\nx", 1, 3),
    );
    try testing.expectEqualStrings("\n>    1 | f{", try error_excerpt(arena, "f{", 1, 1));
    try testing.expectEqualStrings("", try error_excerpt(arena, "a", 0, 4));
    // "a", then 100 two-byte characters: byte 160 is inside one, the cut keeps 159 bytes.
    var long: [201]u8 = undefined;
    long[0] = 'a';
    for (0..100) |i| @memcpy(long[1 + 2 * i ..][0..2], "é");
    const cut = try error_excerpt(arena, &long, 0, 1);
    try testing.expectEqual("\n>    1 | ".len + EXCERPT_LINE_MAX - 1 + "…".len, cut.len);
    try testing.expect(std.mem.endsWith(u8, cut, "é…"));
}

const KNOWN = [_][]const u8{
    "read",
    "lsp",
};

/// The hint must be `want`, byte for byte.
fn expect_hint(
    code: []const u8,
    msg: []const u8,
    known: []const []const u8,
    want: []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(want, try hint_for(arena_state.allocator(), code, msg, known));
}

test "codemode hint: an unknown git field" {
    try expect_hint(
        "text(git{stat=true})",
        "git: unknown field stat",
        &.{},
        "git{} includes a diff stat; git{staged=true, hunks=true} shows index-only " ++
            "changes; git{hunks=true, paths={\"src/a.c\"}} adds scoped patches. Use " ++
            "rev=\"HEAD\" for one commit or range=\"A..B\" for a range. stat/diff/patch are " ++
            "not fields; help(\"git\") or signature(\"git\") lists all fields and typed verbs.",
    );
}

test "codemode hint: one ref for a range, or show with log" {
    const want =
        \\git{paths={"src/a.c"}, hunks=true} is the uncommitted change against HEAD; rev="HEAD" is one commit; range="A..B" takes two refs; log=N is its own call (git{log=3}); show="REV:PATH" reads a file at a commit.
    ;
    try expect_hint("text(git{range=\"HEAD\"})", "range \"HEAD\": give A..B or A...B", &.{}, want);
    try expect_hint(
        "text(git{log={max=1},show=\":a\"})",
        "git: show takes only from=, symbols= and dir= (got log)",
        &.{},
        want,
    );
}

test "codemode hint: a plan field that is not supported" {
    try expect_hint("plan{title='a', steps={{description='x'}}}", "plan.steps[1]: description " ++
        "is not a supported field", &.{}, "signature(\"plan\") lists action-specific fields. " ++
        "A create step is {title=\"...\" (required), summary?=\"...\", " ++
        "accept?={\"...\"} (a list)}, not " ++
        "description/acceptance/check/verify; updating step=N uses brief, not summary. " ++
        "No owner field: use who where supported. Entries do not close steps; the host " ++
        "closes a step from the child's typed done{} result.");
}

test "codemode hint: .lines of a text result" {
    try expect_hint(
        "for l in string.lines(r.lines) do end",
        "bad argument #1 to 'lines' (string.lines: a string is required)",
        &.{},
        "a text result's .lines is the string method (for l in r:lines() do); line data takes a " ++
            "plain structured read: read({path=..., offset=N, limit=M}, " ++
            "{structured=true}).lines (with symbol= its items give first and last).",
    );
}

test "codemode hint: ! of other languages" {
    try expect_hint(
        "if !x then end",
        "[string \"codemode\"]:1: unexpected symbol near '!'",
        &.{},
        "Lua has no !: write not x, and a ~= b for a != b.",
    );
}

test "codemode hint: a method without its call" {
    try expect_hint(
        "text(s:trim)",
        "[string \"codemode\"]:1: function arguments expected near ')'",
        &.{},
        "a method takes its call: s:trim(), not s:trim (s.trim is the function, to test that it " ++
            "exists).",
    );
}

test "codemode hint: if with do" {
    try expect_hint(
        "if a do end",
        "[string \"codemode\"]:1: 'then' expected near 'do'",
        &.{},
        "Lua's if takes then: if c then ... end (do goes with while and for).",
    );
}

test "codemode hint: a one-bracket multi-line string" {
    try expect_hint(
        "x = [\nabc\n]",
        "[string \"codemode\"]:1: unexpected symbol near '['",
        &.{},
        "a multi-line string opens with two brackets and closes with the same level: [=[ ... ]=].",
    );
}

test "codemode hint: an invalid long string delimiter" {
    try expect_hint(
        "x = [= a ]=",
        "[string \"codemode\"]:1: invalid long string delimiter near '[='",
        &.{},
        "a long string opens with [, the =s, then [ again: [=[ ... ]=] (not [= ... ]=); its " ++
            "close has the same number of =s.",
    );
}

test "codemode hint: an unfinished long string names its line and closer" {
    try expect_hint(
        "local s = [=[\nabc]==]\n",
        "[string \"codemode\"]:3: unfinished long string (starting at line 1) near '<eof>'",
        &.{},
        "line 2: ]==] does not close the [=[ string of line 1: close it with ]=] (the same " ++
            "number of = on both sides).",
    );
    try expect_hint(
        "local s = [==[\nabc\n",
        "[string \"codemode\"]:3: unfinished long string (starting at line 1) near '<eof>'",
        &.{},
        "line 1 opens a [==[ long string that no ]==] closes, so the code ends inside it: end " ++
            "its text with ]==] (if the text holds ]==], use one more = on both sides).",
    );
}

test "codemode hint: a pattern that ends in ] meets the first ]]" {
    try expect_hint(
        "x = s:find([[a]]])",
        "[string \"codemode\"]:1: ')' expected near ']'",
        &.{},
        "line 1: [[...]] ends at the first ]]. If the final ] belongs to the pattern, use " ++
            "[=[...]=] so it stays inside the string.",
    );
}

test "codemode hint: a long string closed early by its own bracket" {
    try expect_hint(
        "t = {a=[[x]] b=1}",
        "[string \"codemode\"]:1: '}' expected near 'b'",
        &.{},
        "a long string ends at the first closing bracket of its own level (]]), so text that " ++
            "holds that bracket needs a higher level, one more = on both sides: [=[ ... ]=]. " ++
            "Check the commas between table fields too.",
    );
}

test "codemode hint: a line that closes its long string more often than it opens one" {
    try expect_hint(
        "x = [[%]]+)]]",
        "[string \"codemode\"]:1: unexpected symbol near ']'",
        &.{},
        "line 1: the long string ends at its first ]], which its own text holds: use [=[ ... ]=].",
    );
}

test "codemode hint: one local for several names" {
    try expect_hint(
        "local a = 1, b = 2",
        "[string \"codemode\"]:1: unexpected symbol near '='",
        &.{},
        "line 1: one local takes the names, then the values: local a, b = x, y (or one local " ++
            "per line).",
    );
}

test "codemode hint: a join alone" {
    try expect_hint(
        "text(a) .. \"b\"",
        "[string \"codemode\"]:1: unexpected symbol near '..'",
        &.{},
        "a join alone is no statement: put the whole expression in the call, text(a .. b), or " ++
            "in a local, local s = a .. b.",
    );
}

test "codemode hint: one ) too many" {
    try expect_hint(
        "text(f(x)))",
        "[string \"codemode\"]:1: unexpected symbol near ')'",
        &.{},
        "line 1 has 1 ')' more than '(': drop the extra ')' (each call closes once).",
    );
}

test "codemode hint: JSON of a list with named keys" {
    try expect_hint(
        "store('k', {1, a = 2})",
        "json.encode: object keys must be strings",
        &.{},
        "a table for JSON (json.encode, store, tool arguments) is a list {a, b} or named keys " ++
            "{k = v}, not both: put the list under a name ({items = {a, b}, k = v}) or make " ++
            "number keys text (t[tostring(n)]).",
    );
}

test "codemode hint: a sparse JSON list" {
    try expect_hint(
        "store('k', {[3] = 1})",
        "store: sparse JSON array",
        &.{},
        "a list for JSON has no holes (no nil between t[1] and t[#t]): fill it in order, or use " ++
            "text keys (t[tostring(i)]) for keys such as t[i + 10].",
    );
}

test "codemode hint: an index of string.lines" {
    try expect_hint(
        "local it = string.lines(s)\ntext(it[1])",
        "[string \"codemode\"]:2: attempt to index a function value (local 'it')",
        &.{},
        "string.lines(s) is an iterator, not a table, so it cannot be indexed. First line: " ++
            "local root; for l in string.lines(r) do root = l; break end.",
    );
}

test "codemode hint: the length of an iterator" {
    try expect_hint(
        "",
        "[string \"codemode\"]:3: attempt to get length of a function value (local 'rows')",
        &.{},
        "jsonl, lines, string.lines and gmatch return an iterator (a function), not a table: " ++
            "collect it first (local t = {}; for v in jsonl(p) do t[#t + 1] = v end), then #t " ++
            "and t[i] work.",
    );
}

test "codemode hint: the tool call limit" {
    try expect_hint(
        "for _,f in ipairs(files) do read_all(f) end",
        "tool call limit (65536)",
        &.{},
        "a script has a tool call limit: do many files in one call (grep{} over a folder, " ++
            "edit{find=..., with=..., glob=...}, one run{} with a loop), or split " ++
            "the list over scripts with store(key, value) and load(key).",
    );
}

test "codemode hint: a return before more statements" {
    try expect_hint(
        "return x\ntext(y)",
        "[string \"codemode\"]:2: '<eof>' expected near 'text'",
        &.{},
        "return must be the last statement of its block: emit a value with text(v) and go on, " ++
            "or move the return to the end of the script.",
    );
}

test "codemode hint: code pasted into a quoted string" {
    try expect_hint(
        "x = \"a\\nb",
        "[string \"codemode\"]:1: unfinished string near '\"a\\nb'",
        &.{},
        "text that holds quotes, backslashes or several lines (code for old, new or " ++
            "content) goes in long brackets, not in quotes: new=[=[...]=] keeps it as it " ++
            "is, with real line breaks and no escapes.",
    );
}

test "codemode hint: an unquoted format string in the shell" {
    try expect_hint(
        "tools.bash{command='git log --format=%h|%s'}",
        "[exit 127 · 3 ms]\nsh: %s: command not found",
        &.{},
        "the shell split an unquoted format string: quote it, as in --format='%h %s' (| ; & and " ++
            "spaces end a word).",
    );
}

test "codemode hint: a script call written as a shell command" {
    try expect_hint(
        "run{cmd='msg'}",
        "[exit 127 · 2 ms]\nsh: msg: command not found",
        &.{},
        "msg is a script call, not a shell command: write it in Lua (msg{...}).",
    );
}

test "codemode hint: the facts line of bash text read as a path" {
    try expect_hint(
        "for l in string.lines(run{cmd=\"ls\"}) do read_all(l) end",
        "[string \"codemode\"]:40: read_all([exit 0 · 15 ms]): cannot read /tmp/w/[exit 0 · " ++
            "15 ms]: Not_Exist",
        &.{},
        "that path is the \"[exit 0 · N ms]\" line that ends run{}/bash{} text: list " ++
            "files with grep{path=\"dir\", glob=\"*.ext\"} or skip lines that start " ++
            "with \"[exit\".",
    );
}

test "codemode hint: io, os and require" {
    const want = "io, os and require do not exist: use read{}, write{} or run{}.";
    inline for (.{ "io", "os", "require" }) |name| {
        try expect_hint("", "attempt to index a nil value (global '" ++ name ++ "')", &.{}, want);
    }
    try expect_hint("x = io.open('a')", "a: No such file or directory", &.{}, "");
}

test "codemode hint: lines or items of a text result" {
    try expect_hint(
        "text(read{path='a'}.lines[1])",
        "[string \"codemode\"]:1: attempt to index a function value (field 'lines')",
        &.{},
        "read{} returns text by default; pass {structured=true} as the second " ++
            "argument. Plain read has lines of strings, not {line,text} objects; " ++
            "symbol/outline/region read has items, no top-level lines/text; symbols or " ++
            "kinds+body add item.text. grep{} returns {rows, paths, qid, text}.",
    );
}

test "codemode hint: a misspelt tool names the closest tool or helper" {
    try expect_hint(
        "tools.raed{path='a'}",
        "[string \"codemode\"]:1: attempt to call a nil value (field 'raed')",
        &KNOWN,
        "there is no tool \"raed\"; the closest is read: signature(\"read\") shows its arguments.",
    );
    try expect_hint(
        "tools.replace_al{}",
        "[string \"codemode\"]:1: attempt to call a nil value (field 'replace_al')",
        &KNOWN,
        "there is no tool \"replace_al\"; the closest is replace_all: call " ++
            "replace_all{...} directly.",
    );
    try expect_hint(
        "tools.lsp_references{}",
        "[string \"codemode\"]:1: attempt to call a nil value (field 'lsp_references')",
        &KNOWN,
        "there is no tool \"lsp_references\"; use " ++
            "lsp{action=\"references\", path=\"src/file.odin\", symbol=\"name\"}. " ++
            "Discover the source file first; path must not be a folder.",
    );
    try expect_hint(
        "tools.zzzzzzzz{}",
        "[string \"codemode\"]:1: attempt to call a nil value (field 'zzzzzzzz')",
        &KNOWN,
        "there is no tool \"zzzzzzzz\": ALL_TOOLS lists the tools, signature(name) shows a " ++
            "call's fields.",
    );
}

test "codemode hint: string functions of other languages" {
    try expect_hint(
        "s:startswith('a')",
        "[string \"codemode\"]:1: attempt to call a nil value (method 'startswith')",
        &KNOWN,
        "Lua has no startswith: s:sub(1, #p) == p, or s:find(p, 1, true) == 1.",
    );
    try expect_hint(
        "string.split(s)",
        "[string \"codemode\"]:1: attempt to call a nil value (field 'split')",
        &KNOWN,
        "Lua has no split: for part in string.gmatch(s, '[^,]+') do ... end, or string.lines(s) " ++
            "for lines.",
    );
}

test "codemode hint: a for-in loop over a table" {
    try expect_hint(
        "for x in list do end",
        "[string \"codemode\"]:1: attempt to call a table value (for iterator 'for iterator')",
        &.{},
        "a for-in loop takes an iterator, not a table: for _, v in ipairs(list) do (a list) or " ++
            "for k, v in pairs(t) do (keys).",
    );
}

test "codemode hint: a field of check's boolean" {
    try expect_hint(
        "local r = check{paths={'a'}}\ntext(r.text)",
        "[string \"codemode\"]:2: attempt to index a boolean value (local 'r')",
        &.{},
        "check{...} returns ok, report, items: local ok, report, items = check{...}; " ++
            "text(report); text(items). report is text, not a table; tests{...} returns one " ++
            "table with ok, text, failures and leaks.",
    );
}

test "codemode hint: two names for string.lines" {
    try expect_hint(
        "for i, l in string.lines(s) do text(l .. 'x') end",
        "[string \"codemode\"]:1: attempt to concatenate a nil value (local 'l')",
        &.{},
        "string.lines(s) gives one value per line: for l in string.lines(s) do ... end (count " ++
            "lines with your own n = n + 1).",
    );
}

test "codemode hint: a boolean joined to text" {
    try expect_hint(
        "local ok = check{paths={'a'}}\ntext('x: ' .. ok)",
        "[string \"codemode\"]:2: attempt to concatenate a boolean value (local 'ok')",
        &.{},
        "a boolean cannot join text: tostring(v) does; a call that returns ok first (local ok, " ++
            "out = check{...}, pcall) gives the text second.",
    );
}

fn global_msg(comptime name: []const u8) []const u8 {
    return "[string \"codemode\"]:1: attempt to call a nil value (global '" ++ name ++ "')";
}

test "codemode hint: an unknown global of other languages" {
    try expect_hint(
        "append(t, 1)",
        global_msg("append"),
        &KNOWN,
        "Lua has no append: table.insert(t, v) or t[#t + 1] = v.",
    );
    try expect_hint(
        "push(t, 1)",
        global_msg("push"),
        &KNOWN,
        "Lua has no append: table.insert(t, v) or t[#t + 1] = v.",
    );
    try expect_hint(
        "len(t)",
        global_msg("len"),
        &KNOWN,
        "Lua has no len: #t gives the length of a list or a string.",
    );
    try expect_hint(
        "join(t, ',')",
        global_msg("join"),
        &KNOWN,
        "Lua has no join: table.concat(list, sep).",
    );
    try expect_hint(
        "split(s)",
        global_msg("split"),
        &KNOWN,
        "Lua has no split: for part in string.gmatch(s, '[^,]+') do ... end, or string.lines(s) " ++
            "for lines.",
    );
}

test "codemode hint: an unknown global names at most 3 near names, helpers before tools at each distance" {
    const known = [_][]const u8{
        "tail3",
        "tail4",
        "tail22x",
    };
    // Distance 1: the helper tail, then the tools; the third name ends the list.
    try expect_hint(
        "tail2{}",
        global_msg("tail2"),
        &known,
        "there is no tail2; the closest: tail, tail3, tail4. help(\"tail2\") or " ++
            "signature(name) shows a call's fields.",
    );
    // A tool at distance 1 comes before a helper at distance 2.
    try expect_hint(
        "tail22{}",
        global_msg("tail22"),
        &known,
        "there is no tail22; the closest: tail22x, tail, tail3. help(\"tail22\") or " ++
            "signature(name) shows a call's fields.",
    );
}

// reference: src/codemode/lua_test.odin:18
test "reference contract: codemode audit hints" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const limit = try hint_for(
        arena,
        "for _,f in ipairs(files) do read_all(f) end",
        "tool call limit (65536)",
        &.{},
    );
    try testing.expect(std.mem.find(u8, limit, "edit{find=..., with=..., glob=...}") != null);
    try testing.expect(std.mem.find(u8, limit, "store(key, value)") != null);
    for ([_][]const u8{ "dbg", "report" }) |name| {
        const source = try arena.print("{s}(1)", .{name});
        const failure = try arena.print(
            "[string \"codemode\"]:1: attempt to call a nil value (global '{s}')",
            .{name},
        );
        try testing.expect((try hint_for(arena, source, failure, &.{})).len != 0);
    }
    const iterator = try hint_for(
        arena,
        "",
        "[string \"codemode\"]:3: attempt to get length of a function value (local 'rows')",
        &.{},
    );
    const collect = "for v in jsonl(p) do t[#t + 1] = v end";
    try testing.expect(std.mem.find(u8, iterator, collect) != null);
}

const QueryField = enum {
    from,
    db,
    path,
    paths,
    files,
    glob,
    lang,
    where,
    select,
    group,
    agg,
    having,
    order,
    limit,
    offset,
    count,
    format,
    by,
    value,
    slice,
    full,
    with,
    @"continue",
    cursor,
    recall,
    queries,
    id,
    match,
    inside,
    not_inside,
    contains,
    literal,
    captures,
    of,
    project,
    partial,
    rev,
    range,
    base,
    staged,
    window,
    symbol,
    from_line,
    to_line,
    callee,
    tail,
    to,
    pipe,
};

const QUERY_FIELD_NAMES = enum_names(QueryField);

const QueryFieldMistake = enum {
    table,
    entity,
    source,
    filter,
    filters,
    condition,
    conditions,
    fields,
    columns,
    cols,
    sort,
    sort_by,
    order_by,
    orderby,
    dir,
    folder,
    root,
    take,
    top,
    max,
    skip,
    next,
    page,
    group_by,
    groupby,
    aggregate,
    aggs,

    fn canonical(m: QueryFieldMistake) QueryField {
        return switch (m) {
            .table, .entity, .source => .from,
            .filter, .filters, .condition, .conditions => .where,
            .fields, .columns, .cols => .select,
            .sort, .sort_by, .order_by, .orderby => .order,
            .dir, .folder, .root => .path,
            .take, .top, .max => .limit,
            .skip => .offset,
            .next, .page => .@"continue",
            .group_by, .groupby => .group,
            .aggregate, .aggs => .agg,
        };
    }
};

const QUERY_ENTITY_NAMES = [_][]const u8{
    // Repo & AST
    "files",            "symbols",          "calls",         "strings",
    "comments",         "imports",          "refs",          "headings",
    "code_blocks",      "links",            "pairs",         "ast",
    // Structured files
    "json",             "jsonl",            "sections",      "zon",
    "toml",             "csv",              "env",
    // Graph
              "callers",
    // Git
    "commits",          "diff",             "hunks",         "blame",
    "status",           "branches",         "git_coupled",   "git_churn",
    "symbol_history",
    // Observability
      "logs",             "procs",         "diagnostics",
    // Ymir
    "runs",             "events",           "mail",          "messages",
    "settings",         "session_settings", "kv",            "lessons",
    "plans",            "steps",            "criteria",      "entries",
    "decisions",        "plan_runs",        "plan_sessions", "reports",
    "checks",           "projects",         "sessions",      "reviews",
    "created",          "backlog",          "requests",      "commitments",
    "commitment_parts", "strategies",
};

const QueryEntityMistake = enum {
    funcs,
    functions,
    defs,
    definitions,
    types,
    structs,
    grep,
    matches,
    search,
    uses,
    references,
    occurrences,
    git,
    log,
    history,
    git_log,
    churn,
    hotspots,
    coupled,
    coupling,
    deps,
    dependencies,
    config,
    markdown,
    md,
    docs,
    errors,
    diags,
    warnings,
    processes,
    ps,
    tasks,
    subagents,
    agents,

    fn canonical(m: QueryEntityMistake) []const u8 {
        return switch (m) {
            .funcs, .functions, .defs, .definitions, .types, .structs => "symbols",
            .grep, .matches, .search, .uses, .references, .occurrences => "refs",
            .git, .log, .history, .git_log => "commits",
            .churn, .hotspots => "git_churn",
            .coupled, .coupling => "git_coupled",
            .deps, .dependencies => "imports",
            .config => "json",
            .markdown, .md, .docs => "headings",
            .errors, .diags, .warnings => "diagnostics",
            .processes, .ps => "procs",
            .tasks, .subagents, .agents => "runs",
        };
    }
};

const QueryOp = enum {
    eq,
    ne,
    gt,
    lt,
    ge,
    le,
    like,
    in,
    not_in,
    null,
    contains,
    icontains,
    prefix,
    suffix,
    between,
    any,
    not,
};

const QUERY_OP_NAMES = enum_names(QueryOp);

const QueryOpMistake = enum {
    neq,
    not_eq,
    gte,
    lte,
    equals,
    equal,
    nin,
    notin,
    regex,
    re,
    matches,
    substr,
    includes,
    has,
    startswith,
    endswith,
    is_null,
    isnull,
    range,

    fn canonical(m: QueryOpMistake) QueryOp {
        return switch (m) {
            .neq, .not_eq => .ne,
            .gte => .ge,
            .lte => .le,
            .equals, .equal => .eq,
            .nin, .notin => .not_in,
            .regex, .re, .matches => .like,
            .substr, .includes, .has => .contains,
            .startswith => .prefix,
            .endswith => .suffix,
            .is_null, .isnull => .null,
            .range => .between,
        };
    }
};

fn enum_names(comptime E: type) [@typeInfo(E).@"enum".field_names.len][]const u8 {
    const raw = @typeInfo(E).@"enum".field_names;
    var out: [raw.len][]const u8 = undefined;
    for (raw, 0..) |name, i| out[i] = name;
    return out;
}

fn closest_name(bad: []const u8, candidates: []const []const u8) ?[]const u8 {
    if (bad.len == 0 or bad.len > NAME_MAX) return null;
    var best: ?[]const u8 = null;
    var best_dist: usize = NEAR_DISTANCE_MAX + 1;
    for (candidates) |cand| {
        const d = edit_distance(bad, cand);
        if (d == 0) return null;
        if (d < best_dist) {
            best_dist = d;
            best = cand;
        }
    }
    return best;
}

const YmirEntityField = struct {
    col: []const u8,
    entity: []const u8,
};

fn ymir_unknown_entity_field(msg: []const u8) ?YmirEntityField {
    const prefix = "query: unknown field ";
    const at = std.mem.find(u8, msg, prefix) orelse return null;
    const after = std.mem.trimStart(u8, msg[at + prefix.len ..], " \t");
    if (after.len == 0) return null;
    var col: []const u8 = "";
    var rest: []const u8 = "";
    if (after[0] == '\'' or after[0] == '"') {
        const q = after[0];
        const end = std.mem.findScalar(u8, after[1..], q) orelse return null;
        if (end == 0) return null;
        col = after[1 .. 1 + end];
        rest = after[1 + end + 1 ..];
    } else {
        var end: usize = 0;
        while (end < after.len and (std.ascii.isAlphanumeric(after[end]) or
            after[end] == '_' or after[end] == '-' or after[end] == '.')) : (end += 1)
        {}
        if (end == 0) return null;
        col = after[0..end];
        rest = after[end..];
    }
    if (!std.mem.startsWith(u8, rest, " in ")) return null;
    const entity = token_after_any(rest, &.{" in "}) orelse return null;
    return .{ .col = col, .entity = entity };
}

fn has_query_prefix(msg: []const u8) bool {
    return has(msg, "query:") or has(msg, "file_query:") or
        has(msg, "git_query:") or has(msg, "obs_query:") or
        has(msg, "dep_graph:");
}

fn is_ast_query_error(msg: []const u8) bool {
    return has(msg, "unknown node kind") or
        has(msg, "unknown AST node kind") or
        has(msg, "unknown AST field name") or
        has(msg, "unknown AST capture name") or
        has(msg, "AST query syntax error") or
        has(msg, "AST query compile failed") or
        has(msg, "invalid AST query") or
        has(msg, "incompatible tree-sitter language ABI");
}

fn token_after_any(msg: []const u8, markers: []const []const u8) ?[]const u8 {
    for (markers) |marker| {
        const at = std.mem.find(u8, msg, marker) orelse continue;
        var rest = std.mem.trimStart(u8, msg[at + marker.len ..], " \t");
        if (rest.len == 0) continue;
        if (rest[0] == '\'' or rest[0] == '"') {
            const q = rest[0];
            const inner = rest[1..];
            const end = std.mem.findScalar(u8, inner, q) orelse continue;
            if (end > 0) return inner[0..end];
            continue;
        }
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or
            rest[end] == '_' or rest[end] == '-' or rest[end] == '.')) : (end += 1)
        {}
        if (end > 0) return rest[0..end];
    }
    return null;
}

fn query_example_for_field(field: QueryField) []const u8 {
    return switch (field) {
        .from => "query{from=\"symbols\", path=\"src\", limit=20}",
        .where => "query{from=\"runs\", where={state=\"failed\"}, limit=10}",
        .select => "query{from=\"symbols\", path=\"src\", " ++
            "select={\"path\",\"name\",\"line\"}, limit=20}",
        .order => "query{from=\"runs\", order=\"-created\", limit=10}",
        .path, .paths, .files => "query{from=\"files\", path=\"src\", glob=\"*.zig\", limit=20}",
        .limit, .offset => "query{from=\"files\", path=\"src\", limit=20, offset=0}",
        .@"continue", .cursor => "local r = query{from=\"files\", path=\"src\"}; " ++
            "query{continue=r.qid}",
        .group, .agg, .having => "query{from=\"symbols\", path=\"src\", group=\"kind\", " ++
            "agg={n=\"count\"}}",
        .format => "query{from=\"files\", path=\"src\", format=\"table\", limit=20}",
        .to, .pipe => "local s = query{from=\"symbols\", path=\"src\"}; " ++
            "query{from=s.qid, to=\"callers\"}",
        else => "query{from=\"symbols\", path=\"src\", limit=20}",
    };
}

fn query_example_for_entity(arena: Allocator, entity: []const u8) Allocator.Error![]const u8 {
    const Group = enum {
        repo,
        ast,
        file,
        git_window,
        git_path,
        git_symbol_history,
        git_plain,
        obs_logs,
        plain,
    };
    const MAP = std.StaticStringMap(Group).initComptime(.{
        .{ "files", .repo },
        .{ "symbols", .repo },
        .{ "calls", .repo },
        .{ "strings", .repo },
        .{ "comments", .repo },
        .{ "imports", .repo },
        .{ "refs", .repo },
        .{ "headings", .repo },
        .{ "code_blocks", .repo },
        .{ "links", .repo },
        .{ "pairs", .repo },
        .{ "callers", .repo },
        .{ "ast", .ast },
        .{ "json", .file },
        .{ "jsonl", .file },
        .{ "sections", .file },
        .{ "zon", .file },
        .{ "toml", .file },
        .{ "csv", .file },
        .{ "env", .file },
        .{ "git_churn", .git_window },
        .{ "git_coupled", .git_window },
        .{ "blame", .git_path },
        .{ "symbol_history", .git_symbol_history },
        .{ "commits", .git_plain },
        .{ "diff", .git_plain },
        .{ "hunks", .git_plain },
        .{ "status", .git_plain },
        .{ "branches", .git_plain },
        .{ "logs", .obs_logs },
    });
    const group = MAP.get(entity) orelse .plain;
    return switch (group) {
        .repo => arena.print("query{{from=\"{s}\", path=\"src\", limit=20}}", .{entity}),
        .ast => "query{from=\"ast\", path=\"src\", lang=\"zig\", " ++
            "match=\"(function_declaration name: (identifier) @name)\"}",
        .file => arena.print("query{{from=\"{s}\", path=\"config\", limit=20}}", .{entity}),
        .git_window => arena.print("query{{from=\"{s}\", window=50, limit=10}}", .{entity}),
        .git_path => arena.print("query{{from=\"{s}\", path=\"src/main.zig\"}}", .{entity}),
        .git_symbol_history => "query{from=\"symbol_history\", path=\"src/main.zig\", " ++
            "symbol=\"main\"}",
        .git_plain => arena.print("query{{from=\"{s}\", limit=20}}", .{entity}),
        .obs_logs => "query{from=\"logs\", path=\"run.log\", tail=100}",
        .plain => arena.print("query{{from=\"{s}\", limit=20}}", .{entity}),
    };
}

fn query_example_for_op(op: QueryOp) []const u8 {
    return switch (op) {
        .in => "query{from=\"runs\", where={state={[\"in\"]={\"running\",\"failed\"}}}, limit=10}",
        .not_in => "query{from=\"runs\", where={state={not_in={\"done\"}}}, limit=10}",
        .ne => "query{from=\"runs\", where={state={ne=\"done\"}}, limit=10}",
        .ge => "query{from=\"files\", path=\"src\", where={lines={ge=100}}, limit=20}",
        .le => "query{from=\"files\", path=\"src\", where={lines={le=200}}, limit=20}",
        .gt => "query{from=\"files\", path=\"src\", where={lines={gt=50}}, limit=20}",
        .lt => "query{from=\"files\", path=\"src\", where={lines={lt=50}}, limit=20}",
        .like => "query{from=\"files\", path=\"src\", where={path={like=\"%.zig\"}}, limit=20}",
        .contains => "query{from=\"refs\", path=\"src\", " ++
            "where={text={contains=\"send\"}}, limit=20}",
        .icontains => "query{from=\"refs\", path=\"src\", " ++
            "where={text={icontains=\"error\"}}, limit=20}",
        .prefix => "query{from=\"symbols\", path=\"src\", " ++
            "where={name={prefix=\"parse_\"}}, limit=20}",
        .suffix => "query{from=\"files\", path=\"src\", " ++
            "where={path={suffix=\"_test.zig\"}}, limit=20}",
        .between => "query{from=\"files\", path=\"src\", " ++
            "where={lines={between={10,100}}}, limit=20}",
        .null => "query{from=\"runs\", where={error={[\"null\"]=false}}, limit=10}",
        .eq, .any, .not => "query{from=\"runs\", where={state=\"failed\"}, limit=10}",
    };
}

fn query_hint(arena: Allocator, code: []const u8, msg: []const u8) Allocator.Error!?[]const u8 {
    const is_query_ctx = has_query_prefix(msg) or
        has(msg, "unknown query field") or has(msg, "unknown entity") or
        is_ast_query_error(msg) or
        has(code, "query{") or has(code, "query(");
    if (!is_query_ctx) return null;
    // The error already repeats the model's query with the fault fixed; a second, generic
    // Next step would contradict it.
    if (has(msg, "\nNext step: query{")) return null;

    // 1. Expired / unknown qid handle.
    if (has(msg, "unknown query handle") or has(msg, "unknown qid") or
        has(msg, "unknown source handle") or has(msg, "stored qid spec") or
        has(msg, "stored query handle") or has(msg, "continue takes a qid") or
        has(msg, "\"continue\" must be a qid") or has(msg, "continue requires an active"))
    {
        const handle = token_after_any(msg, &.{
            "unknown query handle ",
            "unknown qid ",
            "unknown source handle ",
        });
        if (handle) |id| {
            return try arena.print(
                "Error: query handle '{s}' is unknown or expired (qid handles are " ++
                    "session-local and bounded).\n" ++
                    "Next step: local r = query{{from=\"files\", path=\".\"}}; " ++
                    "query{{continue=r.qid}} -- or query{{from=r.qid, to=\"callers\"}}",
                .{id},
            );
        }
        return "Error: query handle (qid) is unknown or expired (qid handles are " ++
            "session-local and bounded).\n" ++
            "Next step: local r = query{from=\"files\", path=\".\"}; " ++
            "query{continue=r.qid} -- or query{from=r.qid, to=\"callers\"}";
    }

    // 2. Mixed SQL/repo batch or virtual table batch.
    if (has(msg, "mixed SQL and repo items in queries batch")) {
        return "Error: cannot mix SQL/Ymir and repo/AST items in one queries={} batch.\n" ++
            "Next step: local a = query{from=\"runs\", limit=10}; " ++
            "local b = query{from=\"symbols\", path=\"src\"} -- run separate query{} calls";
    }
    if (has(msg, "virtual tables (file/graph/git/obs) do not support")) {
        return "Error: virtual tables do not support queries={} batching.\n" ++
            "Next step: local d = query{from=\"diff\", base=\"main\"}; " ++
            "query{from=d.qid, to=\"callers\"}";
    }

    // Detect Ymir entity column errors (`query: unknown field <col> in <entity>`)
    // before Branch 3 so they route to Branch 5 instead of matching QueryField.
    const entity_field = ymir_unknown_entity_field(msg);

    // 3. Unknown top-level field (including table=/filter=/fields=/sort=/order=).
    if (entity_field == null and (has(msg, "query: unknown field") or
        has(msg, "unknown query field")))
    {
        const bad = token_after_any(msg, &.{
            "query: unknown field ",
            "unknown query field ",
        });
        if (bad) |name| {
            if (std.meta.stringToEnum(QueryFieldMistake, name)) |mistake| {
                const canon = mistake.canonical();
                return try arena.print(
                    "Error: unknown query field '{s}' (use '{s}').\n" ++
                        "Next step: {s} -- see contract(\"query\")",
                    .{ name, @tagName(canon), query_example_for_field(canon) },
                );
            }
            if (closest_name(name, &QUERY_FIELD_NAMES)) |near| {
                const canon = std.meta.stringToEnum(QueryField, near) orelse .from;
                return try arena.print(
                    "Error: unknown query field '{s}' (closest: '{s}').\n" ++
                        "Next step: {s} -- see contract(\"query\")",
                    .{ name, near, query_example_for_field(canon) },
                );
            }
            return try arena.print(
                "Error: unknown query field '{s}'.\n" ++
                    "Next step: query{{from=\"symbols\", path=\"src\", where={{name=\"main\"}}, " ++
                    "select={{\"path\",\"name\",\"line\"}}, order=\"line\", limit=20}} -- " ++
                    "see contract(\"query\")",
                .{name},
            );
        }
        return "Error: unknown query field.\n" ++
            "Next step: query{from=\"symbols\", path=\"src\", where={name=\"main\"}, " ++
            "select={\"path\",\"name\",\"line\"}, order=\"line\", limit=20} -- " ++
            "see contract(\"query\")";
    }

    // 4. Invalid order field or syntax.
    if (has(msg, "invalid order") or has(msg, "order must be") or has(msg, "unknown order")) {
        return "Error: invalid order field or syntax in query{}.\n" ++
            "Next step: query{from=\"runs\", order=\"-created\", limit=10} -- " ++
            "use \"field\", \"-field\", or \"field desc\"; see contract(\"query\")";
    }

    // 5. Unknown column or all selected fields unknown.
    if (entity_field != null or has(msg, "query: unknown column") or
        has(msg, "all selected fields are unknown"))
    {
        const bad = if (entity_field) |ef|
            ef.col
        else
            token_after_any(msg, &.{"query: unknown column "});
        const tbl = if (entity_field) |ef|
            ef.entity
        else
            token_after_any(msg, &.{ " on related table ", " on ", "unknown on " }) orelse
                "runs";
        if (bad) |col| {
            return try arena.print(
                "Error: unknown column '{s}' on '{s}'.\n" ++
                    "Next step: query{{from=\"{s}\", limit=5}} -- omit select to inspect " ++
                    "columns, or call contract(\"query\")",
                .{ col, tbl, tbl },
            );
        }
        return try arena.print(
            "Error: selected columns are unknown on '{s}'.\n" ++
                "Next step: query{{from=\"{s}\", limit=5}} -- omit select to inspect " ++
                "columns, or call contract(\"query\")",
            .{ tbl, tbl },
        );
    }

    // 6. Unknown entity or table.
    if (has(msg, "unknown entity") or has(msg, "unknown table")) {
        const bad = token_after_any(msg, &.{
            "unknown entity or handle ",
            "unknown entity ",
            "unknown table ",
        });
        if (bad) |name| {
            const suggestion: ?[]const u8 = if (std.meta.stringToEnum(QueryEntityMistake, name)) |m|
                m.canonical()
            else
                closest_name(name, &QUERY_ENTITY_NAMES);
            if (suggestion) |sugg| {
                return try arena.print(
                    "Error: unknown query entity '{s}' (closest: '{s}').\n" ++
                        "Next step: {s} -- see contract(\"query\")",
                    .{ name, sugg, try query_example_for_entity(arena, sugg) },
                );
            }
            return try arena.print(
                "Error: unknown query entity '{s}'.\n" ++
                    "Next step: query{{from=\"symbols\", path=\"src\", limit=20}} -- valid: " ++
                    "files/symbols/refs/calls/ast, json/zon/toml/sections, callers/imports, " ++
                    "commits/diff/blame/git_churn, logs/procs/diagnostics, runs/plans/steps; " ++
                    "see contract(\"query\")",
                .{name},
            );
        }
        return "Error: unknown query entity.\n" ++
            "Next step: query{from=\"symbols\", path=\"src\", limit=20} -- see contract(\"query\")";
    }

    // 7. Unknown/invalid operator, aggregation, or format.
    if (has(msg, "unknown operator") or has(msg, "unknown_operator") or
        has(msg, "unknown having operator") or
        has(msg, "invalid operator") or has(msg, "unsupported operator"))
    {
        const bad = if (has(msg, "unknown operator in \"where\""))
            null
        else
            token_after_any(msg, &.{
                "unknown having operator ",
                "unknown operator ",
                "invalid operator ",
                "unsupported operator ",
            });
        if (bad) |op| {
            const matched: ?QueryOp = if (std.meta.stringToEnum(QueryOpMistake, op)) |m|
                m.canonical()
            else if (closest_name(op, &QUERY_OP_NAMES)) |near|
                std.meta.stringToEnum(QueryOp, near)
            else
                null;
            if (matched) |canon| {
                return try arena.print(
                    "Error: unknown query operator '{s}' (closest: '{s}').\n" ++
                        "Next step: {s} -- see contract(\"query\")",
                    .{ op, @tagName(canon), query_example_for_op(canon) },
                );
            }
            return try arena.print(
                "Error: unknown query operator '{s}' (valid: eq, ne, gt, lt, ge, le, like, " ++
                    "in, not_in, null, contains, icontains, prefix, suffix, between, any, " ++
                    "not).\n" ++
                    "Next step: query{{from=\"runs\", where={{state={{[\"in\"]={{\"running\"," ++
                    "\"failed\"}}}}}}, limit=10}}",
                .{op},
            );
        }
        return "Error: unknown query operator (valid: eq, ne, gt, lt, ge, le, like, in, " ++
            "not_in, null, contains, icontains, prefix, suffix, between, any, not).\n" ++
            "Next step: query{from=\"runs\", where={state={[\"in\"]={\"running\",\"failed\"}}}, " ++
            "limit=10}";
    }
    if (has(msg, "unknown agg") or has(msg, "invalid \"agg\"") or has(msg, "invalid agg")) {
        return "Error: invalid query aggregation (valid: count, sum, avg, min, max).\n" ++
            "Next step: query{from=\"symbols\", path=\"src\", group=\"kind\", agg={n=\"count\"}}";
    }
    if (has(msg, "unknown format")) {
        return "Error: unknown query format (valid: table, rows, map, values, grouped, " ++
            "summary).\nNext step: query{from=\"files\", path=\"src\", format=\"table\", " ++
            "limit=20}";
    }

    // 8. Missing `from`, invalid AST query, or parse/schema errors.
    if (has(msg, "query: from is required") or has(msg, "missing \"from\"")) {
        return "Error: query{} requires from=\"...\" (or continue=r.qid / recall=r.qid / " ++
            "queries={...}).\n" ++
            "Next step: query{from=\"symbols\", path=\"src\", limit=20} -- see contract(\"query\")";
    }
    if (is_ast_query_error(msg)) {
        return "Error: invalid AST query or unknown tree-sitter node kind.\n" ++
            "Next step: query{from=\"ast\", path=\"src\", lang=\"zig\", " ++
            "match=\"(function_declaration name: (identifier) @name)\"} -- or use " ++
            "from=\"symbols\"; see contract(\"query\")";
    }
    if (has_query_prefix(msg)) {
        const line_end = std.mem.findScalar(u8, msg, '\n') orelse msg.len;
        const first = std.mem.trim(u8, msg[0..line_end], " \t\r");
        const clean = if (std.mem.startsWith(u8, first, "Error: "))
            first["Error: ".len..]
        else
            first;
        return try arena.print(
            "Error: {s}\nNext step: query{{from=\"files\", path=\"src\", limit=20}} -- " ++
                "see contract(\"query\")",
            .{clean},
        );
    }
    return null;
}

test "codemode hint: a query error with its own fixed query gets no second Next step" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const msg = "Error: query: unknown column \"mtime\" in where on files; valid columns: " ++
        "path, bytes\nNext step: query{from=\"files\", format=\"rows\"}";
    try testing.expectEqual(null, try query_hint(arena_state.allocator(), "query{}", msg));
}

test "codemode hint: unified query recovery hints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Expired / unknown qid
    const qid_hint = try hint_for(
        arena,
        "query{continue='q9-zz'}",
        "query: unknown query handle 'q9-zz' (not found in SQL or repo query session)",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, qid_hint, "Error: "));
    try testing.expect(std.mem.find(u8, qid_hint, "q9-zz") != null);
    try testing.expect(std.mem.find(u8, qid_hint, "Next step: ") != null);
    try testing.expect(std.mem.find(u8, qid_hint, "continue=r.qid") != null);

    // Mixed SQL/repo batch
    const mixed_hint = try hint_for(
        arena,
        "query{queries={}}",
        "query: mixed SQL and repo items in queries batch are not supported",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, mixed_hint, "Error: "));
    try testing.expect(std.mem.find(u8, mixed_hint, "Next step: ") != null);
    try testing.expect(std.mem.find(u8, mixed_hint, "separate query{}") != null);

    // Wrong entity: fuzzy match + semantic mistake + unknown fallback
    const fuzzy_entity = try hint_for(
        arena,
        "query{from='symbolz'}",
        "query: unknown entity 'symbolz'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, fuzzy_entity, "Error: "));
    try testing.expect(std.mem.find(u8, fuzzy_entity, "closest: 'symbols'") != null);
    try testing.expect(std.mem.find(u8, fuzzy_entity, "Next step: query{from=\"symbols\"") != null);

    const semantic_entity = try hint_for(
        arena,
        "query{from='functions'}",
        "Error: query: unknown table 'functions'.",
        &.{},
    );
    try testing.expect(std.mem.find(u8, semantic_entity, "closest: 'symbols'") != null);
    try testing.expect(
        std.mem.find(u8, semantic_entity, "Next step: query{from=\"symbols\"") != null,
    );

    const entity_hint = try hint_for(
        arena,
        "query{from='bogus'}",
        "query: unknown entity 'bogus'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, entity_hint, "Error: "));
    try testing.expect(std.mem.find(u8, entity_hint, "Next step: query{from=") != null);
    try testing.expect(std.mem.find(u8, entity_hint, "contract(\"query\")") != null);

    // Unknown fields: table=, filter=, fields=, sort=, order_by=, and typo whre=
    const field_cases = [_]struct { bad: []const u8, want_sugg: []const u8, want_next: []const u8 }{
        .{ .bad = "table", .want_sugg = "use 'from'", .want_next = "from=\"symbols\"" },
        .{ .bad = "filter", .want_sugg = "use 'where'", .want_next = "where={state=" },
        .{ .bad = "fields", .want_sugg = "use 'select'", .want_next = "select={" },
        .{ .bad = "sort", .want_sugg = "use 'order'", .want_next = "order=\"-created\"" },
        .{ .bad = "order_by", .want_sugg = "use 'order'", .want_next = "order=\"-created\"" },
        .{ .bad = "whre", .want_sugg = "closest: 'where'", .want_next = "where={state=" },
    };
    for (field_cases) |case| {
        const msg = try arena.print("query: unknown field {s}; fields: from, where", .{case.bad});
        const got = try hint_for(arena, "query{}", msg, &.{});
        try testing.expect(std.mem.startsWith(u8, got, "Error: "));
        try testing.expect(std.mem.find(u8, got, case.want_sugg) != null);
        try testing.expect(std.mem.find(u8, got, "Next step: query{") != null);
        try testing.expect(std.mem.find(u8, got, case.want_next) != null);
    }

    // Invalid order syntax
    const order_hint = try hint_for(
        arena,
        "query{from='runs', order='created descending'}",
        "query: invalid order 'created descending'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, order_hint, "Error: "));
    try testing.expect(
        std.mem.find(u8, order_hint, "Next step: query{from=\"runs\", order=\"-created\"") != null,
    );

    // Bad operator: semantic mistake + fuzzy typo + generic
    const op_neq = try hint_for(
        arena,
        "query{from='runs', where={state={neq='done'}}}",
        "query: unknown operator 'neq' in where",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, op_neq, "Error: "));
    try testing.expect(std.mem.find(u8, op_neq, "closest: 'ne'") != null);
    try testing.expect(std.mem.find(u8, op_neq, "Next step: query{") != null);

    const op_fuzzy = try hint_for(
        arena,
        "query{from='refs', path='src', where={text={contans='send'}}}",
        "query: unknown operator 'contans'",
        &.{},
    );
    try testing.expect(std.mem.find(u8, op_fuzzy, "closest: 'contains'") != null);
    try testing.expect(std.mem.find(u8, op_fuzzy, "contains=\"send\"") != null);

    // Missing from & invalid AST & generic parse error
    const missing_from = try hint_for(
        arena,
        "query{limit=5}",
        "query: from is required (entity/table/qid, or continue=/recall=/queries=)",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, missing_from, "Error: "));
    try testing.expect(std.mem.find(u8, missing_from, "Next step: query{from=\"symbols\"") != null);

    const bad_ast = try hint_for(
        arena,
        "query{from='ast', lang='zig', match='(nope)'}",
        "invalid AST query: unknown node kind 'nope'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, bad_ast, "Error: "));
    try testing.expect(std.mem.find(u8, bad_ast, "Next step: query{from=\"ast\"") != null);

    const parse_err = try hint_for(
        arena,
        "query{from='runs', limit=99999}",
        "query: limit must be 1..200",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, parse_err, "Error: query: limit must be 1..200"));
    try testing.expect(std.mem.find(u8, parse_err, "Next step: query{from=") != null);

    // Ymir entity column errors route to unknown-column recovery, not QueryField.
    const ymir_cots = try hint_for(
        arena,
        "query{from='runs', select={'id','cots'}}",
        "query: unknown field cots in runs; fields: id, state, cost",
        &.{},
    );
    try testing.expect(
        std.mem.startsWith(u8, ymir_cots, "Error: unknown column 'cots' on 'runs'."),
    );
    try testing.expect(
        std.mem.find(u8, ymir_cots, "Next step: query{from=\"runs\", limit=5}") != null,
    );
    try testing.expect(std.mem.find(u8, ymir_cots, "unknown query field") == null);

    const ymir_stat = try hint_for(
        arena,
        "query{from='runs', where={stat='failed'}}",
        "query: unknown field stat in runs; fields: id, state, cost",
        &.{},
    );
    try testing.expect(
        std.mem.startsWith(u8, ymir_stat, "Error: unknown column 'stat' on 'runs'."),
    );
    try testing.expect(
        std.mem.find(u8, ymir_stat, "Next step: query{from=\"runs\", limit=5}") != null,
    );
    try testing.expect(std.mem.find(u8, ymir_stat, "unknown query field") == null);

    const ymir_rel = try hint_for(
        arena,
        "query{from='runs', select={'plan.nope'}}",
        "query: unknown field nope in plans (runs.plan -> plans); fields: id, title, state",
        &.{},
    );
    try testing.expect(
        std.mem.startsWith(u8, ymir_rel, "Error: unknown column 'nope' on 'plans'."),
    );
    try testing.expect(
        std.mem.find(u8, ymir_rel, "Next step: query{from=\"plans\", limit=5}") != null,
    );

    // Related-table SQLite column error extracts target table, not 'related'.
    const rel_col = try hint_for(
        arena,
        "query{from='steps', select={'plan.foo'}}",
        "query: unknown column 'foo' on related table 'plans'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, rel_col, "Error: unknown column 'foo' on 'plans'."));
    try testing.expect(
        std.mem.find(u8, rel_col, "Next step: query{from=\"plans\", limit=5}") != null,
    );
    try testing.expect(std.mem.find(u8, rel_col, "'related'") == null);

    // file_query unknown operator in "where" falls through to generic valid-operators hint.
    const file_op = try hint_for(
        arena,
        "query{from='json', path='config', where={port={nope=1}}}",
        "query: unknown operator in \"where\"",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, file_op, "Error: unknown query operator (valid: "));
    try testing.expect(std.mem.find(u8, file_op, "Next step: query{from=\"runs\"") != null);
    try testing.expect(std.mem.find(u8, file_op, "closest:") == null);
    try testing.expect(std.mem.find(u8, file_op, "'in'") == null);

    // Exact candidate match in closest_name never suggests itself or a neighbor.
    const exact_op = try hint_for(
        arena,
        "query{from='runs', where={plan={eq=1}}}",
        "query: unknown operator eq on runs.plan; operators: in, null",
        &.{},
    );
    try testing.expect(
        std.mem.startsWith(u8, exact_op, "Error: unknown query operator 'eq' (valid: "),
    );
    try testing.expect(std.mem.find(u8, exact_op, "closest:") == null);

    // Real AST compile errors match AST recovery branch even without code context.
    const ast_msgs = [_][]const u8{
        "[zig] unknown AST node kind \"nope\" at offset 1",
        "[zig] unknown AST field name \"bad\" at offset 4",
        "[zig] unknown AST capture name \"@bad\" at offset 8",
        "[zig] AST query syntax error at offset 0",
        "AST query compile failed",
    };
    for (ast_msgs) |ast_msg| {
        const got = try hint_for(arena, "", ast_msg, &.{});
        try testing.expect(std.mem.startsWith(u8, got, "Error: invalid AST query"));
        try testing.expect(std.mem.find(u8, got, "Next step: query{from=\"ast\"") != null);
    }

    // symbol_history recovery example includes required symbol=.
    const sym_hist = try hint_for(
        arena,
        "query{from='symbol_histor'}",
        "query: unknown entity 'symbol_histor'",
        &.{},
    );
    try testing.expect(std.mem.find(u8, sym_hist, "closest: 'symbol_history'") != null);
    try testing.expect(std.mem.find(u8, sym_hist, "path=\"src/main.zig\"") != null);
    try testing.expect(std.mem.find(u8, sym_hist, "symbol=\"main\"") != null);

    // dep_graph: prefix and unknown having operator coverage.
    const dep_err = try hint_for(
        arena,
        "",
        "dep_graph: request must be a JSON object",
        &.{},
    );
    try testing.expect(
        std.mem.startsWith(u8, dep_err, "Error: dep_graph: request must be a JSON object"),
    );
    try testing.expect(std.mem.find(u8, dep_err, "Next step: query{from=") != null);

    const having_op = try hint_for(
        arena,
        "query{from='runs', group='state', agg={n='count'}, having={n={gte=2}}}",
        "query: unknown having operator 'gte'",
        &.{},
    );
    try testing.expect(std.mem.find(u8, having_op, "closest: 'ge'") != null);
    try testing.expect(std.mem.find(u8, having_op, "Next step: query{") != null);
}

test "codemode hint: bash_wrapper_nudge covers read-only shell wrappers and skips builds/writes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const positive = [_]struct {
        cmd: []const u8,
        kind: BashWrapper,
        expect_sub: []const u8,
    }{
        .{ .cmd = "cat README.md", .kind = .cat, .expect_sub = "read{path=\"README.md\"" },
        .{ .cmd = "head -n 25 notes.txt", .kind = .head, .expect_sub = "limit=25" },
        .{
            .cmd = "tail -n 40 run.log",
            .kind = .tail,
            .expect_sub = "tail{path=\"run.log\", n=40}",
        },
        .{
            .cmd = "sed -n '10,20p' docs/spec.md",
            .kind = .sed,
            .expect_sub = "offset=10, limit=11",
        },
        .{
            .cmd = "sed -i 's/a/b/' src/a.zig",
            .kind = .sed,
            .expect_sub = "edit{path=\"src/a.zig\"",
        },
        .{ .cmd = "ls -la server/src", .kind = .ls, .expect_sub = "grep{path=\"server/src\"}" },
        .{ .cmd = "du -sh build", .kind = .du, .expect_sub = "stat{path=\"build\"}.text" },
        .{
            .cmd = "wc -l src/main.zig",
            .kind = .wc,
            .expect_sub = "read({path=\"src/main.zig\", limit=1}, {structured=true}).total",
        },
        .{
            .cmd = "wc -c src/main.zig",
            .kind = .wc,
            .expect_sub = "stat{path=\"src/main.zig\"}.size",
        },
        .{
            .cmd = "stat -f %z src/main.zig",
            .kind = .stat,
            .expect_sub = "stat{path=\"src/main.zig\"}.text",
        },
        .{ .cmd = "df -h .", .kind = .df, .expect_sub = "disk_free{path=\".\"}.text" },
        .{ .cmd = "df -h", .kind = .df, .expect_sub = "disk_free{}.text" },
        .{
            .cmd = "find src -name '*.zig'",
            .kind = .find,
            .expect_sub = "query{from=\"files\", path=\"src\"",
        },
        .{ .cmd = "fd main src", .kind = .find, .expect_sub = "query{from=\"files\"" },
        .{
            .cmd = "rg TODO server/src",
            .kind = .grep,
            .expect_sub = "grep{pattern=\"TODO\", path=\"server/src\"}",
        },
        .{
            .cmd = "jq '.port' config.json",
            .kind = .jq,
            .expect_sub = "query{from=\"json\", path=\"config.json\"}",
        },
        .{
            .cmd = "sqlite3 app.db 'SELECT 1'",
            .kind = .sqlite3,
            .expect_sub = "query{db=\"app.db\"",
        },
        .{
            .cmd = "git -C repo status -sb",
            .kind = .git_status,
            .expect_sub = "query{from=\"status\"}",
        },
        .{ .cmd = "git diff HEAD", .kind = .git_diff, .expect_sub = "query{from=\"diff\"" },
        .{
            .cmd = "git log -n 5 --oneline",
            .kind = .git_log,
            .expect_sub = "query{from=\"commits\"",
        },
        .{
            .cmd = "git show HEAD:src/main.zig",
            .kind = .git_show,
            .expect_sub = "git{show=\"HEAD:src/main.zig\"}",
        },
        .{
            .cmd = "git show d631fa05",
            .kind = .git_show,
            .expect_sub = "query{from=\"commits\", rev=\"d631fa05\"}",
        },
        .{
            .cmd = "git blame -L 1,10 src/a.zig",
            .kind = .git_blame,
            .expect_sub = "query{from=\"blame\", path=\"src/a.zig\"}",
        },
        .{ .cmd = "FOO=1 env ls -la src", .kind = .ls, .expect_sub = "grep{path=\"src\"}" },
        .{ .cmd = "echo ok && du -sh docs", .kind = .du, .expect_sub = "stat{path=\"docs\"}.text" },
        .{
            .cmd = "git diff --cached",
            .kind = .git_diff,
            .expect_sub = "git{staged=true, hunks=true}",
        },
        .{
            .cmd = "git diff --staged --stat",
            .kind = .git_diff,
            .expect_sub = "query{from=\"diff\", staged=true}",
        },
        .{ .cmd = "git add src/a.zig", .kind = .git_add, .expect_sub = "git.add{" },
        .{ .cmd = "git commit -m 'msg'", .kind = .git_commit, .expect_sub = "git.commit{" },
        .{ .cmd = "git merge main", .kind = .git_merge, .expect_sub = "git.merge{" },
        .{
            .cmd = "git cherry-pick abc123",
            .kind = .git_cherry_pick,
            .expect_sub = "git.cherry_pick{",
        },
        .{ .cmd = "git rebase main", .kind = .git_rebase, .expect_sub = "git.rebase{" },
        .{
            .cmd = "git rev-parse --short HEAD",
            .kind = .git_rev_parse,
            .expect_sub = "git.rev_parse{",
        },
        .{ .cmd = "git tag v1.0", .kind = .git_tag, .expect_sub = "git.tag{" },
        .{ .cmd = "git stash push -m wip", .kind = .git_stash, .expect_sub = "git.stash{" },
        .{ .cmd = "git switch -c feat", .kind = .git_switch, .expect_sub = "git.switch{" },
        .{ .cmd = "git checkout main", .kind = .git_switch, .expect_sub = "git.switch{" },
        .{ .cmd = "git branch -d old", .kind = .git_branch, .expect_sub = "git.branch{" },
        .{ .cmd = "git reset --hard HEAD", .kind = .git_reset, .expect_sub = "git.reset{" },
        .{ .cmd = "git restore src/a.zig", .kind = .git_restore, .expect_sub = "git.restore{" },
        .{ .cmd = "git fetch origin", .kind = .git_fetch, .expect_sub = "git.fetch{" },
        .{ .cmd = "git pull origin main", .kind = .git_pull, .expect_sub = "git.pull{" },
        .{ .cmd = "git push origin main", .kind = .git_push, .expect_sub = "git.push{" },
        .{ .cmd = "git rm old.txt", .kind = .git_rm, .expect_sub = "git.rm{" },
        .{ .cmd = "git mv a.txt b.txt", .kind = .git_mv, .expect_sub = "git.mv{" },
        .{ .cmd = "git worktree add ../wt", .kind = .git_worktree, .expect_sub = "subagent.code{" },
    };
    for (positive) |case| {
        const got = (try bash_wrapper_nudge(arena, case.cmd)) orelse {
            std.debug.print("missing nudge for: {s}\n", .{case.cmd});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(case.kind, got.kind);
        try testing.expect(std.mem.find(u8, got.text, "Next step: ") != null);
        try testing.expect(std.mem.find(u8, got.text, case.expect_sub) != null);
    }

    const negative = [_][]const u8{
        "zig build check",
        "zig build test_server -Dfilter=codemode",
        "cat > out.txt",
        "cat <<EOF\nhello\nEOF",
        "tail -f run.log",
        "make test",
    };
    for (negative) |cmd| {
        try testing.expectEqual(@as(?BashNudge, null), try bash_wrapper_nudge(arena, cmd));
    }
}

test "codemode hint: syntax Error/Next step guidance and stat/disk_free typo hints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const slash = try hint(
        arena,
        "// comment\nreturn 1",
        "[string \"codemode\"]:1: unexpected symbol near '/'",
    );
    try testing.expect(std.mem.startsWith(u8, slash, "Error: "));
    try testing.expect(std.mem.find(u8, slash, "\nNext step: ") != null);
    try testing.expect(std.mem.find(u8, slash, "--") != null);

    const decl = try hint(arena, "const x = 1", "[string \"codemode\"]:1: syntax error near 'x'");
    try testing.expect(std.mem.startsWith(u8, decl, "Error: "));
    try testing.expect(std.mem.find(u8, decl, "local x = ...") != null);

    const py_def = try hint(
        arena,
        "def foo():\n  pass",
        "[string \"codemode\"]:1: syntax error near 'foo'",
    );
    try testing.expect(std.mem.startsWith(u8, py_def, "Error: "));
    try testing.expect(std.mem.find(u8, py_def, "local function") != null);

    const py_imp = try hint(arena, "import os", "[string \"codemode\"]:1: syntax error near 'os'");
    try testing.expect(std.mem.startsWith(u8, py_imp, "Error: "));
    try testing.expect(std.mem.find(u8, py_imp, "Next step: ") != null);

    const arrow = try hint(
        arena,
        "local f = x => x + 1",
        "[string \"codemode\"]:1: unexpected symbol near '>'",
    );
    try testing.expect(std.mem.startsWith(u8, arrow, "Error: "));
    try testing.expect(std.mem.find(u8, arrow, "function(x)") != null);

    const prompt = try syntax_error_prompt(
        arena,
        "[string \"codemode\"]:2: syntax error near 'end'",
        "",
    );
    try testing.expect(std.mem.startsWith(u8, prompt, "Error: Lua syntax error (no code ran): "));
    try testing.expect(std.mem.find(u8, prompt, "\nNext step: ") != null);

    const stat_typo = try hint(
        arena,
        "stats{path='a'}",
        "[string \"codemode\"]:1: attempt to call a nil value (global 'stats')",
    );
    try testing.expect(std.mem.find(u8, stat_typo, "closest: stat") != null);

    const df_typo = try hint(
        arena,
        "diskfree{}",
        "[string \"codemode\"]:1: attempt to call a nil value (global 'diskfree')",
    );
    try testing.expect(std.mem.find(u8, df_typo, "closest: disk_free") != null);
}
