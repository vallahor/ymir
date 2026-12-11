//! The trace of a run with effects: one row per top-level statement whose calls had effects,
//! with its line, its calls, their outcome and what they changed in the files; then the
//! statements with effects that did not run, the net change of each file since the run first
//! changed it, and whether the last verification still holds. An edit or write reads its file
//! before and after the call, so the trace needs no version control.

const Trace = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const model_text = @import("../harness/model_text.zig");
const Helper = @import("helpers.zig").Helper;
const CallName = @import("catalog.zig").CallName;
const harness_files = @import("../harness/files.zig");
const tree_print = @import("../agent/tree_print.zig");
const ChangedFiles = @import("../harness/changed_files.zig");

files_io: Files,
ops: std.ArrayList(Op) = .empty,
prints: std.ArrayList(tree_print.Print) = .empty,
files: std.ArrayList(File) = .empty,
seq: u32 = 0,
/// Helper calls in progress: the calls they make are not named in the rows.
inner: u32 = 0,

/// The call labels a row names; past it, a count.
pub const CALLS_SHOWN: u32 = 3;
/// The rows of the trace table; past it, a count.
pub const ROWS_SHOWN: u32 = 40;
/// The files of the `net:` line and the lines of the `tree:` line; past it, a count.
pub const FILES_SHOWN: u32 = 8;
/// The rows of the `not_run` table; past it, a count.
pub const NOT_RUN_SHOWN: u32 = 8;
/// A larger file is not read for its line counts.
pub const FILE_BYTES_MAX: usize = 4 << 20;
/// The calls and helper calls one run traces; past it, the calls are not traced.
pub const OPS_MAX: u32 = 1 << 18;

/// The helpers with effects: a call of one by the script is a call of its statement's row.
pub const ENTRIES: std.EnumSet(Helper) = .initMany(
    &.{
        .lesson,
        .check,
        .claim,
        .plan,
        .subagent,
        .subagent_cancel,
        .subagent_handoff,
        .subagent_cleanup,
        .subagent_wait,
        .done,
        .deliver,
        .msg,
        .decision,
        .decisions,
        .ask_user,
        .wait,
        .tests,
        .headless,
        .steps,
        .gate,
        .wait_for,
        .procs,
        .remove,
    },
);
/// The verifications: a later change makes their result stale.
pub const VERIFY: std.EnumSet(Helper) = .initMany(&.{ .check, .tests, .headless, .steps, .gate });

/// A file as a trace read found it.
pub const Snapshot = union(enum) {
    absent,
    /// Over FILE_BYTES_MAX: not compared.
    too_large,
    content: []const u8,
};

/// The workspace files the trace reads.
pub const Files = struct {
    context: *anyopaque,
    read: *const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error!Snapshot,
    /// The path as the rows show it: relative to the workspace when it is inside it.
    display: *const fn (context: *anyopaque, path: []const u8) []const u8,
    /// The files under a folder, each as `path/name`; null: `path` is no folder. A null
    /// function lists no folder.
    list: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
    ) Allocator.Error!?Listing = null,
    tree: ?Tree = null,

    pub const Tree = struct {
        take: *const fn (*anyopaque, Allocator) Allocator.Error!tree_print.Print,
        changed: *const fn (*anyopaque, Allocator, tree_print.Print) Allocator.Error!bool,
        diff_print: ?*const fn (
            *anyopaque,
            Allocator,
            tree_print.Print,
        ) Allocator.Error!tree_print.DiffPrint = null,
    };
};

/// The files under a folder.
pub const Listing = struct {
    paths: []const []const u8,
    /// The folder holds more files than a walk gives.
    truncated: bool,
};

