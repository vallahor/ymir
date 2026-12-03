//! The parity ledger check: every reference test case has a reviewed disposition, and each
//! mapping names a Zig test that exists.
//!
//!   parity_ledger [--scope AREA,...] [--test-log FILE]
//!
//! --test-log FILE checks every mapped and verified test in scope (all areas by default).
//! Run the matching compiled Zig test binary with stderr redirected to FILE; require exit 0.
//! Its non-TTY output lists "N/M module.test.name...OK" and ends with "All M tests passed.".
//! Module components match the end of the repo path (policy.check -> policy/check.zig).
//! Alternatively supply one clean build summary with "PASS<TAB>repo/path.zig:decoded test name"
//! records from that run. A summary alone does not identify tests. Do not combine runs.
//! Every verified row must cite a commit: a standalone 7-40 digit hex SHA.
//! Run it from the repository root. It reads docs/parity/ledger*.tsv (the ledger) and
//! docs/parity/discovered*.tsv (the reference cases found from the reference runners). Each
//! file is TSV with this header line, then one row per reference case:
//!
//!   area  id  input  assertions  zig_test  status  evidence
//!
//! - area: one of `Area` below.
//! - id: the reference case, "<package>/<test>[/<row>]"; unique over all ledger files.
//! - zig_test: "<file>:<test name>[#case]", several joined by " ; "; each must name a test in
//!   that file. Only the two golden runners with case lists below support #case. Required for
//!   mapped and verified. "case:<id>" names a two-binary codemode_parity case instead: <id>
//!   must be the id of exactly one line of tools/codemode_cases.jsonl and must not be a known
//!   case (tools/codemode_parity_known.jsonl); anything else is "no Zig test". --test-log does
//!   not check a case.
//! - status: one of `Status` below. evidence is required for verified, differs, blocked and
//!   excluded: the commit and log, the decision, the platform, or the reason.
//!
//! It fails (exit 1) when a file has a bad header or row, an id repeats, an area or a status is
//! unknown, a required field is empty or a named Zig test does not exist. With --scope it also
//! fails when a scoped area has no row (an empty selection), a row that is unreviewed or
//! missing, or a discovered case that no ledger file holds. It prints per area: the rows per
//! status, the inventory coverage (rows reviewed / all rows) and the verified parity (verified /
//! rows that need the same behavior: all but differs and excluded). A row whose id starts with
//! "design/" is a Zig design requirement beyond the reference: it is checked the same way and
//! counted apart, never in the parity numbers. Exit 2 on a usage error.
const std = @import("std");
const common = @import("common.zig");
const Io = std.Io;

const Area = enum {
    agent,
    lua,
    host,
    wire,
    runner,
    cli,
    store,
    platform,
    sandbox,
    workers,
    lessons,
    providers,
    plugin,
    mcp,
    checks,
    git,
    search,
    syntax,
    settings,
    ui,
    gui,
    tools,
    codemode,
    harness,
    policy,
};

const Status = enum {
    unreviewed,
    missing,
    mapped,
    verified,
    differs,
    blocked,
    excluded,

    fn needs_evidence(s: Status) bool {
        return switch (s) {
            .verified, .differs, .blocked, .excluded => true,
            .unreviewed, .missing, .mapped => false,
        };
    }

    fn needs_test(s: Status) bool {
        return switch (s) {
            .mapped, .verified => true,
            .unreviewed, .missing, .differs, .blocked, .excluded => false,
        };
    }
};

const HEADER = "area\tid\tinput\tassertions\tzig_test\tstatus\tevidence";
const DIR = "docs/parity";
const ROWS_MAX = 100000;
/// The most lines of a test log.
const LOG_LINES_MAX = 10_000_000;
/// The most fields of a TSV row that are kept.
const FIELDS_MAX = 64;
const USAGE = "usage: parity_ledger [--scope AREA,...] [--test-log FILE]\n";

/// These two tests iterate their embedded JSONL files. VM numbers nonempty records from one;
/// text skips the tree header and identifies each remaining record by name.
const GOLDEN = "server/src/codemode/testdata/";
const GoldenList = enum { vm, text };
const GOLDEN_LISTS = [_]struct { ref: []const u8, list: GoldenList, file: []const u8 }{
    .{
        .ref = "server/src/codemode/vm_golden_test.zig:codemode vm_golden: " ++
            "the recorded scripts give the recorded text and calls",
        .list = .vm,
        .file = "vm_golden.jsonl",
    },
    .{
        .ref = "server/src/runner/codemode_text_golden_test.zig:codemode text golden: " ++
            "each case gives the recorded provider text and is_error",
        .list = .text,
        .file = "codemode_text/golden.jsonl",
    },
};

/// The codemode_parity cases: an id counts when exactly one line of CASES_FILE has it and no
/// record of KNOWN_FILE (an approved difference, "registry/<id>" with an optional "@arm") names
/// it.
const CASES_FILE = "tools/codemode_cases.jsonl";
const KNOWN_FILE = "tools/codemode_parity_known.jsonl";

