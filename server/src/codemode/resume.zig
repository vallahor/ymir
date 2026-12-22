//! Kept runs. A codemode run that fails where a resume pays is kept with its evaluator: the
//! globals, the main chunk's locals and every value they hold. The stop report names the
//! top-level statements (s1, s2, ...) and ends with a resume line. The next call can be the one
//! statement `resume{run="rN", code=[[...]], replace="s4"}`: the kept script with the code in
//! place of the replaced statements is parsed again, the statements before them keep their
//! state and do not run again, and the run goes on from there. A later effect, a fold,
//! the session's end or KEEP_TTL_MS drop the kept run.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const NodeId = ast_module.NodeId;
const Lexer = @import("../lua/lexer.zig");
const Parser = @import("../lua/parser.zig");
const engine = @import("../lua/engine.zig");
const eval = @import("../lua/eval.zig");
const value = @import("../lua/value.zig");
const Effect = @import("catalog.zig").Effect;
const harness_catalog = @import("../harness/catalog.zig");
const repair = @import("repair.zig");
const Eval = eval.Eval;
const Value = value.Value;

/// A kept failed run goes this long after its stop.
pub const KEEP_TTL_MS: i64 = 10 * 60 * 1000;
/// A kept waiting run stays resumable longer so `continue{run="rN"}` does not race expiry.
pub const WAIT_TTL_MS: i64 = 30 * 60 * 1000;
/// A run whose memory is larger is not kept, and total ring memory stays within this cap.
pub const KEEP_ARENA_MAX: usize = 64 << 20;
/// Maximum number of kept runs retained in the session FIFO ring.
pub const KEEP_RING_MAX: usize = 4;
/// A failed run is kept only when the failed statement and the text after it hold this many
/// bytes: the text a resume does not send again. Waiting runs are always kept.
pub const RESUME_MIN_REST: usize = 1024;
/// The stop report's example holds a statement up to this many bytes.
pub const EXAMPLE_MAX: usize = 600;

pub const RESUME_ALONE = "resume{} is a whole script: send resume{run=\"rN\", code=[[...]]} as " ++
    "the only statement";
pub const RESUME_USAGE = "resume: send resume{run=\"rN\", code=[[...]]} with constant strings " ++
    "(run is optional and defaults to the latest kept run); " ++
    "replace=\"s4\", \"s4-s6\" or \"s4-\" is optional; " ++
    "resume{lines={a,b}, replace=[[...]]} or " ++
    "resume{line=N, before|after|replace=[[...]]} patches the kept script by line; " ++
    "resume{edit=K, lines={a,b}|line=N, replace|before|after=[[...]]} " ++
    "patches edit item K";
pub const CONTINUE_ALONE = "continue{} is a whole script: send continue{run=\"rN\"} as the " ++
    "only statement";
pub const CONTINUE_USAGE = "continue: send continue{run=\"rN\"} with a constant run id string";
/// The head of a resume that did not run: a script error, as for any script.
pub const REFUSED_HEAD = "script error";

/// Why a run is kept: a failed statement needing a fix, or a waiting statement held at threshold.
pub const KeepKind = enum {
    failed,
    waiting,
};

/// Whether a stopped run should stay in the session slot. Waiting runs are always kept regardless
/// of `RESUME_MIN_REST` so even a 1-line wait block resumes via `continue{run="rN"}`.
pub fn should_keep(
    kind: KeepKind,
    rest_bytes: usize,
    arena_bytes: usize,
    guard_over: bool,
) bool {
    if (guard_over or arena_bytes > KEEP_ARENA_MAX) return false;
    return switch (kind) {
        .waiting => true,
        .failed => rest_bytes >= RESUME_MIN_REST,
    };
}

const REPLACE_LINE = "resume: run r{d} kept. If only s{d} (the failed statement) must change: " ++
    "one call resume{{run=\"r{d}\", code=[[...]]}} runs your code in place of s{d}{s}; {s}. " ++
    "Keep the local names s{d} declares.";
const INSERT_LINE = "resume: run r{d} kept (s{d}'s outcome stopped it before s{d}). If a fix " ++
    "lets {s} run unchanged: one call resume{{run=\"r{d}\", code=[[...]]}} runs your code, then " ++
    "{s} with the kept locals; {s}. Repeat s{d} in the code when it checks the fix.";
const PATCH_LINE = "For a long s{d}, lines={{a, b}}, replace=[[...]] or " ++
    "line=N, before|after|replace=[[...]] in place of code patches its text by line number, " ++
    "so s{d} is not sent again.";
const EDIT_PATCH_LINE = "To fix edit {d} directly: resume{{run=\"r{d}\", edit={d}, " ++
    "lines={{a, b}}, replace=[[...]]}} (or line=N, before|after; omit range or text to keep it).";
const ELSE_LINE = "If {s}, send a whole script{s}.";
const END_LINE = "A script that only reads keeps the run; one with effects drops it.";

/// Why no run is kept.
pub const Why = enum {
    none,
    call,
    fold,
    end,
    ttl,
    wait_ttl,
    done,
    stop,
    memory,

    pub fn text(why: Why) []const u8 {
        return switch (why) {
            .none => "no run is kept",
            .call => "a later codemode call with effects dropped it",
            .fold => "a fold dropped it",
            .end => "the session ended",
            .ttl => "10 minutes passed since the stop",
            .wait_ttl => "30 minutes passed since the wait paused",
            .done => "its resume ran to the end",
            .stop => "its resume stopped where it cannot resume",
            .memory => "its memory passed 64 MiB",
        };
    }
};

/// A kept run: its evaluator and the memory of its runs, parses and sources. It lives at one
/// address: the evaluator's allocator points into it.
pub const Kept = struct {
    gpa: Allocator,
    memory: std.heap.ArenaAllocator,
    guard: engine.MemGuard,
    ev: Eval,
    /// The script as it ran last, in `memory`, and its parse.
    tree: Ast = .{},
    /// The streamed parse keeps empty statements in its statement indices.
    top_empty: bool = false,
    /// The main chunk's slots at the stop.
    slots: []const Value = &.{},
    id: u32 = 0,
    /// Why this run is kept: failed statement vs waiting statement held at threshold.
    kind: KeepKind = .failed,
    /// The stop: the statement that failed (or whose outcome stopped the run), and the
    /// statement that did not start after an outcome stop (`insert`), 0-based.
    at: u32 = 0,
    point: u32 = 0,
    insert: bool = false,
    /// When the run stopped, in ms of the awake clock; null: no clock, no TTL.
    stamp_ms: ?i64 = null,
    /// Active auto-rewait controller preserved across `continue{run="rN"}` windows.
    wait_ctrl: ?@import("wait_loop.zig").WaitController = null,

    pub fn create(gpa: Allocator, mem_limit: usize) Allocator.Error!*Kept {
        const k = try gpa.create(Kept);
        k.* = .{ .gpa = gpa, .memory = .init(gpa), .guard = undefined, .ev = undefined };
        k.ev.io = .{};
        k.guard = .{ .inner = k.memory.allocator(), .limit = engine.MEM_BOUND_FACTOR * mem_limit };
        return k;
    }

    pub fn destroy(k: *Kept) void {
        const gpa = k.gpa;
        k.ev.io.core.deinit_files();
        k.memory.deinit();
        gpa.destroy(k);
    }

    /// The source of the run as it ran last.
    pub fn source(k: *const Kept) []const u8 {
        return k.tree.source;
    }

    /// Expiry window for this kept run.
    pub fn ttl_ms(k: *const Kept) i64 {
        return switch (k.kind) {
            .failed => KEEP_TTL_MS,
            .waiting => WAIT_TTL_MS,
        };
    }
};

/// The session's kept runs: up to KEEP_RING_MAX in FIFO order (oldest first, newest last),
/// bounded by KEEP_ARENA_MAX total arena capacity. The agent runs codemode calls one at a time
/// and folds between batches, on one thread: no lock.
pub const Slot = struct {
    /// Most recent kept run (mirrors `ring[count - 1]`), or null when empty.
    kept: ?*Kept = null,
    /// Kept runs in ascending age order: `ring[0]` is oldest, `ring[count - 1]` is newest.
    ring: [KEEP_RING_MAX]?*Kept = @splat(null),
    count: usize = 0,
    /// Why no run is kept, for the next resume that names one.
    why: Why = .none,
    /// The id of the last run kept.
    last_id: u32 = 0,

    pub fn deinit(slot: *Slot) void {
        slot.drop(.end);
    }

    pub fn contains(slot: *const Slot, k: *const Kept) bool {
        for (slot.ring[0..slot.count]) |item| {
            if (item == k) return true;
        }
        return false;
    }

    pub fn find(slot: *const Slot, id: u32) ?*Kept {
        for (slot.ring[0..slot.count]) |item| {
            const k = item orelse continue;
            if (k.id == id) return k;
        }
        return null;
    }

    fn sync_latest(slot: *Slot) void {
        slot.kept = if (slot.count > 0) slot.ring[slot.count - 1] else null;
    }

    fn total_arena_bytes(slot: *const Slot) usize {
        var total: usize = 0;
        for (slot.ring[0..slot.count]) |item| {
            const k = item orelse continue;
            total += k.memory.queryCapacity();
        }
        return total;
    }

    fn remove_at(slot: *Slot, index: usize) *Kept {
        assert(index < slot.count);
        const k = slot.ring[index].?;
        var i = index;
        while (i + 1 < slot.count) : (i += 1) {
            slot.ring[i] = slot.ring[i + 1];
        }
        slot.count -= 1;
        slot.ring[slot.count] = null;
        slot.sync_latest();
        return k;
    }

    fn evict_oldest(slot: *Slot) void {
        assert(slot.count > 0);
        const oldest = slot.remove_at(0);
        oldest.destroy();
    }

    pub fn drop(slot: *Slot, why: Why) void {
        if (slot.count == 0) return;
        for (slot.ring[0..slot.count]) |*item| {
            if (item.*) |k| k.destroy();
            item.* = null;
        }
        slot.count = 0;
        slot.kept = null;
        slot.why = why;
    }

    pub fn on_call(slot: *Slot, effect: Effect) void {
        switch (effect) {
            .read => {},
            .write, .process, .agents => slot.drop(.call),
        }
    }

    pub fn put(slot: *Slot, k: *Kept) void {
        assert(k.id > 0);
        assert(!slot.contains(k));
        const incoming = k.memory.queryCapacity();
        while (slot.count >= KEEP_RING_MAX) {
            slot.evict_oldest();
        }
        while (slot.count > 0 and slot.total_arena_bytes() + incoming > KEEP_ARENA_MAX) {
            slot.evict_oldest();
        }
        // Keep ring ordered by ascending run id so `put_back` of an older run preserves FIFO order.
        var pos = slot.count;
        while (pos > 0 and slot.ring[pos - 1].?.id > k.id) : (pos -= 1) {
            slot.ring[pos] = slot.ring[pos - 1];
        }
        slot.ring[pos] = k;
        slot.count += 1;
        slot.sync_latest();
    }

    /// A taken run whose resume was refused goes back, unless the parses of refused resumes
    /// took its memory over KEEP_ARENA_MAX: then it goes.
    pub fn put_back(slot: *Slot, k: *Kept) void {
        if (k.memory.queryCapacity() > KEEP_ARENA_MAX) {
            k.destroy();
            slot.why = .memory;
            return;
        }
        slot.put(k);
    }

    pub fn next_id(slot: *Slot) u32 {
        slot.last_id += 1;
        return slot.last_id;
    }

    pub const Taken = union(enum) {
        kept: *Kept,
        refused: []const u8,
    };

    /// Removes expired entries at `now_ms`. Returns the expiry reason for `requested_id` if that
    /// entry expired, and updates `slot.why` if expiry empties the ring.
    fn prune_expired(slot: *Slot, now_ms: i64, requested_id: ?u32) ?Why {
        var requested_why: ?Why = null;
        var last_why: ?Why = null;
        var i: usize = 0;
        while (i < slot.count) {
            const k = slot.ring[i].?;
            const expired = if (k.stamp_ms) |stamp| now_ms - stamp > k.ttl_ms() else false;
            if (expired) {
                const why: Why = switch (k.kind) {
                    .failed => .ttl,
                    .waiting => .wait_ttl,
                };
                if (requested_id != null and k.id == requested_id.?) requested_why = why;
                last_why = why;
                const removed = slot.remove_at(i);
                removed.destroy();
            } else {
                i += 1;
            }
        }
        if (slot.count == 0) {
            if (requested_why orelse last_why) |w| slot.why = w;
        }
        return requested_why;
    }

    /// The kept run `id` (or the latest kept run when `id` is null) leaves the ring for its
    /// resume; `now_ms` null: no TTL.
    pub fn take(slot: *Slot, arena: Allocator, id: ?u32, now_ms: ?i64) Allocator.Error!Taken {
        const expired_why = if (now_ms) |now| slot.prune_expired(now, id) else null;
        const target_id = id orelse {
            if (slot.count == 0) return .{ .refused = try no_kept(arena, slot.why) };
            return .{ .kept = slot.remove_at(slot.count - 1) };
        };
        for (slot.ring[0..slot.count], 0..) |item, idx| {
            const k = item orelse continue;
            if (k.id == target_id) return .{ .kept = slot.remove_at(idx) };
        }
        if (slot.count == 0) {
            const why = expired_why orelse slot.why;
            return .{ .refused = try gone(arena, target_id, why.text()) };
        }
        return .{
            .refused = try gone_with_available(
                arena,
                target_id,
                expired_why,
                slot.ring[0..slot.count],
            ),
        };
    }
};

