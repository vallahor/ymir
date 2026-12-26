//! One line that says how to do it right, for a Lua failure that matches a known slip: the
//! syntax of other languages, a bracket left open, a long string closed early, a name that is no
//! helper. The rules read the error message and the script; "" when no rule matches.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Lexer = @import("../lua/lexer.zig");
const prompts = @import("../prompts/hints.zig").codemode;

/// The helpers a hint names, in this order: the closest names and the full list of a name
/// that is near none. A fixed text list: it is what the model reads, not the helper table.
pub const HELPERS = [_][]const u8{
    "text",     "print",  "store",      "load",     "claim",
    "check",    "tests",  "headless",   "steps",    "gate",
    "git",      "stacks", "wait_for",   "procs",    "search",
    "decision", "me",     "parent",     "siblings", "files",
    "symbols",  "db",     "transcript", "lines",    "signature",
    "outcome",  "fmt",
};

/// Additional bare globals checked for close typos without altering the recorded HELPERS list.
const EXTRA_HELPERS = [_][]const u8{
    "stat",       "disk_free", "read",     "edit",    "write",  "mv",
    "cp",         "mkdir",     "rm",       "chmod",   "ln",     "touch",
    "du",         "sha256",    "which",    "diff",    "tar",    "unzip",
    "grep",       "run",       "http",     "img",     "help",   "subagent",
    "agent",      "workflow",  "msg",      "wait",    "done",   "changes",
    "lessons",    "lesson",    "disk",     "remove",  "pick",   "skill",
    "continue",   "resume",    "ask_user", "backlog", "branch", "request",
    "commitment", "plan",      "contract", "filter",  "map",    "flat_map",
    "count",      "uniq",      "group_by", "sort_by", "keys",   "entries",
};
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
pub fn hint_for(
    arena: Allocator,
    code: []const u8,
    msg: []const u8,
    known: []const []const u8,
) Allocator.Error![]const u8 {
    if (has(msg, "git: unknown field ")) {
        return prompts.STATIC.get(.git_unknown_field);
    }
    if (has(msg, "not enough memory")) {
        return "script hit the Lua VM memory limit -- avoid per-file loops/fan-out returning " ++
            "huge tables; use symbols{path=...}:agg(...), read{path={...}}, or :where()/:select()/:take()" ++
            " inside each step";
    }
    if (has(msg, "subject and pattern must be strings, got table") and has(code, "re.find_all")) {
        return "re.find_all with >=2 capture groups returns a list of caps[] tables (not " ++
            "strings); index m[1], m[2] directly instead of calling re.find(m, ...)";
    }
    if (has(msg, "attempt to index a number value") and has(code, "re.find(")) {
        return "re.find(s, pat) returns start, end, cap1, ... (byte positions first); use " ++
            "re.match(s, pat) to get captures directly";
    }
    if (has(msg, "table index is nil")) {
        return "table index is nil -- guard computed keys (e.g. from :match() / re.find()) " ++
            "before indexing";
    }
    if (has(msg, "grep: unknown field continue")) {
        return "grep{} has no continue pagination; narrow path/glob or chain " ++
            ":where()/:agg()/:take() (or use symbols{} for AST queries)";
    }
    // range="HEAD" (one ref) or show= with log=: what the call meant takes another field
    if (has(
        msg,
        "give A..B or A...B",
    ) or (has(msg, "git: show takes only") and has(msg, "(got log"))) {
        return prompts.STATIC.get(.git_range_or_show_log);
    }
    if (try query_hint(arena, code, msg)) |h| return h;
    const plan_error = has(msg, "plan: ") or has(msg, "plan.steps") or has(msg, "plan.checks");
    if (plan_error and (has(msg, "is not a supported field") or has(msg, "does not accept"))) {
        return prompts.STATIC.get(.plan_unsupported_field);
    }
    // r.lines on a text result: lines is the string method there, not line data
    if (has(msg, "string.lines: a string is required") and (has(code, ".lines or") or has(
        code,
        ".lines)",
    ) or has(code, ".lines;") or has(code, ".lines\n"))) {
        return prompts.STATIC.get(.text_result_lines);
    }
    // the syntax of other languages: const/let/var, // comments, Python def/import, JS => arrows
    if (has(msg, "near '/'") or has(msg, "near '//'")) {
        if (syntax_line(code, msg)) |named| {
            if (has(named.text, "//")) {
                return prompts.STATIC.get(.syntax_slash_comment);
            }
        }
    }
    if (has(msg, "near '+'")) {
        if (syntax_line(code, msg)) |named| {
            if (has(named.text, "++")) {
                return prompts.STATIC.get(.syntax_plus_plus);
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
                return prompts.STATIC.get(.syntax_js_decl);
            }
            if (std.mem.startsWith(u8, trimmed, "def ")) {
                return prompts.STATIC.get(.syntax_python_def);
            }
            if (std.mem.startsWith(u8, trimmed, "import ") or
                std.mem.startsWith(u8, trimmed, "from "))
            {
                return prompts.STATIC.get(.syntax_import);
            }
            if (has(trimmed, "=>")) {
                return prompts.STATIC.get(.syntax_arrow);
            }
            if (lua_keyword_table_key(named.text, msg)) |kw| {
                return switch (kw) {
                    .in => prompts.STATIC.get(.syntax_lua_keyword_in),
                    .not => prompts.STATIC.get(.syntax_lua_keyword_not),
                    else => try arena.print(
                        prompts.SYNTAX_LUA_KEYWORD_KEY_FMT,
                        .{ @tagName(kw), @tagName(kw) },
                    ),
                };
            }
        }
    }
    if (has(msg, "function arguments expected")) return prompts.STATIC.get(.method_args_expected);
    if (has(msg, "unexpected symbol near '['")) return prompts.STATIC.get(.multiline_string_open);
    if (has(msg, "invalid long string delimiter")) {
        return prompts.STATIC.get(.invalid_long_string_delim);
    }
    // a { or ( left open: the next statement (local, for, ...) or the end comes inside it
    if (has(msg, "unexpected symbol near '") or has(msg, "expected near '") or has(
        msg,
        "expected near <eof>",
    )) {
        if (open_bracket(code, msg)) |open| {
            const close: u8 = if (open.bracket == '{') '}' else ')';
            return arena.print(
                prompts.OPEN_BRACKET_FMT,
                .{ open.bracket, line_at(code, open.at), open.before, open.bracket, close },
            );
        }
    }
    // text(f(x)).text, text(f{...}).text: the statement's call closes, then a field of its result
    // follows
    if (has(msg, "syntax error near")) {
        if (syntax_line(code, msg)) |named| {
            if (call_then_field(std.mem.trim(u8, named.text, " \t\r"))) {
                return arena.print(prompts.CALL_THEN_FIELD_FMT, .{named.n});
            }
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
                        return arena.print(prompts.LONG_BRACKET_OVERLAP_FMT, .{named.n});
                    }
                }
                i = @max(i + 1, e);
            }
        }
    }
    // edit{path=t, after=[=[...]=], }}: an extra closing brace '}' after a trailing comma or table
    if (has(msg, "near ','") or has(msg, "near '}'")) {
        if (syntax_line(code, msg)) |named| {
            const extra = extra_close_braces(code);
            if (extra > 0) return arena.print(
                prompts.EXTRA_CLOSE_BRACE_FMT,
                .{ named.n, extra },
            );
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
                prompts.LONG_STRING_CLOSED_EARLY_FMT,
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
                            prompts.LONG_STRING_EXTRA_CLOSE_FMT,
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
                return arena.print(prompts.LOCAL_MULTI_ASSIGN_FMT, .{named.n});
            }
        }
    }
    // text(x) .. "y": a join alone is no statement
    if (has(msg, "unexpected symbol near '..'")) {
        return prompts.STATIC.get(.join_alone);
    }
    // text(f(x))): one ) too many on the line the parser names
    if (has(msg, "unexpected symbol near ')'") or has(msg, "syntax error near ')'")) {
        if (syntax_line(code, msg)) |named| {
            const opens = std.mem.count(u8, named.text, "(");
            const closes = std.mem.count(u8, named.text, ")");
            if (closes > opens) return arena.print(
                prompts.EXTRA_CLOSE_PAREN_FMT,
                .{ named.n, closes - opens },
            );
        }
    }
    // store(k, {1, 2, a = 3}), json.encode(t): JSON holds a list or named keys, and a list has no
    if (has(msg, "object keys must be strings")) {
        return prompts.STATIC.get(.json_object_keys);
    }
    if (has(msg, "sparse JSON array")) {
        return prompts.STATIC.get(.json_sparse_array);
    }
    if (has(msg, "attempt to index a function value") and has(code, "string.lines(")) {
        return prompts.STATIC.get(.string_lines_index);
    }
    // db.query{}, read.file{}: a built-in global function indexed like a namespace table
    if (quoted_after(msg, "attempt to index a function value (global '") orelse
        quoted_after(msg, "attempt to get length of a function value (global '")) |gname|
    {
        if (std.mem.eql(u8, gname, "lines")) {
            return prompts.STATIC.get(.iterator_not_table);
        }
        return arena.print(prompts.BUILTIN_FUNC_INDEX_FMT, .{ gname, gname, gname });
    }
    if (has(msg, "length of a function value (field 'lines')") and
        std.mem.findScalar(u8, code, '{') != null)
    {
        return prompts.READ_RANGES_LINES;
    }
    // #rows or rows[i] where rows = lines(p): an iterator is a function
    if (has(msg, "attempt to get length of a function value") or has(
        msg,
        "attempt to index a function value (local",
    )) {
        if (code.len == 0 or has(code, "lines(") or has(code, "gmatch(")) {
            return prompts.STATIC.get(.iterator_not_table);
        }
        if (quoted_after(msg, "attempt to index a function value (local '") orelse
            quoted_after(msg, "attempt to get length of a function value (local '")) |lname|
        {
            return arena.print(prompts.FUNC_NOT_TABLE_FMT, .{ lname, lname });
        }
        return prompts.STATIC.get(.iterator_not_table);
    }
    if (has(msg, "tool call limit (")) {
        return prompts.STATIC.get(.tool_call_limit);
    }
    // return x .. y, then more statements: return is the last statement of a block
    if (has(msg, "<eof>") and has(msg, "expected") and has(code, "return")) {
        return prompts.STATIC.get(.return_last_statement);
    }
    // Outcome gate stops ("run failed (expected ok)" / "... passed (expected fail)") are not
    // Lua syntax errors and must never trigger the quoted-string long-brackets hint.
    const first_line = msg[0 .. std.mem.findScalar(u8, msg, '\n') orelse msg.len];
    if (has(first_line, "failed (expected ok)") or has(first_line, "passed (expected fail)")) {
        return prompts.STATIC.get(.outcome_stop);
    }
    if (has(msg, "regex parse error")) {
        return prompts.STATIC.get(.grep_regex_literal);
    }
    // code pasted into a quoted string: its quotes and escapes end the string early.
    // Match Lua syntax parser phrases ("expected near", "expected (to close", "'=' expected"),
    // not tool errors containing the English word "expected" (e.g. tag mismatch or expect=N).
    if (has(msg, "expected near") or has(msg, "expected (to close") or has(
        msg,
        "'=' expected",
    ) or has(msg, "unexpected symbol") or has(
        msg,
        "syntax error near",
    ) or has(msg, "unfinished string")) {
        if (has(code, "\\\"") or has(code, "\\n")) {
            return prompts.STATIC.get(.long_brackets_for_code);
        }
    }
    // git log --format=%h|%s unquoted: the shell runs %s as a command
    if (has(msg, ": %") and has(msg, "command not found")) {
        return prompts.STATIC.get(.shell_unquoted_format);
    }
    for (
        [_][]const u8{
            "msg",
        },
    ) |t| {
        if (has(msg, try arena.print("{s}: command not found", .{t}))) {
            return arena.print(prompts.SCRIPT_NOT_SHELL_FMT, .{ t, t });
        }
    }
    // read(l) for each line of run{} text reaches its last line, the facts line
    if (has(msg, "([exit ") and has(msg, "cannot read")) {
        return prompts.STATIC.get(.read_exit_facts_line);
    }
    if (std.mem.startsWith(u8, msg, "[exit ") or has(msg, "\n[exit ")) {
        // cmd > build/x.log 2>&1 failed: its "(no output)" is in the file
        if (has(msg, "(no output)")) {
            const logs = try redirect_paths(arena, code);
            if (logs.len > 0) return arena.print(prompts.REDIRECT_OUTPUT_FMT, .{logs});
        }
        if (has(code, "run{") or has(code, "run(")) return prompts.STATIC.get(.run_nonzero_exit);
    }
    for ([_][]const u8{ "io", "os", "require" }) |g| {
        if (has(msg, try arena.print("(global '{s}')", .{g}))) {
            return prompts.STATIC.get(.no_io_os_require);
        }
    }
    if (non_table_index_hint(code, msg)) |h| return h;
    // read{...}.lines: a text string's "lines" is string.lines, a function
    if (has(msg, "attempt to index a function value (field 'lines')") or has(
        msg,
        "attempt to index a nil value (field 'items')",
    )) {
        return prompts.STATIC.get(.read_structured_default);
    }

    // json.parse/stringify and table.len/push/join/contains: other-language table fields
    if (quoted_after(msg, "attempt to call a nil value (field '")) |fname| {
        if (std.meta.stringToEnum(TableFieldMethod, fname)) |other| {
            const is_json = has(code, "json.");
            const is_table = has(code, "table.");
            switch (other) {
                .parse => if (is_json) return prompts.TABLE_FIELD_HINT.get(.json_parse),
                .stringify => if (is_json) return prompts.TABLE_FIELD_HINT.get(.json_stringify),
                .len, .length => if (is_table) return prompts.TABLE_FIELD_HINT.get(.table_len),
                .push, .append => if (is_table) return prompts.TABLE_FIELD_HINT.get(.table_push),
                .join => if (is_table) return prompts.TABLE_FIELD_HINT.get(.table_join),
                .contains, .includes => if (is_table) {
                    return prompts.TABLE_FIELD_HINT.get(.table_contains);
                },
            }
        }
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
            => prompts.STRING_HINT.get(.trim),
            .startswith,
            .starts_with,
            .has_prefix,
            => prompts.STRING_HINT.get(.startswith),
            .endswith,
            .ends_with,
            .has_suffix,
            => prompts.STRING_HINT.get(.endswith),
            .contains,
            .includes,
            => prompts.STRING_HINT.get(.contains),
            .split => prompts.STRING_HINT.get(.split),
        };
    }
    // for x in list do: a for-in loop takes an iterator
    if (has(msg, "attempt to call a table value") and has(msg, "for iterator")) {
        return prompts.STATIC.get(.for_in_table);
    }
    // subagent{}, workflow{}, json{}, re{}, mcp{}: namespace tables called directly
    if (quoted_after(msg, "attempt to call a table value (global '")) |tname| {
        if (std.meta.stringToEnum(prompts.NamespaceHint, tname)) |ns| {
            return prompts.NAMESPACE_HINT.get(ns);
        }
        return arena.print(prompts.TABLE_NOT_CALLABLE_FMT, .{ tname, tname, tname });
    }
    // check{...}.text: check returns ok first, then the text
    if (has(msg, "attempt to index a boolean value") and has(code, "check{")) {
        return prompts.STATIC.get(.check_returns_tuple);
    }
    // for i, l in string.lines(s): the iterator gives one value per line
    if (has(msg, "a nil value (local '") and has(
        code,
        "in string.lines(",
    ) and has_lines_pair(code)) {
        return prompts.STATIC.get(.string_lines_single_value);
    }
    // "x: " .. ok, where a call returned ok first (local ok, out = check{...})
    if (has(msg, "attempt to concatenate a boolean value")) {
        return prompts.STATIC.get(.concat_boolean);
    }
    // reprot{...}, grep{...}: a global that is no helper
    if (quoted_after(
        msg,
        "attempt to call a nil value (global '",
    )) |name| return unknown_global_hint(arena, name, known);
    if (quoted_after(msg, "attempt to index a nil value (global '")) |name| {
        const needle = try std.fmt.allocPrint(arena, "{s}.qid", .{name});
        if (has(code, needle)) {
            return "locals do not persist across codemode calls -- pass the literal qid string " ++
                "(e.g. qid=\"s1-xx\") or recompute in the same script";
        }
    }
    return "";
}

