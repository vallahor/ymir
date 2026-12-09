package native_eval

import "../cm_lib"
import "../codemode"
import "../lua_regex"
import json "../vendor/odin_json"
import "core:fmt"
import "core:slice"
import "core:strings"

// The argument check before the run (P859 step 2): after the parse and before the first statement, every call of a
// strict tool (tools.NAME{...}) or a registry helper (git{...}, report{...}) with a literal table argument is checked
// against the tool's schema (the catalog's strict specs) or the helper's fields (Entry.args): unknown field with
// did-you-mean, wrong literal type, missing required field, and report{}'s status and checks. Every problem goes into
// one error and no code runs. Only literal keys and values count: a dynamic value, a positional item, a computed key,
// a call under pcall or a name the script assigns is skipped (the run-time check still sees it).

// The strict tools of a catalog, read once per run.
Static_Specs :: struct {
	strict: map[string]cm_lib.Tool_Spec,
	types:  map[string]map[string]string, // strict tool -> field -> its schema type (one type only)
}

static_specs :: proc(catalog: string) -> (s: Static_Specs) {
	if catalog == "" do return
	return {cm_lib.strict_specs(catalog), schema_types(catalog)}
}

@(private = "file")
Static :: struct {
	c:        ^Code,
	using specs: ^Static_Specs,
	assigned: map[string]bool, // the globals and tools.NAME the script assigns: its own, not checked
	from:     map[string]int, // "line needle" -> the byte to search the next column from
	probs:    [dynamic]string,
	outcome:  bool, // the expect piece: expect="..." and always=... are every call's fields (outcome.odin)
}

@(private = "file")
Lit_Field :: struct {
	key: string,
	val: Node_Id,
}

// The fields a registry helper takes that its Entry.args does not show (aliases the entry accepts).
@(private)
HELPER_ALSO :: [?][2]string {
	{"report", "text"},
	{"report", "red_green_verify"},
	{"done", "text"}, // control.odin done_entry: report{} under the verb name
	{"done", "red_green_verify"},
	{"db", "query"}, // control.odin db_entry: query=/q= for sql, db= for name, params= for args
	{"db", "q"},
	{"db", "db"},
	{"db", "params"},
	{"tests", "filter"}, // process.odin tests_entry: names
	{"tests", "only"},
	{"tests", "run"},
}

// The helpers checked: their entry refuses an unknown field with fields_core, with the fields and required ones of
// its Entry.args (test_static_check_helper_fields_match_entries); read_lines as lua_precheck checked it. Not here: a lenient one (search, lessons, lesson: an
// unknown field is ignored with a note), one with its own argument errors (outline, region, check, claim, wait_mail),
// two forms (wait_subagents, decision: helper_form_check), an open set (start_subagent) or nested ones (steps).
HELPER_CHECKED :: []string{"stacks", "git", "git_data", "where", "refs", "plan_create", "step_done", "subagent_activity", "report", "brief_of", "db", "transcript", "tests", "headless", "gate", "tail", "wait_for", "procs", "read_lines", "start", "done", "review", "msg", "subagent"}

// The helpers whose required field depends on another (db: schema=true needs no sql).
@(private = "file")
HELPER_NO_REQUIRED :: []string{"db"}

// An unknown field the corpus shows for what another field does (P859 step 1, class 8): helper, field, the fix.
@(private = "file")
HELPER_MEANT :: [?][3]string {
	{"git", "diff", "hunks=true"},
	{"git", "patch", "hunks=true"},
	{"git", "stat", "names=true"},
	{"git", "staged", `tools.bash{command="git diff --cached"}`},
	{"git", "cached", `tools.bash{command="git diff --cached"}`},
	{"git", "cwd", "dir"},
	{"git", "command", `tools.bash{command="git ..."}`},
	{"tests", "test", "names"},
	{"tests", "tests", "names"},
}

// The statuses report{} takes (agent_core subagent_result.odin report_tool).
@(private = "file")
REPORT_STATUSES :: []string{"pass", "done", "ok", "passed", "success", "issues", "issue", "fail", "failed", "partial", "blocked"}