/// The files of the folder `root` on `io`.
pub const Workspace = struct {
    git_env: ?*const std.process.Environ.Map = null,
    index_cache: ?*ChangedFiles = null,
    io: std.Io,
    root: []const u8,

    pub fn files(workspace: *Workspace) Files {
        return .{
            .context = workspace,
            .read = read,
            .display = display,
            .list = list,
            .tree = .{ .take = take, .changed = changed, .diff_print = diff_print },
        };
    }

    fn tree(workspace: *const Workspace) tree_print.Tree {
        return .{
            .io = workspace.io,
            .cwd = workspace.root,
            .git_env = workspace.git_env,
            .index_cache = workspace.index_cache,
        };
    }

    fn take(context: *anyopaque, gpa: Allocator) Allocator.Error!tree_print.Print {
        const workspace: *Workspace = @ptrCast(@alignCast(context));
        return workspace.tree().take(gpa, .{});
    }

    fn changed(context: *anyopaque, gpa: Allocator, before: tree_print.Print) Allocator.Error!bool {
        const workspace: *Workspace = @ptrCast(@alignCast(context));
        return workspace.tree().differs(gpa, before);
    }

    fn diff_print(
        context: *anyopaque,
        gpa: Allocator,
        before: tree_print.Print,
    ) Allocator.Error!tree_print.DiffPrint {
        const workspace: *Workspace = @ptrCast(@alignCast(context));
        return workspace.tree().diff_print(gpa, before);
    }

    fn list(context: *anyopaque, arena: Allocator, path: []const u8) Allocator.Error!?Listing {
        const workspace: *Workspace = @ptrCast(@alignCast(context));
        const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(
            arena,
            &.{ workspace.root, path },
        );
        var dir = std.Io.Dir.cwd().openDir(workspace.io, full, .{}) catch return null;
        dir.close(workspace.io);
        const walked = try harness_files.walk(arena, workspace.io, full);
        const paths = try arena.alloc([]const u8, walked.files.items.len);
        const base = std.mem.trimEnd(u8, path, "/");
        for (walked.files.items, paths) |name, *joined| joined.* = try arena.print(
            "{s}/{s}",
            .{ base, name },
        );
        return .{ .paths = paths, .truncated = walked.truncated };
    }

    fn read(context: *anyopaque, arena: Allocator, path: []const u8) Allocator.Error!Snapshot {
        const workspace: *Workspace = @ptrCast(@alignCast(context));
        const full = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(
            arena,
            &.{ workspace.root, path },
        );
        const content = std.Io.Dir.cwd().readFileAlloc(
            workspace.io,
            full,
            arena,
            .limited(FILE_BYTES_MAX + 1),
        ) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return .too_large,
            // A file the trace cannot read counts as absent.
            else => return .absent,
        };
        return .{ .content = content };
    }

    fn display(context: *anyopaque, path: []const u8) []const u8 {
        const workspace: *Workspace = @ptrCast(@alignCast(context));
        if (!std.mem.startsWith(u8, path, workspace.root)) return path;
        const rest = path[workspace.root.len..];
        if (rest.len < 2 or !std.fs.path.isSep(rest[0])) return path;
        return rest[1..];
    }
};

/// The running top-level statement: its index in the main chunk and its line.
pub const At = struct { stmt: u32, line: u32 };

const PrintId = enum(u32) { _ };

/// A traced call or helper call.
const Op = struct {
    at: At,
    /// Its name in the row ("edit a.txt", "check"); "": a helper's own call, not named.
    label: []const u8 = "",
    verify: bool = false,
    done: bool = false,
    failed: bool = false,
    /// A failure that expect="fail" or "any" asked for.
    expected: bool = false,
    /// The order it ended in (1, 2, ...); 0: not ended.
    seq: u32 = 0,
    /// The file an edit or write names: as given and as shown.
    path: []const u8 = "",
    shown: []const u8 = "",
    before: []const u8 = "",
    had: bool = false,
    /// The file was read before the call.
    snap: bool = false,
    add: u32 = 0,
    del: u32 = 0,
    created: bool = false,
    deleted: bool = false,
    changed: bool = false,
    print: ?PrintId = null,
    tree_changed: bool = false,
    hidden: bool = false,
};

/// A file the run changed: its content before the first change.
const File = struct {
    path: []const u8,
    shown: []const u8,
    orig: []const u8,
    had: bool,
};

pub const Outcome = enum { ok, failed, @"expected fail", @"not finished" };

pub const Row = struct {
    line: u32,
    calls: []const u8,
    outcome: Outcome,
    /// "" when the calls changed nothing.
    effect: []const u8,
};

pub const NotRun = struct { line: u32, code: []const u8 };

pub const NetFile = struct {
    path: []const u8,
    add: u32,
    del: u32,
    created: bool = false,
    deleted: bool = false,
};