/// The end of each text about a run that is gone: a second send must not repeat its edits.
const GONE_NEXT =
    "edits that ran stay applied: send only the statements that did not run";
fn gone(arena: Allocator, id: u32, why: []const u8) Allocator.Error![]const u8 {
    return arena.print("run r{d} is gone ({s}); " ++ GONE_NEXT, .{ id, why });
}

fn no_kept(arena: Allocator, why: Why) Allocator.Error![]const u8 {
    if (why == .none) return arena.dupe(u8, "no kept run to resume; " ++ GONE_NEXT);
    return arena.print("no kept run to resume ({s}); " ++ GONE_NEXT, .{
        why.text(),
    });
}

fn gone_with_available(
    arena: Allocator,
    id: u32,
    expired_why: ?Why,
    available: []const ?*Kept,
) Allocator.Error![]const u8 {
    assert(available.len > 0);
    var ids: std.Io.Writer.Allocating = .init(arena);
    for (available, 0..) |item, idx| {
        const k = item.?;
        if (idx > 0) ids.writer.writeAll(", ") catch return error.OutOfMemory;
        ids.writer.print("r{d}", .{k.id}) catch return error.OutOfMemory;
    }
    const latest = available[available.len - 1].?;
    const reason = if (expired_why) |w|
        try arena.print(" ({s})", .{w.text()})
    else
        "";
    return switch (latest.kind) {
        .failed => arena.print(
            "run r{d} is gone{s}.\n" ++
                "Next step: available kept runs: {s}; send resume{{run=\"r{d}\", ...}} " ++
                "(or omit run to resume the latest) or the whole script",
            .{ id, reason, ids.written(), latest.id },
        ),
        .waiting => arena.print(
            "run r{d} is gone{s}.\n" ++
                "Next step: available kept runs: {s}; send continue{{run=\"r{d}\"}} " ++
                "or the whole script",
            .{ id, reason, ids.written(), latest.id },
        ),
    };
}
// ---- the call

/// Which global call form triggered resumption.
pub const CallKind = enum {
    resume_call,
    continue_call,
};

/// Positional patch operation for `resume{}`.
pub const PosOp = enum { replace, before, after };

/// How a resumed run executes against the kept script.
pub const ResumeMode = enum {
    /// Replace statements with `code`.
    replace,
    /// Patch kept script text by 1-based line numbers (`lines`/`line` + `replace|before|after`).
    patch,
    /// Patch the K-th edit item of the failed edit call directly by position.
    patch_edit,
    /// Re-execute the kept waiting statement verbatim with preserved locals.
    continue_wait,
};

pub const Args = struct {
    /// Kept run id (`rN`), or null when `run` is omitted to default to the latest kept run.
    id: ?u32 = null,
    mode: ResumeMode = .replace,
    call: CallKind = .resume_call,
    code: []const u8 = "",
    /// Statement range ("s4", "s4-s6", "s4-") when mode == .replace.
    replace: []const u8 = "",
    /// 1-based edit item index when mode == .patch_edit.
    edit_index: u32 = 0,
    /// Positional line range when mode == .patch or .patch_edit.
    has_pos_range: bool = false,
    /// True when `lines={a, b}` was given; false when `line=N` (and optional `last=M`) was given.
    pos_is_lines: bool = false,
    pos_first: u32 = 0,
    pos_last: u32 = 0,
    pos_first_tag: ?[2]u8 = null,
    pos_last_tag: ?[2]u8 = null,
    /// Positional operation (`replace`, `before`, `after`) when mode == .patch or .patch_edit.
    pos_op: ?PosOp = null,
    pos_text: []const u8 = "",
};

pub const Form = union(enum) {
    /// Not a resume or continue: the script runs whole.
    other,
    /// The arguments are wrong (RESUME_USAGE / CONTINUE_USAGE).
    usage,
    /// resume or continue inside a longer script (RESUME_ALONE / CONTINUE_ALONE).
    alone,
    args: Args,
};

/// Parsed arguments of a bare `continue{run="rN"}` call.
pub const ContinueSpec = struct {
    id: u32,

    pub fn to_args(spec: ContinueSpec) Args {
        return .{ .id = spec.id, .mode = .continue_wait, .call = .continue_call };
    }
};

pub const ContinueForm = union(enum) {
    /// Not a continue call.
    other,
    /// Invalid arguments (CONTINUE_USAGE).
    usage,
    /// continue inside a longer script (CONTINUE_ALONE).
    alone,
    spec: ContinueSpec,
};

fn unwrap_call_prefix(code: []const u8) []const u8 {
    var s = std.mem.trimStart(u8, code, " \t\r\n");
    if (std.mem.startsWith(u8, s, "return")) {
        const rest = s["return".len..];
        if (rest.len > 0 and switch (rest[0]) {
            ' ', '\t', '\n', '\r', '(' => true,
            else => false,
        }) {
            s = std.mem.trimStart(u8, rest, " \t\r\n");
        }
    }
    for ([_][]const u8{ "text", "print" }) |wrapper| {
        if (std.mem.startsWith(u8, s, wrapper)) {
            const after = std.mem.trimStart(u8, s[wrapper.len..], " \t\r\n");
            if (after.len > 0 and after[0] == '(') {
                s = std.mem.trimStart(u8, after[1..], " \t\r\n");
                break;
            }
        }
    }
    return s;
}

fn starts_with_call(code: []const u8, name: []const u8) bool {
    const text = unwrap_call_prefix(code);
    if (!std.mem.startsWith(u8, text, name) or text.len == name.len) return false;
    return switch (text[name.len]) {
        '{', '(', ' ', '\t', '\n', '\r' => true,
        else => false,
    };
}
/// A script that starts with `continue{...}`: its arguments stream to the end before running.
pub fn is_continue(code: []const u8) bool {
    return starts_with_call(code, "continue");
}

/// A script that starts with `resume{...}` or `continue{...}`: its arguments stream to the end
/// before any statement runs (stream.zig).
pub fn is_resume(code: []const u8) bool {
    return starts_with_call(code, "resume") or starts_with_call(code, "continue");
}

const CALLS = std.StaticStringMap(CallKind).initComptime(.{
    .{ "resume", .resume_call },
    .{ "continue", .continue_call },
});

const Field = enum { run, code, replace, edit, lines, line, last, before, after };
const FIELDS = std.StaticStringMap(Field).initComptime(.{
    .{ "run", .run },
    .{ "code", .code },
    .{ "replace", .replace },
    .{ "edit", .edit },
    .{ "lines", .lines },
    .{ "line", .line },
    .{ "last", .last },
    .{ "before", .before },
    .{ "after", .after },
});

const SingleCall = struct {
    node: NodeId,
    kind: CallKind,
};

/// Parses a bare `continue{run="rN"}` script. Returns `.other` for scripts that do not reference
/// the global `continue`, `.alone` if mixed with other statements, and `.usage` on bad arguments.
pub fn parse_continue(
    gpa: Allocator,
    arena: Allocator,
    code: []const u8,
) Allocator.Error!ContinueForm {
    if (std.mem.find(u8, code, "continue") == null) return .other;
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    if (!try parser.parse(code, .{})) return .other;
    const tree = &parser.ast;
    if (!has_global(tree, .continue_call)) return .other;
    const single = only_call(tree) orelse return .alone;
    if (single.kind != .continue_call) return .alone;
    return switch (try args_of(arena, tree, single.node, .continue_call)) {
        .args => |args| .{ .spec = .{ .id = args.id.? } },
        .usage => .usage,
        .alone => .alone,
        .other => .other,
    };
}

/// What a script is: the one statement `resume{...}` or `continue{run="rN"}` with constant
/// strings, another use of the global resume/continue, or another script. Texts live in `arena`.
pub fn form(gpa: Allocator, arena: Allocator, code: []const u8) Allocator.Error!Form {
    if (std.mem.find(u8, code, "resume") == null and
        std.mem.find(u8, code, "continue") == null) return .other;
    var parser: Parser = undefined;
    parser.init(gpa);
    defer parser.deinit();
    if (!try parser.parse(code, .{})) return .other;
    const tree = &parser.ast;
    if (!has_any_control_global(tree)) return .other;
    const single = only_call(tree) orelse return .alone;
    return args_of(arena, tree, single.node, single.kind);
}

fn has_global(tree: *const Ast, target: CallKind) bool {
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, id| {
        if (kind != .global) continue;
        const name = tree.get(@intCast(id), .name);
        if (name == 0) continue;
        if (CALLS.get(tree.name_text(name)) == target) return true;
    }
    return false;
}

fn has_any_control_global(tree: *const Ast) bool {
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, id| {
        if (kind != .global) continue;
        const name = tree.get(@intCast(id), .name);
        if (name == 0) continue;
        if (CALLS.get(tree.name_text(name)) != null) return true;
    }
    return false;
}

/// The call node of a chunk that is one call of global `resume` or `continue`; null otherwise.
/// The one statement may hand the result on: `return resume{...}` and `text(resume{...})` are the
/// same request as the bare call, so both forms resolve to the inner call.
fn only_call(tree: *const Ast) ?SingleCall {
    const kinds = tree.nodes.items(.kind);
    const statements = tree.span_ids(tree.get(tree.body, .list));
    if (statements.len != 1) return null;
    const statement = statements[0];
    const outer: NodeId = switch (kinds[statement]) {
        .call_stmt => tree.get(statement, .a),
        .return_stmt => blk: {
            const values = tree.span_ids(tree.get(statement, .list));
            if (values.len != 1) return null;
            break :blk values[0];
        },
        else => return null,
    };
    if (control_call(tree, outer)) |single| return single;
    if (kinds[statement] != .call_stmt) return null;
    if (!is_printer_call(tree, outer)) return null;
    const wrapped = tree.span_ids(tree.get(outer, .list));
    if (wrapped.len != 1) return null;
    return control_call(tree, wrapped[0]);
}

/// `node` as a call of global `resume` or `continue`; null for any other expression.
fn control_call(tree: *const Ast, node: NodeId) ?SingleCall {
    const kinds = tree.nodes.items(.kind);
    if (kinds[node] != .call) return null;
    const callee = tree.get(node, .a);
    if (kinds[callee] != .global) return null;
    const call_kind = CALLS.get(tree.name_text(tree.get(callee, .name))) orelse return null;
    return .{ .node = node, .kind = call_kind };
}

/// The globals that only show their one argument, so a control call inside one is the request.
const Printer = enum { text };

fn is_printer_call(tree: *const Ast, node: NodeId) bool {
    const kinds = tree.nodes.items(.kind);
    if (kinds[node] != .call) return false;
    const callee = tree.get(node, .a);
    if (kinds[callee] != .global) return false;
    return std.meta.stringToEnum(Printer, tree.name_text(tree.get(callee, .name))) != null;
}

fn parse_run_id(run: []const u8) ?u32 {
    if (run.len < 2 or run[0] != 'r') return null;
    const id = std.fmt.parseInt(u32, run[1..], 10) catch return null;
    if (id == 0) return null;
    return id;
}

const LineRef = struct {
    line: u32,
    tag: ?[2]u8 = null,
};

