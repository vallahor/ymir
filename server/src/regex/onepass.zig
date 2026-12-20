//! OnePass deterministic engine for unambiguous anchored patterns (`^...`).
//! Compiled once into the `Program` arena; executes in a single pass with zero heap allocations,
//! zero thread queues, and in-place capture updates. Non-ASCII inputs in unicode mode fall back
//! cleanly to BitState / Pike VM.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pike = @import("pike.zig");

const ENDIAN = builtin.cpu.arch.endian();
const Opcode = pike.Opcode;
const Program = pike.Program;
const Saved = pike.Saved;
const RunResult = pike.RunResult;

pub const MAX_STATES = 96;
const ASCII_LEN = 128;
const INVALID_STATE: u8 = 0xFF;

pub const Transition = struct {
    next: u8 = INVALID_STATE,
    /// Bit `k` set => record current byte position into capture slot `k` before advancing.
    saves: u32 = 0,
};

pub const State = struct {
    /// Deterministic transition for ASCII byte `b` (`0..127`).
    next: [ASCII_LEN]Transition = @splat(.{}),
    /// True when reaching this state can accept immediately (e.g. `.match` or `.assert_end` at EOF).
    can_match_any: bool = false,
    can_match_eof: bool = false,
    match_saves: u32 = 0,
    eof_saves: u32 = 0,
};

pub const OnePass = struct {
    states: []const State,
    start: u8,
};

/// Attempts to compile `p` into a `OnePass` table in `arena`. Returns `null` if `p` is not
/// anchored at start, contains lookarounds/complex assertions, or has any ambiguous branch.
pub fn compile(arena: Allocator, p: *const Program) Allocator.Error!?OnePass {
    if (p.lookarounds.len != 0) return null;
    if (p.code.len == 0 or p.code.len > 512) return null;
    if (p.save_top >= 32) return null;

    // Require start anchor at entry: either `assert_start` or `save 0; assert_start`.
    const code = p.code;
    var entry_pc: usize = 0;
    var entry_saves: u32 = 0;
    if (code[0] == @backingInt(Opcode.save) and code[1] == 0 and code.len >= 3 and
        code[2] == @backingInt(Opcode.assert_start))
    {
        entry_saves = 1 << 0;
        entry_pc = 3;
    } else if (code[0] == @backingInt(Opcode.assert_start)) {
        entry_pc = 1;
    } else {
        return null;
    }

    // Map bytecode PCs that act as OnePass state roots to compact state indices `0..MAX_STATES-1`.
    var pc_to_state: [512]u8 = @splat(INVALID_STATE);
    var state_pcs: [MAX_STATES]u16 = undefined;
    var states: [MAX_STATES]State = undefined;
    var state_count: usize = 0;

    // Seed state 0 at entry_pc (recording any initial save 0 in its outgoing transitions).
    const start_id = add_state(&pc_to_state, &state_pcs, &states, &state_count, entry_pc) orelse return null;

    var idx: usize = 0;
    while (idx < state_count) : (idx += 1) {
        const root_pc = state_pcs[idx];
        const init_saves: u32 = if (idx == 0) entry_saves else 0;
        var st: State = .{};
        const ok = explore_epsilon(
            p,
            root_pc,
            init_saves,
            &st,
            &pc_to_state,
            &state_pcs,
            &states,
            &state_count,
        );
        if (!ok) return null;
        states[idx] = st;
    }

    const out_states = try arena.dupe(State, states[0..state_count]);
    return .{
        .states = out_states,
        .start = start_id,
    };
}

fn add_state(
    pc_to_state: *[512]u8,
    state_pcs: *[MAX_STATES]u16,
    states: *[MAX_STATES]State,
    state_count: *usize,
    pc: usize,
) ?u8 {
    if (pc >= 512) return null;
    if (pc_to_state[pc] != INVALID_STATE) return pc_to_state[pc];
    if (state_count.* >= MAX_STATES) return null;
    const id: u8 = @intCast(state_count.*);
    pc_to_state[pc] = id;
    state_pcs[id] = @intCast(pc);
    states[id] = .{};
    state_count.* += 1;
    return id;
}

const EpsFrame = struct {
    pc: u16,
    saves: u32,
    need_eof: bool,
};