/// What the trace text shows.
pub const Text = struct {
    rows: []const Row = &.{},
    /// The statements without changes left out because the failure summary lists them.
    in_summary: u32 = 0,
    not_run: []const NotRun = &.{},
    /// The failure summary is in the same result.
    summary: bool = false,
    /// Why the statements in `not_run` did not run.
    why: []const u8 = "",
    net: []const NetFile = &.{},
    /// The lines whose bash or MCP calls changed the tree.
    tree: []const u32 = &.{},
    /// The last verification, "check (line 2) ok"; "": none.
    verified: []const u8 = "",
    /// The line of the first change after it; 0: it still holds.
    stale: u32 = 0,
};

/// How a run ended, for the trace's `why not run:` line.
pub const Ending = struct {
    summary: bool = false,
    why: []const u8 = "",
    not_run: []const NotRun = &.{},
};

/// Take a file snapshot for edits and a tree print for bash and MCP. A read or a helper's
/// call without effects is not traced (null).
pub fn call_start(
    t: *Trace,
    arena: Allocator,
    at: At,
    target: CallName,
    path: []const u8,
    read_only: bool,
) Allocator.Error!?u32 {
    return t.call_start_opts(arena, at, target, path, read_only, null, true);
}

/// Like `call_start`, reusing a caller-provided `tree_before` print or skipping the tree scan
/// when `track_tree` is false (read-only shell/query commands).
pub fn call_start_opts(
    t: *Trace,
    arena: Allocator,
    at: At,
    target: CallName,
    path: []const u8,
    read_only: bool,
    tree_before: ?tree_print.Print,
    track_tree: bool,
) Allocator.Error!?u32 {
    const file = path.len > 0 and target.is_patch();
    const process = switch (target) {
        .builtin => |kind| kind == .bash,
        .mcp => true,
        .other => false,
    };
    if (!file and !process and (t.inner > 0 or read_only)) return null;
    if (t.ops.items.len >= OPS_MAX) return null;
    var op: Op = .{ .at = at };
    const shown = if (path.len > 0) try arena.dupe(
        u8,
        t.files_io.display(t.files_io.context, path),
    ) else "";
    if (t.inner == 0) {
        const name = target.shown();
        op.label = if (shown.len > 0) try arena.print(
            "{s} {s}",
            .{ name, shown },
        ) else try arena.dupe(u8, name);
    }
    if (file) {
        op.path = try arena.dupe(u8, path);
        op.shown = shown;
        switch (try t.files_io.read(t.files_io.context, arena, path)) {
            .too_large => {},
            .absent => op.snap = true,
            .content => |content| {
                op.snap = true;
                op.had = true;
                op.before = content;
            },
        }
        if (op.snap) try t.keep_file(arena, op);
    }
    if (process and track_tree) {
        if (tree_before) |before| {
            op.print = @fromBackingInt(@as(u32, @intCast(t.prints.items.len)));
            try t.prints.append(arena, before);
        } else if (t.files_io.tree) |tree| {
            op.print = @fromBackingInt(@as(u32, @intCast(t.prints.items.len)));
            try t.prints.append(arena, try tree.take(t.files_io.context, arena));
        }
    }
    try t.ops.append(arena, op);
    return @intCast(t.ops.items.len - 1);
}

fn keep_file(t: *Trace, arena: Allocator, op: Op) Allocator.Error!void {
    for (t.files.items) |f| {
        if (std.mem.eql(u8, f.shown, op.shown)) return;
    }
    try t.files.append(
        arena,
        .{ .path = op.path, .shown = op.shown, .orig = op.before, .had = op.had },
    );
}

/// Call `index` ended: compare its file or tree with the snapshot before the call.
pub fn call_end(t: *Trace, arena: Allocator, index: u32, failed: bool) Allocator.Error!void {
    return t.call_end_with_tree(arena, index, failed, null);
}

/// Like `call_end`, reusing a caller-computed `tree_changed` verdict when non-null.
pub fn call_end_with_tree(
    t: *Trace,
    arena: Allocator,
    index: u32,
    failed: bool,
    tree_changed: ?bool,
) Allocator.Error!void {
    const op = &t.ops.items[index];
    assert(!op.done);
    t.end(op, failed);
    if (op.print) |id| {
        if (tree_changed) |was_changed| {
            op.tree_changed = was_changed;
        } else {
            const tree = t.files_io.tree.?;
            op.tree_changed = try tree.changed(
                t.files_io.context,
                arena,
                t.prints.items[@backingInt(id)],
            );
        }
    }
    if (!op.snap) return;
    const after: Snapshot = try t.files_io.read(t.files_io.context, arena, op.path);
    const there, const content = switch (after) {
        .too_large => return,
        .absent => .{ false, "" },
        .content => |content| .{ true, content },
    };
    const counts = try diff(arena, op.before, content);
    op.add = counts.add;
    op.del = counts.del;
    op.created = !op.had and there;
    op.deleted = op.had and !there;
    op.changed = op.created or op.deleted or !std.mem.eql(u8, content, op.before);
}