fn parse_pos_u32(tree: *const Ast, item: NodeId) ?u32 {
    return switch (tree.nodes.items(.kind)[item]) {
        .int => blk: {
            const iv: i64 = @bitCast(tree.get(item, .v));
            if (iv < 1 or iv > std.math.maxInt(u32)) break :blk null;
            break :blk @intCast(iv);
        },
        .string => blk: {
            const raw = std.mem.trim(u8, tree.str_text(@intCast(tree.get(item, .v))), " \t\r\n");
            const v = std.fmt.parseInt(u32, raw, 10) catch break :blk null;
            if (v == 0) break :blk null;
            break :blk v;
        },
        else => null,
    };
}

fn parse_line_ref(tree: *const Ast, item: NodeId) ?LineRef {
    return switch (tree.nodes.items(.kind)[item]) {
        .int => blk: {
            const iv: i64 = @bitCast(tree.get(item, .v));
            if (iv < 1 or iv > std.math.maxInt(u32)) break :blk null;
            break :blk .{ .line = @intCast(iv), .tag = null };
        },
        .string => blk: {
            const raw = std.mem.trim(u8, tree.str_text(@intCast(tree.get(item, .v))), " \t\r\n");
            if (std.mem.findAny(u8, raw, "#:")) |sep| {
                const digits = raw[0..sep];
                const tag_s = raw[sep + 1 ..];
                if (digits.len == 0) break :blk null;
                const v = std.fmt.parseInt(u32, digits, 10) catch break :blk null;
                if (v == 0) break :blk null;
                if (tag_s.len != 2 or !std.ascii.isHex(tag_s[0]) or !std.ascii.isHex(tag_s[1])) {
                    break :blk null;
                }
                break :blk .{
                    .line = v,
                    .tag = .{ std.ascii.toLower(tag_s[0]), std.ascii.toLower(tag_s[1]) },
                };
            }
            const v = std.fmt.parseInt(u32, raw, 10) catch break :blk null;
            if (v == 0) break :blk null;
            break :blk .{ .line = v, .tag = null };
        },
        else => null,
    };
}

fn parse_lines_pair(tree: *const Ast, tbl: NodeId) ?[2]LineRef {
    if (tree.nodes.items(.kind)[tbl] != .table) return null;
    const values = tree.span_ids(tree.get(tbl, .list));
    const keys = tree.span_ids(tree.get(tbl, .list2));
    if (values.len != 2 or keys.len != 2) return null;
    if (keys[0] != 0 or keys[1] != 0) return null;
    const a = parse_line_ref(tree, values[0]) orelse return null;
    const b = parse_line_ref(tree, values[1]) orelse return null;
    if (b.line < a.line) return null;
    return .{ a, b };
}
fn args_of(
    arena: Allocator,
    tree: *const Ast,
    call: NodeId,
    call_kind: CallKind,
) Allocator.Error!Form {
    const nodes = tree.nodes.slice();
    const kinds = nodes.items(.kind);
    const list = tree.span_ids(tree.get(call, .list));
    if (list.len != 1 or kinds[list[0]] != .table) return .usage;
    const table = list[0];
    const values = tree.span_ids(tree.get(table, .list));
    const keys = tree.span_ids(tree.get(table, .list2));
    if (keys.len != values.len) return .usage;
    var run: []const u8 = "";
    var has_run = false;
    var args: Args = .{ .id = null, .call = call_kind };
    var has_code = false;
    var has_edit = false;
    var has_lines = false;
    var has_line = false;
    var has_last = false;
    var line_ref: LineRef = .{ .line = 0 };
    var last_ref: LineRef = .{ .line = 0 };
    var lines_pair: [2]LineRef = .{ .{ .line = 0 }, .{ .line = 0 } };
    var has_replace = false;
    var replace_text: []const u8 = "";
    var has_before = false;
    var before_text: []const u8 = "";
    var has_after = false;
    var after_text: []const u8 = "";
    for (keys, values) |key, item| {
        if (key == 0 or kinds[key] != .string) return .usage;
        const field = FIELDS.get(tree.str_text(@intCast(tree.get(key, .v)))) orelse return .usage;
        switch (field) {
            .edit => {
                args.edit_index = parse_pos_u32(tree, item) orelse return .usage;
                has_edit = true;
            },
            .lines => {
                lines_pair = parse_lines_pair(tree, item) orelse return .usage;
                has_lines = true;
            },
            .line => {
                line_ref = parse_line_ref(tree, item) orelse return .usage;
                has_line = true;
            },
            .last => {
                last_ref = parse_line_ref(tree, item) orelse return .usage;
                has_last = true;
            },
            .run, .code, .replace, .before, .after => {
                if (kinds[item] != .string) return .usage;
                const text = try arena.dupe(u8, tree.str_text(@intCast(tree.get(item, .v))));
                switch (field) {
                    .run => {
                        run = text;
                        has_run = true;
                    },
                    .code => {
                        args.code = text;
                        has_code = true;
                    },
                    .replace => {
                        replace_text = text;
                        has_replace = true;
                    },
                    .before => {
                        before_text = text;
                        has_before = true;
                    },
                    .after => {
                        after_text = text;
                        has_after = true;
                    },
                    else => unreachable,
                }
            },
        }
    }
    if (has_run) {
        args.id = parse_run_id(run) orelse return .usage;
    }
    switch (call_kind) {
        .continue_call => {
            if (!has_run or has_code or has_edit or has_lines or has_line or has_last or
                has_replace or has_before or has_after)
            {
                return .usage;
            }
            args.mode = .continue_wait;
            return .{ .args = args };
        },
        .resume_call => {
            if (has_lines and (has_line or has_last)) return .usage;
            if (has_last and (!has_line or last_ref.line < line_ref.line)) return .usage;
            const has_pos_range = has_lines or has_line;
            if (has_lines) {
                args.has_pos_range = true;
                args.pos_is_lines = true;
                args.pos_first = lines_pair[0].line;
                args.pos_last = lines_pair[1].line;
                args.pos_first_tag = lines_pair[0].tag;
                args.pos_last_tag = lines_pair[1].tag;
            } else if (has_line) {
                args.has_pos_range = true;
                args.pos_is_lines = false;
                args.pos_first = line_ref.line;
                args.pos_last = if (has_last) last_ref.line else line_ref.line;
                args.pos_first_tag = line_ref.tag;
                args.pos_last_tag = if (has_last) last_ref.tag else line_ref.tag;
            }
            const op_count: u8 = @as(u8, @intFromBool(has_replace)) +
                @as(u8, @intFromBool(has_before)) +
                @as(u8, @intFromBool(has_after));

            if (has_edit) {
                if (has_code or op_count > 1) return .usage;
                if (!has_pos_range and op_count == 0) return .usage;
                if (has_before and before_text.len == 0) return .usage;
                if (has_after and after_text.len == 0) return .usage;
                if (has_replace) {
                    args.pos_op = .replace;
                    args.pos_text = replace_text;
                } else if (has_before) {
                    args.pos_op = .before;
                    args.pos_text = before_text;
                } else if (has_after) {
                    args.pos_op = .after;
                    args.pos_text = after_text;
                }
                args.mode = .patch_edit;
                return .{ .args = args };
            }
            if (has_pos_range or has_before or has_after) {
                if (has_code or !has_pos_range or op_count != 1) return .usage;
                if (has_before and before_text.len == 0) return .usage;
                if (has_after and after_text.len == 0) return .usage;
                if (has_replace) {
                    args.pos_op = .replace;
                    args.pos_text = replace_text;
                } else if (has_before) {
                    args.pos_op = .before;
                    args.pos_text = before_text;
                } else {
                    args.pos_op = .after;
                    args.pos_text = after_text;
                }
                args.mode = .patch;
                return .{ .args = args };
            }
            if (!has_code) {
                if (!has_run or has_replace) return .usage;
                args.mode = .continue_wait;
                return .{ .args = args };
            }
            if (has_replace) args.replace = replace_text;
            args.mode = .replace;
            return .{ .args = args };
        },
    }
}

/// The statements `replace` names over `n`: [a, b), 0-based. "sA", "sA-sB" or "sA-" (through
/// the last); null: not such a range, or out of 1..n.
pub fn range(text: []const u8, n: u32) ?[2]u32 {
    const dash = std.mem.findScalar(u8, text, '-');
    const low = if (dash) |i| text[0..i] else text;
    const high = if (dash) |i| text[i + 1 ..] else text;
    const x = statement_number(low) orelse return null;
    const y = if (high.len == 0) n else statement_number(high) orelse return null;
    if (x < 1 or y < x or y > n) return null;
    return .{ x - 1, y };
}

fn statement_number(text: []const u8) ?u32 {
    if (text.len < 2 or text[0] != 's') return null;
    return std.fmt.parseInt(u32, text[1..], 10) catch null;
}

/// A resume whose script parses as the kept one up to the statement it starts from.
pub const Ready = struct {
    /// The new script, in the caller's arena.
    source: []const u8,
    /// The first statement that runs, 0-based.
    from: u32,
    /// The variables the statements before `from` declare: ids 1..boundary.
    boundary: u32,
};

pub const Prepared = union(enum) {
    ready: Ready,
    refused: []const u8,
};

/// The new script of a resume, in `memory`, parsed into `parser` (the caller's), and checked
/// against the kept parse: the statements before the start and their locals. The texts of a
/// refusal live in `arena`.
pub fn prepare(
    gpa: Allocator,
    arena: Allocator,
    memory: Allocator,
    k: *const Kept,
    args: Args,
    parser: *Parser,
) Allocator.Error!Prepared {
    const old = k.source();
    const spans = k.tree.top_spans.items;
    const n: u32 = @intCast(spans.len);
    assert(k.at < n);
    assert(k.point < n);
    var from: u32 = k.point;
    var source: []const u8 = "";
    if (args.mode == .continue_wait) {
        if (k.kind != .waiting) {
            return switch (args.call) {
                .resume_call => .{ .refused = RESUME_USAGE },
                .continue_call => .{
                    .refused = try arena.print(
                        "continue: run r{d} is a failed run, not a waiting run; send " ++
                            "resume{{run=\"r{d}\", code=[[...]]}} or " ++
                            "lines={{a, b}}, replace=[[...]]",
                        .{ k.id, k.id },
                    ),
                },
            };
        }
        // Re-execute the kept waiting statement verbatim with preserved locals; `old` already
        // lives in `memory`.
        source = old;
    } else {
        var a: u32 = k.point;
        var b: u32 = if (k.insert) k.point else k.point + 1;
        if (args.replace.len > 0) {
            const r = range(args.replace, n) orelse return .{
                .refused = try arena.print(
                    "resume: replace=\"{s}\" is not one of s1-s{d} (\"s4\", \"s4-s6\", " ++
                        "\"s4-\"); run r{d} is kept: send replace=\"s{d}\" or leave it out",
                    .{ args.replace, n, k.id, k.point + 1 },
                ),
            };
            a = r[0];
            b = r[1];
        }
        from = @min(a, k.point);
        if (args.mode == .patch_edit) {
            from = k.point;
            switch (try patch_edit_source(arena, memory, old, spans[k.point], k.id, args)) {
                .source => |s| source = s,
                .refused => |why| return .{ .refused = why },
            }
        } else if (args.mode == .patch) {
            from = k.point;
            switch (try patch_lines_source(
                arena,
                memory,
                old,
                spans[k.point],
                k.point,
                k.id,
                args,
            )) {
                .source => |s| source = s,
                .refused => |why| return .{ .refused = why },
            }
        } else {
            const pre = if (a < n) spans[a].start else old.len;
            const post = if (b < n) spans[b].start else old.len;
            source = try std.mem.concat(
                memory,
                u8,
                &.{ old[0..pre], args.code, "\n", old[post..] },
            );
        }
    }
    if (args.mode != .continue_wait) source = try repair.escapes(memory, source);
    if (source.len > ast_module.SOURCE_MAX) return .{
        .refused = try arena.print(
            "resume: the script is over 1 MiB; run r{d} is kept: send shorter code",
            .{k.id},
        ),
    };
    if (!try parser.parse(source, .{ .top_empty = k.top_empty })) {
        const message = parser.err().message;
        return .{
            .refused = try arena.print(
                "resume: the code does not parse: {s}; run r{d} is kept: send the code again",
                .{ if (message.len > 0) message else "a syntax error", k.id },
            ),
        };
    }
    if (parser.ast.nodes.len > ast_module.NODES_MAX) return .{
        .refused = try arena.print(
            "resume: the script is over {d} syntax nodes; run r{d} is kept: send shorter code",
            .{ ast_module.NODES_MAX, k.id },
        ),
    };
    // The variables the statements before the start declare: the parse of those statements
    // alone has them all, in the same order.
    var prefix: Parser = undefined;
    prefix.init(gpa);
    defer prefix.deinit();
    const before = if (from < n) spans[from].start else old.len;
    var what: ?[]const u8 = null;
    var boundary: u32 = 0;
    if (try prefix.parse(source[0..before], .{})) {
        boundary = @intCast(prefix.ast.vars.items.len);
        what = try drift(arena, &k.tree, &parser.ast, from, boundary);
    } else what = "a statement before it";
    if (what) |text| return .{
        .refused = try arena.print(
            "resume: the code changes how {s} parses; run r{d} is kept: send code that starts " ++
                "and ends with whole statements",
            .{ text, k.id },
        ),
    };
    return .{ .ready = .{ .source = source, .from = from, .boundary = boundary } };
}