// The problems of the literal calls of c, one line each with its line and column ("" when they pass). roots: the
// statements to check (a streamed run's next one); nil: the whole chunk.
static_check :: proc(c: ^Code, specs: ^Static_Specs, roots: []Node_Id = nil, outcome := false) -> (text: string, count: int) {
	s := Static{c = c, specs = specs, outcome = outcome}
	for &n in c.p.nodes {
		if n.kind != .Assign do continue
		for id in kids(c, n.list2) {
			t := nd(c, id)
			if t.kind == .Global do s.assigned[name_of(c, t)] = true
			else if name, ok := tool_name(c, id); ok do s.assigned[strings.concatenate({"tools.", name})] = true
		}
	}
	if roots == nil do static_walk(&s, proto_of(c, u64(c.p.main)).body, false)
	for r in roots do static_walk(&s, r, false)
	return strings.join(s.probs[:], "\n"), len(s.probs)
}

// The field -> type of each strict tool's schema, where the type is one string.
@(private = "file")
schema_types :: proc(catalog: string) -> map[string]map[string]string {
	out := make(map[string]map[string]string)
	v, err := json.parse_string(catalog)
	if err != .None do return out
	list, is_list := v.(json.Array)
	if !is_list do return out
	for d in list {
		o, is_obj := d.(json.Object)
		if !is_obj do continue
		name, _ := o["name"].(json.String)
		strict, _ := o["strict"].(json.Boolean)
		schema, _ := o["schema"].(json.Object)
		props, has := schema["properties"].(json.Object)
		if !strict || !has do continue
		m := make(map[string]string)
		for k, p in props do if t, one := p.(json.Object)["type"].(json.String); one do m[k] = t
		out[name] = m
	}
	return out
}

// Visits node id and its children; protected: under pcall's arguments (an error there is the script's to catch).
@(private = "file")
static_walk :: proc(s: ^Static, id: Node_Id, protected: bool) {
	if id == 0 do return
	c := s.c
	n := nd(c, id)
	#partial switch n.kind {
	case .Function, .Local_Function:
		static_walk(s, proto_of(c, n.v).body, protected)
		return
	case .Call:
		if f := nd(c, n.a); f.kind == .Global && (name_of(c, f) == "pcall" || name_of(c, f) == "xpcall") {
			for a in kids(c, n.list) do static_walk(s, a, true)
			return
		}
		if !protected do static_call(s, n)
	}
	for x in ([]Node_Id{n.a, n.b, n.c, n.d}) do static_walk(s, x, protected)
	for x in kids(c, n.list) do static_walk(s, x, protected)
	for x in kids(c, n.list2) do static_walk(s, x, protected)
}

@(private = "file")
static_call :: proc(s: ^Static, n: ^Node) {
	c := s.c
	args := kids(c, n.list)
	tool, is_tool := tool_name(c, n.a)
	if is_tool && s.assigned[strings.concatenate({"tools.", tool})] do return
	opt := ""
	if is_tool && len(args) == 2 do opt = options_check(c, tool, args[1])
	else if is_tool && len(args) == 3 do opt = options_check(c, tool, args[1], args[2]) // magic-ok: tools.NAME(args, options, more)
	fields: [dynamic]Lit_Field
	literal_keys := len(args) > 0 && nd(c, args[0]).kind == .Table
	if literal_keys do fields, literal_keys = lit_fields(c, nd(c, args[0]))
	if s.outcome && literal_keys {
		// begin and registry_run take them off before the tool or helper sees its fields (outcome_args)
		kept := make([dynamic]Lit_Field, 0, len(fields))
		for f in fields do if f.key != "always" && !(f.key == "expect" && nd(c, f.val).kind == .String) do append(&kept, f)
		fields = kept
	}
	if is_tool {
		spec, strict := s.strict[tool]
		if strict && literal_keys do tool_check(s, n, tool, spec, fields[:], opt)
		else if opt != "" do problem(s, call_pos(s, n, strings.concatenate({"tools.", tool})), strings.concatenate({"tools.", opt}))
		return
	}
	if !literal_keys do return
	f := nd(c, n.a)
	if f.kind != .Global do return
	name := name_of(c, f)
	if s.assigned[name] do return
	if e := cm_lib.lookup(name); e != nil do helper_check(s, n, e, fields[:])
}