/// The GUI ledgers keep their own formats: a row per reference procedure or wire use, not per
/// reference test case. Each is checked with its own header, field count, status set and
/// "<file>:<line>" reference, and its counts print apart from the areas.
const GuiStatus = enum { done, partial, missing, out };
const GuiWireStatus = enum { present, missing };
const GUI_HEADER = "ref_file:line\tref_proc\twhat_it_does\ti18n_keys\tzig_where\tstatus\t" ++
    "lane\tnote";
const GUI_WIRE_HEADER = "ref_gui_file:line\tref_method_or_event\tfields_used\tzig_status\t" ++
    "zig_where\tgui_lane\tnote";

const Row = struct {
    file: []const u8,
    line: u32,
    /// The area field as written; `area_tag` is null when it names no area.
    area: []const u8,
    area_tag: ?Area,
    id: []const u8,
    zig_test: []const u8,
    status: ?Status,
    status_text: []const u8,
    evidence: []const u8,
};

const Counts = struct {
    all: u32 = 0,
    by_status: std.enums.EnumArray(Status, u32) = .initFill(0),
};

const Checker = struct {
    arena: std.mem.Allocator,
    io: Io,
    /// The repository root: every path of the ledgers is relative to it.
    root: Io.Dir,
    problems: std.ArrayList([]const u8) = .empty,
    passed: std.StringHashMapUnmanaged(void) = .empty,
    runner_passed: std.StringHashMapUnmanaged(void) = .empty,
    /// The test names of each Zig file, read once; null when the file cannot be read.
    tests_of: std.StringHashMapUnmanaged(?std.StringHashMapUnmanaged(void)) = .empty,
    cases: std.enums.EnumArray(GoldenList, ?std.StringHashMapUnmanaged(void)) = .initFill(null),
    parity_ids: ?std.StringHashMapUnmanaged(u32) = null,
    known_ids: std.StringHashMapUnmanaged(void) = .empty,

    fn problem(c: *Checker, comptime format: []const u8, args: anytype) !void {
        try c.problems.append(c.arena, try c.arena.print(format, args));
    }

    fn read(c: *Checker, path: []const u8) !?[]u8 {
        return common.read_or_null(c.arena, c.io, c.root, path);
    }

    /// Do not infer test identities from a count of skips. A log with no test count (cached
    /// steps only), more than one summary, or any skipped or failed test is not a clean run.
    fn read_test_log(c: *Checker, test_log: []const u8) !void {
        const data = try c.read(test_log) orelse "";
        var count: u32 = 0;
        var records: u64 = 0;
        var trailers: u32 = 0;
        var total: ?u64 = null;
        var lines = std.mem.tokenizeAny(u8, data, "\r\n");
        var line_count: u32 = 0;
        while (lines.next()) |line| : (line_count += 1) {
            if (line_count >= LOG_LINES_MAX) {
                try c.problem("{s}: more than {d} lines", .{ test_log, LOG_LINES_MAX });
                break;
            }
            if (runner_record(line)) |record| {
                records += 1;
                if (total == null) total = record.size;
                if (record.index != records or record.size != total.? or trailers > 0 or
                    !std.mem.endsWith(u8, record.result, "...OK"))
                {
                    try c.problem("{s}: not a complete passing runner record: {s}", .{
                        test_log,
                        line,
                    });
                }
                // Unnamed declarations (module.test_0) also count towards the total.
                if (runner_test(record.result)) |t| {
                    const module = try c.arena.dupe(u8, t.module);
                    std.mem.replaceScalar(u8, module, '.', '/');
                    try c.runner_passed.put(c.arena, try c.arena.print("{s}.zig:{s}", .{
                        module,
                        t.name,
                    }), {});
                }
            } else if (all_tests_passed(line)) |n| {
                trailers += 1;
                if (n != records or total == null or records != total.?) {
                    try c.problem("{s}: incomplete test binary output", .{test_log});
                }
            } else if (digits_then(line, " passed;") or
                digits_then(line, " tests leaked memory.") or
                digits_then(line, " errors were logged."))
            {
                try c.problem("{s}: {s}", .{ test_log, line });
            }
            if (std.mem.startsWith(u8, line, "PASS\t") and line.len > "PASS\t".len) {
                try c.passed.put(c.arena, line["PASS\t".len..], {});
            }
            if (std.mem.startsWith(u8, line, "Build Summary:")) {
                count += 1;
                if (!clean_summary(line)) {
                    try c.problem("{s}: not a complete skip-free test run: {s}", .{
                        test_log,
                        line,
                    });
                }
            }
        }
        if (records > 0 or trailers > 0) {
            if (trailers != 1 or count != 0 or c.passed.count() > 0) {
                try c.problem("{s}: expected one test binary run", .{test_log});
            }
        } else if (count != 1) {
            try c.problem("{s}: expected one build summary, got {d}", .{ test_log, count });
        }
    }

    /// The rows of one TSV file.
    fn rows_of(c: *Checker, file: []const u8) ![]Row {
        const text = switch (try common.read_file(c.arena, c.io, c.root, file)) {
            .ok => |data| data,
            .failed => |why| {
                try c.problem("{s}: {s}", .{ file, why });
                return &.{};
            },
        };
        var rows: std.ArrayList(Row) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        var n: u32 = 0;
        while (it.next()) |raw| {
            n += 1;
            if (n > ROWS_MAX) {
                try c.problem("{s}: more than {d} lines", .{ file, ROWS_MAX });
                break;
            }
            const line = raw[0..strip_cr_len(raw)];
            if (n == 1) {
                if (!std.mem.eql(u8, line, HEADER)) {
                    try c.problem("{s}:1: the header is not: {s}", .{ file, HEADER });
                }
            } else if (line.len > 0) {
                var f: [FIELDS_MAX][]const u8 = undefined;
                const width = split_fields(line, &f);
                if (width != 7) {
                    try c.problem("{s}:{d}: {d} fields, not 7", .{ file, n, width });
                } else {
                    try rows.append(c.arena, .{
                        .file = file,
                        .line = n,
                        .area = f[0],
                        .area_tag = std.meta.stringToEnum(Area, f[0]),
                        .id = f[1],
                        .zig_test = f[4],
                        .status = std.meta.stringToEnum(Status, f[5]),
                        .status_text = f[5],
                        .evidence = f[6],
                    });
                }
            }
        }
        return rows.items;
    }

    fn has_test(c: *Checker, file: []const u8, name: []const u8) !bool {
        const entry = try c.tests_of.getOrPut(c.arena, file);
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            if (try c.read(file)) |text| entry.value_ptr.* = try test_names(c.arena, text);
        }
        const names = entry.value_ptr.* orelse return false;
        return names.contains(name);
    }

    fn has_case(c: *Checker, ref: []const u8, case: []const u8) !bool {
        const golden = for (GOLDEN_LISTS) |g| {
            if (std.mem.eql(u8, g.ref, ref)) break g;
        } else return false;
        if (c.cases.get(golden.list) == null) {
            var ids: std.StringHashMapUnmanaged(void) = .empty;
            const path = try c.arena.print("{s}{s}", .{ GOLDEN, golden.file });
            const text = try c.read(path) orelse "";
            var lines = std.mem.tokenizeAny(u8, text, "\r\n");
            var n: u32 = 0;
            while (lines.next()) |line| {
                n += 1;
                switch (golden.list) {
                    .vm => try ids.put(c.arena, try c.arena.print("{d}", .{n}), {}),
                    .text => if (n > 1) {
                        if (json_string_field(c.arena, line, "name")) |name| {
                            try ids.put(c.arena, name, {});
                        }
                    },
                }
            }
            c.cases.set(golden.list, ids);
        }
        return c.cases.get(golden.list).?.contains(case);
    }

    fn parity_case(c: *Checker, id: []const u8) !bool {
        if (c.parity_ids == null) {
            var ids: std.StringHashMapUnmanaged(u32) = .empty;
            const cases_text = try c.read(CASES_FILE) orelse "";
            var lines = std.mem.tokenizeAny(u8, cases_text, "\r\n");
            while (lines.next()) |line| {
                const case = json_string_field(c.arena, line, "id") orelse continue;
                const entry = try ids.getOrPutValue(c.arena, case, 0);
                entry.value_ptr.* += 1;
            }
            const known_text = try c.read(KNOWN_FILE) orelse "";
            lines = std.mem.tokenizeAny(u8, known_text, "\r\n");
            while (lines.next()) |line| {
                const known = json_string_field(c.arena, line, "id") orelse continue;
                if (!std.mem.startsWith(u8, known, "registry/")) continue;
                const rest = known["registry/".len..];
                const base = rest[0 .. std.mem.findScalar(u8, rest, '@') orelse rest.len];
                if (base.len > 0) try c.known_ids.put(c.arena, base, {});
            }
            c.parity_ids = ids;
        }
        const n = c.parity_ids.?.get(id) orelse 0;
        return n == 1 and !c.known_ids.contains(id);
    }

    fn check_gui_ledger(
        c: *Checker,
        output: common.Output,
        comptime S: type,
        file: []const u8,
        header: []const u8,
        status_column: u32,
    ) !void {
        const text = switch (try common.read_file(c.arena, c.io, c.root, file)) {
            .ok => |data| data,
            .failed => |why| return c.problem("{s}: {s}", .{ file, why }),
        };
        const width = std.mem.countScalar(u8, header, '\t') + 1;
        var counts: std.enums.EnumArray(S, u32) = .initFill(0);
        var it = std.mem.splitScalar(u8, text, '\n');
        var n: u32 = 0;
        while (it.next()) |raw| {
            n += 1;
            if (n > ROWS_MAX) {
                try c.problem("{s}: more than {d} lines", .{ file, ROWS_MAX });
                break;
            }
            const line = raw[0..strip_cr_len(raw)];
            if (n == 1) {
                if (!std.mem.eql(u8, line, header)) {
                    try c.problem("{s}:1: the header is not: {s}", .{ file, header });
                }
            } else if (line.len > 0) {
                var f: [FIELDS_MAX][]const u8 = undefined;
                const got = split_fields(line, &f);
                if (got != width) {
                    try c.problem("{s}:{d}: {d} fields, not {d}", .{ file, n, got, width });
                } else {
                    if (!has_file_line(f[0])) {
                        try c.problem("{s}:{d}: no reference file:line", .{ file, n });
                    }
                    const status_text = f[status_column - 1];
                    if (std.meta.stringToEnum(S, status_text)) |status| {
                        counts.getPtr(status).* += 1;
                    } else {
                        try c.problem("{s}:{d}: unknown status {s}", .{ file, n, status_text });
                    }
                }
            }
        }
        try output.out.print("{s}: ", .{file});
        for (std.enums.values(S), 0..) |status, i| {
            if (i > 0) try output.out.writeAll(", ");
            try output.out.print("{t} {d}", .{ status, counts.get(status) });
        }
        try output.print("\n", .{});
    }

    fn check_refs(c: *Checker, row: Row, where: []const u8, check_run: bool) !void {
        var refs = std.mem.splitSequence(u8, row.zig_test, " ; ");
        while (refs.next()) |ref| {
            if (std.mem.startsWith(u8, ref, "case:") and ref.len > "case:".len) {
                if (!try c.parity_case(ref["case:".len..])) {
                    try c.problem("{s}: no Zig test {s}", .{ where, ref });
                }
                continue;
            }
            if (ref.len == 0) continue;
            var base = ref;
            if (std.mem.findScalar(u8, ref, '#')) |hash| {
                if (hash > 0) {
                    base = ref[0..hash];
                    if (!try c.has_case(base, ref[hash + 1 ..])) {
                        try c.problem("{s}: no Zig case {s}", .{ where, ref });
                    }
                }
            }
            const colon = std.mem.findScalar(u8, base, ':');
            const named = colon != null and colon.? > 0 and colon.? + 1 < base.len;
            const file = if (named) base[0..colon.?] else "";
            const test_name = if (named) base[colon.? + 1 ..] else "";
            if (check_run and !c.passed.contains(base)) {
                var found = false;
                if (named) {
                    var tail: ?[]const u8 = file;
                    while (tail) |t| {
                        const key = try c.arena.print("{s}:{s}", .{ t, test_name });
                        if (c.runner_passed.contains(key)) {
                            found = true;
                            break;
                        }
                        tail = without_first_part(t);
                    }
                }
                if (!found) try c.problem("{s}: not passed in log: {s}", .{ where, base });
            }
            if (!named or !try c.has_test(file, test_name)) {
                try c.problem("{s}: no Zig test {s}", .{ where, ref });
            }
        }
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    var scope: std.EnumSet(Area) = .empty;
    var test_log: ?[]const u8 = null;
    var at: usize = 1;
    while (at < args.len) {
        const has_value = at + 1 < args.len;
        if (std.mem.eql(u8, args[at], "--scope") and has_value) {
            switch (parse_scope(args[at + 1])) {
                .ok => |areas| scope.setUnion(areas),
                .usage => {
                    try output.print_err(USAGE, .{});
                    return 2;
                },
                .unknown => |name| {
                    try output.print_err("parity_ledger: unknown area {s}\n", .{name});
                    return 2;
                },
            }
            at += 2;
        } else if (std.mem.eql(u8, args[at], "--test-log") and has_value and test_log == null) {
            test_log = args[at + 1];
            at += 2;
        } else {
            try output.print_err(USAGE, .{});
            return 2;
        }
    }
    return check(arena, io, .cwd(), output, scope, test_log);
}