/// Hints for indexing non-table / multi-return helpers (`wait`, `skill`, `decision`,
/// `subagent.list`, `agent.status`, `claim`) and for querying Ymir planner entities via `db{}`.
fn non_table_index_hint(code: []const u8, msg: []const u8) ?[]const u8 {
    // db{target="planner", sql="... backlog|requests|lessons ..."} or legacy db{}
    const is_db_ctx = has(code, "db{") or has(code, "db.query{") or
        has(code, "target=\"planner\"") or has(code, "target='planner'") or
        has(code, "db=\"planner\"") or has(code, "db='planner'") or has(msg, "db_query");
    const is_db_err = has(msg, "no such table") or has(msg, "refused") or
        has(msg, "not allowed") or has(msg, "db_query");
    if (is_db_ctx and is_db_err and (has(code, "backlog") or has(code, "requests") or
        has(code, "lessons") or has(msg, "backlog") or has(msg, "requests") or
        has(msg, "lessons")))
    {
        return prompts.STATIC.get(.db_planner_entities);
    }

    const is_nil_index = has(msg, "attempt to index a nil value");
    const is_str_index = has(msg, "attempt to index a string value") or
        has(msg, "text has no field '");
    const is_num_index = has(msg, "attempt to index a number value");
    const is_bool_index = has(msg, "attempt to index a boolean value");
    if (!is_nil_index and !is_str_index and !is_num_index and !is_bool_index) return null;

    // 1. Direct nil provenance from the Lua VM (`X is nil: the result of <callee> at line N`).
    if (is_nil_index or is_str_index) {
        if (has(msg, "the result of wait ") or has(msg, "the result of wait{") or
            has(msg, "the result of wait("))
        {
            return prompts.STATIC.get(.wait_mail_not_table);
        }
        if (has(msg, "the result of skill ") or has(msg, "the result of skill{") or
            has(msg, "the result of skill("))
        {
            return prompts.STATIC.get(.skill_not_table);
        }
    }
    if (is_nil_index or is_num_index or is_str_index) {
        if (has(msg, "the result of decision ") or has(msg, "the result of decision{") or
            has(msg, "the result of decision("))
        {
            return prompts.STATIC.get(.decision_returns_tuple);
        }
    }
    if (is_nil_index) {
        if (has(msg, "the result of subagent.list") or has(msg, "the result of agent.status")) {
            return prompts.STATIC.get(.list_returns_tuple);
        }
    }

    // 2. Local variable assignment match when `(local 'name')` is named in the error.
    if (quoted_after(msg, "(local '")) |lname| {
        if ((is_nil_index or is_str_index) and local_assigned_from(code, lname, "wait", true)) {
            return prompts.STATIC.get(.wait_mail_not_table);
        }
        if ((is_nil_index or is_str_index) and local_assigned_from(code, lname, "skill", false)) {
            return prompts.STATIC.get(.skill_not_table);
        }
        if ((is_nil_index or is_num_index or is_str_index) and
            local_assigned_from(code, lname, "decision", false))
        {
            return prompts.STATIC.get(.decision_returns_tuple);
        }
        if (is_bool_index and local_assigned_from(code, lname, "claim", false)) {
            return prompts.STATIC.get(.claim_returns_bool);
        }
        if (is_nil_index and (local_assigned_from(code, lname, "subagent.list", false) or
            local_assigned_from(code, lname, "agent.status", false)))
        {
            return prompts.STATIC.get(.list_returns_tuple);
        }
    }

    // 3. Fallback: inline indexing (`wait{mail=true}.text`, `skill{...}.text`, `claim{...}.ok`,
    //    or `r.rows[1]` after `local r = subagent.list{}`).
    if ((is_nil_index or is_str_index) and has_bare_wait_mail(code)) {
        return prompts.STATIC.get(.wait_mail_not_table);
    }
    if ((is_nil_index or is_str_index) and has_bare_call(code, "skill")) {
        return prompts.STATIC.get(.skill_not_table);
    }
    if ((is_nil_index or is_num_index or is_str_index) and has_bare_call(code, "decision")) {
        return prompts.STATIC.get(.decision_returns_tuple);
    }
    if (is_bool_index and has_bare_call(code, "claim")) {
        return prompts.STATIC.get(.claim_returns_bool);
    }
    if (is_nil_index and (has(code, "subagent.list") or has(code, "agent.status"))) {
        return prompts.STATIC.get(.list_returns_tuple);
    }
    if (is_nil_index and has(msg, "is empty") and
        (has(msg, "the result of db") or has(msg, "the result of query")) and
        !has(code, "of=") and !has(code, "of =") and is_session_scoped_query(code))
    {
        return prompts.STATIC.get(.query_session_scope_empty);
    }
    return null;
}

