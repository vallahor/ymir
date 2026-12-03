//! The codemode parity run: the same codemode scripts through two ymir-server binaries, end to
//! end, and a comparison of the codemode tool result text that each one gives the model.
//!
//!   codemode_parity REF ZIG [--fake FILE] [--out DIR] [--known FILE] [--record-known DECISION]
//!     [--backend fff|rg|walk|all] [--fff-lib FILE] [--set NAME] [--part N] [FILTER...]
//!
//! REF is the reference ymir-server, ZIG the ymir-server under test (`zig build codemode_parity
//! -Dparity_reference=REF`). Run it from the repository root. The inputs are case data: the
//! codemode text golden file (its tree and its scripts), the scripts of the evaluator golden file,
//! the chunks of tools/codemode_bench_chunks.lua, tools/codemode_parity_cases.jsonl and the
//! generated registry cases of tools/codemode_cases.jsonl. FILTER keeps cases matching "SET/NAME".
//!
//! Each case runs once per binary in the same fresh folder under a short /tmp root: a git
//! repository with the case tree in one commit, a private HOME, TMPDIR and state folder, and a
//! host started with a clean environment (`env -i`), so nothing of the user's ~/.ymir is read or
//! written. The processes an arm leaves end before the next arm starts. The model is a fake
//! provider on 127.0.0.1 (FILE, default `fake_provider` next to REF): a rule makes its first
//! answer one codemode call with the case's code, and its log keeps each request body. The client
//! connects to the host's socket, creates a session on the repository and starts one turn per
//! code. The provider text of a call is the tool message of the request after the call; is_error
//! is the state of the tool item on the wire. No real model and no network beyond 127.0.0.1.
//!
//! Both texts are normalized as in server/src/runner/codemode_text_golden_test.zig: the
//! repository folder becomes ROOT, a duration " DIGITS ms" becomes " N ms" and a word that holds
//! "/ymir-out/" becomes SPILL. Prints per case `same`, `differs` with the first different byte and
//! a window of each text, or `not run` with the reason; then the counts per set. --out DIR keeps
//! both texts of each case that is not the same. Exit 0 when all cases are the same or known, 1
//! when one differs or did not run, 2 on a usage error.
//!
//! Known: an approved difference has a record in the known file (--known FILE, default
//! tools/codemode_parity_known.jsonl): the case id, the decision that approves it and both texts
//! and is_error values. The case is `known` only when both arms give exactly the recorded texts.
//! --record-known DECISION writes a record with that decision for each selected case that is not
//! the same; select only the approved cases.
//!
//! Search arms: a case whose code calls grep, find, scout, where or refs runs once per search
//! backend the release ships (--backend, default all: fff, rg and the walk). On an arm both
//! binaries get the same environment: YMIR_FFF_LIB=FILE (fff arm, --fff-lib), /opt/homebrew/bin
//! first on PATH (rg arm), and the arm forced by each binary's own YMIR_SEARCH value. The case id
//! gets the arm (`results/scout_ops@rg`) and the counts go to the set `SET@ARM`. The case is void,
//! a failure, when a call fell back from the arm on a binary; it differs when the two binaries do
//! not both answer on the arm.
//!
//! With more than one set, or more than PART_CASES cases, each set (or part of a set) runs in its
//! own run of this program, one after the other; this run prints their lines and adds up the
//! counts, one count line per set.
const std = @import("std");
const builtin = @import("builtin");
const safe_root = @import("safe_root");
const common = @import("common.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const USAGE = "usage: codemode_parity REF ZIG [--fake FILE] [--out DIR] [--known FILE]" ++
    " [--record-known DECISION] [--backend fff|rg|walk|all] [--fff-lib FILE] [FILTER...]\n";
const GOLDEN = "server/src/codemode/testdata/codemode_text/golden.jsonl";
const VM_GOLDEN = "server/src/codemode/testdata/vm_golden.jsonl";
const BENCH = "tools/codemode_bench_chunks.lua";
const CASES_DATA = "tools/codemode_parity_cases.jsonl";
const KNOWN_DEFAULT = "tools/codemode_parity_known.jsonl";
const VM42_ROWS = "tools/parity_vm42.json";
const VM43_ROWS = "tools/parity_vm43.json";
/// The prompt of each turn: the fake provider's rule answers a user message that holds it.
const PROMPT = "YMIR-PARITY-GO";
const READY_MS = 10_000;
const RECV_MS = 20_000;
/// One turn: a bench chunk in a Debug build takes some seconds.
const TURN_MS = 180_000;
/// The longest wait for one line of the run of a set.
const SET_LINE_MS = 3_600_000;
const LINES_MAX = 200_000;
const CASES_MAX = 2000;
/// A set of more than PART_CASES cases runs in parts.
const PART_CASES = 400;
const ARGS_MAX = 1000;
const LINE_BYTES_MAX = 64 << 20;
const DEPTH_MAX = 200;
const WINDOW_BEFORE = 40;
const WINDOW_AFTER = 120;
const ENV_PATH = "PATH=/usr/bin:/bin:/usr/sbin:/sbin";
const RG_DIR = "/opt/homebrew/bin";
const POLL_MS = 50;
/// A worker can outlive its host and write into the next arm's repository.
const KILL_WAIT_MS = 5000;
const ROWS_MAX = 64;
const BYTES_MAX = 65536;
/// The page case reads three pieces of this size; its read output starts with PAGE_HEADER.
const PAGE_BYTES = 1048512;
const PAGE_HEADER = "2097025\n";
const PROCESS_HEAD = "    pid    ppid      elapsed       rss  command";

const Error = error{ OutOfMemory, Fatal, WriteFailed };

/// The search arms, in run order: the YMIR_SEARCH value of each binary and the "search" value
/// that shows the arm answered.
const Arm = enum {
    fff,
    rg,
    walk,

    fn search_value(arm: Arm, side: Side) []const u8 {
        return switch (arm) {
            .fff => "fff",
            .rg => "rg",
            .walk => switch (side) {
                .ref => "odin",
                .zig => "builtin",
            },
        };
    }

    fn answered(arm: Arm) []const u8 {
        return switch (arm) {
            .fff => "fff",
            .rg => "rg",
            .walk => "odin",
        };
    }
};
const ALL_ARMS = [_]Arm{ .fff, .rg, .walk };

const Side = enum { ref, zig };

const Kind = enum { text, description, cost };

/// A wire call with the session after a turn.
const WireStep = union(enum) {
    /// Wait for the worker's effect and result, then start the host again.
    restart,
    /// Start a new host on the same state.
    reopen,
    call: []const u8,
};

const TreeFile = struct { name: []const u8, text: []const u8 };

const Case = struct {
    set: []const u8,
    name: []const u8,
    codes: []const []const u8,
    kind: Kind = .text,
    /// Texts the arm's text must hold.
    want: []const []const u8 = &.{},
    /// A logged request whose first user message holds [0] must hold [1].
    child: ?[2][]const u8 = null,
    /// The wire step after call n is wire[n - 1].
    wire: []const ?WireStep = &.{},
    /// More fake provider rule lines.
    rules: []const []const u8 = &.{},
    /// The worker prompt of the restart scenario.
    restart: ?[]const u8 = null,
    /// The JSON text of the checks file.
    checks: ?[]const u8 = null,
    /// Null: the golden tree.
    tree: ?[]const TreeFile = null,
    prompt: ?[]const u8 = null,
    /// A repository file the case must remove.
    absent: ?[]const u8 = null,
    /// The text of a bash job: its spill, durations and pid become fixed words.
    job_text: bool = false,
    /// Print that no arm process remains after each arm.
    report_cleanup: bool = false,
    /// Check the three read completions of pages.bin.
    pages: bool = false,
    arm: ?Arm = null,
};

const Options = struct {
    ref: []const u8,
    zig: []const u8,
    fake_bin: []const u8,
    out_dir: ?[]const u8 = null,
    known_file: []const u8,
    record_decision: ?[]const u8 = null,
    backend: []const u8 = "all",
    only_set: ?[]const u8 = null,
    only_part: ?u32 = null,
    fff_lib: ?[]const u8 = null,
    filters: []const []const u8 = &.{},
    arms: []const Arm = &ALL_ARMS,
};

/// The cases that the filters keep, in add order, and the sets in the order of their first case.
const Selection = struct {
    arena: Allocator,
    options: *const Options,
    cases: std.ArrayList(Case) = .empty,
    /// The cases each filter selects: a filter that selects none stops the run.
    selected: []u32,
    set_order: std.ArrayList([]const u8) = .empty,
    /// Per set, the filters that select a case of it.
    set_filters: std.StringHashMapUnmanaged([]bool) = .empty,
    fatal: []const u8 = "",

    fn add(s: *Selection, template: Case) error{ OutOfMemory, Fatal }!void {
        const options = s.options;
        if (options.only_set) |only| {
            if (!std.mem.eql(u8, template.set, only)) return;
        }
        const plain = [_]?Arm{null};
        var armed: [ALL_ARMS.len]?Arm = undefined;
        for (options.arms, 0..) |a, i| armed[i] = a;
        const case_arms: []const ?Arm = if (searches(template.codes))
            armed[0..options.arms.len]
        else
            &plain;
        for (case_arms) |arm| {
            const id = try case_id(s.arena, template.set, template.name, arm);
            var keep = options.filters.len == 0;
            for (options.filters, 0..) |f, i| {
                if (std.mem.find(u8, id, f) == null) continue;
                keep = true;
                s.selected[i] += 1;
                const entry = try s.set_filters.getOrPut(s.arena, template.set);
                if (!entry.found_existing) {
                    entry.value_ptr.* = try s.arena.alloc(bool, options.filters.len);
                    @memset(entry.value_ptr.*, false);
                }
                entry.value_ptr.*[i] = true;
            }
            if (!keep) continue;
            if (!contains(s.set_order.items, template.set)) {
                try s.set_order.append(s.arena, template.set);
            }
            if (s.cases.items.len >= CASES_MAX) {
                s.fatal = try s.arena.print("more than {d} cases", .{CASES_MAX});
                return error.Fatal;
            }
            var c = template;
            c.arm = arm;
            try s.cases.append(s.arena, c);
        }
    }
};

fn contains(items: []const []const u8, s: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, s)) return true;
    }
    return false;
}

fn case_id(arena: Allocator, set: []const u8, name: []const u8, arm: ?Arm) ![]const u8 {
    if (arm) |a| return arena.print("{s}/{s}@{t}", .{ set, name, a });
    return arena.print("{s}/{s}", .{ set, name });
}

fn set_of(arena: Allocator, c: Case) ![]const u8 {
    if (c.arm) |a| return arena.print("{s}@{t}", .{ c.set, a });
    return c.set;
}

// ---------------------------------------------------------------------------------------------
// The calls that reach a search backend: the grep, find and scout tools and the where and refs
// helpers (`tools.grep{`, `where (`, `pcall(where,`).

fn searches(codes: []const []const u8) bool {
    for (codes) |code| {
        if (searches_text(code)) return true;
    }
    return false;
}

fn searches_text(code: []const u8) bool {
    for (0..code.len) |i| {
        for ([_][]const u8{ "tools.grep", "tools.find", "tools.scout" }) |word| {
            if (std.mem.startsWith(u8, code[i..], word) and opens_call(code, i + word.len)) {
                return true;
            }
        }
        for ([_][]const u8{ "where", "refs" }) |word| {
            if (!std.mem.startsWith(u8, code[i..], word)) continue;
            const after_name = i == 0 or !common.is_word(code[i - 1]);
            if (after_name and opens_call(code, i + word.len)) return true;
        }
        if (std.mem.startsWith(u8, code[i..], "pcall(")) {
            const at = skip_spaces(code, i + "pcall(".len);
            for ([_][]const u8{ "where", "refs" }) |word| {
                if (!std.mem.startsWith(u8, code[at..], word)) continue;
                const comma = skip_spaces(code, at + word.len);
                if (comma < code.len and code[comma] == ',') return true;
            }
        }
    }
    return false;
}

fn opens_call(code: []const u8, from: usize) bool {
    const at = skip_spaces(code, from);
    return at < code.len and (code[at] == '{' or code[at] == '(');
}

fn skip_spaces(text: []const u8, from: usize) usize {
    var at = from;
    while (at < text.len and common.is_space(text[at])) at += 1;
    return at;
}

// ---------------------------------------------------------------------------------------------
// Case data.

fn parse_json(arena: Allocator, text: []const u8) ?Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch null;
}

fn field(v: ?Value, key: []const u8) ?Value {
    const x = v orelse return null;
    if (x != .object) return null;
    return x.object.get(key);
}

fn text_of(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn items_of(v: ?Value) []const Value {
    const x = v orelse return &.{};
    return if (x == .array) x.array.items else &.{};
}

fn is_text(v: ?Value, s: []const u8) bool {
    const t = text_of(v) orelse return false;
    return std.mem.eql(u8, t, s);
}

/// The lines of a file that are not empty (Lua's "[^\n]+").
fn nonempty_lines(arena: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (out.items.len >= LINES_MAX) return error.OutOfMemory;
        try out.append(arena, line);
    }
    return out.items;
}

fn strings(arena: Allocator, v: ?Value) ![]const []const u8 {
    const x = v orelse return &.{};
    if (x == .string) return arena.dupe([]const u8, &.{x.string});
    var out: std.ArrayList([]const u8) = .empty;
    for (items_of(x)) |item| {
        if (item == .string) try out.append(arena, item.string);
    }
    return out.items;
}

fn tree_of(arena: Allocator, v: Value) ![]const TreeFile {
    if (v != .object) return &.{};
    var out: std.ArrayList(TreeFile) = .empty;
    var it = v.object.iterator();
    while (it.next()) |e| {
        const t = text_of(e.value_ptr.*) orelse continue;
        try out.append(arena, .{ .name = e.key_ptr.*, .text = t });
    }
    return out.items;
}