fn explore_epsilon(
    p: *const Program,
    root_pc: usize,
    init_saves: u32,
    st: *State,
    pc_to_state: *[512]u8,
    state_pcs: *[MAX_STATES]u16,
    states: *[MAX_STATES]State,
    state_count: *usize,
) bool {
    const code = p.code;
    var stack: [64]EpsFrame = undefined;
    var sp_top: usize = 0;
    var seen_pc: [512]bool = @splat(false);

    stack[0] = .{ .pc = @intCast(root_pc), .saves = init_saves, .need_eof = false };
    sp_top = 1;

    while (sp_top > 0) {
        sp_top -= 1;
        const fr = stack[sp_top];
        const pc: usize = fr.pc;
        if (pc >= code.len) return false;
        // Re-visiting the same PC in one epsilon closure means an epsilon cycle -> not one-pass.
        if (seen_pc[pc]) return false;
        seen_pc[pc] = true;

        const op: Opcode = @fromBackingInt(code[pc]);
        switch (op) {
            .jump => {
                const target = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                if (sp_top >= stack.len) return false;
                stack[sp_top] = .{ .pc = target, .saves = fr.saves, .need_eof = fr.need_eof };
                sp_top += 1;
            },
            .split => {
                const x = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                const y = std.mem.readInt(u16, code[pc + 3 ..][0..2], ENDIAN);
                if (sp_top + 2 > stack.len) return false;
                stack[sp_top] = .{ .pc = y, .saves = fr.saves, .need_eof = fr.need_eof };
                stack[sp_top + 1] = .{ .pc = x, .saves = fr.saves, .need_eof = fr.need_eof };
                sp_top += 2;
            },
            .save => {
                const slot = code[pc + 1];
                if (slot >= 32) return false;
                const next_saves = fr.saves | (@as(u32, 1) << @intCast(slot));
                if (sp_top >= stack.len) return false;
                stack[sp_top] = .{ .pc = @intCast(pc + 2), .saves = next_saves, .need_eof = fr.need_eof };
                sp_top += 1;
            },
            .assert_end => {
                if (sp_top >= stack.len) return false;
                stack[sp_top] = .{ .pc = @intCast(pc + 1), .saves = fr.saves, .need_eof = true };
                sp_top += 1;
            },
            .match, .match_and_exit => {
                if (fr.need_eof) {
                    if (st.can_match_eof or st.can_match_any) return false;
                    st.can_match_eof = true;
                    st.eof_saves = fr.saves;
                } else {
                    if (st.can_match_any or st.can_match_eof) return false;
                    st.can_match_any = true;
                    st.match_saves = fr.saves;
                }
            },
            .byte => {
                if (fr.need_eof) continue; // impossible to consume after EOF
                const b = code[pc + 1];
                if (b >= ASCII_LEN) return false;
                const next_id = add_state(pc_to_state, state_pcs, states, state_count, pc + 2) orelse return false;
                if (!set_transition(st, b, next_id, fr.saves)) return false;
            },
            .code_point => {
                if (fr.need_eof) continue;
                const r = std.mem.readInt(i32, code[pc + 1 ..][0..4], ENDIAN);
                if (r < 0 or r >= ASCII_LEN) return false;
                const next_id = add_state(pc_to_state, state_pcs, states, state_count, pc + 5) orelse return false;
                if (!set_transition(st, @intCast(r), next_id, fr.saves)) return false;
            },
            .code_point_class, .code_point_class_negated => {
                if (fr.need_eof) continue;
                const negated = op == .code_point_class_negated;
                const idx = code[pc + 1];
                const next_id = add_state(pc_to_state, state_pcs, states, state_count, pc + 2) orelse return false;
                for (0..ASCII_LEN) |b| {
                    if (pike.class_has_cp(p, idx, @intCast(b)) != negated) {
                        if (!set_transition(st, @intCast(b), next_id, fr.saves)) return false;
                    }
                }
            },
            .wildcard => {
                if (fr.need_eof) continue;
                const next_id = add_state(pc_to_state, state_pcs, states, state_count, pc + 1) orelse return false;
                for (0..ASCII_LEN) |b| {
                    if (!set_transition(st, @intCast(b), next_id, fr.saves)) return false;
                }
            },
            // Assertions or opcodes not handled by the ASCII OnePass table bail out cleanly.
            .assert_start,
            .assert_begin_line,
            .assert_end_line,
            .assert_word_boundary,
            .assert_non_word_boundary,
            .wait_for_byte,
            .wait_for_code_point,
            .wait_for_code_point_class,
            .wait_for_code_point_class_negated,
            .match_all_and_escape,
            .assert_lookaround,
            => return false,
        }
    }

    // If a state can both match unconditionally (not EOF-only) AND consume some byte, then
    // leftmost-first vs greedy choice depends on branch order (e.g. `a?` vs `a??`): reject
    // to keep the OnePass table strictly unambiguous.
    if (st.can_match_any) {
        for (st.next) |tr| {
            if (tr.next != INVALID_STATE) return false;
        }
    }
    return true;
}

inline fn set_transition(st: *State, b: u8, next_id: u8, saves: u32) bool {
    const cur = st.next[b];
    if (cur.next != INVALID_STATE) return false; // ambiguous byte!
    st.next[b] = .{ .next = next_id, .saves = saves };
    return true;
}

inline fn apply_saves(saved: *Saved, mask_in: u32, pos: usize) void {
    var mask = mask_in;
    while (mask != 0) : (mask &= mask - 1) {
        const slot: usize = @ctz(mask);
        if (slot < saved.len) saved[slot] = @intCast(pos);
    }
}

/// Executes `op` on `memory` anchored at `pos == 0`. Returns `null` if a non-ASCII byte is
/// encountered (caller falls back to BitState / Pike VM).
pub fn run(op: *const OnePass, no_capture: bool, memory: []const u8) ?RunResult {
    var saved: Saved = @splat(-1);
    var state_id: u8 = op.start;
    var sp: usize = 0;

    while (true) {
        const st = &op.states[state_id];
        if (st.can_match_any) {
            if (!no_capture) apply_saves(&saved, st.match_saves, sp);
            return .{ .matched = true, .saved = saved, .stop = sp };
        }
        if (sp == memory.len) {
            if (st.can_match_eof) {
                if (!no_capture) apply_saves(&saved, st.eof_saves, sp);
                return .{ .matched = true, .saved = saved, .stop = sp };
            }
            return .{ .matched = false, .saved = @splat(-1), .stop = sp };
        }
        const b = memory[sp];
        if (b >= ASCII_LEN) return null; // non-ASCII: let full engine handle UTF-8 / byte mode
        const tr = st.next[b];
        if (tr.next == INVALID_STATE) {
            return .{ .matched = false, .saved = @splat(-1), .stop = sp };
        }
        if (!no_capture and tr.saves != 0) apply_saves(&saved, tr.saves, sp);
        state_id = tr.next;
        sp += 1;
    }
}
