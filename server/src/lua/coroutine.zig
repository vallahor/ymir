//! Coroutines (Lua 5.4 manual §2.6, lcorolib.c). The walker keeps its state on the Zig stack, so a
//! coroutine cannot be a saved continuation: each started coroutine runs on its own stack, and
//! control passes by a strict handoff, so one side runs at a time and the run arena and the object
//! arrays see one sequential run. On aarch64 and x86_64 the stack is a mapped region of the one OS
//! thread and the handoff is a stack switch (`hand_off`); on other targets the stack is an OS
//! thread's and the handoff is two semaphores (`go`, `back`).
//! - resume swaps the walker state (the call stack, depth, chunk, xpcall handlers, pcall count)
//!   with the coroutine's and passes control to the body; yield and the body's end pass it back.
//!   A yield inside pcall, a metamethod, a for iterator or a built-in's Lua callback
//!   (table.sort, string.gsub) works: those Zig frames stay on the coroutine's stack.
//! - At most `CO_LIVE_MAX` started coroutines are unfinished at once; a finished one gives its
//!   lane (its stack or thread) back.
//! - The run's end (`shutdown`) unwinds each suspended coroutine as an engine limit (pcall does
//!   not catch it, no `__close` runs, no Lua code runs) and frees its lane.
//! - Coroutines are `CoId` handles into `State.list`; the
//!   lanes live in `State.lanes`, allocated once, because a suspended side keeps their address
//!   (saved registers or a semaphore) and `list` moves when it grows.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const close = @import("close.zig");
const xpcall = @import("xpcall.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const CoId = value.CoId;
const CodeId = value.CodeId;
const Error = value.Error;
const NIL = value.NIL;

/// A quarter of macOS's thread limit a process; each thread
/// reserves its stack.
pub const CO_LIVE_MAX: u32 = 1024;
/// The stack a coroutine reserves; committed only as used. The AST walker's frames are large:
/// 16 MiB, as the main stack, keeps a deep expression inside a coroutine working.
const THREAD_STACK_SIZE: usize = 16 << 20;

pub const Status = enum(u8) { suspended, running, normal, dead };

const STATUS_NAMES = [_][]const u8{ "suspended", "running", "normal", "dead" };

/// The walker state a coroutine keeps while another runs.
pub const Saved = struct {
    cs: eval.CallStack = .{},
    depth: u32 = 0,
    code: CodeId = .none,
    msgh: std.ArrayList(xpcall.Msgh) = .empty,
    protected: u32 = 0,
};

/// A coroutine's stack and the state of its handoff. Index into `State.lanes`.
const LaneId = enum(u32) { none = std.math.maxInt(u32), _ };

const fiber = std.Io.fiber;
const arch = @import("builtin").cpu.arch;
/// Stack switching where `hand_off` and `fiber_entry` are written; an OS thread per coroutine
/// elsewhere. Windows takes threads: `fiber_entry` passes its argument by the System V
/// convention, and a switched stack needs the thread's stack bounds updated for its guard pages.
const USE_STACKS = @import("builtin").os.tag != .windows and switch (arch) {
    .aarch64, .x86_64 => true,
    else => false,
};
comptime {
    if (USE_STACKS) assert(fiber.supported);
}

const Lane = if (USE_STACKS) struct {
    /// Mapped at the lane's first start, kept for the next coroutine on the lane, unmapped by
    /// shutdown. The lowest page is a guard.
    stack: []align(std.heap.page_size_min) u8 = &.{},
    /// The coroutine's registers while it is suspended.
    body: fiber.Context = undefined,
    /// The resumer's registers while the coroutine runs.
    caller: fiber.Context = undefined,
    /// The next free lane while this one is free.
    next_free: LaneId = .none,
} else struct {
    thread: std.Thread = undefined,
    go: std.Io.Semaphore = .{},
    back: std.Io.Semaphore = .{},
    /// The next free lane while this one is free.
    next_free: LaneId = .none,
};

/// What a new fiber's entry finds at the top of its stack.
const Start = extern struct {
    ev: *Eval,
    id: u32,
};

/// One coroutine. Kept as `std.MultiArrayList(Coroutine)` in `State.list`.
pub const Coroutine = struct {
    /// The body (none: the main coroutine coroutine.running gives).
    func: FuncId,
    status: Status = .suspended,
    /// Its stack or thread: none while not started or after its end.
    lane: LaneId = .none,
    /// resume's arguments in, yield's or the body's values out.
    xfer: []const Value = &.{},
    /// The body yielded or returned (else it failed with err or failure).
    ok: bool = false,
    /// The body ended.
    done: bool = false,
    /// The error a dead coroutine died with (close returns it once).
    err: Value = NIL,
    /// A host failure of the body (no memory from the system, the output failed): not a Lua
    /// error, resume passes it on.
    failure: ?Error = null,
    saved: Saved = .{},
};

/// The coroutines of a run (`Eval.co`).
pub const State = struct {
    /// Index 0 is reserved (CoId none).
    list: std.MultiArrayList(Coroutine) = .empty,
    /// The running coroutine (none: the main one).
    running: CoId = .none,
    /// What coroutine.running gives in the main one (made on first use).
    main: CoId = .none,
    /// Started and unfinished.
    live: u32 = 0,
    /// `CO_LIVE_MAX` lanes, allocated at the first start; they never move.
    lanes: []Lane = &.{},
    lanes_used: u32 = 0,
    free_lane: LaneId = .none,
    /// shutdown or close unwinds a suspended coroutine: its yield fails.
    killing: bool = false,
};

/// The strict handoff: the running side saves its registers in `old` and continues the side
/// saved in `new`. Returns when another handoff switches back to `old`.
inline fn hand_off(old: *fiber.Context, new: *fiber.Context) void {
    const s: fiber.Switch = .{ .old = old, .new = new };
    switch (arch) {
        // std.Io.fiber.contextSwitch's code with complete clobbers: its list names x30, which
        // LLVM does not take (it kept `ev` in x30 across the switch in ReleaseFast), and z
        // registers, which a target without SVE (Apple M4) may drop; this one names lr and the
        // v registers.
        .aarch64 => _ = asm volatile (
            \\ ldp x0, x2, [x1]
            \\ ldr x3, [x2, #16]
            \\ mov x4, sp
            \\ stp x4, fp, [x0]
            \\ adr x5, 0f
            \\ ldp x4, fp, [x2]
            \\ str x5, [x0, #16]
            \\ mov sp, x4
            \\ br x3
            \\0:
            : [received_message] "={x1}" (-> *const fiber.Switch),
            : [message_to_send] "{x1}" (&s),
            : AARCH64_SWITCH_CLOBBERS),
        else => _ = fiber.contextSwitch(&s),
    }
}

const AARCH64_SWITCH_CLOBBERS = clobbers: {
    const Clobbers = std.lang.assembly.Clobbers;
    @setEvalBranchQuota(20_000);
    // lr too: LLVM ignores the x30 name and kept a value in x30 across the switch
    var c: Clobbers = .{ .memory = true, .nzcv = true, .fpcr = true, .fpsr = true, .lr = true };
    for (0..31) |r| {
        if (r == 18 or r == 29) continue; // the platform register; fp is restored
        @field(c, std.fmt.comptimePrint("x{d}", .{r})) = true;
    }
    for (0..32) |r| @field(c, std.fmt.comptimePrint("v{d}", .{r})) = true;
    break :clobbers c;
};

pub fn setup(ev: *Eval) Error!void {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "coroutine", value.table_value(t));
    const fns = [_]struct { []const u8, value.Builtin }{
        .{ "create", lib_create },
        .{ "resume", lib_resume },
        .{ "yield", lib_yield },
        .{ "status", lib_status },
        .{ "wrap", lib_wrap },
        .{ "isyieldable", lib_isyieldable },
        .{ "running", lib_running },
        .{ "close", lib_close },
    };
    for (fns) |f| try lib.set_fn(ev, t, f[0], f[1]);
}

inline fn index(ev: *const Eval, id: CoId) usize {
    assert(id != .none);
    assert(@backingInt(id) < ev.co.list.len);
    return @backingInt(id);
}

fn co_value(id: CoId) Value {
    assert(id != .none);
    return .{ .kind = .thread, .u = .{ .co = id } };
}

fn new_co(ev: *Eval, f: FuncId, status: Status) Error!CoId {
    const s = &ev.co;
    if (s.list.len == 0) try s.list.append(ev.arena, .{ .func = .none, .status = .dead });
    const id: CoId = @fromBackingInt(@as(u32, @intCast(s.list.len)));
    // resume catches the body's errors as pcall does
    try s.list.append(ev.arena, .{ .func = f, .status = status, .saved = .{ .code = ev.code } });
    return id;
}

/// The running state goes to the coroutine, its state comes in.
fn swap(ev: *Eval, id: CoId) void {
    const saved = &ev.co.list.items(.saved)[index(ev, id)];
    std.mem.swap(eval.CallStack, &ev.cs, &saved.cs);
    std.mem.swap(u32, &ev.depth, &saved.depth);
    std.mem.swap(CodeId, &ev.code, &saved.code);
    std.mem.swap(std.ArrayList(xpcall.Msgh), &ev.msgh, &saved.msgh);
    std.mem.swap(u32, &ev.protected, &saved.protected);
}

/// A free lane for a new thread, or null when none is left.
fn take_lane(ev: *Eval) Error!?LaneId {
    const s = &ev.co;
    if (s.lanes.len == 0) {
        s.lanes = try ev.arena.alloc(Lane, CO_LIVE_MAX);
        for (s.lanes) |*l| l.* = .{};
    }
    if (s.free_lane != .none) {
        const l = s.free_lane;
        s.free_lane = s.lanes[@backingInt(l)].next_free;
        return l;
    }
    if (s.lanes_used >= s.lanes.len) return null;
    const l: LaneId = @fromBackingInt(s.lanes_used);
    s.lanes_used += 1;
    return l;
}

fn give_lane(ev: *Eval, l: LaneId) void {
    const s = &ev.co;
    assert(l != .none);
    s.lanes[@backingInt(l)].next_free = s.free_lane;
    s.free_lane = l;
}

/// The semaphores of the thread lanes only use the futex calls of this Io, real OS futexes; the
/// run's API takes no Io (engine.run), and the handoff needs nothing else from it.
fn sync_io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Starts coroutine `id`'s body on lane `l` and returns when it yields or ends. False: the
/// system has no stack or thread left (nothing ran).
fn lane_start(l: *Lane, ev: *Eval, id: CoId) bool {
    if (USE_STACKS) {
        if (!map_stack(l)) return false;
        l.body = start_context(l, ev, id);
        hand_off(&l.caller, &l.body);
    } else {
        const config: std.Thread.SpawnConfig = .{ .stack_size = THREAD_STACK_SIZE };
        l.thread = std.Thread.spawn(config, thread_main, .{ ev, id }) catch return false;
        l.back.waitUncancelable(sync_io());
    }
    return true;
}

/// Continues the suspended body on lane `l`; returns when it yields or ends.
fn lane_resume(l: *Lane) void {
    if (USE_STACKS) {
        hand_off(&l.caller, &l.body);
    } else {
        l.go.post(sync_io());
        l.back.waitUncancelable(sync_io());
    }
}

/// The body on lane `l` yields; returns when it is resumed.
fn lane_yield(l: *Lane) void {
    if (USE_STACKS) {
        hand_off(&l.body, &l.caller);
    } else {
        l.back.post(sync_io());
        l.go.waitUncancelable(sync_io());
    }
}

/// The body on lane `l` ended: its thread ends (a stack stays mapped for the lane's next start).
fn lane_end(l: *Lane) void {
    if (!USE_STACKS) l.thread.join();
}

/// The thread of a thread lane: the body, then control back to the resumer.
fn thread_main(ev: *Eval, id: CoId) void {
    body_main(ev, id);
    ev.co.lanes[@backingInt(ev.co.list.items(.lane)[index(ev, id)])].back.post(sync_io());
}

/// Maps a lane's stack with a guard page at its low end. False: the system has no memory left.
fn map_stack(lane: *Lane) bool {
    if (lane.stack.len != 0) return true;
    const stack = std.posix.mmap(
        null,
        THREAD_STACK_SIZE,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    ) catch return false;
    if (std.c.mprotect(stack.ptr, std.heap.page_size_min, .{}) != 0) {
        std.posix.munmap(stack);
        return false;
    }
    lane.stack = stack;
    return true;
}

/// The registers of a fiber that starts `fiber_main(ev, id)` at the top of the lane's stack.
fn start_context(lane: *Lane, ev: *Eval, id: CoId) fiber.Context {
    const top = @intFromPtr(lane.stack.ptr) + lane.stack.len - @sizeOf(Start);
    const start: *Start = @ptrFromInt(std.mem.alignBackward(usize, top, 16));
    start.* = .{ .ev = ev, .id = @backingInt(id) };
    return switch (arch) {
        .aarch64 => .{ .sp = @intFromPtr(start), .fp = 0, .pc = @intFromPtr(&fiber_entry) },
        .x86_64 => .{ .rsp = @intFromPtr(start) - 8, .rbp = 0, .rip = @intFromPtr(&fiber_entry) },
        else => @compileError("no stack switch for " ++ @tagName(arch)),
    };
}

/// A new fiber's first instruction: the `Start` at the stack top becomes fiber_main's argument
/// (as std.Io.Dispatch's AsyncClosure.entry).
fn fiber_entry() callconv(.naked) void {
    switch (arch) {
        .aarch64 => asm volatile (
            \\ mov x0, sp
            \\ b %[call]
            :
            : [call] "X" (&fiber_main),
        ),
        .x86_64 => asm volatile (
            \\ leaq 8(%%rsp), %%rdi
            \\ jmp %[call:P]
            :
            : [call] "X" (&fiber_main),
        ),
        else => @compileError("no stack switch for " ++ @tagName(arch)),
    }
}

/// The first frame of a stack lane: the body, then control back to the resumer for good.
fn fiber_main(start: *const Start) callconv(.c) noreturn {
    const ev = start.ev;
    const id: CoId = @fromBackingInt(start.id);
    body_main(ev, id);
    const lane = &ev.co.lanes[@backingInt(ev.co.list.items(.lane)[index(ev, id)])];
    hand_off(&lane.body, &lane.caller);
    unreachable; // an ended fiber is never resumed: the next start makes a new context
}

/// The body from its first resume to its end, on the coroutine's own
/// stack. `ev` lives for the whole run and the body ends before the run does (shutdown unwinds
/// it).
fn body_main(ev: *Eval, id: CoId) void {
    const i = index(ev, id);
    const f = ev.co.list.items(.func)[i];
    const args = ev.co.list.items(.xfer)[i];
    if (eval.call_function(ev, f, args)) |r| {
        // the results may be a built-in's ret_buf, which moves with the call stack
        if (ev.arena.dupe(Value, r)) |x| {
            ev.co.list.items(.xfer)[i] = x;
            ev.co.list.items(.ok)[i] = true;
        } else |e| {
            ev.co.list.items(.failure)[i] = e;
            ev.co.list.items(.ok)[i] = false;
        }
    } else |e| {
        ev.co.list.items(.ok)[i] = false;
        if (e == error.LuaError) ev.co.list.items(.err)[i] = ev.err else ev.co.list.items(
            .failure,
        )[i] = e;
    }
    ev.co.list.items(.done)[i] = true;
}

/// Runs the coroutine until it yields or ends. error.LuaError: ev.err
/// is the error (the coroutine's, or one of resume's own).
fn resume_co(ev: *Eval, id: CoId, args: []const Value) Error![]const Value {
    const s = &ev.co;
    const i = index(ev, id);
    const st = s.list.items(.status)[i];
    if (st != .suspended) {
        return eval.throw(
            ev,
            if (st == .dead) "cannot resume dead coroutine" else "cannot resume non-suspended " ++
                "coroutine",
        );
    }
    if (ev.depth >= eval.CALL_DEPTH_MAX) return eval.throw(ev, "C stack overflow");
    const started = s.list.items(.lane)[i] != .none;
    if (!started and s.live >= CO_LIVE_MAX) {
        return eval.throw(
            ev,
            std.fmt.comptimePrint(
                "too many unfinished coroutines (at most {d} at once)",
                .{CO_LIVE_MAX},
            ),
        );
    }
    const xfer = try ev.arena.dupe(Value, args);
    const lane: LaneId = if (started) s.list.items(.lane)[i] else try take_lane(ev) orelse
        return eval.throw(ev, "cannot start a coroutine: the system has no thread left");
    const prev = s.running;
    if (prev != .none) s.list.items(.status)[index(ev, prev)] = .normal;
    s.list.items(.status)[i] = .running;
    s.list.items(.xfer)[i] = xfer;
    s.running = id;
    swap(ev, id);
    const l = &s.lanes[@backingInt(lane)];
    if (started) {
        lane_resume(l);
    } else {
        s.list.items(.lane)[i] = lane;
        s.live += 1;
        if (!lane_start(l, ev, id)) {
            @branchHint(.cold);
            // the system has no stack or thread left: resume fails as it came, not waiting for
            // a body that never runs
            s.live -= 1;
            s.list.items(.lane)[i] = .none;
            give_lane(ev, lane);
            swap(ev, id);
            s.running = prev;
            if (prev != .none) s.list.items(.status)[index(ev, prev)] = .running;
            s.list.items(.status)[i] = .suspended;
            return eval.throw(ev, "cannot start a coroutine: the system has no thread left");
        }
    }
    swap(ev, id);
    s.running = prev;
    if (prev != .none) s.list.items(.status)[index(ev, prev)] = .running;
    s.list.items(.status)[i] = .suspended;
    if (s.list.items(.done)[i]) end(ev, id);
    if (s.list.items(.failure)[i]) |e| return e;
    if (!s.list.items(.ok)[i]) {
        ev.err = s.list.items(.err)[i];
        return error.LuaError;
    }
    return s.list.items(.xfer)[i];
}

/// The body ended; its lane (and stack) is free.
fn end(ev: *Eval, id: CoId) void {
    const s = &ev.co;
    const i = index(ev, id);
    const lane = s.list.items(.lane)[i];
    assert(lane != .none);
    lane_end(&s.lanes[@backingInt(lane)]);
    give_lane(ev, lane);
    s.list.items(.lane)[i] = .none;
    s.list.items(.status)[i] = .dead;
    assert(s.live > 0);
    s.live -= 1;
}

/// Unwinds a suspended coroutine without running Lua code. Its yield
/// fails as an engine limit: pcall does not catch it and
/// no `__close` runs; the values to close stay for coroutine.close.
fn kill(ev: *Eval, id: CoId) void {
    const s = &ev.co;
    const i = index(ev, id);
    const lane = s.list.items(.lane)[i];
    assert(lane != .none);
    const unsupported = ev.unsupported;
    const err = ev.err;
    const prev = s.running;
    ev.unsupported = true;
    s.killing = true;
    s.running = id;
    swap(ev, id);
    lane_resume(&s.lanes[@backingInt(lane)]);
    swap(ev, id);
    ev.unsupported = unsupported;
    ev.err = err;
    s.running = prev;
    s.killing = false;
    assert(s.list.items(.done)[i]);
    s.list.items(.ok)[i] = true;
    s.list.items(.err)[i] = NIL;
    s.list.items(.failure)[i] = null;
    end(ev, id);
}

/// The run's end; each suspended coroutine's body ends and the
/// stacks are unmapped. Called by engine.run before the run arena goes.
pub fn shutdown(ev: *Eval) void {
    const s = &ev.co;
    assert(s.running == .none);
    // Bounded by the list: a kill starts no coroutine.
    for (@min(1, s.list.len)..s.list.len) |i| {
        if (s.list.items(.lane)[i] != .none) kill(ev, @fromBackingInt(@as(u32, @intCast(i))));
    }
    assert(s.live == 0);
    if (!USE_STACKS) return;
    for (s.lanes[0..s.lanes_used]) |*l| {
        if (l.stack.len != 0) std.posix.munmap(l.stack);
        l.stack = &.{};
    }
}

/// A dead or killed coroutine's values to close, closed by the
/// caller (coroutine.close, coroutine.wrap's error).
fn close_pending(ev: *Eval, id: CoId, err: Value, failed: bool) Error!close.Closed {
    const i = index(ev, id);
    const pending = ev.co.list.items(.saved)[i].cs.tbc.items;
    if (pending.len == 0) return .{ .err = err, .failed = failed };
    const base = ev.cs.tbc.items.len;
    try ev.cs.tbc.appendSlice(ev.arena, pending);
    ev.co.list.items(.saved)[i].cs.tbc.clearRetainingCapacity();
    return close.tbc_close(ev, base, err, failed);
}

fn co_arg(ev: *Eval, args: []const Value, name: []const u8) Error!CoId {
    const v = lib.arg(args, 0);
    if (v.kind != .thread) return lib.type_error(ev, args, 0, name, "thread");
    return v.u.co;
}

fn status_of(ev: *const Eval, id: CoId) Status {
    if (id == ev.co.main) return if (ev.co.running == .none) .running else .normal;
    return ev.co.list.items(.status)[index(ev, id)];
}

fn lib_create(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const fv = lib.arg(args, 0);
    if (fv.kind != .function) return lib.type_error(ev, args, 0, "create", "function");
    return lib.ret1(ev, co_value(try new_co(ev, fv.u.func, .suspended)));
}

fn lib_resume(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const id = try co_arg(ev, args, "resume");
    const r = resume_co(ev, id, args[1..]) catch |e| {
        if (e != error.LuaError or ev.unsupported) return e; // the engine's own limits
        const err = ev.err;
        ev.err = NIL;
        return lib.ret2(ev, value.FALSE, err);
    };
    if (ev.unsupported) return error.LuaError;
    const out = try ev.arena.alloc(Value, r.len + 1);
    out[0] = value.TRUE;
    @memcpy(out[1..], r);
    return out;
}

fn lib_yield(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const s = &ev.co;
    const id = s.running;
    if (id == .none) return eval.throw(ev, "attempt to yield from outside a coroutine");
    const xfer = try ev.arena.dupe(Value, args);
    const i = index(ev, id);
    s.list.items(.xfer)[i] = xfer;
    s.list.items(.ok)[i] = true;
    lane_yield(&s.lanes[@backingInt(s.list.items(.lane)[i])]);
    if (s.killing) {
        assert(ev.unsupported);
        return error.LuaError;
    }
    return s.list.items(.xfer)[i];
}

fn lib_status(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const id = try co_arg(ev, args, "status");
    const name = STATUS_NAMES[@backingInt(status_of(ev, id))];
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, name));
}

