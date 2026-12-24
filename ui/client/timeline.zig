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
/// The records of a script's `result.nestedCalls` that its patch reads; the others count as not
/// shown.
pub const PATCH_RECORDS_MAX: u32 = 256;
/// The first byte of a patch line that names the file of the patch lines after it.
pub const PATCH_PATH_MARK: u8 = '=';
/// The bytes a script's patch keeps free for its last line, the count of changes not shown.
const PATCH_NOTE_BYTES: u32 = 64;
/// The row changes the change log keeps; a reader further behind takes every row as changed.
pub const CHANGES_MAX: u32 = 256;
/// The bytes of a history cursor (`Snapshot.history_cursor`, `ItemsResult.next`).
pub const HISTORY_BYTES_MAX: u32 = 64;
/// The code spans of one text of a row; the text after the last one shows plain.
pub const CODE_SPANS_MAX: u32 = 16 * 1024;
/// The code spans of all rows; a text past it keeps none.
pub const CODE_SPANS_TOTAL_MAX: u32 = 16 * 1024 * 1024;
/// The span store compacts when its dead spans pass both its live spans and this.
pub const COMPACT_SPANS_MIN: u32 = 64 * 1024;
/// The `x-ymir/highlight` entries of one item the timeline reads: a script's records and its
/// other fields.
pub const HIGHLIGHTS_MAX: u32 = PATCH_RECORDS_MAX + 4;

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

/// A part of a row's text in the color of its role: byte offsets in the text.
pub const CodeSpan = struct {
    start: u32,
    len: u32,
    role: wire.HighlightRole,
};

/// The texts of a row that can have code spans.
pub const CodeTarget = enum(u8) { body, block, patch };

/// A row's code spans: for each text, a range of `Timeline.code_spans`, sorted by start, with
/// no overlap, each within its text.
pub const Code = std.EnumArray(CodeTarget, Span);

/// The fields of `x-ymir/highlight`, by their names on the wire.
const HighlightField = enum {
    text,
    output,
    @"args.code",
    @"result.source",
    @"result.patch",
    @"x-ymir/nested",
};

/// The start of each record of a script's patch in the row's patch; NOT_SHOWN: the patch does
/// not show the record.
const PatchStarts = [PATCH_RECORDS_MAX]u32;
const NOT_SHOWN: u32 = std.math.maxInt(u32);

const ROLE_COUNT = @typeInfo(wire.HighlightRole).@"enum".field_names.len;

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