/// True when `code` queries a session-tree-scoped Ymir entity or built-in DB without `of=`.
fn is_session_scoped_query(code: []const u8) bool {
    const markers = [_][]const u8{
        "from=\"runs\"",      "from='runs'",      "from = \"runs\"",      "from = 'runs'",
        "from=\"plans\"",     "from='plans'",     "from=\"steps\"",       "from='steps'",
        "from=\"reports\"",   "from='reports'",   "from=\"handoffs\"",    "from='handoffs'",
        "from=\"requests\"",  "from='requests'",  "from=\"events\"",      "from='events'",
        "from=\"mail\"",      "from='mail'",      "from=\"decisions\"",   "from='decisions'",
        "target=\"project\"", "target='project'", "target = \"project\"", "target = 'project'",
        "target=\"planner\"", "target='planner'", "target = \"planner\"", "target = 'planner'",
        "target=\"ymir\"",    "target='ymir'",    "target = \"ymir\"",    "target = 'ymir'",
        "db=\"project\"",     "db='project'",     "db = \"project\"",     "db = 'project'",
        "db=\"planner\"",     "db='planner'",     "db = \"planner\"",     "db = 'planner'",
        "db=\"ymir\"",        "db='ymir'",        "db = \"ymir\"",        "db = 'ymir'",
    };
    for (markers) |m| {
        if (has(code, m)) return true;
    }
    return false;
}

fn is_ident_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// True when `code` contains a bare call `callee{` or `callee(` (not preceded by `.` or ident).
fn has_bare_call(code: []const u8, callee: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.findPos(u8, code, pos, callee)) |at| : (pos = at + callee.len) {
        if (at > 0 and (is_ident_char(code[at - 1]) or code[at - 1] == '.')) continue;
        const after = std.mem.trimStart(u8, code[at + callee.len ..], " \t");
        if (after.len > 0 and (after[0] == '{' or after[0] == '(')) return true;
    }
    return false;
}

/// True when `code` contains a bare `wait{...}` / `wait(...)` that is not a run-ids wait.
fn has_bare_wait_mail(code: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.findPos(u8, code, pos, "wait")) |at| : (pos = at + 4) {
        if (at > 0 and (is_ident_char(code[at - 1]) or code[at - 1] == '.')) continue;
        const after = std.mem.trimStart(u8, code[at + 4 ..], " \t");
        if (after.len == 0 or (after[0] != '{' and after[0] != '(')) continue;
        // Skip `wait{ids=...}` which returns a table.
        const line_end = std.mem.findScalar(u8, after, '\n') orelse after.len;
        const slice = after[0..line_end];
        if (has(slice, "ids=") or has(slice, "ids =")) continue;
        return true;
    }
    return false;
}

/// True when a line in `code` assigns local `lname` from `callee{` or `callee(`.
/// When `skip_wait_ids` is true, ignores `wait{ids=...}` (which returns a table).
fn local_assigned_from(
    code: []const u8,
    lname: []const u8,
    callee: []const u8,
    skip_wait_ids: bool,
) bool {
    var it = std.mem.splitScalar(u8, code, '\n');
    while (it.next()) |line| {
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        // Ignore `==` comparisons.
        if (eq + 1 < line.len and line[eq + 1] == '=') continue;
        const lhs = std.mem.trim(u8, line[0..eq], " \t\r");
        // Check that `lname` is the assigned name (`local m` or `m`).
        const assigned = if (std.mem.startsWith(u8, lhs, "local "))
            std.mem.trim(u8, lhs["local ".len..], " \t")
        else
            lhs;
        if (!std.mem.eql(u8, assigned, lname)) continue;
        const rhs = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        if (!std.mem.startsWith(u8, rhs, callee)) continue;
        const after = std.mem.trimStart(u8, rhs[callee.len..], " \t");
        if (after.len == 0 or (after[0] != '{' and after[0] != '(')) continue;
        if (skip_wait_ids and (has(after, "ids=") or has(after, "ids ="))) continue;
        return true;
    }
    return false;
}
/// Other-language field names called on json.* or table.*.
const TableFieldMethod = enum {
    parse,
    stringify,
    len,
    length,
    push,
    append,
    join,
    contains,
    includes,
};