/// Call `index` failed as its expect="fail" or "any" asked.
pub fn expected(t: *Trace, index: u32) void {
    t.ops.items[index].failed = true;
    t.ops.items[index].expected = true;
}

/// The script calls `helper`: a helper with effects is a call of the statement's row.
pub fn entry_start(t: *Trace, arena: Allocator, at: At, helper: Helper) Allocator.Error!?u32 {
    if (t.inner > 0 or !ENTRIES.contains(helper)) return null;
    if (t.ops.items.len >= OPS_MAX) return null;
    try t.ops.append(
        arena,
        .{ .at = at, .label = @tagName(helper), .verify = VERIFY.contains(helper) },
    );
    return @intCast(t.ops.items.len - 1);
}

/// A row call that no helper names (a revert): its label as given.
pub fn label_start(t: *Trace, arena: Allocator, at: At, label: []const u8) Allocator.Error!?u32 {
    if (t.inner > 0 or t.ops.items.len >= OPS_MAX) return null;
    try t.ops.append(arena, .{ .at = at, .label = try arena.dupe(u8, label) });
    return @intCast(t.ops.items.len - 1);
}

pub fn entry_end(t: *Trace, index: u32, failed: bool) void {
    t.end(&t.ops.items[index], failed);
}

fn end(t: *Trace, op: *Op, failed: bool) void {
    t.seq += 1;
    op.done = true;
    op.failed = failed;
    op.seq = t.seq;
}

/// Keep a private read in the trace only when it changed the workspace.
pub fn hide_unchanged(t: *Trace, index: u32) void {
    const op = &t.ops.items[index];
    assert(op.done);
    assert(!op.verify);
    if (!op.changed and !op.tree_changed) op.hidden = true;
}

/// The trace text; "" when nothing was traced.
pub fn text(t: *Trace, arena: Allocator, ending: Ending) Allocator.Error![]const u8 {
    if (t.ops.items.len == 0) return "";
    var shown: Text = .{ .summary = ending.summary, .why = ending.why, .not_run = ending.not_run };
    try t.make_rows(arena, &shown);
    if (shown.rows.len == 0 and shown.in_summary == 0) return "";
    var net: std.ArrayList(NetFile) = .empty;
    for (t.files.items) |f| {
        const there, const content = switch (try t.files_io.read(
            t.files_io.context,
            arena,
            f.path,
        )) {
            .too_large => continue,
            .absent => .{ false, "" },
            .content => |content| .{ true, content },
        };
        if (there == f.had and std.mem.eql(u8, content, f.orig)) continue;
        const counts = try diff(arena, f.orig, content);
        try net.append(arena, .{
            .path = f.shown,
            .add = counts.add,
            .del = counts.del,
            .created = !f.had and there,
            .deleted = f.had and !there,
        });
    }
    shown.net = net.items;
    // The last verification and the first change after it.
    var last: ?*const Op = null;
    for (t.ops.items) |*op| {
        if (op.verify and op.done and (last == null or op.seq > last.?.seq)) last = op;
    }
    if (last) |v| {
        shown.verified = try arena.print(
            "{s} (line {d}) {s}",
            .{ v.label, v.at.line, if (v.failed) "failed" else "ok" },
        );
        var first: u32 = 0;
        for (t.ops.items) |op| {
            if (!op.done or op.seq <= v.seq or !(op.changed or op.tree_changed)) continue;
            if (first == 0 or op.seq < first) {
                first = op.seq;
                shown.stale = op.at.line;
            }
        }
    }
    if (!reports(shown)) return "";
    var out: Writer.Allocating = .init(arena);
    render(&out.writer, shown) catch return error.OutOfMemory;
    return out.written();
}

/// A trace that only restates the script is left out: no file or tree changed, no statement
/// failed, stopped or did not run, and no call had an effect.
fn reports(shown: Text) bool {
    if (shown.net.len > 0 or shown.tree.len > 0) return true;
    if (shown.not_run.len > 0 or shown.in_summary > 0) return true;
    for (shown.rows) |row| {
        if (row.outcome != .ok or row.effect.len > 0) return true;
    }
    return false;
}