/// What the new parse does not see as the old one did before statement `from`: a statement or
/// a local of the main chunk; null: all the same.
pub fn drift(
    arena: Allocator,
    old: *const Ast,
    new: *const Ast,
    from: u32,
    boundary: u32,
) Allocator.Error!?[]const u8 {
    const old_spans = old.top_spans.items;
    const new_spans = new.top_spans.items;
    assert(from <= old_spans.len);
    if (new_spans.len < from) return "a statement before it";
    for (old_spans[0..from], new_spans[0..from], 1..) |o, n, i| {
        if (o.start != n.start or o.end != n.end) return try arena.print("s{d}", .{i});
    }
    if (boundary > old.vars.items.len or boundary > new.vars.items.len) return "a statement " ++
        "before it";
    for (1..boundary) |v| {
        const o = old.vars.items[v];
        const n = new.vars.items[v];
        const old_main = o.proto == old.main;
        if (old_main != (n.proto == new.main) or o.slot != n.slot or !std.mem.eql(
            u8,
            old.names.items[o.name].text,
            new.names.items[n.name].text,
        )) {
            return try arena.print("the local {s}", .{old.names.items[o.name].text});
        }
    }
    return null;
}

/// The first slots of the resumed main chunk: the kept values of the main chunk's locals that
/// the statements before the start declared (ids 1..boundary). A local that only one of the
/// two parses captures moves into a cell or out of it; one both capture keeps its cell, which
/// the kept functions share.
pub fn first_slots(
    ev: *Eval,
    old: *const Ast,
    new: *const Ast,
    boundary: u32,
    kept: []const Value,
) Allocator.Error![]const Value {
    const nslots: u32 = @intCast(new.protos.items[new.main].nslots);
    const slots = try ev.arena.alloc(Value, nslots);
    @memset(slots, value.NIL);
    assert(boundary <= old.vars.items.len);
    assert(boundary <= new.vars.items.len);
    for (1..boundary) |v| {
        const o = old.vars.items[v];
        const n = new.vars.items[v];
        if (o.proto != old.main or o.slot < 0) continue;
        const s: u32 = @intCast(o.slot);
        if (s >= kept.len or s >= slots.len) continue;
        const held = kept[s];
        if (o.flags.captured == n.flags.captured) {
            slots[s] = held;
        } else if (o.flags.captured) {
            slots[s] = ev.o.cells.items[@backingInt(held.u.cell)];
        } else {
            // A new cell, as eval.new_cell makes it.
            const cell: value.CellId = @fromBackingInt(@as(u32, @intCast(ev.o.cells.items.len)));
            try ev.o.cells.append(ev.arena, held);
            slots[s] = .{ .kind = .nil, .u = .{ .cell = cell } };
        }
    }
    return slots;
}

// ---- the stop report

/// Where a kept run stopped, for its report.
pub const Stop = struct {
    id: u32,
    at: u32,
    point: u32,
    insert: bool,
    kind: KeepKind = .failed,
    /// 1-based failed edit item index when the failed statement was an edit{} call.
    failed_edit: ?u32 = null,
};

/// The resume line of a kept run, with an example call.
pub fn stop_text(arena: Allocator, tree: *const Ast, stop: Stop) Allocator.Error![]const u8 {
    const spans = tree.top_spans.items;
    const n: u32 = @intCast(spans.len);
    assert(stop.point < n);
    assert(stop.at <= stop.point);
    var w: std.ArrayList(u8) = .empty;
    const id = stop.id;
    const done = try done_text(arena, stop.point);
    if (stop.kind == .waiting) {
        const a = stop.point + 1;
        const then = if (a < n) try arena.print(
            ", then {s} with the kept locals",
            .{try span_text(arena, a + 1, n)},
        ) else "";
        try w.print(
            arena,
            "continue: run r{d} kept at waiting statement s{d}. Send continue{{run=\"r{d}\"}} " ++
                "to re-run s{d} verbatim{s}; {s}. {s}",
            .{ id, a, id, a, then, done, END_LINE },
        );
        return w.items;
    }
    const before = if (stop.point == 0) "" else try arena.print(
        " that does not repeat {s}",
        .{try span_text(arena, 1, stop.point)},
    );
    const at_text = std.mem.trim(
        u8,
        tree.source[spans[stop.at].start..spans[stop.at].end],
        " \t\r\n",
    );
    if (stop.insert) {
        const rest = try span_text(arena, stop.point + 1, n);
        try w.print(
            arena,
            INSERT_LINE,
            .{ id, stop.at + 1, stop.point + 1, rest, id, rest, done, stop.at + 1 },
        );
        try w.append(arena, ' ');
        try w.print(arena, ELSE_LINE, .{ try arena.print("{s} must change", .{rest}), before });
        try w.print(arena, " {s}", .{END_LINE});
        if (at_text.len <= EXAMPLE_MAX) {
            const equals = try level(arena, at_text);
            try w.print(
                arena,
                "\nresume{{run=\"r{d}\", code=[{s}[{s}]{s}]}}",
                .{ id, equals, at_text, equals },
            );
        }
    } else {
        const a = stop.point + 1;
        const then = if (a < n) try arena.print(
            ", then {s} with the kept locals",
            .{try span_text(arena, a + 1, n)},
        ) else ", then the run ends";
        try w.print(arena, REPLACE_LINE, .{ id, a, id, a, then, done, a });
        try w.append(arena, ' ');
        const stmt_lines = line_range_of_span(tree.source, spans[stop.point]);
        if (stop.failed_edit) |edit_k| {
            try w.print(arena, EDIT_PATCH_LINE, .{ edit_k, id, edit_k });
            try w.append(arena, ' ');
            try w.print(arena, ELSE_LINE, .{ "the fix is elsewhere", before });
            try w.print(arena, " {s}", .{END_LINE});
            try write_numbered_snippet(arena, &w, tree.source, a, stmt_lines);
            try w.print(
                arena,
                "\nreturn resume{{run=\"r{d}\", edit={d}, lines={{\"a#tag\", \"b#tag\"}}, " ++
                    "replace=[=e[<fixed text>]=e]}}",
                .{ id, edit_k },
            );
        } else {
            try w.print(arena, PATCH_LINE, .{ a, a });
            try w.append(arena, ' ');
            try w.print(arena, ELSE_LINE, .{ "the fix is elsewhere", before });
            try w.print(arena, " {s}", .{END_LINE});
            try write_numbered_snippet(arena, &w, tree.source, a, stmt_lines);
            try w.print(
                arena,
                "\nreturn resume{{run=\"r{d}\", lines={{{d}, {d}}}, replace=[=e[<its fix>]=e]}}",
                .{ id, stmt_lines[0], stmt_lines[1] },
            );
        }
    }
    return w.items;
}

/// "sA" or "sA-sB", 1-based.
fn span_text(arena: Allocator, a: u32, b: u32) Allocator.Error![]const u8 {
    assert(a <= b);
    if (a == b) return arena.print("s{d}", .{a});
    return arena.print("s{d}-s{d}", .{ a, b });
}

/// The statements before the k-th that ran.
fn done_text(arena: Allocator, k: u32) Allocator.Error![]const u8 {
    return switch (k) {
        0 => "no statement before it ran",
        1 => "s1 does not run again and its effects stay",
        else => arena.print("s1-s{d} do not run again and their effects stay", .{k}),
    };
}

/// The `=` of a long bracket that holds `text`.
fn level(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var equals: std.ArrayList(u8) = .empty;
    // Each pass adds one `=`: bounded by the length of the text.
    while (equals.items.len <= text.len) : (try equals.append(arena, '=')) {
        const closer = try std.mem.concat(arena, u8, &.{ "]", equals.items, "]" });
        const end = try std.mem.concat(arena, u8, &.{ "]", equals.items });
        if (std.mem.find(u8, text, closer) == null and !std.mem.endsWith(u8, text, end)) break;
    }
    return equals.items;
}

/// Formats `text` as a Lua string literal that decodes to the exact bytes without bracket clashes.
fn format_lua_literal(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const needs_quoted = std.mem.findAny(u8, text, "\r\x00") != null;
    if (!needs_quoted) {
        const eq = try level(arena, text);
        const lead = if (text.len > 0 and text[0] == '\n') "\n" else "";
        return arena.print("[{s}[{s}{s}]{s}]", .{ eq, lead, text, eq });
    }
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (text) |c| {
        switch (c) {
            '\\' => try out.appendSlice(arena, "\\\\"),
            '"' => try out.appendSlice(arena, "\\\""),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            0 => try out.appendSlice(arena, "\\000"),
            else => try out.append(arena, c),
        }
    }
    try out.append(arena, '"');
    return out.items;
}

const EditPatchResult = union(enum) {
    source: []const u8,
    refused: []const u8,
};

const ByteSpan = struct { start: usize, end: usize };