/// String functions of other languages a script calls as a method or a field.
const StringFunction = enum {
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
const OtherGlobal = enum {
    append,
    push,
    len,
    join,
    split,
    move,
    rename,
    copy,
    delete,
    del,
    unlink,
    rmdir,
    makedirs,
    mkdirp,
    symlink,
    hash,
    shasum,
    sha256sum,
    where,
    untar,
    zip,
};

/// A called global that is nil: a tool called without `tools.`, a function of another language,
/// or the closest helpers and tools.
fn unknown_global_hint(
    arena: Allocator,
    name: []const u8,
    known: []const []const u8,
) Allocator.Error![]const u8 {
    if (contains(known, name)) return arena.print(
        prompts.UNKNOWN_KNOWN_TOOL_FMT,
        .{ name, name, name },
    );
    if (std.mem.eql(u8, name, "resume") or std.mem.eql(u8, name, "continue")) {
        return prompts.RESUME_CONTROL_HINT;
    }
    if (contains(&HELPERS, name) or contains(&EXTRA_HELPERS, name)) return arena.print(
        prompts.UNKNOWN_KNOWN_TOOL_FMT,
        .{ name, name, name },
    );
    if (std.meta.stringToEnum(OtherGlobal, name)) |other| return switch (other) {
        .append, .push => prompts.OTHER_GLOBAL_HINT.get(.append),
        .len => prompts.OTHER_GLOBAL_HINT.get(.len),
        .join => prompts.OTHER_GLOBAL_HINT.get(.join),
        .split => prompts.OTHER_GLOBAL_HINT.get(.split),
        .move, .rename => prompts.OTHER_GLOBAL_HINT.get(.move),
        .copy => prompts.OTHER_GLOBAL_HINT.get(.copy),
        .delete, .del, .unlink, .rmdir => prompts.OTHER_GLOBAL_HINT.get(.delete),
        .makedirs, .mkdirp => prompts.OTHER_GLOBAL_HINT.get(.mkdir_p),
        .symlink => prompts.OTHER_GLOBAL_HINT.get(.symlink),
        .hash, .shasum, .sha256sum => prompts.OTHER_GLOBAL_HINT.get(.hash),
        .where => prompts.OTHER_GLOBAL_HINT.get(.where),
        .untar => prompts.OTHER_GLOBAL_HINT.get(.untar),
        .zip => prompts.OTHER_GLOBAL_HINT.get(.zip),
    };
    var near: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    for (1..NEAR_DISTANCE_MAX + 1) |d| {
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
        prompts.UNKNOWN_GLOBAL_NEAR_FMT,
        .{ name, near.items, name },
    );
    return arena.print(
        prompts.UNKNOWN_GLOBAL_HELPERS_FMT,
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

/// Closed set of Lua 5.4 reserved keywords that cannot be used as unquoted table keys.
const LuaKeyword = enum {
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

fn is_ident_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Detects an unquoted Lua reserved keyword used as a table key (`{in={...}}`, `{not=...}`,
/// `, end = 1`) on `line` when the parser reported a syntax error near that keyword or `=`.
fn lua_keyword_table_key(line: []const u8, msg: []const u8) ?LuaKeyword {
    const near = quoted_after(msg, "near '") orelse return null;
    const near_kw = std.meta.stringToEnum(LuaKeyword, near);
    const near_eq = near.len == 1 and near[0] == '=';
    if (near_kw == null and !near_eq) return null;

    var i: usize = 0;
    while (i < line.len) {
        const skipped = lua_skip(line, i);
        if (skipped > i) {
            i = skipped;
            continue;
        }
        const at_delim = i == 0 or line[i] == '{' or line[i] == ',' or line[i] == ';';
        if (!at_delim) {
            i += 1;
            continue;
        }
        var j: usize = if (i == 0 and line[0] != '{' and line[0] != ',' and line[0] != ';')
            0
        else
            i + 1;
        while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
        const word_start = j;
        while (j < line.len and is_ident_byte(line[j])) j += 1;
        if (j > word_start) {
            const word = line[word_start..j];
            if (std.meta.stringToEnum(LuaKeyword, word)) |kw| {
                var k = j;
                while (k < line.len and (line[k] == ' ' or line[k] == '\t')) k += 1;
                if (k < line.len and line[k] == '=' and
                    (k + 1 >= line.len or line[k + 1] != '='))
                {
                    if (near_eq or near_kw == kw) return kw;
                }
            }
        }
        i = @max(i + 1, j);
    }
    return null;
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

/// The index after the long bracket `[=*[ ... ]=*]` or `[=tag[ ... ]=tag]` at `i`; `i` when none.
fn long_end(code: []const u8, i: usize) usize {
    const open = Lexer.scan_long_open(code, i) orelse return i;
    return Lexer.skip_long_close(code, open) orelse code.len;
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

pub const Unfinished = struct {
    open: usize,
    delim: Lexer.LongDelim,
    body: usize,
    comment: bool,
};

/// The first long string or comment the code never closes, as Lua's lexer reads it.
pub fn long_unfinished(arena: Allocator, s: []const u8) Allocator.Error!?Unfinished {
    _ = arena;
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        const is_comment = ch == '-' and i + 1 < s.len and s[i + 1] == '-';
        if (is_comment) i += 2;
        if (Lexer.scan_long_open(s, i)) |open| {
            if (is_comment or ch == '[') {
                const end = Lexer.skip_long_close(s, open) orelse return .{
                    .open = i,
                    .delim = open.delim,
                    .body = open.body,
                    .comment = is_comment,
                };
                i = end;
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
/// The first closer-like token after `body` for a tagged long string `[=tag[...]=tag]` that no
/// matching `]=tag]` ends: `]=tag` missing its final `]` before `}`, `)`, `,`, `;`, newline or
/// EOF; `=tag]` missing its first `]`; or `]=other]` with a different tag.
pub fn long_tag_slip(s: []const u8, body: usize, tag: []const u8) ?Span {
    assert(tag.len > 0);
    var i = body;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '[' => if (Lexer.scan_long_open(s, i)) |open| {
                switch (open.delim) {
                    .level => |lvl| if (lvl >= 1) return null,
                    .tag => return null,
                }
            },
            ']' => {
                if (i + 1 >= s.len or s[i + 1] != '=') continue;
                var j = i + 2;
                while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '_')) j += 1;
                const seen = s[i + 2 .. j];
                if (seen.len == 0) continue;
                if (j < s.len and s[j] == ']') {
                    if (!std.mem.eql(u8, seen, tag)) return .{ .start = i, .end = j + 1 };
                } else if (std.mem.eql(u8, seen, tag)) {
                    if (j == s.len or s[j] == '}' or s[j] == ')' or s[j] == ',' or
                        s[j] == ';' or s[j] == '\n' or s[j] == '\r')
                    {
                        return .{ .start = i, .end = j };
                    }
                }
                i = j - 1;
            },
            '=' => {
                if (i > body and (s[i - 1] == ']' or s[i - 1] == '=')) continue;
                const end = i + 1 + tag.len;
                if (end < s.len and
                    std.mem.eql(u8, s[i + 1 .. end], tag) and
                    s[end] == ']')
                {
                    return .{ .start = i, .end = end + 1 };
                }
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
    switch (open.delim) {
        .level => |level| {
            const eq = try equals(arena, level);
            if (long_slip(code, open.body, level)) |slip| {
                return arena.print(
                    prompts.LONG_SLIP_FMT,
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
                prompts.LONG_UNFINISHED_FMT,
                .{ line_at(code, open.open), eq, eq, eq, eq },
            );
        },
        .tag => |tag| {
            const name = tag.slice();
            if (long_tag_slip(code, open.body, name)) |slip| {
                return arena.print(
                    prompts.LONG_TAG_SLIP_FMT,
                    .{
                        line_at(code, slip.start),
                        code[slip.start..slip.end],
                        name,
                        line_at(code, open.open),
                        name,
                        name,
                    },
                );
            }
            return arena.print(
                prompts.LONG_TAG_UNFINISHED_FMT,
                .{ line_at(code, open.open), name, name, name, name },
            );
        },
    }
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
pub const TimeoutKind = prompts.TimeoutKind;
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
        inline else => |k| std.fmt.allocPrint(
            arena,
            comptime prompts.TIMEOUT_ADVICE_FMT.get(k),
            .{limit_s},
        ),
    };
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
            "} (as in edit{path=p, lines={1, 2}, replace=[=[b]=]}).",
        try hint(
            arena,
            "edit{path='a',\nlocal x = 1",
            "[string \"codemode\"]:2: unexpected symbol near 'local'",
        ),
    );
    try testing.expectEqualStrings(
        "the ( that opens at line 1 (text() is not closed before the error: close it with ) (as " ++
            "in edit{path=p, lines={1, 2}, replace=[=[b]=]}).",
        try hint(arena, "text(\"a\"", "[string \"codemode\"]:1: ')' expected near <eof>"),
    );
    try testing.expect(
        open_bracket(
            "text(f(x))\nlocal y",
            "[string \"codemode\"]:2: syntax error near 'local'",
        ) == null,
    );
}

test "codemode hint: a field after a call's result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "line 1: a field of a call's result alone is no statement: put the field inside the " ++
            "call, text(f(x).text), not text(f(x)).text.",
        try hint(arena, "text(f(x)).text", "[string \"codemode\"]:1: syntax error near '.'"),
    );
}

test "codemode hint: an unknown global names the closest bare globals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "there is no lenn; the closest: ln, text, load. help(\"lenn\") or signature(name) " ++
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
        prompts.RESUME_CONTROL_HINT,
        try hint(
            arena,
            "resume{run=\"r1\", code=\"text(1)\"}",
            "[string \"codemode\"]:1: attempt to call a nil value (global 'resume')",
        ),
    );
    try testing.expectEqualStrings(
        "stat is not bound in this script; call help(\"stat\") or signature(\"stat\") to " ++
            "inspect available calls.",
        try hint(
            arena,
            "stat{path=\"a.zig\"}",
            "[string \"codemode\"]:1: attempt to call a nil value (global 'stat')",
        ),
    );
}

test "codemode hint: an unknown global with no near name lists the helpers in a fixed order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "there is no zzqqxxyyww: built-in helpers include text, print, store, load, claim, " ++
            "check, tests, headless, steps, gate, git, stacks, wait_for, procs, search, " ++
            "decision, me, parent, siblings, files, symbols, db, transcript, lines, signature, outcome, " ++
            "fmt; call help(\"...\") to search all calls.",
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
        "a non-zero exit is an error under expect=\"ok\": " ++
            "use run{cmd=..., expect=\"any\"} and inspect r.ok, r.exit, r.text, or r.tail.",
        try hint(arena, "run{cmd='false'}", "out\n[exit 1 · 2 ms]"),
    );
    try testing.expectEqualStrings(
        "the command sent its output to a file, so the error shows none: read why it failed " ++
            "with read{path=\"build/x.log\", tail=30} (or read{path=..., tail=30, match=\"error\"}).",
        try hint(
            arena,
            "run{cmd='make > build/x.log 2>&1'}",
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
        "git{} includes a diff stat (for a git flag use the command line: " ++
            "git{\"diff\", \"--stat\"} or git{\"show\", \"--stat\", \"HEAD\"}); " ++
            "git{staged=true, hunks=true} shows index-only changes; " ++
            "git{hunks=true, paths={\"src/a.c\"}} adds scoped patches. Use rev=\"HEAD\" for " ++
            "one commit or range=\"A..B\" for a range; help(\"git\") or signature(\"git\") " ++
            "lists all fields and git{args={...}, dir?}.",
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
        "a text result's .lines is the string method (for l in r:lines() do); " ++
            "read{path=..., lines={a,b}} returns a structured table directly with " ++
            ".lines, .first, .last, .total, and .text " ++
            "(with symbol= its .items give first and last).",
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

test "codemode hint: a one-bracket multi-line string" {
    try expect_hint(
        "x = [\nabc\n]",
        "[string \"codemode\"]:1: unexpected symbol near '['",
        &.{},
        "a multi-line string opens with two brackets and closes with the matching delimiter: " ++
            "[=[ ... ]=] or [=tag[ ... ]=tag].",
    );
}

test "codemode hint: an invalid long string delimiter" {
    try expect_hint(
        "x = [= a ]=",
        "[string \"codemode\"]:1: invalid long string delimiter near '[='",
        &.{},
        "a long string opens with [, the =s, then [ again: [=[ ... ]=] or [=tag[ ... ]=tag] " ++
            "(not [= ... ]=); its close matches the opener.",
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
            "its text with ]==] (if the text holds ]==], wrap it in a tagged raw string like " ++
            "[=raw[ ... ]=raw]).",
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
            "holds that bracket needs a tagged raw string, [=raw[ ... ]=raw] (or [=[ ... ]=]). " ++
            "Check the commas between table fields too.",
    );
}

test "codemode hint: a line that closes its long string more often than it opens one" {
    try expect_hint(
        "x = [[%]]+)]]",
        "[string \"codemode\"]:1: unexpected symbol near ']'",
        &.{},
        "line 1: the long string ends at its first ]], which its own text holds: use a tagged " ++
            "raw string [=raw[ ... ]=raw] (or [=[ ... ]=]).",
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
            "number keys text (t[\"\" .. n]).",
    );
}

test "codemode hint: a sparse JSON list" {
    try expect_hint(
        "store('k', {[3] = 1})",
        "store: sparse JSON array",
        &.{},
        "a list for JSON has no holes (no nil between t[1] and t[#t]): fill it in order, or use " ++
            "text keys (t[\"\" .. i]) for keys such as t[i + 10].",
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
        "lines, string.lines and gmatch return an iterator (a function), not a table: " ++
            "use the list read{path=p}.lines or s:split(\"\\n\"), then #t, t[i] and " ++
            "t:map(fn) work.",
    );
}

test "codemode hint: the tool call limit" {
    try expect_hint(
        "for _,f in ipairs(files) do read{path=f, whole=true} end",
        "tool call limit (65536)",
        &.{},
        "a script has a tool call limit: do many files in one call (grep{} over a folder, " ++
            "edit{glob=..., steps={{find=..., with=...}}}, one run{} with a loop), or split " ++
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
        "text that holds quotes, backslashes or several lines (code for replace, before, " ++
            "after or content) goes in long brackets, not in quotes: replace=[=e[...]=e] keeps " ++
            "it as it is, with real line breaks and no escapes.",
    );
}

test "codemode hint: an unquoted format string in the shell" {
    try expect_hint(
        "run{cmd='git log --format=%h|%s'}",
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
        "for l in string.lines(run{cmd=\"ls\"}) do read(l) end",
        "[string \"codemode\"]:40: read([exit 0 · 15 ms]): cannot read /tmp/w/[exit 0 · " ++
            "15 ms]: Not_Exist",
        &.{},
        "that path is the \"[exit 0 · N ms]\" line that ends run{} text: list " ++
            "files with grep{path=\"dir\", glob=\"*.ext\"} or skip lines that start " ++
            "with \"[exit\".",
    );
}

test "codemode hint: io, os and require" {
    const want = "io, os and require do not exist: use read{}, write{}, " ++
        "mv{}, cp{}, mkdir{}, rm{}, chmod{}, ln{}, touch{}, du{}, sha256{}, which{}, " ++
        "diff{}, tar{}, unzip{} or run{}.";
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
        "read{} returns a structured table " ++
            "{path, first, last, total, lines, text} (or {items} for symbol/outline/region); " ++
            "use r.text or text(r) for text output, and r.lines (list of strings, not " ++
            "{line,text} objects) for line data. grep{} returns {rows, paths, qid, total, text}.",
    );
}

test "codemode hint: string functions of other languages" {
    try expect_hint(
        "s:startswith('a')",
        "[string \"codemode\"]:1: attempt to call a nil value (method 'startswith')",
        &KNOWN,
        "Use s:starts_with(p) (literal prefix check).",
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
        "a for-in loop takes an iterator, not a table: write list:map(function(v) ... end), or " ++
            "t:entries():map(function(e) ... end) with e.key and e.value.",
    );
}

test "codemode hint: a field of check's boolean" {
    try expect_hint(
        "local r = check{paths={'a'}}\ntext(r.text)",
        "[string \"codemode\"]:2: attempt to index a boolean value (local 'r')",
        &.{},
        "check{...} returns one table {ok, report, items, text}: local r = check{...}; " ++
            "text(r); if not r.ok then ... end.",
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
        "a boolean joins text with .. (\"ok=\" .. ok); this error means a nil: check the " ++
            "table fields (r.text / r.report) instead of unpacking multiple values.",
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
        "Lua has no append: build a list with xs:map(fn); one value: table.insert(t, v).",
    );
    try expect_hint(
        "push(t, 1)",
        global_msg("push"),
        &KNOWN,
        "Lua has no append: build a list with xs:map(fn); one value: table.insert(t, v).",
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
        "gate3",
        "gate4",
        "gate22x",
    };
    // Distance 1: the helper gate, then the tools; the third name ends the list.
    try expect_hint(
        "gate2{}",
        global_msg("gate2"),
        &known,
        "there is no gate2; the closest: gate, gate3, gate4. help(\"gate2\") or " ++
            "signature(name) shows a call's fields.",
    );
    // A tool at distance 1 comes before a helper at distance 2.
    try expect_hint(
        "gate22{}",
        global_msg("gate22"),
        &known,
        "there is no gate22; the closest: gate22x, gate, gate3. help(\"gate22\") or " ++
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
        "for _,f in ipairs(files) do read{path=f, whole=true} end",
        "tool call limit (65536)",
        &.{},
    );
    try testing.expect(
        std.mem.find(u8, limit, "edit{glob=..., steps={{find=..., with=...}}}") != null,
    );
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
    const collect = "read{path=p}.lines";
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

/// Counts unmatched closing braces `}` outside Lua strings and comments; 0 when balanced or open.
fn extra_close_braces(code: []const u8) usize {
    var opens: usize = 0;
    var closes: usize = 0;
    var i: usize = 0;
    while (i < code.len) {
        const skipped = lua_skip(code, i);
        if (skipped > i) {
            i = skipped;
            continue;
        }
        if (code[i] == '{') {
            opens += 1;
        } else if (code[i] == '}') {
            closes += 1;
        }
        i += 1;
    }
    return if (closes > opens) closes - opens else 0;
}

fn has_query_prefix(msg: []const u8) bool {
    var rest = std.mem.trimStart(u8, msg, " \t\r\n");
    if (std.mem.startsWith(u8, rest, "[")) {
        if (std.mem.find(u8, rest, "]:")) |close| {
            const after = rest[close + 2 ..];
            var i: usize = 0;
            while (i < after.len and std.ascii.isDigit(after[i])) i += 1;
            if (i > 0 and i < after.len and after[i] == ':') {
                rest = std.mem.trimStart(u8, after[i + 1 ..], " \t");
            }
        }
    }
    if (std.mem.startsWith(u8, rest, "Error:")) {
        rest = std.mem.trimStart(u8, rest["Error:".len..], " \t");
    }
    return std.mem.startsWith(u8, rest, "query:") or
        std.mem.startsWith(u8, rest, "file_query:") or
        std.mem.startsWith(u8, rest, "git_query:") or
        std.mem.startsWith(u8, rest, "obs_query:") or
        std.mem.startsWith(u8, rest, "dep_graph:");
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
        .from => prompts.QUERY_FIELD_EXAMPLE.get(.from),
        .where => prompts.QUERY_FIELD_EXAMPLE.get(.where),
        .select => prompts.QUERY_FIELD_EXAMPLE.get(.select),
        .order => prompts.QUERY_FIELD_EXAMPLE.get(.order),
        .path, .paths, .files => prompts.QUERY_FIELD_EXAMPLE.get(.path),
        .limit, .offset => prompts.QUERY_FIELD_EXAMPLE.get(.limit),
        .@"continue", .cursor => prompts.QUERY_FIELD_EXAMPLE.get(.@"continue"),
        .group, .agg, .having => prompts.QUERY_FIELD_EXAMPLE.get(.group),
        .format => prompts.QUERY_FIELD_EXAMPLE.get(.format),
        .to, .pipe => prompts.QUERY_FIELD_EXAMPLE.get(.to),
        else => prompts.QUERY_FIELD_EXAMPLE.get(.default),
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
        .repo => arena.print(prompts.QUERY_ENTITY_REPO_FMT, .{entity}),
        .ast => prompts.QUERY_ENTITY_AST,
        .file => arena.print(prompts.QUERY_ENTITY_FILE_FMT, .{entity}),
        .git_window => arena.print(prompts.QUERY_ENTITY_GIT_WINDOW_FMT, .{entity}),
        .git_path => prompts.QUERY_ENTITY_GIT_PATH,
        .git_symbol_history => prompts.QUERY_ENTITY_GIT_SYMBOL_HISTORY,
        .git_plain => arena.print(prompts.QUERY_ENTITY_PLAIN_FMT, .{entity}),
        .obs_logs => prompts.QUERY_ENTITY_OBS_LOGS,
        .plain => arena.print(prompts.QUERY_ENTITY_PLAIN_FMT, .{entity}),
    };
}

fn query_example_for_op(op: QueryOp) []const u8 {
    return switch (op) {
        .in => prompts.QUERY_OP_EXAMPLE.get(.in),
        .not_in => prompts.QUERY_OP_EXAMPLE.get(.not_in),
        .ne => prompts.QUERY_OP_EXAMPLE.get(.ne),
        .ge => prompts.QUERY_OP_EXAMPLE.get(.ge),
        .le => prompts.QUERY_OP_EXAMPLE.get(.le),
        .gt => prompts.QUERY_OP_EXAMPLE.get(.gt),
        .lt => prompts.QUERY_OP_EXAMPLE.get(.lt),
        .like => prompts.QUERY_OP_EXAMPLE.get(.like),
        .contains => prompts.QUERY_OP_EXAMPLE.get(.contains),
        .icontains => prompts.QUERY_OP_EXAMPLE.get(.icontains),
        .prefix => prompts.QUERY_OP_EXAMPLE.get(.prefix),
        .suffix => prompts.QUERY_OP_EXAMPLE.get(.suffix),
        .between => prompts.QUERY_OP_EXAMPLE.get(.between),
        .null => prompts.QUERY_OP_EXAMPLE.get(.null),
        .eq, .any, .not => prompts.QUERY_OP_EXAMPLE.get(.eq),
    };
}

fn query_hint(arena: Allocator, code: []const u8, msg: []const u8) Allocator.Error!?[]const u8 {
    const is_query_ctx = has_query_prefix(msg) or
        has(msg, "unknown query field") or has(msg, "unknown entity") or
        is_ast_query_error(msg) or
        has(code, "files{") or has(code, "files(") or
        has(code, "symbols{") or has(code, "symbols(") or
        has(code, "db{") or has(code, "db(");
    if (!is_query_ctx) return null;
    // The error already repeats the model's call with the fault fixed; a second, generic
    // Next step would contradict it.
    if (has(msg, "\nNext step: files{") or has(msg, "\nNext step: symbols{") or
        has(msg, "\nNext step: db{") or has(msg, "\nNext step: query{")) return null;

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
            return try arena.print(prompts.QUERY_EXPIRED_QID_FMT, .{id});
        }
        return prompts.QUERY_STATIC.get(.expired_qid);
    }

    // 2. Mixed SQL/repo batch or virtual table batch.
    if (has(msg, "mixed SQL and repo items in queries batch")) {
        return prompts.QUERY_STATIC.get(.mixed_batch);
    }
    if (has(msg, "virtual tables (file/graph/git/obs) do not support")) {
        return prompts.QUERY_STATIC.get(.virtual_table_batch);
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
                    prompts.QUERY_UNKNOWN_FIELD_USE_FMT,
                    .{ name, @tagName(canon), query_example_for_field(canon) },
                );
            }
            if (closest_name(name, &QUERY_FIELD_NAMES)) |near| {
                const canon = std.meta.stringToEnum(QueryField, near) orelse .from;
                return try arena.print(
                    prompts.QUERY_UNKNOWN_FIELD_CLOSEST_FMT,
                    .{ name, near, query_example_for_field(canon) },
                );
            }
            return try arena.print(prompts.QUERY_UNKNOWN_FIELD_NAME_FMT, .{name});
        }
        return prompts.QUERY_STATIC.get(.unknown_field);
    }

    // 4. Invalid order field or syntax.
    if (has(msg, "invalid order") or has(msg, "order must be") or has(msg, "unknown order") or
        has(msg, "order is a field name") or has(msg, "order is empty") or
        has(msg, "order is a list"))
    {
        return prompts.QUERY_STATIC.get(.invalid_order);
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
            return try arena.print(prompts.QUERY_UNKNOWN_COLUMN_FMT, .{ col, tbl, tbl });
        }
        return try arena.print(prompts.QUERY_UNKNOWN_SELECTED_COLUMNS_FMT, .{ tbl, tbl });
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
                    prompts.QUERY_UNKNOWN_ENTITY_CLOSEST_FMT,
                    .{ name, sugg, try query_example_for_entity(arena, sugg) },
                );
            }
            return try arena.print(prompts.QUERY_UNKNOWN_ENTITY_NAME_FMT, .{name});
        }
        return prompts.QUERY_STATIC.get(.unknown_entity);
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
                    prompts.QUERY_UNKNOWN_OP_CLOSEST_FMT,
                    .{ op, @tagName(canon), query_example_for_op(canon) },
                );
            }
            return try arena.print(prompts.QUERY_UNKNOWN_OP_NAME_FMT, .{op});
        }
        return prompts.QUERY_STATIC.get(.unknown_operator);
    }
    if (has(msg, "unknown agg") or has(msg, "invalid \"agg\"") or has(msg, "invalid agg")) {
        return prompts.QUERY_STATIC.get(.invalid_agg);
    }
    if (has(msg, "unknown format")) {
        return prompts.QUERY_STATIC.get(.unknown_format);
    }

    // 8. Missing `from`, invalid AST query, or parse/schema errors.
    if (has(msg, "query: from is required") or has(msg, "missing \"from\"")) {
        return prompts.QUERY_STATIC.get(.missing_from);
    }
    if (is_ast_query_error(msg)) {
        return prompts.QUERY_STATIC.get(.invalid_ast);
    }
    if (has_query_prefix(msg)) {
        const line_end = std.mem.findScalar(u8, msg, '\n') orelse msg.len;
        const first = std.mem.trim(u8, msg[0..line_end], " \t\r");
        const clean = if (std.mem.startsWith(u8, first, "Error: "))
            first["Error: ".len..]
        else
            first;
        return try arena.print(prompts.QUERY_FALLBACK_FMT, .{clean});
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
    try testing.expect(std.mem.find(u8, qid_hint, "r:next()") != null);

    // Mixed SQL/repo batch
    const mixed_hint = try hint_for(
        arena,
        "query{queries={}}",
        "query: mixed SQL and repo items in queries batch are not supported",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, mixed_hint, "Error: "));
    try testing.expect(std.mem.find(u8, mixed_hint, "Next step: ") != null);
    try testing.expect(std.mem.find(u8, mixed_hint, "run separate calls") != null);

    // Wrong entity: fuzzy match + semantic mistake + unknown fallback
    const fuzzy_entity = try hint_for(
        arena,
        "query{from='symbolz'}",
        "query: unknown entity 'symbolz'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, fuzzy_entity, "Error: "));
    try testing.expect(std.mem.find(u8, fuzzy_entity, "closest: 'symbols'") != null);
    try testing.expect(std.mem.find(u8, fuzzy_entity, "Next step: db{from=\"symbols\"") != null);

    const semantic_entity = try hint_for(
        arena,
        "query{from='functions'}",
        "Error: query: unknown table 'functions'.",
        &.{},
    );
    try testing.expect(std.mem.find(u8, semantic_entity, "closest: 'symbols'") != null);
    try testing.expect(
        std.mem.find(u8, semantic_entity, "Next step: db{from=\"symbols\"") != null,
    );

    const entity_hint = try hint_for(
        arena,
        "query{from='bogus'}",
        "query: unknown entity 'bogus'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, entity_hint, "Error: "));
    try testing.expect(std.mem.find(u8, entity_hint, "Next step: read{path=\"run.log\"") != null);
    try testing.expect(std.mem.find(u8, entity_hint, "contract(\"db\")") != null);

    // Unknown fields: table=, filter=, fields=, sort=, order_by=, and typo whre=
    const field_cases = [_]struct { bad: []const u8, want_sugg: []const u8, want_next: []const u8 }{
        .{ .bad = "table", .want_sugg = "use 'from'", .want_next = "from=\"runs\"" },
        .{ .bad = "filter", .want_sugg = "use 'where'", .want_next = ":where{state=" },
        .{ .bad = "fields", .want_sugg = "use 'select'", .want_next = "select={" },
        .{ .bad = "sort", .want_sugg = "use 'order'", .want_next = ":order_by(\"-created\")" },
        .{ .bad = "order_by", .want_sugg = "use 'order'", .want_next = ":order_by(\"-created\")" },
        .{ .bad = "whre", .want_sugg = "closest: 'where'", .want_next = ":where{state=" },
    };
    for (field_cases) |case| {
        const msg = try arena.print("query: unknown field {s}; fields: from, where", .{case.bad});
        const got = try hint_for(arena, "query{}", msg, &.{});
        try testing.expect(std.mem.startsWith(u8, got, "Error: "));
        try testing.expect(std.mem.find(u8, got, case.want_sugg) != null);
        try testing.expect(std.mem.find(u8, got, "Next step: ") != null);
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
        std.mem.find(u8, order_hint, "Next step: db{from=\"runs\"}:order_by(\"-created\")") != null,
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
    try testing.expect(std.mem.find(u8, op_neq, "Next step: db{") != null);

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
    try testing.expect(std.mem.find(u8, missing_from, "Next step: db{from=\"runs\"") != null);

    const bad_ast = try hint_for(
        arena,
        "query{from='ast', lang='zig', match='(nope)'}",
        "invalid AST query: unknown node kind 'nope'",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, bad_ast, "Error: "));
    try testing.expect(std.mem.find(u8, bad_ast, "Next step: symbols{path=\"src\"") != null);

    const parse_err = try hint_for(
        arena,
        "query{from='runs', limit=99999}",
        "query: limit must be 1..200",
        &.{},
    );
    try testing.expect(std.mem.startsWith(u8, parse_err, "Error: query: limit must be 1..200"));
    try testing.expect(std.mem.find(u8, parse_err, "Next step: files{path=") != null);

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
        std.mem.find(u8, ymir_cots, "Next step: db{from=\"runs\"}:limit(5)") != null,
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
        std.mem.find(u8, ymir_stat, "Next step: db{from=\"runs\"}:limit(5)") != null,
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
        std.mem.find(u8, ymir_rel, "Next step: db{from=\"plans\"}:limit(5)") != null,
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
        std.mem.find(u8, rel_col, "Next step: db{from=\"plans\"}:limit(5)") != null,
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
    try testing.expect(std.mem.find(u8, file_op, "Next step: db{from=\"runs\"") != null);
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
        try testing.expect(std.mem.find(u8, got, "Next step: symbols{path=\"src\"") != null);
    }

    // symbol_history recovery example includes required symbol=.
    const sym_hist = try hint_for(
        arena,
        "query{from='symbol_histor'}",
        "query: unknown entity 'symbol_histor'",
        &.{},
    );
    try testing.expect(std.mem.find(u8, sym_hist, "closest: 'symbol_history'") != null);
    try testing.expect(std.mem.find(u8, sym_hist, "git{\"log\", \"-L\"") != null);
    try testing.expect(std.mem.find(u8, sym_hist, ":main:src/main.zig") != null);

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
    try testing.expect(std.mem.find(u8, dep_err, "Next step: files{path=") != null);

    const having_op = try hint_for(
        arena,
        "query{from='runs', group='state', agg={n='count'}, having={n={gte=2}}}",
        "query: unknown having operator 'gte'",
        &.{},
    );
    try testing.expect(std.mem.find(u8, having_op, "closest: 'ge'") != null);
    try testing.expect(std.mem.find(u8, having_op, "Next step: files{") != null);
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

test "codemode hint: Lua reserved keywords as unquoted table keys get dedicated hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // {in={...}} even when the script also contains \" or \n (must NOT fall through to [=[...]=]).
    const in_hint = try hint(
        arena,
        "local q = query{from=\"runs\", where={state={in={\"a\",\"b\"}}}}\nlocal s = \"x\\ny\"",
        "[string \"codemode\"]:1: unexpected symbol near 'in'",
    );
    try testing.expect(std.mem.find(u8, in_hint, "[\"in\"]={...}") != null);
    try testing.expect(std.mem.find(u8, in_hint, "one_of={...}") != null);
    try testing.expect(std.mem.find(u8, in_hint, "long brackets") == null);

    // {not={...}} triggers unexpected symbol near '=' in Lua 5.4.
    const not_hint = try hint(
        arena,
        "local q = query{from=\"runs\", where={not={state=\"failed\"}}}",
        "[string \"codemode\"]:1: unexpected symbol near '='",
    );
    try testing.expect(std.mem.find(u8, not_hint, "[\"not\"]={...}") != null);

    // Other Lua reserved keyword table keys (e.g. {end=1}).
    const end_hint = try hint(
        arena,
        "local t = {end = 1}",
        "[string \"codemode\"]:1: unexpected symbol near 'end'",
    );
    try testing.expect(std.mem.find(u8, end_hint, "[\"end\"]=") != null);

    // Multi-line table with unquoted keyword key.
    const ml_hint = try hint(
        arena,
        "local q = query{\n  where = {\n    in = {\"a\"},\n  }\n}",
        "[string \"codemode\"]:3: unexpected symbol near 'in'",
    );
    try testing.expect(std.mem.find(u8, ml_hint, "[\"in\"]={...}") != null);

    // Non-table-key local multi-assign still keeps its own hint.
    const local_hint = try hint(
        arena,
        "local a = 1, b = 2",
        "[string \"codemode\"]:1: unexpected symbol near '='",
    );
    try testing.expect(std.mem.find(u8, local_hint, "reserved keyword") == null);

    // Order syntax error from subagent/query.zig routes to invalid_order hint.
    const ord_hint = try hint(
        arena,
        "query{from=\"messages\", order={desc=\"id\"}}",
        "query: order is a field name or a list of them; use order=\"-id\" or order={\"-id\"}",
    );
    try testing.expect(std.mem.find(u8, ord_hint, ":order_by(\"-field\")") != null);
}

