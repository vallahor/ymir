//! The host tool test_run: the data side of tests{} and headless{}. Action `command` gives the
//! shell command of the project's runner (checks.json "runners"), which the script runs with
//! tools.bash (its lock, time limit and cancel); action `parse` reads that run's log and gives
//! the report as JSON; action `runners` gives each runner's bare command and the gate list
//! (steps{}, gate{}). A script calls it; the model's tool list does not hold it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("catalog.zig");
const checks_config = @import("checks_config.zig");
const lua_parsers = @import("lua_parsers.zig");
const test_report = @import("test_report.zig");
const SpecTests = @import("SpecTests.zig");
const spill_module = @import("../harness/spill.zig");

pub const NAME = "test_run";

pub const DESCRIPTION = "Data side of the tests{} and headless{} helpers: action command gives " ++
    "{command, log, timeout} for the project's runner (checks.json runners); action parse " ++
    "reads that log and returns the report JSON; action runners gives each runner's bare " ++
    "command and the checks.json gate list (steps{}, gate{}). Use the helpers.";

pub const SCHEMA = "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":" ++
    "{\"type\":\"string\",\"enum\":[\"command\",\"parse\",\"runners\"]},\"kind\":{\"type\":" ++
    "\"string\",\"enum\":[\"tests\",\"headless\"]},\"args\":{\"type\":\"array\",\"items\":" ++
    "{\"type\":\"string\"},\"description\":\"packages or scripts\"},\"names\":{\"type\":" ++
    "\"array\",\"items\":{\"type\":\"string\"},\"description\":\"test names\"},\"seconds\":" ++
    "{\"type\":\"integer\"},\"log\":{\"type\":\"string\",\"description\":\"parse: the " ++
    "command's log\"},\"stopped\":{\"type\":\"string\",\"description\":\"parse: the " ++
    "command's error when it timed out or was cancelled\"}}}";

/// Listed: a script may call tools.test_run; only the codemode catalog has it. Not a read: a
/// command call can take the speculative run's job.
pub const TOOL: catalog_module.Tool = .{
    .name = NAME,
    .description = DESCRIPTION,
    .schema_json = SCHEMA,
    .effect = .process,
};

/// The time limit of a runner command with no seconds and no runner timeout.
pub const TESTS_TIMEOUT_S: i64 = 1800;
pub const HEADLESS_TIMEOUT_S: i64 = 900;

pub const NOT_JSON = "test_run: the arguments are not JSON";
pub const KIND_REFUSAL = "test_run: kind is \"tests\" or \"headless\"";

pub const ACTION_REFUSAL = "test_run: action is \"command\" or \"parse\"";
pub const NO_LOG_FOLDER = "test_run: no private folder for the log";
pub const NOT_A_LOG = "test_run: log is not a test_run log";

const Action = enum { runners, command, parse };

/// What one call reads: the session's checks (read again from their files), its spill folder
/// and its speculative tests{}.
pub const Context = struct {
    io: std.Io,
    checks: checks_config.Config,
    /// The session's private spill folder; "": none.
    log_dir: []const u8,
    /// The session's speculative tests{}; null: none.
    spec: ?SpecTests.Link = null,
};

const Fields = ?std.json.ObjectMap;