const Loader = struct {
    arena: Allocator,
    io: Io,
    selection: *Selection,
    default_tree: []const TreeFile = &.{},

    fn fail(l: *Loader, comptime format: []const u8, args: anytype) error{ OutOfMemory, Fatal } {
        l.selection.fatal = try l.arena.print(format, args);
        return error.Fatal;
    }

    fn read(l: *Loader, path: []const u8) ![]const u8 {
        return switch (try common.read_file(l.arena, l.io, Io.Dir.cwd(), path)) {
            .ok => |bytes| bytes,
            .failed => |why| l.fail("{s}", .{why}),
        };
    }

    fn decode(l: *Loader, path: []const u8, line: []const u8) !Value {
        return parse_json(l.arena, line) orelse l.fail("{s}: a line is not JSON", .{path});
    }

    fn golden(l: *Loader) !void {
        const lines = try nonempty_lines(l.arena, try l.read(GOLDEN));
        for (lines, 0..) |line, i| {
            const v = try l.decode(GOLDEN, line);
            if (i == 0) {
                l.default_tree = try tree_of(l.arena, field(v, "tree") orelse .null);
                continue;
            }
            const name = text_of(field(v, "name")) orelse return l.fail("{s}: no name", .{GOLDEN});
            if (std.mem.eql(u8, name, "find_limit")) {
                // In the live comparison the host makes private files at the repo root.
                // Use the two files in src to test truncation without those files.
                try l.selection.add(.{
                    .set = "golden",
                    .name = name,
                    .codes = &.{"text(tools.find{pattern=\"*\", path=\"src\", limit=1})"},
                    .want = &.{"shown: 1 of 2 files"},
                });
            } else {
                const codes = try strings(l.arena, field(v, "code"));
                try l.selection.add(.{ .set = "golden", .name = name, .codes = codes });
            }
        }
    }

    fn vm(l: *Loader) !void {
        const lines = try nonempty_lines(l.arena, try l.read(VM_GOLDEN));
        for (lines, 1..) |line, i| {
            const v = try l.decode(VM_GOLDEN, line);
            const name = try l.arena.print("{d:0>2}", .{i});
            try l.selection.add(.{
                .set = "vm",
                .name = name,
                .codes = try strings(l.arena, field(v, "code")),
            });
        }
    }

    fn bench(l: *Loader) !void {
        const text = try l.read(BENCH);
        var at: usize = 0;
        while (bench_chunk(text, at)) |chunk| {
            at = chunk.end;
            try l.selection.add(.{
                .set = "bench",
                .name = chunk.name,
                .codes = try l.arena.dupe([]const u8, &.{chunk.code}),
            });
        }
    }

    /// The case data file: one case per line, and a `cases_file` line where the registry cases
    /// of that file come.
    fn data(l: *Loader) !void {
        const lines = try nonempty_lines(l.arena, try l.read(CASES_DATA));
        for (lines) |line| {
            const v = try l.decode(CASES_DATA, line);
            if (text_of(field(v, "cases_file"))) |file| {
                try l.registry(file);
                continue;
            }
            try l.selection.add(try l.case_of(v));
        }
    }

    /// The generated registry cases (`zig build codemode_cases` writes the file from the
    /// reference's registry); no cases when the file is absent.
    fn registry(l: *Loader, file: []const u8) !void {
        if (!common.exists(l.io, Io.Dir.cwd(), file)) return;
        const lines = try nonempty_lines(l.arena, try l.read(file));
        for (lines) |line| {
            const v = try l.decode(file, line);
            const id = text_of(field(v, "id")) orelse continue;
            try l.selection.add(.{
                .set = "registry",
                .name = id,
                .codes = try strings(l.arena, field(v, "code")),
                .tree = if (field(v, "tree")) |t| try tree_of(l.arena, t) else null,
                .prompt = text_of(field(v, "prompt")),
            });
        }
    }

    fn case_of(l: *Loader, v: Value) !Case {
        const a = l.arena;
        var c: Case = .{
            .set = text_of(field(v, "set")) orelse return l.fail("{s}: no set", .{CASES_DATA}),
            .name = text_of(field(v, "name")) orelse return l.fail("{s}: no name", .{CASES_DATA}),
            .codes = try strings(a, field(v, "code")),
            .want = try strings(a, field(v, "want")),
            .rules = try strings(a, field(v, "rules")),
            .restart = text_of(field(v, "restart")),
            .prompt = text_of(field(v, "prompt")),
            .absent = text_of(field(v, "absent")),
            .job_text = field(v, "job_text") != null,
            .report_cleanup = field(v, "report_cleanup") != null,
            .pages = field(v, "pages") != null,
        };
        if (text_of(field(v, "kind"))) |kind| {
            c.kind = std.meta.stringToEnum(Kind, kind) orelse
                return l.fail("{s}: unknown kind {s}", .{ CASES_DATA, kind });
        }
        const child = try strings(a, field(v, "child"));
        if (child.len == 2) c.child = .{ child[0], child[1] };
        if (field(v, "checks")) |checks| c.checks = try encode(a, checks);
        if (field(v, "wire")) |wire| c.wire = try l.wire_of(wire);
        if (field(v, "tree")) |t| c.tree = try tree_of(a, t);
        if (field(v, "tree_files")) |t| c.tree = try l.tree_files(t);
        if (field(v, "tree_repeat")) |t| c.tree = try l.tree_repeat(t);
        return c;
    }

    fn wire_of(l: *Loader, v: Value) ![]const ?WireStep {
        if (v != .object) return l.fail("{s}: wire is not an object", .{CASES_DATA});
        var steps: std.ArrayList(?WireStep) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const n = std.fmt.parseInt(u32, e.key_ptr.*, 10) catch 0;
            const method = text_of(e.value_ptr.*) orelse "";
            if (n == 0 or n > CASES_MAX or method.len == 0) {
                return l.fail("{s}: bad wire step {s}", .{ CASES_DATA, e.key_ptr.* });
            }
            while (steps.items.len < n) try steps.append(l.arena, null);
            steps.items[n - 1] = if (std.mem.eql(u8, method, "restart"))
                .restart
            else if (std.mem.eql(u8, method, "reopen"))
                .reopen
            else
                .{ .call = method };
        }
        return steps.items;
    }

    /// `{"dir": D, "names": [...]}`: each file D/NAME as NAME.
    fn tree_files(l: *Loader, v: Value) ![]const TreeFile {
        const dir = text_of(field(v, "dir")) orelse return l.fail("{s}: tree_files", .{CASES_DATA});
        var out: std.ArrayList(TreeFile) = .empty;
        for (items_of(field(v, "names"))) |name| {
            const n = text_of(name) orelse continue;
            const file = try common.join(l.arena, &.{ dir, n });
            try out.append(l.arena, .{ .name = n, .text = try l.read(file) });
        }
        return out.items;
    }

    /// `{"NAME": [[BYTES, COUNT], ...]}`: each file the repeated parts one after the other.
    fn tree_repeat(l: *Loader, v: Value) ![]const TreeFile {
        if (v != .object) return l.fail("{s}: tree_repeat", .{CASES_DATA});
        var out: std.ArrayList(TreeFile) = .empty;
        var it = v.object.iterator();
        while (it.next()) |e| {
            var bytes: std.ArrayList(u8) = .empty;
            for (items_of(e.value_ptr.*)) |part| {
                const p = items_of(part);
                if (p.len != 2 or p[0] != .string or p[1] != .integer or p[1].integer < 0) {
                    return l.fail("{s}: tree_repeat part", .{CASES_DATA});
                }
                if (p[1].integer > LINE_BYTES_MAX) return l.fail(
                    "{s}: tree_repeat size",
                    .{CASES_DATA},
                );
                for (0..@intCast(p[1].integer)) |_| try bytes.appendSlice(l.arena, p[0].string);
            }
            try out.append(l.arena, .{ .name = e.key_ptr.*, .text = bytes.items });
        }
        return out.items;
    }
};

const BenchChunk = struct { name: []const u8, code: []const u8, end: usize };

/// The next bench chunk at or after `from`: `{ name = "N", code = [[...]] }`; a newline right
/// after `[[` is not part of the string.
fn bench_chunk(text: []const u8, from: usize) ?BenchChunk {
    const head = "{ name = \"";
    var at = from;
    while (std.mem.findPos(u8, text, at, head)) |start| {
        at = start + 1;
        const name_start = start + head.len;
        var i = name_start;
        while (i < text.len and common.is_word(text[i])) i += 1;
        if (i == name_start) continue;
        const middle = "\", code = [[";
        if (!std.mem.startsWith(u8, text[i..], middle)) continue;
        var code_start = i + middle.len;
        if (code_start < text.len and text[code_start] == '\n') code_start += 1;
        const close = std.mem.findPos(u8, text, code_start, "]] }") orelse return null;
        return .{
            .name = text[name_start..i],
            .code = text[code_start..close],
            .end = close + "]] }".len,
        };
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// JSON text as the script library's json.encode writes it: object keys sorted by their bytes.

fn encode(arena: Allocator, v: Value) error{OutOfMemory}![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    write_json(arena, &aw.writer, v, 0) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        error.TooDeep => return "null",
    };
    return aw.toOwnedSlice();
}

fn write_json(
    arena: Allocator,
    w: *Io.Writer,
    v: Value,
    depth: u32,
) error{ OutOfMemory, WriteFailed, TooDeep }!void {
    if (depth >= DEPTH_MAX) return error.TooDeep;
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try common.write_json_string(w, s),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeByte(',');
                try write_json(arena, w, item, depth + 1);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            const keys = try arena.dupe([]const u8, o.keys());
            std.mem.sort([]const u8, keys, {}, common.less);
            try w.writeByte('{');
            for (keys, 0..) |key, i| {
                if (i > 0) try w.writeByte(',');
                try common.write_json_string(w, key);
                try w.writeByte(':');
                try write_json(arena, w, o.get(key).?, depth + 1);
            }
            try w.writeByte('}');
        },
    }
}

/// tostring of a decoded JSON value: nil for an absent value or null.
fn lua_text(arena: Allocator, v: ?Value) ![]const u8 {
    const x = v orelse return "nil";
    return switch (x) {
        .null => "nil",
        .bool => |b| if (b) "true" else "false",
        .string => |s| s,
        .integer => |n| arena.print("{d}", .{n}),
        else => encode(arena, x),
    };
}

/// A value as a table key: its JSON text; null for an absent value or null.
fn key_text(arena: Allocator, v: ?Value) !?[]const u8 {
    const x = v orelse return null;
    if (x == .null) return null;
    if (x == .string) return x.string;
    return try encode(arena, x);
}

// ---------------------------------------------------------------------------------------------
// The normalization of the texts.

fn is_hex(c: u8) bool {
    return std.ascii.isHex(c);
}

fn count_while(text: []const u8, from: usize, comptime pred: fn (u8) bool) usize {
    var n: usize = 0;
    while (from + n < text.len and pred(text[from + n])) n += 1;
    return n;
}

fn is_digit(c: u8) bool {
    return std.ascii.isDigit(c);
}

fn is_lower(c: u8) bool {
    return std.ascii.isLower(c);
}

fn is_alpha(c: u8) bool {
    return std.ascii.isAlphabetic(c);
}

fn is_elapsed_byte(c: u8) bool {
    return std.ascii.isDigit(c) or c == ':' or c == '-';
}

/// A text match of one pattern at `at`: the end of the match and the replacement.
const Match = struct { end: usize, with: []const u8 };
const Matcher = fn (arena: Allocator, text: []const u8, at: usize) error{OutOfMemory}!?Match;

/// gsub with one pattern: each match from left to right, no overlap.
fn substitute(arena: Allocator, text: []const u8, comptime matcher: Matcher) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    var copied: usize = 0;
    while (at < text.len) {
        if (try matcher(arena, text, at)) |m| {
            try out.appendSlice(arena, text[copied..at]);
            try out.appendSlice(arena, m.with);
            at = m.end;
            copied = m.end;
        } else {
            at += 1;
        }
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// A literal head, then one or more bytes of a class, then a literal tail: `head%d+tail`.
fn literal_run(
    text: []const u8,
    at: usize,
    head: []const u8,
    comptime pred: fn (u8) bool,
    tail: []const u8,
) ?usize {
    if (!std.mem.startsWith(u8, text[at..], head)) return null;
    const n = count_while(text, at + head.len, pred);
    if (n == 0) return null;
    const end = at + head.len + n;
    if (!std.mem.startsWith(u8, text[end..], tail)) return null;
    return end + tail.len;
}

fn fixed(
    comptime head: []const u8,
    comptime pred: fn (u8) bool,
    comptime tail: []const u8,
    comptime with: []const u8,
) Matcher {
    return struct {
        fn match(_: Allocator, text: []const u8, at: usize) error{OutOfMemory}!?Match {
            const end = literal_run(text, at, head, pred, tail) orelse return null;
            return .{ .end = end, .with = with };
        }
    }.match;
}

/// yw_HEX16 becomes yw_ID.
fn match_worker(_: Allocator, text: []const u8, at: usize) error{OutOfMemory}!?Match {
    if (!std.mem.startsWith(u8, text[at..], "yw_")) return null;
    if (count_while(text, at + 3, is_hex) < 16) return null;
    return .{ .end = at + 19, .with = "yw_ID" };
}

/// A scout evidence id sN-XX becomes sN-ID (`%f[%w]s(%d+)%-%l%l%f[^%w]`).
fn match_scout(arena: Allocator, text: []const u8, at: usize) error{OutOfMemory}!?Match {
    if (text[at] != 's') return null;
    if (at > 0 and common.is_alnum(text[at - 1])) return null;
    const digits = count_while(text, at + 1, is_digit);
    if (digits == 0) return null;
    const dash = at + 1 + digits;
    if (dash + 2 >= text.len or text[dash] != '-') return null;
    if (!is_lower(text[dash + 1]) or !is_lower(text[dash + 2])) return null;
    const end = dash + 3;
    if (end < text.len and common.is_alnum(text[end])) return null;
    return .{ .end = end, .with = try arena.print("s{s}-ID", .{text[at + 1 .. dash]}) };
}

/// The elapsed time of a process row: `\n( +%d+ )[%d:%-]*%d:%d%d ` keeps the group.
fn match_elapsed(arena: Allocator, text: []const u8, at: usize) error{OutOfMemory}!?Match {
    if (text[at] != '\n') return null;
    const spaces = count_while(text, at + 1, struct {
        fn f(c: u8) bool {
            return c == ' ';
        }
    }.f);
    if (spaces == 0) return null;
    const digits = count_while(text, at + 1 + spaces, is_digit);
    if (digits == 0) return null;
    const group_end = at + 1 + spaces + digits;
    if (group_end >= text.len or text[group_end] != ' ') return null;
    const run_start = group_end + 1;
    const run = count_while(text, run_start, is_elapsed_byte);
    const run_end = run_start + run;
    if (run < 4 or run_end >= text.len or text[run_end] != ' ') return null;
    const last = text[run_end - 4 .. run_end];
    if (!is_digit(last[0]) or last[1] != ':' or !is_digit(last[2]) or !is_digit(last[3])) {
        return null;
    }
    return .{
        .end = run_end + 1,
        .with = try arena.print("\n{s}ELAPSED ", .{text[at + 1 .. group_end + 1]}),
    };
}

/// A notice word with a nonce: `[ymir WORD #HEX]` becomes `[ymir WORD #NONCE]`.
fn match_notice(arena: Allocator, text: []const u8, at: usize) error{OutOfMemory}!?Match {
    const head = "[ymir ";
    if (!std.mem.startsWith(u8, text[at..], head)) return null;
    const word = count_while(text, at + head.len, is_alpha);
    if (word == 0) return null;
    const hash = at + head.len + word;
    const end = literal_run(text, hash, " #", is_hex, "]") orelse return null;
    return .{ .end = end, .with = try arena.print("{s}NONCE]", .{text[at .. hash + 2]}) };
}

/// The values of the run's machine and clock, the same in neither arm: a worker id, a scout
/// evidence id, the elapsed time of a process row, the seconds of a wait that timed out, a
/// duration of minutes and seconds, and the process tables of procs{} (the processes of this
/// machine, which come and go between the two arms) become one PROCESS ROWS: the text from the
/// first table head to the end of the last process row, with their JSON items and any cut
/// notice inside.
fn machine_values(arena: Allocator, input: []const u8) ![]const u8 {
    var text = try substitute(arena, input, match_worker);
    text = try substitute(arena, text, match_scout);
    text = try substitute(arena, text, match_elapsed);
    text = try substitute(arena, text, fixed("not found in ", is_digit, " s", "not found in N s"));
    const timeout = "\"reason\":\"timeout\",\"seconds\":";
    text = try substitute(arena, text, fixed(timeout, is_digit, "", timeout ++ "N"));
    text = try substitute(arena, text, match_duration);
    const first = std.mem.find(u8, text, PROCESS_HEAD) orelse return text;
    var last: ?usize = null;
    var at = first;
    while (std.mem.findPos(u8, text, at, " KB  ")) |k| {
        last = k + " KB  ".len;
        at = k + " KB  ".len;
    }
    // `last` is the end of the last " KB  ".
    const row_end = last orelse return text;
    // A row in plain text ends at its newline: its command can hold a raw quote (a process
    // argument with JSON in it). A row inside a JSON string (it starts after an escaped newline)
    // ends at an escaped newline or at the quote that ends the string; a quote of its command
    // is escaped there.
    var in_json = false;
    var k = row_end - 1;
    while (k >= 1) : (k -= 1) {
        if (text[k] == '\n') break;
        if (text[k] == 'n' and text[k - 1] == '\\') {
            in_json = true;
            break;
        }
    }
    var stop = row_end;
    while (stop < text.len) {
        const c = text[stop];
        if (c == '\n') break;
        if (in_json and (c == '"' or std.mem.startsWith(u8, text[stop..], "\\n"))) break;
        stop += if (in_json and c == '\\') 2 else 1;
    }
    return std.mem.concat(arena, u8, &.{
        text[0..first], "PROCESS ROWS", text[@min(stop, text.len)..],
    });
}

/// ` · %d+m %d+s]` becomes ` · DURATION]`.
fn match_duration(_: Allocator, text: []const u8, at: usize) error{OutOfMemory}!?Match {
    const minutes = literal_run(text, at, " · ", is_digit, "m ") orelse return null;
    const seconds = count_while(text, minutes, is_digit);
    if (seconds == 0) return null;
    if (!std.mem.startsWith(u8, text[minutes + seconds ..], "s]")) return null;
    return .{ .end = minutes + seconds + 2, .with = " · DURATION]" };
}

/// Each `from` that no name byte follows becomes `to`: the folder ".../r" in ".../rules.tsv"
/// stays.
fn replace_plain(arena: Allocator, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (from.len == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, from)) |i| {
        const j = i + from.len;
        at = j;
        const name_byte = j < text.len and (common.is_word(text[j]) or text[j] == '.' or
            text[j] == '-');
        if (name_byte) continue;
        try out.appendSlice(arena, text[start..i]);
        try out.appendSlice(arena, to);
        start = j;
    }
    if (start == 0) return text;
    try out.appendSlice(arena, text[start..]);
    return out.items;
}