test "codemode hint: has_query_prefix ignores query: in body and extra close brace gets hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Item 11: done{} error mentioning "query:" in its body must NOT receive a query{} hint.
    try testing.expect(!has_query_prefix("done: summary mentions query: runs"));
    try testing.expect(!has_query_prefix("[string \"codemode\"]:4: done: bad (see query: foo)"));
    try testing.expect(has_query_prefix("query: unknown field foo"));
    try testing.expect(
        has_query_prefix("[string \"codemode\"]:2: Error: query: unknown field foo"),
    );
    try testing.expect(has_query_prefix("Error: file_query: missing path"));
    const done_hint = try hint(
        arena,
        "done{status=\"pass\", summary=\"checked query: runs\"}",
        "[string \"codemode\"]:1: done: missing required checks field (note: query: ok)",
    );
    try testing.expect(std.mem.find(u8, done_hint, "query{from=\"files\"") == null);

    // Item 14: extra closing brace '}' after trailing comma in table gets dedicated hint.
    const brace_hint = try hint(
        arena,
        "edit{path=t, line=108, after=[=[const x = {1};]=], }}",
        "[string \"codemode\"]:1: syntax error near ','",
    );
    try testing.expect(std.mem.find(u8, brace_hint, "1 '}' more than '{'") != null);
    try testing.expect(std.mem.find(u8, brace_hint, "remove the extra '}'") != null);

    // Balanced braces with near ',' do NOT trigger extra close brace hint.
    const balanced_hint = try hint(
        arena,
        "local x = {a = 1, , b = 2}",
        "[string \"codemode\"]:1: unexpected symbol near ','",
    );
    try testing.expect(std.mem.find(u8, balanced_hint, "more than '{'") == null);
}