/// Why a call stopped before its end: the `stop_reason` of its details (`Stop` in the server's
/// codemode.zig, `ToolStop` in its runner.zig). The other causes are plain failures.
pub const StopReason = enum {
    cancelled,
    steered,
    timed_out,
    run_limit,

    /// A limit ended the script, so the call failed. The user or a message ended the others.
    pub fn is_failure(reason: StopReason) bool {
        return switch (reason) {
            .cancelled, .steered => false,
            .timed_out, .run_limit => true,
        };
    }

    /// The words of the reason in the header of the script's card.
    pub fn label(reason: StopReason) []const u8 {
        return switch (reason) {
            .cancelled, .steered => "stopped",
            .timed_out => "timed out",
            .run_limit => "limit reached",
        };
    }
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
/// The status of a record of `result.nestedCalls`.
const NestedStatus = enum { ok, @"error" };

pub const ToolVerb = enum { read, edit, write, bash, ls, shell_list, codemode, ask_user, other };

pub const Presentation = wire.Presentation;

pub const Tool = struct {
    presentation: ?Presentation = null,
    verb: ToolVerb = .other,
    retained: u32 = 0,
    /// The calls that a script made, from its result; 0: not known.
    calls: u32 = 0,
    subject: Span = .{},
    /// The whole code of a script that the server repaired before the run; empty: the code of
    /// the arguments ran.
    source: Span = .{},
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
    /// The item id of that call; it stays when the row of the call is not loaded.
    parent_id: Span = .{},
    /// 0: a call of the model; 1: a call of a script that a call of the model runs.
    depth: u8 = 0,
    /// Wall-clock milliseconds when the call started (0: unknown).
    started_ms: i64 = 0,
    /// Wall-clock milliseconds when the call ended (0: running or unknown).
    ended_ms: i64 = 0,
    /// Elapsed milliseconds (`ended_ms - started_ms`); null while running or unknown.
    duration_ms: ?i64 = null,
    /// Wall-clock milliseconds of the last activity/output seen on this call (0: unknown).
    heard_ms: i64 = 0,
    /// Server-supplied verb for Ymir's own tools; empty: derive from `tool`.
    verb_text: Span = .{},
    /// Subagent run id referenced by this tool call (e.g. `msg`, `subagent`, `wait`).
    run: Span = .{},
    /// Live transient tool progress line from `item.updated` (`status_text`); empty when absent.
    status_text: Span = .{},
    /// Whether this tool call carries a message row (`x-ymir/message`).
    is_message: bool = false,
    /// The line (from 1) of a script's source that its error names; 0: none is known.
    error_line: u32 = 0,
    /// Why the failed call stopped; null: it failed on its own, or the reason is not known.
    stop_reason: ?StopReason = null,

    /// Whether the user or a message stopped the call: it did not fail.
    pub fn is_quiet_stop(tool: Tool) bool {
        const reason = tool.stop_reason orelse return false;
        return !reason.is_failure();
    }
};

pub const Compaction = struct {
    /// -1: not measured.
    tokens_before: i64 = -1,
    /// -1: not measured.
    tokens_after: i64 = -1,
    reduction_kind: wire.ReductionKind = .unknown,
};

pub const Command = struct {
    exit: ?i64 = null,
    /// Kept out of the model context.
    exclude: bool = false,
};

pub const RequestRow = struct {
    kind: wire.RequestKind,
    /// The row of the tool call that waits on the answer.
    target: RowIndex = .none,
    decisions: std.EnumSet(wire.ApprovalDecision) = .empty,
    answer: Answer = .open,
    answer_text: Span = .{},
    /// Input placeholder or editor prefill from `Request.default` when it is a string.
    default_text: Span = .{},
    /// Auto-answer timeout in milliseconds (`x-ymir/timeout_ms`; 0: never).
    timeout_ms: i64 = 0,
};

pub const Notice = struct {
    level: wire.NoticeLevel,
    code: wire.NoticeCode,
};

pub const Detail = union(enum) {
    /// Messages, reasoning, mail, a compaction, a reference, a subagent, a custom row.
    text,
    tool: Tool,
    command: Command,
    file_change: wire.FileChangeKind,
    notice: Notice,
    request: RequestRow,
    compaction: Compaction,
};

pub const Row = struct {
    /// The item id; the request id for a request row.
    id: Span,
    turn: Span = .{},
    at_s: ?i64 = null,
    kind: wire.ItemKind,
    state: State,
    /// The tool, the command, the path, the sender, the notice code, the reference, the
    /// subagent session, the custom type, or the request's reason or title.
    title: Span = .{},
    /// The text, the output, the diff, the summary, or the request's message.
    body: Span = .{},
    /// A tool's arguments as JSON, an agent's error, or a request's options one per line.
    extra: Span = .{},
    detail: Detail = .text,
    /// A user message that came into its running turn, after another row of the turn.
    steer: bool = false,
    /// A user-role message the host added, not a prompt submitted by the user.
    automatic: bool = false,
    /// User message original byte count before mention expansion; null when absent.
    mention_original_bytes: ?u64 = null,
    /// Number of images attached to a user message.
    image_count: u32 = 0,
    /// The base64 data of a user message's images, one per line (a line break is not base64):
    /// the chat shows them from here, as the session keeps them in the item.
    images: Span = .{},
    /// The names of these images, one per line in the same order; a line can be empty.
    image_names: Span = .{},
    /// The code spans of the body, the block and the patch.
    code: Code = .initFill(.{}),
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
    at_s: ?i64 = null,
    kind: wire.ItemKind,
    state: State,
    title: []const u8,
    body: []const u8,
    extra: []const u8,
    /// A request row's default string (`RequestRow.default_text`); empty for other rows.
    default_text: []const u8 = "",
    /// A tool row's block (`Tool.block`); empty for other rows.
    block: []const u8,
    subject: []const u8 = "",
    /// The code that ran when it is not `subject` (`Tool.source`); empty for other rows.
    source: []const u8 = "",
    /// A tool row's patch (`Tool.patch`); empty for other rows.
    patch: []const u8,
    /// Server-supplied tool verb (`Tool.verb_text`); empty for other rows.
    tool_verb: []const u8 = "",
    /// Subagent run id referenced by a tool row (`Tool.run`); empty for other rows.
    tool_run: []const u8 = "",
    /// Live transient tool progress line (`Tool.status_text`); empty for other rows.
    status_text: []const u8 = "",
    detail: Detail,
    steer: bool = false,
    automatic: bool = false,
    mention_original_bytes: ?u64 = null,
    image_count: u32 = 0,
    /// The base64 data of the images of a user message, one per line (`Row.images`).
    images: []const u8 = "",
    /// The names of these images, one per line (`Row.image_names`).
    image_names: []const u8 = "",
    /// The code spans of `body`, `block` and `patch`.
    body_code: []const CodeSpan,
    block_code: []const CodeSpan,
    patch_code: []const CodeSpan,
};

/// A provider retry that the runner announced: retry `attempt` of `max` after `delay_ms`.
pub const Retry = struct { attempt: u32, max: u32, delay_ms: u64 };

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
const DeltaField = enum { text, output, args };

pub const Timeline = struct {
    gpa: Allocator,
    rows: std.MultiArrayList(Row) = .empty,
    store: std.ArrayList(u8) = .empty,
    /// The store bytes no span names.
    dead_bytes: u32 = 0,
    /// The code spans of all rows; each row names its ranges.
    code_spans: std.ArrayList(CodeSpan) = .empty,
    /// The code spans no row names.
    dead_spans: u32 = 0,
    session_status: wire.SessionStatus = .idle,
    turn: Span = .{},
    /// Null: no turn yet.
    turn_status: ?wire.TurnStatus = null,
    running_compactions: u32 = 0,
    /// The provider retry the runner announced last (`status.updated` `retry`); null: none.
    retry: ?Retry = null,
    /// Takes the next value with each announced retry: a reader starts its countdown then.
    retry_rev: u32 = 0,
    /// The seq of the last durable event applied, or of the loaded snapshot.
    last_seq: i64 = 0,
    /// The seq of the last event that added a prompt of the user.
    prompt_seq: i64 = 0,
    /// Each change of a row and each clear takes the next revision (it wraps at maxInt).
    revision: u32 = 0,
    /// The change log may miss a change at or before this revision: a clear, or an entry
    /// pushed out of the log.
    log_floor: u32 = 0,
    /// The last row changes, a ring: `change_count` entries before slot `change_next`.
    change_log: [CHANGES_MAX]RowChange = undefined,
    change_count: u32 = 0,
    change_next: u32 = 0,
    /// The `before` of the items older than the first row: a cut snapshot's `history_cursor`,
    /// then the `next` of each page `prepend` took. Empty: the first row is the first item.
    history_bytes: [HISTORY_BYTES_MAX]u8 = undefined,
    history_len: u8 = 0,

    pub fn init(gpa: Allocator) Timeline {
        return .{ .gpa = gpa };
    }

    pub fn deinit(timeline: *Timeline) void {
        timeline.rows.deinit(timeline.gpa);
        timeline.store.deinit(timeline.gpa);
        timeline.code_spans.deinit(timeline.gpa);
        timeline.* = undefined;
    }

    pub fn clear(timeline: *Timeline) void {
        timeline.rows.clearRetainingCapacity();
        timeline.store.clearRetainingCapacity();
        timeline.dead_bytes = 0;
        timeline.code_spans.clearRetainingCapacity();
        timeline.dead_spans = 0;
        timeline.session_status = .idle;
        timeline.turn = .{};
        timeline.turn_status = null;
        timeline.running_compactions = 0;
        timeline.retry = null;
        timeline.last_seq = 0;
        timeline.prompt_seq = 0;
        timeline.history_len = 0;
        timeline.forget_rows();
    }

    /// Replaces the timeline with one completed agent message holding `body` and its `spans`.
    pub fn set_document(
        timeline: *Timeline,
        body: []const u8,
        spans: []const CodeSpan,
    ) Error!void {
        timeline.clear();
        const index = try timeline.append_row("doc", .agent_message);
        var data = timeline.rows.get(index);
        try timeline.set(&data.body, body);
        data.state = .completed;
        data.detail = .text;
        _ = try timeline.set_code(data.code.getPtr(.body), spans);
        timeline.rows.set(index, data);
        timeline.touch(index);
    }

    /// Every row of a reader's cache is gone: a clear, or rows put before the first row.
    fn forget_rows(timeline: *Timeline) void {
        timeline.revision +%= 1;
        timeline.log_floor = timeline.revision;
        timeline.change_count = 0;
        timeline.change_next = 0;
    }

    /// The `before` of the items older than the first row; null: the first row is the first
    /// item of the session.
    pub fn history_cursor(timeline: *const Timeline) ?[]const u8 {
        if (timeline.history_len == 0) return null;
        return timeline.history_bytes[0..timeline.history_len];
    }

    fn set_history(timeline: *Timeline, cursor: ?[]const u8) Error!void {
        const bytes = cursor orelse "";
        if (bytes.len > HISTORY_BYTES_MAX) return error.BadData;
        @memcpy(timeline.history_bytes[0..bytes.len], bytes);
        timeline.history_len = @intCast(bytes.len);
    }

    /// Puts a `session/items` page of older items before the first row and keeps its `next`
    /// as the history cursor; an item that has a row already is left out. Returns the rows
    /// added: each row before moves down by that count, so a reader lays out every row again,
    /// as after a clear. On an error the timeline does not change.
    pub fn prepend(timeline: *Timeline, scratch: Allocator, page: wire.ItemsResult) Error!u32 {
        const next = page.next orelse "";
        if (next.len > HISTORY_BYTES_MAX) return error.BadData;
        var older: Timeline = .init(timeline.gpa);
        defer older.deinit();
        for (try scripts_first(scratch, page.items)) |item| {
            if (timeline.find(item.id) != null) continue;
            try older.put_item(scratch, item);
        }
        const added: u32 = @intCast(older.rows.len);
        if (added > ROWS_MAX - timeline.rows.len) return error.TooManyRows;
        const byte_shift: u32 = @intCast(older.store.items.len);
        const span_shift: u32 = @intCast(older.code_spans.items.len);
        if (timeline.store.items.len > TEXT_BYTES_MAX - byte_shift) return error.TextTooLarge;
        if (timeline.code_spans.items.len > CODE_SPANS_TOTAL_MAX - span_shift) {
            return error.TextTooLarge;
        }
        try older.store.appendSlice(timeline.gpa, timeline.store.items);
        try older.code_spans.appendSlice(timeline.gpa, timeline.code_spans.items);
        try older.rows.ensureUnusedCapacity(timeline.gpa, timeline.rows.len);
        errdefer comptime unreachable;
        for (0..timeline.rows.len) |index| {
            var moved = timeline.rows.get(index);
            shift_row(&moved, byte_shift, span_shift, added);
            older.rows.appendAssumeCapacity(moved);
        }
        timeline.turn.start += byte_shift;
        timeline.dead_bytes += older.dead_bytes;
        timeline.dead_spans += older.dead_spans;
        std.mem.swap(std.MultiArrayList(Row), &timeline.rows, &older.rows);
        std.mem.swap(std.ArrayList(u8), &timeline.store, &older.store);
        std.mem.swap(std.ArrayList(CodeSpan), &timeline.code_spans, &older.code_spans);
        timeline.link_calls(added);
        timeline.forget_rows();
        @memset(timeline.rows.items(.revision), timeline.revision);
        @memcpy(timeline.history_bytes[0..next.len], next);
        timeline.history_len = @intCast(next.len);
        assert(timeline.rows.len <= ROWS_MAX);
        return added;
    }
    /// The calls from row `first` on whose script came with the rows before `first` get its row.
    fn link_calls(timeline: *Timeline, first: u32) void {
        const details = timeline.rows.items(.detail);
        for (details[first..], first..) |*detail, index| {
            if (detail.* != .tool) continue;
            const tool = &detail.tool;
            if (tool.parent != .none or tool.parent_id.len == 0) continue;
            const parent = timeline.find(timeline.text(tool.parent_id)) orelse continue;
            if (parent < index) link_call(tool, parent, details[parent]);
        }
    }

    fn link_call(tool: *Tool, parent: u32, parent_detail: Detail) void {
        tool.parent = .of(parent);
        tool.depth = if (parent_detail == .tool)
            @min(parent_detail.tool.depth + 1, DEPTH_MAX)
        else
            1;
    }

    /// The first row is a call of a script that is in an older page.
    pub fn first_script_missing(timeline: *const Timeline) bool {
        if (timeline.rows.len == 0) return false;
        const detail = timeline.rows.items(.detail)[0];
        return detail == .tool and detail.tool.parent == .none and detail.tool.parent_id.len > 0;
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

    pub fn busy(timeline: *const Timeline) bool {
        return timeline.turn_status == .running or timeline.running_compactions > 0;
    }

    pub fn row_count(timeline: *const Timeline) u32 {
        return @intCast(timeline.rows.len);
    }

    pub fn text(timeline: *const Timeline, span: Span) []const u8 {
        return timeline.store.items[span.start..][0..span.len];
    }

    fn code_of(timeline: *const Timeline, range: Span) []const CodeSpan {
        return timeline.code_spans.items[range.start..][0..range.len];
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
            .at_s = data.at_s,
            .kind = data.kind,
            .state = data.state,
            .title = timeline.text(data.title),
            .body = timeline.text(data.body),
            .extra = timeline.text(data.extra),
            .subject = if (data.detail == .tool) timeline.text(data.detail.tool.subject) else "",
            .source = if (data.detail == .tool) timeline.text(data.detail.tool.source) else "",
            .default_text = if (data.detail == .request)
                timeline.text(data.detail.request.default_text)
            else
                "",
            .block = if (data.detail == .tool) timeline.text(data.detail.tool.block) else "",
            .patch = if (data.detail == .tool) timeline.text(data.detail.tool.patch) else "",
            .tool_verb = if (data.detail == .tool)
                timeline.text(data.detail.tool.verb_text)
            else
                "",
            .tool_run = if (data.detail == .tool) timeline.text(data.detail.tool.run) else "",
            .status_text = if (data.detail == .tool)
                timeline.text(data.detail.tool.status_text)
            else
                "",
            .detail = data.detail,
            .steer = data.steer,
            .automatic = data.automatic,
            .mention_original_bytes = data.mention_original_bytes,
            .image_count = data.image_count,
            .images = timeline.text(data.images),
            .image_names = timeline.text(data.image_names),
            .body_code = timeline.code_of(data.code.get(.body)),
            .block_code = timeline.code_of(data.code.get(.block)),
            .patch_code = timeline.code_of(data.code.get(.patch)),
        };
    }

    /// Whether the row before `index` is of turn `turn`: the turn ran before the row came.
    fn in_turn(timeline: *const Timeline, index: u32, turn: Span) bool {
        if (index == 0 or turn.len == 0) return false;
        const before = timeline.rows.items(.turn)[index - 1];
        return std.mem.eql(u8, timeline.text(before), timeline.text(turn));
    }

    /// Appends a screen-only custom row (such as `/plan` output). It is not sent to the server
    /// or written to the session file.
    pub fn append_local_custom(
        timeline: *Timeline,
        id: []const u8,
        title: []const u8,
        body: []const u8,
    ) Error!u32 {
        const index = try timeline.append_row(id, .@"x-ymir/custom");
        var data = timeline.rows.get(index);
        data.state = .completed;
        try timeline.set(&data.title, title);
        try timeline.set(&data.body, body);
        data.detail = .text;
        timeline.rows.set(index, data);
        timeline.touch(index);
        return index;
    }

    /// Sentinel row id for an in-flight `turn/start` user prompt shown before host confirmation.
    pub const PENDING_USER_ID = "__ymir_pending_user__";

    /// Appends an optimistic user message row while `turn/start` is in flight so a normal send
    /// renders immediately as a sent user bubble rather than a queued entry.
    pub fn set_pending_user(
        timeline: *Timeline,
        scratch: Allocator,
        body: []const u8,
        images: []const wire.Image,
    ) Error!void {
        timeline.remove_pending_user();
        const index = try timeline.append_row(PENDING_USER_ID, .user_message);
        var data = timeline.rows.get(index);
        data.state = .pending;
        data.detail = .text;
        try timeline.set(&data.body, body);
        data.image_count = @intCast(@min(images.len, std.math.maxInt(u32)));
        try timeline.set_images(scratch, &data, images);
        timeline.rows.set(index, data);
        timeline.touch(index);
    }

    fn set_images(
        timeline: *Timeline,
        scratch: Allocator,
        data: *Row,
        images: []const wire.Image,
    ) Error!void {
        var joined: std.ArrayList(u8) = .empty;
        var names: std.ArrayList(u8) = .empty;
        for (images, 0..) |image, at| {
            if (at > 0) try joined.append(scratch, '\n');
            try joined.appendSlice(scratch, image.base64);
            if (at > 0) try names.append(scratch, '\n');
            // A control byte in a name must not split the list or reach a terminal.
            for (image.name) |byte| {
                try names.append(scratch, if (std.ascii.isControl(byte)) '_' else byte);
            }
        }
        try timeline.set(&data.images, joined.items);
        try timeline.set(&data.image_names, names.items);
    }
    /// Reconciles the optimistic pending user row once `turn/start` returns `item_id`.
    /// Renames it in place if the server item event has not arrived yet; drops it if already
    /// present under `item_id` or if the command produced no item.
    pub fn confirm_pending_user(timeline: *Timeline, item_id: []const u8) Error!void {
        const index = timeline.find(PENDING_USER_ID) orelse return;
        if (item_id.len == 0 or timeline.find(item_id) != null) {
            timeline.remove_pending_user();
            return;
        }
        var data = timeline.rows.get(index);
        try timeline.set(&data.id, item_id);
        timeline.rows.set(index, data);
        timeline.touch(index);
    }

    /// Removes any optimistic pending user row (on refusal, race-to-queue, or disconnect).
    pub fn remove_pending_user(timeline: *Timeline) void {
        const index = timeline.find(PENDING_USER_ID) orelse return;
        const data = timeline.rows.get(index);
        timeline.drop(data.id);
        timeline.drop(data.turn);
        timeline.drop(data.title);
        timeline.drop(data.body);
        timeline.drop(data.extra);
        timeline.drop(data.images);
        timeline.drop(data.image_names);
        timeline.rows.orderedRemove(index);
        timeline.forget_rows();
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
        const items = try scripts_first(scratch, snapshot.items);
        for (items) |item| try timeline.put_item(scratch, item);
        for (snapshot.requests) |request| try timeline.put_request(scratch, request, null);
        try timeline.set_history(snapshot.history_cursor);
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
                timeline.session_status = .running;
                timeline.retry = null;
                break :change .applied;
            },
            .@"turn.completed" => change: {
                const data = try decode(wire.TurnCompletedData, scratch, event.data);
                timeline.turn_status = data.status;
                timeline.session_status = if (data.status == .interrupted) .interrupted else .idle;
                timeline.retry = null;
                break :change .applied;
            },
            // reference: src/agent/api_events.odin:328-330 (a status with a retry: its
            // attempt, its limit and the wait before it)
            .@"status.updated" => change: {
                const data = decode(wire.StatusUpdatedData, scratch, event.data) catch |err|
                    switch (err) {
                        error.BadData => break :change .ignored,
                        else => |rest| return rest,
                    };
                const retry = data.retry orelse break :change .ignored;
                timeline.retry = .{
                    .attempt = retry.attempt,
                    .max = retry.max,
                    .delay_ms = retry.delay_ms,
                };
                timeline.retry_rev +%= 1;
                break :change .applied;
            },
            .@"item.started", .@"item.completed" => change: {
                const rows = timeline.row_count();
                try timeline.put_item(scratch, try decode(wire.Item, scratch, event.data));
                if (timeline.row_count() > rows) {
                    const added = timeline.row(rows);
                    if (added.kind == .user_message and !added.automatic)
                        timeline.prompt_seq = event.seq orelse timeline.last_seq;
                }
                break :change .applied;
            },
            .@"item.delta" => try timeline.put_delta(
                try decode(wire.ItemDeltaData, scratch, event.data),
                @import("time.zig").epoch_ms(event.at),
            ),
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
            .@"item.updated" => try timeline.update_item(
                scratch,
                try decode(wire.ItemUpdatedData, scratch, event.data),
            ),
            .@"queue.updated",
            .@"settings.updated",
            .@"inbox.updated",
            .@"subagent.updated",
            .@"presence.updated",
            .@"stats.updated",
            .@"x-ymir/pty.output",
            .@"x-ymir/oracle",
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
        var previous = timeline.find(item.id);
        var adopted_pending = false;
        if (previous == null and item.kind == .user_message) {
            if (timeline.find(PENDING_USER_ID)) |pending_idx| {
                if (decode(wire.UserMessageData, scratch, item.data)) |fields| {
                    const pending_body = timeline.text(timeline.rows.items(.body)[pending_idx]);
                    const orig = if (fields.@"x-ymir/mention-original-bytes") |n|
                        fields.text[0..@min(n, fields.text.len)]
                    else
                        fields.text;
                    if (!fields.@"x-ymir/notice" and
                        (std.mem.eql(u8, fields.text, pending_body) or
                            std.mem.eql(u8, orig, pending_body)))
                    {
                        previous = pending_idx;
                        adopted_pending = true;
                    }
                } else |_| {}
            }
        }
        const index = previous orelse try timeline.append_row(item.id, item.kind);
        var data = timeline.rows.get(index);
        if (adopted_pending) try timeline.set(&data.id, item.id);
        const was_compacting = previous != null and data.kind == .compaction and
            data.state == .running;
        try timeline.set(&data.turn, item.turn orelse "");
        data.kind = item.kind;
        data.automatic = false;
        data.mention_original_bytes = null;
        data.image_count = 0;
        try timeline.set(&data.images, "");
        try timeline.set(&data.image_names, "");
        data.at_s = @import("time.zig").epoch_seconds(item.at);
        data.state = state_of(item.status);
        const detail_old = data.detail;
        // The code spans of each text; null: none.
        var found: Found = .initFill(null);
        switch (item.kind) {
            .user_message => {
                const fields = try decode(wire.UserMessageData, scratch, item.data);
                try timeline.set(&data.body, fields.text);
                data.detail = .text;
                data.automatic = fields.@"x-ymir/notice";
                data.mention_original_bytes = fields.@"x-ymir/mention-original-bytes";
                const images = fields.images orelse &.{};
                data.image_count = @intCast(@min(images.len, std.math.maxInt(u32)));
                try timeline.set_images(scratch, &data, images);
                data.steer = !data.automatic and timeline.in_turn(index, data.turn);
            },
            .reasoning => {
                const fields = try decode(wire.TextData, scratch, item.data);
                try timeline.set(&data.body, fields.text);
                data.detail = .text;
            },
            .agent_message => {
                const fields = try decode(wire.AgentMessageData, scratch, item.data);
                try timeline.set(&data.body, fields.text);
                try timeline.set(&data.extra, fields.@"x-ymir/error");
                data.detail = .text;
                var lens: Lens = .initFill(0);
                lens.set(.body, data.body.len);
                found = try code_of_highlights(scratch, fields.@"x-ymir/highlight", lens, null);
            },
            .tool_call => {
                const fields = try decode(wire.ToolCallData, scratch, item.data);
                try timeline.set(&data.title, fields.tool);
                try timeline.set(&data.body, if (fields.output.len > 0) fields.output else fields.@"error" orelse "");
                const args = if (fields.args == .null) "" else try std.json.Stringify.valueAlloc(scratch, fields.args, .{});
                try timeline.set(&data.extra, args);
                if (fields.@"x-ymir/pending" and item.status == .running) data.state = .pending;
                var tool: Tool = if (detail_old == .tool) detail_old.tool else .{};
                tool.verb = std.meta.stringToEnum(ToolVerb, fields.tool) orelse .other;
                tool.presentation = fields.@"x-ymir/presentation";
                tool.calls = count_of(fields.result, "calls");
                tool.retained = 0;
                if (retained_envelope(fields.result)) |nested| {
                    if (nested.get("calls")) |calls| {
                        if (calls == .array) {
                            const count = @min(calls.array.items.len, std.math.maxInt(u32));
                            tool.retained = @intCast(count);
                        }
                    }
                }
                var subject: []const u8 = "";
                if (fields.args == .object) {
                    const object = fields.args.object;
                    subject = switch (tool.verb) {
                        .read, .edit, .write, .ls => string_field(object, "path") orelse "",
                        .bash, .shell_list => string_field(object, "command") orelse "",
                        .codemode => string_field(object, "code") orelse "",
                        .ask_user => ask_subject(object),
                        .other => "",
                    };
                    if (tool.verb == .bash) {
                        const end = std.mem.findAny(u8, subject, " \t") orelse subject.len;
                        const shell_verb = std.meta.stringToEnum(enum { ls }, subject[0..end]);
                        if (shell_verb != null) tool.verb = .shell_list;
                    }
                }
                try timeline.set(&tool.subject, subject);
                const source = if (tool.verb == .codemode and fields.result == .object)
                    string_field(fields.result.object, "source") orelse ""
                else
                    "";
                try timeline.set(&tool.source, source);
                try timeline.set(&tool.call_id, fields.@"x-ymir/call_id");
                try timeline.set(&tool.verb_text, fields.tool_verb);
                if (data.state != .running) try timeline.set(&tool.status_text, "");
                tool.is_message = fields.@"x-ymir/message";
                const failed = data.state == .failed;
                tool.error_line = if (failed) error_line_of(fields.result) else 0;
                tool.stop_reason = if (failed) stop_reason_of(fields) else null;
                const run_id: []const u8 = if (fields.args == .object)
                    string_field(fields.args.object, "run") orelse
                        string_field(fields.args.object, "to") orelse
                        string_field(fields.args.object, "id") orelse ""
                else
                    "";
                try timeline.set(&tool.run, run_id);
                if (fields.started_ms > 0) tool.started_ms = fields.started_ms;
                if (fields.ended_ms > 0) tool.ended_ms = fields.ended_ms;
                if (fields.duration_ms != null) tool.duration_ms = fields.duration_ms;
                const item_ms = @import("time.zig").epoch_ms(item.at) orelse 0;
                if (tool.heard_ms == 0) {
                    tool.heard_ms = if (tool.started_ms > 0) tool.started_ms else item_ms;
                } else if (fields.output.len > 0 and item_ms > tool.heard_ms) {
                    tool.heard_ms = item_ms;
                }
                var starts: PatchStarts = @splat(NOT_SHOWN);
                const patch = try tool_patch(scratch, fields, &starts);
                // The real patch shows instead of the changes the arguments name.
                var block = try tool_block(scratch, fields.tool, fields.args);
                if (patch.len > 0 and block.kind == .diff) block = .{};
                if (source.len > 0) block.text = whole_lines_prefix(source, BLOCK_BYTES_MAX);
                try timeline.set(&tool.block, block.text);
                tool.block_kind = block.kind;
                try timeline.set(&tool.patch, patch);
                tool.parent = .none;
                tool.depth = 0;
                try timeline.set(&tool.parent_id, fields.parent orelse "");
                if (fields.parent) |parent_id| {
                    tool.depth = 1;
                    if (timeline.find(parent_id)) |parent| {
                        link_call(&tool, parent, timeline.rows.items(.detail)[parent]);
                    }
                }
                data.detail = .{ .tool = tool };
                // The spans of the output do not color an error.
                var lens: Lens = .initFill(0);
                switch (tool.presentation orelse .source) {
                    .source, .source_cut => {
                        if (fields.output.len > 0) lens.set(.body, data.body.len);
                    },
                    else => {},
                }
                if (block.kind == .script) lens.set(.block, tool.block.len);
                lens.set(.patch, tool.patch.len);
                found = try code_of_highlights(scratch, fields.@"x-ymir/highlight", lens, &starts);
            },
            .command => {
                const fields = try decode(wire.CommandData, scratch, item.data);
                try timeline.set(&data.title, fields.command);
                try timeline.set(&data.body, fields.output);
                data.detail = .{ .command = .{
                    .exit = fields.exit,
                    .exclude = fields.exclude,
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
                data.detail = .{ .notice = .{
                    .level = fields.level,
                    .code = .parse(fields.code),
                } };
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
                data.detail = .{ .compaction = .{
                    .tokens_before = fields.tokens_before,
                    .tokens_after = fields.tokens_after,
                    .reduction_kind = wire.ReductionKind.parse(fields.@"x-ymir/reduction_kind"),
                } };
            },
            .reference => {
                const fields = try decode(wire.ReferenceData, scratch, item.data);
                try timeline.set(&data.title, fields.ref);
                try timeline.set(&data.body, fields.summary orelse "");
                data.detail = .text;
            },
            .subagent => {
                const fields = try decode(wire.SubagentData, scratch, item.data);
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
        // An item with no spans of a text (an older server) shows that text plain.
        for (std.enums.values(CodeTarget)) |target| {
            _ = try timeline.set_code(data.code.getPtr(target), found.get(target) orelse &.{});
        }
        if (detail_old == .tool and data.detail != .tool) {
            timeline.drop(detail_old.tool.subject);
            timeline.drop(detail_old.tool.source);
            timeline.drop(detail_old.tool.call_id);
            timeline.drop(detail_old.tool.parent_id);
            timeline.drop(detail_old.tool.block);
            timeline.drop(detail_old.tool.patch);
            timeline.drop(detail_old.tool.verb_text);
            timeline.drop(detail_old.tool.run);
            timeline.drop(detail_old.tool.status_text);
        }
        const is_compacting = data.kind == .compaction and data.state == .running;
        if (was_compacting) timeline.running_compactions -= 1;
        if (is_compacting) timeline.running_compactions += 1;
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
        const default_str = switch (request.default) {
            .string => |s| s,
            else => "",
        };
        try timeline.set(&request_row.default_text, default_str);
        request_row.timeout_ms = request.@"x-ymir/timeout_ms" orelse 0;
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
    fn put_delta(timeline: *Timeline, delta: wire.ItemDeltaData, at_ms: ?i64) Error!Change {
        const field = std.meta.stringToEnum(DeltaField, delta.field) orelse return .ignored;
        const index = timeline.find(delta.item) orelse return .ignored;
        if (field == .args) {
            if (timeline.rows.items(.kind)[index] != .tool_call) return .ignored;
            var extra = timeline.rows.items(.extra)[index];
            if (delta.offset == 0 and std.mem.eql(u8, timeline.text(extra), "{}")) {
                try timeline.set(&extra, delta.text);
            } else {
                if (delta.offset < 0 or delta.offset > extra.len) return .ignored;
                const offset: u32 = @intCast(delta.offset);
                try timeline.splice(&extra, offset, delta.text);
            }
            timeline.rows.items(.extra)[index] = extra;
            if (delta.text.len > 0) {
                if (at_ms) |ms| {
                    const detail = &timeline.rows.items(.detail)[index];
                    if (detail.* == .tool and ms > detail.tool.heard_ms) detail.tool.heard_ms = ms;
                }
            }
            timeline.touch(index);
            return .applied;
        }
        var body = timeline.rows.items(.body)[index];
        if (delta.offset < 0 or delta.offset > body.len) return .ignored;
        const offset: u32 = @intCast(delta.offset);
        try timeline.splice(&body, offset, delta.text);
        timeline.rows.items(.body)[index] = body;
        if (delta.text.len > 0) {
            if (at_ms) |ms| {
                const detail = &timeline.rows.items(.detail)[index];
                if (detail.* == .tool and ms > detail.tool.heard_ms) detail.tool.heard_ms = ms;
            }
        }
        // The spans of the text the delta replaced go; the spans before it stay.
        const range = timeline.rows.items(.code)[index].getPtr(.body);
        const spans = timeline.code_of(range.*);
        var kept: u32 = range.len;
        while (kept > 0 and spans[kept - 1].start + spans[kept - 1].len > offset) kept -= 1;
        timeline.dead_spans += range.len - kept;
        range.len = kept;
        timeline.touch(index);
        return .applied;
    }

    /// `item.updated`: updates the live `status_text` of tool rows and replaces code spans for the
    /// fields named in `x-ymir/highlight`.
    fn update_item(
        timeline: *Timeline,
        scratch: Allocator,
        update: wire.ItemUpdatedData,
    ) Error!Change {
        if (update.@"x-ymir/highlight" == .null and update.status_text == null) return .ignored;
        const index = timeline.find(update.item) orelse return .ignored;
        var changed = false;
        if (update.status_text) |status| {
            const detail = &timeline.rows.items(.detail)[index];
            if (detail.* == .tool) {
                if (!std.mem.eql(u8, timeline.text(detail.tool.status_text), status)) {
                    try timeline.set(&detail.tool.status_text, status);
                    changed = true;
                }
            }
        }
        if (update.@"x-ymir/highlight" != .null) {
            const view = timeline.row(index);
            var lens: Lens = .initFill(0);
            lens.set(.body, @intCast(view.body.len));
            if (view.detail == .tool and view.detail.tool.block_kind == .script) {
                lens.set(.block, @intCast(view.block.len));
            }
            lens.set(.patch, @intCast(view.patch.len));
            // A script's records name the patch the item made: an update has none.
            const found = try code_of_highlights(scratch, update.@"x-ymir/highlight", lens, null);
            var code = timeline.rows.items(.code)[index];
            for (std.enums.values(CodeTarget)) |target| {
                const spans = found.get(target) orelse continue;
                if (try timeline.set_code(code.getPtr(target), spans)) changed = true;
            }
            timeline.rows.items(.code)[index] = code;
        }
        if (!changed) return .ignored;
        timeline.touch(index);
        return .applied;
    }

    /// Puts `spans` in place of the spans of `range`; false: they are equal. Past
    /// CODE_SPANS_TOTAL_MAX the text keeps no spans.
    fn set_code(timeline: *Timeline, range: *Span, spans: []const CodeSpan) Allocator.Error!bool {
        if (spans_equal(timeline.code_of(range.*), spans)) return false;
        timeline.dead_spans += range.len;
        assert(timeline.dead_spans <= timeline.code_spans.items.len);
        range.* = .{};
        if (spans.len == 0) return true;
        if (spans.len > CODE_SPANS_TOTAL_MAX - timeline.code_spans.items.len) return true;
        const start: u32 = @intCast(timeline.code_spans.items.len);
        try timeline.code_spans.appendSlice(timeline.gpa, spans);
        range.* = .{ .start = start, .len = @intCast(spans.len) };
        return true;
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

    fn compact_spans_if_needed(timeline: *Timeline) Allocator.Error!void {
        if (timeline.dead_spans < COMPACT_SPANS_MIN) return;
        const live = timeline.code_spans.items.len - timeline.dead_spans;
        if (timeline.dead_spans < live) return;
        var fresh: std.ArrayList(CodeSpan) = try .initCapacity(timeline.gpa, live);
        const old = timeline.code_spans.items;
        for (timeline.rows.items(.code)) |*code| {
            for (std.enums.values(CodeTarget)) |target| {
                const range = code.getPtr(target);
                const start: u32 = @intCast(fresh.items.len);
                fresh.appendSliceAssumeCapacity(old[range.start..][0..range.len]);
                range.start = start;
            }
        }
        assert(fresh.items.len == live);
        timeline.code_spans.deinit(timeline.gpa);
        timeline.code_spans = fresh;
        timeline.dead_spans = 0;
    }

    fn compact_if_needed(timeline: *Timeline) Allocator.Error!void {
        try timeline.compact_spans_if_needed();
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
            timeline.rows.items(.images),
            timeline.rows.items(.image_names),
        };
        for (columns) |column| {
            for (column) |*span| move(old, &fresh, span);
        }
        for (timeline.rows.items(.detail)) |*detail| switch (detail.*) {
            .tool => |*tool| {
                move(old, &fresh, &tool.subject);
                move(old, &fresh, &tool.source);
                move(old, &fresh, &tool.call_id);
                move(old, &fresh, &tool.parent_id);
                move(old, &fresh, &tool.block);
                move(old, &fresh, &tool.patch);
                move(old, &fresh, &tool.verb_text);
                move(old, &fresh, &tool.run);
                move(old, &fresh, &tool.status_text);
            },
            .request => |*request_row| {
                move(old, &fresh, &request_row.answer_text);
                move(old, &fresh, &request_row.default_text);
            },
            .text, .command, .file_change, .notice, .compaction => {},
        };
        assert(fresh.items.len == live);
        timeline.store.deinit(timeline.gpa);
        timeline.store = fresh;
        timeline.dead_bytes = 0;
    }
};

/// Moves a row behind `rows` rows put before it: its texts behind `bytes` store bytes, its
/// code ranges behind `spans` code spans, and the rows it names behind `rows`.
fn shift_row(row: *Row, bytes: u32, spans: u32, rows: u32) void {
    for ([_]*Span{
        &row.id,          &row.turn,  &row.title,
        &row.body,        &row.extra, &row.images,
        &row.image_names,
    }) |span|
        span.start += bytes;
    for (std.enums.values(CodeTarget)) |target| row.code.getPtr(target).start += spans;
    switch (row.detail) {
        .tool => |*tool| {
            const texts = [_]*Span{
                &tool.subject,     &tool.call_id, &tool.block,     &tool.patch,
                &tool.status_text, &tool.source,  &tool.verb_text, &tool.run,
                &tool.parent_id,
            };
            for (texts) |span| span.start += bytes;
            if (tool.parent.get()) |parent| tool.parent = .of(parent + rows);
        },
        .request => |*request_row| {
            request_row.answer_text.start += bytes;
            request_row.default_text.start += bytes;
            if (request_row.target.get()) |target| request_row.target = .of(target + rows);
        },
        .text, .command, .file_change, .notice, .compaction => {},
    }
}

/// Line `ordinal` (1-based) of `RowView.images` or `RowView.image_names`; null: no such image.
pub fn user_image(images: []const u8, ordinal: u32) ?[]const u8 {
    assert(ordinal > 0);
    if (images.len == 0) return null;
    var lines = std.mem.splitScalar(u8, images, '\n');
    var at: u32 = 1;
    while (lines.next()) |line| : (at += 1) {
        if (at == ordinal) return line;
    }
    return null;
}

fn move(old: []const u8, fresh: *std.ArrayList(u8), span: *Span) void {
    const start: u32 = @intCast(fresh.items.len);
    fresh.appendSliceAssumeCapacity(old[span.start..][0..span.len]);
    span.start = start;
}

/// The count or the line that a script's details name `key`; 0: none.
fn count_of(result: wire.Value, key: []const u8) u32 {
    if (result != .object) return 0;
    const value = result.object.get(key) orelse return 0;
    return if (value == .integer) std.math.cast(u32, value.integer) orelse 0 else 0;
}

/// The line of the shown code that the error of a script names; 0: none. A resumed run names a
/// line of the script that it resumed, and the card shows the `resume{}` call.
fn error_line_of(result: wire.Value) u32 {
    if (result != .object) return 0;
    const resumed = result.object.get("resumed") orelse wire.Value.null;
    if (resumed == .bool and resumed.bool) return 0;
    return count_of(result, "error_line");
}

/// Why a failed call stopped, when its details name a reason that this client knows. With no
/// reason the call shows as a failure, also when its text is "interrupted": an older server gave
/// that text for each end of a turn, and the status of the turn does not say who ended it.
fn stop_reason_of(fields: wire.ToolCallData) ?StopReason {
    if (fields.result != .object) return null;
    const reason = fields.result.object.get("stop_reason") orelse return null;
    return if (reason == .string) std.meta.stringToEnum(StopReason, reason.string) else null;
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

/// The block of a tool row from the call's arguments: an edit's `old` and `new` (one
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
                        const old = string_field(item.object, "old") orelse continue;
                        const new = string_field(item.object, "new") orelse "";
                        try append_change(scratch, &out, old, new);
                    }
                }
            }
            if (string_field(object, "old")) |old| {
                try append_change(scratch, &out, old, string_field(object, "new") orelse "");
            }
            if (out.items.len == 0) return .{};
            return .{ .kind = .diff, .text = out.items };
        },
    }
}

