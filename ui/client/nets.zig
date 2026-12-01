//! Typed client state for durable nets (`x-ymir/net/*` and `x-ymir/net.updated`).
//! Decodes wire responses and log entries into owned values with closed enums and bounded sizes.

const std = @import("std");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const RUNS_MAX: u32 = 500;
pub const PLACES_MAX: u32 = 64;
pub const TRANSITIONS_MAX: u32 = 64;
pub const ARCS_MAX: u32 = 64;
pub const TOKENS_MAX: u32 = 4096;
pub const OPEN_OPS_MAX: u32 = 256;
pub const BOUND_TOKENS_MAX: u32 = 1024;
pub const LOG_MAX: u32 = 1000;
pub const REFUSALS_MAX: u32 = 64;
pub const MARKDOWN_BYTES_MAX: u32 = 64 * 1024;
pub const MARKDOWN_LINES_MAX: u32 = 4096;
pub const RUN_ID_BYTES_MAX: u32 = 64;
pub const DIGEST_BYTES_MAX: u32 = 64;

const TRANSITIONS_HEADING = "## Transitions";
const TRANSITIONS_HEADER = "| transition | in | out | handler | note |";

pub const ApplyError = Allocator.Error || error{
    TooManyRuns,
    TooManyPlaces,
    TooManyTokens,
    TooManyOpenOps,
    TooManyBoundTokens,
    TooManyLogEntries,
    TooManyRefusals,
    RunIdTooLong,
    DigestTooLong,
    MarkdownTooLarge,
};

pub const DecodeError = Allocator.Error || error{
    WrongEventType,
    BadEventData,
};

pub const ParseError = Allocator.Error || error{
    TooManyLines,
    TooManyTransitions,
    TooManyArcs,
};

pub const ReplayError = Allocator.Error || error{
    OutOfBounds,
    TooManyPlaces,
    TooManyTokens,
};

pub const RunSummary = struct {
    run: []const u8,
    name: []const u8,
    owner: []const u8,
    state: wire.NetRunState,
    started: i64,
    updated: i64,
};

pub const Place = struct {
    name: []const u8,
    capacity: i64,
    note: []const u8,
    tokens: []const []const u8,
};

pub const Arc = struct {
    place: []const u8,
    weight: u32,
};

pub const Transition = struct {
    name: []const u8,
    in_arcs: []const Arc,
    out_places: []const []const u8,
    handler: wire.NetHandler,
    note: []const u8,
};

pub const BoundToken = struct {
    place: []const u8,
    token: []const u8,
};

pub const OpenOp = struct {
    id: []const u8,
    number: i64,
    transition: []const u8,
    handler: wire.NetHandler,
    bound: []const BoundToken,
    args: []const u8,
    deadline_ms: i64,
    res: []const u8,
};

pub const LogToken = struct {
    place: []const u8,
    token: []const u8,
};

pub const LogOp = struct {
    number: u32,
    transition: []const u8,
    args: []const u8,
    deadline_ms: i64,
};

pub const LogEntry = struct {
    seq: i64,
    at: i64,
    kind: wire.NetEventKind,
    author: []const u8 = "",
    transition: []const u8 = "",
    number: u32 = 0,
    message: []const u8 = "",
    digest: []const u8 = "",
    args: []const u8 = "",
    res: []const u8 = "",
    state: ?wire.NetRunState = null,
    firings: ?u32 = null,
    bound: []const LogToken = &.{},
    outputs: []const LogToken = &.{},
    marking: []const LogToken = &.{},
    ops: []const LogOp = &.{},
};

pub const Refusal = struct {
    line: i64,
    kind: wire.NetRefusalKind,
    text: []const u8,
};

pub const RunDetail = struct {
    run: []const u8,
    name: []const u8,
    purpose: []const u8,
    state: wire.NetRunState,
    digest: []const u8,
    seq: i64,
    firings: i64,
    markdown: []const u8,
    error_text: []const u8,
    places: []const Place,
    transitions: []const Transition,
    open: []const OpenOp,
    log: []const LogEntry,
};

pub const ReplayPlace = struct {
    name: []const u8,
    capacity: i64,
    tokens: []const []const u8,
};