const ScopeParse = union(enum) {
    ok: std.EnumSet(Area),
    /// An empty list or an empty name.
    usage,
    /// The first name that is not an area.
    unknown: []const u8,
};

/// The areas of a `--scope` value: names separated by commas.
fn parse_scope(list: []const u8) ScopeParse {
    if (list.len == 0 or list[0] == ',' or list[list.len - 1] == ',' or
        std.mem.find(u8, list, ",,") != null)
    {
        return .usage;
    }
    var scope: std.EnumSet(Area) = .empty;
    var names = std.mem.tokenizeScalar(u8, list, ',');
    while (names.next()) |name| {
        const area = std.meta.stringToEnum(Area, name) orelse return .{ .unknown = name };
        scope.insert(area);
    }
    return .{ .ok = scope };
}

fn check(
    arena: std.mem.Allocator,
    io: Io,
    root: Io.Dir,
    output: common.Output,
    scope: std.EnumSet(Area),
    test_log: ?[]const u8,
) !u8 {
    var c: Checker = .{ .arena = arena, .io = io, .root = root };
    if (test_log) |log| try c.read_test_log(log);

    const names = switch (try common.list_sorted(arena, io, root, DIR)) {
        .ok => |names| names,
        .failed => {
            try output.print_err("parity_ledger: no folder {s}\n", .{DIR});
            return 2;
        },
    };
    var ledger: std.ArrayList(Row) = .empty;
    var discovered: std.ArrayList(Row) = .empty;
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    var area_of: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (names) |name| {
        const path = try common.join(arena, &.{ DIR, name });
        if (std.mem.eql(u8, name, "ledger_gui.tsv")) {
            try c.check_gui_ledger(output, GuiStatus, path, GUI_HEADER, 6);
        } else if (std.mem.eql(u8, name, "ledger_gui_wire.tsv")) {
            try c.check_gui_ledger(output, GuiWireStatus, path, GUI_WIRE_HEADER, 4);
        } else if (std.mem.endsWith(u8, name, ".tsv") and std.mem.startsWith(u8, name, "ledger")) {
            for (try c.rows_of(path)) |row| {
                const where = try arena.print("{s}:{d}", .{ row.file, row.line });
                if (seen.get(row.id)) |other| {
                    try c.problem("{s}: the id {s} is also at {s}", .{ where, row.id, other });
                }
                try seen.put(arena, row.id, where);
                try area_of.put(arena, row.id, row.area);
                if (row.area_tag == null) {
                    try c.problem("{s}: unknown area {s}", .{ where, row.area });
                }
                if (row.status == null) {
                    try c.problem("{s}: unknown status {s}", .{ where, row.status_text });
                }
                if (row.id.len == 0) try c.problem("{s}: no id", .{where});
                const status = row.status;
                if (status != null and status.?.needs_evidence() and row.evidence.len == 0) {
                    try c.problem("{s}: {s} needs evidence", .{ where, row.status_text });
                }
                if (status != null and status.?.needs_test() and row.zig_test.len == 0) {
                    try c.problem("{s}: {s} needs a Zig test", .{ where, row.status_text });
                }
                const in_scope = scope.count() == 0 or
                    (row.area_tag != null and scope.contains(row.area_tag.?));
                const check_run = test_log != null and status != null and
                    status.?.needs_test() and in_scope;
                if (status == .verified and !cites_commit(row.evidence)) {
                    try c.problem("{s}: verified evidence needs a commit", .{where});
                }
                try c.check_refs(row, where, check_run);
                try ledger.append(arena, row);
            }
        } else if (std.mem.endsWith(u8, name, ".tsv") and
            std.mem.startsWith(u8, name, "discovered"))
        {
            try discovered.appendSlice(arena, try c.rows_of(path));
        }
    }

    // A discovery is a denominator, not evidence. Join by ID once. Owners need only add a
    // ledger row.
    var found: std.StringHashMapUnmanaged(void) = .empty;
    for (discovered.items) |row| {
        if (found.contains(row.id)) {
            try c.problem("{s}: duplicate discovery {s}", .{ row.file, row.id });
        }
        try found.put(arena, row.id, {});
        if (row.area_tag == null or row.id.len == 0) {
            try c.problem("{s}: invalid discovery {s}", .{ row.file, row.id });
        }
        if (area_of.get(row.id)) |area| {
            if (!std.mem.eql(u8, area, row.area)) {
                try c.problem("{s}: area mismatch for {s}", .{ row.file, row.id });
            }
        }
        if (!seen.contains(row.id)) {
            var unreviewed = row;
            unreviewed.status = .unreviewed;
            unreviewed.status_text = "unreviewed";
            try ledger.append(arena, unreviewed);
        }
    }

    // The counts per area, in area order.
    var counts: std.StringArrayHashMapUnmanaged(Counts) = .empty;
    var scope_has_row: std.EnumSet(Area) = .empty;
    for (ledger.items) |row| {
        const key = if (std.mem.startsWith(u8, row.id, "design/"))
            try arena.print("{s} (design)", .{row.area})
        else
            row.area;
        const entry = try counts.getOrPutValue(arena, key, .{});
        entry.value_ptr.all += 1;
        if (row.status) |status| entry.value_ptr.by_status.getPtr(status).* += 1;
        if (!std.mem.startsWith(u8, row.id, "design/")) {
            if (row.area_tag) |area| scope_has_row.insert(area);
        }
        const scoped = row.area_tag != null and scope.contains(row.area_tag.?);
        if (scoped and (row.status == .unreviewed or row.status == .missing)) {
            try c.problem("{s}:{d}: {s} is {s}", .{ row.file, row.line, row.id, row.status_text });
        }
    }
    var scope_it = scope.iterator();
    while (scope_it.next()) |area| {
        if (!scope_has_row.contains(area)) try c.problem("the area {t} selects no row", .{area});
    }

    const keys = try arena.dupe([]const u8, counts.keys());
    std.mem.sort([]const u8, keys, {}, common.less);
    for (keys) |key| {
        const n = counts.get(key).?;
        const s = n.by_status;
        const need = n.all - s.get(.differs) - s.get(.excluded);
        try output.print("{s}: {d} rows; verified {d}, mapped {d}, differs {d}, blocked {d}, " ++
            "excluded {d}, missing {d}, unreviewed {d}; inventory {d}/{d}; " ++
            "verified parity {d}/{d}\n", .{
            key,                n.all,
            s.get(.verified),   s.get(.mapped),
            s.get(.differs),    s.get(.blocked),
            s.get(.excluded),   s.get(.missing),
            s.get(.unreviewed), n.all - s.get(.unreviewed),
            n.all,              s.get(.verified),
            need,
        });
    }
    for (c.problems.items) |p| try output.print_err("parity_ledger: {s}\n", .{p});
    if (c.problems.items.len > 0) {
        try output.print("parity_ledger: {d} problems\n", .{c.problems.items.len});
        return 1;
    }
    try output.print("parity_ledger: ok\n", .{});
    return 0;
}