fn retained_envelope(result: wire.Value) ?std.json.ObjectMap {
    if (result != .object) return null;
    const nested = result.object.get("nestedCalls") orelse return null;
    return switch (nested) {
        .object => |object| object,
        else => null,
    };
}

/// The patch of a tool row (`Tool.patch`). A script's: each successful record of
/// `result.nestedCalls` with a patch, as a path line and its patch lines. A last `\` line counts
/// the records not shown (the server's `omitted` and the records past either size limit).
/// A write's or an edit's: the `patch` of its result. "": none.
fn tool_patch(
    scratch: Allocator,
    fields: wire.ToolCallData,
    starts: *PatchStarts,
) Allocator.Error![]const u8 {
    if (retained_envelope(fields.result)) |nested| return nested_patch(scratch, nested, starts);
    if (fields.@"x-ymir/presentation") |kind| {
        if (kind != .patch and kind != .patch_cut) return "";
    } else {
        _ = std.meta.stringToEnum(PatchTool, fields.tool) orelse return "";
    }
    const result = switch (fields.result) {
        .object => |object| object,
        else => return "",
    };
    return whole_lines_prefix(string_field(result, "patch") orelse "", BLOCK_BYTES_MAX);
}

/// `starts`: where the patch of each record it shows starts.
fn nested_patch(
    scratch: Allocator,
    nested: std.json.ObjectMap,
    starts: *PatchStarts,
) Allocator.Error![]const u8 {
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
        starts[index] = @intCast(out.items.len);
        out.appendSliceAssumeCapacity(patch);
        if (line_end) out.appendAssumeCapacity('\n');
    }
    if (hidden > 0) {
        const noun = if (hidden == 1) "change" else "changes";
        try out.print(scratch, "\\ {d} more {s} not shown\n", .{ hidden, noun });
    }
    return out.items;
}