// The options of tools.NAME(args, options, more), as begin (host.odin) refuses them at the call: a literal
// structured that is a string or a number, or any other field with a literal value. A non-nil more is merged in (the
// keys options lacks), and both must then be tables: a literal nil, boolean, number or string is refused.
// A dynamic value may be nil (absent), so it passes; a repeated key counts once, its last value.
// The problem as "NAME: options must be ...", or "".
@(private = "file")
options_check :: proc(c: ^Code, name: string, options: Node_Id, more: Node_Id = 0) -> string {
	has_more := more != 0 && nd(c, more).kind != .Nil
	if has_more {
		for x in ([]Node_Id{options, more}) {
			#partial switch nd(c, x).kind {
			case .Nil, .True, .False, .Int, .Float, .String: return strings.concatenate({name, ": options must be {structured=boolean}"})
			}
		}
	}
	t := nd(c, options)
	if t.kind != .Table do return ""
	fields, literal_keys := lit_fields(c, t)
	if !literal_keys do return ""
	last := make(map[string]Node_Id)
	order: [dynamic]string
	for f in fields {
		if f.key not_in last do append(&order, f.key)
		last[f.key] = f.val
	}
	if has_more && nd(c, more).kind == .Table {
		more_fields, more_keys := lit_fields(c, nd(c, more))
		from_options := make(map[string]bool)
		for k in order do from_options[k] = true
		if more_keys do for f in more_fields {
			if from_options[f.key] do continue
			if f.key not_in last do append(&order, f.key)
			last[f.key] = f.val
		}
	}
	for k in order {
		v, lit := lit_val(c, last[k])
		if !lit do continue
		if k == "structured" && v.kind == cm_lib.BOOL do continue
		msg := "options must be {structured=boolean}"
		if k != "structured" do msg = fmt.aprintf("%s; %s is not a field of tools.%s", msg, k, name)
		return strings.concatenate({name, ": ", msg})
	}
	return ""
}

// The named fields of a table constructor; ok=false: a positional item or a computed key (its shape is dynamic). A
// field set to the literal nil is absent.
@(private = "file")
lit_fields :: proc(c: ^Code, t: ^Node) -> (fields: [dynamic]Lit_Field, ok: bool) {
	keys, vals := kids(c, t.list2), kids(c, t.list)
	for v, i in vals {
		k := keys[i] if i < len(keys) else 0
		if k == 0 || nd(c, k).kind != .String do return nil, false
		if nd(c, v).kind == .Nil do continue
		append(&fields, Lit_Field{str_of(c, nd(c, k)), v})
	}
	return fields, true
}

// A literal value as intent sees it; literal=false: dynamic (OPAQUE).
@(private = "file")
lit_val :: proc(c: ^Code, id: Node_Id) -> (v: cm_lib.Arg_Val, literal: bool) {
	n := nd(c, id)
	#partial switch n.kind {
	case .True: return {kind = cm_lib.BOOL, i = 1}, true
	case .False: return {kind = cm_lib.BOOL}, true
	case .Int: return {kind = cm_lib.INT, i = int_of(n)}, true
	case .Float: return {kind = cm_lib.FLOAT, f = float_of(n)}, true
	case .String: return {kind = cm_lib.STRING, s = str_of(c, n)}, true
	case .Table: return {kind = cm_lib.OBJECT}, true
	}
	return {kind = cm_lib.OPAQUE}, false
}

// A strict tool's begin (host.odin strict_check) on the literal fields: intent, then fields_core. With a dynamic
// value only the unknown fields count (intent and the required fields may depend on the value).
@(private = "file")
tool_check :: proc(s: ^Static, n: ^Node, name: string, spec: cm_lib.Tool_Spec, fields: []Lit_Field, options := "") {
	m := make(cm_lib.Arg_Map)
	all := true
	for f in fields {
		v, lit := lit_val(s.c, f.val)
		v.from = f.key
		m[f.key] = v
		all = all && lit
	}
	extra := cm_lib.intent(name, &m)
	keys: [dynamic]cm_lib.Arg_Key
	for k in m do append(&keys, cm_lib.Arg_Key{k, true})
	_, _, err := cm_lib.fields_core(name, keys[:], spec.valid, spec.required if all else nil, spec.choices, extra if all else nil, name != "plan")
	probs: [dynamic]string
	if err != "" do append(&probs, err)
	types := s.types[name]
	for k, v in m {
		if v.from == "" do continue
		if why := type_problem(s.c, v, types[k], fields, v.from); why != "" do append(&probs, fmt.aprintf("%s: %s %s", name, k, why))
	}
	slice.sort(probs[1 if err != "" else 0:])
	if options != "" do append(&probs, options)
	at := call_pos(s, n, strings.concatenate({"tools.", name}))
	for p in probs do problem(s, at, strings.concatenate({"tools.", p}))
}

