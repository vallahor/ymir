//! The timeline of one session as the TUI and the GUI show it: one row per item, the tool calls
//! with their nesting, and one row per approval or dialog. `load` takes a full snapshot and
//! `apply` takes each event after it. The rows keep their text in one byte store, and a row
//! names another row by its index.

const std = @import("std");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const ROWS_MAX: u32 = 65_536;
pub const TEXT_BYTES_MAX: u32 = 256 * 1024 * 1024;
/// The deepest nesting of tool calls: a script's call runs under the script's call.
pub const DEPTH_MAX: u8 = 8;
/// The store compacts when its dead bytes pass both its live bytes and this.
pub const COMPACT_BYTES_MIN: u32 = 1024 * 1024;
/// The bytes of a tool row's block; a longer block keeps its first whole lines.
pub const BLOCK_BYTES_MAX: u32 = 64 * 1024;
/// The changes of one edit call that its block shows.
pub const BLOCK_EDITS_MAX: u32 = 64;
/// The records of a script's `x-ymir/nested` that its patch reads; the others count as not
/// shown.
pub const PATCH_RECORDS_MAX: u32 = 256;
/// The first byte of a patch line that names the file of the patch lines after it.
pub const PATCH_PATH_MARK: u8 = '=';
/// The bytes a script's patch keeps free for its last line, the count of changes not shown.
const PATCH_NOTE_BYTES: u32 = 64;
/// The row changes the change log keeps; a reader further behind takes every row as changed.
pub const CHANGES_MAX: u32 = 256;

const DECODE: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

pub const Error = Allocator.Error || error{
    TooManyRows,
    TextTooLarge,
    /// The data of an event does not have the shape of its type.
    BadData,
};

/// A row of the timeline; `none`: no row.
pub const RowIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn of(index: u32) RowIndex {
        assert(index < ROWS_MAX);
        return @fromBackingInt(index);
    }

    pub fn get(row: RowIndex) ?u32 {
        if (row == .none) return null;
        return @backingInt(row);
    }
};

/// A text in the store of its timeline.
pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const State = enum {
    /// A tool call the model asked for that has not started.
    pending,
    /// An item that runs; a request with no answer.
    running,
    completed,
    failed,
};

pub const Answer = union(enum) {
    open,
    approval: wire.ApprovalDecision,
    /// A dialog's value: `RequestRow.answer_text` holds it as JSON.
    value,
    cancelled,
};

/// What a tool row shows under its line, from the call's arguments.
pub const BlockKind = enum(u8) {
    none,
    /// An edit's changes: `-` before each removed line, `+` before each added line.
    diff,
    /// The Lua script of a codemode call.
    script,
};

/// The tools whose arguments a tool row shows as a block.
const BlockTool = enum { edit, codemode };
/// The tools whose result has a `patch`.
const PatchTool = enum { edit, write };
/// The status of a record of `x-ymir/nested`.
const NestedStatus = enum { ok, @"error" };

pub const Tool = struct {
    /// The agent's id of the call; a script's call is `<parent call id>/<n>`.
    call_id: Span = .{},
    block: Span = .{},
    block_kind: BlockKind = .none,
    /// The changes the call made, from the server's patches: unified patch lines (`@@` hunk
    /// headers, ` ` context, `-` removed, `+` added, `\` notes), and before the lines of each
    /// file of a script a line of PATCH_PATH_MARK and its path. Empty: the item has no patch
    /// (a call that runs, or an older server).
    patch: Span = .{},
    /// The row of the call that runs this one.
    parent: RowIndex = .none,
    /// 0: a call of the model; 1: a call of a script that a call of the model runs.
    depth: u8 = 0,
};

pub const Command = struct {
    exit: ?i64 = null,
    /// `!!cmd`: kept out of the context.
    exclude: bool = false,
    /// It ran with no policy check and no sandbox.
    bypass: bool = false,
};

pub const RequestRow = struct {
    kind: wire.RequestKind,
    /// The row of the tool call that waits on the answer.
    target: RowIndex = .none,
    decisions: std.EnumSet(wire.ApprovalDecision) = .empty,
    answer: Answer = .open,
    answer_text: Span = .{},
};

pub const Detail = union(enum) {
    /// Messages, reasoning, mail, a compaction, a reference, a worker, a custom row.
    text,
    tool: Tool,
    command: Command,
    file_change: wire.FileChangeKind,
    notice: wire.NoticeLevel,
    request: RequestRow,
};

pub const Row = struct {
    /// The item id; the request id for a request row.
    id: Span,
    turn: Span = .{},
    kind: wire.ItemKind,
    state: State,
    /// The tool, the command, the path, the sender, the notice code, the reference, the
    /// worker session, the custom type, or the request's reason or title.
    title: Span = .{},
    /// The text, the output, the diff, the summary, or the request's message.
    body: Span = .{},
    /// A tool's arguments as JSON, an agent's error, or a request's options one per line.
    extra: Span = .{},
    detail: Detail = .text,
    /// The timeline's revision at the last change of the row: a view keys its cache by it.
    revision: u32 = 0,
};

/// A change in the change log: the row and the revision it took.
pub const RowChange = struct {
    row: u32,
    revision: u32,
};

/// The rows changed after a revision, newest first (`Timeline.changes_since`). A row that
/// changed again and again in a row shows once.
pub const ChangeIterator = struct {
    timeline: *const Timeline,
    /// The changes newer than the reader's revision are younger than this.
    age: u32,
    /// The log entries not read yet.
    left: u32,
    /// The slot after the next entry to read.
    slot: u32,

    pub fn next(changes: *ChangeIterator) ?u32 {
        if (changes.left == 0) return null;
        assert(changes.left <= CHANGES_MAX);
        changes.left -= 1;
        changes.slot = (changes.slot + CHANGES_MAX - 1) % CHANGES_MAX;
        const change = changes.timeline.change_log[changes.slot];
        if (changes.timeline.revision -% change.revision >= changes.age) {
            changes.left = 0;
            return null;
        }
        return change.row;
    }
};

/// A row with its texts. The slices are valid until the next change of the timeline.
pub const RowView = struct {
    index: u32,
    id: []const u8,
    turn: []const u8,
    kind: wire.ItemKind,
    state: State,
    title: []const u8,
    body: []const u8,
    extra: []const u8,
    /// A tool row's block (`Tool.block`); empty for other rows.
    block: []const u8,
    /// A tool row's patch (`Tool.patch`); empty for other rows.
    patch: []const u8,
    detail: Detail,
};

pub const Change = enum {
    /// An event of another view, an event at or under `last_seq`, or a delta the timeline
    /// cannot place.
    ignored,
    applied,
    /// The server lost events for this client: subscribe again with a full snapshot and
    /// `load` it.
    resync,
};

/// The fields an `item.delta` grows: both are the row's body.
const DeltaField = enum { text, output };