/// The code spans of each text of a row, from an item's `x-ymir/highlight`; null: no entry
/// names the text.
const Found = std.EnumArray(CodeTarget, ?[]const CodeSpan);
/// The length of each text of a row that spans may color; 0: no span colors it.
const Lens = std.EnumArray(CodeTarget, u32);

/// The spans of `value` (`[{field, index?, spans: [[start, len, role]]}]`) by text: a span
/// moves by the start of its record in the patch and is cut at the end of its text. A span
/// with an unknown role, one past its text and one that starts before the end of the span
/// before it are left out; at most CODE_SPANS_MAX spans per text, HIGHLIGHTS_MAX entries.
fn code_of_highlights(
    scratch: Allocator,
    value: wire.Value,
    lens: Lens,
    starts: ?*const PatchStarts,
) Allocator.Error!Found {
    var found: Found = .initFill(null);
    const entries: []const wire.Value = switch (value) {
        .array => |array| array.items,
        else => return found,
    };
    var lists: std.EnumArray(CodeTarget, std.ArrayList(CodeSpan)) = .initFill(.empty);
    for (entries[0..@min(entries.len, HIGHLIGHTS_MAX)]) |entry| {
        if (entry != .object) continue;
        const field_name = string_field(entry.object, "field") orelse continue;
        const field = std.meta.stringToEnum(HighlightField, field_name) orelse continue;
        const target: CodeTarget = switch (field) {
            .text, .output => .body,
            .@"args.code", .@"result.source" => .block,
            .@"result.patch", .@"x-ymir/nested" => .patch,
        };
        var base: u32 = 0;
        if (field == .@"x-ymir/nested") {
            const record_starts = starts orelse continue;
            const index_value: wire.Value = entry.object.get("index") orelse .{ .integer = 0 };
            const index = u32_of(index_value) orelse continue;
            if (index >= PATCH_RECORDS_MAX) continue;
            base = record_starts[index];
            if (base == NOT_SHOWN) continue;
        }
        if (found.get(target) == null) found.set(target, &.{});
        const spans: []const wire.Value = switch (entry.object.get("spans") orelse continue) {
            .array => |array| array.items,
            else => continue,
        };
        try append_spans(scratch, lists.getPtr(target), spans, base, lens.get(target));
    }
    for (std.enums.values(CodeTarget)) |target| {
        if (found.get(target) != null) found.set(target, lists.get(target).items);
    }
    return found;
}