/// One test_run call with `args_json`. The result text is the JSON answer; a refusal fails with
/// its text.
pub fn call(
    arena: Allocator,
    context: Context,
    args_json: []const u8,
) Allocator.Error!catalog_module.Result {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refused(NOT_JSON),
        };
    const fields: Fields = switch (parsed) {
        .object => |object| object,
        else => null,
    };
    const action = std.meta.stringToEnum(Action, text_of(fields, "action"));
    const kind = std.meta.stringToEnum(checks_config.Kind, text_of(fields, "kind"));
    // A tests command call, whatever its answer: the edits before it need no speculative run.
    if (context.spec) |link| {
        if (action == .command and kind == .tests) link.state.note_tested(link.io);
    }
    const checks = try context.checks.reread(arena);
    if (action == .runners) return .{ .text = try runners_json(arena, checks) };
    const k = kind orelse return refused(KIND_REFUSAL);
    const r = checks.runner(@tagName(k)) orelse return refused(try arena.print(
        "test_run: the project has no {s} runner in .ymir/checks.json: run the project's own " ++
            "test command with bash. A runner can be added there{s} (formats: {s}).",
        .{
            @tagName(k),
            if (k == .tests) try checks.example(arena) else "",
            try lua_parsers.format_names(arena, checks.parsers),
        },
    ));
    const format = format_of(k, r);
    if (std.meta.stringToEnum(test_report.Format, format) == null and
        checks.parser(format) == null)
    {
        return refused(try arena.print("test_run: runner {t}: unknown format {s} ({s})", .{
            k,
            try quoted(arena, format),
            try lua_parsers.format_names(arena, checks.parsers),
        }));
    }
    const items = try list_of(arena, fields, "args");
    // A package named as its path is the same package: "src/agent/" with dirs ["src/{arg}"].
    if (k == .tests) for (items) |*item| {
        item.* = runner_item(r.dirs, item.*);
    };
    const names = try list_of(arena, fields, "names");
    const a = action orelse return refused(ACTION_REFUSAL);
    return switch (a) {
        .runners => .{ .text = try runners_json(arena, checks) },
        .command => command(arena, context, k, r, items, names, int_of(fields, "seconds")),
        .parse => parse(arena, context, text_of(fields, "log")),
    };
}

/// The runner's shell command for `items` and `names`: its output goes to a new log in the
/// spill folder, its exit to the log's `.rc`. A tests command takes the speculative run of the
/// same command on the same tree.
fn command(
    arena: Allocator,
    context: Context,
    kind: checks_config.Kind,
    r: *const checks_config.Runner,
    items: []const []const u8,
    names: []const []const u8,
    seconds: i64,
) Allocator.Error!catalog_module.Result {
    if (context.log_dir.len == 0) return refused(NO_LOG_FOLDER);
    var spill: spill_module.Spill = .{ .io = context.io, .dir = context.log_dir };
    const log = (try spill.path(arena, @tagName(kind))) orelse return refused(NO_LOG_FOLDER);
    // The empty log (0600, its folder made) before the shell writes it: the redirect keeps it.
    if (!try spill.write_at(arena, log, "")) std.log.debug("test_run: no log file {s}", .{log});
    var timeout: i64 = seconds;
    if (timeout <= 0) timeout = r.timeout_s;
    if (timeout <= 0) timeout = switch (kind) {
        .tests => TESTS_TIMEOUT_S,
        .headless => HEADLESS_TIMEOUT_S,
    };
    const key = try checks_config.words(arena, r, items, names);
    var shell: []const u8 = try arena.print("{s} > {s} 2>&1; echo $? > {s}", .{
        key,
        try checks_config.shell_quote(arena, log),
        try checks_config.shell_quote(arena, try arena.print("{s}.rc", .{log})),
    });
    if (kind == .tests) {
        if (context.spec) |link| {
            if (try SpecTests.claim_log(link, arena, key, log, shell)) |claimed| shell = claimed;
            if (link.on) try link.state.set_last(link.gpa, link.io, key, timeout);
        }
    }
    assert(timeout > 0);
    const answer = "{{\"command\":{s},\"log\":{s},\"timeout\":{d},\"key\":{s}}}";
    return .{ .text = try arena.print(answer, .{
        try quoted(arena, shell),
        try quoted(arena, log),
        timeout,
        try quoted(arena, key),
    }) };
}

/// The report of the run whose log is `log`: only a log of this session's spill folder.
fn parse(
    arena: Allocator,
    context: Context,
    log: []const u8,
) Allocator.Error!catalog_module.Result {
    _ = arena;
    if (!is_log_of(context.log_dir, log)) return refused(NOT_A_LOG);
    return refused(NOT_A_LOG);
}