/// The run's own values out, as the golden test does: each form of the repository folder
/// becomes ROOT, each form of the private HOME (a language server error names its checks.json)
/// HOME, a duration " N ms", a spill path (from the space before "/ymir-out/" to the next space
/// or newline) SPILL.
fn normal(
    arena: Allocator,
    input: []const u8,
    roots: []const []const u8,
    homes: []const []const u8,
) ![]const u8 {
    var text = input;
    for (roots) |r| text = try replace_plain(arena, text, r, "ROOT");
    for (homes) |h| text = try replace_plain(arena, text, h, "HOME");
    text = try substitute(arena, text, fixed(" ", is_digit, " ms", " N ms"));
    // A table's address and the random nonce of a notice differ on each run.
    text = try substitute(arena, text, fixed("table: 0x", is_hex, "", "table: ADDR"));
    text = try substitute(arena, text, fixed("[ymir #", is_hex, "]", "[ymir #NONCE]"));
    text = try substitute(arena, text, fixed("without #", is_hex, " ", "without #NONCE "));
    text = try substitute(arena, text, match_notice);
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, "/ymir-out/")) |k| {
        var from: usize = 0;
        var i = k;
        while (i > 0) : (i -= 1) {
            if (rest[i - 1] == ' ') {
                from = i;
                break;
            }
        }
        const stop = std.mem.findAnyPos(u8, rest, k, " \n") orelse rest.len;
        try out.appendSlice(arena, rest[0..from]);
        try out.appendSlice(arena, "SPILL");
        rest = rest[stop..];
    }
    try out.appendSlice(arena, rest);
    return machine_values(arena, out.items);
}

/// The text of a bash job: its spill path, durations and pid.
fn job_text(arena: Allocator, input: []const u8) ![]const u8 {
    var text = input;
    const head = "\"spill\":\"";
    if (std.mem.find(u8, text, head)) |k| {
        const start = k + head.len;
        const end = std.mem.findScalarPos(u8, text, start, '"') orelse text.len;
        if (end > start and end < text.len) {
            text = try replace_plain(arena, text, text[start..end], "SPILL");
        }
    }
    text = try substitute(arena, text, fixed("\"ms\":", is_digit, "", "\"ms\":0"));
    text = try substitute(arena, text, fixed(" · ", is_digit, " ms · ", " · N ms · "));
    text = try substitute(arena, text, fixed("(pid ", is_digit, ")", "(pid PID)"));
    return text;
}

// ---------------------------------------------------------------------------------------------
// The provider log.

/// The text of a chat message's content: a string or a list of text parts.
fn content_text(arena: Allocator, content: ?Value) !?[]const u8 {
    const c = content orelse return null;
    switch (c) {
        .string => |s| return s,
        .object => return "",
        .array => |a| {
            var out: std.ArrayList(u8) = .empty;
            for (a.items) |part| {
                if (text_of(field(part, "text"))) |t| try out.appendSlice(arena, t);
            }
            return out.items;
        },
        else => return null,
    }
}

fn message_key(arena: Allocator, id: ?Value, text: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ try lua_text(arena, id), "\x00", text });
}

/// The provider texts of the codemode calls: each tool message, by its tool_call_id and text, in
/// the order of the first logged request that has it. A fold drops earlier tool messages from
/// the later requests, so the last request alone does not hold them all. A request with one of
/// the test prompts belongs to the parent; ignore the child's separate results. Call ids can
/// repeat, so the text tells them apart. Empty: no parent request holds a tool result.
fn provider_texts(
    arena: Allocator,
    log: []const u8,
    prompts: []const []const u8,
) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.tokenizeScalar(u8, log, '\n');
    while (it.next()) |line| {
        if (std.mem.find(u8, line, "\"role\":\"tool\"") == null) continue;
        const body = parse_json(arena, line) orelse continue;
        const messages = items_of(field(body, "messages"));
        var parent = false;
        for (messages) |m| {
            if (!is_text(field(m, "role"), "user")) continue;
            const said = try content_text(arena, field(m, "content")) orelse continue;
            if (contains(prompts, said)) {
                parent = true;
                break;
            }
        }
        if (!parent) continue;
        for (messages) |m| {
            if (!is_text(field(m, "role"), "tool")) continue;
            const t = try content_text(arena, field(m, "content")) orelse continue;
            const key = try message_key(arena, field(m, "tool_call_id"), t);
            const entry = try seen.getOrPut(arena, key);
            if (!entry.found_existing) try found.append(arena, t);
        }
    }
    return found.items;
}

/// The description of the codemode tool in the first logged request that has tools.
fn description_text(arena: Allocator, log: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, log, '\n');
    while (it.next()) |line| {
        const body = parse_json(arena, line) orelse continue;
        const tools = field(body, "tools") orelse continue;
        if (tools != .array) continue;
        for (tools.array.items) |t| {
            if (t != .object) continue;
            const f = field(t, "function") orelse t;
            if (!is_text(field(f, "name"), "codemode")) continue;
            if (text_of(field(f, "description"))) |d| return d;
        }
    }
    return null;
}

/// The cost proxies of a run from its provider log. The fake provider logs requests, not
/// answers: usage and cost are unknown, not zero.
const Cost = struct {
    requests: u32 = 0,
    /// Tool-result bytes the model saw: each distinct tool message once.
    tool_result_bytes: u64 = 0,
    /// Read calls of a path read before, in the code of the codemode calls.
    repeated_reads: u32 = 0,
    /// Requests of a conversation whose messages do not start with the messages of the
    /// conversation's last request. A conversation is the requests with the same first user
    /// message.
    prefix_changes: u32 = 0,
    conversations: u32 = 0,
    logical_turns: u32 = 0,
    /// With an effect file (the restart scenario): model switches, lines of the effect file and
    /// completion notices in the parent's requests.
    effect: ?struct { model_switches: u32 = 0, parent_notices: u32 = 0, tool_effects: u32 = 0 } =
        null,

    /// json.encode of the proxies: keys sorted.
    fn text(c: Cost, arena: Allocator) ![]const u8 {
        var aw: Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        w.print("{{\"conversations\":{d},\"logical_turns\":{d}", .{
            c.conversations, c.logical_turns,
        }) catch return error.OutOfMemory;
        if (c.effect) |e| w.print(",\"model_switches\":{d},\"parent_notices\":{d}", .{
            e.model_switches, e.parent_notices,
        }) catch return error.OutOfMemory;
        w.print(",\"prefix_changes\":{d},\"repeated_reads\":{d},\"requests\":{d}", .{
            c.prefix_changes, c.repeated_reads, c.requests,
        }) catch return error.OutOfMemory;
        if (c.effect) |e| w.print(",\"tool_effects\":{d}", .{e.tool_effects}) catch
            return error.OutOfMemory;
        w.print(",\"tool_result_bytes\":{d}", .{c.tool_result_bytes}) catch
            return error.OutOfMemory;
        if (c.effect != null) w.writeAll(",\"usage\":\"unknown\"") catch return error.OutOfMemory;
        w.writeAll("}") catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }
};

fn cost_of(arena: Allocator, log: []const u8, effect: ?[]const u8) !Cost {
    var m: Cost = .{};
    var model: ?[]const u8 = null;
    var notices: std.StringHashMapUnmanaged(void) = .empty;
    if (effect) |e| m.effect = .{ .tool_effects = @intCast(std.mem.count(u8, e, "\n")) };
    var seen_tool: std.StringHashMapUnmanaged(void) = .empty;
    var seen_call: std.StringHashMapUnmanaged(void) = .empty;
    var read_paths: std.StringHashMapUnmanaged(void) = .empty;
    var last: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, log, '\n');
    while (it.next()) |line| {
        const body = parse_json(arena, line) orelse continue;
        const messages = field(body, "messages") orelse continue;
        if (messages != .array) continue;
        m.requests += 1;
        if (m.effect) |*e| {
            const body_model = try key_text(arena, field(body, "model"));
            if (model != null and !optional_eql(body_model, model)) e.model_switches += 1;
            model = body_model;
        }
        var encoded: std.ArrayList([]const u8) = .empty;
        var key: ?[]const u8 = null;
        var request_notices: u32 = 0;
        for (messages.array.items) |msg| {
            try encoded.append(arena, try encode(arena, msg));
            const user = is_text(field(msg, "role"), "user");
            if (key == null and user) key = try content_text(
                arena,
                field(msg, "content"),
            ) orelse "";
            const said = if (user) try content_text(arena, field(msg, "content")) orelse "" else "";
            if (m.effect != null) {
                if (key) |k| {
                    const parent = std.mem.find(u8, k, PROMPT) != null;
                    if (parent and std.mem.find(u8, said, "[ymir_worker completed]") != null) {
                        request_notices += 1;
                        try notices.put(arena, said, {});
                    }
                }
            }
            if (is_text(field(msg, "role"), "tool")) {
                const t = try content_text(arena, field(msg, "content")) orelse "";
                const id = try message_key(arena, field(msg, "tool_call_id"), t);
                const entry = try seen_tool.getOrPut(arena, id);
                if (!entry.found_existing) m.tool_result_bytes += t.len;
            }
            for (items_of(field(msg, "tool_calls"))) |call| {
                const arguments = try lua_text(arena, field(field(call, "function"), "arguments"));
                const id = try std.mem.concat(arena, u8, &.{
                    try lua_text(arena, field(call, "id")), "\x00", arguments,
                });
                const entry = try seen_call.getOrPut(arena, id);
                if (entry.found_existing) continue;
                var at: usize = 0;
                while (read_path(arguments, at)) |p| {
                    at = p.end;
                    const path_entry = try read_paths.getOrPut(arena, p.path);
                    if (path_entry.found_existing) m.repeated_reads += 1;
                }
            }
        }
        if (m.effect) |*e| e.parent_notices = @max(e.parent_notices, request_notices);
        const k = key orelse "";
        if (last.get(k)) |before| {
            for (before, 0..) |e, i| {
                if (i >= encoded.items.len or !std.mem.eql(u8, encoded.items[i], e)) {
                    m.prefix_changes += 1;
                    break;
                }
            }
        } else {
            m.conversations += 1;
        }
        try last.put(arena, k, encoded.items);
    }
    if (m.effect) |*e| e.parent_notices = @max(e.parent_notices, notices.count());
    return m;
}

fn optional_eql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

const ReadPath = struct { path: []const u8, end: usize };

/// The next `read%s*{%s*path%s*=%s*\\?"PATH` at or after `from`.
fn read_path(text: []const u8, from: usize) ?ReadPath {
    var at = from;
    while (std.mem.findPos(u8, text, at, "read")) |start| {
        at = start + 1;
        var i = skip_spaces(text, start + 4);
        if (i >= text.len or text[i] != '{') continue;
        i = skip_spaces(text, i + 1);
        if (!std.mem.startsWith(u8, text[i..], "path")) continue;
        i = skip_spaces(text, i + 4);
        if (i >= text.len or text[i] != '=') continue;
        i = skip_spaces(text, i + 1);
        if (i < text.len and text[i] == '\\') i += 1;
        if (i >= text.len or text[i] != '"') continue;
        const path_start = i + 1;
        var end = path_start;
        while (end < text.len and text[end] != '"' and text[end] != '\\') end += 1;
        if (end == path_start) continue;
        return .{ .path = text[path_start..end], .end = end };
    }
    return null;
}

/// Whether the child's first logged request holds `evidence`; null until its request arrives.
fn child_holds(arena: Allocator, log: []const u8, marker: []const u8, evidence: []const u8) !?bool {
    var it = std.mem.tokenizeScalar(u8, log, '\n');
    while (it.next()) |line| {
        const body = parse_json(arena, line) orelse continue;
        const messages = field(body, "messages") orelse continue;
        if (messages != .array) continue;
        for (messages.array.items) |m| {
            if (!is_text(field(m, "role"), "user")) continue;
            const t = try content_text(arena, field(m, "content")) orelse "";
            if (std.mem.find(u8, t, marker) != null) {
                return std.mem.find(u8, line, evidence) != null;
            }
            break;
        }
    }
    return null;
}

/// The user text of call `i`: the fake provider's rule for that call matches it and no other
/// call's text. The case's request (the explore block reads its names) comes before the mark.
fn turn_text(arena: Allocator, c: Case, i: usize) ![]const u8 {
    const mark = if (i == 1) PROMPT else try arena.print("YMIR-PARITY-CALL-{d}", .{i});
    if (c.prompt) |p| return arena.print("{s} {s}", .{ p, mark });
    return mark;
}

// ---------------------------------------------------------------------------------------------
// The comparison of the provider rows of vm/42 and vm/43.

const Row = struct { first: usize, last: usize, text: []const u8 };
const RowSpec = struct { name: []const u8, first: usize, last: usize, source: []const u8 };

/// Recognize the starts printed by the case scripts, not a prefix of an expected value.
/// Preserve continuations, blank lines and the final byte. A missing or extra row fails.
fn provider_rows(arena: Allocator, s: []const u8) ![]const Row {
    var physical: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line| {
        if (physical.items.len >= LINES_MAX) return error.OutOfMemory;
        try physical.append(arena, line);
    }
    const lines = physical.items;
    var rows: std.ArrayList(Row) = .empty;
    var first: usize = 1;
    var trace = false;
    // Lines are numbered from 1, as the reference row ranges are.
    for (2..lines.len + 1) |i| {
        const line = lines[i - 1];
        if (std.mem.startsWith(u8, line, "trace[")) trace = true;
        const next_trace = i < lines.len and std.mem.startsWith(u8, lines[i], "trace[");
        if (trace or starts_with_word_then(line, " true ") or
            starts_with_word_then(line, " false ") or
            std.mem.startsWith(u8, line, "[ymir guide]") or (line.len == 0 and next_trace))
        {
            try rows.append(arena, try row_of(arena, lines, first, i - 1));
            first = i;
        }
    }
    try rows.append(arena, try row_of(arena, lines, first, lines.len));
    return rows.items;
}

fn row_of(arena: Allocator, lines: []const []const u8, first: usize, last: usize) !Row {
    const text = if (first > last) "" else try std.mem.join(arena, "\n", lines[first - 1 .. last]);
    return .{ .first = first, .last = last, .text = text };
}

/// `^%S+` then `rest`.
fn starts_with_word_then(line: []const u8, rest: []const u8) bool {
    var n: usize = 0;
    while (n < line.len and !common.is_space(line[n])) n += 1;
    return n > 0 and std.mem.startsWith(u8, line[n..], rest);
}

