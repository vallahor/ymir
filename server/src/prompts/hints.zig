//! Pure-data model-facing hint prose and templates for codemode errors, shell hints, root bash
//! hints, lesson hints, and scout missing-path hints. Zero runtime or server dependencies.

const std = @import("std");
const guides = @import("guides.zig");

pub const codemode = struct {
    /// Static codemode error hints with no runtime format arguments.
    pub const Static = enum {
        git_unknown_field,
        git_range_or_show_log,
        plan_unsupported_field,
        text_result_lines,
        syntax_slash_comment,
        syntax_plus_plus,
        syntax_js_decl,
        syntax_python_def,
        syntax_import,
        syntax_arrow,
        syntax_lua_keyword_in,
        syntax_lua_keyword_not,
        method_args_expected,
        multiline_string_open,
        invalid_long_string_delim,
        join_alone,
        json_object_keys,
        json_sparse_array,
        string_lines_index,
        iterator_not_table,
        tool_call_limit,
        return_last_statement,
        grep_regex_literal,
        long_brackets_for_code,
        shell_unquoted_format,
        read_exit_facts_line,
        run_nonzero_exit,
        outcome_stop,
        no_io_os_require,
        read_structured_default,
        for_in_table,
        check_returns_tuple,
        string_lines_single_value,
        concat_boolean,
        wait_mail_not_table,
        skill_not_table,
        decision_returns_tuple,
        list_returns_tuple,
        claim_returns_bool,
        db_planner_entities,
        query_session_scope_empty,
    };

    pub const STATIC = std.enums.EnumArray(Static, []const u8).init(.{
        .git_unknown_field = "git{} includes a diff stat (for a git flag use the command " ++
            "line: git{\"diff\", \"--stat\"} or git{\"show\", \"--stat\", \"HEAD\"}); " ++
            "git{staged=true, hunks=true} shows index-only changes; " ++
            "git{hunks=true, paths={\"src/a.c\"}} adds scoped patches. " ++
            "Use rev=\"HEAD\" for one commit or range=\"A..B\" for a range; help(\"git\") or " ++
            "signature(\"git\") lists all fields and git{args={...}, dir?}.",
        .git_range_or_show_log = "git{paths={\"src/a.c\"}, hunks=true} is the uncommitted " ++
            "change against HEAD; rev=\"HEAD\" is one commit; range=\"A..B\" takes two refs; " ++
            "log=N is its own call (git{log=3}); show=\"REV:PATH\" reads a file at a commit.",
        .plan_unsupported_field = "signature(\"plan\") lists action-specific fields. A create " ++
            "step is {title=\"...\" (required), summary?=\"...\", accept?={\"...\"} (a list)}, " ++
            "not description/acceptance/check/verify; updating step=N uses brief, not summary. " ++
            "No owner field: use who where supported. Entries do not close steps; the host " ++
            "closes a step from the child's typed done{} result.",
        .text_result_lines = "a text result's .lines is the string method (for l in r:lines() " ++
            "do); read{path=..., lines={a,b}} returns a structured table directly with " ++
            ".lines, .first, .last, .total, and .text " ++
            "(with symbol= its .items give first and last).",
        .syntax_slash_comment = "Error: Lua syntax error (// comment).\n" ++
            "Next step: replace // with -- for line comments in Lua.",
        .syntax_plus_plus = "Error: Lua syntax error (++ is not a Lua operator).\n" ++
            "Next step: use .. to join strings (or raw [=[...]=] for multi-line text), " ++
            "and i = i + 1 to increment.",
        .syntax_js_decl = "Error: Lua syntax error (const/let/var declaration).\n" ++
            "Next step: declare variables with local x = ... in Lua.",
        .syntax_python_def = "Error: Lua syntax error (Python def).\n" ++
            "Next step: define functions with local function name(args) ... end.",
        .syntax_import = "Error: Lua syntax error (import is not Lua; no require/io/os).\n" ++
            "Next step: call built-in helpers " ++
            "(files{}, symbols{}, db{}, read{}, stat{}, disk_free{}) directly.",
        .syntax_arrow = "Error: Lua syntax error (arrow function =>).\n" ++
            "Next step: write function(x) return ... end in Lua.",
        .syntax_lua_keyword_in = "in is a Lua reserved keyword and cannot be an unquoted " ++
            "table key: use one_of={...} or quote it as [\"in\"]={...}.",
        .syntax_lua_keyword_not = "not is a Lua reserved keyword and cannot be an unquoted " ++
            "table key: quote it as [\"not\"]={...}.",
        .method_args_expected = "a method takes its call: s:trim(), not " ++
            "s:trim (s.trim is the function, to test that it exists).",
        .multiline_string_open = "a multi-line string opens with two " ++
            "brackets and closes with the matching delimiter: [=[ ... ]=] or [=tag[ ... ]=tag].",
        .invalid_long_string_delim = "a long string opens with [, the =s, " ++
            "then [ again: [=[ ... ]=] or [=tag[ ... ]=tag] (not [= ... ]=); " ++
            "its close matches the opener.",
        .join_alone = "a join alone is no statement: put the whole expression in the call, " ++
            "text(a .. b), or in a local, local s = a .. b.",
        .json_object_keys = "a table for JSON (json.encode, store, tool arguments) is a list " ++
            "{a, b} or named keys {k = v}, not both: put the list under a name " ++
            "({items = {a, b}, k = v}) or make number keys text (t[\"\" .. n]).",
        .json_sparse_array = "a list for JSON has no holes (no nil between t[1] and t[#t]): " ++
            "fill it in order, or use text keys (t[\"\" .. i]) for keys such as t[i + 10].",
        .string_lines_index = "string.lines(s) is an iterator, not a table, so it cannot be " ++
            "indexed. First line: local root; for l in string.lines(r) do root = l; break end.",
        .iterator_not_table = "lines, string.lines and gmatch return an iterator (a function), " ++
            "not a table: use the list read{path=p}.lines or s:split(\"\\n\"), " ++
            "then #t, t[i] and t:map(fn) work.",
        .tool_call_limit = "a script has a tool call limit: do many files in one call " ++
            "(grep{} over a folder, edit{glob=..., steps={{find=..., with=...}}}, one run{} " ++
            "with a loop), or split the list over scripts with store(key, value) and load(key).",
        .return_last_statement = "return must be the last statement of its block: emit a value " ++
            "with text(v) and go on, or move the return to the end of the script.",
        .grep_regex_literal = "pass regex=false for literal text (or escape (, [, { and \\ " ++
            "in a regex).",
        .long_brackets_for_code = "text that holds quotes, backslashes " ++
            "or several lines (code for replace, before, after or content) goes in long " ++
            "brackets, not in quotes: replace=[=e[...]=e] keeps it as it is, with real line " ++
            "breaks and no escapes.",
        .shell_unquoted_format = "the shell split an unquoted format string: quote it, as in " ++
            "--format='%h %s' (| ; & and spaces end a word).",
        .read_exit_facts_line = "that path is the \"[exit 0 · N ms]\" line that ends run{} " ++
            "text: list files with grep{path=\"dir\", glob=\"*.ext\"} or skip lines " ++
            "that start with \"[exit\".",
        .run_nonzero_exit = "a non-zero exit is an error under expect=\"ok\": " ++
            "use run{cmd=..., expect=\"any\"} and inspect r.ok, r.exit, r.text, or r.tail.",
        .outcome_stop = "an unchecked call failed under expect=\"ok\" (default): inspect " ++
            "r.ok/r.exit/r.state/r.tail or pass expect=\"any\" when a non-zero exit is " ++
            "handled by the script.",
        .no_io_os_require = "io, os and require do not exist: use read{}, write{}, " ++
            "mv{}, cp{}, mkdir{}, rm{}, chmod{}, ln{}, touch{}, du{}, sha256{}, which{}, " ++
            "diff{}, tar{}, unzip{} or run{}.",
        .read_structured_default = "read{} returns a structured table " ++
            "{path, first, last, total, lines, text} (or {items} for symbol/outline/region); " ++
            "use r.text or text(r) for text output, and r.lines (list of strings, not " ++
            "{line,text} objects) for line data. grep{} returns {rows, paths, qid, total, text}.",
        .for_in_table = "a for-in loop takes an iterator, not a table: write " ++
            "list:map(function(v) ... end), or t:entries():map(function(e) ... end) with " ++
            "e.key and e.value.",
        .check_returns_tuple = "check{...} returns one table {ok, report, items, text}: " ++
            "local r = check{...}; text(r); if not r.ok then ... end.",
        .string_lines_single_value = "string.lines(s) gives one value per line: for l in " ++
            "string.lines(s) do ... end (count lines with your own n = n + 1).",
        .concat_boolean = "a boolean joins text with .. (\"ok=\" .. ok); this error means " ++
            "a nil: check the table fields (r.text / r.report) instead of unpacking " ++
            "multiple values.",
        .wait_mail_not_table = "wait{mail=true} returns {woke, text, why?}; " ++
            "check m.woke and m.text (or bare wait{mail=true}).",
        .skill_not_table = "skill{load=...} returns a status string (not a table) and " ++
            "auto-outputs it; use bare skill{load=\"...\"} or local s = skill{load=\"...\"}; " ++
            "text(s).",
        .decision_returns_tuple = "decision{...} returns 2 values (id, text), not a table; " ++
            "use local id, out = decision{...}; text(out).",
        .list_returns_tuple = "subagent.list{} and agent.status{} return 2 values " ++
            "(rows, text), not a table with .rows/.text; use local rows, out = " ++
            "subagent.list{}; text(out).",
        .claim_returns_bool = "claim{paths={...}} returns true (a boolean, not a table) and " ++
            "raises if a path is busy; call claim{paths={...}} directly.",
        .db_planner_entities = "backlog, requests, and lessons live in " ++
            "db{from=\"backlog\"|\"requests\"|\"lessons\"}, not SQLite " ++
            "db{target=\"planner\"} tables.",
        .query_session_scope_empty = "db{from=\"runs\"|\"plans\"|\"reports\"|\"handoffs\"|" ++
            "\"requests\"} and db{target=\"project\"|\"planner\"|\"ymir\"} are scoped to your " ++
            "own session tree by default (0 rows in a fresh session with no subagents). Pass " ++
            "of=\"<session_id>\" (from db{from=\"sessions\"}) to read another session's " ++
            "runs/tables, and guard empty results with if r.rows[1] then ... or r:first().",
    });
    pub const SPLIT_HINT =
        "Lua has no split: for part in string.gmatch(s, '[^,]+') do ... end, or " ++
        "string.lines(s) for lines.";

    /// String method/field hint families for other-language names.
    pub const StringHint = enum { trim, startswith, endswith, contains, split };

    pub const STRING_HINT = std.enums.EnumArray(StringHint, []const u8).init(.{
        .trim = "Lua strings have string.trim(s) (both ends); one end: s:match('^%s*(.-)$') or " ++
            "s:match('^(.-)%s*$').",
        .startswith = "Use s:starts_with(p) (literal prefix check).",
        .endswith = "Use s:ends_with(p) (literal suffix check).",
        .contains = "Use s:contains(p) (literal substring check).",
        .split = SPLIT_HINT,
    });
    /// Namespace table hint families when called directly as a function (`subagent{}` etc.).
    pub const NamespaceHint = enum { subagent, workflow, json, re, mcp };

    pub const NAMESPACE_HINT = std.enums.EnumArray(NamespaceHint, []const u8).init(.{
        .subagent = "subagent is a namespace table, not a function: call subagent.code{...}, " ++
            "subagent.fix{...}, subagent.investigate{...}, subagent.review{...}, " ++
            "subagent.list{}, or subagent.status{...} (use help(\"subagent\")).",
        .workflow = "workflow is a namespace table, not a function: call " ++
            "workflow.start{name|code, args?}, workflow.run{...}, workflow.resume{...}, " ++
            "or workflow.patch{...}.",
        .json = "json is a namespace table, not a function: call json.decode(s) or " ++
            "json.encode(t).",
        .re = "re is a namespace table, not a function: call re.find(s, pat), " ++
            "re.match(s, pat), re.gmatch(s, pat), or re.gsub(s, pat, repl).",
        .mcp = "mcp is a namespace table, not a function: call mcp.<server>.<tool>{...} " ++
            "(use help(\"mcp\") to list servers).",
    });

    /// Other-language table/json field hint families (`json.parse`, `table.push`, etc.).
    pub const TableFieldHint = enum {
        json_parse,
        json_stringify,
        table_len,
        table_push,
        table_join,
        table_contains,
    };

    pub const TABLE_FIELD_HINT = std.enums.EnumArray(TableFieldHint, []const u8).init(.{
        .json_parse = "Lua uses json.decode(s), not json.parse(s).",
        .json_stringify = "Lua uses json.encode(t), not json.stringify(t).",
        .table_len = "Lua has no table.len: use #t for list length (or count pairs(t) for maps).",
        .table_push = "Lua has no table.push/append: build the list with xs:map(fn) or " ++
            "xs:flat_map(fn); for one value use table.insert(t, v).",
        .table_join = "Lua has no table.join: use table.concat(t, sep).",
        .table_contains = "Lua has no table.contains: use t:contains(x) or " ++
            "t:any(function(v) return v == x end).",
    });

    /// Global function hint families for other-language names.
    pub const OtherGlobalHint = enum {
        append,
        len,
        join,
        split,
        move,
        copy,
        delete,
        mkdir_p,
        symlink,
        hash,
        where,
        untar,
        zip,
    };

    pub const OTHER_GLOBAL_HINT = std.enums.EnumArray(OtherGlobalHint, []const u8).init(.{
        .append = "Lua has no append: build a list with xs:map(fn); one value: " ++
            "table.insert(t, v).",
        .len = "Lua has no len: #t gives the length of a list or a string.",
        .join = "Lua has no join: table.concat(list, sep).",
        .split = SPLIT_HINT,
        .move = "Use mv{\"src\", \"dst\"} (or mv{args={...}, dir?, dry?}); help{load=\"fs\"}.",
        .copy = "Use cp{\"-r\", \"src\", \"dst\"} (or cp{args={...}, dir?, dry?}); help{load=\"fs\"}.",
        .delete = "Use rm{\"-rf\", \"path\"} (or rm{\"-d\", \"dir\"} for empty dirs); help{load=\"fs\"}.",
        .mkdir_p = "Use mkdir{\"-p\", \"a/b\"} (or mkdir{args={...}, dir?, dry?}); help{load=\"fs\"}.",
        .symlink = "Use ln{\"-s\", \"target\", \"link\"} (or ln{\"-sf\", ...}); help{load=\"fs\"}.",
        .hash = "Use sha256{\"file1\", \"file2\"} " ++
            "(or sha256{text=\"...\"}, sha256{\"-c\", \"sums.txt\"}); help{load=\"fs\"}.",
        .where = "Use which{\"zig\", \"rg\", \"git\"} " ++
            "(or which{\"-a\", \"cmd\"}); help{load=\"fs\"}.",
        .untar = "Use tar{\"-xf\", \"a.tar.gz\", \"-C\", \"out\"} " ++
            "(or tar{\"-tzf\", ...}); help{load=\"fs\"}.",
        .zip = "Use unzip{\"-l\", \"a.zip\"} or unzip{\"a.zip\", \"-d\", \"out\"} " ++
            "(or tar{\"-cf\", \"out.tar\", \"src\"}); help{load=\"fs\"}.",
    });
    pub const OPEN_BRACKET_FMT =
        "the {c} that opens at line {d} ({s}{c}) is not closed before the error: close " ++
        "it with {c} (as in edit{{path=p, lines={{1, 2}}, replace=[=[b]=]}}).";
    pub const CALL_THEN_FIELD_FMT =
        "line {d}: a field of a call's result alone is no statement: put the field " ++
        "inside the call, text(f(x).text), not text(f(x)).text.";
    pub const LONG_BRACKET_OVERLAP_FMT =
        "line {d}: [[...]] ends at the first ]]. If the final ] belongs to " ++
        "the pattern, use [=[...]=] so it stays inside the string.";
    pub const LONG_STRING_CLOSED_EARLY_FMT =
        "a long string ends at the first closing bracket of its own level (]{s}]), so " ++
        "text that holds that bracket needs a tagged raw string, [=raw[ ... ]=raw] " ++
        "(or [{s}[ ... ]{s}]). Check the commas between table fields too.";
    pub const LONG_STRING_EXTRA_CLOSE_FMT =
        "line {d}: the long string ends at its first ]{s}], which its own " ++
        "text holds: use a tagged raw string [=raw[ ... ]=raw] (or [{s}[ ... ]{s}]).";
    pub const LOCAL_MULTI_ASSIGN_FMT =
        "line {d}: one local takes the names, then the values: local a, b = x, y " ++
        "(or one local per line).";
    pub const EXTRA_CLOSE_PAREN_FMT =
        "line {d} has {d} ')' more than '(': drop the extra ')' (each call closes once).";
    pub const EXTRA_CLOSE_BRACE_FMT =
        "line {d} has {d} '}}' more than '{{': remove the extra '}}' (each table closes once).";
    pub const SCRIPT_NOT_SHELL_FMT =
        "{s} is a script call, not a shell command: write it in Lua ({s}{{...}}).";
    pub const REDIRECT_OUTPUT_FMT =
        "the command sent its output to a file, so the error shows none: read why it " ++
        "failed with read{{path={s}, tail=30}} (or read{{path=..., tail=30, match=\"error\"}}).";
    pub const UNKNOWN_KNOWN_TOOL_FMT =
        "{s} is not bound in this script; call help(\"{s}\") or signature(\"{s}\") to inspect " ++
        "available calls.";
    pub const RESUME_CONTROL_HINT =
        "resume{} and continue{} must be the only statement in the script with constant fields, " ++
        "and require a kept run from an earlier stopped script.";
    pub const UNKNOWN_GLOBAL_NEAR_FMT =
        "there is no {s}; the closest: {s}. help(\"{s}\") or signature(name) shows a call's " ++
        "fields.";
    pub const UNKNOWN_GLOBAL_HELPERS_FMT =
        "there is no {s}: built-in helpers include {s}; call help(\"...\") to search all calls.";
    pub const LONG_SLIP_FMT =
        "line {d}: {s} does not close the [{s}[ string of line {d}: close it with ]{s}] " ++
        "(the same number of = on both sides).";
    pub const LONG_UNFINISHED_FMT =
        "line {d} opens a [{s}[ long string that no ]{s}] closes, so the code ends inside it: " ++
        "end its text with ]{s}] (if the text holds ]{s}], wrap it in a tagged raw string " ++
        "like [=raw[ ... ]=raw]).";
    pub const LONG_TAG_UNFINISHED_FMT =
        "line {d} opens a [={s}[ long string that no ]={s}] closes, so the code ends inside " ++
        "it: end its text with ]={s}] (if the text holds ]={s}], pick a distinct outer tag).";
    pub const LONG_TAG_SLIP_FMT =
        "line {d}: {s} does not close the [={s}[ string of line {d}: close it with ]={s}] " ++
        "(both ] brackets, e.g. ]={s}]}} inside a table).";
    pub const SYNTAX_LUA_KEYWORD_KEY_FMT =
        "{s} is a Lua reserved keyword and cannot be an unquoted table key: " ++
        "quote it as [\"{s}\"]=....";

    /// What used the time of a run that timed out.
    pub const TimeoutKind = enum {
        /// The script's own Lua ran out of time: a loop or a filter over too much data.
        compute_lua,
        /// A tool, bash or MCP call the script waited on ran past the deadline.
        tool_hop,
        /// The run used all its time, the time the calls added to it included.
        wall_clock,
    };

    /// Format templates for timeout advice (`{d}` is `limit_s`).
    pub const TIMEOUT_ADVICE_FMT = std.enums.EnumArray(TimeoutKind, []const u8).init(.{
        .compute_lua = "Error: the script's own Lua used the " ++
            "{d} s limit (compute_lua).\nNext step: narrow the loop or filter in Lua: fewer " ++
            "items (pick(r, {{...}}, 50)), an early break, or a narrower path or pattern in " ++
            "the call.",
        .tool_hop = "Error: a call the script waited on ran past " ++
            "the {d} s limit (tool_hop).\nNext step: give that call its own time " ++
            "(timeout=N or seconds=N, up to 1 h), or start it with background=true and " ++
            "wait_for{{...}} its log in a later call.",
        .wall_clock = "Error: the run used all its time, the " ++
            "{d} s limit and the time its calls added (wall_clock).\nNext step: split the " ++
            "work into more codemode calls, or run the long step with background=true and " ++
            "wait_for{{...}}.",
    });

    /// Static query{} error hints with no runtime format arguments.
    pub const QueryStatic = enum {
        expired_qid,
        mixed_batch,
        virtual_table_batch,
        unknown_field,
        invalid_order,
        unknown_entity,
        unknown_operator,
        invalid_agg,
        unknown_format,
        missing_from,
        invalid_ast,
    };

    pub const READ_RANGES_LINES =
        "read{lines={{a,b},...}} has no top-level .lines: use r.entries[i].lines for the raw " ++
        "lines of range i, or r.text for all ranges with their #tags.";
    pub const BUILTIN_FUNC_INDEX_FMT =
        "{s} is a built-in function, not a namespace table: call {s}{{...}} directly " ++
        "(use signature(\"{s}\") for fields).";
    pub const FUNC_NOT_TABLE_FMT =
        "{s} is a function, not a table, so it cannot be indexed or measured with #: " ++
        "call {s}(...) or collect an iterator in a loop.";
    pub const TABLE_NOT_CALLABLE_FMT =
        "{s} is a table, not a function: call one of its methods ({s}.<verb>{{...}}) " ++
        "or check help(\"{s}\").";
    pub const QUERY_STATIC = std.enums.EnumArray(QueryStatic, []const u8).init(.{
        .expired_qid = "Error: query handle (qid) is unknown or expired (qid handles are " ++
            "session-local and bounded).\n" ++
            "Next step: local r = files{path=\".\"}; " ++
            "files{continue=r.qid} -- or db{from=r.qid, to=\"callers\"}",
        .mixed_batch = "Error: cannot mix SQL/Ymir and repo/AST items in one queries={} batch.\n" ++
            "Next step: local a = db{from=\"runs\"}:limit(10); " ++
            "local b = symbols{path=\"src\"} -- run separate calls",
        .virtual_table_batch = "Error: virtual tables do not support queries={} batching.\n" ++
            "Next step: local d = db{from=\"diff\", base=\"main\"}; " ++
            "db{from=d.qid, to=\"callers\"}",
        .unknown_field = "Error: unknown query field.\n" ++
            "Next step: symbols{path=\"src\", name=\"main\", " ++
            "select={\"path\",\"name\",\"line\"}, order=\"line\", limit=20} -- " ++
            "see contract(\"symbols\")",
        .invalid_order = "Error: invalid order field or syntax.\n" ++
            "Next step: db{from=\"runs\"}:order_by(\"-created\"):limit(10) -- " ++
            "use :order_by(\"field\"), :order_by(\"-field\"), or :order_by({\"-field\"}); " ++
            "see contract(\"db\")",
        .unknown_entity = "Error: unknown query entity.\n" ++
            "Next step: symbols{path=\"src\", limit=20} -- see contract(\"db\")",
        .unknown_operator = "Error: unknown query operator (valid: eq, ne, gt, lt, ge, le, " ++
            "like, in, not_in, null, contains, icontains, prefix, suffix, between, any, not).\n" ++
            "Next step: db{from=\"runs\"}:where{state={one_of={\"running\",\"failed\"}}}" ++
            ":limit(10)",
        .invalid_agg = "Error: invalid query aggregation (valid: count, sum, avg, min, max).\n" ++
            "Next step: symbols{path=\"src\", group=\"kind\", agg={n=\"count\"}}",
        .unknown_format = "Error: unknown query format (valid: table, rows, map, values, " ++
            "grouped, summary).\nNext step: files{path=\"src\", " ++
            "format=\"table\", limit=20}",
        .missing_from = "Error: db{} requires from=\"...\" (or sql=..., schema=true, " ++
            "continue=r.qid, recall=r.qid, queries={...}).\n" ++
            "Next step: db{from=\"runs\"}:limit(20) -- see contract(\"db\")",
        .invalid_ast = "Error: invalid AST query or unknown tree-sitter node kind.\n" ++
            "Next step: db{from=\"ast\", path=\"src\", lang=\"zig\", " ++
            "match=\"(function_declaration name: (identifier) @name)\"} -- or use " ++
            "symbols{path=\"src\"}; see contract(\"symbols\")",
    });

    /// Format templates for query error hints with runtime arguments.
    pub const QUERY_EXPIRED_QID_FMT =
        "Error: query handle '{s}' is unknown or expired (qid handles are " ++
        "session-local and bounded).\n" ++
        "Next step: local r = files{{path=\".\"}}; " ++
        "files{{continue=r.qid}} -- or db{{from=r.qid, to=\"callers\"}}";
    pub const QUERY_UNKNOWN_FIELD_USE_FMT =
        "Error: unknown query field '{s}' (use '{s}').\n" ++
        "Next step: {s} -- see contract(\"db\")";
    pub const QUERY_UNKNOWN_FIELD_CLOSEST_FMT =
        "Error: unknown query field '{s}' (closest: '{s}').\n" ++
        "Next step: {s} -- see contract(\"db\")";
    pub const QUERY_UNKNOWN_FIELD_NAME_FMT =
        "Error: unknown query field '{s}'.\n" ++
        "Next step: symbols{{path=\"src\", name=\"main\", " ++
        "select={{\"path\",\"name\",\"line\"}}, order=\"line\", limit=20}} -- " ++
        "see contract(\"symbols\")";
    pub const QUERY_UNKNOWN_COLUMN_FMT =
        "Error: unknown column '{s}' on '{s}'.\n" ++
        "Next step: db{{from=\"{s}\"}}:limit(5) -- omit select to inspect " ++
        "columns, or call contract(\"db\")";
    pub const QUERY_UNKNOWN_SELECTED_COLUMNS_FMT =
        "Error: selected columns are unknown on '{s}'.\n" ++
        "Next step: db{{from=\"{s}\"}}:limit(5) -- omit select to inspect " ++
        "columns, or call contract(\"db\")";
    pub const QUERY_UNKNOWN_ENTITY_CLOSEST_FMT =
        "Error: unknown query entity '{s}' (closest: '{s}').\n" ++
        "Next step: {s} -- see contract(\"db\")";
    pub const QUERY_UNKNOWN_ENTITY_NAME_FMT =
        "Error: unknown query entity '{s}'.\n" ++
        "Next step: symbols{{path=\"src\", limit=20}} -- valid: " ++
        "files{{}}, symbols{{}}, or db{{from=...}} (json/zon/toml/sections, " ++
        "commits/diff/blame/git_churn, logs/procs/diagnostics, runs/plans/steps); " ++
        "see contract(\"db\")";
    pub const QUERY_UNKNOWN_OP_CLOSEST_FMT =
        "Error: unknown query operator '{s}' (closest: '{s}').\n" ++
        "Next step: {s} -- see contract(\"db\")";
    pub const QUERY_UNKNOWN_OP_NAME_FMT =
        "Error: unknown query operator '{s}' (valid: eq, ne, gt, lt, ge, le, like, " ++
        "in, not_in, null, contains, icontains, prefix, suffix, between, any, " ++
        "not).\n" ++
        "Next step: db{{from=\"runs\"}}:where{{state={{one_of={{\"running\"," ++
        "\"failed\"}}}}}}:limit(10)";
    pub const QUERY_FALLBACK_FMT =
        "Error: {s}\nNext step: files{{path=\"src\", limit=20}} -- " ++
        "see contract(\"files\")";

    /// Example call shapes for query{} fields.
    pub const QueryFieldExample = enum {
        from,
        where,
        select,
        order,
        path,
        limit,
        @"continue",
        group,
        format,
        to,
        default,
    };

    pub const QUERY_FIELD_EXAMPLE = std.enums.EnumArray(QueryFieldExample, []const u8).init(.{
        .from = "db{from=\"runs\"}:limit(20)",
        .where = "db{from=\"runs\"}:where{state=\"failed\"}:limit(10)",
        .select = "symbols{path=\"src\", " ++
            "select={\"path\",\"name\",\"line\"}, limit=20}",
        .order = "db{from=\"runs\"}:order_by(\"-created\"):limit(10)",
        .path = "files{path=\"src\", glob=\"*.zig\", limit=20}",
        .limit = "files{path=\"src\", limit=20, offset=0}",
        .@"continue" = "local r = files{path=\"src\"}; " ++
            "files{continue=r.qid}",
        .group = "symbols{path=\"src\", group=\"kind\", " ++
            "agg={n=\"count\"}}",
        .format = "files{path=\"src\", format=\"table\", limit=20}",
        .to = "local s = symbols{path=\"src\"}; " ++
            "db{from=s.qid, to=\"callers\"}",
        .default = "symbols{path=\"src\", limit=20}",
    });

    /// Example call templates/literals for entity groups.
    pub const QUERY_ENTITY_REPO_FMT = "db{{from=\"{s}\"}}:where{{path={{prefix=\"src\"}}}}:limit(20)";
    pub const QUERY_ENTITY_AST =
        "db{from=\"ast\", path=\"src\", lang=\"zig\", " ++
        "match=\"(function_declaration name: (identifier) @name)\"}";
    pub const QUERY_ENTITY_FILE_FMT = "db{{from=\"{s}\"}}:where{{path={{prefix=\"config\"}}}}:limit(20)";
    pub const QUERY_ENTITY_GIT_WINDOW_FMT = "db{{from=\"{s}\"}}:limit(10)";
    pub const QUERY_ENTITY_GIT_PATH_FMT = "db{{from=\"{s}\", path=\"src/main.zig\"}}";
    pub const QUERY_ENTITY_GIT_SYMBOL_HISTORY =
        "db{from=\"symbol_history\", path=\"src/main.zig\", " ++
        "symbol=\"main\"}";
    pub const QUERY_ENTITY_PLAIN_FMT = "db{{from=\"{s}\"}}:limit(20)";
    pub const QUERY_ENTITY_OBS_LOGS = "db{from=\"logs\", path=\"run.log\", tail=100}";
    /// Example call shapes for query{} operators.
    pub const QueryOpExample = enum {
        in,
        not_in,
        ne,
        ge,
        le,
        gt,
        lt,
        like,
        contains,
        icontains,
        prefix,
        suffix,
        between,
        null,
        eq,
    };

    pub const QUERY_OP_EXAMPLE = std.enums.EnumArray(QueryOpExample, []const u8).init(.{
        .in = "db{from=\"runs\"}:where{state={one_of={\"running\",\"failed\"}}}:limit(10)",
        .not_in = "db{from=\"runs\"}:where{state={not_in={\"done\"}}}:limit(10)",
        .ne = "db{from=\"runs\"}:where{state={ne=\"done\"}}:limit(10)",
        .ge = "files{path=\"src\", where={lines={ge=100}}, limit=20}",
        .le = "files{path=\"src\", where={lines={le=200}}, limit=20}",
        .gt = "files{path=\"src\", where={lines={gt=50}}, limit=20}",
        .lt = "files{path=\"src\", where={lines={lt=50}}, limit=20}",
        .like = "files{path=\"src\", where={path={like=\"%.zig\"}}, limit=20}",
        .contains = "symbols{kind=\"refs\", path=\"src\", " ++
            "where={text={contains=\"send\"}}, limit=20}",
        .icontains = "symbols{kind=\"refs\", path=\"src\", " ++
            "where={text={icontains=\"error\"}}, limit=20}",
        .prefix = "symbols{path=\"src\", " ++
            "where={name={prefix=\"parse_\"}}, limit=20}",
        .suffix = "files{path=\"src\", " ++
            "where={path={suffix=\"_test.zig\"}}, limit=20}",
        .between = "files{path=\"src\", " ++
            "where={lines={between={10,100}}}, limit=20}",
        .null = "db{from=\"runs\"}:where{error={[\"null\"]=false}}:limit(10)",
        .eq = "db{from=\"runs\"}:where{state=\"failed\"}:limit(10)",
    });
};