fn strip_cr_len(raw: []const u8) usize {
    if (raw.len > 0 and raw[raw.len - 1] == '\r') return raw.len - 1;
    return raw.len;
}

/// Splits a TSV line at each tab into `fields`; returns the field count (it may exceed the
/// array: the fields past it are counted, not kept).
fn split_fields(line: []const u8, fields: *[FIELDS_MAX][]const u8) usize {
    var it = std.mem.splitScalar(u8, line, '\t');
    var n: usize = 0;
    while (it.next()) |field| : (n += 1) {
        if (n < FIELDS_MAX) fields[n] = field;
    }
    return n;
}

/// "FILE:LINE..." at the start: FILE without spaces and ":", LINE digits.
fn has_file_line(field: []const u8) bool {
    var i: usize = 0;
    while (i < field.len and field[i] != ':' and !common.is_space(field[i])) i += 1;
    return i > 0 and i + 1 < field.len and field[i] == ':' and std.ascii.isDigit(field[i + 1]);
}

fn cites_commit(evidence: []const u8) bool {
    var i: usize = 0;
    while (i < evidence.len) {
        if (!common.is_word(evidence[i])) {
            i += 1;
            continue;
        }
        const start = i;
        var all_hex = true;
        while (i < evidence.len and common.is_word(evidence[i])) : (i += 1) {
            if (!std.ascii.isHex(evidence[i])) all_hex = false;
        }
        const len = i - start;
        if (len >= 7 and len <= 40 and all_hex) return true;
    }
    return false;
}