// A literal value of a field whose schema type it cannot be: "" or "must be a T, not a U".
@(private = "file")
type_problem :: proc(c: ^Code, v: cm_lib.Arg_Val, want: string, fields: []Lit_Field, key: string) -> string {
	got := ""
	switch v.kind {
	case cm_lib.BOOL: got = "boolean"
	case cm_lib.INT, cm_lib.FLOAT: got = "number"
	case cm_lib.STRING: got = "string"
	case cm_lib.OBJECT: got = "table"
	case: return ""
	}
	bad := false
	switch want {
	case "string", "integer", "number": bad = got == "table" || got == "boolean"
	case "boolean": bad = got != "boolean"
	case "array", "object": bad = got != "table"
	}
	if !bad do return ""
	article := "an" if want == "integer" || want == "array" || want == "object" else "a"
	return fmt.aprintf("must be %s %s, not a %s", article, want, got)
}

// A registry helper's fields check (cm_lib fields_core, as its entry calls it) on the literal fields, plus report{}'s
// values.
@(private = "file")
helper_check :: proc(s: ^Static, n: ^Node, e: ^cm_lib.Entry, fields: []Lit_Field) {
	if helper_form_check(s, n, e.name, fields) do return
	if !slice.contains(HELPER_CHECKED, e.name) do return
	valid, required, ok := helper_fields(e)
	if !ok do return
	at := call_pos(s, n, e.name)
	if slice.contains(HELPER_NO_REQUIRED, e.name) do required = nil
	keys: [dynamic]cm_lib.Arg_Key
	extra: [dynamic]string
	have := make(map[string]bool)
	for f in fields do have[f.key] = true
	for f in fields {
		meant := ""
		if !slice.contains(valid, f.key) && cm_lib.typo_of(f.key, valid, required, true) == "" {
			for m in HELPER_MEANT do if m[0] == e.name && m[1] == f.key do meant = m[2]
		}
		if meant != "" do append(&extra, fmt.aprintf("unknown field %s (did you mean %s?)", f.key, meant))
		else do append(&keys, cm_lib.Arg_Key{f.key, true})
	}
	_, _, err := cm_lib.fields_core(e.name, keys[:], valid, required, nil, extra[:])
	if err != "" do problem(s, at, fmt.aprintf("%s; form: %s", err, cm_lib.REPORT_FORM) if e.name == "report" else err)
	if e.name == "report" do report_values(s, at, fields)
}

// A helper with two forms (control.odin wait_subagents_entry, decision_entry): the unknown fields of the form the literal
// keys pick, as its table_args refuses them (lua_precheck checked the unknown fields only). false: not such a helper.
@(private = "file")
helper_form_check :: proc(s: ^Static, n: ^Node, name: string, fields: []Lit_Field) -> bool {
	has :: proc(fields: []Lit_Field, key: string) -> bool {
		for f in fields do if f.key == key do return true
		return false
	}
	valid: []string
	alias := ""
	switch name {
	case "wait_subagents":
		// wait_subagents(ids, seconds) takes a list: only the {ids=...} form has fields; ids=false is the list form
		if !has(fields, "ids") do return true
		for f in fields do if f.key == "ids" && nd(s.c, f.val).kind == .False do return true
		// timeout is seconds' alias only without seconds
		valid = {"ids", "seconds"}
		if !has(fields, "seconds") do alias = "timeout"
	case "decision":
		valid = {"id", "result", "plan"} if has(fields, "id") else {"what", "why", "evidence", "result", "step", "plan"}
	case:
		return false
	}
	keys: [dynamic]cm_lib.Arg_Key
	for f in fields do if f.key != alias do append(&keys, cm_lib.Arg_Key{f.key, true})
	if _, _, err := cm_lib.fields_core(name, keys[:], valid, nil); err != "" do problem(s, call_pos(s, n, name), err)
	return true
}