pub const ReplaySnapshot = struct {
    index: u32,
    seq: i64,
    at: i64,
    kind: wire.NetEventKind,
    state: wire.NetRunState,
    firings: i64,
    complete: bool,
    places: []const ReplayPlace,
    open_count: u32,
    transition: []const u8,
    author: []const u8,
    message: []const u8,
};

/// Wire representation of one net log entry's `data` object (docs/nets.md, "The net log").
const WireLogToken = struct {
    place: []const u8 = "",
    token: []const u8 = "",
};

const WireLogOp = struct {
    number: u32 = 0,
    transition: []const u8 = "",
    args: []const u8 = "",
    deadline_ms: i64 = 0,
};

const WireLogData = struct {
    digest: []const u8 = "",
    author: []const u8 = "",
    transition: []const u8 = "",
    number: u32 = 0,
    bound: []const WireLogToken = &.{},
    args: []const u8 = "",
    outputs: []const WireLogToken = &.{},
    res: []const u8 = "",
    message: []const u8 = "",
    marking: []const WireLogToken = &.{},
    ops: []const WireLogOp = &.{},
    firings: ?u32 = null,
    state: ?wire.NetRunState = null,
};

const JSON_DECODE: std.json.ParseOptions = .{
    .ignore_unknown_fields = true,
    .allocate = .alloc_always,
};