fn append_spans(
    scratch: Allocator,
    list: *std.ArrayList(CodeSpan),
    spans: []const wire.Value,
    base: u32,
    len: u32,
) Allocator.Error!void {
    for (spans) |value| {
        if (list.items.len >= CODE_SPANS_MAX) return;
        const triple: []const wire.Value = switch (value) {
            .array => |array| array.items,
            else => continue,
        };
        if (triple.len != 3) continue;
        const span_start = u32_of(triple[0]) orelse continue;
        const span_len = u32_of(triple[1]) orelse continue;
        const role_index = u32_of(triple[2]) orelse continue;
        if (role_index >= ROLE_COUNT) continue;
        const start = @as(u64, base) + span_start;
        if (start >= len) continue;
        const end = @min(start + span_len, len);
        if (end <= start) continue;
        if (list.items.len > 0) {
            const last = list.items[list.items.len - 1];
            if (start < last.start + last.len) continue;
        }
        try list.append(scratch, .{
            .start = @intCast(start),
            .len = @intCast(end - start),
            .role = @fromBackingInt(@as(u8, @intCast(role_index))),
        });
    }
}

fn u32_of(value: wire.Value) ?u32 {
    return switch (value) {
        .integer => |number| std.math.cast(u32, number),
        else => null,
    };
}

fn spans_equal(a: []const CodeSpan, b: []const CodeSpan) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (left.start != right.start or left.len != right.len) return false;
        if (left.role != right.role) return false;
    }
    return true;
}

/// The string field `name` of the object field `outer`.
fn inner_string(object: std.json.ObjectMap, outer: []const u8, name: []const u8) ?[]const u8 {
    const inner = object.get(outer) orelse return null;
    return switch (inner) {
        .object => |inner_object| string_field(inner_object, name),
        else => null,
    };
}