pub const Timeline = struct {
    gpa: Allocator,
    rows: std.MultiArrayList(Row) = .empty,
    store: std.ArrayList(u8) = .empty,
    /// The store bytes no span names.
    dead_bytes: u32 = 0,
    session_status: wire.SessionStatus = .idle,
    turn: Span = .{},
    /// Null: no turn yet.
    turn_status: ?wire.TurnStatus = null,
    /// The seq of the last durable event applied, or of the loaded snapshot.
    last_seq: i64 = 0,
    /// Each change of a row and each clear takes the next revision (it wraps at maxInt).
    revision: u32 = 0,
    /// The change log may miss a change at or before this revision: a clear, or an entry
    /// pushed out of the log.
    log_floor: u32 = 0,
    /// The last row changes, a ring: `change_count` entries before slot `change_next`.
    change_log: [CHANGES_MAX]RowChange = undefined,
    change_count: u32 = 0,
    change_next: u32 = 0,

    pub fn init(gpa: Allocator) Timeline {
        return .{ .gpa = gpa };
    }

    pub fn deinit(timeline: *Timeline) void {
        timeline.rows.deinit(timeline.gpa);
        timeline.store.deinit(timeline.gpa);
        timeline.* = undefined;
    }

    pub fn clear(timeline: *Timeline) void {
        timeline.rows.clearRetainingCapacity();
        timeline.store.clearRetainingCapacity();
        timeline.dead_bytes = 0;
        timeline.session_status = .idle;
        timeline.turn = .{};
        timeline.turn_status = null;
        timeline.last_seq = 0;
        // Every row of a reader's cache is gone.
        timeline.revision +%= 1;
        timeline.log_floor = timeline.revision;
        timeline.change_count = 0;
        timeline.change_next = 0;
    }

    /// The rows changed after revision `since` (a reader's last `revision`); null when the
    /// log does not reach back to `since`: every row may have changed.
    pub fn changes_since(timeline: *const Timeline, since: u32) ?ChangeIterator {
        const age = timeline.revision -% since;
        if (age > timeline.revision -% timeline.log_floor) return null;
        return .{
            .timeline = timeline,
            .age = age,
            .left = timeline.change_count,
            .slot = timeline.change_next,
        };
    }

    /// A row changed: it takes the next revision, and the log names it.
    fn touch(timeline: *Timeline, index: u32) void {
        assert(index < timeline.rows.len);
        timeline.revision +%= 1;
        timeline.rows.items(.revision)[index] = timeline.revision;
        if (timeline.change_count > 0) {
            const slot = (timeline.change_next + CHANGES_MAX - 1) % CHANGES_MAX;
            const last = &timeline.change_log[slot];
            if (last.row == index) {
                // A streamed row: one entry for its run of changes.
                last.revision = timeline.revision;
                return;
            }
        }
        if (timeline.change_count == CHANGES_MAX) {
            timeline.log_floor = timeline.change_log[timeline.change_next].revision;
        } else {
            timeline.change_count += 1;
        }
        const change: RowChange = .{ .row = index, .revision = timeline.revision };
        timeline.change_log[timeline.change_next] = change;
        timeline.change_next = (timeline.change_next + 1) % CHANGES_MAX;
    }

    pub fn row_count(timeline: *const Timeline) u32 {
        return @intCast(timeline.rows.len);
    }

    pub fn text(timeline: *const Timeline, span: Span) []const u8 {
        return timeline.store.items[span.start..][0..span.len];
    }

    /// The revision of the row's last change: equal revisions, equal row.
    pub fn row_revision(timeline: *const Timeline, index: u32) u32 {
        assert(index < timeline.rows.len);
        return timeline.rows.items(.revision)[index];
    }

    pub fn row(timeline: *const Timeline, index: u32) RowView {
        assert(index < timeline.rows.len);
        const data = timeline.rows.get(index);
        return .{
            .index = index,
            .id = timeline.text(data.id),
            .turn = timeline.text(data.turn),
            .kind = data.kind,
            .state = data.state,
            .title = timeline.text(data.title),
            .body = timeline.text(data.body),
            .extra = timeline.text(data.extra),
            .block = if (data.detail == .tool) timeline.text(data.detail.tool.block) else "",
            .patch = if (data.detail == .tool) timeline.text(data.detail.tool.patch) else "",
            .detail = data.detail,
        };
    }

    /// The row of an item id or a request id. The search runs from the newest row: events
    /// name recent rows.
    pub fn find(timeline: *const Timeline, id: []const u8) ?u32 {
        const ids = timeline.rows.items(.id);
        assert(ids.len <= ROWS_MAX);
        var index = ids.len;
        while (index > 0) {
            index -= 1;
            if (std.mem.eql(u8, timeline.text(ids[index]), id)) return @intCast(index);
        }
        return null;
    }

    /// Replaces the timeline with a full snapshot. On an error the timeline holds part of
    /// it: load it again.
    pub fn load(timeline: *Timeline, scratch: Allocator, snapshot: wire.Snapshot) Error!void {
        timeline.clear();
        if (snapshot.items.len + snapshot.requests.len > ROWS_MAX) return error.TooManyRows;
        timeline.session_status = snapshot.session.status;
        if (snapshot.turn) |turn| {
            try timeline.set(&timeline.turn, turn.id);
            timeline.turn_status = turn.status;
        }
        for (snapshot.items) |item| try timeline.put_item(scratch, item);
        for (snapshot.requests) |request| try timeline.put_request(scratch, request, null);
        timeline.last_seq = snapshot.snapshot_seq;
        try timeline.compact_if_needed();
    }

    /// Applies one event of the session. `scratch` holds the decoded data for this call only.
    pub fn apply(timeline: *Timeline, scratch: Allocator, event: wire.Event) Error!Change {
        if (event.seq) |seq| {
            if (seq <= timeline.last_seq) return .ignored;
        }
        const change: Change = switch (event.type) {
            .@"turn.started" => change: {
                const turn = try decode(wire.Turn, scratch, event.data);
                try timeline.set(&timeline.turn, turn.id);
                timeline.turn_status = turn.status;
                break :change .applied;
            },
            .@"turn.completed" => change: {
                const data = try decode(wire.TurnCompletedData, scratch, event.data);
                timeline.turn_status = data.status;
                break :change .applied;
            },
            .@"item.started", .@"item.completed" => change: {
                try timeline.put_item(scratch, try decode(wire.Item, scratch, event.data));
                break :change .applied;
            },
            .@"item.delta" => try timeline.put_delta(try decode(wire.ItemDeltaData, scratch, event.data)),
            .@"request.opened" => change: {
                try timeline.put_request(scratch, try decode(wire.Request, scratch, event.data), event.item);
                break :change .applied;
            },
            .@"request.resolved" => try timeline.resolve(scratch, try decode(wire.RequestResolvedData, scratch, event.data)),
            .@"session.updated" => change: {
                const data = try decode(wire.SessionUpdatedData, scratch, event.data);
                if (data.status) |status| timeline.session_status = status;
                break :change .applied;
            },
            .resync => .resync,
            .@"item.updated",
            .@"queue.updated",
            .@"settings.updated",
            .@"inbox.updated",
            .@"worker.updated",
            .@"presence.updated",
            .@"status.updated",
            .@"stats.updated",
            .@"x-ymir/pty.output",
            .@"x-ymir/oracle",
            .@"x-ymir/usage",
            .@"x-ymir/grammar.notice",
            .@"x-ymir/backlog.changed",
            .@"x-ymir/grammar.progress",
            .@"x-ymir/grammars.installed",
            => .ignored,
        };
        if (event.seq) |seq| timeline.last_seq = seq;
        try timeline.compact_if_needed();
        return change;
    }

    fn put_item(timeline: *Timeline, scratch: Allocator, item: wire.Item) Error!void {
        if (item.kind == .request) {
            // A request row has the request's id: `request.resolved` names the request.
            const data = try decode(wire.RequestData, scratch, item.data);
            try timeline.put_request(scratch, data.request, null);
            if (data.answer) |answer| _ = try timeline.resolve(scratch, answer);
            return;
        }
        const index = timeline.find(item.id) orelse try timeline.append_row(item.id, item.kind);
        var data = timeline.rows.get(index);
        try timeline.set(&data.turn, item.turn orelse "");
        data.kind = item.kind;
        data.state = state_of(item.status);
        const detail_old = data.detail;
        switch (item.kind) {
            .user_message, .reasoning => {
                const fields = try decode(wire.TextData, scratch, item.data);
                try timeline.set(&data.body, fields.text);
                data.detail = .text;
            },
            .agent_message => {
                const fields = try decode(wire.AgentMessageData, scratch, item.data);
                try timeline.set(&data.body, fields.text);
                try timeline.set(&data.extra, fields.@"x-ymir/error");
                data.detail = .text;
            },
            .tool_call => {
                const fields = try decode(wire.ToolCallData, scratch, item.data);
                try timeline.set(&data.title, fields.tool);
                try timeline.set(&data.body, if (fields.output.len > 0) fields.output else fields.@"error" orelse "");
                const args = if (fields.args == .null) "" else try std.json.Stringify.valueAlloc(scratch, fields.args, .{});
                try timeline.set(&data.extra, args);
                if (fields.@"x-ymir/pending" and item.status == .running) data.state = .pending;
                var tool: Tool = if (detail_old == .tool) detail_old.tool else .{};
                try timeline.set(&tool.call_id, fields.@"x-ymir/call_id");
                const patch = try tool_patch(scratch, fields);
                // The real patch shows instead of the changes the arguments name.
                var block = try tool_block(scratch, fields.tool, fields.args);
                if (patch.len > 0 and block.kind == .diff) block = .{};
                try timeline.set(&tool.block, block.text);
                tool.block_kind = block.kind;
                try timeline.set(&tool.patch, patch);
                tool.parent = .none;
                tool.depth = 0;
                if (fields.parent) |parent_id| {
                    tool.depth = 1;
                    if (timeline.find(parent_id)) |parent| {
                        tool.parent = .of(parent);
                        const parent_detail = timeline.rows.items(.detail)[parent];
                        if (parent_detail == .tool) tool.depth = @min(parent_detail.tool.depth + 1, DEPTH_MAX);
                    }
                }
                data.detail = .{ .tool = tool };
            },
            .command => {
                const fields = try decode(wire.CommandData, scratch, item.data);
                try timeline.set(&data.title, fields.command);
                try timeline.set(&data.body, fields.output);
                data.detail = .{ .command = .{
                    .exit = fields.exit,
                    .exclude = fields.exclude,
                    .bypass = fields.@"x-ymir/bypass",
                } };
            },
            .file_change => {
                const fields = try decode(wire.FileChangeData, scratch, item.data);
                try timeline.set(&data.title, fields.path);
                try timeline.set(&data.body, fields.diff);
                data.detail = .{ .file_change = fields.kind };
            },
            .notice => {
                const fields = try decode(wire.NoticeData, scratch, item.data);
                try timeline.set(&data.title, fields.code orelse "");
                try timeline.set(&data.body, fields.text);
                data.detail = .{ .notice = fields.level };
            },
            .mail => {
                const fields = try decode(wire.MailData, scratch, item.data);
                try timeline.set(&data.title, fields.from);
                try timeline.set(&data.body, fields.text);
                data.detail = .text;
            },
            .compaction => {
                const fields = try decode(wire.CompactionData, scratch, item.data);
                try timeline.set(&data.body, fields.summary);
                data.detail = .text;
            },
            .reference => {
                const fields = try decode(wire.ReferenceData, scratch, item.data);
                try timeline.set(&data.title, fields.ref);
                try timeline.set(&data.body, fields.summary orelse "");
                data.detail = .text;
            },
            .worker => {
                const fields = try decode(wire.WorkerData, scratch, item.data);
                try timeline.set(&data.title, fields.session);
                data.detail = .text;
            },
            .@"x-ymir/custom" => {
                const fields = try decode(wire.CustomData, scratch, item.data);
                try timeline.set(&data.title, fields.custom_type);
                try timeline.set(&data.body, fields.text);
                data.detail = .text;
            },
            .request => unreachable,
        }
        if (detail_old == .tool and data.detail != .tool) {
            timeline.drop(detail_old.tool.call_id);
            timeline.drop(detail_old.tool.block);
            timeline.drop(detail_old.tool.patch);
        }
        timeline.rows.set(index, data);
        timeline.touch(index);
    }

    fn put_request(timeline: *Timeline, scratch: Allocator, request: wire.Request, event_item: ?[]const u8) Error!void {
        const index = timeline.find(request.request) orelse try timeline.append_row(request.request, .request);
        var data = timeline.rows.get(index);
        if (data.detail != .request) return error.BadData;
        var request_row = data.detail.request;
        request_row.kind = request.kind;
        request_row.decisions = .empty;
        for (request.available_decisions) |decision| request_row.decisions.insert(decision);
        request_row.target = .none;
        if (request.item orelse event_item) |target_id| {
            if (timeline.find(target_id)) |target| request_row.target = .of(target);
        }
        try timeline.set(&data.title, if (request.reason.len > 0) request.reason else request.title);
        try timeline.set(&data.body, request.message);
        const options = try std.mem.join(scratch, "\n", request.options);
        try timeline.set(&data.extra, options);
        // A snapshot and its replay can give an answered request again: it stays answered.
        data.state = if (request_row.answer == .open) .running else .completed;
        data.detail = .{ .request = request_row };
        timeline.rows.set(index, data);
        timeline.touch(index);
    }

    fn resolve(timeline: *Timeline, scratch: Allocator, resolved: wire.RequestResolvedData) Error!Change {
        const index = timeline.find(resolved.request) orelse return .ignored;
        var data = timeline.rows.get(index);
        if (data.detail != .request) return error.BadData;
        var request_row = data.detail.request;
        switch (resolved.decision) {
            .string => |name| {
                const decision = std.meta.stringToEnum(wire.ApprovalDecision, name) orelse return error.BadData;
                request_row.answer = .{ .approval = decision };
                try timeline.set(&request_row.answer_text, "");
            },
            .object => {
                const result = try decode(wire.DialogResult, scratch, resolved.decision);
                if (result.cancelled) {
                    request_row.answer = .cancelled;
                    try timeline.set(&request_row.answer_text, "");
                } else {
                    request_row.answer = .value;
                    const value = try std.json.Stringify.valueAlloc(scratch, result.value, .{});
                    try timeline.set(&request_row.answer_text, value);
                }
            },
            else => return error.BadData,
        }
        data.state = .completed;
        data.detail = .{ .request = request_row };
        timeline.rows.set(index, data);
        timeline.touch(index);
        return .applied;
    }

    /// A delta past the end of its field means deltas were lost (a link loss): the timeline
    /// skips it, and the item's `item.completed` brings the whole text.
    fn put_delta(timeline: *Timeline, delta: wire.ItemDeltaData) Error!Change {
        _ = std.meta.stringToEnum(DeltaField, delta.field) orelse return .ignored;
        const index = timeline.find(delta.item) orelse return .ignored;
        var body = timeline.rows.items(.body)[index];
        if (delta.offset < 0 or delta.offset > body.len) return .ignored;
        try timeline.splice(&body, @intCast(delta.offset), delta.text);
        timeline.rows.items(.body)[index] = body;
        timeline.touch(index);
        return .applied;
    }

    fn append_row(timeline: *Timeline, id: []const u8, kind: wire.ItemKind) Error!u32 {
        if (timeline.rows.len >= ROWS_MAX) return error.TooManyRows;
        try timeline.rows.ensureUnusedCapacity(timeline.gpa, 1);
        const detail: Detail = if (kind == .request) .{ .request = .{ .kind = .tool } } else .text;
        const span = try timeline.put(id);
        timeline.rows.appendAssumeCapacity(.{ .id = span, .kind = kind, .state = .running, .detail = detail });
        const index: u32 = @intCast(timeline.rows.len - 1);
        timeline.touch(index);
        return index;
    }

    /// Copies `bytes` to the end of the store.
    fn put(timeline: *Timeline, bytes: []const u8) Error!Span {
        if (bytes.len > TEXT_BYTES_MAX - timeline.store.items.len) return error.TextTooLarge;
        const start: u32 = @intCast(timeline.store.items.len);
        try timeline.store.appendSlice(timeline.gpa, bytes);
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    fn set(timeline: *Timeline, span: *Span, bytes: []const u8) Error!void {
        if (std.mem.eql(u8, timeline.text(span.*), bytes)) return;
        const fresh = try timeline.put(bytes);
        timeline.drop(span.*);
        span.* = fresh;
    }

    fn drop(timeline: *Timeline, span: Span) void {
        timeline.dead_bytes += span.len;
        assert(timeline.dead_bytes <= timeline.store.items.len);
    }

    /// Puts `bytes` at `offset` of the span's text and cuts what was after it.
    fn splice(timeline: *Timeline, span: *Span, offset: u32, bytes: []const u8) Error!void {
        assert(offset <= span.len);
        const store = &timeline.store;
        if (span.start + span.len == store.items.len) {
            // The span ends the store: it grows in place.
            const kept = store.items.len - (span.len - offset);
            if (bytes.len > TEXT_BYTES_MAX - kept) return error.TextTooLarge;
            store.shrinkRetainingCapacity(kept);
            try store.appendSlice(timeline.gpa, bytes);
            span.len = offset + @as(u32, @intCast(bytes.len));
            return;
        }
        const total = @as(usize, offset) + bytes.len;
        if (total > TEXT_BYTES_MAX - store.items.len) return error.TextTooLarge;
        try store.ensureUnusedCapacity(timeline.gpa, total);
        const start: u32 = @intCast(store.items.len);
        store.appendSliceAssumeCapacity(store.items[span.start..][0..offset]);
        store.appendSliceAssumeCapacity(bytes);
        timeline.drop(span.*);
        span.* = .{ .start = start, .len = @intCast(total) };
    }

    fn compact_if_needed(timeline: *Timeline) Allocator.Error!void {
        if (timeline.dead_bytes < COMPACT_BYTES_MIN) return;
        const live = timeline.store.items.len - timeline.dead_bytes;
        if (timeline.dead_bytes < live) return;
        var fresh: std.ArrayList(u8) = try .initCapacity(timeline.gpa, live);
        const old = timeline.store.items;
        move(old, &fresh, &timeline.turn);
        const columns = [_][]Span{
            timeline.rows.items(.id),
            timeline.rows.items(.turn),
            timeline.rows.items(.title),
            timeline.rows.items(.body),
            timeline.rows.items(.extra),
        };
        for (columns) |column| {
            for (column) |*span| move(old, &fresh, span);
        }
        for (timeline.rows.items(.detail)) |*detail| switch (detail.*) {
            .tool => |*tool| {
                move(old, &fresh, &tool.call_id);
                move(old, &fresh, &tool.block);
                move(old, &fresh, &tool.patch);
            },
            .request => |*request_row| move(old, &fresh, &request_row.answer_text),
            .text, .command, .file_change, .notice => {},
        };
        assert(fresh.items.len == live);
        timeline.store.deinit(timeline.gpa);
        timeline.store = fresh;
        timeline.dead_bytes = 0;
    }
};

fn move(old: []const u8, fresh: *std.ArrayList(u8), span: *Span) void {
    const start: u32 = @intCast(fresh.items.len);
    fresh.appendSliceAssumeCapacity(old[span.start..][0..span.len]);
    span.start = start;
}

fn state_of(status: wire.ItemStatus) State {
    return switch (status) {
        .running => .running,
        .completed => .completed,
        .failed => .failed,
    };
}

const Block = struct {
    kind: BlockKind = .none,
    text: []const u8 = "",
};

/// The block of a tool row from the call's arguments: an edit's `oldText` and `newText` (one
/// pair, or each pair of `edits`) as diff lines, or a codemode call's `code`. The wire has no
/// diff for an edit call, so the block shows the text the call replaces and puts, not lines of
/// the file. Other tools have no block.
fn tool_block(scratch: Allocator, tool_name: []const u8, args: wire.Value) Allocator.Error!Block {
    const block_tool = std.meta.stringToEnum(BlockTool, tool_name) orelse return .{};
    const object = switch (args) {
        .object => |object| object,
        else => return .{},
    };
    switch (block_tool) {
        .codemode => {
            const code = string_field(object, "code") orelse return .{};
            return .{ .kind = .script, .text = whole_lines_prefix(code, BLOCK_BYTES_MAX) };
        },
        .edit => {
            var out: std.ArrayList(u8) = .empty;
            if (object.get("edits")) |edits| {
                if (edits == .array) {
                    const items = edits.array.items;
                    for (items[0..@min(items.len, BLOCK_EDITS_MAX)]) |item| {
                        if (item != .object) continue;
                        const old = string_field(item.object, "oldText") orelse continue;
                        const new = string_field(item.object, "newText") orelse "";
                        try append_change(scratch, &out, old, new);
                    }
                }
            }
            if (string_field(object, "oldText")) |old| {
                try append_change(scratch, &out, old, string_field(object, "newText") orelse "");
            }
            if (out.items.len == 0) return .{};
            return .{ .kind = .diff, .text = out.items };
        },
    }
}

/// The patch of a tool row (`Tool.patch`). A script's: each successful record of
/// `x-ymir/nested` with a patch, as a path line and its patch lines; a last `\` line counts the
/// records not shown (the server's `omitted`, the records past PATCH_RECORDS_MAX and the ones
/// past BLOCK_BYTES_MAX). A write's or an edit's: the `patch` of its result. "": none.
fn tool_patch(scratch: Allocator, fields: wire.ToolCallData) Allocator.Error![]const u8 {
    switch (fields.@"x-ymir/nested") {
        .object => |nested| return nested_patch(scratch, nested),
        else => {},
    }
    _ = std.meta.stringToEnum(PatchTool, fields.tool) orelse return "";
    const result = switch (fields.result) {
        .object => |object| object,
        else => return "",
    };
    return whole_lines_prefix(string_field(result, "patch") orelse "", BLOCK_BYTES_MAX);
}

fn nested_patch(scratch: Allocator, nested: std.json.ObjectMap) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var hidden: u64 = 0;
    if (nested.get("omitted")) |omitted| {
        if (omitted == .integer) hidden = @intCast(@max(omitted.integer, 0));
    }
    const calls: []const wire.Value = if (nested.get("calls")) |calls| switch (calls) {
        .array => |array| array.items,
        else => &.{},
    } else &.{};
    for (calls, 0..) |call, index| {
        if (index == PATCH_RECORDS_MAX) {
            hidden += calls.len - index;
            break;
        }
        if (call != .object) continue;
        const status_text = string_field(call.object, "status") orelse continue;
        const status = std.meta.stringToEnum(NestedStatus, status_text) orelse continue;
        switch (status) {
            .ok => {},
            // A failed write or edit changed nothing.
            .@"error" => continue,
        }
        const patch = inner_string(call.object, "details", "patch") orelse continue;
        if (patch.len == 0) continue;
        const path_text = inner_string(call.object, "arguments", "path") orelse "";
        const path = path_text[0 .. std.mem.findScalar(u8, path_text, '\n') orelse path_text.len];
        const line_end = patch[patch.len - 1] != '\n';
        const bytes = 1 + path.len + 1 + patch.len + @intFromBool(line_end);
        if (out.items.len + bytes + PATCH_NOTE_BYTES > BLOCK_BYTES_MAX) {
            hidden += 1;
            continue;
        }
        try out.ensureUnusedCapacity(scratch, bytes);
        out.appendAssumeCapacity(PATCH_PATH_MARK);
        out.appendSliceAssumeCapacity(path);
        out.appendAssumeCapacity('\n');
        out.appendSliceAssumeCapacity(patch);
        if (line_end) out.appendAssumeCapacity('\n');
    }
    if (hidden > 0) {
        const noun = if (hidden == 1) "change" else "changes";
        try out.print(scratch, "\\ {d} more {s} not shown\n", .{ hidden, noun });
    }
    return out.items;
}