pub const State = struct {
    gpa: Allocator,
    runs_arena: std.heap.ArenaAllocator,
    runs: std.ArrayList(RunSummary) = .empty,
    detail_arena: std.heap.ArenaAllocator,
    detail: ?RunDetail = null,
    refusals_arena: std.heap.ArenaAllocator,
    refusals: []const Refusal = &.{},
    last_progress: ?wire.NetProgress = null,
    last_event_kind: ?wire.NetEventKind = null,
    list_stale: bool = true,
    detail_stale: bool = false,

    pub fn init(gpa: Allocator) State {
        return .{
            .gpa = gpa,
            .runs_arena = .init(gpa),
            .detail_arena = .init(gpa),
            .refusals_arena = .init(gpa),
        };
    }

    pub fn deinit(state: *State) void {
        state.runs.deinit(state.gpa);
        state.runs_arena.deinit();
        state.detail_arena.deinit();
        state.refusals_arena.deinit();
        state.* = undefined;
    }

    pub fn clear(state: *State) void {
        state.runs.clearRetainingCapacity();
        _ = state.runs_arena.reset(.retain_capacity);
        state.detail = null;
        _ = state.detail_arena.reset(.retain_capacity);
        state.refusals = &.{};
        _ = state.refusals_arena.reset(.retain_capacity);
        state.last_progress = null;
        state.last_event_kind = null;
        state.list_stale = true;
        state.detail_stale = false;
    }

    pub fn clear_refusals(state: *State) void {
        state.refusals = &.{};
        _ = state.refusals_arena.reset(.retain_capacity);
    }

    pub fn find_run(state: *const State, run_id: []const u8) ?u32 {
        assert(state.runs.items.len <= RUNS_MAX);
        for (state.runs.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.run, run_id)) return @intCast(index);
        }
        return null;
    }

    pub fn apply_list(state: *State, result: wire.NetListResult) ApplyError!void {
        if (result.runs.len > RUNS_MAX) return error.TooManyRuns;
        var next_arena: std.heap.ArenaAllocator = .init(state.gpa);
        errdefer next_arena.deinit();
        const arena = next_arena.allocator();
        var next_runs: std.ArrayList(RunSummary) = .empty;
        errdefer next_runs.deinit(state.gpa);
        try next_runs.ensureTotalCapacity(state.gpa, result.runs.len);
        for (result.runs) |row| {
            if (row.run.len > RUN_ID_BYTES_MAX) return error.RunIdTooLong;
            next_runs.appendAssumeCapacity(.{
                .run = try arena.dupe(u8, row.run),
                .name = try arena.dupe(u8, row.name),
                .owner = try arena.dupe(u8, row.owner),
                .state = row.state,
                .started = row.started,
                .updated = row.updated,
            });
        }
        errdefer comptime unreachable;
        state.runs.deinit(state.gpa);
        state.runs = next_runs;
        state.runs_arena.deinit();
        state.runs_arena = next_arena;
        state.list_stale = false;
    }

    pub fn apply_get(
        state: *State,
        scratch: Allocator,
        result: wire.NetGetResult,
    ) ApplyError!void {
        if (result.run.len > RUN_ID_BYTES_MAX) return error.RunIdTooLong;
        if (result.digest.len > DIGEST_BYTES_MAX) return error.DigestTooLong;
        if (result.markdown.len > MARKDOWN_BYTES_MAX) return error.MarkdownTooLarge;
        if (result.places.len > PLACES_MAX) return error.TooManyPlaces;
        if (result.open.len > OPEN_OPS_MAX) return error.TooManyOpenOps;
        if (result.log.len > LOG_MAX) return error.TooManyLogEntries;

        var next_arena: std.heap.ArenaAllocator = .init(state.gpa);
        errdefer next_arena.deinit();
        const arena = next_arena.allocator();

        const places = try copy_places(arena, result.places);
        const open = try copy_open_ops(arena, result.open);
        const log = try decode_log(arena, scratch, result.log);
        const markdown = try arena.dupe(u8, result.markdown);
        const transitions = parse_transitions(arena, markdown) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyLines, error.TooManyTransitions, error.TooManyArcs => &.{},
        };
        const next_detail: RunDetail = .{
            .run = try arena.dupe(u8, result.run),
            .name = try arena.dupe(u8, result.name),
            .purpose = try arena.dupe(u8, result.purpose),
            .state = result.state,
            .digest = try arena.dupe(u8, result.digest),
            .seq = result.seq,
            .firings = result.firings,
            .markdown = markdown,
            .error_text = try arena.dupe(u8, result.@"error"),
            .places = places,
            .transitions = transitions,
            .open = open,
            .log = log,
        };
        errdefer comptime unreachable;
        state.detail_arena.deinit();
        state.detail_arena = next_arena;
        state.detail = next_detail;
        state.detail_stale = false;
        if (state.find_run(next_detail.run)) |idx| {
            state.runs.items[idx].state = next_detail.state;
        }
    }

    pub fn apply_edit(state: *State, result: wire.NetEditResult) ApplyError!void {
        if (result.run.len > RUN_ID_BYTES_MAX) return error.RunIdTooLong;
        if (result.digest.len > DIGEST_BYTES_MAX) return error.DigestTooLong;
        if (result.refusals.len > REFUSALS_MAX) return error.TooManyRefusals;

        var next_refusals_arena: std.heap.ArenaAllocator = .init(state.gpa);
        errdefer next_refusals_arena.deinit();
        const arena = next_refusals_arena.allocator();
        const refusals = if (result.ok)
            &.{}
        else
            try copy_refusals(arena, result.refusals);

        var next_digest: ?[]const u8 = null;
        if (state.detail) |detail| {
            if (std.mem.eql(u8, detail.run, result.run)) {
                next_digest = try state.detail_arena.allocator().dupe(u8, result.digest);
            }
        }
        errdefer comptime unreachable;
        state.refusals_arena.deinit();
        state.refusals_arena = next_refusals_arena;
        state.refusals = refusals;
        if (state.find_run(result.run)) |idx| {
            state.runs.items[idx].state = result.state;
        }
        if (state.detail) |*detail| {
            if (next_digest) |digest| {
                detail.digest = digest;
                detail.state = result.state;
                if (result.ok) state.detail_stale = true;
            }
        }
    }

    pub fn apply_control(state: *State, result: wire.NetControlResult) ApplyError!void {
        if (result.run.len > RUN_ID_BYTES_MAX) return error.RunIdTooLong;
        if (result.digest.len > DIGEST_BYTES_MAX) return error.DigestTooLong;

        var next_digest: ?[]const u8 = null;
        var next_error: ?[]const u8 = null;
        if (state.detail) |detail| {
            if (std.mem.eql(u8, detail.run, result.run)) {
                const arena = state.detail_arena.allocator();
                next_digest = try arena.dupe(u8, result.digest);
                next_error = try arena.dupe(u8, result.@"error");
            }
        }
        errdefer comptime unreachable;
        state.last_progress = result.progress;
        if (state.find_run(result.run)) |idx| {
            state.runs.items[idx].state = result.state;
        }
        if (state.detail) |*detail| {
            if (next_digest) |digest| {
                detail.state = result.state;
                detail.digest = digest;
                detail.seq = result.net_seq;
                detail.firings = result.firings;
                detail.error_text = next_error.?;
                state.detail_stale = true;
            }
        }
    }

    /// Applies one `x-ymir/net.updated` event. Returns true when visible state changed.
    pub fn apply_updated(state: *State, data: wire.NetUpdatedData) ApplyError!bool {
        if (data.run.len > RUN_ID_BYTES_MAX) return error.RunIdTooLong;
        if (data.digest.len > DIGEST_BYTES_MAX) return error.DigestTooLong;

        var matched = false;
        const found = state.find_run(data.run);
        var next_list_name: ?[]const u8 = null;
        if (found) |idx| {
            if (!std.mem.eql(u8, state.runs.items[idx].name, data.name)) {
                next_list_name = try state.runs_arena.allocator().dupe(u8, data.name);
            }
        }

        var next_digest: ?[]const u8 = null;
        var next_name: ?[]const u8 = null;
        var next_error: ?[]const u8 = null;
        if (state.detail) |detail| {
            if (std.mem.eql(u8, detail.run, data.run)) {
                const arena = state.detail_arena.allocator();
                next_digest = try arena.dupe(u8, data.digest);
                next_name = try arena.dupe(u8, data.name);
                next_error = try arena.dupe(u8, data.@"error");
            }
        }
        errdefer comptime unreachable;

        state.last_event_kind = data.kind;
        if (found) |idx| {
            state.runs.items[idx].state = data.state;
            if (next_list_name) |name| state.runs.items[idx].name = name;
            matched = true;
        } else {
            state.list_stale = true;
            matched = true;
        }
        if (state.detail) |*detail| {
            if (next_digest) |digest| {
                detail.name = next_name.?;
                detail.state = data.state;
                detail.digest = digest;
                detail.seq = data.net_seq;
                detail.firings = data.firings;
                detail.error_text = next_error.?;
                state.detail_stale = true;
                matched = true;
            }
        }
        return matched;
    }
};