/// The path without its first part ("a/b/c" -> "b/c"), or null when it has one part.
fn without_first_part(path: []const u8) ?[]const u8 {
    const slash = std.mem.findScalar(u8, path, '/') orelse return null;
    if (slash == 0 or slash + 1 >= path.len) return null;
    return path[slash + 1 ..];
}

/// The value of a string field of a JSON object line, or null.
fn json_string_field(arena: std.mem.Allocator, line: []const u8, name: []const u8) ?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch return null;
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

const RunnerRecord = struct {
    index: u64,
    size: u64,
    result: []const u8,
};

/// "N/M RESULT", or null.
fn runner_record(line: []const u8) ?RunnerRecord {
    var i: usize = 0;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == 0 or i >= line.len or line[i] != '/') return null;
    const index = std.fmt.parseInt(u64, line[0..i], 10) catch return null;
    const size_start = i + 1;
    i = size_start;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == size_start or i >= line.len or line[i] != ' ') return null;
    const size = std.fmt.parseInt(u64, line[size_start..i], 10) catch return null;
    return .{ .index = index, .size = size, .result = line[i + 1 ..] };
}

const RunnerTest = struct {
    module: []const u8,
    name: []const u8,
};

fn module_byte(c: u8) bool {
    return common.is_word(c) or c == '.' or c == '-';
}