/// One row per statement, in the order of its first call.
fn make_rows(t: *Trace, arena: Allocator, shown: *Text) Allocator.Error!void {
    const Acc = struct {
        at: At,
        calls: std.ArrayList([]const u8) = .empty,
        effect: std.ArrayList(u8) = .empty,
        failed: bool = false,
        expected: bool = false,
        open: bool = false,
        verify: bool = false,
    };
    var accs: std.ArrayList(Acc) = .empty;
    var of_stmt: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var tree_lines: std.array_hash_map.Auto(u32, void) = .empty;
    for (t.ops.items) |op| {
        if (op.hidden) continue;
        const slot = try of_stmt.getOrPut(arena, op.at.stmt);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(accs.items.len);
            try accs.append(arena, .{ .at = op.at });
        }
        const acc = &accs.items[slot.value_ptr.*];
        if (op.label.len > 0) {
            for (acc.calls.items) |call| {
                if (std.mem.eql(u8, call, op.label)) break;
            } else try acc.calls.append(arena, op.label);
        }
        if (!op.done) acc.open = true;
        if (op.failed and op.expected) acc.expected = true else if (op.failed) acc.failed = true;
        if (op.verify) acc.verify = true;
        try append_effect(&acc.effect, arena, &op);
        if (op.tree_changed) try tree_lines.put(arena, op.at.line, {});
    }
    shown.tree = tree_lines.keys();
    var rows: std.ArrayList(Row) = .empty;
    for (accs.items) |acc| {
        if (shown.summary and acc.effect.items.len == 0 and !acc.verify) {
            shown.in_summary += 1;
            continue;
        }
        var calls: std.ArrayList(u8) = .empty;
        for (acc.calls.items[0..@min(acc.calls.items.len, CALLS_SHOWN)], 0..) |call, i| {
            if (i > 0) try calls.appendSlice(arena, ", ");
            try calls.appendSlice(arena, call);
        }
        if (acc.calls.items.len > CALLS_SHOWN) try calls.print(
            arena,
            " and {d} more",
            .{acc.calls.items.len - CALLS_SHOWN},
        );
        const outcome: Outcome = if (acc.failed) .failed else if (acc.expected)
            .@"expected fail"
        else if (acc.open) .@"not finished" else .ok;
        try rows.append(arena, .{
            .line = acc.at.line,
            .calls = calls.items,
            .outcome = outcome,
            .effect = acc.effect.items,
        });
    }
    shown.rows = rows.items;
}

fn append_effect(out: *std.ArrayList(u8), arena: Allocator, op: *const Op) Allocator.Error!void {
    if (op.snap and op.changed) {
        if (out.items.len > 0) try out.appendSlice(arena, "; ");
        if (op.created) {
            try out.print(arena, "{s} created +{d}", .{ op.shown, op.add });
        } else if (op.deleted) {
            try out.print(arena, "{s} deleted -{d}", .{ op.shown, op.del });
        } else {
            try out.print(arena, "{s} +{d} -{d}", .{ op.shown, op.add, op.del });
        }
    }
    if (op.tree_changed) {
        if (out.items.len > 0) try out.appendSlice(arena, "; ");
        try out.appendSlice(arena, "tree changed");
    }
}

/// The lines `b` added to `a` and removed from it: the common head and tail are skipped, the
/// lines between are matched as a multiset (a moved line counts as kept).
pub fn diff(scratch: Allocator, a: []const u8, b: []const u8) Allocator.Error!struct {
    add: u32,
    del: u32,
} {
    var x = try split(scratch, a);
    var y = try split(scratch, b);
    while (x.len > 0 and y.len > 0 and std.mem.eql(u8, x[0], y[0])) {
        x = x[1..];
        y = y[1..];
    }
    while (x.len > 0 and y.len > 0 and std.mem.eql(u8, x[x.len - 1], y[y.len - 1])) {
        x = x[0 .. x.len - 1];
        y = y[0 .. y.len - 1];
    }
    var count: std.StringHashMapUnmanaged(u32) = .empty;
    for (x) |line| {
        const slot = try count.getOrPut(scratch, line);
        slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
    }
    var add: u32 = 0;
    for (y) |line| {
        const left = count.getPtr(line);
        if (left != null and left.?.* > 0) left.?.* -= 1 else add += 1;
    }
    var del: u32 = 0;
    var it = count.valueIterator();
    while (it.next()) |n| del += n.*;
    return .{ .add = add, .del = del };
}