/// The string field `name` of the object field `outer`.
fn inner_string(object: std.json.ObjectMap, outer: []const u8, name: []const u8) ?[]const u8 {
    const inner = object.get(outer) orelse return null;
    return switch (inner) {
        .object => |inner_object| string_field(inner_object, name),
        else => null,
    };
}

fn string_field(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |string| string,
        else => null,
    };
}

/// The lines of `old` after `-` and the lines of `new` after `+`, each with its line end, up to
/// `BLOCK_BYTES_MAX` in whole lines.
fn append_change(
    scratch: Allocator,
    out: *std.ArrayList(u8),
    old: []const u8,
    new: []const u8,
) Allocator.Error!void {
    const parts = [_]struct { u8, []const u8 }{ .{ '-', old }, .{ '+', new } };
    for (parts) |part| {
        const sign, const text_bytes = part;
        if (text_bytes.len == 0) continue;
        const ends_line = text_bytes[text_bytes.len - 1] == '\n';
        const body = if (ends_line) text_bytes[0 .. text_bytes.len - 1] else text_bytes;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            if (out.items.len + line.len + 2 > BLOCK_BYTES_MAX) return;
            try out.ensureUnusedCapacity(scratch, line.len + 2);
            out.appendAssumeCapacity(sign);
            out.appendSliceAssumeCapacity(line);
            out.appendAssumeCapacity('\n');
        }
    }
}

