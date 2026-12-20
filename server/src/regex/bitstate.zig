//! Linear-time BitState bounded backtracker (`O(m * n)`), ported conceptually from RE2/Go.
//! Uses an explicit iterative job stack (no recursion) with in-place save/restore records
//! (zero `Saved` array copies) and a `(pc, pos)` visited bitmap reused across runs.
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

/// Maximum bytecode length eligible for BitState.
pub const MAX_CODE = 512;
/// Maximum `(code.len * (span + 1))` visited bits (256 Ki bits = 32 KiB, fits in L1/L2 cache).
pub const MAX_BITS: usize = 256 * 1024;
/// Maximum explicit DFS stack depth (bounds memory even on adversarial patterns).
pub const MAX_JOBS: usize = 16 * 1024;

pub const JobKind = enum(u8) {
    visit,
    restore_save,
};

pub const Job = struct {
    kind: JobKind,
    slot: u8 = 0,
    pc: u32 = 0,
    pos: u32 = 0,
    prev_val: i64 = -1,
};

/// Reusable scratch buffers owned by `pike.Machine`. Allocated lazily on first BitState run.
pub const Scratch = struct {
    visited: std.ArrayList(u64) = .empty,
    jobs: std.ArrayList(Job) = .empty,

    pub fn deinit(s: *Scratch, gpa: Allocator) void {
        s.visited.deinit(gpa);
        s.jobs.deinit(gpa);
        s.* = undefined;
    }

    fn reset(s: *Scratch, gpa: Allocator, total_bits: usize) Allocator.Error!void {
        const words = (total_bits + 63) / 64;
        try s.visited.resize(gpa, @max(1, words));
        @memset(s.visited.items, 0);
        s.jobs.clearRetainingCapacity();
    }
};

/// True when `p` and `memory[pos..]` qualify for bounded BitState execution.
pub fn eligible(p: *const Program, memory_len: usize, pos: usize) bool {
    if (p.lookarounds.len != 0) return false;
    if (p.code.len == 0 or p.code.len > MAX_CODE) return false;
    if (pos > memory_len) return false;
    const span = memory_len - pos + 1;
    if (span > MAX_BITS / p.code.len) return false;
    return true;
}

inline fn mark_visited(visited: []u64, stride: usize, pc: usize, rel_pos: usize) bool {
    const bit_idx = pc * stride + rel_pos;
    const word = bit_idx >> 6;
    const mask = @as(u64, 1) << @intCast(bit_idx & 63);
    if (visited[word] & mask != 0) return false;
    visited[word] |= mask;
    return true;
}