pub const shell = struct {
    pub const GitRead = enum { status, diff, log, show, blame };

    pub const GIT_READ_TEXT = std.enums.EnumArray(GitRead, []const u8).init(.{
        .status = "hint: db{from=\"status\"} gives repo status without run{}",
        .diff = "hint: db{from=\"diff\", base=\"HEAD\"} (or from=\"hunks\") " ++
            "gives diffs without run{}",
        .log = "hint: db{from=\"commits\"}:limit(20) gives commit history without run{}",
        .show = "hint: db{from=\"commits\", rev=...} or git{show=\"REV:PATH\"} " ++
            "reads commits without run{}",
        .blame = "hint: db{from=\"blame\", path=...} gives blame with enclosing symbols " ++
            "without run{}",
    });

    pub const GIT_WRITE_HINT =
        "hint: use git{args={...}, dir?} (git{\"add\", \"-A\"}, git{\"commit\", \"-m\", MSG}, " ++
        "git{\"push\"}) instead of git in run{}; signature(\"git\")";
    pub const NativeRead = enum { find, ls, grep, json, stat, disk, procs, sleep, read };

    pub const NATIVE_READ_TEXT = std.enums.EnumArray(NativeRead, []const u8).init(.{
        .find = "hint: files{path=..., glob=\"*.zig\"} lists files without run{}",
        .ls = "hint: files{path=..., depth=1} lists a directory without run{}",
        .grep = "hint: grep{pattern=..., path=..., glob=...} (or symbols{kind=\"refs\", ...}) " ++
            "searches without run{}",
        .json = "hint: read{path=..., json=true} or db{from=\"json\", path=...} " ++
            "reads JSON without run{}",
        .stat = "hint: stat{path=...} gives exists, kind, size and mtime_ns without run{}",
        .disk = "hint: disk_free{path=...} gives free_bytes and total_bytes without run{}",
        .procs = "hint: procs{match=...} lists running processes without run{}",
        .sleep = "hint: wait{seconds=N} waits without run{}",
        .read = "hint: read{path=..., lines={a,b}} (or tail=N) reads files without run{}",
    });

    pub const Habit = enum { none, log_file, pipe_tail, echo_exit };

    pub const HABIT_TEXT = std.enums.EnumArray(Habit, []const u8).init(.{
        .none = "",
        .log_file = "hint: no log file needed: local r=run{cmd=...} " ++
            "gives r.exit, r.tail and r.spill (the whole output when cut: for l in " ++
            "lines(r.spill) do ... end); a chain that stops at the first failure: " ++
            "steps{{name, command}, ...}",
        .pipe_tail = "hint: | tail hides the exit (the pipe gives tail's) and drops what is " ++
            "above it: run{cmd=...} gives r.exit, r.tail (the last 30 " ++
            "lines) and r.spill (the whole output when cut)",
        .echo_exit = "hint: echo $? is not needed: the result has the exit ([exit N]; r.exit " ++
            "with run{cmd=...}), and steps{{name, command}, ...} names the step " ++
            "that failed",
    });

    pub const RunnerKind = enum { tests, headless };

    pub const RUNNER_HEAD = std.enums.EnumArray(RunnerKind, []const u8).init(.{
        .tests = "hint: this is the project's tests runner: tests{",
        .headless = "hint: this is the project's headless runner: headless{",
    });

    pub const RUNNER_ITEMS_FIELD = std.enums.EnumArray(RunnerKind, []const u8).init(.{
        .tests = "packages={",
        .headless = "scripts={",
    });

    pub const RUNNER_TAIL =
        "} runs it and returns the failures as data (name, path, line, message) with its exit";

    /// Format templates for shell-to-native read/grep navigation hints.
    pub const NAV_SED_FMT = "hint: read{{path={f}, lines={{{d}, {d}}}}}";
    pub const NAV_CAT_FMT = "hint: read{{path={f}}}";
    pub const NAV_HEAD_FMT = "hint: read{{path={f}, lines={{1, {d}}}}}";
    pub const NAV_TAIL_FMT = "hint: read{{path={f}, tail={d}}}";
    pub const NAV_GREP_FMT =
        "hint: symbols{{kind=\"refs\", path={f}, glob={f}, " ++
        "where={{text={{contains=...}}}}}} finds the same without run{{}}";

    /// Static copy-paste Lua snippets for blocked inline Python commands.
    pub const InlinePython = enum { json, regex, lines, generic };

    pub const INLINE_PYTHON_TEXT = std.enums.EnumArray(InlinePython, []const u8).init(.{
        .json = "use Lua instead of inline Python: " ++
            "local data = read{path=\"file.json\", json=true}.data; text(data)",
        .regex = "use Lua instead of inline Python: " ++
            "local s = read{path=\"file\", whole=true}.content; " ++
            "text(re.gsub(s, [=[pattern]=], \"replacement\"))",
        .lines = "use Lua instead of inline Python: " ++
            "for line in string.lines(read{path=\"file\", whole=true}.content) do " ++
            "text(line) end",
        .generic = "use Lua instead of inline Python: " ++
            "local data = read{path=\"file.json\", json=true}.data or " ++
            "for line in string.lines(read{path=\"file\", whole=true}.content) do ... end",
    });

    /// Format templates for blocked inline jq, sed, and awk commands.
    pub const INLINE_JQ_FMT =
        "use Lua instead of jq: text(db{{from=\"json\", path={f}}})";
    pub const INLINE_SED_RANGE_FMT =
        "use Lua instead of sed: " ++
        "text(read{{path={f}, lines={{{d}, {d}}}}})";
    pub const INLINE_SED_SUB_FMT =
        "use Lua instead of sed: " ++
        "local s = read{{path={f}, whole=true}}.content; " ++
        "text(re.gsub(s, [=[old]=], \"new\"))";
    pub const INLINE_SED_DEFAULT_FMT =
        "use Lua instead of sed: text(read{{path={f}, lines={{1, 50}}}})";
    pub const INLINE_AWK_FMT =
        "use Lua instead of awk: " ++
        "for line in string.lines(read{{path={f}, whole=true}}.content) do text(line) end";
};