/// The longest start of `text` within `bytes_max` bytes that ends after a line end, or all of
/// `text` when it fits.
fn whole_lines_prefix(text: []const u8, bytes_max: u32) []const u8 {
    if (text.len <= bytes_max) return text;
    const end = std.mem.findScalarLast(u8, text[0..bytes_max], '\n') orelse return "";
    return text[0 .. end + 1];
}

fn decode(comptime T: type, scratch: Allocator, value: wire.Value) Error!T {
    return std.json.parseFromValueLeaky(T, scratch, value, DECODE) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadData,
    };
}

// Tests

const testing = std.testing;

fn event_of(arena: Allocator, json: []const u8) !wire.Event {
    return std.json.parseFromSliceLeaky(wire.Event, arena, json, DECODE);
}

fn apply_text(timeline: *Timeline, arena: Allocator, json: []const u8) !Change {
    return timeline.apply(arena, try event_of(arena, json));
}

test "timeline: an agent message grows by its deltas and ends with its completed text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"turn.started","data":{"id":"t_1","status":"running"}}
    ));
    try testing.expectEqualStrings("t_1", timeline.text(timeline.turn));
    try testing.expectEqual(@as(?wire.TurnStatus, .running), timeline.turn_status);
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.started","data":{"id":"i_1","turn":"t_1","kind":"agent_message","status":"running","data":{"text":""}}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":0,"text":"Hel"}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":3,"text":"lo"}}
    );
    try testing.expectEqualStrings("Hello", timeline.row(0).body);
    try testing.expectEqual(State.running, timeline.row(0).state);

    // A delta past the end: deltas were lost, so the timeline skips it.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":9,"text":"x"}}
    ));
    // A delta of an unknown field, or of an unknown item.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"x-other","offset":0,"text":"x"}}
    ));
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_9","field":"text","offset":0,"text":"x"}}
    ));
    // A delta before the end replaces the rest of the text.
    _ = try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":4,"text":"!"}}
    );
    try testing.expectEqualStrings("Hell!", timeline.row(0).body);

    _ = try apply_text(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.completed","data":{"id":"i_1","turn":"t_1","kind":"agent_message","status":"completed","data":{"text":"Hello there"}}}
    );
    try testing.expectEqual(1, timeline.row_count());
    try testing.expectEqualStrings("Hello there", timeline.row(0).body);
    try testing.expectEqualStrings("t_1", timeline.row(0).turn);
    try testing.expectEqual(State.completed, timeline.row(0).state);

    // An event at or under the last seq is a replay: it changes nothing.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.completed","data":{"id":"i_1","kind":"agent_message","status":"failed","data":{"text":"old"}}}
    ));
    try testing.expectEqualStrings("Hello there", timeline.row(0).body);

    _ = try apply_text(&timeline, arena,
        \\{"seq":4,"session":"s","type":"turn.completed","data":{"status":"completed","usage":{}}}
    );
    try testing.expectEqual(@as(?wire.TurnStatus, .completed), timeline.turn_status);
    try testing.expectEqual(4, timeline.last_seq);

    try testing.expectEqual(.resync, try apply_text(&timeline, arena,
        \\{"session":"s","type":"resync","data":{"reason":"output","last_seq":9}}
    ));
    try testing.expectError(error.BadData, apply_text(&timeline, arena,
        \\{"seq":5,"session":"s","type":"turn.completed","data":{"status":"later"}}
    ));
}