test "codemode hint: outcome stop does not trigger long-brackets hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const h = try hint(
        arena,
        "local r = run{cmd=\"zig build check\"}\n" ++
            "text(\"exit=\" .. r.exit .. \"\\n\")\n" ++
            "local r2 = run{cmd=\"zig build test\"}",
        "line 1: run failed (expected ok); local r2 = run{cmd=\"zig build test\"} not run",
    );
    try testing.expect(std.mem.find(u8, h, "long brackets") == null);
    try testing.expect(std.mem.find(u8, h, "expect=\"any\"") != null);
}

test "codemode hint: built-in function indexed, namespace table called, and json/table methods" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Global built-in function indexed like a namespace: never emit iterator hint.
    const h_fn = try hint(
        arena,
        "local r = read.file{path='a.zig'}",
        "[string \"codemode\"]:1: attempt to index a function value (global 'read')",
    );
    try testing.expect(std.mem.find(u8, h_fn, "built-in function") != null);
    try testing.expect(std.mem.find(u8, h_fn, "call read{...} directly") != null);
    try testing.expect(std.mem.find(u8, h_fn, "iterator") == null);

    // Global `lines` still gets the iterator hint.
    const h_lines = try hint(
        arena,
        "local x = lines[1]",
        "[string \"codemode\"]:1: attempt to index a function value (global 'lines')",
    );
    try testing.expect(std.mem.find(u8, h_lines, "return an iterator") != null);

    // Local non-iterator function indexed does not falsely claim lines()/gmatch().
    const h_local_fn = try hint(
        arena,
        "local fn = function() end\nreturn fn.x",
        "[string \"codemode\"]:2: attempt to index a function value (local 'fn')",
    );
    try testing.expect(std.mem.find(u8, h_local_fn, "fn is a function, not a table") != null);

    // Non-callable namespace tables called directly.
    const h_sub = try hint(
        arena,
        "subagent{task='x'}",
        "[string \"codemode\"]:1: attempt to call a table value (global 'subagent')",
    );
    try testing.expect(std.mem.find(u8, h_sub, "subagent.code") != null);
    const h_json = try hint(
        arena,
        "json('{}')",
        "[string \"codemode\"]:1: attempt to call a table value (global 'json')",
    );
    try testing.expect(std.mem.find(u8, h_json, "json.decode") != null);

    // Cross-language json.* and table.* field names.
    const h_parse = try hint(
        arena,
        "local x = json.parse(s)",
        "[string \"codemode\"]:1: attempt to call a nil value (field 'parse')",
    );
    try testing.expect(std.mem.find(u8, h_parse, "json.decode") != null);
    const h_push = try hint(
        arena,
        "table.push(t, 1)",
        "[string \"codemode\"]:1: attempt to call a nil value (field 'push')",
    );
    try testing.expect(std.mem.find(u8, h_push, "table.insert") != null);
}