/// Decodes a wire `Event` into `NetUpdatedData`. Returns `error.WrongEventType` for other events.
pub fn decode_updated(scratch: Allocator, event: wire.Event) DecodeError!wire.NetUpdatedData {
    if (event.type != .@"x-ymir/net.updated") return error.WrongEventType;
    return std.json.parseFromValueLeaky(
        wire.NetUpdatedData,
        scratch,
        event.data,
        JSON_DECODE,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => error.BadEventData,
    };
}

/// Parses the `## Transitions` table from canonical net Markdown for graph display.
pub fn parse_transitions(arena: Allocator, markdown: []const u8) ParseError![]const Transition {
    var transitions: std.ArrayList(Transition) = .empty;
    var lines = std.mem.splitScalar(u8, markdown, '\n');
    var line_count: u32 = 0;
    var in_section = false;
    var saw_header = false;
    var saw_sep = false;

    while (lines.next()) |raw_line| {
        line_count += 1;
        if (line_count > MARKDOWN_LINES_MAX) return error.TooManyLines;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!in_section) {
            if (std.mem.eql(u8, line, TRANSITIONS_HEADING)) in_section = true;
            continue;
        }
        if (line.len == 0) {
            if (saw_header) break;
            continue;
        }
        if (std.mem.startsWith(u8, line, "## ")) break;
        if (!saw_header) {
            if (std.mem.eql(u8, line, TRANSITIONS_HEADER)) saw_header = true;
            continue;
        }
        if (!saw_sep) {
            saw_sep = true;
            continue;
        }
        if (line[0] != '|') break;
        const parsed = try parse_transition_row(arena, line) orelse continue;
        if (transitions.items.len >= TRANSITIONS_MAX) return error.TooManyTransitions;
        try transitions.append(arena, parsed);
    }
    return transitions.items;
}