// The fields of the one table form of e.args ("{a, b?, c:string}" or "x|{a?, b?}"); ok=false: no table form, two of
// them, a nested one or an open set ("...").
@(private)
helper_fields :: proc(e: ^cm_lib.Entry, allocator := context.allocator) -> (valid, required: []string, ok: bool) {
	context.allocator = allocator
	open := strings.index_byte(e.args, '{')
	if open < 0 || strings.count(e.args, "{") > 1 do return
	end := strings.index_byte(e.args[open:], '}')
	if end < 0 do return
	body := e.args[open + 1:open + end]
	if strings.contains(body, "...") do return
	v, r: [dynamic]string
	for part in strings.split(body, ",") {
		alts := strings.split(strings.trim_space(part), "|")
		for a in alts {
			name := a
			if i := strings.index_byte(name, ':'); i >= 0 do name = name[:i]
			optional := strings.has_suffix(name, "?") || len(alts) > 1
			name = strings.trim_suffix(name, "?")
			if name == "" do return
			append(&v, name)
			if !optional do append(&r, name)
		}
	}
	for a in HELPER_ALSO do if a[0] == e.name do append(&v, a[1])
	return v[:], r[:], true
}

// report{}'s status and checks as subagent_result.odin report_tool takes them, on literal values only.
@(private = "file")
report_values :: proc(s: ^Static, at: string, fields: []Lit_Field) {
	c := s.c
	for f in fields {
		v := nd(c, f.val)
		if f.key == "status" && v.kind == .String {
			st := strings.to_lower(strings.trim_space(str_of(c, v)))
			if !slice.contains(REPORT_STATUSES, st) do problem(s, at, fmt.aprintf(`report{{}}: status %q is not one of "pass", "issues" or "blocked". Form: %s`, str_of(c, v), cm_lib.REPORT_FORM))
		}
		if f.key != "checks" || v.kind != .Table do continue
		items := kids(c, v.list)
		for k in kids(c, v.list2) do if k != 0 do return // a table of named checks: not a list
		for id, i in items {
			item := nd(c, id)
			if item.kind != .Table do continue
			fs, lit := lit_fields(c, item)
			if !lit do continue
			cmd, has_cmd, computed, has_exit := "", false, false, false
			for x in fs {
				switch x.key {
				case "cmd", "command", "name", "note":
					xv := nd(c, x.val)
					if xv.kind != .String {computed = true; continue}
					if t := strings.trim_space(str_of(c, xv)); t != "" && !has_cmd do cmd, has_cmd = t, true
				case "n": // a criterion's number (step_done's form)
					if !has_cmd do cmd, has_cmd = "criterion", true
				case "exit", "code", "exit_code", "pass":
					has_exit = true
				}
			}
			if computed do continue
			if !has_cmd do problem(s, at, fmt.aprintf(`report{{}}: check %d has no cmd: each check is {{cmd="./test.sh", exit=0}} or "./test.sh exit 0". Form: %s`, i + 1, cm_lib.REPORT_FORM))
			else if !has_exit do problem(s, at, fmt.aprintf(`report{{}}: check %q has no exit: give the exit status you read, as {{cmd=%q, exit=0}}. Form: %s`, cmd, cmd, cm_lib.REPORT_FORM))
		}
	}
}

@(private = "file")
problem :: proc(s: ^Static, at, msg: string) {append(&s.probs, strings.concatenate({at, msg}))}

// The position of call n, `[string "codemode"]:LINE:COL: `. The column is the callee's (needle: tools.NAME or the
// helper's name) on its line; several calls of it on one line take its next place each.
@(private = "file")
call_pos :: proc(s: ^Static, n: ^Node, needle: string) -> string {
	f := nd(s.c, n.a)
	line := int(f.line)
	if f.kind == .Index do line = int(nd(s.c, f.a).line)
	col := 1
	src := s.c.p.src
	start := 0
	for l := 1; l < line && start < len(src); l += 1 {
		nl := strings.index_byte(src[start:], '\n')
		if nl < 0 {start = len(src); break}
		start += nl + 1
	}
	text := src[start:]
	if nl := strings.index_byte(text, '\n'); nl >= 0 do text = text[:nl]
	key := fmt.aprintf("%d %s", line, needle)
	from := s.from[key]
	if from <= len(text) {
		if at := strings.index(text[from:], needle); at >= 0 {
			col = from + at + 1
			s.from[key] = from + at + len(needle)
		}
	}
	return fmt.aprintf(`[string "codemode"]:%d:%d: `, line, col)
}