test "timeline: a tool row is pending, then runs; a script's call nests under it and fails" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.started","data":{"id":"t_a","kind":"tool_call","status":"running","data":{"tool":"codemode","args":{"code":"x"},"x-ymir/pending":true,"x-ymir/call_id":"c1"}}}
    );
    try testing.expectEqual(State.pending, timeline.row(0).state);
    try testing.expectEqualStrings("codemode", timeline.row(0).title);
    try testing.expectEqualStrings("{\"code\":\"x\"}", timeline.row(0).extra);
    const tool = timeline.row(0).detail.tool;
    try testing.expectEqualStrings("c1", timeline.text(tool.call_id));
    try testing.expectEqual(RowIndex.none, tool.parent);
    try testing.expectEqual(0, tool.depth);

    // Its start reuses the row.
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.started","data":{"id":"t_a","kind":"tool_call","status":"running","data":{"tool":"codemode","args":{"code":"x"},"x-ymir/call_id":"c1"}}}
    );
    try testing.expectEqual(1, timeline.row_count());
    try testing.expectEqual(State.running, timeline.row(0).state);

    // The script's first call: `<parent call id>/<n>`, under the script's item.
    _ = try apply_text(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.started","data":{"id":"t_b","kind":"tool_call","status":"running","data":{"tool":"read","args":{"path":"a"},"parent":"t_a","x-ymir/call_id":"c1/1"}}}
    );
    const nested = timeline.row(1);
    try testing.expectEqualStrings("c1/1", timeline.text(nested.detail.tool.call_id));
    try testing.expectEqual(@as(?u32, 0), nested.detail.tool.parent.get());
    try testing.expectEqual(1, nested.detail.tool.depth);

    _ = try apply_text(&timeline, arena,
        \\{"seq":4,"session":"s","type":"item.completed","data":{"id":"t_b","kind":"tool_call","status":"failed","data":{"tool":"read","args":{"path":"a"},"error":"boom","parent":"t_a","x-ymir/call_id":"c1/1"}}}
    );
    try testing.expectEqual(State.failed, timeline.row(1).state);
    try testing.expectEqualStrings("boom", timeline.row(1).body);
    try testing.expectEqual(@as(?u32, 0), timeline.row(1).detail.tool.parent.get());

    // A parent the timeline does not hold (before a snapshot's cut): depth 1, no row.
    _ = try apply_text(&timeline, arena,
        \\{"seq":5,"session":"s","type":"item.started","data":{"id":"t_c","kind":"tool_call","status":"running","data":{"tool":"read","args":{},"parent":"t_gone","x-ymir/call_id":"c0/2"}}}
    );
    try testing.expectEqual(RowIndex.none, timeline.row(2).detail.tool.parent);
    try testing.expectEqual(1, timeline.row(2).detail.tool.depth);

    // Tool output streams into the body.
    _ = try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"t_c","field":"output","offset":0,"text":"line"}}
    );
    try testing.expectEqualStrings("line", timeline.row(2).body);
}