/// The lines of `text` without the last line end; none for "".
fn split(scratch: Allocator, source: []const u8) Allocator.Error![]const []const u8 {
    if (source.len == 0) return &.{};
    assert(source.len <= FILE_BYTES_MAX + 1);
    const body = if (source[source.len - 1] == '\n') source[0 .. source.len - 1] else source;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| try lines.append(scratch, line);
    return lines.items;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// The trace text: the rows, the statements not run and why, the net change of the files, the
/// tree changes and whether the last verification still holds.
pub fn render(w: *Writer, t: Text) Writer.Error!void {
    var any = false;
    if (t.rows.len > 0) {
        const k = @min(t.rows.len, ROWS_SHOWN);
        try w.print("trace[{d}]{{line,call,outcome,effect:raw}}:", .{k});
        for (t.rows[0..k]) |r| {
            try w.print("\n  {d},", .{r.line});
            try model_text.cell(w, r.calls);
            try w.writeByte(',');
            try model_text.cell(w, @tagName(r.outcome));
            try w.writeByte(',');
            try model_text.raw(w, if (r.effect.len > 0) r.effect else "-");
        }
        if (k < t.rows.len) try w.print(
            "\nshown: {d} of {d} statements with effects",
            .{ k, t.rows.len },
        );
        any = true;
    }
    if (t.in_summary > 0) {
        if (any) try w.writeByte('\n');
        try w.print(
            "trace: {d} {s} without changes (in the summary above)",
            .{ t.in_summary, plural(t.in_summary, "statement", "statements") },
        );
        any = true;
    }
    if (t.not_run.len > 0) {
        const n = t.not_run.len;
        if (any) try w.writeByte('\n');
        if (t.summary) {
            try w.print(
                "not run: {d} {s} with effects (in the summary above)",
                .{ n, plural(n, "statement", "statements") },
            );
        } else {
            const k = @min(n, NOT_RUN_SHOWN);
            try w.print("not_run[{d}]{{line,code:raw}}:", .{k});
            for (t.not_run[0..k]) |st| {
                try w.print("\n  {d},", .{st.line});
                try model_text.raw(w, st.code);
            }
            if (k < n) try w.print("\nshown: {d} of {d} statements with effects", .{ k, n });
        }
        if (t.why.len > 0 and !t.summary) {
            try w.writeAll("\nwhy not run: ");
            try model_text.raw(w, t.why);
        }
        any = true;
    }
    if (any) try w.writeByte('\n');
    if (t.net.len == 0) {
        try w.writeAll("net: no file changed");
    } else {
        var add: u64 = 0;
        var del: u64 = 0;
        for (t.net) |f| {
            add += f.add;
            del += f.del;
        }
        try w.print(
            "net: {d} {s} +{d} -{d}: ",
            .{ t.net.len, plural(t.net.len, "file", "files"), add, del },
        );
        for (t.net[0..@min(t.net.len, FILES_SHOWN)], 0..) |f, i| {
            if (i > 0) try w.writeAll(", ");
            try w.writeAll(f.path);
            if (f.created) try w.writeAll(" created");
            if (f.deleted) try w.writeAll(" deleted");
            try w.print(" +{d} -{d}", .{ f.add, f.del });
        }
        if (t.net.len > FILES_SHOWN) try w.print(" and {d} more files", .{t.net.len - FILES_SHOWN});
    }
    if (t.tree.len > 0) {
        try w.writeAll("\ntree: changed by the bash or MCP calls at line ");
        for (t.tree[0..@min(t.tree.len, FILES_SHOWN)], 0..) |line, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{d}", .{line});
        }
        if (t.tree.len > FILES_SHOWN) try w.print(" and {d} more", .{t.tree.len - FILES_SHOWN});
    }
    if (t.verified.len == 0) {
        try w.writeAll("\nverified: none in this run");
    } else if (t.stale > 0) {
        try w.print("\nverified: {s}; stale since line {d}", .{ t.verified, t.stale });
    } else {
        try w.print("\nverified: {s}; still valid", .{t.verified});
    }
}

const testing = std.testing;