/// `items` with each script before its calls: an older server gives a script the place of its end.
fn scripts_first(scratch: Allocator, items: []const wire.Item) Allocator.Error![]const wire.Item {
    var places: std.StringHashMapUnmanaged(u32) = .empty;
    var is_ordered = true;
    for (items, 0..) |item, index| {
        try places.put(scratch, item.id, @intCast(index));
        const parent = parent_of(item) orelse continue;
        if (!places.contains(parent)) is_ordered = false;
    }
    if (is_ordered) return items;
    var ordered: std.ArrayList(wire.Item) = try .initCapacity(scratch, items.len);
    const placed = try scratch.alloc(bool, items.len);
    @memset(placed, false);
    for (items, 0..) |_, index| {
        var chain: [DEPTH_MAX + 1]u32 = undefined;
        var depth: u32 = 0;
        var next: ?u32 = @intCast(index);
        while (next) |at| {
            if (placed[at] or depth == chain.len) break;
            chain[depth] = at;
            depth += 1;
            next = if (parent_of(items[at])) |parent| places.get(parent) else null;
        }
        while (depth > 0) {
            depth -= 1;
            const at = chain[depth];
            if (placed[at]) continue;
            placed[at] = true;
            ordered.appendAssumeCapacity(items[at]);
        }
    }
    assert(ordered.items.len == items.len);
    return ordered.items;
}

/// The item id of the script that runs the call `item`.
fn parent_of(item: wire.Item) ?[]const u8 {
    if (item.kind != .tool_call or item.data != .object) return null;
    return string_field(item.data.object, "parent");
}

fn string_field(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |string| string,
        else => null,
    };
}

/// The first question of an `ask_user` call's arguments, for its row subject.
fn ask_subject(object: std.json.ObjectMap) []const u8 {
    if (object.get("questions")) |questions| {
        if (questions == .array and questions.array.items.len > 0) {
            if (questions.array.items[0] == .object) {
                if (string_field(questions.array.items[0].object, "question")) |q| return q;
            }
        }
    }
    return string_field(object, "question") orelse "";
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

// no reference test: git grep -n "notice_code" a0301b53d -- src/agent (the reference words a
// notice from its code, api_events.odin:369-389; this checks the decode of level and code)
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
        \\  {"id":"i_1","kind":"user_message","status":"completed","at":"1970-01-01T01:02:00Z","data":{"text":"hi","mode":"steer","client":"c"}},
        \\  {"id":"t_a","kind":"tool_call","status":"running","data":{"tool":"bash","args":{"command":"ls"},"x-ymir/pending":true}},
        \\  {"id":"i_2","kind":"command","status":"completed",
        \\   "data":{"command":"ls","output":"a","exit":0}},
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
    try testing.expectEqual(@as(?i64, 3720), timeline.row(0).at_s);
    try testing.expectEqual(null, timeline.row(1).at_s);
    try testing.expectEqual(State.pending, timeline.row(1).state);
    try testing.expectEqualStrings("ls", timeline.row(2).title);
    try testing.expectEqual(Command{ .exit = 0 }, timeline.row(2).detail.command);
    try testing.expectEqualStrings("r_0", timeline.row(3).id);
    try testing.expectEqual(Answer.value, timeline.row(3).detail.request.answer);
    try testing.expectEqualStrings("true", timeline.text(timeline.row(3).detail.request.answer_text));
    try testing.expectEqual(wire.NoticeLevel.warning, timeline.row(4).detail.notice.level);
    try testing.expectEqual(wire.NoticeCode.notify, timeline.row(4).detail.notice.code);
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

// no reference test: git grep -n "history_cursor" a0301b53d -- src/gui (the reference keeps the
// calls of a script in its item and reads the whole history at once)
test "timeline: a call keeps its script when the script comes after it or in an older page" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();
    // The page starts inside the script `s_1`; the script `s_2` is stored at its end.
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":9,"session":{"id":"s","status":"idle","last_seq":9},"items":[
        \\  {"id":"c_1","kind":"tool_call","status":"completed",
        \\   "data":{"tool":"read","args":{"id":"r_1"},"tool_verb":"Read","parent":"s_1"}},
        \\  {"id":"c_2","kind":"tool_call","status":"completed",
        \\   "data":{"tool":"read","args":{},"parent":"s_2"}},
        \\  {"id":"s_2","kind":"tool_call","status":"completed",
        \\   "data":{"tool":"codemode","args":{"code":"two"}}}
        \\ ],"history_cursor":"3"}
    , DECODE));
    try testing.expectEqualStrings("s_2", timeline.row(1).id);
    try testing.expectEqualStrings("c_2", timeline.row(2).id);
    try testing.expectEqual(1, timeline.row(2).detail.tool.parent.get());
    try testing.expect(timeline.first_script_missing());

    try testing.expectEqual(2, try timeline.prepend(
        arena,
        try std.json.parseFromSliceLeaky(wire.ItemsResult, arena,
            \\{"items":[
            \\  {"id":"i_0","kind":"user_message","status":"completed","data":{"text":"go"}},
            \\  {"id":"s_1","kind":"tool_call","status":"completed",
            \\   "data":{"tool":"codemode","args":{"code":"one"}}}
            \\ ]}
        , DECODE),
    ));
    try testing.expect(!timeline.first_script_missing());
    const call = timeline.row(2).detail.tool;
    try testing.expectEqual(1, call.parent.get());
    try testing.expectEqual(1, call.depth);
    // Each text of the row moved with it.
    try testing.expectEqualStrings("r_1", timeline.text(call.run));
    try testing.expectEqualStrings("Read", timeline.text(call.verb_text));
    try testing.expectEqual(3, timeline.row(4).detail.tool.parent.get());
}

// no reference test: git grep -n "history_cursor" a0301b53d -- src/gui (the reference reads
// the whole history at once, app_hist.odin:14)
test "timeline: prepend puts an older page before the first row and keeps its cursor" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":9,"session":{"id":"s","status":"running","last_seq":9},
        \\ "turn":{"id":"t_1","status":"running"},
        \\ "items":[
        \\  {"id":"t_a","kind":"tool_call","status":"running",
        \\   "data":{"tool":"bash","args":{"command":"ls"}}},
        \\  {"id":"i_3","kind":"agent_message","status":"completed","data":{"text":"new"}}
        \\ ],
        \\ "requests":[{"request":"r_1","session":"s","item":"t_a","kind":"tool",
        \\   "reason":"bash: ls","available_decisions":["once"]}],
        \\ "history_cursor":"3"}
    , DECODE);
    try timeline.load(arena, snapshot);
    try testing.expectEqualStrings("3", timeline.history_cursor().?);
    try testing.expectEqual(@as(?u32, 0), timeline.row(2).detail.request.target.get());
    const seen = timeline.revision;

    // A cursor over the limit is refused, and the timeline stays as it was.
    const long_next: [HISTORY_BYTES_MAX + 1]u8 = @splat('1');
    try testing.expectError(error.BadData, timeline.prepend(arena, .{ .next = &long_next }));
    try testing.expectEqual(3, timeline.row_count());
    try testing.expectEqual(seen, timeline.revision);

    const page = try std.json.parseFromSliceLeaky(wire.ItemsResult, arena,
        \\{"items":[
        \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"first"}},
        \\  {"id":"t_0","kind":"tool_call","status":"completed","data":{"tool":"read","args":{}}},
        \\  {"id":"t_a","kind":"tool_call","status":"completed","data":{"tool":"bash","args":{}}}
        \\ ],"next":"1"}
    , DECODE);
    try testing.expectEqual(2, try timeline.prepend(arena, page));
    try testing.expectEqual(5, timeline.row_count());
    try testing.expectEqualStrings("i_1", timeline.row(0).id);
    try testing.expectEqualStrings("first", timeline.row(0).body);
    try testing.expectEqualStrings("read", timeline.row(1).title);
    // The rows before keep their texts and the rows they name, behind the page.
    try testing.expectEqualStrings("t_a", timeline.row(2).id);
    try testing.expectEqualStrings("bash", timeline.row(2).title);
    try testing.expectEqual(State.running, timeline.row(2).state);
    try testing.expectEqualStrings("new", timeline.row(3).body);
    try testing.expectEqualStrings("r_1", timeline.row(4).id);
    try testing.expectEqual(@as(?u32, 2), timeline.row(4).detail.request.target.get());
    try testing.expectEqualStrings("1", timeline.history_cursor().?);
    try testing.expectEqual(null, timeline.changes_since(seen));
    try testing.expectEqual(9, timeline.last_seq);

    // An event after the prepend finds its row at its new index.
    _ = try apply_text(&timeline, arena,
        \\{"seq":10,"session":"s","type":"item.completed","data":{"id":"t_a",
        \\ "kind":"tool_call","status":"completed","data":{"tool":"bash","args":{}}}}
    );
    try testing.expectEqual(State.completed, timeline.row(2).state);

    // The first page: no next, no cursor.
    const first = try std.json.parseFromSliceLeaky(wire.ItemsResult, arena,
        \\{"items":[{"id":"i_0","kind":"agent_message","status":"completed",
        \\ "data":{"text":"zero"}}]}
    , DECODE);
    try testing.expectEqual(1, try timeline.prepend(arena, first));
    try testing.expectEqualStrings("zero", timeline.row(0).body);
    try testing.expectEqualStrings("first", timeline.row(1).body);
    try testing.expectEqual(null, timeline.history_cursor());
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
        \\ "args":{"path":"a","edits":[{"old":"a\nb\n","new":"c"},{"old":"d","new":""}],
        \\  "old":"e","new":"f\ng"}}}}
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

// no reference test: git grep -n PATCH_RECORDS_MAX a0301b53d -- 'src/*_test.odin'
test "timeline: a tool row's patch: a script's records, a write's or an edit's result, or none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    // A script: a path line before each patch, no failed record, the omitted count last.
    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.completed","data":{"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode",
        \\ "args":{"code":"x"},"result":{"nestedCalls":{"calls":[
        \\  {"id":"c/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},"details":{"patch":"@@ -1,1 +1,1 @@\n-a\n+b\n"}},
        \\  {"id":"c/2","name":"edit","status":"error","arguments":{"path":"x.zig"}},
        \\  {"id":"c/3","name":"write","status":"ok","arguments":{"path":"b.zig"},"details":{"patch":"@@ -0,0 +1,1 @@\n+c"}}],
        \\ "complete":false,"omitted":1}}}}}
    );
    try testing.expectEqual(BlockKind.script, timeline.row(0).detail.tool.block_kind);
    const script_patch = "=a.zig\n@@ -1,1 +1,1 @@\n-a\n+b\n=b.zig\n@@ -0,0 +1,1 @@\n+c\n" ++
        "\\ 1 more change not shown\n";
    try testing.expectEqualStrings(script_patch, timeline.row(0).patch);

    // A direct edit's patch shows instead of its arguments' changes; a write has its patch.
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\ "args":{"path":"a","old":"a","new":"b"},
        \\ "result":{"path":"a","edits":1,"line":1,"patch":"@@ -1,1 +1,1 @@\n-a\n+b\n"}}}}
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
        \\ "args":{"path":"a","old":"a","new":"b"},"result":{"path":"a"}}}}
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