test "timeline: a request row names its tool row and keeps the approval or dialog answer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.started","data":{"id":"t_a","kind":"tool_call","status":"running","data":{"tool":"bash","args":{}}}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","item":"t_a","type":"request.opened","data":{"request":"r_1","session":"s","kind":"tool","reason":"bash: rm x","available_decisions":["once","deny"]}}
    );
    var request = timeline.row(1);
    try testing.expectEqual(wire.ItemKind.request, request.kind);
    try testing.expectEqualStrings("r_1", request.id);
    try testing.expectEqualStrings("bash: rm x", request.title);
    try testing.expectEqual(State.running, request.state);
    try testing.expectEqual(@as(?u32, 0), request.detail.request.target.get());
    try testing.expect(request.detail.request.decisions.contains(.once));
    try testing.expect(!request.detail.request.decisions.contains(.project));
    try testing.expectEqual(Answer.open, request.detail.request.answer);

    _ = try apply_text(&timeline, arena,
        \\{"seq":3,"session":"s","type":"request.resolved","data":{"request":"r_1","decision":"once","author":{"id":"u"}}}
    );
    request = timeline.row(1);
    try testing.expectEqual(State.completed, request.state);
    try testing.expectEqual(Answer{ .approval = .once }, request.detail.request.answer);

    // A select dialog: its options one per line, its answer as JSON.
    _ = try apply_text(&timeline, arena,
        \\{"seq":4,"session":"s","type":"request.opened","data":{"request":"r_2","session":"s","kind":"select","title":"Pick","options":["a","b"]}}
    );
    try testing.expectEqualStrings("a\nb", timeline.row(2).extra);
    try testing.expectEqual(RowIndex.none, timeline.row(2).detail.request.target);
    _ = try apply_text(&timeline, arena,
        \\{"seq":5,"session":"s","type":"request.resolved","data":{"request":"r_2","decision":{"value":"b"},"author":{"id":"u"}}}
    );
    try testing.expectEqual(Answer.value, timeline.row(2).detail.request.answer);
    try testing.expectEqualStrings("\"b\"", timeline.text(timeline.row(2).detail.request.answer_text));

    _ = try apply_text(&timeline, arena,
        \\{"seq":6,"session":"s","type":"request.opened","data":{"request":"r_3","session":"s","kind":"confirm","title":"Go?"}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"seq":7,"session":"s","type":"request.resolved","data":{"request":"r_3","decision":{"cancelled":true},"author":{"id":"u"}}}
    );
    try testing.expectEqual(Answer.cancelled, timeline.row(3).detail.request.answer);

    // An answer of a request the timeline does not hold, and a decision with no name.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"seq":8,"session":"s","type":"request.resolved","data":{"request":"r_9","decision":"once","author":{"id":"u"}}}
    ));
    try testing.expectError(error.BadData, apply_text(&timeline, arena,
        \\{"seq":9,"session":"s","type":"request.resolved","data":{"request":"r_1","decision":"maybe","author":{"id":"u"}}}
    ));
}