fn window(text: []const u8, at: usize) []const u8 {
    const from = if (at > WINDOW_BEFORE) at - WINDOW_BEFORE - 1 else 0;
    return text[@min(from, text.len)..@min(text.len, at + WINDOW_AFTER)];
}

/// The first different byte, counted from 1; null when the texts are the same.
fn first_difference(a: []const u8, b: []const u8) ?usize {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        if (a[i] != b[i]) return i + 1;
    }
    if (a.len != b.len) return n + 1;
    return null;
}

// ---------------------------------------------------------------------------------------------
// The processes of a run.

fn now_ms(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn pause(io: Io) void {
    io.sleep(.fromMilliseconds(POLL_MS), .awake) catch |err| switch (err) {
        // A canceled pause ends early; the caller's deadline check still holds.
        error.Canceled => {},
    };
}

/// A child in its own process group: a kill ends the group.
const Handle = struct {
    child: std.process.Child,

    fn kill(h: *Handle, io: Io) void {
        if (h.child.id) |pid| {
            std.posix.kill(-pid, .KILL) catch |err| switch (err) {
                error.ProcessNotFound, error.PermissionDenied => {},
                else => {},
            };
        }
        h.child.kill(io);
    }
};

/// A line connection to the host's socket, with a timeout per read.
const Conn = struct {
    stream: Io.net.Stream,
    pending: std.ArrayList(u8) = .empty,
    /// The start of the next line in `pending`.
    start: usize = 0,

    const Recv = union(enum) { line: []const u8, timeout, closed };

    fn send(c: *Conn, text: []const u8) bool {
        const fd = c.stream.socket.handle;
        var at: usize = 0;
        var rounds: u32 = 0;
        while (at < text.len) : (rounds += 1) {
            if (rounds >= LINE_BYTES_MAX) return false;
            const n = std.c.write(fd, text[at..].ptr, @min(text.len - at, 1 << 20));
            if (n < 0) {
                if (std.posix.errno(n) == .INTR or std.posix.errno(n) == .AGAIN) continue;
                return false;
            }
            at += @intCast(n);
        }
        const newline = std.c.write(fd, "\n", 1);
        return newline == 1;
    }

    /// The next line without its newline, copied into `arena`.
    fn recv(c: *Conn, arena: Allocator, timeout_ms: i64) !Recv {
        const fd = c.stream.socket.handle;
        var buffer: [64 * 1024]u8 = undefined;
        const deadline = now_ms(std.Io.Threaded.global_single_threaded.io()) + timeout_ms;
        _ = deadline;
        var waited: i64 = 0;
        while (true) {
            if (std.mem.findScalarPos(u8, c.pending.items, c.start, '\n')) |end| {
                const line = try arena.dupe(u8, c.pending.items[c.start..end]);
                c.start = end + 1;
                if (c.start == c.pending.items.len) {
                    c.pending.clearRetainingCapacity();
                    c.start = 0;
                }
                return .{ .line = line };
            }
            if (c.pending.items.len > LINE_BYTES_MAX) return .closed;
            if (waited >= timeout_ms) return .timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const step: i64 = @min(timeout_ms - waited, 1000);
            const ready = std.posix.poll(&fds, @intCast(step)) catch return .closed;
            if (ready == 0) {
                waited += step;
                continue;
            }
            const n = std.posix.read(fd, &buffer) catch return .closed;
            if (n == 0) return .closed;
            try c.pending.appendSlice(std.heap.page_allocator, buffer[0..n]);
        }
    }

    fn close(c: *Conn, io: Io) void {
        c.stream.close(io);
        c.pending.deinit(std.heap.page_allocator);
        c.* = undefined;
    }
};

const ArmCall = struct {
    tool: []const u8,
    search: ?[]const u8 = null,
    wanted: ?[]const u8 = null,
};

const ArmResult = struct {
    text: []const u8,
    is_error: bool,
    failed: []const []const u8,
    calls: []const ArmCall,
};

const Outcome = union(enum) { ok: ArmResult, not_run: []const u8 };

const Receipt = struct { offset: i64, digest: ?[]const u8 };

fn fingerprint(arena: Allocator, bytes: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return arena.print("{d}:{s}", .{ bytes.len, &std.fmt.bytesToHex(digest, .lower) });
}

fn lua_bool(b: bool) []const u8 {
    return if (b) "true" else "false";
}

/// The state of one set run: its private /tmp root, the known records and the counts.
const SetRun = struct {
    arena: Allocator,
    io: Io,
    gpa: Allocator,
    options: *const Options,
    out: common.Output,
    default_tree: []const TreeFile,
    harness: []const u8,
    base: []const u8 = "",
    real_base: []const u8 = "",
    known: std.StringArrayHashMapUnmanaged(Value) = .empty,
    recorded: u32 = 0,
    bad: u32 = 0,
    counts: Counts = .{},

    fn print(r: *SetRun, comptime format: []const u8, args: anytype) Error!void {
        r.out.print(format ++ "\n", args) catch return error.WriteFailed;
    }

    fn quoted(r: *SetRun, s: []const u8) ![]const u8 {
        return common.lua_quoted(r.arena, s);
    }

    /// `p` with its leading private form of the root (`/private/tmp/...`) in its /tmp form.
    fn base_form(r: *SetRun, p: []const u8) ![]const u8 {
        if (!std.mem.startsWith(u8, p, r.real_base)) return p;
        return concat(r.arena, r.base, p[r.real_base.len..]);
    }

    fn guard(
        r: *SetRun,
        root: []const u8,
        project: ?[]const u8,
        paths: []const []const u8,
    ) !?[]const u8 {
        var failure: safe_root.Failure = .{};
        safe_root.check(
            r.gpa,
            r.io,
            .{ .root = root, .project = project, .paths = paths },
            &failure,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return try r.arena.print("safe-root: {s}{s}: {s}", .{
                failure.path, failure.suffix, safe_root.describe(err),
            });
        };
        return null;
    }

    /// The private root of the run: a short /tmp folder, for the Unix socket path.
    fn open(r: *SetRun) !?[]const u8 {
        if (r.options.out_dir) |dir| {
            if (try r.guard(dir, null, &.{})) |why| return why;
            const git_dir = try common.join(r.arena, &.{ dir, ".git" });
            if (common.exists(
                r.io,
                Io.Dir.cwd(),
                git_dir,
            )) return "refuse output in a Git repository";
        }
        const temp = try common.run(r.arena, r.io, &.{
            "/usr/bin/mktemp",
            "-d",
            "/tmp/yh.XXXXXXXX",
        }, .{
            .timeout_seconds = 10,
        });
        if (!temp.ok()) return try r.arena.print(
            "cannot create a private parity root: {s}",
            .{temp.stderr},
        );
        const base = std.mem.trimEnd(u8, temp.stdout, " \t\r\n");
        if (!std.mem.startsWith(u8, base, "/tmp/yh.")) return "cannot create a private parity root";
        r.base = base;
        const pwd = try common.run(r.arena, r.io, &.{ "/bin/pwd", "-P" }, .{ .cwd = base });
        const real = std.mem.trimEnd(u8, pwd.stdout, " \t\r\n");
        const private = try std.mem.concat(r.arena, u8, &.{ "/private", base });
        if (!std.mem.eql(u8, real, base) and !std.mem.eql(u8, real, private)) {
            return try r.arena.print("not a private /tmp root: {s}", .{real});
        }
        r.real_base = real;
        return r.guard(real, null, &.{});
    }

    fn load_known(r: *SetRun) !?[]const u8 {
        const file = r.options.known_file;
        if (!common.exists(r.io, Io.Dir.cwd(), file)) return null;
        const data = switch (try common.read_file(r.arena, r.io, Io.Dir.cwd(), file)) {
            .ok => |d| d,
            .failed => |why| return why,
        };
        for (try nonempty_lines(r.arena, data)) |line| {
            const v = parse_json(r.arena, line) orelse return try r.arena.print(
                "{s}: a line is not JSON",
                .{file},
            );
            const id = text_of(field(v, "id"));
            if (id == null or field(v, "decision") == null or text_of(field(v, "ref")) == null or
                text_of(field(v, "zig")) == null)
            {
                return try r.arena.print("{s}: a record needs id, decision, ref and zig", .{file});
            }
            try r.known.put(r.arena, id.?, v);
        }
        return null;
    }

    fn keep(r: *SetRun, c: Case, side: []const u8, text: []const u8) !void {
        const out_dir = r.options.out_dir orelse return;
        const raw = if (c.arm) |a| try r.arena.print("{s}@{t}", .{ c.name, a }) else c.name;
        const name = try r.arena.dupe(u8, raw);
        for (name) |*b| {
            const ok = common.is_word(b.*) or b.* == '.' or b.* == '@' or b.* == '-';
            if (!ok) b.* = '_';
        }
        const file = try common.join(r.arena, &.{
            out_dir, try r.arena.print("{s}_{s}.{s}.txt", .{ c.set, name, side }),
        });
        if (try r.guard(out_dir, null, &.{file})) |why| return r.stop(why);
        if (common.exists(r.io, Io.Dir.cwd(), file)) {
            return r.stop(try r.arena.print("output must be new: {s}", .{file}));
        }
        Io.Dir.cwd().createDirPath(r.io, out_dir) catch return r.stop(
            "cannot create the output folder",
        );
        Io.Dir.cwd().writeFile(r.io, .{ .sub_path = file, .data = text }) catch
            return r.stop(try r.arena.print("cannot write {s}", .{file}));
    }

    fn stop(r: *SetRun, why: []const u8) Error {
        r.out.print_err("codemode_parity: {s}\n", .{why}) catch return error.WriteFailed;
        return error.Fatal;
    }

    // -----------------------------------------------------------------------------------------
    // The processes that an arm leaves.

    /// Reject overflow at the producer. pipefail alone cannot distinguish pgrep's no-match
    /// status from an output limit, so check the two pipeline statuses separately.
    const BOUNDED_LOOKUP =
        \\export LC_ALL=C
        \\rows=$1 bytes=$2; shift 2
        \\if [ "$1" = ps ]; then
        \\  # Include the shell so that a target that just exited is not a ps failure.
        \\  set -- /bin/ps -ww -p "$2,$$" -o pid=,pgid=,command=
        \\fi
        \\"$@" | /usr/bin/awk -v rows="$rows" -v bytes="$bytes" -v shell="$$" '
        \\  { n += length($0) + 1; if (NR > rows || n > bytes) exit 2; if ($1 != shell) print }'
        \\status=("${PIPESTATUS[@]}")
        \\[ "${status[1]}" -eq 0 ] || exit 2
        \\if [ "$1" = /usr/bin/pgrep ] && [ "${status[0]}" -eq 1 ]; then exit 0; fi
        \\exit "${status[0]}"
        \\
    ;

    fn lookup(r: *SetRun, words: []const []const u8) !?[]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(r.arena, &.{ "/bin/bash", "-c", BOUNDED_LOOKUP, "lookup" });
        try argv.append(r.arena, try r.arena.print("{d}", .{ROWS_MAX}));
        try argv.append(r.arena, try r.arena.print("{d}", .{BYTES_MAX}));
        try argv.appendSlice(r.arena, words);
        const result = try common.run(r.arena, r.io, argv.items, .{ .timeout_seconds = 5 });
        if (!result.ok() or result.stderr.len > 0) return null;
        return result.stdout;
    }

    fn procs_in(r: *SetRun, dir: []const u8) !?[]const u8 {
        // The dot is the only ERE metacharacter in the guarded arm path. The resulting pattern
        // cannot match the lookup shell's argv. pgrep excludes its own pid.
        var pattern: std.ArrayList(u8) = .empty;
        for (dir) |b| {
            if (b == '.') try pattern.appendSlice(
                r.arena,
                "[.]",
            ) else try pattern.append(r.arena, b);
        }
        try pattern.append(r.arena, '/');
        return r.lookup(&.{ "/usr/bin/pgrep", "-f", pattern.items });
    }

    /// A worker can outlive its host and write into the next arm's repository: null when no
    /// process of the arm remains, else why.
    fn end_leftovers(r: *SetRun, dir: []const u8) !?[]const u8 {
        const lookup_failed = "arm process lookup failed";
        const pids = try r.procs_in(dir) orelse return lookup_failed;
        if (pids.len == 0) return null;
        const dir_slash = try std.mem.concat(r.arena, u8, &.{ dir, "/" });
        var it = std.mem.tokenizeScalar(u8, pids, '\n');
        while (it.next()) |pid| {
            const number = std.fmt.parseInt(i64, pid, 10) catch return "invalid arm pid";
            if (number <= 1) return "invalid arm pid";
            const row = try r.lookup(&.{ "ps", pid }) orelse return lookup_failed;
            if (row.len == 0) continue;
            const fields = ps_row(row) orelse return "invalid arm process row";
            if (!std.mem.eql(u8, fields.id, pid)) return "invalid arm process row";
            if (std.mem.find(u8, fields.command, dir_slash) == null) continue;
            var target = pid;
            if (std.mem.eql(u8, fields.id, fields.group)) {
                // Do not signal an unverified member of a shared group.
                const members = try r.lookup(
                    &.{ "/usr/bin/pgrep", "-g", fields.group, ".*" },
                ) orelse
                    return lookup_failed;
                const alone = try std.mem.concat(r.arena, u8, &.{ pid, "\n" });
                if (std.mem.eql(u8, members, alone)) target = try std.mem.concat(
                    r.arena,
                    u8,
                    &.{ "-", fields.group },
                );
            }
            _ = try common.run(r.arena, r.io, &.{ "/bin/kill", "-KILL", "--", target }, .{
                .timeout_seconds = 5,
            });
        }
        const deadline = now_ms(r.io) + KILL_WAIT_MS;
        while (true) {
            const left = try r.procs_in(dir) orelse return lookup_failed;
            if (left.len == 0) return null;
            pause(r.io);
            if (now_ms(r.io) >= deadline) break;
        }
        return "processes of the arm still run";
    }

    // -----------------------------------------------------------------------------------------
    // One case on one binary.

    fn run_arm(r: *SetRun, side: Side, bin: []const u8, c: Case, dir: []const u8) !Outcome {
        var arm: ArmRun = .{ .r = r, .side = side, .bin = bin, .c = c, .dir = dir };
        try arm.paths();
        if (try arm.setup()) |why| return .{ .not_run = why };
        const body = arm.body();
        arm.stop();
        if (try r.end_leftovers(dir)) |why| return .{ .not_run = why };
        if (c.report_cleanup) {
            try r.print("cleanup  {s} {t}: no arm processes remain", .{ c.name, side });
        }
        const result = body catch |err| switch (err) {
            error.NotRun => return .{ .not_run = arm.why },
            else => |e| return e,
        };
        return .{ .ok = result };
    }
};

const Counts = struct {
    order: std.ArrayList([]const u8) = .empty,
    by_set: std.StringHashMapUnmanaged(Count) = .empty,

    fn of(c: *Counts, arena: Allocator, set: []const u8) !*Count {
        const entry = try c.by_set.getOrPut(arena, set);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{};
            try c.order.append(arena, set);
        }
        return entry.value_ptr;
    }
};

const Count = struct {
    same: u32 = 0,
    known: u32 = 0,
    differs: u32 = 0,
    not_run: u32 = 0,
    void: u32 = 0,
};

const PsRow = struct { id: []const u8, group: []const u8, command: []const u8 };