/// "MODULE.test.NAME...OK": the last ".test." whose MODULE before it is of module bytes.
fn runner_test(result: []const u8) ?RunnerTest {
    const ok = "...OK";
    if (!std.mem.endsWith(u8, result, ok)) return null;
    var run: usize = 0;
    while (run < result.len and module_byte(result[run])) run += 1;
    const key = ".test.";
    var m = @min(run, result.len);
    while (m >= 1) : (m -= 1) {
        if (!std.mem.startsWith(u8, result[m..], key)) continue;
        const rest = result[m + key.len ..];
        if (rest.len < ok.len) continue;
        return .{ .module = result[0..m], .name = rest[0 .. rest.len - ok.len] };
    }
    return null;
}

/// N of an "All N tests passed." line, or null.
fn all_tests_passed(line: []const u8) ?u64 {
    const head = "All ";
    const tail = " tests passed.";
    if (!std.mem.startsWith(u8, line, head) or !std.mem.endsWith(u8, line, tail)) return null;
    if (line.len < head.len + tail.len + 1) return null;
    const digits = line[head.len .. line.len - tail.len];
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

/// A line that starts with digits and then `text`.
fn digits_then(line: []const u8, text: []const u8) bool {
    var i: usize = 0;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    return i > 0 and std.mem.startsWith(u8, line[i..], text);
}

/// "Build Summary: A/B steps succeeded; C/D tests passed" with A = B, C = D and D not 0.
fn clean_summary(line: []const u8) bool {
    var rest = line;
    const prefix = "Build Summary: ";
    if (!std.mem.startsWith(u8, rest, prefix)) return false;
    rest = rest[prefix.len..];
    const ok = take_digits(&rest) orelse return false;
    if (!take(&rest, "/")) return false;
    const steps = take_digits(&rest) orelse return false;
    if (!take(&rest, " steps succeeded; ")) return false;
    const ran = take_digits(&rest) orelse return false;
    if (!take(&rest, "/")) return false;
    const total = take_digits(&rest) orelse return false;
    if (!std.mem.eql(u8, rest, " tests passed")) return false;
    const total_zero = for (total) |c| {
        if (c != '0') break false;
    } else true;
    return std.mem.eql(u8, ok, steps) and std.mem.eql(u8, ran, total) and !total_zero;
}

fn take_digits(rest: *[]const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < rest.len and std.ascii.isDigit(rest.*[i])) i += 1;
    if (i == 0) return null;
    const digits = rest.*[0..i];
    rest.* = rest.*[i..];
    return digits;
}