fn find_matching_brace(tokens: []const Lexer.Token, open_idx: usize) ?usize {
    assert(tokens[open_idx].kind == Lexer.ch('{'));
    var depth: u32 = 0;
    var i = open_idx;
    while (i < tokens.len) : (i += 1) {
        if (tokens[i].kind == Lexer.ch('{')) {
            depth += 1;
        } else if (tokens[i].kind == Lexer.ch('}')) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn find_edit_table(
    src: []const u8,
    tokens: []const Lexer.Token,
) ?struct { open: usize, close: usize } {
    var i: usize = 0;
    while (i < tokens.len) : (i += 1) {
        if (tokens[i].kind != .name) continue;
        if (harness_catalog.kind_of(src[tokens[i].start..tokens[i].end]) != .edit) continue;
        if (i > 0) {
            const prev = tokens[i - 1].kind;
            if (prev == Lexer.ch('.') or prev == Lexer.ch(':')) continue;
        }
        var open: ?usize = null;
        if (i + 1 < tokens.len and tokens[i + 1].kind == Lexer.ch('{')) {
            open = i + 1;
        } else if (i + 2 < tokens.len and tokens[i + 1].kind == Lexer.ch('(') and
            tokens[i + 2].kind == Lexer.ch('{'))
        {
            open = i + 2;
        }
        if (open) |op| {
            const cl = find_matching_brace(tokens, op) orelse return null;
            return .{ .open = op, .close = cl };
        }
    }
    return null;
}

fn find_table_field_entry_tokens(
    src: []const u8,
    tokens: []const Lexer.Token,
    open: usize,
    close: usize,
    field_name: []const u8,
) ?struct { key: usize, first: usize, last: usize } {
    var depth: u32 = 0;
    var i = open + 1;
    while (i < close) : (i += 1) {
        const k = tokens[i].kind;
        if (k == Lexer.ch('{') or k == Lexer.ch('(') or k == Lexer.ch('[')) {
            depth += 1;
            continue;
        }
        if (k == Lexer.ch('}') or k == Lexer.ch(')') or k == Lexer.ch(']')) {
            depth -|= 1;
            continue;
        }
        if (depth != 0) continue;
        if (k == .name and std.mem.eql(u8, src[tokens[i].start..tokens[i].end], field_name) and
            i + 2 < close and tokens[i + 1].kind == Lexer.ch('='))
        {
            const val_first = i + 2;
            var j = val_first;
            var vdepth: u32 = 0;
            while (j < close) : (j += 1) {
                const tk = tokens[j].kind;
                if (tk == Lexer.ch('{') or tk == Lexer.ch('(') or tk == Lexer.ch('[')) {
                    vdepth += 1;
                } else if (tk == Lexer.ch('}') or tk == Lexer.ch(')') or tk == Lexer.ch(']')) {
                    if (vdepth == 0) break;
                    vdepth -= 1;
                } else if (vdepth == 0 and (tk == Lexer.ch(',') or tk == Lexer.ch(';'))) {
                    break;
                }
            }
            if (j > val_first) return .{ .key = i, .first = val_first, .last = j - 1 };
            return null;
        }
    }
    return null;
}

fn find_table_field_value_tokens(
    src: []const u8,
    tokens: []const Lexer.Token,
    open: usize,
    close: usize,
    field_name: []const u8,
) ?struct { first: usize, last: usize } {
    var depth: u32 = 0;
    var i = open + 1;
    while (i < close) : (i += 1) {
        const k = tokens[i].kind;
        if (k == Lexer.ch('{') or k == Lexer.ch('(') or k == Lexer.ch('[')) {
            depth += 1;
            continue;
        }
        if (k == Lexer.ch('}') or k == Lexer.ch(')') or k == Lexer.ch(']')) {
            depth -|= 1;
            continue;
        }
        if (depth != 0) continue;
        if (k == .name and std.mem.eql(u8, src[tokens[i].start..tokens[i].end], field_name) and
            i + 2 < close and tokens[i + 1].kind == Lexer.ch('='))
        {
            const val_first = i + 2;
            var j = val_first;
            var vdepth: u32 = 0;
            while (j < close) : (j += 1) {
                const tk = tokens[j].kind;
                if (tk == Lexer.ch('{') or tk == Lexer.ch('(') or tk == Lexer.ch('[')) {
                    vdepth += 1;
                } else if (tk == Lexer.ch('}') or tk == Lexer.ch(')') or tk == Lexer.ch(']')) {
                    if (vdepth == 0) break;
                    vdepth -= 1;
                } else if (vdepth == 0 and (tk == Lexer.ch(',') or tk == Lexer.ch(';'))) {
                    break;
                }
            }
            if (j > val_first) return .{ .first = val_first, .last = j - 1 };
            return null;
        }
    }
    return null;
}

fn tokenize_stmt(arena: Allocator, stmt_src: []const u8) Allocator.Error!?[]const Lexer.Token {
    var tmp_ast: Ast = .{ .source = stmt_src };
    tmp_ast.name_table = try arena.alloc(u32, 64);
    @memset(tmp_ast.name_table, 0);
    try tmp_ast.names.append(arena, .{ .text = "", .hash = 0 });
    try tmp_ast.strs.append(arena, .{ .offset = 0, .len = 0, .decoded = false });
    var lx: Lexer = undefined;
    lx.init(stmt_src, &tmp_ast, arena, "");
    var tokens: std.ArrayList(Lexer.Token) = .empty;
    while (true) {
        const tok = lx.scan() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => return null,
        };
        if (tok.kind == .eos) break;
        try tokens.append(arena, tok);
    }
    return tokens.items;
}

/// Extracts the 1-based failed edit item index from an edit tool error and its statement source.
pub fn failed_edit_index(
    arena: Allocator,
    failed_tool: []const u8,
    err_text: []const u8,
    stmt_src: []const u8,
) Allocator.Error!?u32 {
    const is_edit_tool = harness_catalog.kind_of(failed_tool) == .edit;
    if (!is_edit_tool and failed_tool.len > 0) return null;
    const tokens = (try tokenize_stmt(arena, stmt_src)) orelse return null;
    const edit_tbl = find_edit_table(stmt_src, tokens) orelse return null;

    var stripped = err_text;
    const lua_loc = "[string \"codemode\"]:";
    if (std.mem.startsWith(u8, stripped, lua_loc)) {
        if (std.mem.find(u8, stripped[lua_loc.len..], ": ")) |sep| {
            stripped = stripped[lua_loc.len + sep + 2 ..];
        }
    }
    const prefix = "invalid edit arguments: ";
    const trimmed = if (std.mem.startsWith(u8, stripped, prefix))
        stripped[prefix.len..]
    else
        stripped;
    if (std.mem.startsWith(u8, trimmed, "edit ")) {
        const rest = trimmed["edit ".len..];
        var digits_end: usize = 0;
        while (digits_end < rest.len and rest[digits_end] >= '0' and rest[digits_end] <= '9') {
            digits_end += 1;
        }
        if (digits_end > 0 and digits_end < rest.len and
            (rest[digits_end] == ':' or rest[digits_end] == ' '))
        {
            const k = std.fmt.parseInt(u32, rest[0..digits_end], 10) catch return null;
            if (k >= 1) return k;
        }
    }
    // Single-edit call (no `edits=` field): item 1 failed, if it is an edit by position.
    if (find_table_field_value_tokens(stmt_src, tokens, edit_tbl.open, edit_tbl.close, "edits") !=
        null)
    {
        return null;
    }
    for ([_][]const u8{ "lines", "line" }) |field| {
        if (find_table_field_entry_tokens(
            stmt_src,
            tokens,
            edit_tbl.open,
            edit_tbl.close,
            field,
        ) != null) return 1;
    }
    return null;
}

fn format_line_ref(arena: Allocator, line: u32, tag: ?[2]u8) Allocator.Error![]const u8 {
    if (tag) |t| return arena.print("\"{d}#{s}\"", .{ line, &t });
    return arena.print("{d}", .{line});
}

fn patch_edit_source(
    arena: Allocator,
    memory: Allocator,
    old: []const u8,
    span: ast_module.TopSpan,
    run_id: u32,
    args: Args,
) Allocator.Error!EditPatchResult {
    const stmt_src = old[span.start..span.end];
    const tokens = (try tokenize_stmt(arena, stmt_src)) orelse return .{
        .refused = try arena.print(
            "resume: could not inspect failed edit statement; run r{d} is kept",
            .{run_id},
        ),
    };
    const edit_tbl = find_edit_table(stmt_src, tokens) orelse return .{
        .refused = try arena.print(
            "resume: failed statement has no edit{{...}} call to patch; run r{d} is kept",
            .{run_id},
        ),
    };

    var target_open = edit_tbl.open;
    var target_close = edit_tbl.close;
    if (find_table_field_value_tokens(
        stmt_src,
        tokens,
        edit_tbl.open,
        edit_tbl.close,
        "edits",
    )) |edits_val| {
        if (tokens[edits_val.first].kind != Lexer.ch('{')) return .{
            .refused = try arena.print(
                "resume: edits field is not a table literal; run r{d} is kept",
                .{run_id},
            ),
        };
        const edits_open = edits_val.first;
        const edits_close = find_matching_brace(tokens, edits_open) orelse return .{
            .refused = try arena.print(
                "resume: malformed edits table; run r{d} is kept",
                .{run_id},
            ),
        };
        var item_count: u32 = 0;
        var found_open: ?usize = null;
        var found_close: ?usize = null;
        var i = edits_open + 1;
        while (i < edits_close) {
            if (tokens[i].kind == Lexer.ch(',') or tokens[i].kind == Lexer.ch(';')) {
                i += 1;
                continue;
            }
            item_count += 1;
            const item_start = i;
            var d: u32 = 0;
            while (i < edits_close) : (i += 1) {
                const tk = tokens[i].kind;
                if (tk == Lexer.ch('{') or tk == Lexer.ch('(') or tk == Lexer.ch('[')) {
                    d += 1;
                } else if (tk == Lexer.ch('}') or tk == Lexer.ch(')') or tk == Lexer.ch(']')) {
                    if (d == 0) break;
                    d -= 1;
                } else if (d == 0 and (tk == Lexer.ch(',') or tk == Lexer.ch(';'))) {
                    break;
                }
            }
            const item_end = i - 1;
            if (item_count == args.edit_index) {
                if (tokens[item_start].kind != Lexer.ch('{') or
                    tokens[item_end].kind != Lexer.ch('}'))
                {
                    return .{
                        .refused = try arena.print(
                            "resume: edit={d} is not a table literal; run r{d} is kept",
                            .{ args.edit_index, run_id },
                        ),
                    };
                }
                found_open = item_start;
                found_close = item_end;
            }
        }
        if (found_open == null) return .{
            .refused = try arena.print(
                "resume: edit={d} is out of range (the failed edit has {d} items); " ++
                    "run r{d} is kept",
                .{ args.edit_index, item_count, run_id },
            ),
        };
        target_open = found_open.?;
        target_close = found_close.?;
    } else if (args.edit_index != 1) {
        return .{
            .refused = try arena.print(
                "resume: edit={d} is out of range (the failed edit has 1 item); run r{d} is kept",
                .{ args.edit_index, run_id },
            ),
        };
    }

    const Patch = struct { span: ByteSpan, text: []const u8 };
    var patches: [3]Patch = undefined;
    var patch_len: usize = 0;

    if (args.has_pos_range) {
        const range_toks = find_table_field_entry_tokens(
            stmt_src,
            tokens,
            target_open,
            target_close,
            "lines",
        ) orelse find_table_field_entry_tokens(
            stmt_src,
            tokens,
            target_open,
            target_close,
            "line",
        ) orelse return .{
            .refused = try arena.print(
                "resume: edit={d} has no line/lines field to patch; run r{d} is kept",
                .{ args.edit_index, run_id },
            ),
        };
        const range_text = if (args.pos_is_lines or
            args.pos_first != args.pos_last or
            !std.meta.eql(args.pos_first_tag, args.pos_last_tag))
        blk: {
            const first_s = try format_line_ref(arena, args.pos_first, args.pos_first_tag);
            const last_s = try format_line_ref(arena, args.pos_last, args.pos_last_tag);
            break :blk try arena.print("lines={{{s}, {s}}}", .{ first_s, last_s });
        } else blk: {
            const first_s = try format_line_ref(arena, args.pos_first, args.pos_first_tag);
            break :blk try arena.print("line={s}", .{first_s});
        };
        patches[patch_len] = .{
            .span = .{
                .start = span.start + tokens[range_toks.key].start,
                .end = span.start + tokens[range_toks.last].end,
            },
            .text = range_text,
        };
        patch_len += 1;
        // If item previously had `last=...`, drop it so lines={a,b} or line=N stays valid.
        if (find_table_field_entry_tokens(
            stmt_src,
            tokens,
            target_open,
            target_close,
            "last",
        )) |lt| {
            var rm_start = span.start + tokens[lt.key].start;
            var rm_end = span.start + tokens[lt.last].end;
            if (lt.last + 1 < target_close and
                (tokens[lt.last + 1].kind == Lexer.ch(',') or
                    tokens[lt.last + 1].kind == Lexer.ch(';')))
            {
                rm_end = span.start + tokens[lt.last + 1].end;
            } else if (lt.key > target_open + 1 and
                (tokens[lt.key - 1].kind == Lexer.ch(',') or
                    tokens[lt.key - 1].kind == Lexer.ch(';')))
            {
                rm_start = span.start + tokens[lt.key - 1].start;
            }
            patches[patch_len] = .{
                .span = .{ .start = rm_start, .end = rm_end },
                .text = "",
            };
            patch_len += 1;
        }
    }

    if (args.pos_op) |op| {
        const op_toks = find_table_field_entry_tokens(
            stmt_src,
            tokens,
            target_open,
            target_close,
            "replace",
        ) orelse find_table_field_entry_tokens(
            stmt_src,
            tokens,
            target_open,
            target_close,
            "before",
        ) orelse find_table_field_entry_tokens(
            stmt_src,
            tokens,
            target_open,
            target_close,
            "after",
        ) orelse return .{
            .refused = try arena.print(
                "resume: edit={d} has no replace/before/after field to patch; run r{d} is kept",
                .{ args.edit_index, run_id },
            ),
        };
        const lit = try format_lua_literal(arena, args.pos_text);
        patches[patch_len] = .{
            .span = .{
                .start = span.start + tokens[op_toks.key].start,
                .end = span.start + tokens[op_toks.last].end,
            },
            .text = try arena.print("{s}={s}", .{ @tagName(op), lit }),
        };
        patch_len += 1;
    }

    // Sort patches by start byte offset ascending (at most 3 items).
    var i: usize = 0;
    while (i < patch_len) : (i += 1) {
        var j: usize = i + 1;
        while (j < patch_len) : (j += 1) {
            if (patches[i].span.start > patches[j].span.start) {
                const tmp = patches[i];
                patches[i] = patches[j];
                patches[j] = tmp;
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    for (patches[0..patch_len]) |p| {
        assert(p.span.start >= cursor and p.span.end <= old.len);
        try out.appendSlice(memory, old[cursor..p.span.start]);
        try out.appendSlice(memory, p.text);
        cursor = p.span.end;
    }
    try out.appendSlice(memory, old[cursor..]);
    return .{ .source = out.items };
}

const SNIPPET_LINES_MAX: u32 = 20;

const LineSpan = struct {
    start: usize,
    end_no_nl: usize,
    end_with_nl: usize,
};

fn collect_line_spans(arena: Allocator, src: []const u8) Allocator.Error![]LineSpan {
    var list: std.ArrayList(LineSpan) = .empty;
    var pos: usize = 0;
    while (pos < src.len) {
        const nl = std.mem.findScalarPos(u8, src, pos, '\n');
        const end_with_nl = if (nl) |k| k + 1 else src.len;
        var end_no_nl = if (nl) |k| k else src.len;
        if (end_no_nl > pos and src[end_no_nl - 1] == '\r') end_no_nl -= 1;
        try list.append(arena, .{
            .start = pos,
            .end_no_nl = end_no_nl,
            .end_with_nl = end_with_nl,
        });
        pos = end_with_nl;
    }
    return list.items;
}

fn line_range_of_span(src: []const u8, span: ast_module.TopSpan) [2]u32 {
    const start = @min(span.start, src.len);
    var end = @min(span.end, src.len);
    while (end > start and (src[end - 1] == '\n' or src[end - 1] == '\r' or
        src[end - 1] == ' ' or src[end - 1] == '\t'))
    {
        end -= 1;
    }
    const first: u32 = @intCast(1 + std.mem.count(u8, src[0..start], "\n"));
    const last: u32 = if (end > start)
        @intCast(first + std.mem.count(u8, src[start..end], "\n"))
    else
        first;
    return .{ first, last };
}

fn write_numbered_snippet(
    arena: Allocator,
    w: *std.ArrayList(u8),
    src: []const u8,
    stmt_num: u32,
    lines_range: [2]u32,
) Allocator.Error!void {
    const spans = try collect_line_spans(arena, src);
    if (spans.len == 0) return;
    const total: u32 = @intCast(spans.len);
    const first = @min(lines_range[0], total);
    const last = @min(@max(lines_range[1], first), total);
    const cap_last = @min(last, first + SNIPPET_LINES_MAX - 1);
    if (first == last) {
        try w.print(arena, "\ns{d} (line {d}):", .{ stmt_num, first });
    } else {
        try w.print(arena, "\ns{d} (lines {d}-{d}):", .{ stmt_num, first, last });
    }
    var ln = first;
    while (ln <= cap_last) : (ln += 1) {
        const sp = spans[ln - 1];
        try w.print(arena, "\n  {d}\t{s}", .{ ln, src[sp.start..sp.end_no_nl] });
    }
    if (cap_last < last) {
        try w.print(arena, "\n  ... ({d} more lines)", .{last - cap_last});
    }
}

fn patch_lines_source(
    arena: Allocator,
    memory: Allocator,
    old: []const u8,
    point_span: ast_module.TopSpan,
    point: u32,
    run_id: u32,
    args: Args,
) Allocator.Error!EditPatchResult {
    const line_spans = try collect_line_spans(arena, old);
    const total: u32 = @intCast(line_spans.len);
    if (args.pos_first < 1 or args.pos_last > total) {
        return .{
            .refused = try arena.print(
                "resume: lines {d}-{d} are out of range (kept script has {d} lines); " ++
                    "run r{d} is kept",
                .{ args.pos_first, args.pos_last, total, run_id },
            ),
        };
    }
    const min_line = line_range_of_span(old, point_span)[0];
    if (args.pos_first < min_line) {
        return .{
            .refused = try arena.print(
                "resume: lines {d}-{d} are before failed statement s{d} (starts at line {d}); " ++
                    "run r{d} is kept: patch line {d}+ or send code=[[...]] with replace=",
                .{ args.pos_first, args.pos_last, point + 1, min_line, run_id, min_line },
            ),
        };
    }
    const first_sp = line_spans[args.pos_first - 1];
    const last_sp = line_spans[args.pos_last - 1];
    const op = args.pos_op.?;
    const raw_text = args.pos_text;
    const trimmed_nl = if (raw_text.len > 0 and raw_text[raw_text.len - 1] == '\n')
        raw_text[0 .. raw_text.len - 1]
    else
        raw_text;
    const source = switch (op) {
        .replace => if (raw_text.len == 0)
            try std.mem.concat(memory, u8, &.{ old[0..first_sp.start], old[last_sp.end_with_nl..] })
        else
            try std.mem.concat(
                memory,
                u8,
                &.{ old[0..first_sp.start], trimmed_nl, old[last_sp.end_no_nl..] },
            ),
        .before => try std.mem.concat(
            memory,
            u8,
            &.{ old[0..first_sp.start], trimmed_nl, "\n", old[first_sp.start..] },
        ),
        .after => try std.mem.concat(
            memory,
            u8,
            &.{ old[0..last_sp.end_no_nl], "\n", trimmed_nl, old[last_sp.end_no_nl..] },
        ),
    };
    return .{ .source = source };
}

test {
    _ = @import("wait_loop.zig");
}

const testing = std.testing;
const lua_host = @import("../lua/host.zig");

test "codemode resume keeps a read detour and drops each effect class" {
    var slot: Slot = .{};
    defer slot.deinit();
    const kinds_max = [_]Effect{ .read, .write, .process, .agents };
    for (kinds_max) |effect| {
        const k = try Kept.create(testing.allocator, 1 << 20);
        k.id = slot.next_id();
        slot.put(k);
        slot.on_call(effect);
        if (effect == .read) {
            try testing.expect(slot.kept == k);
            slot.drop(.end);
        } else {
            try testing.expectEqual(null, slot.kept);
            try testing.expectEqual(Why.call, slot.why);
        }
    }
}

test "codemode resume: the call forms, the usage errors and resume inside a longer script" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = testing.allocator;
    try testing.expect(try form(gpa, arena, "print('x')") == .other);
    try testing.expect(try form(gpa, arena, "local resume = 1 print(resume)") == .other);
    const code = (try form(
        gpa,
        arena,
        "resume{run=\"r2\", code=[[print(1)]], replace=\"s3-\"}",
    )).args;
    try testing.expectEqual(2, code.id);
    try testing.expectEqualStrings("print(1)", code.code);
    try testing.expectEqualStrings("s3-", code.replace);
    const patch = (try form(
        gpa,
        arena,
        "resume{run=\"r1\", lines={3, 4}, replace=[[b]]}",
    )).args;
    try testing.expectEqual(ResumeMode.patch, patch.mode);
    try testing.expectEqual(@as(u32, 3), patch.pos_first);
    try testing.expectEqual(@as(u32, 4), patch.pos_last);
    try testing.expectEqual(@as(?PosOp, .replace), patch.pos_op);
    try testing.expectEqualStrings("b", patch.pos_text);

    const line_patch = (try form(
        gpa,
        arena,
        "resume{run=\"r1\", line=5, after=[[c]]}",
    )).args;
    try testing.expectEqual(ResumeMode.patch, line_patch.mode);
    try testing.expectEqual(@as(u32, 5), line_patch.pos_first);
    try testing.expectEqual(@as(u32, 5), line_patch.pos_last);
    try testing.expectEqual(@as(?PosOp, .after), line_patch.pos_op);
    try testing.expectEqualStrings("c", line_patch.pos_text);

    const edit_patch = (try form(
        gpa,
        arena,
        "resume{run=\"r1\", edit=2, lines={1, 2}, replace=[[d]]}",
    )).args;
    try testing.expectEqual(ResumeMode.patch_edit, edit_patch.mode);
    try testing.expectEqual(@as(u32, 2), edit_patch.edit_index);
    try testing.expect(edit_patch.has_pos_range);
    try testing.expectEqual(@as(?PosOp, .replace), edit_patch.pos_op);

    // Unknown fields are rejected.
    try testing.expect(
        try form(
            gpa,
            arena,
            "resume{run=\"r1\", bogus=[[a]]}",
        ) == .usage,
    );
    // Mixing code with positional fields, missing op, bad range, a variable, a bad id, no table.
    try testing.expect(
        try form(
            gpa,
            arena,
            "resume{run=\"r1\", code=[[x]], lines={1, 2}, replace=[[b]]}",
        ) == .usage,
    );
    try testing.expect(
        try form(
            gpa,
            arena,
            "resume{run=\"r1\", lines={4, 2}, replace=[[b]]}",
        ) == .usage,
    );
    try testing.expect(
        try form(
            gpa,
            arena,
            "resume{run=\"r1\", lines={1, 2}}",
        ) == .usage,
    );
    try testing.expect(try form(gpa, arena, "local c = 'x' resume{run=\"r1\", code=c}") == .alone);
    try testing.expect(try form(gpa, arena, "resume{run=\"r1\", code=x}") == .usage);
    try testing.expect(try form(gpa, arena, "resume{run=\"1\", code=[[x]]}") == .usage);
    try testing.expect(try form(gpa, arena, "resume{run=\"r0\", code=[[x]]}") == .usage);
    try testing.expect(try form(gpa, arena, "resume('r1')") == .usage);
    try testing.expect(try form(gpa, arena, "print(1)\nresume{run=\"r1\", code=[[x]]}") == .alone);
}

test "codemode resume: replace ranges" {
    try testing.expectEqual([2]u32{ 3, 4 }, range("s4", 6).?);
    try testing.expectEqual([2]u32{ 3, 6 }, range("s4-s6", 6).?);
    try testing.expectEqual([2]u32{ 3, 6 }, range("s4-", 6).?);
    // x < 1, y < x, y > n, and no s.
    try testing.expectEqual(null, range("s0", 6));
    try testing.expectEqual(null, range("s4-s3", 6));
    try testing.expectEqual(null, range("s4-s7", 6));
    try testing.expectEqual(null, range("4", 6));
}

test "codemode resume: a fold, the session's end and the TTL drop the kept run with their reason" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var slot: Slot = .{};
    defer slot.deinit();
    const first = try Kept.create(testing.allocator, 1 << 20);
    first.id = slot.next_id();
    slot.put(first);
    slot.drop(.fold);
    try testing.expectEqualStrings(
        "run r1 is gone (a fold dropped it); " ++
            "edits that ran stay applied: send only the statements that did not run",
        (try slot.take(arena, 1, null)).refused,
    );
    const second = try Kept.create(testing.allocator, 1 << 20);
    second.id = slot.next_id();
    second.stamp_ms = 1000;
    slot.put(second);
    try testing.expectEqualStrings(
        "run r2 is gone (10 minutes passed since the stop); " ++
            "edits that ran stay applied: send only the statements that did not run",
        (try slot.take(arena, 2, 1000 + KEEP_TTL_MS + 1)).refused,
    );
    try testing.expect(slot.kept == null);
    const third = try Kept.create(testing.allocator, 1 << 20);
    third.id = slot.next_id();
    slot.put(third);
    slot.deinit();
    try testing.expectEqual(Why.end, slot.why);
}

test "codemode resume: a refused resume puts the run back, unless its memory passed KEEP_ARENA_MAX" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var slot: Slot = .{};
    defer slot.deinit();
    const small = try Kept.create(testing.allocator, 1 << 20);
    small.id = slot.next_id();
    slot.put(small);
    const taken = (try slot.take(arena, 1, null)).kept;
    slot.put_back(taken);
    try testing.expect(slot.kept == taken);
    slot.drop(.call);
    const big = try Kept.create(testing.allocator, 1 << 20);
    big.id = slot.next_id();
    _ = try big.memory.allocator().alloc(u8, KEEP_ARENA_MAX + 1);
    slot.put(big);
    slot.put_back((try slot.take(arena, 2, null)).kept);
    try testing.expect(slot.kept == null);
    try testing.expectEqualStrings(
        "run r2 is gone (its memory passed 64 MiB); " ++
            "edits that ran stay applied: send only the statements that did not run",
        (try slot.take(arena, 2, null)).refused,
    );
}

test "codemode resume: a script that starts with the resume call waits for its whole arguments" {
    try testing.expect(is_resume("  \nresume{run=\"r1\""));
    try testing.expect(is_resume("resume ("));
    try testing.expect(!is_resume("resumed()"));
    try testing.expect(!is_resume("resume"));
    try testing.expect(!is_resume("print(1)\nresume{"));
}

test "codemode resume: a new script that parses the kept statements or their locals another way is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old: Parser = undefined;
    old.init(testing.allocator);
    defer old.deinit();
    try testing.expect(try old.parse("local a = 1\nprint(a)", .{}));
    var same: Parser = undefined;
    same.init(testing.allocator);
    defer same.deinit();
    try testing.expect(try same.parse("local a = 1\nprint(a, 2)", .{}));
    try testing.expectEqual(null, try drift(arena, &old.ast, &same.ast, 1, 2));
    var renamed: Parser = undefined;
    renamed.init(testing.allocator);
    defer renamed.deinit();
    try testing.expect(try renamed.parse("local z = 1\nprint(z)", .{}));
    try testing.expectEqualStrings(
        "the local a",
        (try drift(arena, &old.ast, &renamed.ast, 1, 2)).?,
    );
    var moved: Parser = undefined;
    moved.init(testing.allocator);
    defer moved.deinit();
    try testing.expect(try moved.parse("local a  = 1\nprint(a)", .{}));
    try testing.expectEqualStrings("s1", (try drift(arena, &old.ast, &moved.ast, 1, 2)).?);
}