// no reference test: git grep -n PATCH_RECORDS_MAX a0301b53d -- 'src/*_test.odin'
test "timeline: a script's patch counts the records past its byte limit as not shown" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();
    const long: [BLOCK_BYTES_MAX]u8 = @splat('x');
    const event = try std.fmt.allocPrint(arena,
        \\{{"seq":1,"session":"s","type":"item.completed","data":{{"id":"i_1","kind":"tool_call","status":"completed","data":{{"tool":"codemode",
        \\ "args":{{"code":"x"}},"result":{{"nestedCalls":{{"calls":[
        \\  {{"id":"c/1","name":"edit","status":"ok","arguments":{{"path":"a"}},"details":{{"patch":"+a\n"}}}},
        \\  {{"id":"c/2","name":"write","status":"ok","arguments":{{"path":"b"}},"details":{{"patch":"+{s}\n"}}}},
        \\  {{"id":"c/3","name":"edit","status":"ok","arguments":{{"path":"c"}},"details":{{"patch":"+c\n"}}}}],
        \\ "complete":true,"omitted":0}}}}}}}}}}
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

/// The text of each code span of `spans` in `text`, with its role, one per line.
fn spans_text(arena: Allocator, text: []const u8, spans: []const CodeSpan) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (spans) |span| try out.writer.print(
        "{t} {s}\n",
        .{ span.role, text[span.start..][0..span.len] },
    );
    return out.written();
}

// no reference test: `git grep -F 'x-ymir/highlight' a0301b53d -- '*_test.odin'`: none
test "timeline: code spans of a script and an edit's patch; bad spans are skipped and the last is cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    // The script "local x = 1": a keyword, a span with an unknown role, a span over the one
    // before, a span before the one before, an unknown field, and a span past the end.
    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.completed","data":{"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode",
        \\ "args":{"code":"local x = 1"},"x-ymir/highlight":[
        \\  {"field":"args.code","spans":[[0,5,1],[6,1,255],[4,2,8],[2,1,8],[10,9,10],"x",[1,2]]},
        \\  {"field":"x-other","spans":[[0,1,1]]}]}}}
    );
    const script = timeline.row(0);
    try testing.expectEqualStrings(
        "keyword local\nnumber 1\n",
        try spans_text(arena, script.block, script.block_code),
    );
    try testing.expectEqual(0, script.body_code.len);
    try testing.expectEqual(0, script.patch_code.len);
    // After a repair the block is the code that ran, and the spans are offsets in it.
    _ = try apply_text(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.completed","data":{
        \\ "id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode",
        \\ "args":{"code":"local\nx = 1"},"result":{"source":"--\nlocal x = 1"},"x-ymir/highlight":[
        \\  {"field":"result.source","spans":[[3,5,1]]}]}}}
    );
    const repaired = timeline.row(0);
    try testing.expectEqualStrings("local\nx = 1", repaired.subject);
    try testing.expectEqualStrings("--\nlocal x = 1", repaired.source);
    try testing.expectEqualStrings(
        "keyword local\n",
        try spans_text(arena, repaired.block, repaired.block_code),
    );

    // An edit's patch: its spans are offsets in the patch.
    _ = try apply_text(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.completed","data":{
        \\ "id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\ "args":{"path":"a.zig","old":"a","new":"b"},
        \\ "result":{"path":"a.zig","patch":"@@ -1 +1 @@\n-const a\n+var b\n"},
        \\ "x-ymir/highlight":[{"field":"result.patch","spans":[[13,5,1],[22,3,1]]}]}}}
    );
    const edit = timeline.row(1);
    try testing.expectEqualStrings(
        "keyword const\nkeyword var\n",
        try spans_text(arena, edit.patch, edit.patch_code),
    );
    // A tool's output spans count only when the output shows; a block that is not a script
    // takes none.
    _ = try apply_text(&timeline, arena,
        \\{"seq":4,"session":"s","type":"item.completed","data":{
        \\ "id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\ "args":{"path":"a.zig","old":"a","new":"b"},"output":"",
        \\ "x-ymir/highlight":[{"field":"output","spans":[[0,1,1]]},{"field":"args.code","spans":[[0,1,1]]}]}}}
    );
    try testing.expectEqual(0, timeline.row(2).body_code.len);
    try testing.expectEqual(0, timeline.row(2).block_code.len);
    _ = try apply_text(&timeline, arena,
        \\{"seq":5,"session":"s","type":"item.completed","data":{
        \\ "id":"i_4","kind":"tool_call","status":"completed","data":{"tool":"read",
        \\ "args":{"path":"a.lua"},"output":"return nil",
        \\ "x-ymir/highlight":[{"field":"output","spans":[[0,6,2],[7,3,7]]}]}}}
    );
    const read = timeline.row(3);
    try testing.expectEqualStrings(
        "keyword_control return\nconstant_builtin nil\n",
        try spans_text(arena, read.body, read.body_code),
    );
}

// no reference test: git grep -n PATCH_RECORDS_MAX a0301b53d -- 'src/*_test.odin'
test "timeline: the spans of a script's nested record move to the record's place in the row's patch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    // Record 1 has no patch: its spans go. Record 9 does not exist.
    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.completed","data":{"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode",
        \\ "args":{"code":"x"},"result":{"nestedCalls":{"calls":[
        \\  {"id":"c/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},"details":{"patch":"@@ -1,1 +1,1 @@\n-a\n+b\n"}},
        \\  {"id":"c/2","name":"edit","status":"error","arguments":{"path":"x.zig"}},
        \\  {"id":"c/3","name":"write","status":"ok","arguments":{"path":"b.zig"},"details":{"patch":"@@ -0,0 +1,1 @@\n+c"}}],
        \\ "complete":true}},
        \\ "x-ymir/highlight":[
        \\  {"field":"x-ymir/nested","spans":[[17,1,5]]},
        \\  {"field":"x-ymir/nested","index":1,"spans":[[0,1,1]]},
        \\  {"field":"x-ymir/nested","index":2,"spans":[[17,1,8]]},
        \\  {"field":"x-ymir/nested","index":9,"spans":[[0,1,1]]}]}}}
    );
    const script = timeline.row(0);
    try testing.expectEqualStrings(
        "=a.zig\n@@ -1,1 +1,1 @@\n-a\n+b\n=b.zig\n@@ -0,0 +1,1 @@\n+c\n",
        script.patch,
    );
    try testing.expectEqualStrings(
        "function a\nstring c\n",
        try spans_text(arena, script.patch, script.patch_code),
    );
}