// The name check before the run (P858 step 7: the native port of codemode's lua_precheck, which read the prelude): a
// call the run would fail for sure, after the calls before it ran. Each is "attempt to call a nil value" or an index
// of the wrong value at run time; here it is refused before any effect:
//   - a call of a global the environment and the script do not define (global 'X');
//   - tools.X or async.X that is no tool, helper alias or script entry (field 'X');
//   - re.find/match/gmatch/gsub with a literal pattern (and flags) the regex engine refuses;
//   - local x = jsonl(...)/lines(...)/string.lines/string.gmatch/re.gmatch, then #x or x[...]: x is an iterator;
//   - local x = check{...}/plan_create{...}, then x.field: x is the first value (a boolean or a number).
// A script that makes globals at run time (_G, _ENV, load) gets no global-name check. Calls under pcall are skipped,
// as is a local assigned again (the use may follow the new value).
@(private = "file")
Pre :: struct {
	ev:       ^Eval,
	c:        ^Code,
	assigned: map[string]bool, // the globals and tools.NAME the script assigns
	runtime_names: bool, // _G, _ENV or load: globals made at run time
	err:      string,
}

// The end of name_check's error: nothing ran.
PRE_CHECK_NOTE :: "no code ran: the check before the run found it"

@(private = "file")
CHECK_VALUES := []string{"ok", "report", "items"}
@(private = "file")
PLAN_VALUES := []string{"plan", "text"}

// "" when roots pass (nil: the whole chunk), else the first problem with its position and, where the fix is known,
// a hint line. ev: the run's environment (setup), the names a call may reach.
name_check :: proc(ev: ^Eval, c: ^Code, roots: []Node_Id = nil) -> string {
	p := Pre{ev = ev, c = c}
	for &n in c.p.nodes {
		#partial switch n.kind {
		case .Assign:
			for id in kids(c, n.list2) {
				t := nd(c, id)
				if t.kind == .Global do p.assigned[name_of(c, t)] = true
				else if name, ok := tool_name(c, id); ok do p.assigned[strings.concatenate({"tools.", name})] = true
			}
		case .Global:
			switch name_of(c, &n) {
			case "_G", "_ENV", "load": p.runtime_names = true
			}
			if n.a != 0 do p.runtime_names = true
		}
	}
	if roots == nil do pre_walk(&p, proto_of(c, u64(c.p.main)).body, false)
	for r in roots do pre_walk(&p, r, false)
	return p.err
}

@(private = "file")
pre_walk :: proc(p: ^Pre, id: Node_Id, protected: bool) {
	if id == 0 || p.err != "" do return
	c := p.c
	n := nd(c, id)
	#partial switch n.kind {
	case .Function, .Local_Function:
		pre_walk(p, proto_of(c, n.v).body, protected)
		return
	case .Call:
		if f := nd(c, n.a); f.kind == .Global && (name_of(c, f) == "pcall" || name_of(c, f) == "xpcall") {
			for a in kids(c, n.list) do pre_walk(p, a, true)
			return
		}
		if !protected do pre_call(p, n)
	case .Local_Decl:
		if !protected do pre_local(p, n)
	}
	for x in ([]Node_Id{n.a, n.b, n.c, n.d}) do pre_walk(p, x, protected)
	for x in kids(c, n.list) do pre_walk(p, x, protected)
	for x in kids(c, n.list2) do pre_walk(p, x, protected)
}

@(private = "file")
pre_call :: proc(p: ^Pre, n: ^Node) {
	c := p.c
	f := nd(c, n.a)
	if f.kind == .Global {
		name := name_of(c, f)
		if p.runtime_names || p.assigned[name] || raw_get_str(p.ev.globals, name).kind != .Nil do return
		p.err = fmt.aprintf(`[string "codemode"]:%d: attempt to call a nil value (global '%s')`, n.line, name)
		return
	}
	if name, ok := tool_name(c, n.a); ok {
		lib := name_of(c, nd(c, f.a))
		if p.assigned[lib] || p.assigned[strings.concatenate({"tools.", name})] do return
		t := p.ev.tools if lib == "tools" else p.ev.async
		if raw_get_str(t, name).kind != .Nil || alias_index(p.ev, t, str_value(name)).kind != .Nil do return
		p.err = fmt.aprintf(`[string "codemode"]:%d: attempt to call a nil value (field '%s')`, n.line, name)
		return
	}
	if f.kind != .Index do return
	t, k := nd(c, f.a), nd(c, f.b)
	if t.kind != .Global || name_of(c, t) != "re" || k.kind != .String || p.assigned["re"] do return
	fn := str_of(c, k)
	// the flags argument: find and match (s, p, init, flags), gmatch (s, p, flags), gsub (s, p, repl, n, flags)
	flags_at := -1
	switch fn {
	case "find", "match": flags_at = 3
	case "gmatch": flags_at = 2
	case "gsub": flags_at = 4
	}
	args := kids(c, n.list)
	if flags_at < 0 || len(args) < 2 || nd(c, args[1]).kind != .String do return
	flags := ""
	if len(args) > flags_at {
		a := nd(c, args[flags_at])
		if a.kind == .String do flags = str_of(c, a)
		else if a.kind != .Nil do return
	}
	pattern := str_of(c, nd(c, args[1]))
	ints := make([dynamic]i64)
	if _, e := lua_regex.exec("", pattern, flags, 0, 1, &ints); e != "" do p.err = fmt.aprintf(`[string "codemode"]:%d: re.%s: %q: %s`, n.line, fn, pattern, e)
}