/// `^%s*(%d+)%s+(%d+)%s+([^\n]*)\n$`.
fn ps_row(row: []const u8) ?PsRow {
    if (row.len == 0 or row[row.len - 1] != '\n') return null;
    const line = row[0 .. row.len - 1];
    if (std.mem.findScalar(u8, line, '\n') != null) return null;
    var at = skip_spaces(line, 0);
    const id_start = at;
    at += count_while(line, at, is_digit);
    if (at == id_start) return null;
    const id = line[id_start..at];
    const group_start = skip_spaces(line, at);
    if (group_start == at) return null;
    at = group_start + count_while(line, group_start, is_digit);
    if (at == group_start) return null;
    const group = line[group_start..at];
    const command_start = skip_spaces(line, at);
    if (command_start == at) return null;
    return .{ .id = id, .group = group, .command = line[command_start..] };
}

const ArmRun = struct {
    r: *SetRun,
    side: Side,
    bin: []const u8,
    c: Case,
    dir: []const u8,
    why: []const u8 = "",
    home: []const u8 = "",
    state: []const u8 = "",
    repo: []const u8 = "",
    tmp: []const u8 = "",
    listen: []const u8 = "",
    zig_socket: []const u8 = "",
    rules: []const u8 = "",
    log: []const u8 = "",
    effect: ?[]const u8 = null,
    checks_file: ?[]const u8 = null,
    clean: std.ArrayList([]const u8) = .empty,
    handles: std.ArrayList(Handle) = .empty,
    conn: ?Conn = null,
    host: ?usize = null,
    url: []const u8 = "",
    rpc_id: i64 = 0,
    events: std.ArrayList(Value) = .empty,
    asked: ?[]const u8 = null,
    turns: u32 = 0,
    done: ?Value = null,
    seq: i64 = 0,
    read_calls: std.StringHashMapUnmanaged(i64) = .empty,
    receipts: std.ArrayList(Receipt) = .empty,
    next_read: u32 = 0,
    host_starts: u32 = 0,

    fn fail(a: *ArmRun, comptime format: []const u8, args: anytype) error{ OutOfMemory, NotRun } {
        a.why = try a.r.arena.print(format, args);
        return error.NotRun;
    }

    fn paths(a: *ArmRun) !void {
        const arena = a.r.arena;
        a.home = try common.join(arena, &.{ a.dir, "h" });
        a.state = try common.join(arena, &.{ a.dir, "s" });
        a.repo = try common.join(arena, &.{ a.dir, "r" });
        a.tmp = try common.join(arena, &.{ a.dir, "t" });
        a.listen = try common.join(arena, &.{ a.dir, "l" });
        a.zig_socket = try common.join(arena, &.{ a.listen, "server.sock" });
        a.rules = try common.join(arena, &.{ a.dir, "rules.tsv" });
        a.log = try common.join(arena, &.{ a.dir, "provider.log" });
        if (a.c.restart != null) a.effect = try common.join(arena, &.{ a.tmp, "effect.txt" });
    }

    /// The safe_root check of the arm's folder with its fixed paths and `more`.
    fn guard(a: *ArmRun, project: ?[]const u8, more: []const []const u8) !void {
        var all: std.ArrayList([]const u8) = .empty;
        try all.appendSlice(
            a.r.arena,
            &.{ a.repo, a.home, a.state, a.tmp, a.listen, a.zig_socket },
        );
        try all.appendSlice(a.r.arena, more);
        if (try a.r.guard(a.dir, project, all.items)) |why| {
            a.why = why;
            return error.NotRun;
        }
    }

    fn git(a: *ArmRun, words: []const []const u8) !void {
        const date = "2000-01-01T00:00:00Z";
        const arena = a.r.arena;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            "/usr/bin/env",
            "-i",
            ENV_PATH,
            "GIT_CONFIG_NOSYSTEM=1",
            try concat(arena, "HOME=", a.home),
            try concat(arena, "TMPDIR=", a.tmp),
            "GIT_AUTHOR_DATE=" ++ date,
            "GIT_COMMITTER_DATE=" ++ date,
            "git",
            "-C",
            a.repo,
            "-c",
            "user.name=ymir",
            "-c",
            "user.email=ymir@example.com",
            "-c",
            "commit.gpgsign=false",
        });
        try argv.appendSlice(arena, words);
        const ran = try common.run(
            arena,
            a.r.io,
            argv.items,
            .{ .cwd = a.repo, .timeout_seconds = 60 },
        );
        if (!ran.ok()) {
            return a.fail("git {s}: {s} {s}", .{
                try std.mem.join(arena, " ", words), ran.failure orelse "", ran.stderr,
            });
        }
    }

    /// The fresh repository, the rules and the checks file: null, or why the arm did not run.
    fn setup(a: *ArmRun) !?[]const u8 {
        a.setup_inner() catch |err| switch (err) {
            error.NotRun => return a.why,
            else => |e| return e,
        };
        return null;
    }

    fn setup_inner(a: *ArmRun) !void {
        const r = a.r;
        const arena = r.arena;
        const cwd = Io.Dir.cwd();
        try a.guard(null, &.{});
        for ([_][]const u8{ a.home, a.state, a.repo, a.tmp }) |d| {
            cwd.createDirPath(r.io, d) catch return a.fail("cannot create {s}", .{d});
        }
        for (a.c.tree orelse r.default_tree) |f| {
            const file = try common.join(arena, &.{ a.repo, f.name });
            try a.guard(null, &.{file});
            cwd.createDirPath(r.io, common.dir_name(file)) catch return a.fail(
                "cannot create {s}",
                .{file},
            );
            cwd.writeFile(r.io, .{ .sub_path = file, .data = f.text }) catch
                return a.fail("cannot write {s}", .{file});
        }
        try a.guard(null, &.{});
        try a.git(&.{ "init", "-q", "--template=", "-b", "main" });
        try a.guard(a.repo, &.{ a.rules, a.log });
        try a.git(&.{ "add", "-A" });
        try a.git(&.{ "commit", "-q", "-m", "init" });

        var rule_text: std.ArrayList(u8) = .empty;
        for (a.c.codes, 1..) |code, i| {
            const rule = "user\t{s}\tcodemode\t{{\"code\":{s},\"language\":\"lua\"}}\n";
            try rule_text.print(arena, rule, .{
                try turn_text(arena, a.c, i), try common.json_string(arena, code),
            });
        }
        for (a.c.rules) |line| try rule_text.print(arena, "{s}\n", .{line});
        cwd.writeFile(r.io, .{ .sub_path = a.rules, .data = rule_text.items }) catch
            return a.fail("cannot write {s}", .{a.rules});
        if (a.c.checks) |checks| {
            // Supply user configuration without changing the project's trust.
            const file = try common.join(arena, &.{ a.state, "checks.json" });
            try a.guard(a.repo, &.{file});
            cwd.writeFile(r.io, .{ .sub_path = file, .data = checks }) catch
                return a.fail("cannot write {s}", .{file});
            a.checks_file = file;
        }
        const env_path = if (a.c.arm == .rg)
            "PATH=" ++ RG_DIR ++ ":" ++ ENV_PATH[5..]
        else
            ENV_PATH;
        try a.clean.appendSlice(arena, &.{
            "/usr/bin/env",
            "-i",
            env_path,
            "GIT_CONFIG_NOSYSTEM=1",
            try concat(arena, safe_root.HARNESS_ENV ++ "=", r.harness),
            try concat(arena, "HOME=", a.home),
            try concat(arena, "TMPDIR=", a.tmp),
            try concat(arena, "YMIR_STATE_DIR=", a.state),
        });
        if (a.checks_file) |file| try a.clean.append(
            arena,
            try concat(arena, "YMIR_CHECKS_FILE=", file),
        );
        if (a.c.arm) |arm| {
            try a.clean.append(arena, try concat(arena, "YMIR_SEARCH=", arm.search_value(a.side)));
            if (arm == .fff) try a.clean.append(
                arena,
                try concat(arena, "YMIR_FFF_LIB=", r.options.fff_lib.?),
            );
        }
    }

    fn cmd(a: *ArmRun, words: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a.r.arena, a.clean.items);
        try argv.appendSlice(a.r.arena, words);
        return argv.items;
    }

    /// Spawns argv in its own process group with stdout and stderr in files of the arm folder.
    fn spawn(a: *ArmRun, argv: []const []const u8, name: []const u8, stdin_pipe: bool) ![]const u8 {
        const r = a.r;
        const out_path = try r.arena.print(
            "{s}/{s}-{d}.out",
            .{ a.dir, name, a.handles.items.len },
        );
        const err_path = try r.arena.print(
            "{s}/{s}-{d}.err",
            .{ a.dir, name, a.handles.items.len },
        );
        const out_file = Io.Dir.cwd().createFile(r.io, out_path, .{}) catch return a.fail(
            "cannot create {s}",
            .{out_path},
        );
        defer out_file.close(r.io);
        const err_file = Io.Dir.cwd().createFile(r.io, err_path, .{}) catch return a.fail(
            "cannot create {s}",
            .{err_path},
        );
        defer err_file.close(r.io);
        const child = std.process.spawn(r.io, .{
            .argv = argv,
            .cwd = .{ .path = a.repo },
            .stdin = if (stdin_pipe) .pipe else .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = err_file },
            .pgid = 0,
        }) catch |err| return a.fail("{s}: {t}", .{ argv[0], err });
        try a.handles.append(r.arena, .{ .child = child });
        return out_path;
    }

    /// The first line of a child's output file once it has one; null at the timeout.
    fn first_line(a: *ArmRun, file: []const u8, timeout_ms: i64) !?[]const u8 {
        const deadline = now_ms(a.r.io) + timeout_ms;
        while (true) {
            if (try common.read_or_null(a.r.arena, a.r.io, Io.Dir.cwd(), file)) |data| {
                if (std.mem.findScalar(u8, data, '\n')) |end| return data[0..end];
            }
            if (now_ms(a.r.io) >= deadline) return null;
            pause(a.r.io);
        }
    }

    /// Text in a child's output file once it shows; null at the timeout.
    fn wait_text(a: *ArmRun, file: []const u8, text: []const u8, timeout_ms: i64) !?[]const u8 {
        const deadline = now_ms(a.r.io) + timeout_ms;
        while (true) {
            if (try common.read_or_null(a.r.arena, a.r.io, Io.Dir.cwd(), file)) |data| {
                if (std.mem.find(u8, data, text) != null) return data;
            }
            if (now_ms(a.r.io) >= deadline) return null;
            pause(a.r.io);
        }
    }

    fn stop(a: *ArmRun) void {
        if (a.conn) |*conn| conn.close(a.r.io);
        a.conn = null;
        var i = a.handles.items.len;
        while (i > 0) {
            i -= 1;
            a.handles.items[i].kill(a.r.io);
        }
    }

    fn start_fake(a: *ArmRun) !void {
        const r = a.r;
        try a.guard(a.repo, &.{ a.rules, a.log });
        var words: std.ArrayList([]const u8) = .empty;
        try words.appendSlice(
            r.arena,
            &.{ r.options.fake_bin, "--rules", a.rules, "--log", a.log, "--text", "done" },
        );
        if (a.c.restart != null) {
            // The first answer delta must not finish the worker before the log poll sees its
            // result.
            try words.appendSlice(r.arena, &.{ "--deltas", "2", "--delay", "250" });
        }
        // The fake provider ends when its stdin closes: the pipe stays open.
        const out = try a.spawn(try a.cmd(words.items), "fake", true);
        const screen = try a.wait_text(out, "/v1", READY_MS) orelse {
            const shown = try common.read_or_null(r.arena, r.io, Io.Dir.cwd(), out) orelse "";
            return a.fail("the fake provider did not start: {s}", .{shown});
        };
        const head = "http://127.0.0.1:";
        const start = std.mem.find(u8, screen, head) orelse return a.fail(
            "the fake provider shows no url",
            .{},
        );
        const digits = count_while(screen, start + head.len, is_digit);
        const end = start + head.len + digits;
        if (digits == 0 or !std.mem.startsWith(u8, screen[end..], "/v1")) {
            return a.fail("the fake provider shows no url", .{});
        }
        a.url = screen[start .. end + 3];
    }

    /// A second start uses the same private state.
    fn start_host(a: *ArmRun) !void {
        const r = a.r;
        try a.guard(a.repo, &.{});
        const listen_arg = try concat(r.arena, "unix:", a.listen);
        const argv = try a.cmd(&.{
            try concat(r.arena, "YMIR_PROVIDER_FAKE_URL=", a.url), "YMIR_PROVIDER_FAKE_MODELS=m",
            "YMIR_MODEL=fake/m",                                   "YMIR_TOOLS=all",
            a.bin,                                                 "--host",
            "--listen",                                            listen_arg,
            "--state",                                             a.state,
        });
        a.host_starts += 1;
        const out = try a.spawn(argv, "host", false);
        a.host = a.handles.items.len - 1;
        const ready = try a.first_line(out, READY_MS);
        const socket = if (ready) |line| ready_socket(line) else null;
        const ok = if (socket) |s| std.mem.eql(u8, s, a.listen) or std.mem.eql(
            u8,
            s,
            a.zig_socket,
        ) else false;
        if (!ok) {
            const err_path = try std.mem.concat(r.arena, u8, &.{ out[0 .. out.len - 4], ".err" });
            const stderr = try common.read_or_null(r.arena, r.io, Io.Dir.cwd(), err_path) orelse "";
            return a.fail("the host did not start: {s} {s}", .{ ready orelse "nil", stderr });
        }
        try a.guard(a.repo, &.{socket.?});
        const address = Io.net.UnixAddress.init(socket.?) catch return a.fail(
            "connect: bad socket path",
            .{},
        );
        const stream = address.connect(r.io) catch |err| return a.fail("connect: {t}", .{err});
        a.conn = .{ .stream = stream };
    }

    fn kill_host(a: *ArmRun) void {
        if (a.host) |i| a.handles.items[i].kill(a.r.io);
        if (a.conn) |*conn| conn.close(a.r.io);
        a.conn = null;
    }

    fn send(a: *ArmRun, text: []const u8) !void {
        if (!a.conn.?.send(text)) return a.fail("send failed", .{});
    }

    /// One wire message: its events and the server's own requests are kept.
    fn take(a: *ArmRun, line: []const u8) !Value {
        const arena = a.r.arena;
        const m = parse_json(arena, line) orelse return a.fail(
            "the host sent a line that is not JSON",
            .{},
        );
        if (is_text(field(m, "method"), "event")) {
            const e = field(m, "params") orelse .null;
            const item = field(e, "data");
            const kind = text_of(field(e, "type")) orelse "";
            const started = std.mem.eql(u8, kind, "item.started");
            const completed = std.mem.eql(u8, kind, "item.completed");
            const read_item = is_text(field(item, "kind"), "tool_call") and
                is_text(field(field(item, "data"), "tool"), "read");
            if (a.c.pages and (started or completed) and read_item) {
                const id = try lua_text(arena, field(item, "id"));
                if (started) {
                    a.next_read += 1;
                    const offset = field(field(field(item, "data"), "args"), "byte") orelse .null;
                    if (offset != .integer) return a.fail("a read start has no byte offset", .{});
                    try a.read_calls.put(arena, id, offset.integer);
                } else {
                    const offset = a.read_calls.get(id) orelse return a.fail(
                        "read completion without start",
                        .{},
                    );
                    var digest: ?[]const u8 = null;
                    if (text_of(field(field(item, "data"), "output"))) |output| {
                        const split = std.mem.findScalar(u8, output, '\n') orelse
                            return a.fail("a read page has no header", .{});
                        if (!std.mem.eql(u8, output[0 .. split + 1], PAGE_HEADER)) {
                            return a.fail("a read page has another header", .{});
                        }
                        digest = try fingerprint(arena, output[split + 1 ..]);
                    }
                    try a.receipts.append(arena, .{ .offset = offset, .digest = digest });
                }
            }
            try a.events.append(arena, e);
            if (field(e, "seq")) |seq| {
                const n: i64 = switch (seq) {
                    .integer => |i| i,
                    .float => |f| @intFromFloat(f),
                    else => a.seq,
                };
                if (n > a.seq) a.seq = n;
            }
            if (std.mem.eql(u8, kind, "turn.completed")) {
                a.turns += 1;
                a.done = e;
            }
        } else if (text_of(field(m, "method"))) |method| {
            const id = field(m, "id");
            if (id != null and id.? != .null and a.asked == null) a.asked = method;
        }
        return m;
    }

    fn call(a: *ArmRun, method: []const u8, params: []const u8) !Value {
        const arena = a.r.arena;
        a.rpc_id += 1;
        const request = "{{\"id\":{d},\"jsonrpc\":\"2.0\",\"method\":{s},\"params\":{s}}}";
        try a.send(try arena.print(request, .{
            a.rpc_id, try common.json_string(arena, method), params,
        }));
        for (0..LINES_MAX) |_| {
            const line = switch (try a.conn.?.recv(arena, RECV_MS)) {
                .line => |l| l,
                .timeout => return a.fail("{s}: timeout", .{method}),
                .closed => return a.fail("{s}: closed", .{method}),
            };
            const m = try a.take(line);
            const id = field(m, "id") orelse continue;
            if (id != .integer or id.integer != a.rpc_id or field(m, "method") != null) continue;
            if (field(m, "result")) |reply| {
                if (reply != .null) return reply;
            }
            return a.fail("{s}: {s}", .{ method, try encode(arena, field(m, "error") orelse m) });
        }
        return a.fail("{s}: no reply", .{method});
    }

    fn hello(a: *ArmRun) !void {
        _ = try a.call(
            "initialize",
            "{\"client_info\":{\"name\":\"codemode_parity\",\"version\":\"0\"}," ++
                "\"protocol_version\":1}",
        );
        try a.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    }

    fn subscribe_again(a: *ArmRun, session: []const u8) !void {
        const arena = a.r.arena;
        // The reference host finds a stored session after its restart by the call's project root.
        const params = switch (a.side) {
            .ref => try arena.print("{{\"after_seq\":{d},\"root\":{s},\"session\":{s}}}", .{
                a.seq, try common.json_string(arena, a.repo), session,
            }),
            .zig => try arena.print("{{\"after_seq\":{d},\"session\":{s}}}", .{ a.seq, session }),
        };
        _ = try a.call("session/subscribe", params);
    }

    fn body(a: *ArmRun) error{ OutOfMemory, NotRun, WriteFailed, Fatal }!ArmResult {
        const r = a.r;
        const arena = r.arena;
        const c = a.c;
        try a.start_fake();
        try a.start_host();
        try a.hello();
        const created = try a.call("session/create", try arena.print("{{\"root\":{s}}}", .{
            try common.json_string(arena, a.repo),
        }));
        const session_value = blk: {
            const s = field(created, "session") orelse break :blk Value.null;
            if (s == .object) break :blk field(s, "id") orelse Value.null;
            break :blk s;
        };
        const session = try encode(arena, session_value);
        _ = try a.call(
            "session/subscribe",
            try arena.print("{{\"after_seq\":0,\"session\":{s}}}", .{session}),
        );
        for (c.codes, 1..) |_, n| {
            const before = a.turns;
            const turn = "{{\"input\":{{\"text\":{s}}},\"session\":{s}}}";
            _ = try a.call("turn/start", try arena.print(turn, .{
                try common.json_string(arena, try turn_text(arena, c, n)), session,
            }));
            const deadline = now_ms(r.io) + TURN_MS;
            for (0..LINES_MAX) |_| {
                if (a.turns > before) break;
                const left = deadline - now_ms(r.io);
                if (left <= 0) break;
                switch (try a.conn.?.recv(arena, @min(left, RECV_MS))) {
                    .line => |line| _ = try a.take(line),
                    .timeout => {},
                    .closed => pause(r.io),
                }
            }
            if (a.turns <= before) {
                const asked = if (a.asked) |m| try arena.print(
                    " (the server asked {s})",
                    .{m},
                ) else "";
                return a.fail(
                    "no turn.completed for call {d} in {d} s{s}",
                    .{ n, TURN_MS / 1000, asked },
                );
            }
            const wire: ?WireStep = if (n <= c.wire.len) c.wire[n - 1] else null;
            const step = wire orelse continue;
            switch (step) {
                .restart => {
                    // The worker can write in its temp folder, not in HOME. Wait for both its
                    // effect and its result.
                    try a.guard(a.repo, &.{a.effect.?});
                    const worker_prompt = [_][]const u8{c.restart.?};
                    const wait_end = now_ms(r.io) + TURN_MS;
                    var ready = false;
                    while (true) {
                        if (common.exists(r.io, Io.Dir.cwd(), a.effect.?)) {
                            const log = try common.read_or_null(
                                arena,
                                r.io,
                                Io.Dir.cwd(),
                                a.log,
                            ) orelse "";
                            ready = (try provider_texts(arena, log, &worker_prompt)).len > 0;
                        }
                        if (ready) break;
                        pause(r.io);
                        if (now_ms(r.io) >= wait_end) break;
                    }
                    if (!ready) return a.fail(
                        "the worker's effect and result did not arrive before the restart",
                        .{},
                    );
                    if ((try a.cost()).effect.?.parent_notices > 0) {
                        return a.fail(
                            "the parent took the completion notice before the restart",
                            .{},
                        );
                    }
                    a.kill_host();
                    a.start_host() catch |err| switch (err) {
                        error.NotRun => return a.fail("restart: {s}", .{a.why}),
                        else => |e| return e,
                    };
                    try a.hello();
                    try a.subscribe_again(session);
                },
                .reopen => {
                    // A new host on the same state: what the session kept must come back from disk.
                    a.kill_host();
                    a.start_host() catch |err| switch (err) {
                        error.NotRun => return a.fail("reopen: {s}", .{a.why}),
                        else => |e| return e,
                    };
                    try a.hello();
                    try a.subscribe_again(session);
                },
                .call => |method| _ = try a.call(
                    method,
                    try arena.print("{{\"session\":{s}}}", .{session}),
                ),
            }
        }
        return a.result();
    }

    fn cost(a: *ArmRun) !Cost {
        const r = a.r;
        const log = try common.read_or_null(r.arena, r.io, Io.Dir.cwd(), a.log) orelse "";
        var effect_text: ?[]const u8 = null;
        if (a.effect) |file| effect_text = try common.read_or_null(
            r.arena,
            r.io,
            Io.Dir.cwd(),
            file,
        ) orelse "";
        return cost_of(r.arena, log, effect_text);
    }

    fn result(a: *ArmRun) !ArmResult {
        const r = a.r;
        const arena = r.arena;
        const c = a.c;
        // The codemode items in order; an item that completes again replaces its earlier state.
        var items: std.ArrayList(Value) = .empty;
        var slot: std.StringHashMapUnmanaged(usize) = .empty;
        for (a.events.items) |e| {
            if (!is_completed_tool(e)) continue;
            const item = field(e, "data").?;
            if (!is_text(field(field(item, "data"), "tool"), "codemode")) continue;
            const key = try key_text(arena, field(item, "id"));
            if (key) |k| {
                if (slot.get(k)) |i| {
                    items.items[i] = item;
                    continue;
                }
                try slot.put(arena, k, items.items.len);
            }
            try items.append(arena, item);
        }
        // The search calls inside the codemode calls: the backend each one names in its result,
        // once per item.
        var calls: std.ArrayList(ArmCall) = .empty;
        var seen_call: std.StringHashMapUnmanaged(void) = .empty;
        for (a.events.items) |e| {
            if (!is_completed_tool(e)) continue;
            const item = field(e, "data").?;
            const d = field(item, "data") orelse continue;
            if (d != .object) continue;
            const tool = text_of(field(d, "tool")) orelse try lua_text(arena, field(d, "tool"));
            if (std.mem.eql(u8, tool, "codemode")) continue;
            const id = try lua_text(arena, field(item, "id"));
            if (seen_call.contains(id)) continue;
            const res = field(d, "result");
            if (text_of(field(res, "search"))) |search| {
                try seen_call.put(arena, id, {});
                const wanted = field(res, "wanted");
                const has_wanted = if (wanted) |w|
                    w != .null and !(w == .bool and !w.bool)
                else
                    false;
                try calls.append(arena, .{
                    .tool = tool,
                    .search = search,
                    .wanted = if (has_wanted) try lua_text(arena, wanted) else null,
                });
            } else if (std.mem.eql(u8, tool, "grep") or std.mem.eql(u8, tool, "find") or
                std.mem.eql(u8, tool, "scout"))
            {
                try seen_call.put(arena, id, {});
                try calls.append(arena, .{ .tool = tool });
            }
        }
        try a.guard(a.repo, &.{a.log});
        if (items.items.len == 0) {
            const status = try lua_text(arena, field(field(a.done, "data"), "status"));
            return a.fail("no codemode tool item (turn {s})", .{status});
        }
        const log = try common.read_or_null(arena, r.io, Io.Dir.cwd(), a.log);
        switch (c.kind) {
            .cost => {
                var m = try a.cost();
                var failed: std.ArrayList([]const u8) = .empty;
                if (c.restart != null) {
                    // The notice can start its own parent turn if the resumed turn already ended.
                    const deadline = now_ms(r.io) + READY_MS;
                    while (m.effect.?.parent_notices == 0 and now_ms(r.io) < deadline) {
                        pause(r.io);
                        m = try a.cost();
                    }
                    const e = m.effect.?;
                    if (e.tool_effects != 1) {
                        try failed.append(
                            arena,
                            try arena.print("tool_effects: wanted 1, got {d}", .{e.tool_effects}),
                        );
                    }
                    if (e.parent_notices != 1) {
                        try failed.append(
                            arena,
                            try arena.print(
                                "parent_notices: wanted 1, got {d}",
                                .{e.parent_notices},
                            ),
                        );
                    }
                }
                m.logical_turns = a.turns;
                return .{
                    .text = try m.text(arena),
                    .is_error = false,
                    .failed = failed.items,
                    .calls = calls.items,
                };
            },
            .description => {
                const data = log orelse return a.fail("the fake provider logged no request", .{});
                const text = description_text(arena, data) orelse return a.fail(
                    "no request has the codemode tool",
                    .{},
                );
                return .{
                    .text = try normal(arena, text, &.{a.repo}, &.{}),
                    .is_error = false,
                    .failed = &.{},
                    .calls = calls.items,
                };
            },
            .text => {},
        }
        const data = log orelse return a.fail("the fake provider logged no request", .{});
        var prompts: std.ArrayList([]const u8) = .empty;
        for (1..c.codes.len + 1) |i| try prompts.append(arena, try turn_text(arena, c, i));
        const texts = try provider_texts(arena, data, prompts.items);
        if (texts.len == 0) return a.fail("no parent request holds the tool result", .{});
        if (texts.len != items.items.len or items.items.len != c.codes.len) {
            return a.fail("{d} codes, {d} codemode items, {d} tool results", .{
                c.codes.len, items.items.len, texts.len,
            });
        }
        var parts: std.ArrayList(u8) = .empty;
        var is_error = false;
        for (items.items, 1..) |item, k| {
            is_error = is_text(field(item, "status"), "failed") or
                text_of(field(field(item, "data"), "error")) != null;
            if (c.codes.len > 1) try parts.print(
                arena,
                "--- call {d} is_error={s} ---\n",
                .{ k, lua_bool(is_error) },
            );
            try parts.appendSlice(arena, texts[k - 1]);
            if (c.codes.len > 1) try parts.append(arena, '\n');
        }
        var text: []const u8 = parts.items;
        if (c.job_text) {
            text = try job_text(arena, text);
        } else {
            text = try normal(
                arena,
                text,
                &.{ a.repo, try r.base_form(a.repo) },
                &.{ a.home, try r.base_form(a.home) },
            );
        }
        // The state assertions of the case on this arm: each one that fails is a line.
        var failed: std.ArrayList([]const u8) = .empty;
        if (c.absent) |name| {
            if (common.exists(r.io, Io.Dir.cwd(), try common.join(arena, &.{ a.repo, name }))) {
                try failed.append(arena, "removed file still exists");
            }
        }
        if (c.pages) text = try a.pages(text, &failed);
        for (c.want) |w| {
            if (std.mem.find(u8, text, w) == null) {
                try failed.append(
                    arena,
                    try arena.print("the text has no {s}", .{try r.quoted(w)}),
                );
            }
        }
        if (c.child) |child| {
            // The parent's turn can finish before the child's first provider request.
            const deadline = now_ms(r.io) + READY_MS;
            var has = try child_holds(arena, try a.read_log(), child[0], child[1]);
            while (has == null and now_ms(r.io) < deadline) {
                pause(r.io);
                has = try child_holds(arena, try a.read_log(), child[0], child[1]);
            }
            if (has != true) {
                const missing = "the first request of the child {s} does not hold {s}";
                try failed.append(arena, try arena.print(missing, .{
                    try r.quoted(child[0]), try r.quoted(child[1]),
                }));
            }
        }
        return .{
            .text = text,
            .is_error = is_error,
            .failed = failed.items,
            .calls = calls.items,
        };
    }

    fn read_log(a: *ArmRun) ![]const u8 {
        return try common.read_or_null(a.r.arena, a.r.io, Io.Dir.cwd(), a.log) orelse "";
    }

    /// Each arm on its own: the read completions as a set, sorted by offset, each with its offset
    /// and the digest of the fixture bytes at that offset, independent of the Lua text. The
    /// completion order is not checked: the reference completes these reads in the order 3, 1, 2,
    /// and the order can change from run to run.
    fn pages(a: *ArmRun, input: []const u8, failed: *std.ArrayList([]const u8)) ![]const u8 {
        const arena = a.r.arena;
        if (a.next_read != 3 or a.receipts.items.len != 3) return a.fail(
            "incomplete read item sequence",
            .{},
        );
        std.mem.sort(Receipt, a.receipts.items, {}, struct {
            fn less(_: void, x: Receipt, y: Receipt) bool {
                return x.offset < y.offset;
            }
        }.less);
        const bytes = for (a.c.tree orelse &.{}) |f| {
            if (std.mem.eql(u8, f.name, "pages.bin")) break f.text;
        } else return a.fail("no pages.bin", .{});
        var rows: std.ArrayList([]const u8) = .empty;
        for (a.receipts.items, 0..) |receipt, i| {
            const offset = i * PAGE_BYTES;
            const piece = bytes[@min(offset, bytes.len)..@min(offset + PAGE_BYTES, bytes.len)];
            const want_digest = try fingerprint(arena, piece);
            const got = try arena.print(
                "{d}:{s}",
                .{ receipt.offset, receipt.digest orelse "no output" },
            );
            const digest_bad = if (receipt.digest) |d| !std.mem.eql(u8, d, want_digest) else false;
            if (receipt.offset != @as(i64, @intCast(offset)) or digest_bad) {
                const wrong = "read completion at {d} is {s}; want {d}:{s}";
                try failed.append(arena, try arena.print(wrong, .{
                    offset, got, offset, want_digest,
                }));
            }
            try rows.append(arena, got);
        }
        var text: std.ArrayList(u8) = .empty;
        try text.print(
            arena,
            "{s}\nread completions: {s}",
            .{ input, try std.mem.join(arena, ", ", rows.items) },
        );
        const base_len = text.items.len;
        // Both Lua receivers report lossless runs after checking every byte, including NUL.
        var at: usize = 0;
        while (std.mem.findPos(u8, text.items[0..base_len], at, "piece ")) |k| {
            at = k + 1;
            const t = text.items[0..base_len];
            var i = k + "piece ".len;
            const n_start = i;
            i += count_while(t, i, is_digit);
            if (i == n_start or i >= t.len or t[i] != ':') continue;
            const size_start = i + 1;
            i = size_start + count_while(t, size_start, is_digit);
            if (i == size_start or i >= t.len or t[i] != ':') continue;
            const value_start = i + 1;
            i = value_start + count_while(t, value_start, is_digit);
            if (i == value_start) continue;
            const count = std.fmt.parseInt(usize, t[size_start .. value_start - 1], 10) catch
                return a.fail("a piece line is out of range", .{});
            const byte = std.fmt.parseInt(u32, t[value_start..i], 10) catch
                return a.fail("a piece line is out of range", .{});
            if (count > PAGE_BYTES or byte > 255) return a.fail(
                "a piece line is out of range",
                .{},
            );
            const run = try arena.alloc(u8, count);
            @memset(run, @intCast(byte));
            const number = try arena.dupe(u8, t[n_start .. size_start - 1]);
            const print_at = i;
            try text.print(arena, "\npage {s} {s}", .{ number, try fingerprint(arena, run) });
            at = print_at;
        }
        return text.items;
    }
};