test "codemode resume: waiting runs are always kept regardless of RESUME_MIN_REST" {
    try testing.expect(!should_keep(.failed, 20, 4096, false));
    try testing.expect(should_keep(.failed, RESUME_MIN_REST, 4096, false));
    try testing.expect(should_keep(.waiting, 20, 4096, false));
    try testing.expect(should_keep(.waiting, 0, 4096, false));
    // Over-memory runs are rejected for both failed and waiting kinds.
    try testing.expect(!should_keep(.waiting, 20, KEEP_ARENA_MAX + 1, false));
    try testing.expect(!should_keep(.waiting, 20, 4096, true));
}

test "codemode resume: continue{run} and bare resume{run} parsing and rejections" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = testing.allocator;

    // Valid continue{run="r4"} via both parse_continue and form.
    const spec = (try parse_continue(gpa, arena, "continue{run=\"r4\"}")).spec;
    try testing.expectEqual(@as(u32, 4), spec.id);
    const as_args = spec.to_args();
    try testing.expectEqual(ResumeMode.continue_wait, as_args.mode);
    try testing.expectEqual(CallKind.continue_call, as_args.call);

    const cont_form = (try form(gpa, arena, "continue{run=\"r4\"}")).args;
    try testing.expectEqual(@as(u32, 4), cont_form.id);
    try testing.expectEqual(ResumeMode.continue_wait, cont_form.mode);
    try testing.expectEqual(CallKind.continue_call, cont_form.call);

    // Bare resume{run="r5"} parses as continue_wait (validated against KeepKind in prepare).
    const bare_resume = (try form(gpa, arena, "resume{run=\"r5\"}")).args;
    try testing.expectEqual(@as(u32, 5), bare_resume.id);
    try testing.expectEqual(ResumeMode.continue_wait, bare_resume.mode);
    try testing.expectEqual(CallKind.resume_call, bare_resume.call);

    // Non-continue scripts and local shadowing return .other.
    try testing.expect(try parse_continue(gpa, arena, "print('x')") == .other);
    try testing.expect(try parse_continue(gpa, arena, "local continue = 1 print(continue)") ==
        .other);
    try testing.expect(try form(gpa, arena, "local continue = 1 print(continue)") == .other);

    // Invalid continue forms: extra fields, bad id, non-table, mixed statements.
    try testing.expect(try parse_continue(gpa, arena, "continue{run=\"r1\", code=[[x]]}") ==
        .usage);
    try testing.expect(try form(gpa, arena, "continue{run=\"r1\", code=[[x]]}") == .usage);
    try testing.expect(try parse_continue(gpa, arena, "continue{run=\"r0\"}") == .usage);
    try testing.expect(try parse_continue(gpa, arena, "continue{run=\"1\"}") == .usage);
    try testing.expect(try parse_continue(gpa, arena, "continue('r1')") == .usage);
    try testing.expect(try parse_continue(gpa, arena, "print(1)\ncontinue{run=\"r1\"}") == .alone);
    try testing.expect(try form(gpa, arena, "print(1)\ncontinue{run=\"r1\"}") == .alone);
    try testing.expect(try form(gpa, arena, "resume{run=\"r1\", replace=\"s1\"}") == .usage);

    // Streaming prefix detection covers continue{...} as well as resume{...}.
    try testing.expect(is_continue("  \ncontinue{run=\"r4\"}"));
    try testing.expect(is_resume("  \ncontinue{run=\"r4\"}"));
    try testing.expect(!is_continue("continued()"));
    try testing.expect(!is_continue("print(1)\ncontinue{run=\"r4\"}"));
}