test "timeline: a full snapshot loads items, a request item and the open requests" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();
    _ = try apply_text(&timeline, arena,
        \\{"seq":40,"session":"s","type":"item.started","data":{"id":"i_old","kind":"notice","status":"completed","data":{"level":"info","text":"x"}}}
    );

    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":12,"session":{"id":"s","status":"running","last_seq":12},
        \\ "turn":{"id":"t_1","status":"running"},
        \\ "items":[
        \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"hi","mode":"steer","client":"c"}},
        \\  {"id":"t_a","kind":"tool_call","status":"running","data":{"tool":"bash","args":{"command":"ls"},"x-ymir/pending":true}},
        \\  {"id":"i_2","kind":"command","status":"completed","data":{"command":"ls","output":"a","exit":0,"x-ymir/bypass":true}},
        \\  {"id":"i_3","kind":"request","status":"completed","data":{"request":{"request":"r_0","session":"s","kind":"confirm","title":"Go?"},"answer":{"request":"r_0","decision":{"value":true}}}},
        \\  {"id":"i_4","kind":"notice","status":"completed","data":{"level":"warning","text":"slow","code":"notify"}},
        \\  {"id":"i_5","kind":"file_change","status":"completed","data":{"path":"a.zig","kind":"add","diff":"+x"}}
        \\ ],
        \\ "requests":[{"request":"r_1","session":"s","item":"t_a","kind":"tool","reason":"bash: ls","available_decisions":["once"]}]}
    , DECODE);
    try timeline.load(arena, snapshot);

    try testing.expectEqual(7, timeline.row_count());
    try testing.expectEqual(null, timeline.find("i_old"));
    try testing.expectEqual(12, timeline.last_seq);
    try testing.expectEqual(wire.SessionStatus.running, timeline.session_status);
    try testing.expectEqual(@as(?wire.TurnStatus, .running), timeline.turn_status);
    try testing.expectEqualStrings("hi", timeline.row(0).body);
    try testing.expectEqual(State.pending, timeline.row(1).state);
    try testing.expectEqualStrings("ls", timeline.row(2).title);
    try testing.expectEqual(Command{ .exit = 0, .bypass = true }, timeline.row(2).detail.command);
    try testing.expectEqualStrings("r_0", timeline.row(3).id);
    try testing.expectEqual(Answer.value, timeline.row(3).detail.request.answer);
    try testing.expectEqualStrings("true", timeline.text(timeline.row(3).detail.request.answer_text));
    try testing.expectEqual(wire.NoticeLevel.warning, timeline.row(4).detail.notice);
    try testing.expectEqualStrings("notify", timeline.row(4).title);
    try testing.expectEqual(wire.FileChangeKind.add, timeline.row(5).detail.file_change);
    try testing.expectEqualStrings("+x", timeline.row(5).body);
    try testing.expectEqualStrings("r_1", timeline.row(6).id);
    try testing.expectEqual(@as(?u32, 1), timeline.row(6).detail.request.target.get());

    // The events after the snapshot: one at its seq is in it already.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"seq":12,"session":"s","type":"item.completed","data":{"id":"t_a","kind":"tool_call","status":"completed","data":{"tool":"bash","args":{}}}}
    ));
    // A replayed `request.opened` keeps the answer of the request item.
    _ = try apply_text(&timeline, arena,
        \\{"seq":13,"session":"s","type":"request.opened","data":{"request":"r_0","session":"s","kind":"confirm","title":"Go?"}}
    );
    try testing.expectEqual(State.completed, timeline.row(3).state);
    try testing.expectEqual(Answer.value, timeline.row(3).detail.request.answer);
}

test "timeline: the store drops dead text and keeps every row's text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    const text_bytes = 64 * 1024;
    const filler = try arena.alloc(u8, text_bytes);
    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.started","data":{"id":"t_a","kind":"tool_call","status":"running","data":{"tool":"bash","args":{},"x-ymir/call_id":"c1"}}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.started","data":{"id":"i_1","kind":"agent_message","status":"running","data":{"text":""}}}
    );
    var seq: i64 = 3;
    for (0..64) |round| {
        @memset(filler, 'a' + @as(u8, @intCast(round % 26)));
        var event = try event_of(arena,
            \\{"session":"s","type":"item.completed","data":{"id":"i_1","kind":"agent_message","status":"completed","data":{"text":""}}}
        );
        event.seq = seq;
        seq += 1;
        event.data.object.getPtr("data").?.object.getPtr("text").?.* = .{ .string = filler };
        _ = try timeline.apply(arena, event);
        // The tool row's output is not at the end of the store: it moves as it grows.
        _ = try apply_text(&timeline, arena, try std.fmt.allocPrint(arena,
            \\{{"session":"s","type":"item.delta","data":{{"item":"t_a","field":"output","offset":{d},"text":"o"}}}}
        , .{round}));
    }
    try testing.expect(timeline.store.items.len < 2 * COMPACT_BYTES_MIN + 2 * text_bytes);
    try testing.expectEqualStrings(filler, timeline.row(1).body);
    try testing.expectEqual(64, timeline.row(0).body.len);
    try testing.expectEqualStrings("c1", timeline.text(timeline.row(0).detail.tool.call_id));
    try testing.expectEqualStrings("bash", timeline.row(0).title);
    try testing.expectEqualStrings("i_1", timeline.row(1).id);
}

test "timeline: an edit call's block is its changes as diff lines; a codemode call's is its script" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.started","data":{"id":"i_1","kind":"tool_call","status":"running","data":{"tool":"edit",
        \\ "args":{"path":"a","edits":[{"oldText":"a\nb\n","newText":"c"},{"oldText":"d","newText":""}],"oldText":"e","newText":"f\ng"}}}}
    );
    try testing.expectEqual(BlockKind.diff, timeline.row(0).detail.tool.block_kind);
    try testing.expectEqualStrings("-a\n-b\n+c\n-d\n-e\n+f\n+g\n", timeline.row(0).block);

    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.started","data":{"id":"i_2","kind":"tool_call","status":"running","data":{"tool":"codemode",
        \\ "args":{"code":"local x = 1\nreturn x"}}}}
    );
    try testing.expectEqual(BlockKind.script, timeline.row(1).detail.tool.block_kind);
    try testing.expectEqualStrings("local x = 1\nreturn x", timeline.row(1).block);

    // Another tool, an edit with no text, and a script that is not a string have no block.
    _ = try apply_text(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.started","data":{"id":"i_3","kind":"tool_call","status":"running","data":{"tool":"bash","args":{"code":"x"}}}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"seq":4,"session":"s","type":"item.started","data":{"id":"i_4","kind":"tool_call","status":"running","data":{"tool":"edit","args":{"path":"a"}}}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"seq":5,"session":"s","type":"item.started","data":{"id":"i_5","kind":"tool_call","status":"running","data":{"tool":"codemode","args":{"code":7}}}}
    );
    for (2..5) |index| {
        const view = timeline.row(@intCast(index));
        try testing.expectEqual(BlockKind.none, view.detail.tool.block_kind);
        try testing.expectEqualStrings("", view.block);
    }
}