fn take(rest: *[]const u8, text: []const u8) bool {
    if (!std.mem.startsWith(u8, rest.*, text)) return false;
    rest.* = rest.*[text.len..];
    return true;
}

/// The names of the `test "..."` lines of a Zig file, with the escapes \" and \\ decoded and
/// other escapes kept as written.
fn test_names(arena: std.mem.Allocator, text: []const u8) !std.StringHashMapUnmanaged(void) {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    const key = "test \"";
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, key)) |at| : (from = at + 1) {
        if (at > 0 and text[at - 1] != '\n') continue;
        const body_start = at + key.len;
        var body_end = body_start;
        while (body_end < text.len and text[body_end] != '\r' and text[body_end] != '\n') {
            body_end += 1;
        }
        const body = text[body_start..body_end];
        var name: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < body.len) {
            const c = body[i];
            if (c == '"') {
                try names.put(arena, name.items, {});
                break;
            }
            if (c == '\\') {
                const escaped: []const u8 = if (i + 1 < body.len) body[i + 1 .. i + 2] else "";
                if (escaped.len == 1 and (escaped[0] == '"' or escaped[0] == '\\')) {
                    try name.appendSlice(arena, escaped);
                } else {
                    try name.append(arena, '\\');
                    try name.appendSlice(arena, escaped);
                }
                i += 2;
                continue;
            }
            try name.append(arena, c);
            i += 1;
        }
    }
    return names;
}

test "parity_ledger: test names, runner records and summaries" {
    // no reference test: build tool moved from tools/parity_ledger.lua; proof:
    // parity_ledger-lua.txt vs parity_ledger-zig.txt
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = try test_names(arena, "test \"a \\\"b\\\" \\n\" {}\n  test \"indented\" {}\n");
    try std.testing.expect(names.contains("a \"b\" \\n"));
    try std.testing.expect(!names.contains("indented"));
    const t = runner_test("policy.check.test.x.test.y...OK").?;
    try std.testing.expectEqualStrings("policy.check.test.x", t.module);
    try std.testing.expectEqualStrings("y", t.name);
    try std.testing.expect(clean_summary("Build Summary: 3/3 steps succeeded; 9/9 tests passed"));
    try std.testing.expect(!clean_summary("Build Summary: 3/3 steps succeeded; 0/0 tests passed"));
    try std.testing.expect(cites_commit("commit 3bfeeade, log x"));
    try std.testing.expect(!cites_commit("commit 3bfeead_x"));
}