fn is_completed_tool(e: Value) bool {
    if (!is_text(field(e, "type"), "item.completed")) return false;
    return is_text(field(field(e, "data"), "kind"), "tool_call");
}

/// `^ready unix:(%S+)$`.
fn ready_socket(line: []const u8) ?[]const u8 {
    const head = "ready unix:";
    if (!std.mem.startsWith(u8, line, head)) return null;
    const rest = line[head.len..];
    if (rest.len == 0) return null;
    for (rest) |b| {
        if (common.is_space(b)) return null;
    }
    return rest;
}

fn concat(arena: Allocator, a: []const u8, b: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ a, b });
}

// ---------------------------------------------------------------------------------------------
// The comparison of one case.

/// "void" when a call fell back from the arm (its result has "wanted"), "ok" when the arm
/// answered a call, "routed" when only other backends answered without a fallback (fff declines
/// find, one file and some patterns), "none" when no call names a backend.
const ArmState = enum { void, ok, routed, none };

fn arm_state(arm: Arm, calls: []const ArmCall) ArmState {
    var answered = false;
    var other = false;
    for (calls) |c| {
        if (c.wanted != null) return .void;
        const search = c.search orelse continue;
        if (std.mem.eql(u8, search, arm.answered())) answered = true else other = true;
    }
    if (answered) return .ok;
    return if (other) .routed else .none;
}

