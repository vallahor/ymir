//! The host tool git_state: the data side of git{} (text and structured). A script calls it
//! (the helpers call it with their checked fields); the model's tool list does not hold it. Each call
//! passes the policy gate as tool git_state on the codemode nested route, then only git runs:
//! direct launches with no shell (run.zig).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("../codemode/catalog.zig");
const git_report = @import("../codemode/git_report.zig");
const git_run = @import("run.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

pub const NAME = "git_state";

pub const DESCRIPTION = "Data side of the git{} helper: status, log, diff stat, diff --check " ++
    "and hunks in one bounded JSON result. Use git{}.";

pub const SCHEMA = "{\"type\":\"object\",\"properties\":{\"base\":{\"type\":\"string\"," ++
    "\"description\":\"a ref: worktree vs its fork point with HEAD, ahead/behind, log " ++
    "base..HEAD\"},\"rev\":{\"type\":\"string\",\"description\":\"one commit: its message " ++
    "and own diff\"},\"range\":{\"type\":\"string\",\"description\":\"A..B or A...B: log and " ++
    "diff of a range\"},\"show\":{\"type\":\"string\",\"description\":\"alone (with from): " ++
    "REV:PATH, a file at a commit\"},\"from\":{\"type\":\"integer\"},\"dir\":{\"type\":" ++
    "\"string\",\"description\":\"another repo or worktree folder\"},\"paths\":{\"type\":" ++
    "\"array\",\"items\":{\"type\":\"string\"}},\"names\":{\"type\":\"array\",\"items\":" ++
    "{\"type\":\"string\"},\"description\":\"hunks that hold one of these\"},\"hunks\":" ++
    "{\"type\":\"boolean\",\"description\":\"every hunk\"},\"staged\":{\"type\":\"boolean\"," ++
    "\"description\":\"index-only diff (git diff --cached)\"},\"log\":{\"type\":\"integer\"}," ++
    "\"files\":{\"type\":\"boolean\",\"description\":\"changed files per commit\"}," ++
    "\"context\":{\"type\":\"integer\"},\"symbols\":{\"type\":\"boolean\",\"description\":" ++
    "\"the changed definitions per file, not the patch; with show: the file's outline\"}," ++
    "\"audit\":{\"type\":\"boolean\",\"description\":\"only the audit: whitespace-only and " ++
    "comment-only hunks, files outside the claims\"},\"blame\":{\"type\":\"object\"," ++
    "\"description\":\"alone: who last changed lines of a file\",\"properties\":{\"path\":" ++
    "{\"type\":\"string\"},\"from\":{\"type\":\"integer\"},\"to\":{\"type\":\"integer\"}," ++
    "\"symbol\":{\"type\":\"string\"}}}}}";

/// Listed: a script may call git_state{}; only the codemode catalog has it.
pub const TOOL: catalog_module.Tool = .{
    .name = NAME,
    .description = DESCRIPTION,
    .schema_json = SCHEMA,
    .effect = .read,
};

/// The refusal when the run has no environment or folder for git.
pub const UNAVAILABLE = "git: not available in this run";

const Fields = ?std.json.ObjectMap;

/// One git_state call: `args_json` as the git{} fields, git in `root` (or in its dir=) with
/// `parent` cleaned for git. The result text is the JSON report; a refusal fails with its text.
pub fn call(
    arena: Allocator,
    io: std.Io,
    parent: ?*const std.process.Environ.Map,
    root: []const u8,
    args_json: []const u8,
) Allocator.Error!catalog_module.Result {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refused("git_state: the arguments are not JSON"),
        };
    const fields: Fields = switch (parsed) {
        .object => |object| object,
        else => null,
    };
    const given = text_of(fields, "dir");
    const dir = if (given.len == 0)
        root
    else if (given[0] == '/')
        given
    else
        try std.mem.concat(arena, u8, &.{ root, "/", given });
    const spec = text_of(fields, "show");
    if (spec.len > 0) {
        const allowed = [_][]const u8{ "show", "from", "dir", "symbols" };
        if (other_field(fields, &allowed)) |name| return refused(try arena.print(
            "git: show takes only from=, symbols= and dir= (got {s})",
            .{name},
        ));
        const s = switch (try git_report.show_spec(arena, spec)) {
            .spec => |s| s,
            .refused => |why| return refused(why),
        };
        var git = (try direct(arena, io, parent, dir)) orelse return refused(UNAVAILABLE);
        git.cap = git_report.SHOW_BYTES;
        const from = int_of(fields, "from");
        return answer(try git_report.show(git_report.DirectGit, &git, arena, spec, s, from));
    }
    var trees: TreeFinder = .{ .io = io };
    defer trees.deinit();
    const o: git_report.StateOptions = .{
        .base = text_of(fields, "base"),
        .rev = text_of(fields, "rev"),
        .range = text_of(fields, "range"),
        .paths = try list_of(arena, fields, "paths"),
        .names = try list_of(arena, fields, "names"),
        .hunks = flag_of(fields, "hunks"),
        .staged = flag_of(fields, "staged"),
        .log = int_of(fields, "log"),
        .files = flag_of(fields, "files"),
        .context = int_of(fields, "context"),
        .finder = trees.finder(),
    };
    // As the reference's state: the arguments are refused before anything else is needed.
    if (try git_report.refusal(arena, o)) |why| return refused(why);
    var git = (try direct(arena, io, parent, dir)) orelse return refused(UNAVAILABLE);
    return answer(try git_report.state(git_report.DirectGit, &git, arena, git.dir, o));
}