test "codemode hint: grep regex parse error suggests regex=false instead of long brackets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const h = try hint(
        arena,
        "local g = grep{pattern=\".icon(\", path=\"ui/app\"}\nprint(\"a\\nb\")",
        "search failed: regex parse error in \".icon(\": unexpected end " ++
            "(an unclosed [, ( or {, or a trailing \\?)",
    );
    try testing.expect(std.mem.find(u8, h, "regex=false") != null);
    try testing.expect(std.mem.find(u8, h, "long brackets") == null);
}

test "codemode hint: edit tag mismatch with expected does not trigger long brackets hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const h = try hint(
        arena,
        "edit{path=\"a.zig\", lines={\"1#aa\", \"2#bb\"}, replace=\"x\\ny\"}",
        "edit: end line 2 tag mismatch in a.zig (expected #bb, disk has #cc)",
    );
    try testing.expect(std.mem.find(u8, h, "long brackets") == null);
}

test "codemode hint: wait{mail=true} nil or string index gives dedicated non-table hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Nil return (timeout / no mail) with VM nil provenance.
    const h_nil = try hint(
        arena,
        "local m = wait{mail=true}\ntext(m.text)",
        "[string \"codemode\"]:2: attempt to index a nil value (local 'm')\n" ++
            "m is nil: the result of wait at line 1",
    );
    try testing.expect(std.mem.find(
        u8,
        h_nil,
        "wait{mail=true} returns {woke, text, why?}; ",
    ) != null);

    // 2. Nil return with streamed empty code still matches via provenance.
    const h_stream = try hint(
        arena,
        "",
        "[string \"codemode\"]:2: attempt to index a nil value (local 'm')\n" ++
            "m is nil: the result of wait at line 1",
    );
    try testing.expect(std.mem.find(
        u8,
        h_stream,
        "wait{mail=true} returns {woke, text, why?}; ",
    ) != null);

    // 3. String return (mail arrived) indexed as a table.
    const h_str = try hint(
        arena,
        "local m = wait{mail=true}\ntext(m.text)",
        "[string \"codemode\"]:2: attempt to index a string value (local 'm')",
    );
    try testing.expect(std.mem.find(
        u8,
        h_str,
        "wait{mail=true} returns {woke, text, why?}; ",
    ) != null);

    // 4. subagent.wait{ids=...} returns a table and must not trigger the mail wait hint.
    const h_sub = try hint(
        arena,
        "local w = subagent.wait{ids={\"r1\"}}\ntext(w.missing.x)",
        "[string \"codemode\"]:2: attempt to index a nil value (field 'missing')",
    );
    try testing.expect(std.mem.find(u8, h_sub, "wait{mail=true}") == null);
}