test "timeline: a tool row's patch: a script's records, a write's or an edit's result, or none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    // A script: a path line before each patch, no failed record, the omitted count last.
    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.completed","data":{"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode",
        \\ "args":{"code":"x"},"x-ymir/nested":{"calls":[
        \\  {"id":"c/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},"details":{"patch":"@@ -1,1 +1,1 @@\n-a\n+b\n"}},
        \\  {"id":"c/2","name":"edit","status":"error","arguments":{"path":"x.zig"}},
        \\  {"id":"c/3","name":"write","status":"ok","arguments":{"path":"b.zig"},"details":{"patch":"@@ -0,0 +1,1 @@\n+c"}}],
        \\ "complete":false,"omitted":1}}}}
    );
    try testing.expectEqual(BlockKind.script, timeline.row(0).detail.tool.block_kind);
    const script_patch = "=a.zig\n@@ -1,1 +1,1 @@\n-a\n+b\n=b.zig\n@@ -0,0 +1,1 @@\n+c\n" ++
        "\\ 1 more change not shown\n";
    try testing.expectEqualStrings(script_patch, timeline.row(0).patch);

    // A direct edit's patch shows instead of its arguments' changes; a write has its patch.
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\ "args":{"path":"a","oldText":"a","newText":"b"},"result":{"path":"a","edits":1,"line":1,"patch":"@@ -1,1 +1,1 @@\n-a\n+b\n"}}}}
    );
    try testing.expectEqual(BlockKind.none, timeline.row(1).detail.tool.block_kind);
    try testing.expectEqualStrings("", timeline.row(1).block);
    try testing.expectEqualStrings("@@ -1,1 +1,1 @@\n-a\n+b\n", timeline.row(1).patch);
    _ = try apply_text(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.completed","data":{"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"write",
        \\ "args":{"path":"n","content":"x"},"result":{"patch":"@@ -0,0 +1,1 @@\n+x\n"}}}}
    );
    try testing.expectEqualStrings("@@ -0,0 +1,1 @@\n+x\n", timeline.row(2).patch);

    // With no patch (an older server) the edit keeps its arguments' changes; another tool's
    // result patch is not a change.
    _ = try apply_text(&timeline, arena,
        \\{"seq":4,"session":"s","type":"item.completed","data":{"id":"i_4","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\ "args":{"path":"a","oldText":"a","newText":"b"},"result":{"path":"a"}}}}
    );
    try testing.expectEqual(BlockKind.diff, timeline.row(3).detail.tool.block_kind);
    try testing.expectEqualStrings("-a\n+b\n", timeline.row(3).block);
    try testing.expectEqualStrings("", timeline.row(3).patch);
    _ = try apply_text(&timeline, arena,
        \\{"seq":5,"session":"s","type":"item.completed","data":{"id":"i_5","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\ "args":{},"result":{"patch":"+x\n"}}}}
    );
    try testing.expectEqualStrings("", timeline.row(4).patch);
}

test "timeline: a script's patch counts the records past its byte limit as not shown" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();
    const long: [BLOCK_BYTES_MAX]u8 = @splat('x');
    const event = try std.fmt.allocPrint(arena,
        \\{{"seq":1,"session":"s","type":"item.completed","data":{{"id":"i_1","kind":"tool_call","status":"completed","data":{{"tool":"codemode",
        \\ "args":{{"code":"x"}},"x-ymir/nested":{{"calls":[
        \\  {{"id":"c/1","name":"edit","status":"ok","arguments":{{"path":"a"}},"details":{{"patch":"+a\n"}}}},
        \\  {{"id":"c/2","name":"write","status":"ok","arguments":{{"path":"b"}},"details":{{"patch":"+{s}\n"}}}},
        \\  {{"id":"c/3","name":"edit","status":"ok","arguments":{{"path":"c"}},"details":{{"patch":"+c\n"}}}}],
        \\ "complete":true,"omitted":0}}}}}}}}
    , .{&long});
    _ = try apply_text(&timeline, arena, event);
    const patch = "=a\n+a\n=c\n+c\n\\ 1 more change not shown\n";
    try testing.expectEqualStrings(patch, timeline.row(0).patch);
}

test "timeline: a block keeps whole lines within its byte limit" {
    try testing.expectEqualStrings("ab\n", whole_lines_prefix("ab\ncd", 4));
    try testing.expectEqualStrings("", whole_lines_prefix("abcd", 3));
    try testing.expectEqualStrings("abcd", whole_lines_prefix("abcd", 4));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const long: [BLOCK_BYTES_MAX]u8 = @splat('x');
    try append_change(testing.allocator, &out, "a", &long);
    try testing.expectEqualStrings("-a\n", out.items);
}

test "timeline: the change log names the changed rows; a reader too far behind gets null" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();
    const before = timeline.revision;
    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.started","data":{"id":"i_1","kind":"agent_message","status":"running","data":{"text":""}}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.started","data":{"id":"i_2","kind":"agent_message","status":"running","data":{"text":""}}}
    );
    const seen = timeline.revision;
    // A reader up to date reads no change.
    var none = timeline.changes_since(seen).?;
    try testing.expectEqual(null, none.next());
    // Three deltas of one row: one entry, with the row's newest revision.
    for (0..3) |_| {
        _ = try apply_text(&timeline, arena,
            \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":0,"text":"x"}}
        );
    }
    try testing.expectEqual(timeline.revision, timeline.row_revision(0));
    try testing.expect(timeline.row_revision(1) != timeline.row_revision(0));
    var changes = timeline.changes_since(seen).?;
    try testing.expectEqual(@as(?u32, 0), changes.next());
    try testing.expectEqual(null, changes.next());
    // From the start: each run of changes of a row, newest first.
    var all = timeline.changes_since(before).?;
    try testing.expectEqual(@as(?u32, 0), all.next());
    try testing.expectEqual(@as(?u32, 1), all.next());
    try testing.expectEqual(@as(?u32, 0), all.next());
    try testing.expectEqual(null, all.next());

    // More changes than the log keeps: a reader from `seen` cannot know them all.
    for (0..CHANGES_MAX) |index| {
        var buffer: [160]u8 = undefined;
        const event = try std.mem.print(&buffer,
            \\{{"session":"s","type":"item.delta","data":{{"item":"i_{d}","field":"text","offset":0,"text":"y"}}}}
        , .{2 - index % 2});
        _ = try apply_text(&timeline, arena, event);
    }
    try testing.expectEqual(null, timeline.changes_since(seen));
    try testing.expect(timeline.changes_since(timeline.revision - 2) != null);

    // A clear: a reader from before it lays out every row.
    const cleared = timeline.revision;
    timeline.clear();
    try testing.expectEqual(null, timeline.changes_since(cleared));
    var empty = timeline.changes_since(timeline.revision).?;
    try testing.expectEqual(null, empty.next());
}