fn lib_wrap(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const fv = lib.arg(args, 0);
    if (fv.kind != .function) return lib.type_error(ev, args, 0, "wrap", "function");
    const id = try new_co(ev, fv.u.func, .suspended);
    const w = try lib.builtin(ev, "wrap", wrap_call);
    const vals = try ev.arena.alloc(Value, 1);
    vals[0] = co_value(id);
    ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(w.u.func))] = vals;
    return lib.ret1(ev, w);
}

/// Resume, with an error raised again; a string error gets the
/// caller's position (auxwrap).
fn wrap_call(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const id = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))][0].u.co;
    const from_lua = ev.builtin_lua;
    const r = resume_co(ev, id, args) catch |e| {
        if (e != error.LuaError or ev.unsupported) return e;
        const i = index(ev, id);
        if (ev.co.list.items(.status)[i] == .dead) {
            // the error is raised here: close then finds a dead coroutine without one
            ev.co.list.items(.err)[i] = NIL;
            const closed = try close_pending(ev, id, ev.err, true);
            if (ev.unsupported) return error.LuaError;
            ev.err = closed.err;
        }
        if (from_lua and ev.err.kind == .string) {
            return eval.rt_error(ev, eval.current_line(ev), value.as_str(&ev.o, ev.err));
        }
        return error.LuaError;
    };
    if (ev.unsupported) return error.LuaError;
    return r;
}