/// Runs `p` on `memory` starting at `pos` with leftmost-first semantics identical to `run_pike`.
/// Returns `null` if the explicit stack hits `MAX_JOBS` (caller falls back to `run_pike`).
pub fn run(
    gpa: Allocator,
    scratch: *Scratch,
    p: *const Program,
    memory: []const u8,
    pos: usize,
    unicode: bool,
) Allocator.Error!?RunResult {
    assert(eligible(p, memory.len, pos));
    const stride = memory.len - pos + 1;
    const total_bits = p.code.len * stride;
    try scratch.reset(gpa, total_bits);

    const code = p.code;
    const visited = scratch.visited.items;
    var cap: Saved = @splat(-1);

    try scratch.jobs.append(gpa, .{
        .kind = .visit,
        .pc = 0,
        .pos = @intCast(pos),
    });

    while (scratch.jobs.pop()) |job| {
        if (job.kind == .restore_save) {
            cap[job.slot] = job.prev_val;
            continue;
        }
        var pc: usize = job.pc;
        var sp: usize = job.pos;

        // Inner epsilon/linear advance loop avoids unnecessary job push/pop overhead.
        step: while (true) {
            if (!mark_visited(visited, stride, pc, sp - pos)) break :step;
            const op: Opcode = @fromBackingInt(code[pc]);
            switch (op) {
                .match, .match_and_exit => {
                    return .{
                        .matched = true,
                        .saved = if (p.no_capture) @splat(-1) else cap,
                        .stop = sp,
                    };
                },
                .jump => {
                    pc = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                    continue :step;
                },
                .split => {
                    const x = std.mem.readInt(u16, code[pc + 1 ..][0..2], ENDIAN);
                    const y = std.mem.readInt(u16, code[pc + 3 ..][0..2], ENDIAN);
                    if (scratch.jobs.items.len >= MAX_JOBS) return null;
                    try scratch.jobs.append(gpa, .{
                        .kind = .visit,
                        .pc = y,
                        .pos = @intCast(sp),
                    });
                    pc = x;
                    continue :step;
                },
                .save => {
                    const slot = code[pc + 1];
                    if (scratch.jobs.items.len >= MAX_JOBS) return null;
                    try scratch.jobs.append(gpa, .{
                        .kind = .restore_save,
                        .slot = slot,
                        .prev_val = cap[slot],
                    });
                    cap[slot] = @intCast(sp);
                    pc += 2;
                    continue :step;
                },
                .assert_start => {
                    if (sp != 0) break :step;
                    pc += 1;
                    continue :step;
                },
                .assert_end => {
                    if (sp != memory.len) break :step;
                    pc += 1;
                    continue :step;
                },
                .assert_begin_line => {
                    if (sp != 0 and memory[sp - 1] != '\n') break :step;
                    pc += 1;
                    continue :step;
                },
                .assert_end_line => {
                    if (sp != memory.len and memory[sp] != '\n') break :step;
                    pc += 1;
                    continue :step;
                },
                .assert_word_boundary, .assert_non_word_boundary => {
                    const left = sp > 0 and pike.is_word_class(pike.decode_prev_cp(memory, sp, unicode));
                    const right = sp < memory.len and pike.is_word_class(pike.decode_at_cp(memory, sp, unicode).r);
                    if ((left != right) != (op == .assert_word_boundary)) break :step;
                    pc += 1;
                    continue :step;
                },
                .byte => {
                    if (sp >= memory.len) break :step;
                    const d = pike.decode_at_cp(memory, sp, unicode);
                    if (d.r != code[pc + 1]) break :step;
                    sp += d.size;
                    pc += 2;
                    continue :step;
                },
                .code_point => {
                    if (sp >= memory.len) break :step;
                    const d = pike.decode_at_cp(memory, sp, unicode);
                    if (d.r != std.mem.readInt(i32, code[pc + 1 ..][0..4], ENDIAN)) break :step;
                    sp += d.size;
                    pc += 5;
                    continue :step;
                },
                .code_point_class => {
                    if (sp >= memory.len) break :step;
                    const d = pike.decode_at_cp(memory, sp, unicode);
                    if (!pike.class_has_cp(p, code[pc + 1], d.r)) break :step;
                    sp += d.size;
                    pc += 2;
                    continue :step;
                },
                .code_point_class_negated => {
                    if (sp >= memory.len) break :step;
                    const d = pike.decode_at_cp(memory, sp, unicode);
                    if (pike.class_has_cp(p, code[pc + 1], d.r)) break :step;
                    sp += d.size;
                    pc += 2;
                    continue :step;
                },
                .wildcard => {
                    if (sp >= memory.len) break :step;
                    const d = pike.decode_at_cp(memory, sp, unicode);
                    sp += d.size;
                    pc += 1;
                    continue :step;
                },
                .wait_for_byte,
                .wait_for_code_point,
                .wait_for_code_point_class,
                .wait_for_code_point_class_negated,
                => {
                    if (sp >= memory.len) break :step;
                    // Fast-forward to next candidate byte via SIMD ByteSet when aligned on a lead byte.
                    if (pc == 0 and p.facts.skip.on and (!unicode or (memory[sp] & 0xC0) != 0x80)) {
                        const next_cand = if (p.facts.prefix.len > 0)
                            find_prefix(p, memory, sp)
                        else
                            p.facts.skip.find(memory, sp);
                        sp = next_cand orelse break :step;
                    }
                    if (sp >= memory.len) break :step;
                    const d = pike.decode_at_cp(memory, sp, unicode);
                    if (sp + d.size < memory.len) {
                        if (scratch.jobs.items.len >= MAX_JOBS) return null;
                        try scratch.jobs.append(gpa, .{
                            .kind = .visit,
                            .pc = @intCast(pc),
                            .pos = @intCast(sp + d.size),
                        });
                    }
                    if (!pike.wait_passes_cp(p, op, pc, d.r)) break :step;
                    pc += pike.op_size_of(op);
                    continue :step;
                },
                .match_all_and_escape => {
                    if (pike.escape_at(p, pc + 1, cap, memory.len)) |saved| {
                        return .{
                            .matched = true,
                            .saved = if (p.no_capture) @splat(-1) else saved,
                            .stop = memory.len,
                        };
                    }
                    break :step;
                },
                .assert_lookaround => unreachable, // excluded by eligible()
            }
        }
    }

    return .{
        .matched = false,
        .saved = @splat(-1),
        .stop = memory.len,
    };
}

fn find_prefix(p: *const Program, memory: []const u8, from: usize) ?usize {
    const prefix = p.facts.prefix;
    var i = from;
    while (p.facts.skip.find(memory, i)) |s| {
        if (std.mem.startsWith(u8, memory[s..], prefix)) return s;
        i = s + 1;
    }
    return null;
}