pub const root_bash = struct {
    /// Explanation line before the suggested root path tool call.
    pub const INTRO = guides.TEXT.get(.root);
};

pub const lessons = struct {
    /// Compact lesson hint line without a fix preview.
    pub const LINE_NO_FIX_FMT = "lesson {d} ({s}): {s} · lessons{{id={d}}}";
    /// Compact lesson hint line with a fix preview.
    pub const LINE_WITH_FIX_FMT = "lesson {d} ({s}): {s} — {s} · lessons{{id={d}}}";
};

pub const scout_missing = struct {
    /// Base error line when scout receives a missing or symlink path.
    pub const PREFIX = "scout needs an existing non-symlink file or directory";
    /// Suffix when the nearest existing ancestor directory has close-matching names.
    pub const NEAREST_CLOSE_FMT = "\nNearest folder that exists: {s}. Close names there: {s}.";
    /// Suffix when the nearest existing ancestor directory has no visible entries.
    pub const NEAREST_EMPTY_FMT = "\nNearest folder that exists: {s}.";
    /// Suffix when the nearest existing ancestor directory (`.`) has too many entries to list.
    pub const NEAREST_MANY_FMT =
        "\nNearest folder that exists: {s} ({d} entries, no close name; " ++
        "files{{depth=1}} lists them).";
    /// Suffix when a non-root nearest existing ancestor directory has too many entries to list.
    pub const NEAREST_MANY_PATH_FMT =
        "\nNearest folder that exists: {s} ({d} entries, no close name; " ++
        "files{{path=\"{s}\", depth=1}} lists them).";
    pub const NEAREST_LIST_FMT = "\nNearest folder that exists: {s}. It has: {s}.";
};