/// The search calls of one binary in a line: each call's backend, "-" when it names none.
fn backends_of(arena: Allocator, calls: []const ArmCall) ![]const u8 {
    if (calls.len == 0) return "none";
    var out: std.ArrayList(u8) = .empty;
    for (calls, 0..) |c, i| {
        if (i > 0) try out.append(arena, ',');
        if (c.search) |search| {
            if (c.wanted) |wanted| {
                try out.print(arena, "{s}(wanted {s})", .{ search, wanted });
            } else {
                try out.appendSlice(arena, search);
            }
        } else {
            try out.print(arena, "{s}:-", .{c.tool});
        }
    }
    return out.items;
}

/// tostring of an optional boolean of a known record.
fn record_bool(v: ?Value) []const u8 {
    const x = v orelse return "nil";
    return switch (x) {
        .bool => |b| lua_bool(b),
        .null => "nil",
        else => "?",
    };
}

fn bool_matches(v: ?Value, b: bool) bool {
    const x = v orelse return false;
    return x == .bool and x.bool == b;
}

fn side_name(side: Side) []const u8 {
    return switch (side) {
        .ref => "ref",
        .zig => "zig",
    };
}

fn print_counts(output: common.Output, counts: *const Counts) Io.Writer.Error!void {
    for (counts.order.items) |set| {
        const n = counts.by_set.get(set).?;
        try output.print("codemode_parity {s}: {d} same, {d} known, {d} differ, {d} not run", .{
            set, n.same, n.known, n.differs, n.not_run,
        });
        if (std.mem.findScalar(u8, set, '@') != null) try output.print(", {d} void", .{n.void});
        try output.print("\n", .{});
    }
}

const SetCases = struct {
    run: *SetRun,

    fn keep_both(s: SetCases, c: Case, got: [2]ArmResult) Error!void {
        try s.run.keep(c, "ref", got[0].text);
        try s.run.keep(c, "zig", got[1].text);
    }

    fn remove(s: SetCases, dir: []const u8) Error!void {
        const r = s.run;
        if (try r.guard(r.real_base, null, &.{dir})) |why| return r.stop(why);
        if (!common.exists(r.io, Io.Dir.cwd(), dir)) return;
        Io.Dir.cwd().deleteTree(r.io, dir) catch
            return r.stop(try r.arena.print("cannot remove {s}", .{dir}));
    }

    fn case(s: SetCases, index: usize, c: Case) Error!void {
        const r = s.run;
        const arena = r.arena;
        const count = try r.counts.of(arena, try set_of(arena, c));
        const id = try case_id(arena, c.set, c.name, c.arm);
        const dir = try common.join(arena, &.{ r.real_base, try arena.print("{d}", .{index}) });
        var outcomes: [2]Outcome = undefined;
        for ([_]Side{ .ref, .zig }, 0..) |side, i| {
            try s.remove(dir);
            const bin = switch (side) {
                .ref => r.options.ref,
                .zig => r.options.zig,
            };
            outcomes[i] = r.run_arm(side, bin, c, dir) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.WriteFailed => return error.WriteFailed,
                error.Fatal => return error.Fatal,
            };
        }
        try s.remove(dir);
        if (outcomes[0] == .not_run or outcomes[1] == .not_run) {
            count.not_run += 1;
            r.bad += 1;
            switch (outcomes[0]) {
                .not_run => |why| try r.print("not run  {s}: ref: {s}", .{ id, why }),
                .ok => try r.print("not run  {s}: zig: {s}", .{ id, outcomes[1].not_run }),
            }
            if (outcomes[0] == .ok) try r.keep(c, "ref", outcomes[0].ok.text);
            if (outcomes[1] == .ok) try r.keep(c, "zig", outcomes[1].ok.text);
            return;
        }
        try s.compare(c, id, count, .{ outcomes[0].ok, outcomes[1].ok });
    }

    fn compare(s: SetCases, c: Case, id: []const u8, count: *Count, got: [2]ArmResult) Error!void {
        const r = s.run;
        const arena = r.arena;
        const at = first_difference(got[0].text, got[1].text);
        var rows_ok = true;
        if (std.mem.eql(u8, id, "vm/42")) rows_ok = try s.compare_rows(id, VM42_ROWS, got);
        if (std.mem.eql(u8, id, "vm/43")) rows_ok = try s.compare_rows(id, VM43_ROWS, got);
        if (c.kind == .cost) {
            try r.print("cost     {s}: ref {s} zig {s}", .{ id, got[0].text, got[1].text });
        }
        const agree = rows_ok and at == null and got[0].is_error == got[1].is_error;
        var ref_arm: ?ArmState = null;
        var zig_arm: ?ArmState = null;
        if (c.arm) |arm| {
            ref_arm = arm_state(arm, got[0].calls);
            zig_arm = arm_state(arm, got[1].calls);
            try r.print("backend  {s}: ref {s} zig {s}", .{
                id, try backends_of(arena, got[0].calls), try backends_of(arena, got[1].calls),
            });
        }
        const text_at = if (at) |n|
            try arena.print(", first text difference at byte {d}", .{n})
        else
            "";
        const known = r.known.get(id);
        if (ref_arm == .void or zig_arm == .void) {
            count.void += 1;
            r.bad += 1;
            try r.print("void     {s}: a call fell back from the {t} arm (ref {t}, zig {t})", .{
                id, c.arm.?, ref_arm.?, zig_arm.?,
            });
            try s.keep_both(c, got);
        } else if (ref_arm != zig_arm) {
            count.differs += 1;
            r.bad += 1;
            try r.print("differs  {s}: the binaries name other backends (ref {t}, zig {t}){s}", .{
                id, ref_arm.?, zig_arm.?, text_at,
            });
            try s.keep_both(c, got);
        } else if (got[0].failed.len + got[1].failed.len > 0) {
            count.differs += 1;
            r.bad += 1;
            try r.print("differs  {s}: a state assertion failed{s}", .{ id, text_at });
            for ([_]Side{ .ref, .zig }, 0..) |side, i| {
                for (got[i].failed) |f| try r.print("  {t}: {s}", .{ side, f });
            }
            try s.keep_both(c, got);
        } else if (agree and known == null) {
            count.same += 1;
            try r.print("same     {s}", .{id});
        } else if (r.options.record_decision != null and !agree) {
            const decision = r.options.record_decision.?;
            try s.record(id, decision, got);
            count.known += 1;
            try r.print("known    {s}: recorded ({s})", .{ id, decision });
        } else if (known) |k| {
            const decision = try lua_text(arena, field(k, "decision"));
            const kept = [2][]const u8{ text_of(field(k, "ref")).?, text_of(field(k, "zig")).? };
            const record_error = [2]?Value{ field(k, "ref_is_error"), field(k, "zig_is_error") };
            const matches = std.mem.eql(u8, got[0].text, kept[0]) and
                std.mem.eql(u8, got[1].text, kept[1]) and
                bool_matches(record_error[0], got[0].is_error) and
                bool_matches(record_error[1], got[1].is_error);
            if (matches) {
                count.known += 1;
                try r.print("known    {s} ({s})", .{ id, decision });
                return;
            }
            count.differs += 1;
            r.bad += 1;
            try r.print("differs  {s}: the output is not the known record ({s})", .{
                id, decision,
            });
            for ([_]Side{ .ref, .zig }, 0..) |side, i| {
                if (first_difference(kept[i], got[i].text)) |was| {
                    try r.print("  {t} record: {s}", .{ side, try r.quoted(window(kept[i], was)) });
                    try r.print("  {t} now:    {s}", .{
                        side, try r.quoted(window(got[i].text, was)),
                    });
                } else if (!bool_matches(record_error[i], got[i].is_error)) {
                    try r.print("  {t} is_error: record {s} now {s}", .{
                        side, record_bool(record_error[i]), lua_bool(got[i].is_error),
                    });
                }
            }
            try s.keep_both(c, got);
        } else {
            count.differs += 1;
            r.bad += 1;
            const where = if (at) |n|
                try arena.print(", first difference at byte {d}", .{n})
            else
                "";
            try r.print("differs  {s}: is_error ref {s} zig {s}{s}", .{
                id, lua_bool(got[0].is_error), lua_bool(got[1].is_error), where,
            });
            if (at) |n| {
                try r.print("  ref: {s}", .{try r.quoted(window(got[0].text, n))});
                try r.print("  zig: {s}", .{try r.quoted(window(got[1].text, n))});
            }
            try s.keep_both(c, got);
        }
    }

    /// The record of an approved difference, as json.encode writes the table.
    fn record(s: SetCases, id: []const u8, decision: []const u8, got: [2]ArmResult) Error!void {
        const r = s.run;
        var o: std.json.ObjectMap = .empty;
        try o.put(r.arena, "id", .{ .string = id });
        try o.put(r.arena, "decision", .{ .string = decision });
        try o.put(r.arena, "ref", .{ .string = got[0].text });
        try o.put(r.arena, "zig", .{ .string = got[1].text });
        try o.put(r.arena, "ref_is_error", .{ .bool = got[0].is_error });
        try o.put(r.arena, "zig_is_error", .{ .bool = got[1].is_error });
        try r.known.put(r.arena, id, .{ .object = o });
        r.recorded += 1;
    }

    /// The provider rows of vm/42 and vm/43 against the reference row ranges of `file`.
    fn compare_rows(s: SetCases, id: []const u8, file: []const u8, got: [2]ArmResult) Error!bool {
        const r = s.run;
        const arena = r.arena;
        const spec = try s.row_specs(file);
        const reference = try provider_rows(arena, got[0].text);
        const candidate = try provider_rows(arena, got[1].text);
        var ok = !got[0].is_error and !got[1].is_error;
        try r.print("{s} {s} is_error: reference={s} candidate={s} expected=false", .{
            if (ok) "pass" else "FAIL", id, lua_bool(got[0].is_error), lua_bool(got[1].is_error),
        });
        for (spec, 0..) |t, i| {
            const from: ?Row = if (i < reference.len) reference[i] else null;
            const aligned = if (from) |f| f.first == t.first and f.last == t.last else false;
            const actual: ?[]const u8 = if (i < candidate.len) candidate[i].text else null;
            const pass = aligned and actual != null and std.mem.eql(u8, actual.?, from.?.text);
            try r.print(
                "{s} {s} {s}: {s}",
                .{ if (pass) "pass" else "FAIL", id, t.name, t.source },
            );
            if (pass) continue;
            ok = false;
            if (!aligned) {
                try r.print("  reference row does not cover R{d}-{d}", .{ t.first, t.last });
            }
            if (aligned and actual != null) {
                const expected = from.?.text;
                if (first_difference(expected, actual.?)) |n| {
                    try r.print("  byte {d}: expected {s}, got {s}", .{
                        n, try r.quoted(window(expected, n)), try r.quoted(window(actual.?, n)),
                    });
                }
            }
        }
        if (reference.len != spec.len or candidate.len != spec.len) {
            try r.print("FAIL {s} coverage: reference {d}/{d} rows; candidate {d}/{d} rows", .{
                id, reference.len, spec.len, candidate.len, spec.len,
            });
            ok = false;
        }
        return ok;
    }

    fn row_specs(s: SetCases, file: []const u8) Error![]const RowSpec {
        const r = s.run;
        const data = switch (try common.read_file(r.arena, r.io, Io.Dir.cwd(), file)) {
            .ok => |d| d,
            .failed => |why| return r.stop(why),
        };
        const v = parse_json(r.arena, data) orelse
            return r.stop(try r.arena.print("{s}: not JSON", .{file}));
        var out: std.ArrayList(RowSpec) = .empty;
        for (items_of(v)) |row| {
            const name = text_of(field(row, "name"));
            const source = text_of(field(row, "source"));
            const first = field(row, "first") orelse Value.null;
            const last = field(row, "last") orelse Value.null;
            const valid = name != null and source != null and first == .integer and
                last == .integer and first.integer >= 1 and last.integer >= 1;
            if (!valid) {
                return r.stop(try r.arena.print("{s}: a row needs name, first, last and source", .{
                    file,
                }));
            }
            try out.append(r.arena, .{
                .name = name.?,
                .first = @intCast(first.integer),
                .last = @intCast(last.integer),
                .source = source.?,
            });
        }
        return out.items;
    }

    fn write_known(s: SetCases) Error!void {
        const r = s.run;
        if (r.recorded == 0) return;
        const ids = try r.arena.dupe([]const u8, r.known.keys());
        std.mem.sort([]const u8, ids, {}, common.less);
        var out: std.ArrayList(u8) = .empty;
        for (ids) |id| {
            try out.appendSlice(r.arena, try encode(r.arena, r.known.get(id).?));
            try out.append(r.arena, '\n');
        }
        const file = r.options.known_file;
        Io.Dir.cwd().writeFile(r.io, .{ .sub_path = file, .data = out.items }) catch
            return r.stop(try r.arena.print("cannot write {s}", .{file}));
        try r.print("codemode_parity: {d} known records written to {s}", .{ r.recorded, file });
    }

    fn all(s: SetCases, cases: []const Case) Error!u8 {
        const r = s.run;
        if (try r.load_known()) |why| return r.stop(why);
        if (try r.open()) |why| return r.stop(why);
        for (cases, 1..) |c, index| try s.case(index, c);
        if (try r.guard(r.real_base, null, &.{})) |why| return r.stop(why);
        Io.Dir.cwd().deleteTree(r.io, r.real_base) catch
            return r.stop(try r.arena.print("cannot remove {s}", .{r.real_base}));
        try s.write_known();
        print_counts(r.out, &r.counts) catch return error.WriteFailed;
        return if (r.bad == 0) 0 else 1;
    }
};