test "timeline: item.updated replaces the spans of the texts it names; a delta drops the spans past its offset" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    _ = try apply_text(&timeline, arena,
        \\{"seq":1,"session":"s","type":"item.started","data":{"id":"i_1","kind":"agent_message","status":"running","data":{"text":""}}}
    );
    _ = try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":0,"text":"```zig\nconst a = 1;\n```\n"}}
    );
    // A message with no spans yet shows plain.
    try testing.expectEqual(0, timeline.row(0).body_code.len);
    const before = timeline.rows.items(.revision)[0];
    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated","data":{"item":"i_1","x-ymir/highlight":[{"field":"text","spans":[[7,5,1],[17,1,10]]}]}}
    ));
    try testing.expect(timeline.rows.items(.revision)[0] > before);
    const message = timeline.row(0);
    try testing.expectEqualStrings(
        "keyword const\nnumber 1\n",
        try spans_text(arena, message.body, message.body_code),
    );
    // The same spans again, an update with no spans field, and an unknown item change nothing.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated","data":{"item":"i_1","x-ymir/highlight":[{"field":"text","spans":[[7,5,1],[17,1,10]]}]}}
    ));
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated","data":{"item":"i_1","status_text":"x"}}
    ));
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated","data":{"item":"i_9","x-ymir/highlight":[{"field":"text","spans":[[0,1,1]]}]}}
    ));
    // A delta at 17 replaces the number: its span goes, the keyword stays.
    _ = try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_1","field":"text","offset":17,"text":"2;\n```\n"}}
    );
    const cut = timeline.row(0);
    try testing.expectEqualStrings(
        "keyword const\n",
        try spans_text(arena, cut.body, cut.body_code),
    );
    // An update that names no text of the row keeps the spans; an empty list clears them.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated","data":{"item":"i_1","x-ymir/highlight":[{"field":"args.code","spans":[[0,1,1]]}]}}
    ));
    try testing.expectEqual(1, timeline.row(0).body_code.len);
    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated","data":{"item":"i_1","x-ymir/highlight":[{"field":"text","spans":[]}]}}
    ));
    try testing.expectEqual(0, timeline.row(0).body_code.len);
    // The span the delta dropped and the span the empty list dropped.
    try testing.expectEqual(2, timeline.dead_spans);
}

// no reference test: Zig timeline storage of request timeout and mention bytes
test "timeline: stores request timeout, user mention bytes and image count cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    _ = try apply_text(&timeline, arena,
        \\{"session":"s","seq":1,"type":"item.completed","data":{"id":"u_1",
        \\"kind":"user_message","status":"completed","data":{"text":"@a.zig hi",
        \\"images":[{"mime_type":"image/png","base64":"AA=="}],
        \\"x-ymir/mention-original-bytes":9}}}
    );
    const u_row = timeline.row(0);
    try testing.expectEqual(@as(?u64, 9), u_row.mention_original_bytes);
    try testing.expectEqual(@as(u32, 1), u_row.image_count);

    _ = try apply_text(&timeline, arena,
        \\{"session":"s","seq":2,"type":"request.opened","data":{"request":"req_1",
        \\"session":"s","kind":"confirm","title":"Allow?","x-ymir/timeout_ms":15000}}
    );
    try testing.expectEqual(@as(i64, 15_000), timeline.row(1).detail.request.timeout_ms);

    _ = try apply_text(&timeline, arena,
        \\{"session":"s","seq":3,"type":"item.started","data":{"id":"t_1",
        \\"kind":"tool_call","status":"running","data":{"tool":"codemode",
        \\"x-ymir/message":true}}}
    );
    try testing.expect(timeline.row(2).detail.tool.is_message);
    // The client makes the layout of a script itself: the server's display changes no row.
    try testing.expectEqual(.ignored, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated","data":{"item":"t_1",
        \\"x-ymir/lua_display":{"lines":["step 1"]}}}
    ));
}

test "timeline: a failed script keeps the line of its error and why it stopped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct {
        status: []const u8 = "failed",
        fields: []const u8,
        line: u32 = 0,
        reason: ?StopReason = null,
    };
    const cases = [_]Case{
        .{ .fields = "\"result\":{\"error_line\":7,\"stop_reason\":null}", .line = 7 },
        .{ .fields = "\"result\":{\"stop_reason\":\"cancelled\"}", .reason = .cancelled },
        .{ .fields = "\"result\":{\"stop_reason\":\"steered\"}", .reason = .steered },
        .{ .fields = "\"result\":{\"stop_reason\":\"timed_out\"}", .reason = .timed_out },
        .{ .fields = "\"result\":{\"stop_reason\":\"run_limit\"}", .reason = .run_limit },
        // An older server: each end of a turn gave this text, so no person is named.
        .{ .fields = "\"error\":\"interrupted\"" },
        .{ .fields = "\"result\":{\"stop_reason\":\"turn_failed\"},\"error\":\"interrupted\"" },
        // The line of a resumed run is a line of the script that it resumed.
        .{ .fields = "\"result\":{\"error_line\":7,\"resumed\":true}" },
        // Another server: a reason that is not known, one of another type, and none.
        .{ .fields = "\"result\":{\"stop_reason\":\"new_reason\"}" },
        .{ .fields = "\"result\":{\"error_line\":-1,\"stop_reason\":1}" },
        .{ .fields = "\"result\":{\"ms\":1}" },
        .{
            .status = "completed",
            .fields = "\"result\":{\"error_line\":7,\"stop_reason\":\"timed_out\"}",
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.fields});
        var timeline: Timeline = .init(testing.allocator);
        defer timeline.deinit();
        const event = try std.mem.concat(arena, u8, &.{
            "{\"session\":\"s\",\"seq\":1,\"type\":\"item.completed\",\"data\":{\"id\":\"t_1\",",
            "\"kind\":\"tool_call\",\"status\":\"",
            case.status,
            "\",\"data\":{\"tool\":\"codemode\",",
            case.fields,
            "}}}",
        });
        _ = try apply_text(&timeline, arena, event);
        const tool = timeline.row(0).detail.tool;
        try testing.expectEqual(case.line, tool.error_line);
        try testing.expectEqual(case.reason, tool.stop_reason);
    }
}

// no reference test: git grep -n 'session_status' a0301b53d -- 'src/*_test.odin' finds none.
test "timeline: turn.started and turn.completed update session_status immediately" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    try testing.expectEqual(wire.SessionStatus.idle, timeline.session_status);
    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":1,"type":"turn.started","data":{"id":"t_1","status":"running"}}
    ));
    try testing.expectEqual(wire.SessionStatus.running, timeline.session_status);
    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":2,"type":"turn.completed","data":{"turn":"t_1","status":"completed"}}
    ));
    try testing.expectEqual(wire.SessionStatus.idle, timeline.session_status);
    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":3,"type":"turn.started","data":{"id":"t_2","status":"running"}}
    ));
    try testing.expectEqual(wire.SessionStatus.running, timeline.session_status);
    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":4,"type":"turn.completed",
        \\"data":{"turn":"t_2","status":"interrupted"}}
    ));
    try testing.expectEqual(wire.SessionStatus.interrupted, timeline.session_status);
}

test "timeline: item.updated stores tool status_text and clears it when the tool completes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":1,"type":"item.started","data":{"id":"c0",
        \\"kind":"tool_call","status":"running",
        \\"data":{"tool":"bash","args":{"command":"./test.sh"}}}}
    ));
    try testing.expectEqualStrings("", timeline.row(0).status_text);

    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated",
        \\"data":{"item":"c0","status_text":"Checks 1/3 · agent"}}
    ));
    try testing.expectEqualStrings("Checks 1/3 · agent", timeline.row(0).status_text);

    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","type":"item.updated",
        \\"data":{"item":"c0","status_text":"Checks 2/3 · harness"}}
    ));
    try testing.expectEqualStrings("Checks 2/3 · harness", timeline.row(0).status_text);
    try testing.expectEqualStrings("Checks 2/3 · harness", timeline.row(0).status_text);

    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":2,"type":"item.completed","data":{"id":"c0",
        \\"kind":"tool_call","status":"completed","data":{"tool":"bash","output":"ok"}}}
    ));
}

test "timeline: pending user row is adopted in place by matching item and removed on rollback" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    // 1. Server item arriving before confirm adopts the pending row in place without duplicating.
    try timeline.set_pending_user(arena, "hello", &.{});
    try testing.expectEqual(@as(u32, 1), timeline.row_count());
    try testing.expectEqualStrings(Timeline.PENDING_USER_ID, timeline.row(0).id);
    try testing.expectEqual(State.pending, timeline.row(0).state);

    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":1,"type":"item.completed","data":{"id":"u_1",
        \\"kind":"user_message","status":"completed","data":{"text":"hello"}}}
    ));
    try testing.expectEqual(@as(u32, 1), timeline.row_count());
    try testing.expectEqualStrings("u_1", timeline.row(0).id);
    try testing.expectEqual(State.completed, timeline.row(0).state);
    try timeline.confirm_pending_user("u_1");
    try testing.expectEqual(@as(u32, 1), timeline.row_count());

    // 2. Confirm arriving before server item renames the pending row so the item updates it.
    try timeline.set_pending_user(arena, "second", &.{});
    try testing.expectEqual(@as(u32, 2), timeline.row_count());
    try timeline.confirm_pending_user("u_2");
    try testing.expectEqualStrings("u_2", timeline.row(1).id);
    try testing.expectEqual(.applied, try apply_text(&timeline, arena,
        \\{"session":"s","seq":2,"type":"item.completed","data":{"id":"u_2",
        \\"kind":"user_message","status":"completed","data":{"text":"second"}}}
    ));
    try testing.expectEqual(@as(u32, 2), timeline.row_count());
    try testing.expectEqual(State.completed, timeline.row(1).state);

    // 3. Remove drops the pending row cleanly on refusal or race.
    try timeline.set_pending_user(arena, "third", &.{});
    try testing.expectEqual(@as(u32, 3), timeline.row_count());
    timeline.remove_pending_user();
    try testing.expectEqual(@as(u32, 2), timeline.row_count());
}

test "timeline: live args item.delta streams into pending tool_call row before execution" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();

    try testing.expectEqual(.applied, try apply_text(
        &timeline,
        arena,
        "{\"seq\":1,\"session\":\"s\",\"type\":\"item.started\"," ++
            "\"data\":{\"id\":\"t_1\",\"kind\":\"tool_call\",\"status\":\"running\"," ++
            "\"data\":{\"tool\":\"edit\",\"args\":{}," ++
            "\"x-ymir/pending\":true,\"x-ymir/call_id\":\"c1\"}}}",
    ));
    try testing.expectEqual(@as(u32, 1), timeline.row_count());
    try testing.expectEqual(State.pending, timeline.row(0).state);
    try testing.expectEqualStrings("{}", timeline.row(0).extra);

    // Live arg deltas replace the initial "{}" placeholder and grow incrementally.
    try testing.expectEqual(.applied, try apply_text(
        &timeline,
        arena,
        "{\"seq\":2,\"session\":\"s\",\"type\":\"item.delta\"," ++
            "\"data\":{\"item\":\"t_1\",\"field\":\"args\",\"offset\":0," ++
            "\"text\":\"{\\\"path\\\":\\\"a.zig\\\",\"}}",
    ));
    try testing.expectEqualStrings("{\"path\":\"a.zig\",", timeline.row(0).extra);

    try testing.expectEqual(.applied, try apply_text(
        &timeline,
        arena,
        "{\"seq\":3,\"session\":\"s\",\"type\":\"item.delta\"," ++
            "\"data\":{\"item\":\"t_1\",\"field\":\"args\",\"offset\":16," ++
            "\"text\":\"\\\"replace\\\":\\\"ok\\\"}\"}}",
    ));
    try testing.expectEqualStrings(
        "{\"path\":\"a.zig\",\"replace\":\"ok\"}",
        timeline.row(0).extra,
    );

    // Transition to running keeps the row and updates to canonical args.
    try testing.expectEqual(.applied, try apply_text(
        &timeline,
        arena,
        "{\"seq\":4,\"session\":\"s\",\"type\":\"item.started\"," ++
            "\"data\":{\"id\":\"t_1\",\"kind\":\"tool_call\",\"status\":\"running\"," ++
            "\"data\":{\"tool\":\"edit\",\"args\":{\"path\":\"a.zig\",\"replace\":\"ok\"}," ++
            "\"x-ymir/call_id\":\"c1\"}}}",
    ));
    try testing.expectEqual(@as(u32, 1), timeline.row_count());
    try testing.expectEqual(State.running, timeline.row(0).state);
    try testing.expectEqualStrings(
        "{\"path\":\"a.zig\",\"replace\":\"ok\"}",
        timeline.row(0).extra,
    );
    // Non-tool rows ignore field="args" deltas without corrupting extra.
    try testing.expectEqual(.applied, try apply_text(
        &timeline,
        arena,
        "{\"seq\":5,\"session\":\"s\",\"type\":\"item.started\"," ++
            "\"data\":{\"id\":\"a_1\",\"kind\":\"agent_message\",\"status\":\"running\"," ++
            "\"data\":{\"text\":\"hi\"}}}",
    ));
    try testing.expectEqual(.ignored, try apply_text(
        &timeline,
        arena,
        "{\"seq\":6,\"session\":\"s\",\"type\":\"item.delta\"," ++
            "\"data\":{\"item\":\"a_1\",\"field\":\"args\",\"offset\":0,\"text\":\"bad\"}}",
    ));
    try testing.expectEqualStrings("", timeline.row(1).extra);
}