// local x = <an iterator maker or a helper with values>: the first use of x that the value cannot take.
@(private = "file")
pre_local :: proc(p: ^Pre, n: ^Node) {
	c := p.c
	vars, vals := kids(c, n.vars), kids(c, n.list)
	if len(vars) != 1 || len(vals) != 1 do return
	if .Assigned in var_of(c, u32(vars[0])).flags do return
	call := nd(c, vals[0])
	if call.kind != .Call do return
	f := nd(c, call.a)
	maker, helper := "", ""
	values: []string
	if f.kind == .Global && !p.assigned[name_of(c, f)] {
		switch g := name_of(c, f); g {
		case "jsonl", "lines": maker = g
		case "check": helper, values = g, CHECK_VALUES
		case "plan_create": helper, values = g, PLAN_VALUES
		}
	} else if f.kind == .Index {
		t, k := nd(c, f.a), nd(c, f.b)
		if t.kind == .Global && k.kind == .String && !p.assigned[name_of(c, t)] {
			lib, m := name_of(c, t), str_of(c, k)
			if m == "gmatch" && (lib == "string" || lib == "re") || lib == "string" && m == "lines" do maker = fmt.aprintf("%s.%s", lib, m)
		}
	}
	if maker == "" && helper == "" do return
	x := c.p.names[var_of(c, u32(vars[0])).name].text
	for &u in c.p.nodes {
		is_x :: proc(c: ^Code, id: Node_Id, var: Node_Id) -> bool {return id != 0 && nd(c, id).kind == .Local && nd(c, id).v == u64(var)}
		if maker != "" {
			use := ""
			if u.kind == .Unary && u.op == .Len && is_x(c, u.a, vars[0]) do use = strings.concatenate({"#", x})
			else if u.kind == .Index && is_x(c, u.a, vars[0]) && nd(c, u.b).kind != .String do use = strings.concatenate({x, "[...]"})
			if use == "" do continue
			p.err = fmt.aprintf(`[string "codemode"]:%d: %s: %s(...) returns an iterator (a function), not a table` + "\nhint: collect it first: local %s = {{}}; for v in %s(...) do %s[#%s + 1] = v end; then #%s and %s[i] work. Or loop once: for v in %s(...) do ... end.", u.line, use, maker, x, maker, x, x, x, x, maker)
			return
		}
		if u.kind != .Index || !is_x(c, u.a, vars[0]) || nd(c, u.b).kind != .String do continue
		// a value named text would hide the text() function: the fix names it out
		names := make([]string, len(values))
		for v, i in values do names[i] = "out" if v == "text" else v
		list := strings.join(values, ", ")
		// check's run-time hint (report is text, not a table), as lua_precheck gave it
		hint := codemode.hint_for(c.p.src, "attempt to index a boolean value", nil) if helper == "check" else ""
		if hint == "" do hint = fmt.tprintf("take the values apart: local %s = %s{{...}}; then use them by name (text(%s)).", strings.join(names, ", ", context.temp_allocator), helper, names[len(names) - 1])
		p.err = fmt.aprintf(`[string "codemode"]:%d: %s.%s: %s{{...}} returns %s; %s is its first value (%s), not a table` + "\nhint: %s", u.line, x, str_of(c, nd(c, u.b)), helper, list, x, values[0], hint)
		return
	}
}