test "codemode resume: return and text() around the one resume or continue call are the call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = testing.allocator;

    const returned = (try form(gpa, arena, "return resume{run=\"r2\", code=[[print(1)]]}")).args;
    try testing.expectEqual(@as(?u32, 2), returned.id);
    try testing.expectEqual(CallKind.resume_call, returned.call);
    try testing.expectEqualStrings("print(1)", returned.code);

    const shown = (try form(gpa, arena, "text(resume{run=\"r3\", code=[[print(2)]]})")).args;
    try testing.expectEqual(@as(?u32, 3), shown.id);
    try testing.expectEqualStrings("print(2)", shown.code);

    const returned_wait = (try form(gpa, arena, "return continue{run=\"r4\"}")).args;
    try testing.expectEqual(@as(?u32, 4), returned_wait.id);
    try testing.expectEqual(ResumeMode.continue_wait, returned_wait.mode);
    try testing.expectEqual(CallKind.continue_call, returned_wait.call);

    const shown_wait = (try form(gpa, arena, "text(continue{run=\"r5\"})")).args;
    try testing.expectEqual(@as(?u32, 5), shown_wait.id);
    try testing.expectEqual(CallKind.continue_call, shown_wait.call);
    const spec = (try parse_continue(gpa, arena, "return continue{run=\"r6\"}")).spec;
    try testing.expectEqual(@as(u32, 6), spec.id);

    // The usage errors of the bare call stay the same inside the wrappers.
    try testing.expect(try form(gpa, arena, "return resume('r1')") == .usage);
    try testing.expect(try form(gpa, arena, "text(continue{run=\"r0\"})") == .usage);

    // More than the one call is still a longer script.
    try testing.expect(try form(gpa, arena, "print(1)\nreturn resume{run=\"r1\"}") == .alone);
    try testing.expect(try form(gpa, arena, "text(resume{run=\"r1\"})\nprint(1)") == .alone);
    try testing.expect(try form(gpa, arena, "return resume{run=\"r1\"}, 2") == .alone);
    try testing.expect(try form(gpa, arena, "text(resume{run=\"r1\"}, 2)") == .alone);
    try testing.expect(try form(gpa, arena, "return text(resume{run=\"r1\"})") == .alone);
    try testing.expect(try form(gpa, arena, "print(resume{run=\"r1\"})") == .alone);
    try testing.expect(try form(gpa, arena, "local text = print text(resume{run=\"r1\"})") ==
        .alone);
}

test "codemode resume: waiting run drops on fold, WAIT_TTL_MS, and effects" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var slot: Slot = .{};
    defer slot.deinit();

    // Waiting run survives past KEEP_TTL_MS (10 min) up to WAIT_TTL_MS (30 min).
    const w1 = try Kept.create(testing.allocator, 1 << 20);
    w1.id = slot.next_id();
    w1.kind = .waiting;
    w1.stamp_ms = 1_000;
    slot.put(w1);

    // Read detour keeps it; wrong id suggests continue{run="r1"}.
    slot.on_call(.read);
    try testing.expect(slot.kept == w1);
    try testing.expectEqualStrings(
        "run r9 is gone.\nNext step: available kept runs: r1; send continue{run=\"r1\"} " ++
            "or the whole script",
        (try slot.take(arena, 9, 1_000 + KEEP_TTL_MS + 60_000)).refused,
    );
    // At 15 minutes (past KEEP_TTL_MS, within WAIT_TTL_MS), take succeeds.
    const taken = (try slot.take(arena, 1, 1_000 + KEEP_TTL_MS + 5 * 60 * 1000)).kept;
    slot.put_back(taken);

    // Past WAIT_TTL_MS (30 min), take drops with Why.wait_ttl.
    try testing.expectEqualStrings(
        "run r1 is gone (30 minutes passed since the wait paused); " ++
            "edits that ran stay applied: send only the statements that did not run",
        (try slot.take(arena, 1, 1_000 + WAIT_TTL_MS + 1)).refused,
    );
    try testing.expect(slot.kept == null);
    try testing.expectEqual(Why.wait_ttl, slot.why);

    // Fold drops a kept waiting run.
    const w2 = try Kept.create(testing.allocator, 1 << 20);
    w2.id = slot.next_id();
    w2.kind = .waiting;
    slot.put(w2);
    slot.drop(.fold);
    try testing.expectEqual(Why.fold, slot.why);
    try testing.expect(slot.kept == null);

    // New effect (.write / .process / .agents) drops a kept waiting run.
    const w3 = try Kept.create(testing.allocator, 1 << 20);
    w3.id = slot.next_id();
    w3.kind = .waiting;
    slot.put(w3);
    slot.on_call(.process);
    try testing.expectEqual(Why.call, slot.why);
    try testing.expect(slot.kept == null);
}

const TestHost = struct {
    out: std.ArrayList(u8) = .empty,
    arena: Allocator,

    const VTABLE: lua_host.Host.VTable = .{
        .out = out_fn,
        .stop = stop_fn,
    };

    fn host(self: *TestHost) lua_host.Host {
        return .{ .ctx = self, .vtable = &VTABLE };
    }

    fn out_fn(ctx: *anyopaque, kind: lua_host.Kind, text: []const u8) std.Io.Writer.Error!void {
        const self: *TestHost = @ptrCast(@alignCast(ctx));
        if (kind == .err) return;
        self.out.appendSlice(self.arena, text) catch return error.WriteFailed;
        self.out.append(self.arena, '\n') catch return error.WriteFailed;
    }

    fn stop_fn(_: *anyopaque) bool {
        return false;
    }
};

test "codemode resume: continue{run} re-executes waiting statement verbatim with kept locals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = testing.allocator;

    var slot: Slot = .{};
    defer slot.deinit();
    var owned = true;
    const k = try Kept.create(gpa, 1 << 20);
    errdefer if (owned) k.destroy();
    const memory = k.memory.allocator();

    // s1-s3 initialize locals, closure, and `setup_runs` (must run once only).
    // s4 (index 3) is the single waiting statement: first pass pauses, second pass succeeds.
    // s5 (index 4) prints the preserved locals and captured closure result.
    const script = try memory.dupe(
        u8,
        "local job = \"build-42\"\n" ++
            "local get_job = function() return job end\n" ++
            "setup_runs = (setup_runs or 0) + 1\n" ++
            "if (function() wait_tries = (wait_tries or 0) + 1; " ++
            "return wait_tries < 2 end)() then error(\"waiting\") end\n" ++
            "print(job .. \":\" .. get_job() .. \":\" .. tostring(setup_runs) .. \":\" .. " ++
            "tostring(wait_tries))",
    );
    var p1: Parser = undefined;
    p1.init(memory);
    try testing.expect(try p1.parse(script, .{}));
    try testing.expectEqual(@as(usize, 5), p1.ast.top_spans.items.len);

    var th: TestHost = .{ .arena = arena };
    const end1 = try engine.run_tree_at(
        k.guard.allocator(),
        &k.ev,
        th.host(),
        p1.ast,
        .{ .keep = true },
    );
    try testing.expect(end1 == .failed);
    k.tree = p1.ast;
    k.slots = k.ev.kept_slots.?;
    k.id = slot.next_id();
    k.kind = .waiting;
    k.at = 3;
    k.point = 3;
    slot.put(k);
    owned = false;

    // Verify stop_text for waiting runs mentions continue{run="r1"}.
    const hint = try stop_text(arena, &k.tree, .{
        .id = k.id,
        .at = k.at,
        .point = k.point,
        .insert = false,
        .kind = .waiting,
    });
    try testing.expect(std.mem.find(u8, hint, "continue{run=\"r1\"}") != null);

    // Reject continue/bare resume if kind were .failed.
    k.kind = .failed;
    var p_bad: Parser = undefined;
    p_bad.init(memory);
    const bad_cont = try prepare(
        gpa,
        arena,
        memory,
        k,
        (try parse_continue(gpa, arena, "continue{run=\"r1\"}")).spec.to_args(),
        &p_bad,
    );
    try testing.expect(bad_cont == .refused);
    try testing.expect(std.mem.find(u8, bad_cont.refused, "not a waiting run") != null);
    const bad_bare = try prepare(
        gpa,
        arena,
        memory,
        k,
        (try form(gpa, arena, "resume{run=\"r1\"}")).args,
        &p_bad,
    );
    try testing.expectEqualStrings(RESUME_USAGE, bad_bare.refused);
    k.kind = .waiting;

    // Parse continue{run="r1"}, take kept run, prepare, restore slots, and resume_tree.
    const taken = (try slot.take(arena, 1, null)).kept;
    defer taken.destroy();
    const cont_args = (try parse_continue(gpa, arena, "continue{run=\"r1\"}")).spec.to_args();
    var p2: Parser = undefined;
    p2.init(taken.memory.allocator());
    const ready = (try prepare(
        gpa,
        arena,
        taken.memory.allocator(),
        taken,
        cont_args,
        &p2,
    )).ready;
    try testing.expectEqual(@as(u32, 3), ready.from);

    const slots = try first_slots(&taken.ev, &taken.tree, &p2.ast, ready.boundary, taken.slots);
    const end2 = try engine.resume_tree(
        &taken.ev,
        th.host(),
        p2.ast,
        ready.from,
        slots,
        .{ .keep = true },
    );
    try testing.expectEqual(engine.End.done, end2);
    // setup_runs stayed 1 (s1 did not re-run), wait_tries became 2 (s2 re-ran verbatim),
    // and both `job` and the closure `get_job()` saw the kept local.
    try testing.expectEqualStrings("build-42:build-42:1:2\n", th.out.items);
}