/// Files in memory: one path and its content ("" with `there` false: absent).
const FakeFiles = struct {
    content: []const u8 = "",
    there: bool = false,

    fn files(fake: *FakeFiles) Files {
        return .{ .context = fake, .read = read, .display = display };
    }

    fn read(context: *anyopaque, arena: Allocator, path: []const u8) Allocator.Error!Snapshot {
        _ = path;
        const fake: *FakeFiles = @ptrCast(@alignCast(context));
        if (!fake.there) return .absent;
        return .{ .content = try arena.dupe(u8, fake.content) };
    }

    fn display(_: *anyopaque, path: []const u8) []const u8 {
        return path;
    }
};

test "codemode trace: diff skips the common head and tail and counts a moved line as kept" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const changed = try diff(arena, "a\nb\nc\n", "a\nx\nc\n");
    try testing.expectEqual(1, changed.add);
    try testing.expectEqual(1, changed.del);
    const moved = try diff(arena, "a\nb\nc\nd\n", "a\nc\nb\nd\n");
    try testing.expectEqual(0, moved.add);
    try testing.expectEqual(0, moved.del);
    const created = try diff(arena, "", "x\ny\nz\n");
    try testing.expectEqual(3, created.add);
    try testing.expectEqual(0, created.del);
}

test "codemode trace: a bash call that changes nothing and fails not has no trace" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeFiles = .{};
    var t: Trace = .{ .files_io = fake.files() };
    const read = try t.call_start(
        arena,
        .{ .stmt = 0, .line = 1 },
        CallName.decode("read"),
        "a.txt",
        true,
    );
    try testing.expectEqual(null, read);
    const i = (try t.call_start(
        arena,
        .{ .stmt = 0, .line = 1 },
        CallName.decode("bash"),
        "",
        false,
    )).?;
    try t.call_end(arena, i, false);
    try testing.expectEqualStrings("", try t.text(arena, .{}));
}

test "codemode trace: an edit row counts its lines; a write that creates a file says created" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeFiles = .{ .content = "a\nb\n", .there = true };
    var t: Trace = .{ .files_io = fake.files() };
    const i = (try t.call_start(
        arena,
        .{ .stmt = 0, .line = 1 },
        CallName.decode("edit"),
        "src/b.zig",
        false,
    )).?;
    fake.content = "a\nc\n";
    try t.call_end(arena, i, false);
    try testing.expectEqualStrings(
        "trace[1]{line,call,outcome,effect:raw}:\n  1,edit src/b.zig,ok,src/b.zig +1 -1\nnet: 1 " ++
            "file +1 -1: src/b.zig +1 -1\nverified: none in this run",
        try t.text(arena, .{}),
    );

    var none: FakeFiles = .{};
    var w: Trace = .{ .files_io = none.files() };
    const j = (try w.call_start(
        arena,
        .{ .stmt = 0, .line = 2 },
        CallName.decode("write"),
        "c.zig",
        false,
    )).?;
    none = .{ .content = "x\ny\nz\n", .there = true };
    try w.call_end(arena, j, false);
    try testing.expectEqualStrings(
        "trace[1]{line,call,outcome,effect:raw}:\n  2,write c.zig,ok,c.zig created +3\nnet: 1 " ++
            "file +3 -0: c.zig created +3 -0\nverified: none in this run",
        try w.text(arena, .{}),
    );
}

test "codemode trace: the outcomes failed, expected fail and not finished" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeFiles = .{};
    var t: Trace = .{ .files_io = fake.files() };
    const a = (try t.call_start(
        arena,
        .{ .stmt = 0, .line = 1 },
        CallName.decode("bash"),
        "",
        false,
    )).?;
    try t.call_end(arena, a, true);
    const b = (try t.call_start(
        arena,
        .{ .stmt = 1, .line = 2 },
        CallName.decode("bash"),
        "",
        false,
    )).?;
    try t.call_end(arena, b, true);
    t.expected(b);
    _ = try t.call_start(arena, .{ .stmt = 2, .line = 3 }, CallName.decode("mcp__x__y"), "", false);
    try testing.expectEqualStrings(
        "trace[3]{line,call,outcome,effect:raw}:\n  1,run,failed,-\n  2,run,expected fail,-\n " ++
            " 3,mcp__x__y,not finished,-\nnet: no file changed\nverified: none in this run",
        try t.text(arena, .{}),
    );
}