fn lib_isyieldable(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len > 0) {
        const id = try co_arg(ev, args, "isyieldable");
        return lib.ret1(ev, value.bool_value(id != ev.co.main));
    }
    return lib.ret1(ev, value.bool_value(ev.co.running != .none));
}

fn lib_running(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    _ = args;
    if (ev.co.running != .none) return lib.ret2(ev, co_value(ev.co.running), value.FALSE);
    if (ev.co.main == .none) ev.co.main = try new_co(ev, .none, .running);
    return lib.ret2(ev, co_value(ev.co.main), value.TRUE);
}

fn lib_close(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const id = try co_arg(ev, args, "close");
    const st = status_of(ev, id);
    const i = index(ev, id);
    switch (st) {
        .running, .normal => return eval.rt_errorf(
            ev,
            eval.current_line(ev),
            "cannot close a {s} coroutine",
            .{STATUS_NAMES[@backingInt(st)]},
        ),
        .suspended => {
            if (ev.co.list.items(.lane)[i] != .none) kill(ev, id);
            ev.co.list.items(.status)[i] = .dead;
        },
        .dead => {},
    }
    const err = ev.co.list.items(.err)[i];
    const closed = try close_pending(ev, id, err, err.kind != .nil);
    ev.co.list.items(.err)[i] = NIL;
    if (ev.unsupported) return error.LuaError;
    if (closed.failed) return lib.ret2(ev, value.FALSE, closed.err);
    return lib.ret1(ev, value.TRUE);
}