fn parse_transition_row(arena: Allocator, line: []const u8) ParseError!?Transition {
    var cells: [5][]const u8 = undefined;
    var count: u32 = 0;
    var trimmed = std.mem.trim(u8, line, " ");
    if (trimmed.len < 2 or trimmed[0] != '|' or trimmed[trimmed.len - 1] != '|') return null;
    trimmed = trimmed[1 .. trimmed.len - 1];
    var parts = std.mem.splitScalar(u8, trimmed, '|');
    while (parts.next()) |cell| {
        if (count >= cells.len) return null;
        cells[count] = std.mem.trim(u8, cell, " ");
        count += 1;
    }
    if (count != cells.len) return null;
    const handler = std.meta.stringToEnum(wire.NetHandler, cells[3]) orelse return null;
    const in_arcs = try parse_in_arcs(arena, cells[1]);
    const out_places = try parse_out_places(arena, cells[2]);
    const note = if (cells[4].len == 1 and cells[4][0] == '-') "" else cells[4];
    return .{
        .name = try arena.dupe(u8, cells[0]),
        .in_arcs = in_arcs,
        .out_places = out_places,
        .handler = handler,
        .note = try arena.dupe(u8, note),
    };
}

fn parse_in_arcs(arena: Allocator, cell: []const u8) ParseError![]const Arc {
    if (cell.len == 0 or (cell.len == 1 and cell[0] == '-')) return &.{};
    var arcs: std.ArrayList(Arc) = .empty;
    var parts = std.mem.splitScalar(u8, cell, ',');
    while (parts.next()) |raw| {
        const item = std.mem.trim(u8, raw, " ");
        if (item.len == 0) continue;
        if (arcs.items.len >= ARCS_MAX) return error.TooManyArcs;
        var name = item;
        var weight: u32 = 1;
        if (std.mem.cutScalar(u8, item, '*')) |pieces| {
            name = std.mem.trim(u8, pieces[0], " ");
            weight = std.fmt.parseInt(u32, std.mem.trim(u8, pieces[1], " "), 10) catch 1;
            if (weight == 0) weight = 1;
        }
        try arcs.append(arena, .{
            .place = try arena.dupe(u8, name),
            .weight = weight,
        });
    }
    return arcs.items;
}

fn parse_out_places(arena: Allocator, cell: []const u8) ParseError![]const []const u8 {
    if (cell.len == 0 or (cell.len == 1 and cell[0] == '-')) return &.{};
    var places: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, cell, ',');
    while (parts.next()) |raw| {
        const item = std.mem.trim(u8, raw, " ");
        if (item.len == 0) continue;
        if (places.items.len >= ARCS_MAX) return error.TooManyArcs;
        try places.append(arena, try arena.dupe(u8, item));
    }
    return places.items;
}