test "codemode trace: more than 3 calls in a row end with a count; the summary counts rows without changes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeFiles = .{};
    var t: Trace = .{ .files_io = fake.files() };
    // The last call fails: a row of calls that all pass and change nothing has no trace.
    for ([_][]const u8{ "bash", "mcp__a", "mcp__b", "mcp__c", "mcp__d" }) |name| {
        const i = (try t.call_start(
            arena,
            .{ .stmt = 0, .line = 4 },
            CallName.decode(name),
            "",
            false,
        )).?;
        try t.call_end(arena, i, std.mem.eql(u8, name, "mcp__d"));
    }
    try testing.expectEqualStrings(
        "trace[1]{line,call,outcome,effect:raw}:\n  4,\"run, mcp__a, mcp__b and 2 " ++
            "more\",failed,-\nnet: no file changed\nverified: none in this run",
        try t.text(arena, .{}),
    );
    try testing.expectEqualStrings(
        "trace: 1 statement without changes (in the summary above)\nnet: no file " ++
            "changed\nverified: none in this run",
        try t.text(arena, .{ .summary = true }),
    );
}

test "codemode trace: the last verification is still valid, then stale since a later change" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeFiles = .{ .content = "a\n", .there = true };
    var t: Trace = .{ .files_io = fake.files() };
    const first = (try t.call_start(
        arena,
        .{ .stmt = 0, .line = 1 },
        CallName.decode("edit"),
        "a.zig",
        false,
    )).?;
    fake.content = "b\n";
    try t.call_end(arena, first, false);
    const check = (try t.entry_start(arena, .{ .stmt = 1, .line = 2 }, .check)).?;
    t.inner += 1;
    try testing.expectEqual(null, try t.entry_start(arena, .{ .stmt = 1, .line = 2 }, .tests));
    t.inner -= 1;
    t.entry_end(check, false);
    try testing.expectEqual(null, try t.entry_start(arena, .{ .stmt = 2, .line = 3 }, .pick));
    try testing.expectEqualStrings(
        "trace[2]{line,call,outcome,effect:raw}:\n  1,edit a.zig,ok,a.zig +1 -1\n  2,check,ok,-" ++
            "\nnet: 1 file +1 -1: a.zig +1 -1\nverified: check (line 2) ok; still valid",
        try t.text(arena, .{}),
    );
    const i = (try t.call_start(
        arena,
        .{ .stmt = 3, .line = 4 },
        CallName.decode("edit"),
        "a.zig",
        false,
    )).?;
    fake.content = "c\n";
    try t.call_end(arena, i, false);
    try testing.expectEqualStrings(
        "trace[3]{line,call,outcome,effect:raw}:\n  1,edit a.zig,ok,a.zig +1 -1\n  2,check,ok,-" ++
            "\n  4,edit a.zig,ok,a.zig +1 -1\nnet: 1 file +1 -1: a.zig +1 -1\nverified: check " ++
            "(line 2) ok; stale since line 4",
        try t.text(arena, .{}),
    );
}

test "codemode trace: a check alone that passes has no trace; its own report says ok" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeFiles = .{ .content = "a\n", .there = true };
    var t: Trace = .{ .files_io = fake.files() };
    const check = (try t.entry_start(arena, .{ .stmt = 0, .line = 1 }, .check)).?;
    t.entry_end(check, false);
    try testing.expectEqualStrings("", try t.text(arena, .{}));
}

test "codemode trace: the statements not run are rows with the reason, or a count beside the summary" {
    var buffer: [512]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const not_run = [_]NotRun{.{ .line = 3, .code = "edit{path=\"a\"}" }};
    try render(&w, .{ .not_run = &not_run, .why = "the run was stopped" });
    try testing.expectEqualStrings(
        "not_run[1]{line,code:raw}:\n  3,edit{path=\"a\"}\nwhy not run: the run was " ++
            "stopped\nnet: no file changed\nverified: none in this run",
        w.buffered(),
    );
    w = .fixed(&buffer);
    try render(&w, .{ .not_run = &not_run, .summary = true, .why = "x", .tree = &.{ 2, 5 } });
    try testing.expectEqualStrings(
        "not run: 1 statement with effects (in the summary above)\nnet: no file changed\ntree: " ++
            "changed by the bash or MCP calls at line 2, 5\nverified: none in this run",
        w.buffered(),
    );
}