/// Whether `log` is a file under the spill folder `dir`, with no `..`.
fn is_log_of(dir: []const u8, log: []const u8) bool {
    if (dir.len == 0) return false;
    if (log.len <= dir.len + 1) return false;
    if (!std.mem.startsWith(u8, log, dir) or log[dir.len] != '/') return false;
    return std.mem.find(u8, log, "..") == null;
}

/// `{"tests":WORDS,"headless":WORDS,"gate":[...]}`: each configured runner's bare command,
/// then the gate list.
fn runners_json(arena: Allocator, checks: checks_config.Config) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    for ([_]checks_config.Kind{ .tests, .headless }) |kind| {
        const r = checks.runner(@tagName(kind)) orelse continue;
        const words = try checks_config.words(arena, r, &.{}, &.{});
        try out.print(arena, "\"{t}\":{s},", .{ kind, try quoted(arena, words) });
    }
    try out.appendSlice(arena, "\"gate\":[");
    for (checks.gate, 0..) |step, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, try quoted(arena, step));
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}

/// `x` without a trailing "/", a leading "./" and the fixed prefix of the first runner dir
/// "P{arg}" (src/agent -> agent). A first dir without "{arg}" is all prefix.
fn runner_item(dirs: []const []const u8, x: []const u8) []const u8 {
    var s = x;
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    while (s.len > 2 and std.mem.startsWith(u8, s, "./")) s = s[2..];
    if (dirs.len > 0) {
        const at = std.mem.find(u8, dirs[0], "{arg}");
        const prefix = if (at) |i| dirs[0][0..i] else dirs[0];
        const rest = if (at) |i| dirs[0][i + "{arg}".len ..] else "";
        if (prefix.len > 0 and rest.len == 0 and s.len > prefix.len) {
            if (std.mem.startsWith(u8, s, prefix)) s = s[prefix.len..];
        }
    }
    return s;
}

fn format_of(kind: checks_config.Kind, r: *const checks_config.Runner) []const u8 {
    return if (r.format.len > 0) r.format else switch (kind) {
        .tests => "lines",
        .headless => "headless",
    };
}

fn quoted(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, s, .{});
}

fn refused(why: []const u8) catalog_module.Result {
    return .{ .text = why, .failed = true };
}

fn field_of(fields: Fields, name: []const u8) ?std.json.Value {
    const object = fields orelse return null;
    return object.get(name);
}

/// A string field; any other value is "".
fn text_of(fields: Fields, name: []const u8) []const u8 {
    const v = field_of(fields, name) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

/// A number field cut to an integer; any other value is 0.
fn int_of(fields: Fields, name: []const u8) i64 {
    const v = field_of(fields, name) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e15) @intFromFloat(f) else 0,
        else => 0,
    };
}

/// The non-empty strings of an array field; any other value is none.
fn list_of(arena: Allocator, fields: Fields, name: []const u8) Allocator.Error![][]const u8 {
    const v = field_of(fields, name) orelse return &.{};
    const items = switch (v) {
        .array => |array| array.items,
        else => return &.{},
    };
    var out: std.ArrayList([]const u8) = try .initCapacity(arena, items.len);
    for (items) |item| switch (item) {
        .string => |s| if (s.len > 0) out.appendAssumeCapacity(s),
        else => {},
    };
    assert(out.items.len <= items.len);
    return out.items;
}

const testing = std.testing;

const RUNNERS = [_]checks_config.Runner{
    .{ .id = "tests", .run = &.{ "./test.sh", "{args}" }, .dirs = &.{"src/{arg}"} },
    .{ .id = "headless", .run = &.{"./headless.sh"}, .timeout_s = 30 },
};