fn refused(why: []const u8) catalog_module.Result {
    return .{ .text = why, .failed = true };
}

fn answer(a: git_report.StateAnswer) catalog_module.Result {
    return switch (a) {
        .report => |report| .{ .text = report.json },
        .refused => |why| refused(why),
    };
}

/// Direct git in `dir` with `parent` cleaned for git; null: no environment or no folder.
fn direct(
    arena: Allocator,
    io: std.Io,
    parent: ?*const std.process.Environ.Map,
    dir: []const u8,
) Allocator.Error!?git_report.DirectGit {
    const from = parent orelse return null;
    if (dir.len == 0 or dir[0] != '/') return null;
    const env = try arena.create(std.process.Environ.Map);
    env.* = try git_run.environment(arena, from);
    return .{ .io = io, .env = env, .dir = dir };
}

/// The first field name outside `allowed`, in the order of the arguments; null: none.
fn other_field(fields: Fields, allowed: []const []const u8) ?[]const u8 {
    const object = fields orelse return null;
    for (object.keys()) |name| {
        for (allowed) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else return name;
    }
    return null;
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

/// Only true is true.
fn flag_of(fields: Fields, name: []const u8) bool {
    const v = field_of(fields, name) orelse return false;
    return switch (v) {
        .bool => |b| b,
        else => false,
    };
}

/// The non-empty strings of a list field: an array of strings or one string.
fn list_of(arena: Allocator, fields: Fields, name: []const u8) Allocator.Error![]const []const u8 {
    const v = field_of(fields, name) orelse return &.{};
    switch (v) {
        .string => |s| {
            if (s.len == 0) return &.{};
            const one = try arena.alloc([]const u8, 1);
            one[0] = s;
            return one;
        },
        .array => |items| {
            var out: std.ArrayList([]const u8) = try .initCapacity(arena, items.items.len);
            for (items.items) |item| switch (item) {
                .string => |s| if (s.len > 0) out.appendAssumeCapacity(s),
                else => {},
            };
            assert(out.items.len <= items.items.len);
            return out.items;
        },
        else => return &.{},
    }
}

const testing = std.testing;

test "git state tool: refusals come before any git runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { args: []const u8, text: []const u8 }{
        .{ .args = "{\"range\":\"x\"}", .text = "range \"x\": give A..B or A...B" },
        .{ .args = "{\"rev\":\"--output=x\"}", .text = "bad ref \"--output=x\"" },
        .{ .args = "{\"show\":\"HEAD:a\",\"log\":1}", .text = "git: show takes only " ++
            "from=, symbols= and dir= (got log)" },
        .{ .args = "{}", .text = UNAVAILABLE },
        .{ .args = "[", .text = "git_state: the arguments are not JSON" },
    };
    for (cases) |case| {
        const r = try call(arena, testing.io, null, "/nowhere", case.args);
        try testing.expect(r.failed);
        try testing.expectEqualStrings(case.text, r.text);
    }
}