/// A ledger in a temporary repository root, checked with a test log.
const GateFixture = struct {
    dir: Io.Dir,

    const HEADER_LINE = HEADER ++ "\n";
    const ROW = "policy\tprobe\tfixed input\tno effect\tp.zig:probe\tverified\t" ++
        "ee01888 result.log\n";

    fn write(f: GateFixture, path: []const u8, data: []const u8) !void {
        try f.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn ledger(f: GateFixture, row: []const u8) !void {
        var buffer: [512]u8 = undefined;
        const data = try std.mem.print(&buffer, "{s}{s}", .{ HEADER_LINE, row });
        try f.write(DIR ++ "/ledger.tsv", data);
    }

    /// The exit code of the check with `summary` as the test log and `scope` as `--scope`.
    fn status(f: GateFixture, summary: []const u8, scope_text: []const u8) !u8 {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try f.write("result.log", try arena.print("{s}\n", .{summary}));
        const scope = switch (parse_scope(scope_text)) {
            .ok => |areas| areas,
            .usage, .unknown => return 2,
        };
        var out_buffer: [256]u8 = undefined;
        var err_buffer: [256]u8 = undefined;
        var out: Io.Writer.Discarding = .init(&out_buffer);
        var err: Io.Writer.Discarding = .init(&err_buffer);
        const output: common.Output = .{ .out = &out.writer, .err = &err.writer };
        return check(arena, std.testing.io, f.dir, output, scope, "result.log");
    }

    fn named(buffer: []u8, module: []const u8, name: []const u8) ![]const u8 {
        return std.mem.print(buffer, "1/2 root.test_0...OK\n2/2 {s}.test.{s}...OK\n" ++
            "All 2 tests passed.", .{ module, name });
    }
};

test "parity_ledger: a scoped gate checks the mappings and the test summary" {
    // no reference test: build tool moved from tools/parity_ledger.lua (its corpus case was
    // server/tests/script/parity_gate.lua); proof: parity_ledger-lua.txt vs parity_ledger-zig.txt
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f: GateFixture = .{ .dir = tmp.dir };
    try tmp.dir.createDirPath(std.testing.io, DIR);
    try f.write("p.zig", "\ntest \"probe\" {}\n");
    try f.ledger(GateFixture.ROW);
    var pass_buffer: [256]u8 = undefined;
    const pass = try GateFixture.named(&pass_buffer, "p", "probe");
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqual(0, try f.status(pass, "policy"));

    // case suffix
    try f.ledger("policy\tprobe\tfixed input\tno effect\tp.zig:probe#absent\tverified\t" ++
        "ee01888 result.log\n");
    try std.testing.expectEqual(1, try f.status(pass, "policy"));
    try f.ledger(GateFixture.ROW);
    // different test, different module
    const extended = try GateFixture.named(&buffer, "p", "probe extended");
    try std.testing.expectEqual(1, try f.status(extended, "policy"));
    const other = try GateFixture.named(&buffer, "other", "probe");
    try std.testing.expectEqual(1, try f.status(other, "policy"));
    // truncated runner, skipped runner, summary only
    try std.testing.expectEqual(1, try f.status("1/2 p.test.probe...OK", "policy"));
    try std.testing.expectEqual(1, try f.status("1/2 p.test.probe...OK\n" ++
        "2/2 p.test.other...SKIP\n1 passed; 1 skipped; 0 failed.", "policy"));
    try std.testing.expectEqual(1, try f.status("Build Summary: 2/2 steps succeeded; " ++
        "4/4 tests passed", "policy"));
    // no commit
    try f.ledger("policy\tprobe\tfixed input\tno effect\tp.zig:probe\tverified\tresult.log\n");
    try std.testing.expectEqual(1, try f.status(pass, "policy"));
    // escaped quotes
    try f.write("p.zig", "\ntest \"probe \\\"quoted\\\" tail\" {}\n");
    try f.ledger("policy\tprobe\tfixed input\tno effect\tp.zig:probe \"quoted\" tail\t" ++
        "verified\tee01888 result.log\n");
    const quoted = try GateFixture.named(&buffer, "p", "probe \"quoted\" tail");
    try std.testing.expectEqual(0, try f.status(quoted, "policy"));

    try f.write("p.zig", "\ntest \"probe\" {}\n");
    try f.ledger(GateFixture.ROW);
    try std.testing.expectEqual(1, try f.status("PASS\tp.zig:probe\nBuild Summary: 2/2 steps " ++
        "succeeded; 3/4 tests passed (1 skipped)", "policy"));
    try std.testing.expectEqual(1, try f.status("PASS\tp.zig:probe\nBuild Summary: 2/2 steps " ++
        "succeeded; 0/0 tests passed", "policy"));
    const twice = try std.mem.print(&buffer, "{s}\n{s}", .{ pass, pass });
    try std.testing.expectEqual(1, try f.status(twice, "policy"));
    try std.testing.expectEqual(1, try f.status("PASS\tp.zig:probe\nBuild Summary: 2/3 steps " ++
        "succeeded (1 failed); 4/4 tests passed", "policy"));
    try std.testing.expectEqual(2, try f.status(pass, ""));
    try f.ledger("policy\tprobe\tfixed input\tno effect\tp.zig:absent\tverified\t" ++
        "ee01888 result.log\n");
    try std.testing.expectEqual(1, try f.status(pass, "policy"));
}
