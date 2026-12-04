//! Bounded samples from one producer. A full buffer preserves its prefix.
const Trace = @This();
const std = @import("std");

pub const RECORDS_MAX = 256;
pub const Action = enum { input, session_switch, scroll, tool_row_open, changes };
pub const Phase = enum {
    action,
    frame,
    request,
    turn_start,
    turn_end,
    tool_start,
    tool_end,
    db,
    diff,
};
pub const ActionId = enum(u32) { none = 0, _ };
pub const Record = struct {
    phase: Phase,
    kind: Action = .input,
    action: ActionId,
    request: u32 = 0,
    start_ns: u64,
    elapsed_ns: u64 = 0,
    cpu_ns: u64 = 0,
    id: u64 = 0,
    turn: u64 = 0,
    slot: u64 = 0,
    sdl_calls: u32 = 0,
    upload_bytes: u64 = 0,
};

current: ActionId = .none,
kind: Action = .input,
request: u32 = 0,
records: [RECORDS_MAX]Record = undefined,
n: u32 = 0,
drops: u32 = 0,

pub fn put(trace: *Trace, record: Record) void {
    if (trace.n == RECORDS_MAX) {
        trace.drops +|= 1;
        return;
    }
    trace.records[trace.n] = record;
    trace.records[trace.n].request = trace.request;
    trace.records[trace.n].kind = trace.kind;
    trace.n += 1;
}

/// Count broken edges after recording; a request is written on return, after its DB spans.
pub fn unmatched(trace: *const Trace) u32 {
    var missing: u32 = 0;
    const rows = trace.records[0..trace.n];
    for (rows) |r| {
        var action = false;
        var request_found = r.request == 0;
        var peer = false;
        for (rows) |p| {
            if (p.action != r.action) continue;
            if (p.phase == .action) action = true;
            if (p.phase == .request and p.id == r.request) request_found = true;
            peer = peer or switch (r.phase) {
                .action => p.phase == .frame,
                .turn_start => p.phase == .turn_end and p.turn == r.turn,
                .turn_end => p.phase == .turn_start and p.turn == r.turn,
                .tool_start => p.phase == .tool_end and p.turn == r.turn and p.slot == r.slot,
                .tool_end => p.phase == .tool_start and p.turn == r.turn and p.slot == r.slot,
                .frame, .db, .request, .diff => true,
            };
        }
        if (!action or !request_found or !peer) missing += 1;
    }
    return missing;
}

test "profile routes: reject an orphan tool, a wrong turn and a missing frame" {
    var trace: Trace = .{};
    const action: ActionId = @fromBackingInt(1);
    var row: Record = .{ .phase = .tool_end, .action = action, .start_ns = 1, .turn = 7 };
    trace.put(row);
    try std.testing.expect(trace.unmatched() > 0);
    row.phase = .action;
    trace.put(row);
    row.phase = .tool_start;
    row.turn = 8;
    trace.put(row);
    try std.testing.expect(trace.unmatched() > 0);
    trace.n = 1;
    trace.records[0].phase = .action;
    try std.testing.expectEqual(1, trace.unmatched());
    row.phase = .frame;
    trace.put(row);
    try std.testing.expectEqual(0, trace.unmatched());
}

test "profile routes: full recorder preserves its prefix and reports loss" {
    var trace: Trace = .{};
    for (0..RECORDS_MAX + 1) |i| trace.put(.{
        .phase = .frame,
        .action = @fromBackingInt(@intCast(1)),
        .id = i + 1,
        .start_ns = i,
    });
    try std.testing.expectEqual(RECORDS_MAX, trace.n);
    try std.testing.expectEqual(1, trace.drops);
    try std.testing.expectEqual(1, trace.records[0].id);
    try std.testing.expectEqual(RECORDS_MAX, trace.records[trace.n - 1].id);
}