test "test run tool: runners gives each runner's bare command and the gate" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none = try call(arena, .{ .io = testing.io, .checks = .{}, .log_dir = "" },
        \\{"action":"runners"}
    );
    try testing.expect(!none.failed);
    try testing.expectEqualStrings("{\"gate\":[]}", none.text);
    const both = try call(arena, .{
        .io = testing.io,
        .checks = .{ .runners = &RUNNERS, .gate = &.{ "make", "tests" } },
        .log_dir = "",
    },
        \\{"action":"runners","kind":"bogus"}
    );
    try testing.expect(!both.failed);
    try testing.expectEqualStrings("{\"tests\":\"./test.sh\",\"headless\":\"./headless.sh\"," ++
        "\"gate\":[\"make\",\"tests\"]}", both.text);
}

test "test run tool: each refusal has its own text, in the order of the checks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad_format = [_]checks_config.Runner{
        .{ .id = "tests", .run = &.{"true"}, .format = "bogus" },
    };
    const Case = struct {
        runners: []const checks_config.Runner,
        args: []const u8,
        text: []const u8,
    };
    const tests_command = "{\"action\":\"command\",\"kind\":\"tests\"}";
    const cases = [_]Case{
        .{ .runners = &RUNNERS, .args = "[", .text = NOT_JSON },
        .{ .runners = &RUNNERS, .args = "{\"action\":\"command\"}", .text = KIND_REFUSAL },
        .{
            .runners = &RUNNERS,
            .args = "{\"action\":\"parse\",\"kind\":\"unit\"}",
            .text = KIND_REFUSAL,
        },
        .{ .runners = &.{}, .args = tests_command, .text = "test_run: the project has no " ++
            "tests runner in .ymir/checks.json: run the project's own test command with " ++
            "bash. A runner can be added there (formats: tap, junit, lines, headless, cargo, " ++
            "gotest, odin, pytest)." },
        .{ .runners = &.{}, .args = "{\"action\":\"run\",\"kind\":\"headless\"}", .text = "test_run: " ++
            "the project has no headless runner in .ymir/checks.json: run the project's own " ++
            "test command with bash. A runner can be added there (formats: tap, junit, lines, " ++
            "headless, cargo, gotest, odin, pytest)." },
        .{ .runners = &bad_format, .args = tests_command, .text = "test_run: runner tests: " ++
            "unknown format \"bogus\" (tap, junit, lines, headless, cargo, gotest, odin, " ++
            "pytest)" },
        .{
            .runners = &RUNNERS,
            .args = "{\"action\":\"run\",\"kind\":\"tests\"}",
            .text = ACTION_REFUSAL,
        },
        .{ .runners = &RUNNERS, .args = tests_command, .text = NO_LOG_FOLDER },
        .{
            .runners = &RUNNERS,
            .args = "{\"action\":\"parse\",\"kind\":\"tests\",\"log\":\"/etc/passwd\"}",
            .text = NOT_A_LOG,
        },
    };
    for (cases) |case| {
        const r = try call(arena, .{
            .io = testing.io,
            .checks = .{ .runners = case.runners },
            .log_dir = "",
        }, case.args);
        try testing.expect(r.failed);
        try testing.expectEqualStrings(case.text, r.text);
    }
}

test "test run tool: a package loses the fixed prefix of the first runner dir" {
    try testing.expectEqualStrings("agent", runner_item(&.{"src/{arg}"}, "./src/agent/"));
    try testing.expectEqualStrings("/a", runner_item(&.{"src"}, "src/a"));
    try testing.expectEqualStrings("src", runner_item(&.{"src"}, "src"));
    try testing.expectEqualStrings("lib/x", runner_item(&.{}, "./lib/x/"));
}

test "test run tool: a log outside the spill folder is not a test_run log" {
    try testing.expect(is_log_of("/s/spill", "/s/spill/tests-1.txt"));
    try testing.expect(!is_log_of("/s/spill", "/s/spillx/tests-1.txt"));
    try testing.expect(!is_log_of("/s/spill", "/s/spill/../x.txt"));
    try testing.expect(!is_log_of("", "/s/spill/tests-1.txt"));
}