// ---------------------------------------------------------------------------------------------
// The driver: one run per set, or per part of a large set.

/// Runs this program once per set (and per part of a set of more than PART_CASES cases), one
/// after the other, prints their lines and adds up their counts. Each run keeps its own
/// memory and processes, and the order of the lines stays the same.
fn run_sets(
    arena: Allocator,
    io: Io,
    output: common.Output,
    options: *const Options,
    selection: *const Selection,
) !u8 {
    const self = try std.process.executablePathAlloc(io, arena);
    var failed: u32 = 0;
    var totals: Counts = .{};
    for (selection.set_order.items) |set| {
        var count: usize = 0;
        for (selection.cases.items) |c| {
            if (std.mem.eql(u8, c.set, set)) count += 1;
        }
        const parts = @divFloor(count + PART_CASES - 1, PART_CASES);
        for (1..parts + 1) |part| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(arena, &.{ self, options.ref, options.zig });
            try argv.appendSlice(arena, &.{ "--fake", options.fake_bin });
            try argv.appendSlice(arena, &.{ "--known", options.known_file });
            try argv.appendSlice(arena, &.{ "--backend", options.backend, "--set", set });
            if (parts > 1) {
                try argv.appendSlice(arena, &.{ "--part", try arena.print("{d}", .{part}) });
            }
            if (options.out_dir) |d| try argv.appendSlice(arena, &.{ "--out", d });
            if (options.record_decision) |d| {
                try argv.appendSlice(arena, &.{ "--record-known", d });
            }
            if (options.fff_lib) |f| try argv.appendSlice(arena, &.{ "--fff-lib", f });
            if (selection.set_filters.get(set)) |chosen| {
                for (options.filters, chosen) |f, yes| {
                    if (yes) try argv.append(arena, f);
                }
            }
            const end = try run_set(arena, io, output, argv.items, &totals);
            if (end.exit != @as(?u8, 0)) {
                failed += 1;
                const part_text = if (parts > 1) try arena.print(" part {d}", .{part}) else "";
                try output.print_err("codemode_parity: the run of set {s}{s} ended with {s}\n", .{
                    set, part_text, end.text,
                });
                try output.print_err("{s}", .{end.stderr});
            }
        }
    }
    try print_counts(output, &totals);
    return if (failed == 0) 0 else 1;
}

const SetEnd = struct { text: []const u8, stderr: []const u8, exit: ?u8 };

fn run_set(
    arena: Allocator,
    io: Io,
    output: common.Output,
    argv: []const []const u8,
    totals: *Counts,
) !SetEnd {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer if (child.id != null) child.kill(io);
    const buffer = try arena.alloc(u8, LINE_BYTES_MAX);
    var stdout = child.stdout.?.readerStreaming(io, buffer);
    for (0..LINES_MAX) |_| {
        const line = stdout.interface.takeDelimiter('\n') catch break orelse break;
        if (summary_of(line)) |s| {
            const t = try totals.of(arena, try arena.dupe(u8, s.name));
            t.same += s.count.same;
            t.known += s.count.known;
            t.differs += s.count.differs;
            t.not_run += s.count.not_run;
            t.void += s.count.void;
        } else {
            try output.print("{s}\n", .{line});
        }
    }
    var err_buffer: [4096]u8 = undefined;
    var stderr = child.stderr.?.readerStreaming(io, &err_buffer);
    const err_text = stderr.interface.allocRemaining(
        arena,
        .limited(common.OUTPUT_BYTES_MAX),
    ) catch "";
    const term = child.wait(io) catch |err| {
        return .{ .text = try arena.print("nil {t}", .{err}), .stderr = err_text, .exit = null };
    };
    return switch (term) {
        .exited => |code| .{
            .text = try arena.print("{d} nil", .{code}),
            .stderr = err_text,
            .exit = code,
        },
        else => .{
            .text = try arena.print("nil {any}", .{term}),
            .stderr = err_text,
            .exit = null,
        },
    };
}

const Summary = struct { name: []const u8, count: Count };

/// `^codemode_parity (%S+): (%d+) same, (%d+) known, (%d+) differ, (%d+) not run(.*)$`, with
/// `^, (%d+) void$` in the rest.
fn summary_of(line: []const u8) ?Summary {
    const head = "codemode_parity ";
    if (!std.mem.startsWith(u8, line, head)) return null;
    var name_end = head.len;
    while (name_end < line.len and !common.is_space(line[name_end])) name_end += 1;
    // %S+ ends at the first space, and ": " must follow the name: the name ends before ':'.
    if (name_end < head.len + 2 or line[name_end - 1] != ':') return null;
    var at = name_end - 1;
    var numbers: [4]u32 = undefined;
    const tails = [_][]const u8{ ": ", " same, ", " known, ", " differ, " };
    for (tails, 0..) |tail, i| {
        if (!std.mem.startsWith(u8, line[at..], tail)) return null;
        at += tail.len;
        const start = at;
        at += count_while(line, at, is_digit);
        if (at == start) return null;
        numbers[i] = std.fmt.parseInt(u32, line[start..at], 10) catch return null;
    }
    if (!std.mem.startsWith(u8, line[at..], " not run")) return null;
    const rest = line[at + " not run".len ..];
    var void_count: u32 = 0;
    if (std.mem.startsWith(u8, rest, ", ") and std.mem.endsWith(u8, rest, " void")) {
        const digits = rest[2 .. rest.len - " void".len];
        if (digits.len > 0 and count_while(digits, 0, is_digit) == digits.len) {
            void_count = std.fmt.parseInt(u32, digits, 10) catch 0;
        }
    }
    return .{ .name = line[head.len .. name_end - 1], .count = .{
        .same = numbers[0],
        .known = numbers[1],
        .differs = numbers[2],
        .not_run = numbers[3],
        .void = void_count,
    } };
}

// ---------------------------------------------------------------------------------------------
// Options and main.

const Flag = enum {
    @"--fake",
    @"--out",
    @"--known",
    @"--record-known",
    @"--backend",
    @"--fff-lib",
    @"--set",
    @"--part",
};

fn absolute(arena: Allocator, io: Io, p: []const u8) ![]const u8 {
    if (p.len > 0 and p[0] == '/') return p;
    return common.join(arena, &.{ try std.process.currentPathAlloc(io, arena), p });
}

/// The options; null on a usage error.
fn parse_options(
    arena: Allocator,
    io: Io,
    args: []const []const u8,
    environ: *const std.process.Environ.Map,
) !?Options {
    if (args.len < 3 or args.len > ARGS_MAX) return null;
    const ref = try absolute(arena, io, args[1]);
    var o: Options = .{
        .ref = ref,
        .zig = try absolute(arena, io, args[2]),
        .fake_bin = try common.join(arena, &.{ common.dir_name(ref), "fake_provider" }),
        .known_file = try absolute(arena, io, KNOWN_DEFAULT),
    };
    if (environ.get("YMIR_FFF_LIB")) |lib| {
        if (lib.len > 0) o.fff_lib = try absolute(arena, io, lib);
    }
    var filters: std.ArrayList([]const u8) = .empty;
    var at: usize = 3;
    while (at < args.len) {
        const a = args[at];
        const flag = std.meta.stringToEnum(Flag, a) orelse {
            try filters.append(arena, a);
            at += 1;
            continue;
        };
        if (at + 1 >= args.len) return null;
        const v = args[at + 1];
        switch (flag) {
            .@"--fake" => o.fake_bin = try absolute(arena, io, v),
            .@"--out" => o.out_dir = try absolute(arena, io, v),
            .@"--known" => o.known_file = try absolute(arena, io, v),
            .@"--record-known" => o.record_decision = v,
            .@"--backend" => o.backend = v,
            .@"--fff-lib" => o.fff_lib = try absolute(arena, io, v),
            .@"--set" => o.only_set = v,
            .@"--part" => o.only_part = std.fmt.parseInt(u32, v, 10) catch return null,
        }
        at += 2;
    }
    o.filters = filters.items;
    if (std.mem.eql(u8, o.backend, "all")) {
        o.arms = &ALL_ARMS;
    } else if (std.meta.stringToEnum(Arm, o.backend)) |arm| {
        o.arms = try arena.dupe(Arm, &.{arm});
    } else {
        return null;
    }
    return o;
}

/// The cases in the order of the reference tool: the codemode text golden file, the evaluator
/// golden file, the bench chunks and the case data with the registry cases.
fn load_cases(loader: *Loader) error{ OutOfMemory, Fatal }!void {
    try loader.golden();
    try loader.vm();
    try loader.bench();
    try loader.data();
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
    const code = try run_main(arena, init.gpa, io, output, args, init.environ_map);
    try output.out.flush();
    try output.err.flush();
    return code;
}

fn run_main(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    output: common.Output,
    args: []const []const u8,
    environ: *const std.process.Environ.Map,
) !u8 {
    const options = try parse_options(arena, io, args, environ) orelse {
        try output.print_err(USAGE, .{});
        return 2;
    };
    var needs: std.ArrayList([]const u8) = .empty;
    try needs.appendSlice(arena, &.{ options.ref, options.zig, options.fake_bin });
    for (options.arms) |arm| switch (arm) {
        .fff => {
            const lib = options.fff_lib orelse {
                try output.print_err("codemode_parity: the fff arm needs --fff-lib FILE\n", .{});
                return 2;
            };
            try needs.append(arena, lib);
        },
        .rg => try needs.append(arena, RG_DIR ++ "/rg"),
        .walk => {},
    };
    for (needs.items) |file| {
        if (!common.exists(io, Io.Dir.cwd(), file)) {
            try output.print_err("codemode_parity: no file {s}\n", .{file});
            return 2;
        }
    }

    const selected = try arena.alloc(u32, options.filters.len);
    @memset(selected, 0);
    var selection: Selection = .{ .arena = arena, .options = &options, .selected = selected };
    var loader: Loader = .{ .arena = arena, .io = io, .selection = &selection };
    load_cases(&loader) catch |err| switch (err) {
        error.Fatal => {
            try output.print_err("codemode_parity: {s}\n", .{selection.fatal});
            return 1;
        },
        else => |e| return e,
    };
    for (options.filters, selected) |f, n| {
        if (n == 0) {
            try output.print_err("codemode_parity: the filter {s} selects no case\n", .{f});
            return 2;
        }
    }
    var cases: []const Case = selection.cases.items;
    if (cases.len == 0) {
        try output.print_err("codemode_parity: no case\n", .{});
        return 2;
    }
    if (options.only_part) |part| {
        const first = (@as(usize, part) -| 1) * PART_CASES;
        if (part < 1 or first >= cases.len) {
            try output.print_err("codemode_parity: no case in part {d}\n", .{part});
            return 1;
        }
        cases = cases[first..@min(cases.len, first + PART_CASES)];
    }
    if (builtin.os.tag == .windows) {
        try output.print("blocked: the host does not run on Windows\n", .{});
        return 1;
    }
    const many = selection.set_order.items.len > 1 or cases.len > PART_CASES;
    if (options.only_part == null and many) {
        return run_sets(arena, io, output, &options, &selection);
    }
    var run: SetRun = .{
        .arena = arena,
        .io = io,
        .gpa = gpa,
        .options = &options,
        .out = output,
        .default_tree = loader.default_tree,
        .harness = try arena.print("{d}", .{std.c.getpid()}),
    };
    const set_cases: SetCases = .{ .run = &run };
    return set_cases.all(cases) catch |err| switch (err) {
        error.Fatal => 1,
        else => |e| return e,
    };
}

const testing = std.testing;

// no reference test: build tool moved from tools/codemode_parity.lua; proof:
// codemode_parity-lua.txt vs codemode_parity-zig.txt
test "codemode_parity: the count line of a set run adds up" {
    const plain = summary_of("codemode_parity vm: 58 same, 1 known, 2 differ, 0 not run").?;
    try testing.expectEqualStrings("vm", plain.name);
    try testing.expectEqual(58, plain.count.same);
    try testing.expectEqual(1, plain.count.known);
    try testing.expectEqual(2, plain.count.differs);
    try testing.expectEqual(0, plain.count.not_run);
    try testing.expectEqual(0, plain.count.void);
    const armed = summary_of("codemode_parity results@rg: 3 same, 0 known, 0 differ, 1 not run" ++
        ", 4 void").?;
    try testing.expectEqualStrings("results@rg", armed.name);
    try testing.expectEqual(4, armed.count.void);
    try testing.expect(summary_of("same     vm/01") == null);
    try testing.expect(summary_of("codemode_parity: 2 known records written to x") == null);
}

// no reference test: build tool moved from tools/codemode_parity.lua; proof:
// codemode_parity-lua.txt vs codemode_parity-zig.txt
test "codemode_parity: the backend line and the arm state of the search calls" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const calls = [_]ArmCall{
        .{ .tool = "grep", .search = "rg" },
        .{ .tool = "find" },
        .{ .tool = "scout", .search = "odin" },
    };
    try testing.expectEqualStrings("rg,find:-,odin", try backends_of(arena.allocator(), &calls));
    try testing.expectEqualStrings("none", try backends_of(arena.allocator(), &.{}));
    try testing.expectEqual(ArmState.ok, arm_state(.rg, &calls));
    try testing.expectEqual(ArmState.ok, arm_state(.walk, &calls));
    try testing.expectEqual(ArmState.routed, arm_state(.fff, &calls));
    try testing.expectEqual(ArmState.none, arm_state(.fff, calls[1..2]));
    const fallback = [_]ArmCall{.{ .tool = "grep", .search = "rg", .wanted = "fff" }};
    try testing.expectEqualStrings("rg(wanted fff)", try backends_of(arena.allocator(), &fallback));
    try testing.expectEqual(ArmState.void, arm_state(.fff, &fallback));
}

// no reference test: build tool moved from tools/codemode_parity.lua; proof:
// codemode_parity-lua.txt vs codemode_parity-zig.txt
test "codemode_parity: a usage error gives no options" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    const io = testing.io;
    try testing.expect(try parse_options(arena, io, &.{ "p", "/r" }, &environ) == null);
    try testing.expect(
        try parse_options(arena, io, &.{ "p", "/r", "/z", "--out" }, &environ) == null,
    );
    const bad_backend = [_][]const u8{ "p", "/r", "/z", "--backend", "x" };
    try testing.expect(try parse_options(arena, io, &bad_backend, &environ) == null);
    const args = [_][]const u8{ "p", "/a/ref", "/z", "--backend", "rg", "--part", "2", "vm/" };
    const o = (try parse_options(arena, io, &args, &environ)).?;
    try testing.expectEqualStrings("/a/fake_provider", o.fake_bin);
    try testing.expectEqual(2, o.only_part.?);
    try testing.expectEqual(1, o.arms.len);
    try testing.expectEqual(Arm.rg, o.arms[0]);
    try testing.expectEqual(1, o.filters.len);
    try testing.expectEqualStrings("vm/", o.filters[0]);
}

// no reference test: tools are not in the reference app
// (git grep codemode_bench_chunks a0301b53d: no match)
test "codemode_parity: bench loader reads the bench chunk data file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{
        .ref = "/r",
        .zig = "/z",
        .fake_bin = "/f",
        .known_file = KNOWN_DEFAULT,
    };
    var sel: Selection = .{ .arena = arena, .options = &opts, .selected = &.{} };
    var loader: Loader = .{ .arena = arena, .io = testing.io, .selection = &sel };
    try loader.bench();
    try testing.expectEqual(8, sel.cases.items.len);
    try testing.expectEqualStrings("bench", sel.cases.items[0].set);
    try testing.expectEqualStrings("empty", sel.cases.items[0].name);
    try testing.expectEqualStrings("print(\"ok\")", sel.cases.items[0].codes[0]);
    try testing.expectEqualStrings("json", sel.cases.items[7].name);
}