test "codemode resume: 1-line waiting run resumes verbatim via bare resume{run}" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = testing.allocator;

    const k = try Kept.create(gpa, 1 << 20);
    defer k.destroy();
    const memory = k.memory.allocator();

    // Short 1-statement waiting script (< RESUME_MIN_REST, point == 0).
    const script = try memory.dupe(
        u8,
        "if (function() tries = (tries or 0) + 1; return tries < 2 end)() then " ++
            "error(\"wait\") else print(\"ok:\" .. tries) end",
    );
    try testing.expect(script.len < RESUME_MIN_REST);
    try testing.expect(should_keep(.waiting, script.len, 0, false));

    var p1: Parser = undefined;
    p1.init(memory);
    try testing.expect(try p1.parse(script, .{}));
    try testing.expectEqual(@as(usize, 1), p1.ast.top_spans.items.len);
    var th: TestHost = .{ .arena = arena };
    try testing.expect(try engine.run_tree_at(
        k.guard.allocator(),
        &k.ev,
        th.host(),
        p1.ast,
        .{ .keep = true },
    ) == .failed);
    k.tree = p1.ast;
    k.slots = k.ev.kept_slots.?;
    k.id = 2;
    k.kind = .waiting;
    k.at = 0;
    k.point = 0;

    // Bare resume{run="r2"} works on a waiting run too.
    const args = (try form(gpa, arena, "resume{run=\"r2\"}")).args;
    var p2: Parser = undefined;
    p2.init(memory);
    const ready = (try prepare(gpa, arena, memory, k, args, &p2)).ready;
    try testing.expectEqual(@as(u32, 0), ready.from);
    const slots = try first_slots(&k.ev, &k.tree, &p2.ast, ready.boundary, k.slots);
    const end2 = try engine.resume_tree(&k.ev, th.host(), p2.ast, ready.from, slots, .{});
    try testing.expectEqual(engine.End.done, end2);
    try testing.expectEqualStrings("ok:2\n", th.out.items);
}

test "codemode resume: 4-slot FIFO ring retains older runs, allows omitted run, and evicts past 4" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = testing.allocator;

    // Parsing resume{} without run defaults args.id to null; empty resume{} is still usage.
    const no_run_code = (try form(gpa, arena, "resume{code=[[print(1)]]}")).args;
    try testing.expectEqual(@as(?u32, null), no_run_code.id);
    try testing.expectEqual(ResumeMode.replace, no_run_code.mode);
    try testing.expectEqualStrings("print(1)", no_run_code.code);

    const no_run_patch = (try form(gpa, arena, "resume{lines={10, 12}, replace=[[x]]}")).args;
    try testing.expectEqual(@as(?u32, null), no_run_patch.id);
    try testing.expectEqual(ResumeMode.patch, no_run_patch.mode);
    try testing.expectEqual(@as(u32, 10), no_run_patch.pos_first);
    try testing.expectEqual(@as(u32, 12), no_run_patch.pos_last);

    const no_run_edit = (try form(gpa, arena, "resume{edit=2, line=4, after=[[y]]}")).args;
    try testing.expectEqual(@as(?u32, null), no_run_edit.id);
    try testing.expectEqual(ResumeMode.patch_edit, no_run_edit.mode);
    try testing.expectEqual(@as(u32, 2), no_run_edit.edit_index);

    try testing.expect(try form(gpa, arena, "resume{}") == .usage);
    try testing.expect(try form(gpa, arena, "continue{}") == .usage);

    // Fill 4 slots: r1, r2, r3, r4 all retained.
    var slot: Slot = .{};
    defer slot.deinit();
    for (0..KEEP_RING_MAX) |_| {
        const k = try Kept.create(gpa, 1 << 20);
        k.id = slot.next_id();
        slot.put(k);
    }
    try testing.expectEqual(@as(usize, 4), slot.count);
    try testing.expectEqual(@as(u32, 4), slot.kept.?.id);
    try testing.expect(slot.find(1) != null);
    try testing.expect(slot.find(2) != null);
    try testing.expect(slot.find(3) != null);
    try testing.expect(slot.find(4) != null);

    // Inserting r5 evicts r1 (FIFO), retaining r2..r5.
    const k5 = try Kept.create(gpa, 1 << 20);
    k5.id = slot.next_id();
    slot.put(k5);
    try testing.expectEqual(@as(usize, 4), slot.count);
    try testing.expectEqual(@as(?*Kept, null), slot.find(1));
    try testing.expectEqual(@as(u32, 5), slot.kept.?.id);

    // Requesting evicted r1 lists currently available kept run IDs in Next step:.
    const missing_r1 = (try slot.take(arena, 1, null)).refused;
    try testing.expectEqualStrings(
        "run r1 is gone.\nNext step: available kept runs: r2, r3, r4, r5; " ++
            "send resume{run=\"r5\", ...} (or omit run to resume the latest) or the whole script",
        missing_r1,
    );

    // Resuming an older run (r2) still in the ring succeeds while r3, r4, r5 stay kept.
    const taken_r2 = (try slot.take(arena, 2, null)).kept;
    try testing.expectEqual(@as(u32, 2), taken_r2.id);
    taken_r2.destroy();
    try testing.expectEqual(@as(usize, 3), slot.count);
    try testing.expectEqual(@as(u32, 5), slot.kept.?.id);

    // Putting a refused older run back preserves FIFO order and keeps newest as slot.kept.
    const taken_r3 = (try slot.take(arena, 3, null)).kept;
    slot.put_back(taken_r3);
    try testing.expectEqual(@as(usize, 3), slot.count);
    try testing.expectEqual(@as(u32, 5), slot.kept.?.id);
    try testing.expectEqual(@as(u32, 3), slot.ring[0].?.id);

    // Omitting run (null) takes the most recent kept run (r5), then r4, then r3.
    const latest1 = (try slot.take(arena, null, null)).kept;
    try testing.expectEqual(@as(u32, 5), latest1.id);
    latest1.destroy();
    const latest2 = (try slot.take(arena, null, null)).kept;
    try testing.expectEqual(@as(u32, 4), latest2.id);
    latest2.destroy();
    const latest3 = (try slot.take(arena, null, null)).kept;
    try testing.expectEqual(@as(u32, 3), latest3.id);
    latest3.destroy();
    try testing.expectEqual(@as(usize, 0), slot.count);
    try testing.expectEqual(@as(?*Kept, null), slot.kept);

    // Empty ring with omitted run gives a clean refusal.
    const empty_ref = (try slot.take(arena, null, null)).refused;
    try testing.expectEqualStrings(
        "no kept run to resume; " ++
            "edits that ran stay applied: send only the statements that did not run",
        empty_ref,
    );
}

test "codemode resume: ring enforces KEEP_ARENA_MAX total budget by evicting oldest runs" {
    var slot: Slot = .{};
    defer slot.deinit();
    const gpa = testing.allocator;

    const half_plus = (KEEP_ARENA_MAX / 2) + (1 << 20);
    const k1 = try Kept.create(gpa, 1 << 20);
    k1.id = slot.next_id();
    _ = try k1.memory.allocator().alloc(u8, half_plus);
    slot.put(k1);
    try testing.expectEqual(@as(usize, 1), slot.count);

    // Second run pushes total over KEEP_ARENA_MAX: k1 is evicted so total stays within budget.
    const k2 = try Kept.create(gpa, 1 << 20);
    k2.id = slot.next_id();
    _ = try k2.memory.allocator().alloc(u8, half_plus);
    slot.put(k2);
    try testing.expectEqual(@as(usize, 1), slot.count);
    try testing.expectEqual(@as(?*Kept, null), slot.find(1));
    try testing.expectEqual(@as(u32, 2), slot.kept.?.id);
    try testing.expect(slot.total_arena_bytes() <= KEEP_ARENA_MAX);
}

test "codemode resume: edit patch preserves line#tag and rejects malformed tags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Parses valid 2-hex tags (lowercased) and rejects malformed tags as .usage.
    const tagged = (try form(
        testing.allocator,
        arena,
        "resume{run=\"r1\", edit=1, lines={\"2#ab\", \"4#CD\"}}",
    )).args;
    try testing.expectEqual(@as(u32, 2), tagged.pos_first);
    try testing.expectEqual(@as(u32, 4), tagged.pos_last);
    try testing.expectEqualStrings("ab", &tagged.pos_first_tag.?);
    try testing.expectEqualStrings("cd", &tagged.pos_last_tag.?);

    const line_tagged = (try form(
        testing.allocator,
        arena,
        "resume{run=\"r1\", edit=1, line=\"3#EF\"}",
    )).args;
    try testing.expectEqual(@as(u32, 3), line_tagged.pos_first);
    try testing.expectEqualStrings("ef", &line_tagged.pos_first_tag.?);

    try testing.expectEqual(
        Form.usage,
        try form(
            testing.allocator,
            arena,
            "resume{run=\"r1\", edit=1, lines={\"2#zz\", \"4#cd\"}}",
        ),
    );
    try testing.expectEqual(
        Form.usage,
        try form(testing.allocator, arena, "resume{run=\"r1\", edit=1, line=\"3#123\"}"),
    );

    // patch_edit_source emits quoted "N#xx" when tags are present and bare N when absent.
    const old_src = "edit{path='a.txt', lines={1, 2}, replace='x'}\n";
    const span: ast_module.TopSpan = .{ .start = 0, .end = old_src.len };
    const patched_tags = (try patch_edit_source(
        arena,
        arena,
        old_src,
        span,
        1,
        tagged,
    )).source;
    try testing.expectEqualStrings(
        "edit{path='a.txt', lines={\"2#ab\", \"4#cd\"}, replace='x'}\n",
        patched_tags,
    );

    const patched_line_tag = (try patch_edit_source(
        arena,
        arena,
        old_src,
        span,
        1,
        line_tagged,
    )).source;
    try testing.expectEqualStrings(
        "edit{path='a.txt', line=\"3#ef\", replace='x'}\n",
        patched_line_tag,
    );

    const untagged = (try form(
        testing.allocator,
        arena,
        "resume{run=\"r1\", edit=1, lines={2, 4}}",
    )).args;
    const patched_bare = (try patch_edit_source(
        arena,
        arena,
        old_src,
        span,
        1,
        untagged,
    )).source;
    try testing.expectEqualStrings(
        "edit{path='a.txt', lines={2, 4}, replace='x'}\n",
        patched_bare,
    );
}