const testing = std.testing;

fn expect_run(source: []const u8, expected: []const u8) !void {
    const engine = @import("engine.zig");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var console: std.Io.Writer.Allocating = .init(testing.allocator);
    defer console.deinit();
    _ = try engine.run_to(testing.allocator, source, &out.writer, &console.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "coroutines hand off, fail, close and end with the run" {
    // Goal: the handoff, the error texts and the run's end. Method: scripts through engine.run
    // with the leak-checking allocator; the last coroutines stay suspended, so the run's end
    // must unwind and join their threads (no hang, no leak).
    try expect_run(
        \\local co = coroutine.create(function(a) local b = coroutine.yield(a + 1) return b * 2 end)
        \\print(coroutine.resume(co, 1)) print(coroutine.resume(co, 5)) print(coroutine.resume(co))
        \\local w = coroutine.wrap(function() error("boom") end)
        \\print(pcall(w))
        \\local mt = {__close = function(_, e) print("closed", e) end}
        \\local p = coroutine.create(function() local x <close> = setmetatable({}, mt) coroutine.yield() end)
        \\coroutine.resume(p) print(coroutine.close(p), coroutine.status(p))
        \\print(pcall(coroutine.yield))
        \\local left = coroutine.wrap(function() local x <close> = setmetatable({}, mt) coroutine.yield(1) end)
        \\print(left(), select(2, coroutine.running()))
    ,
        \\true 2
        \\true 10
        \\false cannot resume dead coroutine
        \\false [string "codemode"]:3: boom
        \\closed nil
        \\true dead
        \\false attempt to yield from outside a coroutine
        \\1 true
        \\
    );
}
test "deep recursion and errors inside nested coroutines" {
    // Goal: a body on its own stack keeps the call depth limit and the error paths. Method: a
    // recursion past CALL_DEPTH_MAX inside a coroutine (the stack overflow text, no crash) and
    // errors raised inside nested resumes; the expected text is the engine's output.
    try expect_run(
        \\local function deep(n) return deep(n + 1) + 1 end
        \\local co = coroutine.create(function() return deep(1) end)
        \\print(coroutine.resume(co))
        \\print(coroutine.status(co))
        \\local inner = coroutine.create(function() coroutine.yield(1) error("inner boom") end)
        \\local outer = coroutine.wrap(function()
        \\  print(coroutine.resume(inner))
        \\  print(coroutine.resume(inner))
        \\  local w = coroutine.wrap(function() error({code = 7}) end)
        \\  local ok, e = pcall(w)
        \\  print(ok, type(e), e.code)
        \\  local nest = coroutine.wrap(function()
        \\    local c2 = coroutine.wrap(function() local t = nil; return t.x end)
        \\    return c2()
        \\  end)
        \\  print(pcall(nest))
        \\  return "outer done"
        \\end)
        \\print(outer())
        \\print(coroutine.resume(coroutine.create(function() local c = coroutine.create(function() return deep(1) end) local ok, e = coroutine.resume(c) error(e, 0) end)))
    ,
        \\false [string "codemode"]:1: stack overflow
        \\dead
        \\true 1
        \\false [string "codemode"]:5: inner boom
        \\false table 7
        \\false [string "codemode"]:14: [string "codemode"]:13: attempt to index a nil value (local 't')
        \\outer done
        \\false [string "codemode"]:1: stack overflow
        \\
    );
}