/// Folds the net's log up to `index` (inclusive) to reconstruct historical state for replay.
pub fn replay_at(
    arena: Allocator,
    detail: *const RunDetail,
    index: u32,
) ReplayError!ReplaySnapshot {
    if (index >= detail.log.len) return error.OutOfBounds;
    if (detail.places.len > PLACES_MAX) return error.TooManyPlaces;

    const base_found = find_replay_base(detail.log, index);
    const complete = base_found != null;
    const start_idx: u32 = base_found orelse 0;

    var buckets: [PLACES_MAX]std.ArrayList([]const u8) = @splat(.empty);
    const place_count = detail.places.len;
    var state: wire.NetRunState = .running;
    var firings: i64 = 0;
    var open_count: u32 = 0;

    var i: u32 = start_idx;
    while (i <= index) : (i += 1) {
        const entry = detail.log[i];
        switch (entry.kind) {
            .started => {
                state = .running;
                firings = 0;
                open_count = 0;
                try reset_marking(arena, detail.places, &buckets, entry.marking);
            },
            .checkpoint => {
                state = entry.state orelse state;
                if (entry.firings) |count| firings = count;
                open_count = @intCast(@min(entry.ops.len, OPEN_OPS_MAX));
                try reset_marking(arena, detail.places, &buckets, entry.marking);
            },
            .fired => {
                firings += 1;
                remove_tokens(detail.places, &buckets, entry.bound);
                if (entry.outputs.len > 0) {
                    try add_tokens(arena, detail.places, &buckets, entry.outputs);
                } else if (entry.number > 0) {
                    open_count +|= 1;
                }
            },
            .settled => {
                open_count -|= 1;
                try add_tokens(arena, detail.places, &buckets, entry.outputs);
            },
            .paused => state = .paused,
            .resumed => state = .running,
            .failed => state = .failed,
            .stopped => {
                state = .stopped;
                open_count = 0;
            },
            .ended => {
                state = .ended;
                open_count = 0;
                if (entry.marking.len > 0) {
                    try reset_marking(arena, detail.places, &buckets, entry.marking);
                }
            },
            .edited => {},
        }
    }

    const out_places = try arena.alloc(ReplayPlace, place_count);
    for (detail.places, 0..) |place, idx| {
        out_places[idx] = .{
            .name = place.name,
            .capacity = place.capacity,
            .tokens = buckets[idx].items,
        };
    }

    const target = detail.log[index];
    return .{
        .index = index,
        .seq = target.seq,
        .at = target.at,
        .kind = target.kind,
        .state = state,
        .firings = firings,
        .complete = complete,
        .places = out_places,
        .open_count = open_count,
        .transition = target.transition,
        .author = target.author,
        .message = target.message,
    };
}

fn find_replay_base(log: []const LogEntry, index: u32) ?u32 {
    assert(index < log.len);
    const steps: usize = @as(usize, index) + 1;
    for (0..steps) |step| {
        const cursor: u32 = index - @as(u32, @intCast(step));
        switch (log[cursor].kind) {
            .started, .checkpoint => return cursor,
            .fired, .settled, .failed, .edited, .paused, .resumed, .stopped, .ended => {},
        }
    }
    return null;
}

fn find_place_index(places: []const Place, name: []const u8) ?usize {
    for (places, 0..) |place, idx| {
        if (std.mem.eql(u8, place.name, name)) return idx;
    }
    return null;
}

fn reset_marking(
    arena: Allocator,
    places: []const Place,
    buckets: *[PLACES_MAX]std.ArrayList([]const u8),
    tokens: []const LogToken,
) ReplayError!void {
    for (0..places.len) |idx| buckets[idx].clearRetainingCapacity();
    try add_tokens(arena, places, buckets, tokens);
}

fn add_tokens(
    arena: Allocator,
    places: []const Place,
    buckets: *[PLACES_MAX]std.ArrayList([]const u8),
    tokens: []const LogToken,
) ReplayError!void {
    for (tokens) |tok| {
        const idx = find_place_index(places, tok.place) orelse continue;
        if (buckets[idx].items.len >= TOKENS_MAX) return error.TooManyTokens;
        try buckets[idx].append(arena, tok.token);
    }
}

fn remove_tokens(
    places: []const Place,
    buckets: *[PLACES_MAX]std.ArrayList([]const u8),
    tokens: []const LogToken,
) void {
    for (tokens) |tok| {
        const idx = find_place_index(places, tok.place) orelse continue;
        const items = buckets[idx].items;
        for (items, 0..) |existing, pos| {
            if (std.mem.eql(u8, existing, tok.token)) {
                _ = buckets[idx].orderedRemove(pos);
                break;
            }
        }
    }
}

fn copy_places(arena: Allocator, src: []const wire.NetPlace) ApplyError![]const Place {
    const out = try arena.alloc(Place, src.len);
    var total_tokens: u32 = 0;
    for (src, out) |place, *dst| {
        if (place.tokens.len > TOKENS_MAX or total_tokens + place.tokens.len > TOKENS_MAX) {
            return error.TooManyTokens;
        }
        total_tokens += @intCast(place.tokens.len);
        const tokens = try arena.alloc([]const u8, place.tokens.len);
        for (place.tokens, tokens) |tok, *dst_tok| dst_tok.* = try arena.dupe(u8, tok);
        dst.* = .{
            .name = try arena.dupe(u8, place.name),
            .capacity = place.capacity,
            .note = try arena.dupe(u8, place.note),
            .tokens = tokens,
        };
    }
    return out;
}