test "codemode hint: non-table helper indexing and planner db queries give targeted hints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const h_skill = try hint(
        arena,
        "local s = skill{load=\"zig-lang\"}\ntext(s.text)",
        "[string \"codemode\"]:2: attempt to index a string value (local 's')",
    );
    try testing.expect(std.mem.find(
        u8,
        h_skill,
        "skill{load=...} returns a status string",
    ) != null);

    const h_dec = try hint(
        arena,
        "local d = decision{what=\"x\", why=\"y\", evidence=\"z\"}\ntext(d.text)",
        "[string \"codemode\"]:2: attempt to index a number value (local 'd')",
    );
    try testing.expect(std.mem.find(u8, h_dec, "local id, out = decision{...}") != null);

    const h_list = try hint(
        arena,
        "local r = subagent.list{}\ntext(r.rows[1])",
        "[string \"codemode\"]:2: attempt to index a nil value (field 'rows')",
    );
    try testing.expect(std.mem.find(u8, h_list, "local rows, out = subagent.list{}") != null);

    const h_claim = try hint(
        arena,
        "local c = claim{paths={\"a.zig\"}}\ntext(c.ok)",
        "[string \"codemode\"]:2: attempt to index a boolean value (local 'c')",
    );
    try testing.expect(std.mem.find(u8, h_claim, "claim{paths={...}} returns true") != null);

    const h_db = try hint(
        arena,
        "db{name=\"planner\", sql=\"SELECT * FROM backlog\"}",
        "db_query: no such table: backlog",
    );
    try testing.expect(std.mem.find(
        u8,
        h_db,
        "db{from=\"backlog\"|\"requests\"|\"lessons\"}",
    ) != null);
}
test "codemode hint: empty session-scoped query nil-index explains session tree scope and of=" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty_msg =
        "[string \"codemode\"]:2: attempt to index a nil value (field '?')\n" ++
        "rs.rows[1] is nil: rs.rows has no entry 1; rs.rows is empty\n" ++
        "rs is a text result: the result of query at line 1";

    const h_runs = try hint(
        arena,
        "local rs=query{from=\"runs\",order=\"-created\",limit=3}\nlocal id=rs.rows[1].id",
        empty_msg,
    );
    try testing.expect(std.mem.find(u8, h_runs, "scoped to your own session tree") != null);
    try testing.expect(std.mem.find(u8, h_runs, "of=\"<session_id>\"") != null);

    const h_proj = try hint(
        arena,
        "local rs=query{db=\"project\",sql=\"SELECT id FROM run LIMIT 3\"}\n" ++
            "local id=rs.rows[1].id",
        empty_msg,
    );
    try testing.expect(std.mem.find(u8, h_proj, "scoped to your own session tree") != null);

    // Already passing of= or querying repo files must not trigger the session-scope hint.
    const h_with_of = try hint(
        arena,
        "local rs=query{from=\"runs\",of=\"s_abc\",limit=3}\nlocal id=rs.rows[1].id",
        empty_msg,
    );
    try testing.expect(std.mem.find(u8, h_with_of, "scoped to your own session tree") == null);

    const h_files = try hint(
        arena,
        "local rs=query{from=\"files\",path=\"src\"}\nlocal p=rs.rows[1].path",
        empty_msg,
    );
    try testing.expect(std.mem.find(u8, h_files, "scoped to your own session tree") == null);
}

test "codemode hint: lua_skip and long_hint handle tagged raw strings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const s = "local x = [=wf[ { ( [=[ ]=] ]=wf]\nlocal y = 1";
    try testing.expectEqual(@as(usize, 33), lua_skip(s, 10));

    const h = try hint(
        arena,
        "local s = [=wf[hello\nreturn s",
        "[string \"codemode\"]:1: unfinished long string (starting at line 1) near <eof>",
    );
    try testing.expect(
        std.mem.find(u8, h, "opens a [=wf[ long string that no ]=wf] closes") != null,
    );

    const h_drop = try hint(
        arena,
        "edit{path=\"a.zig\",line=1,after=[=e[\nfoo\n}]=e}\n",
        "[string \"codemode\"]:4: unfinished long string (starting at line 1) near <eof>",
    );
    try testing.expect(
        std.mem.find(
            u8,
            h_drop,
            "line 3: ]=e does not close the [=e[ string of line 1: close it with ]=e]",
        ) != null,
    );

    const h_mismatch = try hint(
        arena,
        "local s = [=edit[\nhello\n]=ed]\n",
        "[string \"codemode\"]:4: unfinished long string (starting at line 1) near <eof>",
    );
    try testing.expect(
        std.mem.find(
            u8,
            h_mismatch,
            "line 3: ]=ed] does not close the [=edit[ string of line 1: close it with ]=edit]",
        ) != null,
    );
}
test "codemode hint: OOM, re.find table-arg, and cross-call qid hints" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const h_oom = try hint(arena, "return 1", "not enough memory");
    try testing.expect(std.mem.find(u8, h_oom, "Lua VM memory limit") != null);

    const h_tbl = try hint(
        arena,
        "local m = re.find_all(s, '(a)(b)')[1]; re.find(m, 'x')",
        "re.find: subject and pattern must be strings, got table and string",
    );
    try testing.expect(std.mem.find(u8, h_tbl, "caps[]") != null);

    const h_no_fa = try hint(
        arena,
        "re.find(row, 'x')",
        "re.find: subject and pattern must be strings, got table and string",
    );
    try testing.expect(std.mem.find(u8, h_no_fa, "caps[]") == null);

    const h_qid = try hint(
        arena,
        "edit{qid=refs.qid, find='a', with='b'}",
        "attempt to index a nil value (global 'refs')",
    );
    try testing.expect(std.mem.find(u8, h_qid, "literal qid string") != null);
    const h_refind = try hint(
        arena,
        "local k, v = re.find(s, 'a=(b)'); return v:starts_with('b')",
        "attempt to index a number value (local 'v')",
    );
    try testing.expect(std.mem.find(u8, h_refind, "re.match(s, pat)") != null);
}