fn copy_open_ops(arena: Allocator, src: []const wire.NetOpenOp) ApplyError![]const OpenOp {
    const out = try arena.alloc(OpenOp, src.len);
    var total_bound: u32 = 0;
    for (src, out) |op, *dst| {
        if (op.bound.len > BOUND_TOKENS_MAX or total_bound + op.bound.len > BOUND_TOKENS_MAX) {
            return error.TooManyBoundTokens;
        }
        total_bound += @intCast(op.bound.len);
        const bound = try arena.alloc(BoundToken, op.bound.len);
        for (op.bound, bound) |tok, *dst_tok| {
            dst_tok.* = .{
                .place = try arena.dupe(u8, tok.place),
                .token = try arena.dupe(u8, tok.token),
            };
        }
        dst.* = .{
            .id = try arena.dupe(u8, op.id),
            .number = op.number,
            .transition = try arena.dupe(u8, op.transition),
            .handler = op.handler,
            .bound = bound,
            .args = try arena.dupe(u8, op.args),
            .deadline_ms = op.deadline_ms,
            .res = try arena.dupe(u8, op.res),
        };
    }
    return out;
}

fn copy_refusals(arena: Allocator, src: []const wire.NetRefusal) ApplyError![]const Refusal {
    const out = try arena.alloc(Refusal, src.len);
    for (src, out) |item, *dst| {
        dst.* = .{
            .line = item.line,
            .kind = item.kind,
            .text = try arena.dupe(u8, item.text),
        };
    }
    return out;
}

fn decode_log(
    arena: Allocator,
    scratch: Allocator,
    src: []const wire.NetLogEntry,
) ApplyError![]const LogEntry {
    const out = try arena.alloc(LogEntry, src.len);
    for (src, out) |entry, *dst| {
        const parsed = if (entry.data == .object)
            std.json.parseFromValueLeaky(
                WireLogData,
                scratch,
                entry.data,
                JSON_DECODE,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnexpectedToken,
                error.InvalidCharacter,
                error.InvalidNumber,
                error.Overflow,
                error.InvalidEnumTag,
                error.DuplicateField,
                error.UnknownField,
                error.MissingField,
                error.LengthMismatch,
                => WireLogData{},
            }
        else
            WireLogData{};
        dst.* = .{
            .seq = entry.seq,
            .at = entry.at,
            .kind = entry.kind,
            .author = try arena.dupe(u8, parsed.author),
            .transition = try arena.dupe(u8, parsed.transition),
            .number = parsed.number,
            .message = try arena.dupe(u8, parsed.message),
            .digest = try arena.dupe(u8, parsed.digest),
            .args = try arena.dupe(u8, parsed.args),
            .res = try arena.dupe(u8, parsed.res),
            .state = parsed.state,
            .firings = parsed.firings,
            .bound = try copy_log_tokens(arena, parsed.bound),
            .outputs = try copy_log_tokens(arena, parsed.outputs),
            .marking = try copy_log_tokens(arena, parsed.marking),
            .ops = try copy_log_ops(arena, parsed.ops),
        };
    }
    return out;
}

fn copy_log_tokens(arena: Allocator, src: []const WireLogToken) ApplyError![]const LogToken {
    if (src.len == 0) return &.{};
    const count = @min(src.len, TOKENS_MAX);
    const out = try arena.alloc(LogToken, count);
    for (src[0..count], out) |tok, *dst| {
        dst.* = .{
            .place = try arena.dupe(u8, tok.place),
            .token = try arena.dupe(u8, tok.token),
        };
    }
    return out;
}

fn copy_log_ops(arena: Allocator, src: []const WireLogOp) ApplyError![]const LogOp {
    if (src.len == 0) return &.{};
    const count = @min(src.len, OPEN_OPS_MAX);
    const out = try arena.alloc(LogOp, count);
    for (src[0..count], out) |op, *dst| {
        dst.* = .{
            .number = op.number,
            .transition = try arena.dupe(u8, op.transition),
            .args = try arena.dupe(u8, op.args),
            .deadline_ms = op.deadline_ms,
        };
    }
    return out;
}
