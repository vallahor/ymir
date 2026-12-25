//! The session API's constants and the message types that the server encodes and decodes.
//! Member order is wire order: the codec writes members in declaration order.

const std = @import("std");
const assert = std.debug.assert;
const codec = @import("codec.zig");
const methods = @import("methods.zig");
const frame = @import("frame.zig");
const model_catalog = @import("../catalog/model_catalog.zig");

pub const Raw = codec.Raw;
pub const Level = methods.Level;

pub const PROTOCOL_VERSION: i64 = 1;
/// The most queued prompts of one session.
pub const QUEUE_MAX: u32 = 64;
pub const MESSAGE_BYTES_MAX = frame.MESSAGE_BYTES_MAX;
pub const OUTPUT_BYTES_MAX = frame.OUTPUT_BYTES_MAX;

// Vocabularies: each tag is its wire name.

pub const SessionStatus = enum { idle, running, interrupted };
pub const TurnStatus = enum { running, completed, interrupted, failed };
pub const ItemStatus = enum { running, completed, failed };
pub const TurnMode = enum { steer, queue };
/// `session/subscribe` `snapshot`; auto is the default and the zero value.
pub const SnapshotMode = enum { auto, full, none };
pub const SettingLayer = enum { default, global, project_shared, project, session };
pub const WriteScope = enum { session, project, global };
pub const NoticeLevel = enum { info, warning, @"error" };
pub const SettingType = enum { string, integer, number, boolean, array, object };
/// What a server request asks: tool, command, file_change and credential_egress go with
/// `request/approval`, the others are the dialogs of `request/dialog`.
pub const RequestKind = enum {
    tool,
    command,
    file_change,
    credential_egress,
    select,
    confirm,
    input,
    editor,
};
/// Where an injected credential may appear on an outbound HTTP request.
/// Closed set matching `vault.types.FillPlacement`; unknown wire strings fail decoding.
pub const CredentialPlacement = enum { headers_only, query, body_json, basic_auth };
/// The answer to an approval request on the wire (request/respond, request.resolved). Session
/// and project grants go to that settings layer.
pub const ApprovalDecision = enum { once, session, project, deny, cancel };
pub const FileChangeKind = enum { add, modify, delete, rename };
pub const FsKind = enum { file, dir, link };
pub const VcsKind = enum { git, jj };
pub const ItemKind = enum {
    user_message,
    agent_message,
    reasoning,
    tool_call,
    command,
    file_change,
    request,
    notice,
    mail,
    compaction,
    reference,
    subagent,
    @"x-ymir/custom",
};
pub const EventType = enum {
    @"session.updated",
    @"turn.started",
    @"turn.completed",
    @"item.started",
    @"item.delta",
    @"item.updated",
    @"item.completed",
    @"queue.updated",
    @"request.opened",
    @"request.resolved",
    @"settings.updated",
    @"inbox.updated",
    @"subagent.updated",
    @"presence.updated",
    @"status.updated",
    @"stats.updated",
    resync,
    @"x-ymir/pty.output",
    @"x-ymir/oracle",
    @"x-ymir/grammar.notice",
    @"x-ymir/backlog.changed",
    /// One grammar of an `x-ymir/grammars/install`: it runs, it is installed or it failed.
    @"x-ymir/grammar.progress",
    /// The end of an `x-ymir/grammars/install`: the grammars installed and the ones that failed.
    @"x-ymir/grammars.installed",

    /// A durable event has a seq and is stored in the session log.
    pub fn durable(event_type: EventType) bool {
        return switch (event_type) {
            .@"session.updated",
            .@"turn.started",
            .@"turn.completed",
            .@"item.started",
            .@"item.completed",
            .@"queue.updated",
            .@"request.opened",
            .@"request.resolved",
            .@"settings.updated",
            .@"inbox.updated",
            .@"subagent.updated",
            => true,
            .@"item.delta",
            .@"item.updated",
            .@"presence.updated",
            .@"status.updated",
            .@"stats.updated",
            .resync,
            .@"x-ymir/pty.output",
            .@"x-ymir/oracle",
            .@"x-ymir/grammar.notice",
            .@"x-ymir/backlog.changed",
            .@"x-ymir/grammar.progress",
            .@"x-ymir/grammars.installed",
            => false,
        };
    }
};

// Model

pub const Author = struct {
    id: []const u8,
    name: []const u8,
    /// "local", "link:<id>", "session:<id>" or "agent".
    via: []const u8,

    /// The author `via` of a prompt that an agent wrote (a subagent's task).
    pub const AGENT_VIA = "agent";
    /// The author `via` prefix of a text that another session sent.
    pub const SESSION_VIA_PREFIX = "session:";

    /// True when `via` identifies an agent-authored prompt (a subagent task or another session).
    pub fn is_agent_via(via: []const u8) bool {
        return std.mem.eql(u8, via, AGENT_VIA) or
            std.mem.startsWith(u8, via, SESSION_VIA_PREFIX);
    }

    pub fn is_agent(author: Author) bool {
        return is_agent_via(author.via);
    }
};

pub const ParentRef = struct {
    session: []const u8,
    item: []const u8,
};

pub const RunInfo = struct {
    orchestrator: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
    state: []const u8,
};

/// Writer-lock state of a session database.
pub const SessionLockState = enum { free, held, held_outside };

pub const Session = struct {
    id: []const u8,
    project: []const u8,
    title: []const u8,
    parent: ?ParentRef = null,
    created_at: []const u8,
    status: SessionStatus,
    settings_rev: i64,
    last_seq: i64,
    run: ?RunInfo = null,
    held: bool = false,
    held_outside: bool = false,
    lock: ?SessionLockState = null,
    pub const omit_empty = .{ "held", "held_outside" };
};

pub const Usage = struct {
    input: i64,
    output: i64,
    cache_read: i64,
    cache_write: i64,
    cost: f64,
};

pub const Turn = struct {
    id: []const u8,
    started_seq: i64,
    status: TurnStatus,
    input_item: []const u8,
    author: Author,
    started_at: []const u8,
    ended_at: ?[]const u8 = null,
};

/// An item whose `data` is a `Data`, the data type of its kind.
pub fn ItemOf(comptime Data: type) type {
    return struct {
        id: []const u8,
        turn: ?[]const u8 = null,
        kind: ItemKind,
        author: ?Author = null,
        status: ItemStatus,
        at: []const u8,
        data: Data,
    };
}

/// An item with its data as JSON text.
pub const Item = ItemOf(Raw);

/// Attachment limits for one input, before base64 and JSON encoding.
pub const INPUT_IMAGES_MAX = 8;
pub const INPUT_IMAGE_BYTES_MAX = 2 * 1024 * 1024;
/// The longest file name that common file systems take.
pub const INPUT_IMAGE_NAME_BYTES_MAX = 255;

pub const Image = struct {
    mime_type: []const u8,
    base64: []const u8,
    /// The file name for a person, with no control character; empty: the client gave none.
    name: []const u8 = "",

    pub const omit_empty = .{"name"};
};

pub const Input = struct {
    text: []const u8,
    images: []const Image = &.{},
    pub const omit_empty = .{"images"};
};

pub const UserMessageData = struct {
    text: []const u8,
    images: []const Image = &.{},
    mode: TurnMode,
    client: []const u8,
    /// The end of the user's own bytes before a suffix the backend adds.
    @"x-ymir/mention-original-bytes": i64 = 0,
    /// The agent's own message in the user role (a notice, held mail): not a prompt.
    @"x-ymir/notice": bool = false,
    pub const omit_empty = .{ "images", "x-ymir/mention-original-bytes", "x-ymir/notice" };
};

/// The colour role of a highlight span. A client has the same names in the same order: the wire
/// sends the index (`HighlightSpan`).
pub const HighlightRole = enum(u8) {
    plain,
    keyword,
    keyword_control,
    keyword_import,
    type,
    function,
    constant,
    constant_builtin,
    string,
    string_escape,
    number,
    boolean,
    comment,
    punctuation,
    punct_bracket,
    variable_builtin,
    property,
    attribute,
    operator,
    keyword_operator,
    keyword_directive,
    punct_delimiter,
    punct_special,
    string_special,
    function_macro,
    namespace,
    module,
    label,
    macro,
    todo,
    debug,
    lifetime,
    text_literal,
    text_uri,
    parameter,
    parameter_reference,
    tag,
    tag_delimiter,
    tag_attribute,
    tag_tsx,
};

/// One highlight span: `[start, len, role]`, a byte range of the field's text and the index
/// of its `HighlightRole`.
pub const HighlightSpan = [3]u32;

/// The text a set of highlight spans colours.
pub const HighlightField = enum {
    /// A script call's `args.code`.
    @"args.code",
    /// The `source` of a script call's `result`: the code after a repair, in place of `args.code`.
    @"result.source",
    /// The `output` of a read with a path.
    output,
    /// The `patch` of a write's or an edit's `result`.
    @"result.patch",
    /// The `details.patch` of record `index` of `x-ymir/nested`.
    @"x-ymir/nested",
    /// An agent message's `text` (its fenced code blocks with a language).
    text,
};

/// The highlight spans of one field of an item, sorted by start, none overlapping.
pub const Highlight = struct {
    field: HighlightField,
    /// The record of `x-ymir/nested`; 0 for another field.
    index: u32 = 0,
    spans: []const HighlightSpan,
    pub const omit_empty = .{"index"};
};

pub const AgentMessageData = struct {
    text: []const u8,
    /// The request failed after this text (status failed).
    @"x-ymir/error": []const u8 = "",
    @"x-ymir/highlight": []const Highlight = &.{},
    pub const omit_empty = .{ "x-ymir/error", "x-ymir/highlight" };
};

pub const Presentation = enum {
    source,
    source_unknown,
    source_cut,
    patch,
    patch_cut,
    stdout,
    stdout_ansi,
    failed,
};

pub const ToolCallData = struct {
    @"x-ymir/presentation": ?Presentation = null,
    tool: []const u8,
    args: Raw,
    output: []const u8 = "",
    result: Raw = .{},
    @"error": ?[]const u8 = null,
    /// The item of the tool that runs this one.
    parent: ?[]const u8 = null,
    /// The model asked for the call and it has not started.
    @"x-ymir/pending": bool = false,
    /// The agent's id of the call.
    @"x-ymir/call_id": []const u8 = "",
    /// The agent gave the call no id.
    @"x-ymir/no_id": bool = false,
    @"x-ymir/message": bool = false,
    /// The calls a script ran.
    @"x-ymir/nested": Raw = .{},
    @"x-ymir/highlight": []const Highlight = &.{},
    /// A codemode call's display of its script, on its started and completed items.
    @"x-ymir/lua_display": Raw = .{},
    /// Wall-clock milliseconds when the call started (0: unknown).
    started_ms: i64 = 0,
    /// Wall-clock milliseconds when the call ended (0: running or unknown).
    ended_ms: i64 = 0,
    /// Elapsed milliseconds (`ended_ms - started_ms`); null while running or unknown.
    duration_ms: ?i64 = null,
    /// Action verb for Ymir's own tools ("Asked", "Waited for", ...); empty: derive from `tool`.
    tool_verb: []const u8 = "",
    pub const omit_empty = .{
        "output",             "result",         "x-ymir/pending", "x-ymir/call_id",
        "x-ymir/no_id",       "x-ymir/message", "x-ymir/nested",  "x-ymir/highlight",
        "x-ymir/lua_display", "started_ms",     "ended_ms",       "tool_verb",
    };
};

pub const ReasoningData = struct {
    text: []const u8,
    redacted: bool = false,
    pub const omit_empty = .{"redacted"};
};

pub const CommandData = struct {
    command: []const u8,
    /// Kept out of the model context.
    exclude: bool = false,
    output: []const u8 = "",
    exit: ?i64 = null,
    pub const omit_empty = .{ "exclude", "output" };
};

pub const FileChangeData = struct {
    path: []const u8,
    kind: FileChangeKind,
    diff: []const u8,
};

/// A `request` item: the request and, when answered, its answer.
pub const RequestData = struct {
    request: Request,
    answer: ?RequestResolvedData = null,
};

pub const NoticeData = struct {
    level: NoticeLevel,
    text: []const u8,
    /// What said it.
    code: ?[]const u8 = null,
    /// The code's parts; a client words the notice from them.
    @"x-ymir/args": []const []const u8 = &.{},
    pub const omit_empty = .{"x-ymir/args"};
};

pub const MailData = struct {
    from: []const u8,
    hops: i64,
    chain: []const []const u8 = &.{},
    text: []const u8,
    refs: []const []const u8 = &.{},
    pub const omit_empty = .{ "chain", "refs" };
};

/// How a compaction reduced context (`CompactionData.x-ymir/reduction_kind`).
pub const ReductionKind = enum {
    unknown,
    history_summary,
    tool_results,

    pub fn wire(kind: ReductionKind) []const u8 {
        return switch (kind) {
            .unknown => "",
            .history_summary => "history_summary",
            .tool_results => "tool_results",
        };
    }
};

pub const CompactionData = struct {
    summary: []const u8,
    /// -1: not measured.
    tokens_before: i64,
    /// -1: not measured.
    tokens_after: i64,
    /// manual, threshold or overflow.
    @"x-ymir/reason": []const u8 = "",
    @"x-ymir/reduction_kind": []const u8 = "",
    /// Status failed: why.
    @"x-ymir/error": []const u8 = "",
    /// Status failed: cancelled, nothing happened.
    @"x-ymir/aborted": bool = false,
    /// The same compaction again: no status line.
    @"x-ymir/quiet": bool = false,
    pub const omit_empty = .{
        "x-ymir/reason",
        "x-ymir/reduction_kind",
        "x-ymir/error",
        "x-ymir/aborted",
        "x-ymir/quiet",
    };
};

/// An agent's custom message: a display row, or a skill mark.
pub const XCustomData = struct {
    custom_type: []const u8,
    display: bool = false,
    text: []const u8 = "",
    details: Raw = .{},
    pub const omit_empty = .{ "display", "text", "details" };
};

pub const SeqRange = struct {
    from_seq: i64,
    to_seq: i64,
};

pub const ReferenceData = struct {
    ref: []const u8,
    range: ?SeqRange = null,
    summary: ?[]const u8 = null,
};

pub const SubagentData = struct {
    session: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
};

/// The data type of an item kind.
pub fn ItemData(comptime kind: ItemKind) type {
    return switch (kind) {
        .user_message => UserMessageData,
        .agent_message => AgentMessageData,
        .reasoning => ReasoningData,
        .tool_call => ToolCallData,
        .command => CommandData,
        .file_change => FileChangeData,
        .request => RequestData,
        .notice => NoticeData,
        .mail => MailData,
        .compaction => CompactionData,
        .reference => ReferenceData,
        .subagent => SubagentData,
        .@"x-ymir/custom" => XCustomData,
    };
}

/// Safe, secret-free metadata for a credential egress approval card (`request/approval`
/// with `kind == .credential_egress`). NEVER carries raw secret bytes.
pub const CredentialEgressCard = struct {
    credential_id: []const u8,
    host: []const u8,
    port: u16,
    allow_http: bool = false,
    placement: CredentialPlacement = .headers_only,
    handle_id: ?[]const u8 = null,
    reason: []const u8 = "",
    pub const omit_empty = .{"reason"};
};

/// An approval or a dialog: the params of `request/approval` and `request/dialog`, and an
/// entry of a snapshot.
pub const Request = struct {
    request: []const u8,
    session: []const u8,
    item: ?[]const u8 = null,
    kind: RequestKind,
    /// Approvals: what runs.
    reason: []const u8 = "",
    /// Dialogs.
    title: []const u8 = "",
    /// Dialogs.
    message: []const u8 = "",
    /// Select.
    options: []const []const u8 = &.{},
    /// Input, editor, confirm.
    default: Raw = .{},
    /// Approvals.
    available_decisions: []const ApprovalDecision = &.{},
    /// Safe metadata for `kind == .credential_egress` approvals (never carries secret bytes).
    credential_egress: ?CredentialEgressCard = null,
    /// The agent answers the request itself after this time (0: never).
    @"x-ymir/timeout_ms": i64 = 0,
    pub const omit_empty = .{
        "reason",
        "title",
        "message",
        "options",
        "default",
        "available_decisions",
        "x-ymir/timeout_ms",
    };
};

/// `offered`: the agent has a copy of the steer and did not read it yet.
pub const QueueHandoff = enum { offered };

pub const QueueEntry = struct {
    id: []const u8,
    author: Author,
    text: []const u8,
    mode: TurnMode,
    at: []const u8,
    image_count: u8 = 0,
    /// Absent: the message waits in the runner.
    handoff: ?QueueHandoff = null,
    pub const omit_empty = .{ "image_count", "handoff" };
};

pub const MailEntry = struct {
    id: []const u8,
    from: []const u8,
    text: []const u8,
    at: []const u8,
    hops: i64 = 0,
    refs: []const []const u8 = &.{},
    pub const omit_empty = .{ "hops", "refs" };
};

pub const SubagentPlanSummary = struct {
    id: i64,
    title: []const u8 = "",
    state: []const u8 = "",
    step_title: []const u8 = "",
    step_state: []const u8 = "",
    steps_total: i64 = 0,
    steps_done: i64 = 0,
    pub const omit_empty = .{
        "title",       "state",      "step_title", "step_state",
        "steps_total", "steps_done",
    };
};

/// Thinking/effort level of a subagent run on the wire.
pub const SubagentEffort = enum { adaptive, off, low, medium, high, xhigh };

/// The workflow progress of a workflow run on `SubagentInfo.workflow`: its name and last
/// `workflow_step` row.
pub const SubagentWorkflow = struct {
    name: []const u8 = "",
    step: u32 = 0,
    verb: []const u8 = "",
    state: []const u8 = "",
    reason: []const u8 = "",
    graph: ?WorkflowGraphSnapshot = null,
    pub const omit_empty = .{ "name", "step", "verb", "state", "reason" };
};

pub const SubagentInfo = struct {
    session: []const u8,
    state: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
    model: []const u8 = "",
    effort: ?SubagentEffort = null,
    usage: ?Usage = null,
    name: []const u8 = "",
    task: []const u8 = "",
    agent: []const u8 = "",
    role: []const u8 = "",
    phase: []const u8 = "",
    reason: []const u8 = "",
    activity: []const u8 = "",
    needs_you: bool = false,
    paused: bool = false,
    held_by: []const u8 = "",
    held_reason: []const u8 = "",
    diff_add: i64 = 0,
    diff_del: i64 = 0,
    diff_files: i64 = 0,
    diff_ready: bool = false,
    parent_id: []const u8 = "",
    of: []const u8 = "",
    depth: i64 = 0,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    worktree: []const u8 = "",
    base: []const u8 = "",
    result: []const u8 = "",
    @"error": []const u8 = "",
    plan_summary: ?SubagentPlanSummary = null,
    running_tool: ?struct { call: []const u8, since_ms: i64 } = null,
    workflow: ?SubagentWorkflow = null,
    /// The tokens of its last single model call: its context size. `usage` holds sums.
    context_tokens: i64 = 0,
    pub const omit_empty = .{
        "context_tokens",
        "model",
        "name",
        "task",
        "agent",
        "role",
        "phase",
        "reason",
        "activity",
        "needs_you",
        "paused",
        "held_by",
        "held_reason",
        "diff_add",
        "diff_del",
        "diff_files",
        "diff_ready",
        "parent_id",
        "of",
        "depth",
        "started_ms",
        "ended_ms",
        "worktree",
        "base",
        "result",
        "error",
    };
};

pub const Presence = struct {
    client: []const u8,
    author: Author,
    level: Level,
    device: []const u8,
    since: []const u8,
    last_input: ?[]const u8 = null,
};

pub const SettingLayerValue = struct {
    scope: SettingLayer,
    value: Raw,
    refused: bool = false,
    pub const omit_empty = .{"refused"};
};

pub const SettingValue = struct {
    key: []const u8,
    value: Raw,
    scope: SettingLayer,
    chain: []const SettingLayerValue = &.{},
    pub const omit_empty = .{"chain"};
};

// Events

/// The params of the `event` notification. `seq` comes first, so a router finds it at the
/// start of the params; it is set on durable events only.
pub fn EventOf(comptime Data: type) type {
    return struct {
        seq: ?i64 = null,
        session: []const u8,
        turn: ?[]const u8 = null,
        item: ?[]const u8 = null,
        type: EventType,
        author: ?Author = null,
        at: []const u8,
        data: Data,
    };
}

pub const Event = EventOf(Raw);

pub const SessionUpdatedData = struct {
    title: ?[]const u8 = null,
    status: ?SessionStatus = null,
    parent: ?ParentRef = null,
};

pub const TurnCompletedData = struct {
    status: TurnStatus,
    usage: Usage,
};

pub const ItemDeltaData = struct {
    item: []const u8,
    /// The growing item field: `"text"`, `"output"`, or `"args"` (live tool-call arguments).
    field: []const u8,
    /// The byte offset in `field` where `text` goes.
    offset: i64,
    text: []const u8,
};

pub const ItemUpdatedData = struct {
    item: []const u8,
    status_text: ?[]const u8 = null,
    progress: ?f64 = null,
    /// A display while the call runs; never part of the tool call's data.
    @"x-ymir/lua_display": Raw = .{},
    /// New highlight spans of an item whose text streams: they replace the field's spans.
    @"x-ymir/highlight": []const Highlight = &.{},
    pub const omit_empty = .{ "x-ymir/lua_display", "x-ymir/highlight" };
};

pub const RequestResolvedData = struct {
    request: []const u8,
    /// An `ApprovalDecision` for approvals, a `DialogResult` for dialogs.
    decision: Raw,
    author: Author,
};

pub const SettingsUpdatedData = struct {
    scope: WriteScope,
    key: []const u8,
    /// null: the override is gone.
    value: Raw,
    rev: i64,
    /// The value is in the scope's database (false: memory only, or an import).
    stored: bool = false,
    pub const omit_empty = .{"stored"};
};

pub const InboxUpdatedData = struct {
    count: i64,
    items: []const MailEntry = &.{},
    pub const omit_empty = .{"items"};
};

pub const SubagentUpdatedData = SubagentInfo;

pub const RetryStatus = struct {
    attempt: i64,
    max: i64,
    delay_ms: i64,
    @"x-ymir/error": []const u8 = "",
    @"x-ymir/cause": []const u8 = "",
    pub const omit_empty = .{ "x-ymir/error", "x-ymir/cause" };
};

/// How a runner ended: its exit code or the signal that stopped it.
pub const Exit = struct {
    code: ?i64 = null,
    signal: ?i64 = null,
};

pub const StatusUpdatedData = struct {
    busy: bool,
    retry: ?RetryStatus = null,
    title: ?[]const u8 = null,
    status_line: ?[]const u8 = null,
    widgets: Raw = .{},
    @"x-ymir/status_key": ?[]const u8 = null,
    @"x-ymir/level": ?NoticeLevel = null,
    @"x-ymir/editor_text": ?[]const u8 = null,
    @"x-ymir/running": ?bool = null,
    @"x-ymir/exit": ?Exit = null,
    pub const omit_empty = .{"widgets"};
};

/// Effective USD spend breakdown across the main session and its subagents (provider-reported
/// plus list-price estimated).
pub const TreeCost = struct {
    main: f64,
    subagents: f64,
    total: f64,
    unknown: i64 = 0,
};

pub const StatsUpdatedData = struct {
    /// Null: not measured, which differs from 0.
    context_tokens: ?i64 = null,
    context_window: i64,
    cost: f64,
    /// Effective main vs subagents USD breakdown; null when unavailable.
    tree_cost: ?TreeCost = null,
};

/// Where a usage comes from: one model call, the end of the run, or the periodic
/// re-check of a run that a limit holds (its call is all zero).
pub const UsagePoint = enum { call, end, hold };

/// Tokens, calls and the provider-reported USD of one call or a sum of calls.
pub const UsageCount = struct {
    input: i64,
    output: i64,
    cache_read: i64,
    cache_write: i64,
    /// Null: no price is known for any of its calls.
    cost: ?f64 = null,
    calls: i64,
};

/// One model call or one run end of a subagent run, with the running totals of the run and of
/// its subagent tree (every run under the same session). Each limit plugin gets the same object;
/// no event sends it.
pub const UsageData = struct {
    run: []const u8,
    session: []const u8,
    /// The parent run id, or `sup:<session>`.
    parent: []const u8,
    /// The run's registered name; empty: none.
    subagent: []const u8,
    model: []const u8,
    point: UsagePoint,
    /// The call; at a run end, all zero.
    call: UsageCount,
    turns: i64,
    /// Milliseconds since the run's current attempt started.
    wall_ms: i64,
    run_total: UsageCount,
    tree_total: UsageCount,
};

pub const ResyncData = struct {
    reason: []const u8,
    last_seq: i64,
};

pub const PtyOutputData = struct {
    pty: []const u8,
    base64: []const u8,
};

/// The main agent asks for an oracle (end false), or the oracle can go (end true).
pub const XOracleData = struct {
    end: bool,
    session: []const u8,
    seed: []const u8,
    generation: i64,
    asking: bool,
    calls: []const i64,
};

/// The Install notice: a pinned grammar is not installed and `auto_download` is off, so the
/// server installs nothing. Its files get the line finder until the install.
pub const XGrammarNoticeData = struct {
    /// The grammar id (its store folder).
    id: []const u8,
    /// The pinned version an install gets.
    version: []const u8,
    /// The file extensions it reads.
    extensions: []const []const u8,
};

/// Where one grammar of an install is.
pub const XGrammarProgressState = enum { running, installed, failed };

pub const XGrammarProgressData = struct {
    id: []const u8,
    state: XGrammarProgressState,
    /// A failure: its one line.
    note: ?[]const u8 = null,
};

pub const XGrammarFailure = struct {
    id: []const u8,
    note: []const u8,
};

pub const XGrammarsInstalledData = struct {
    installed: []const []const u8,
    failed: []const XGrammarFailure,
};

/// The data type of an event type.
pub fn EventData(comptime event_type: EventType) type {
    return switch (event_type) {
        .@"session.updated" => SessionUpdatedData,
        .@"turn.started" => Turn,
        .@"turn.completed" => TurnCompletedData,
        .@"item.started", .@"item.completed" => Item,
        .@"item.delta" => ItemDeltaData,
        .@"item.updated" => ItemUpdatedData,
        .@"queue.updated" => []const QueueEntry,
        .@"request.opened" => Request,
        .@"request.resolved" => RequestResolvedData,
        .@"settings.updated" => SettingsUpdatedData,
        .@"inbox.updated" => InboxUpdatedData,
        .@"subagent.updated" => SubagentUpdatedData,
        .@"presence.updated" => []const Presence,
        .@"status.updated" => StatusUpdatedData,
        .@"stats.updated" => StatsUpdatedData,
        .resync => ResyncData,
        .@"x-ymir/pty.output" => PtyOutputData,
        .@"x-ymir/oracle" => XOracleData,
        .@"x-ymir/grammar.notice" => XGrammarNoticeData,
        .@"x-ymir/backlog.changed" => XBacklogChangedData,
        .@"x-ymir/grammar.progress" => XGrammarProgressData,
        .@"x-ymir/grammars.installed" => XGrammarsInstalledData,
    };
}

// Methods

pub const Empty = struct {};

pub const SessionParams = struct {
    session: []const u8,
};

pub const SessionIdResult = struct {
    session: []const u8,
};

pub const SeqResult = struct {
    seq: i64,
};

pub const ItemResult = struct {
    item: []const u8,
    seq: i64,
};

pub const ClientInfo = struct {
    name: []const u8,
    version: []const u8,
};

pub const Auth = struct {
    token: []const u8,
};

pub const ClientCapabilities = struct {
    experimental: bool = false,
    opt_out_events: []const []const u8 = &.{},
    requests: []const []const u8 = &.{},
    images: bool = false,
    pub const omit_empty = .{ "experimental", "opt_out_events", "requests", "images" };
};

pub const InitializeParams = struct {
    protocol_version: i64,
    client_info: ClientInfo,
    auth: ?Auth = null,
    capabilities: ClientCapabilities = .{},
    pub const omit_empty = .{"capabilities"};
};

/// A grammar built into or installed on the server, for a client's About page: `repo` is
/// host/owner/name.
pub const GrammarLicence = struct {
    name: []const u8,
    version: []const u8,
    licence: []const u8,
    repo: []const u8,
    installed: bool = false,
    local: bool = false,
};

pub const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
    backend: []const u8,
    build: []const u8 = "",
    wire: []const u8 = "",
    pid: i64 = 0,
    started: i64 = 0,
    /// The built-in grammars: static for the build, so the handshake carries them.
    grammars: []const GrammarLicence = &.{},
    pub const omit_empty = .{ "build", "wire", "pid", "started", "grammars" };
};

pub const ClientIdent = struct {
    id: []const u8,
    author: Author,
    level: Level,
};

pub const Limits = struct {
    message_bytes: i64,
    queue: i64,
};

pub const ServerCapabilities = struct {
    methods: []const []const u8,
    events: []const []const u8,
    limits: Limits,
    /// `queue/cancel` returns the images of the prompt; absent: the host is older.
    queue_cancel_images: bool = false,
    /// The host serves `queue/update` and `before` of `turn/start`; absent: the host is older.
    queue_update: bool = false,

    pub const omit_empty = .{ "queue_cancel_images", "queue_update" };
};

pub const ProjectRef = struct {
    id: []const u8,
    name: []const u8,
    root: []const u8 = "",
    pub const omit_empty = .{"root"};
};

pub const HostInfo = struct {
    id: []const u8,
    projects: []const ProjectRef = &.{},
    pub const omit_empty = .{"projects"};
};

pub const InitializeResult = struct {
    protocol_version: i64,
    server_info: ServerInfo,
    client: ClientIdent,
    capabilities: ServerCapabilities,
    host: ?HostInfo = null,
};

pub const SessionCreateParams = struct {
    project: []const u8 = "",
    root: []const u8 = "",
    title: ?[]const u8 = null,
    settings: Raw = .{},
    backend: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
    pub const omit_empty = .{ "project", "root", "settings" };
};

pub const ExportTarget = enum { stream, file };

pub const SessionExportParams = struct {
    session: []const u8,
    target: ExportTarget,
    path: ?[]const u8 = null,
};

/// A stream reply has text and more; a file reply has only the written path.
pub const SessionExportResult = struct {
    text: ?[]const u8 = null,
    more: ?bool = null,
    path: ?[]const u8 = null,
};

pub const SessionCloseParams = struct {
    session: []const u8,
    /// A busy runner too: its turn is interrupted, its requests cancelled.
    force: bool = false,
    pub const omit_empty = .{"force"};
};

pub const SessionCloseResult = struct {
    closed: bool,
    /// A runner was ended.
    ended: bool = false,
    /// A writer lock is still held on disk.
    held: bool = false,
    /// A process outside this host holds the writer lock.
    held_outside: bool = false,
    lock: ?SessionLockState = null,
    pub const omit_empty = .{ "ended", "held", "held_outside" };
};

pub const CostAccounting = struct {
    reported: f64,
    estimated: f64,
    known: i64,
    estimates: i64,
    unknown: i64,
    input_usd: f64,
    output_usd: f64,
    cache_read_usd: f64,
    cache_write_usd: f64,
};

pub const SessionStats = struct {
    tokens: i64,
    cost: f64,
    /// Null: not measured, which differs from 0.
    context_tokens: ?i64 = null,
    context_window: i64,
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    turns: i64 = 0,
    /// Null when the agent does not say: the cost is unknown, not 0.
    cost_accounting: ?CostAccounting = null,
    /// Effective main vs subagents USD breakdown; null when no cost accounting or ledger exists.
    tree_cost: ?TreeCost = null,
    pub const omit_empty = .{ "input", "output", "cache_read", "cache_write", "turns" };
};

pub const SessionReadResult = struct {
    session: Session,
    settings: []const SettingValue = &.{},
    stats: SessionStats,
    pub const omit_empty = .{"settings"};
};

pub const SubscribeParams = struct {
    session: []const u8,
    root: ?[]const u8 = null,
    after_seq: ?i64 = null,
    snapshot: SnapshotMode = .auto,
    pub const omit_empty = .{"snapshot"};
};

/// Skill state before the first retained item of a cut snapshot; no skill text.
pub const SnapshotSkill = struct {
    name: []const u8,
    off: bool,
    drop: bool,
};

pub const Snapshot = struct {
    snapshot_seq: i64,
    session: Session,
    turn: ?Turn = null,
    items: []const Item = &.{},
    queue: []const QueueEntry = &.{},
    requests: []const Request = &.{},
    settings: []const SettingValue = &.{},
    subagents: []const SubagentInfo = &.{},
    presence: []const Presence = &.{},
    history_cursor: ?[]const u8 = null,
    @"x-ymir/skills": []const SnapshotSkill = &.{},
    stats: ?SessionStats = null,
    pub const omit_empty = .{
        "items",
        "queue",
        "requests",
        "settings",
        "subagents",
        "presence",
        "x-ymir/skills",
    };
};

/// No snapshot: the events after `after_seq` follow the reply. A snapshot: the events after
/// `snapshot_seq` follow.
pub const SubscribeResult = struct {
    last_seq: i64,
    snapshot: ?Snapshot = null,
};

pub const TurnStartParams = struct {
    session: []const u8,
    input: Input,
    /// Default: steer while a turn runs, else start a turn.
    mode: ?TurnMode = null,
    /// The queued message that the input goes in front of. No such message: the end of the queue.
    before: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
};

pub const TurnStartResult = struct {
    item: []const u8,
    queued: bool,
    seq: i64,
};

pub const SessionUpdateParams = struct {
    session: []const u8,
    title: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
};

pub const SessionUpdateResult = struct {
    session: Session,
    seq: i64,
};

pub const PolicyLogParams = struct {
    session: []const u8,
    /// Default 100, at most 1000.
    limit: ?i64 = null,
};

/// A security-policy audit row of the session.
pub const PolicyEvent = struct {
    id: i64,
    at: i64,
    run: []const u8,
    call_id: []const u8,
    tool: []const u8,
    action: []const u8,
    decision: []const u8,
    rule: []const u8,
    layer: []const u8,
    answer: []const u8,
    answered_by: []const u8,
    answered_at: i64,
    note: []const u8,
};

pub const PolicyLogResult = struct {
    events: []const PolicyEvent = &.{},
    pub const omit_empty = .{"events"};
};

pub const XSessionProfileParams = struct {
    session: []const u8,
};

/// One model call and the tools it ran. Times are unix milliseconds.
pub const XProfileTurn = struct {
    start: i64,
    /// The first token; 0: not recorded.
    first: i64 = 0,
    answer: i64,
    /// The end of the last tool call, or `answer`.
    end: i64,
    /// Whether `start` is the recorded time of the request.
    measured: bool = false,
    model: []const u8 = "",
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    /// The prompt of the model call; 0: not known, the usage sums more than one request.
    context: i64 = 0,
    /// Millionths of a USD; it counts only when `cost_known`.
    cost_micros: i64 = 0,
    cost_known: bool = false,
};

pub const XProfileTool = struct {
    /// Index in the `turns` of the lane.
    turn: i64,
    start: i64,
    /// 0: no result.
    end: i64 = 0,
    /// Whether `start` comes from a recorded duration.
    measured: bool = false,
    @"error": bool = false,
    name: []const u8 = "",
    arg: []const u8 = "",
    bytes: i64 = 0,
};

/// The session itself (`depth` 0) or a run under it, in tree order.
pub const XProfileLane = struct {
    run: []const u8,
    parent: []const u8 = "",
    name: []const u8 = "",
    state: []const u8 = "",
    depth: i64 = 0,
    start: i64 = 0,
    /// 0: not ended.
    end: i64 = 0,
    /// The context window of the last model call; 0: not recorded.
    window: i64 = 0,
    turns: []const XProfileTurn = &.{},
    tools: []const XProfileTool = &.{},
    /// Older calls are not in the reply.
    truncated: bool = false,
    unreadable: bool = false,
};

pub const XSessionProfileResult = struct {
    lanes: []const XProfileLane = &.{},
    truncated: bool = false,
};

pub const FilesHistoryParams = struct {
    session: []const u8,
    /// Default 20, at most 100.
    limit: ?i64 = null,
};

/// How a turn or an undo changed a file: added, modified, deleted.
pub const FileChange = enum { A, M, D };

pub const HistoryFile = struct {
    path: []const u8,
    change: FileChange,
    /// A background job or a change outside ymir mixed in.
    uncertain: bool,
};

pub const HistoryEntryKind = enum { turn, undo };

/// A group of file snapshots: a turn that wrote, or an undo.
pub const HistoryEntry = struct {
    /// The group's time in ns, as a string.
    id: []const u8,
    kind: HistoryEntryKind,
    /// ms.
    at: i64,
    files: []const HistoryFile,
};

pub const FilesHistoryResult = struct {
    /// False: the session takes no snapshots.
    on: bool,
    /// Newest first.
    entries: []const HistoryEntry,
};

pub const FilesUndoParams = struct {
    session: []const u8,
    redo: bool = false,
    files: []const []const u8 = &.{},
    force: bool = false,
    client_request_id: ?[]const u8 = null,
    pub const omit_empty = .{"files"};
};

pub const FilesUndoResult = struct {
    restored: []const []const u8,
    left: []const []const u8,
    text: []const u8,
    seq: i64,
};

/// `question`: it needs the user's answer; `task`: work to do; `request`/`said`/`constraint`:
/// verbatim user requests, statements and constraints.
pub const BacklogKind = enum { question, task, request, said, constraint };

pub const BacklogState = enum {
    open,
    approved,
    rejected,
    done,
    blocked,
    queued,
    in_lane,
    dropped,
};

/// Who set the answer: the user (a card, the list, a command) or a fold.
pub const BacklogAnswerBy = enum { user, fold };

/// One backlog item of the project.
pub const BacklogItem = struct {
    /// The number the user and the agent cite (`#12`); never reused.
    id: i64,
    kind: BacklogKind,
    text: []const u8,
    state: BacklogState,
    /// The user's answer, verbatim.
    answer: []const u8 = "",
    /// The message that holds the answer.
    answer_ref: []const u8 = "",
    /// Null: no answer.
    answer_by: ?BacklogAnswerBy = null,
    /// For `blocked`: the outside input that is missing.
    need: []const u8 = "",
    /// For `done`: a commit, a step or a run id.
    done_ref: []const u8 = "",
    /// The session or run that added the item.
    source: []const u8 = "",
    /// The subagent run assigned to this item, if any.
    run: []const u8 = "",
    /// Optional priority rank (higher first).
    rank: i64 = 0,
    /// The session where the item was captured.
    session: []const u8 = "",
    /// The decision or user-message citation explaining a state change or drop.
    decision: []const u8 = "",
    /// For `said`: whether keeper triage has already classified this row.
    triaged: bool = false,
    /// For triaged `request`/`constraint`: the id of the source `said` row; 0 if none.
    said_id: i64 = 0,
    /// ms.
    created: i64,
    updated: i64,
    pub const omit_empty = .{
        "answer", "answer_ref", "need",     "done_ref", "source",
        "run",    "session",    "decision", "triaged",  "said_id",
    };
};

/// One state, or every item.
pub const BacklogFilter = enum {
    open,
    approved,
    rejected,
    done,
    blocked,
    queued,
    in_lane,
    dropped,
    all,
};

pub const XBacklogListParams = struct {
    session: []const u8,
    /// Null: the `open` and `approved` items.
    state: ?BacklogFilter = null,
    /// One item in full; the state is not read.
    id: ?i64 = null,
    /// Default and most: 500.
    limit: ?i64 = null,
};

pub const XFilesFindParams = struct {
    session: []const u8,
    /// The text typed for a file; null or empty: the files nearest the project root first.
    /// At most 256 bytes.
    query: ?[]const u8 = null,
    /// Default 50, at most 500.
    limit: ?i64 = null,
};

/// Who found the files: the fff library, ripgrep or the server's own walk.
pub const SearchBackend = enum { fff, rg, builtin };

pub const XFilesFindResult = struct {
    /// Relative to the project root, with `/` separators, best first.
    paths: []const []const u8,
    backend: SearchBackend,
};

pub const XFsExistsParams = struct {
    session: []const u8,
    /// Each relative to the project root or absolute; at most 256.
    paths: []const []const u8,
};

pub const XFsExistsAnswer = struct {
    /// The path as the request gave it.
    path: []const u8,
    /// A regular file inside the project root that the read policy allows.
    exists: bool,
    /// The absolute path; null when `exists` is false.
    abs: ?[]const u8 = null,
};

pub const XFsExistsResult = struct {
    /// One answer per path, in the order of the request.
    paths: []const XFsExistsAnswer,
};

pub const XSymbolsFindParams = struct {
    session: []const u8,
    /// The mention's path relative to the project root: a file, or a folder whose files are
    /// searched; null or empty: the files of the project whose text holds the query.
    path: ?[]const u8 = null,
    /// The text typed for a definition name; at most 256 bytes.
    query: ?[]const u8 = null,
};

/// What a definition is.
pub const XSymbolKind = enum {
    function,
    method,
    procedure,
    type,
    class,
    constant,
    @"test",
    module,
    macro,
    heading,
    @"struct",
    @"enum",
    @"union",
    interface,
    variable,
    section,
};

/// `ready`: every candidate file was read. `partial`: a limit cut the answer or a file was not
/// read. `unavailable`: no installed grammar reads the file. `hint`: no path and no query.
pub const XSymbolsState = enum { ready, partial, unavailable, hint };

pub const XSymbol = struct {
    /// Relative to the project root, with `/` separators.
    path: []const u8,
    /// The dotted name with its enclosing definitions.
    name: []const u8,
    kind: XSymbolKind,
    /// The first line of the definition, trimmed, at most 160 bytes.
    signature: []const u8,
    /// From 1.
    line: i64,
};

pub const XSymbolsFindResult = struct {
    /// Best first: an exact name, then the better match; at most 8.
    symbols: []const XSymbol,
    state: XSymbolsState,
    /// The path is a folder: a chosen symbol puts its own file in the mention.
    bind_path: bool,
};

/// The grammar of a language of the project: built into the binary, installed in the store
/// (pinned, or the user's own), pinned but not installed, or none known.
pub const XGrammarStatus = enum { builtin, installed, missing, unknown };

pub const XGrammarLanguage = struct {
    /// The grammar id; with no grammar known, the file extension.
    name: []const u8,
    status: XGrammarStatus,
    /// The project's files of this language that the census counted.
    files: i64,
    /// A pinned grammar: the version an install gets.
    version: ?[]const u8 = null,
    /// A pinned grammar: the bytes an install downloads.
    bytes: ?i64 = null,
};

pub const XGrammarsStatusResult = struct {
    /// Known grammars first, then the most files first.
    languages: []const XGrammarLanguage,
    /// The files counted.
    files: i64,
    /// The census did not count every file (its file limit or its deadline).
    truncated: bool,
};

/// Where a provider's key comes from: none, the shell's environment, or ymir's env file.
pub const XKeySource = enum { none, shell, file };

pub const XProvider = struct {
    /// The `provider` part of `provider/model`.
    id: []const u8,
    name: []const u8,
    /// The variable of its key.
    key_env: []const u8,
    key: XKeySource,
    /// It signs in in the browser (`x-ymir/providers/signin`).
    sign_in: bool = false,
    /// The provider checks a key before it is saved ("Verify & save").
    verify: bool = false,
};

/// The state of the browser sign-in (`x-ymir/providers/signin`).
pub const XSigninPhase = enum { none, waiting, signed_in, failed };

pub const XSignin = struct {
    phase: XSigninPhase = .none,
    /// The outcome to show: "Signed in to ChatGPT" or why it failed; empty otherwise.
    message: []const u8 = "",
};

pub const XProvidersResult = struct {
    /// The built-in providers, in their table order.
    providers: []const XProvider,
    /// The path of ymir's env file, where a key that a client sets goes.
    env_file: []const u8,
    /// The ChatGPT sign-in.
    signin: XSignin = .{},
    /// After `x-ymir/providers/key` or `x-ymir/providers/custom`: "Checked and saved", "Saved
    /// (this provider has nothing ymir can check it with)" or "Key removed"; empty otherwise.
    message: []const u8 = "",
    /// The custom OpenAI-compatible providers of ymir's env file, by name.
    custom: []const XCustomProvider = &.{},
    /// Claude Code's own login (`claude auth status`); `x-ymir/providers/list` only, else not
    /// `known`.
    claude: XClaudeLogin = .{},
};

pub const XProviderModelsParams = struct {
    session: []const u8,
    /// A provider whose API lists its models: `openai`, `zai` or `zai-api`.
    provider: []const u8,
};

pub const XProviderModelsResult = struct {
    /// The models that the provider's API lists; on a failure, its published models (or none).
    models: []const ModelInfo = &.{},
    /// Why no list came; empty when one came.
    message: []const u8 = "",
};

pub const XClaudeLogin = struct {
    /// The status was asked.
    known: bool = false,
    logged_in: bool = false,
    /// How it is logged in: "claude.ai" (a subscription) or another method.
    method: []const u8 = "",
    email: []const u8 = "",
    /// The subscription plan, such as "max".
    plan: []const u8 = "",
};

pub const XCustomProvider = struct {
    /// The provider id of its models, in small letters.
    name: []const u8,
    /// The base URL, up to `/v1`.
    url: []const u8,
};

pub const XProviderCustomParams = struct {
    session: []const u8,
    /// The custom provider; its variables are `YMIR_PROVIDER_<NAME>_URL`, `_KEY`, `_MODELS`.
    name: []const u8,
    url: []const u8 = "",
    /// Empty for a local server.
    key: []const u8 = "",
    /// Model ids, comma separated.
    models: []const u8 = "",
    /// True removes the provider's variables.
    remove: bool = false,
};

/// `sign_in` starts the browser sign-in, `cancel` stops its wait, `sign_out` removes the login.
pub const XSigninAction = enum { sign_in, cancel, sign_out };

pub const XProviderSigninParams = struct {
    session: []const u8,
    /// A built-in provider with a sign-in: `openai-chatgpt`.
    provider: []const u8,
    action: XSigninAction,
};

pub const XProviderSigninResult = struct {
    /// The sign-in page that the client opens in the browser; null when none started.
    url: ?[]const u8 = null,
    /// The new list, with the sign-in state.
    list: XProvidersResult,
};

/// The user's plugin controls of `ymir-server plugin` (plugin/cli.zig): `install` copies a
/// package folder; `trust`, `enable` and `disable` change the consent of an installed plugin.
pub const XPluginAction = enum { install, trust, enable, disable };
/// Where a trust, enable or disable holds: the project's working tree, or every working tree.
pub const XPluginScope = enum { project, global };

pub const XPluginSetParams = struct {
    session: []const u8,
    action: XPluginAction,
    /// The package folder (an absolute path) for `install`, else the plugin id.
    plugin: []const u8,
    /// `install` has no scope.
    scope: XPluginScope = .project,
};

pub const XProviderKeyParams = struct {
    session: []const u8,
    /// A built-in provider id.
    provider: []const u8,
    /// The key; null removes the key of ymir's env file.
    key: ?[]const u8 = null,
};

pub const XPoolAction = enum {
    list,
    add_slot,
    remove_slot,
    clear_auth,
    add_failover,
    remove_failover,
    set_safety_cap,
    import_env,
};

pub const XPoolSlotKind = enum {
    api_key,
    oauth_token,
    cli_account,
};

pub const XPoolScopeKind = enum {
    slot,
    batch,
    model_effort,
};

pub const XPoolEffort = enum {
    adaptive,
    off,
    low,
    medium,
    high,
    xhigh,
};

pub const XPoolParams = struct {
    action: XPoolAction,
    id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    kind: ?XPoolSlotKind = null,
    secret: ?[]const u8 = null,
    batch: ?[]const u8 = null,
    priority: ?i32 = null,
    scope_kind: ?XPoolScopeKind = null,
    scope_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?XPoolEffort = null,
    max_effort: ?XPoolEffort = null,
    allow_provider_escalation: ?bool = null,
    allow_cross_tier_model_escalation: ?bool = null,
};

pub const XPoolSlot = struct {
    id: []const u8,
    provider: []const u8,
    kind: XPoolSlotKind,
    batch: []const u8 = "",
    priority: i32 = 0,
    active_leases: i64 = 0,
    cooldown_until_ms: i64 = 0,
    auth_failed: bool = false,
    last_error: []const u8 = "",
    credential_hint: []const u8 = "",
};

pub const XPoolFailoverRule = struct {
    scope_kind: XPoolScopeKind,
    scope_key: []const u8,
    priority: i32 = 0,
    provider: []const u8,
    model: []const u8,
    effort: XPoolEffort,
    batch: []const u8 = "",
};

pub const XPoolSafetyCap = struct {
    max_effort: XPoolEffort = .xhigh,
    allow_provider_escalation: bool = false,
    allow_cross_tier_model_escalation: bool = false,
};

pub const XPoolResult = struct {
    slots: []const XPoolSlot = &.{},
    rules: []const XPoolFailoverRule = &.{},
    safety_cap: XPoolSafetyCap = .{},
    imported: u32 = 0,
    message: []const u8 = "",
};

pub const XGrammarsInstallParams = struct {
    session: []const u8,
    /// Pinned grammar ids; at most one of each.
    ids: []const []const u8,
};

pub const XGrammarsInstallResult = struct {
    /// The ids the install takes, in order; their events follow.
    ids: []const []const u8,
};

pub const XBacklogListResult = struct {
    /// Newest first.
    items: []const BacklogItem,
};

pub const BacklogVerdict = enum { approved, rejected };

/// The user's answer: the item gets the verdict and the answer text.
pub const XBacklogAnswerParams = struct {
    session: []const u8,
    id: i64,
    state: BacklogVerdict,
    answer: []const u8 = "",
    answer_ref: []const u8 = "",
};

pub const BacklogOp = enum { add, edit, done, blocked, open, queued, in_lane, dropped };

/// add: `text` and `kind` (default task); edit: `id` and `text`; done: `id` and `ref`;
/// blocked: `id` and `need`; open: `id` (the answer goes); queued/in_lane/dropped: `id`.
pub const XBacklogSetParams = struct {
    session: []const u8,
    op: BacklogOp,
    id: ?i64 = null,
    kind: ?BacklogKind = null,
    text: []const u8 = "",
    ref: []const u8 = "",
    need: []const u8 = "",
    run: []const u8 = "",
    rank: ?i64 = null,
    decision: []const u8 = "",
};

pub const XBacklogItemResult = struct {
    item: BacklogItem,
};

/// No state and no id: the `done` and `rejected` items. `all` needs `confirm`.
pub const XBacklogClearParams = struct {
    session: []const u8,
    state: ?BacklogFilter = null,
    id: ?i64 = null,
    confirm: bool = false,
};

pub const XBacklogClearResult = struct {
    removed: i64,
};

pub const BacklogChange = enum { added, answered, set, cleared };

/// A backlog item changed (not stored): clients read the list again.
pub const XBacklogChangedData = struct {
    change: BacklogChange,
    /// The item; null for a clear.
    id: ?i64 = null,
    /// The items a clear removed.
    removed: ?i64 = null,
};

pub const ItemsParams = struct {
    session: []const u8,
    before: ?[]const u8 = null,
    /// At most 200.
    limit: ?i64 = null,
    kinds: []const ItemKind = &.{},
    pub const omit_empty = .{"kinds"};
};

pub const ItemsResult = struct {
    items: []const Item = &.{},
    next: ?[]const u8 = null,
    pub const omit_empty = .{"items"};
};

pub const ProjectSessionsParams = struct {
    project: []const u8,
    limit: ?i64 = null,
    before: ?[]const u8 = null,
};

pub const SessionSummary = struct {
    id: []const u8,
    title: []const u8,
    parent: ?ParentRef = null,
    last_active: []const u8,
    status: SessionStatus,
    held: bool = false,
    held_outside: bool = false,
    lock: ?SessionLockState = null,
    size_bytes: ?u64 = null,
    events: ?i64 = null,
    /// Mail that waits for the user in this session (`inbox/list` reads it).
    held_mail: u32 = 0,
    pub const omit_empty = .{ "held", "held_outside", "held_mail" };
};

pub const ProjectSessionsResult = struct {
    sessions: []const SessionSummary = &.{},
    next: ?[]const u8 = null,
    pub const omit_empty = .{"sessions"};
};

pub const TurnInterruptParams = struct {
    session: []const u8,
    /// The next turn to start.
    then: ?Input = null,
    client_request_id: ?[]const u8 = null,
};

pub const QueueResult = struct {
    queue: []const QueueEntry = &.{},
    pub const omit_empty = .{"queue"};
};

pub const QueueCancelParams = struct {
    session: []const u8,
    id: []const u8,
    client_request_id: ?[]const u8 = null,
};

/// Toward the first or the last entry of the queue.
pub const QueueMove = enum { up, down };

/// One of `mode` and `move`.
pub const QueueUpdateParams = struct {
    session: []const u8,
    id: []const u8,
    mode: ?TurnMode = null,
    /// Changes places with the nearest message of the same mode.
    move: ?QueueMove = null,
    client_request_id: ?[]const u8 = null,
};

pub const QueueUpdateResult = struct {
    seq: i64,
    changed: bool,
};

/// `images` are those of the cancelled prompt, so that a client can edit the prompt again.
pub const QueueCancelResult = struct {
    seq: i64,
    images: []const Image = &.{},

    pub const omit_empty = .{"images"};
};

/// The params of a mutating method that needs only the session.
pub const MutateParams = struct {
    session: []const u8,
    client_request_id: ?[]const u8 = null,
};

/// The params of `context/compact`: the session and optional focus instructions.
pub const CompactParams = struct {
    session: []const u8,
    instructions: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
};

pub const QueueClearResult = struct {
    withdrawn: []const QueueEntry = &.{},
    seq: i64,
    pub const omit_empty = .{"withdrawn"};
};

pub const CommandExecParams = struct {
    session: []const u8,
    command: []const u8,
    exclude: bool = false,
    client_request_id: ?[]const u8 = null,
    pub const omit_empty = .{"exclude"};
};

pub const CommandInterruptParams = struct {
    session: []const u8,
    item: []const u8,
};

pub const ModelEffort = model_catalog.Effort;
pub const ModelOrigin = model_catalog.Origin;
pub const CatalogFailure = model_catalog.Failure;

pub const ModelInfo = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8,
    context_window: i64,
    efforts: []const ModelEffort = &.{},
    default_effort: ?ModelEffort = null,
    hidden: bool = false,
    origin: ?ModelOrigin = null,
    pub const omit_empty = .{ "efforts", "hidden" };
};

pub const CatalogInfo = struct {
    provider: []const u8,
    origin: ModelOrigin,
    age_s: i64 = 0,
    failure: ?CatalogFailure = null,
};

pub const ModelListResult = struct {
    models: []const ModelInfo = &.{},
    catalogs: []const CatalogInfo = &.{},
    /// The project's skills, in the answer to a request with no session.
    skills: []const SkillInfo = &.{},
    pub const omit_empty = .{ "models", "catalogs", "skills" };
};

/// `source`: who serves the command ("extension": the agent's own; "prompt": a template).
pub const CommandInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    source: []const u8 = "",
    pub const omit_empty = .{ "description", "source" };
};

/// `path`: the skill's SKILL.md.
pub const SkillInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    path: []const u8 = "",
    on: bool,
    pub const omit_empty = .{ "description", "path" };
};

/// One discoverable workflow from `.ymir/workflows/`, `~/.ymir/workflows/`, or bundled Tier-3.
pub const WorkflowInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    when: []const u8 = "",
    tier: []const u8 = "",
    pub const omit_empty = .{ "description", "when", "tier" };
};

pub const CommandsListResult = struct {
    commands: []const CommandInfo = &.{},
    skills: []const SkillInfo = &.{},
    workflows: []const WorkflowInfo = &.{},
    pub const omit_empty = .{ "commands", "skills", "workflows" };
};

pub const SkillsSetParams = struct {
    session: []const u8,
    name: []const u8,
    on: bool,
};

pub const ForkParams = struct {
    session: []const u8,
    before_item: ?[]const u8 = null,
    /// One of `before_item` and `through_turn`.
    through_turn: ?[]const u8 = null,
    title: ?[]const u8 = null,
    /// "btw" or "oracle": a side session, out of session lists.
    side: ?[]const u8 = null,
    /// Side "oracle": the context snapshot file it starts from.
    seed: ?[]const u8 = null,
};

pub const RevertParams = struct {
    session: []const u8,
    to_item: []const u8,
    client_request_id: ?[]const u8 = null,
};

pub const AttachParams = struct {
    session: []const u8,
    /// A link or a session id.
    ref: []const u8,
    range: ?SeqRange = null,
    summary: bool = false,
    pub const omit_empty = .{"summary"};
};

pub const SubagentsListResult = struct {
    subagents: []const SubagentInfo = &.{},
    pub const omit_empty = .{"subagents"};
};

pub const SubagentsStartParams = struct {
    /// The orchestrator's session.
    session: []const u8,
    task: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
    model: ?[]const u8 = null,
};

/// `subagents/set_model`: the user's pick for a subagent; at least one of `model` and `thinking`.
pub const SubagentsSetModelParams = struct {
    /// The subagent's own session (its run id).
    session: []const u8,
    /// `provider/id`.
    model: ?[]const u8 = null,
    /// adaptive, off, low, medium, high or xhigh.
    thinking: ?[]const u8 = null,
};

pub const PlanReadParams = struct {
    project: []const u8,
    plan: ?i64 = null,
};

pub const PlanStep = struct {
    step: i64,
    title: []const u8,
    state: []const u8,
    /// The subagent's session.
    subagent: ?[]const u8 = null,
};

pub const Plan = struct {
    id: i64,
    title: []const u8,
    state: []const u8,
    steps: []const PlanStep = &.{},
    pub const omit_empty = .{"steps"};
};

pub const PlanReadResult = struct {
    plans: []const Plan = &.{},
    pub const omit_empty = .{"plans"};
};

pub const InboxResult = struct {
    /// All the messages that wait; `items` can hold fewer.
    count: i64 = 0,
    items: []const MailEntry = &.{},
    pub const omit_empty = .{"items"};
};

pub const InboxReleaseParams = struct {
    session: []const u8,
    /// None: all.
    ids: []const []const u8 = &.{},
    pub const omit_empty = .{"ids"};
};

/// The open params of experimental methods: their shapes are not fixed in version 1.
pub const XParams = struct {
    session: []const u8,
    value: Raw = .{},
    pub const omit_empty = .{"value"};
};

pub const PluginCommandParams = struct {
    session: []const u8,
    plugin: []const u8,
    command: []const u8,
    args: Raw = .{},
    pub const omit_empty = .{"args"};
};

/// The open result of experimental methods.
pub const XResult = struct {
    value: Raw = .{},
    pub const omit_empty = .{"value"};
};

pub const XUsageScope = enum { global, project, session };
pub const XUsageWindow = enum { @"24h", @"7d", @"30d", @"90d", all };
pub const XUsageGroupBy = enum { model, day, hour, project, session, provider };
pub const XUsageResolution = enum { day, hour };

pub const XUsageSummaryParams = struct {
    session: []const u8,
    scope: XUsageScope = .global,
    project_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    include_subagents: bool = true,
    window: XUsageWindow = .@"30d",
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    group_by: XUsageGroupBy = .model,
    include_summaries: bool = true,
    tz_offset_min: i32 = 0,
};

pub const XUsageTokenTotals = struct {
    input_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    cache_write_1h_tokens: u64 = 0,
    output_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    total_tokens: u64 = 0,
    model_calls: u64 = 0,
    records: u64 = 0,
    unpriced_records: u64 = 0,
    unpriced_tokens: u64 = 0,
    sessions_count: u64 = 0,
    projects_count: u64 = 0,
};

pub const XUsageCostTotals = struct {
    total: f64 = 0,
    input: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
    output: f64 = 0,
    other: f64 = 0,
    cache_savings: f64 = 0,
    speed_premium: f64 = 0,
    provider_reported_usd: f64 = 0,
    estimated_usd: f64 = 0,
    summary_cost_usd: f64 = 0,
};

pub const XUsageDailyPoint = struct {
    day_ymd: []const u8 = "",
    provider: []const u8 = "",
    total_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cache_savings_usd: f64 = 0,
    records: u64 = 0,
};

pub const XUsageHourlyPoint = struct {
    hour_iso: []const u8 = "",
    provider: []const u8 = "",
    total_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cache_savings_usd: f64 = 0,
    records: u64 = 0,
};

pub const XUsageBreakdownRow = struct {
    key: []const u8 = "",
    label: []const u8 = "",
    provider: []const u8 = "",
    totals: XUsageTokenTotals = .{},
    cost: XUsageCostTotals = .{},
    records: u64 = 0,
    sessions_count: u64 = 0,
};

pub const XUsageLimitWindow = struct {
    kind: []const u8 = "",
    label: []const u8 = "",
    used_fraction: ?f64 = null,
    resets_at_ms: ?i64 = null,
    period_ms: ?i64 = null,
    amount: ?f64 = null,
    unit: ?[]const u8 = null,
};

pub const XUsageLimit = struct {
    provider: []const u8 = "",
    state: []const u8 = "",
    updated_at_ms: ?i64 = null,
    windows: []const XUsageLimitWindow = &.{},
    @"error": ?[]const u8 = null,
    failure: ?[]const u8 = null,
    retry_in_ms: ?u32 = null,
};

pub const XUsageSummaryResult = struct {
    totals: XUsageTokenTotals = .{},
    cost: XUsageCostTotals = .{},
    resolution: XUsageResolution = .day,
    daily: []const XUsageDailyPoint = &.{},
    hourly: []const XUsageHourlyPoint = &.{},
    rows: []const XUsageBreakdownRow = &.{},
    providers: []const []const u8 = &.{},
    unlisted_models: []const []const u8 = &.{},
    limits: []const XUsageLimit = &.{},
};

pub const XPriceOverrideAction = enum { list, set, delete };

pub const XUsagePriceOverrideParams = struct {
    session: []const u8,
    action: XPriceOverrideAction,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    input: ?f64 = null,
    output: ?f64 = null,
    cache_read: ?f64 = null,
    cache_write: ?f64 = null,
    cache_write_1h: ?f64 = null,
};

pub const XPriceOverrideRow = struct {
    provider: []const u8 = "",
    model: []const u8 = "",
    currency: []const u8 = "",
    unit: []const u8 = "",
    fetched_at: i64 = 0,
    snapshot: Raw = .{},
};

pub const XUsagePriceOverrideResult = struct {
    action: XPriceOverrideAction = .list,
    overrides: []const XPriceOverrideRow = &.{},
    deleted: bool = false,
};

pub const XUsagePriceRefreshParams = struct {
    session: []const u8,
    force: bool = false,
};

pub const XPriceSourceRefresh = struct {
    source_url: []const u8 = "",
    rows_written: u32 = 0,
    failure: ?[]const u8 = null,
};

pub const XUsagePriceRefreshResult = struct {
    skipped: bool = false,
    any_ok: bool = false,
    primary: ?XPriceSourceRefresh = null,
    secondary: ?XPriceSourceRefresh = null,
};

pub const MailSendParams = struct {
    /// The sender.
    session: []const u8,
    /// "peer:<label>" or a session.
    to: []const u8,
    text: []const u8,
    refs: []const []const u8 = &.{},
    hops: ?i64 = null,
    chain: []const []const u8 = &.{},
    /// `mail/call` only.
    timeout_ms: ?i64 = null,
    pub const omit_empty = .{ "refs", "chain" };
};

pub const MailIdResult = struct {
    id: []const u8,
};

pub const MailCallResult = struct {
    reply: ?MailEntry = null,
    timeout: bool = false,
    pub const omit_empty = .{"timeout"};
};

pub const MailReplyParams = struct {
    session: []const u8,
    /// A mail id.
    to: []const u8,
    text: []const u8,
};

pub const PresenceResult = struct {
    presence: []const Presence = &.{},
    pub const omit_empty = .{"presence"};
};

pub const ShareCreateParams = struct {
    session: []const u8,
    level: Level,
    label: []const u8,
    /// Seconds.
    expires_in: ?i64 = null,
    from_now: bool = false,
    pub const omit_empty = .{"from_now"};
};

pub const LinkInfo = struct {
    id: []const u8,
    label: []const u8,
    level: Level,
    created_at: []const u8,
    expires_at: ?[]const u8 = null,
    from_seq: ?i64 = null,
};

pub const ShareCreateResult = struct {
    link: LinkInfo,
    /// Holds the token; shown once.
    url: []const u8,
    token: []const u8,
};

pub const ShareListResult = struct {
    links: []const LinkInfo = &.{},
    pub const omit_empty = .{"links"};
};

pub const ShareRevokeParams = struct {
    session: []const u8,
    id: []const u8,
};

/// With `scope`: that layer's raw values only; without: the effective values with their chains.
pub const SettingsReadParams = struct {
    session: []const u8,
    scope: ?SettingLayer = null,
    keys: []const []const u8 = &.{},
    pub const omit_empty = .{"keys"};
};

pub const SettingsReadResult = struct {
    settings: []const SettingValue = &.{},
    pub const omit_empty = .{"settings"};
};

/// `values`: key to value, null removes the override; or one `key` and its `value`.
pub const SettingsWriteParams = struct {
    session: []const u8,
    scope: WriteScope,
    values: Raw = .{},
    key: []const u8 = "",
    value: Raw = .{},
    client_request_id: ?[]const u8 = null,
    pub const omit_empty = .{ "values", "key", "value" };
};

pub const SettingsWriteResult = struct {
    rev: i64,
    seq: i64,
};

pub const SettingSchema = struct {
    key: []const u8,
    type: SettingType,
    scopes: []const SettingLayer,
    default: Raw = .{},
    choices: []const []const u8 = &.{},
    pub const omit_empty = .{ "default", "choices" };
};

pub const SettingsSchemaResult = struct {
    settings: []const SettingSchema = &.{},
    pub const omit_empty = .{"settings"};
};

pub const ApprovalResult = struct {
    decision: ApprovalDecision,
};

pub const DialogResult = struct {
    value: Raw = .{},
    cancelled: bool = false,
    pub const omit_empty = .{ "value", "cancelled" };
};

/// `decision`: an approval's decision name or a `DialogResult`.
pub const RespondParams = struct {
    session: []const u8,
    request: []const u8,
    decision: Raw,
};

pub const FsListParams = struct {
    session: []const u8,
    path: []const u8,
    glob: ?[]const u8 = null,
    limit: ?i64 = null,
};

pub const FsEntry = struct {
    path: []const u8,
    kind: FsKind,
    size: i64,
};

pub const FsListResult = struct {
    entries: []const FsEntry = &.{},
    pub const omit_empty = .{"entries"};
};

pub const ByteRange = struct {
    offset: i64,
    length: i64,
};

/// 1-based inclusive line range for bounded text excerpts (`fs/read`).
pub const LineRange = struct {
    start: i64,
    end: i64,
    /// Optional byte cap per line (0: no per-line cap).
    max_line_bytes: i64 = 0,
    pub const omit_empty = .{"max_line_bytes"};
};

pub const FsReadParams = struct {
    session: []const u8,
    /// Optional subagent run id: read relative to that subagent's worktree.
    subagent: ?[]const u8 = null,
    path: []const u8,
    range: ?ByteRange = null,
    line_range: ?LineRange = null,
};

/// `text` for UTF-8 files, `base64` otherwise.
pub const FsReadResult = struct {
    text: ?[]const u8 = null,
    base64: ?[]const u8 = null,
    size: i64,
    first_line: ?i64 = null,
    last_line: ?i64 = null,
    total_lines: ?i64 = null,
    truncated: bool = false,
    /// The tree-sitter code spans of `text` (`x-ymir/highlight` triples); empty: no grammar.
    spans: []const HighlightSpan = &.{},
    pub const omit_empty = .{ "truncated", "spans" };
};

pub const FsWriteParams = struct {
    session: []const u8,
    path: []const u8,
    base64: []const u8,
};

pub const VcsChange = struct {
    path: []const u8,
    /// The porcelain letters of git, or the jj state.
    status: []const u8,
};

pub const VcsStatusResult = struct {
    kind: VcsKind,
    branch: []const u8,
    changes: []const VcsChange = &.{},
    pub const omit_empty = .{"changes"};
};

pub const VcsFileStatus = enum { added, modified, deleted, renamed };

pub const VcsDiffFile = struct {
    path: []const u8,
    old_path: ?[]const u8 = null,
    status: VcsFileStatus,
    is_test: bool = false,
    added: i64 = 0,
    deleted: i64 = 0,
    spans: []const HighlightSpan = &.{},
    pub const omit_empty = .{ "is_test", "added", "deleted", "spans" };
};

pub const VcsDiffParams = struct {
    session: []const u8,
    path: ?[]const u8 = null,
    against: ?[]const u8 = null,
    /// Optional subagent run id: diff that subagent's worktree against its base (or `against`).
    subagent: ?[]const u8 = null,
    /// Return only per-file line counts without patch bodies or syntax highlights.
    stats_only: bool = false,
    pub const omit_empty = .{"stats_only"};
};

pub const VcsDiffOmitted = struct {
    path: []const u8,
    old_path: ?[]const u8 = null,
    added: i64 = 0,
    removed: i64 = 0,
    binary: bool = false,
    is_test: bool = false,
    pub const omit_empty = .{ "added", "removed", "binary", "is_test" };
};

pub const VcsDiffResult = struct {
    diff: []const u8,
    files: []const VcsDiffFile = &.{},
    omitted: []const VcsDiffOmitted = &.{},
    truncated: bool = false,
    worktree: ?[]const u8 = null,
    base: ?[]const u8 = null,
    shared: bool = false,
    removed: bool = false,
    pub const omit_empty = .{ "files", "omitted", "truncated", "shared", "removed" };
};

/// `ids` gives those sessions, `query` the sessions whose title or id has the text. A session
/// with no files on disk is not in the reply.
pub const XSessionsFindParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    query: ?[]const u8 = null,
    /// At most 200; not together with `query`.
    ids: []const []const u8 = &.{},
    limit: ?i64 = null,
    before: ?[]const u8 = null,
    pub const omit_empty = .{"ids"};
};

pub const XSessionTrashParams = struct {
    session: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    force: bool = false,
    pub const omit_empty = .{"force"};
};

pub const XSessionTrashResult = struct {
    trashed: bool,
    trash_path: []const u8 = "",
    ended: bool = false,
    held: bool = false,
    held_outside: bool = false,
    lock: ?SessionLockState = null,
    pub const omit_empty = .{ "trash_path", "ended", "held", "held_outside" };
};

pub const XSessionUntrashParams = struct {
    session: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XSessionUntrashResult = struct {
    restored: bool,
};
pub const XSessionReloadParams = struct {
    session: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    force: bool = false,
    pub const omit_empty = .{"force"};
};

pub const XSessionReloadResult = struct {
    session: []const u8,
    reloaded: bool,
    was_running: bool,
};

pub const XOpenSessionsOp = enum { get, set };

pub const XOpenSessionEntry = struct {
    session: []const u8,
    project: []const u8 = "",
    root: []const u8 = "",
    active: bool = false,
    pub const omit_empty = .{ "project", "root", "active" };
};

pub const XOpenSessionsParams = struct {
    op: XOpenSessionsOp = .get,
    sessions: []const XOpenSessionEntry = &.{},
    pub const omit_empty = .{ "op", "sessions" };
};

pub const XOpenSessionsResult = struct {
    sessions: []const XOpenSessionEntry = &.{},
    pub const omit_empty = .{"sessions"};
};

pub const XHostSummaryParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XCacheKind = enum { trash, worktree, cache };

pub const XCacheSummary = struct {
    path: []const u8,
    kind: XCacheKind,
    bytes: i64,
};

pub const XDirtyWorktree = struct {
    run_id: []const u8,
    path: []const u8,
    branch: []const u8 = "",
    why: []const u8 = "",
    needs_you: bool = false,
    pub const omit_empty = .{ "branch", "why", "needs_you" };
};

pub const XHostSummaryResult = struct {
    active_subagents: []const SubagentInfo = &.{},
    cleanup_subagents: []const SubagentInfo = &.{},
    dirty_worktrees: []const XDirtyWorktree = &.{},
    caches: []const XCacheSummary = &.{},
    reclaimable_bytes: i64 = 0,
    pub const omit_empty = .{
        "active_subagents", "cleanup_subagents", "dirty_worktrees", "caches", "reclaimable_bytes",
    };
};

pub const XHostShutdownParams = struct {
    close_clients: bool = false,
};

pub const XHostShutdownResult = struct {
    ok: bool = true,
};

pub const XHostClosingParams = struct {
    close_clients: bool = false,
};

pub const XSubagentCleanupAction = enum { plan, keep, retry, discard };

pub const XSubagentCleanupParams = struct {
    action: XSubagentCleanupAction,
    runs: []const []const u8 = &.{},
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    pub const omit_empty = .{"runs"};
};

/// The app's Settings > Subagents: runs at once over every tree (`global`) and in one main
/// session's tree (`session`), each 1 to 64. `missing`: write them only to the projects that
/// have none yet (the app's first write at its start).
pub const XSubagentLimitsParams = struct {
    global: u32,
    session: u32,
    missing: bool = false,
};

pub const XSubagentCleanupPlanItem = struct {
    run_id: []const u8,
    path: []const u8,
    branch: []const u8 = "",
    pub const omit_empty = .{"branch"};
};

pub const XSubagentCleanupResult = struct {
    ended: []const []const u8 = &.{},
    failed: []const u8 = "",
    plan: []const XSubagentCleanupPlanItem = &.{},
    pub const omit_empty = .{ "ended", "failed", "plan" };
};

pub const XWorktreeCreateParams = struct {
    branch: []const u8,
    base_ref: ?[]const u8 = null,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XWorktreeCreateResult = struct {
    path: []const u8,
    branch: []const u8,
    created_branch: bool = false,
    pub const omit_empty = .{"created_branch"};
};

/// The methods that serve workflows.
pub const WorkflowMethod = enum {
    @"workflow/catalog",
    @"workflow/get",
    @"workflow/validate",
    @"workflow/save",
    @"workflow/start",
    @"workflow/control",
};

/// The place that holds a workflow file. The first of a name wins: project, user, bundled.
pub const WorkflowTier = enum { project, user, bundled };
pub const WorkflowFormat = enum { zon, lua };
pub const WorkflowStageKind = enum { agent, workflow, check, gate, parallel, script, loop };
/// `waiting`: the stage is a gate with no answer.
pub const WorkflowStageState = enum { pending, running, waiting, done, failed, cancelled };
pub const WorkflowRunState = enum {
    queued,
    running,
    sleeping,
    paused,
    done,
    failed,
    cancelled,
    died,
};
/// Which end of the `from` stage takes the edge.
pub const WorkflowEdgeLabel = enum { ok, fail };
pub const WorkflowControlAction = enum {
    pause,
    @"resume",
    cancel,
    patch,
    cleanup,
    approve_gate,
    reject_gate,
};
/// One fault of a workflow source. `line` and `col` start at 1; `line` 0: no known place.
pub const WorkflowDiagnostic = struct {
    line: u32 = 0,
    col: u32 = 0,
    field: []const u8 = "",
    message: []const u8,
};

pub const WorkflowInput = struct {
    name: []const u8,
    description: []const u8 = "",
    required: bool = false,
    default: ?[]const u8 = null,
    pub const omit_empty = .{ "description", "required" };
};

pub const WorkflowStage = struct {
    id: []const u8,
    kind: WorkflowStageKind,
    role: []const u8 = "",
    task: []const u8 = "",
    /// The id of the stage whose result a check or a review reads.
    of: []const u8 = "",
    workflow: []const u8 = "",
    question: []const u8 = "",
    options: []const []const u8 = &.{},
    /// The ids of the branches of a parallel stage.
    branches: []const []const u8 = &.{},
    pub const omit_empty = .{ "role", "task", "of", "workflow", "question", "options", "branches" };
};

/// `to` is a stage id, or one of the ends `done` and `block`.
pub const WorkflowEdge = struct {
    from: []const u8,
    to: []const u8,
    label: WorkflowEdgeLabel,
};

pub const WorkflowGraph = struct {
    entry: []const u8,
    max_revisions: u32,
    stages: []const WorkflowStage,
    edges: []const WorkflowEdge,
    inputs: []const WorkflowInput = &.{},
};

pub const WorkflowStageStatus = struct {
    id: []const u8,
    kind: WorkflowStageKind,
    state: WorkflowStageState,
    role: []const u8 = "",
    /// The last subagent or nested workflow of the stage.
    run_id: ?[]const u8 = null,
    elapsed_ms: ?i64 = null,
    pub const omit_empty = .{"role"};
};

pub const WorkflowPendingGate = struct {
    stage_id: []const u8,
    question: []const u8,
    options: []const []const u8 = &.{},
};

/// The live graph of one workflow run. `stages` is empty when the host has no `.zon` definition
/// of the run (a Lua workflow).
pub const WorkflowGraphSnapshot = struct {
    run_id: []const u8,
    workflow_name: []const u8 = "",
    state: WorkflowRunState,
    /// "" before the first stage and after the end.
    active_stage: []const u8 = "",
    /// How many times the run went back to a stage; 0 in the first pass.
    iteration: u32 = 0,
    max_revisions: u32 = 0,
    /// The cost of the run and of its stage runs.
    cost_usd: f64 = 0,
    elapsed_ms: i64 = 0,
    stages: []const WorkflowStageStatus = &.{},
    edges: []const WorkflowEdge = &.{},
    pending_gate: ?WorkflowPendingGate = null,
};

pub const WorkflowCatalogParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const WorkflowCatalogEntry = struct {
    name: []const u8,
    tier: WorkflowTier,
    format: WorkflowFormat = .zon,
    /// Relative to the root of its tier: the project, the user's home, or the bundled set.
    path: []const u8,
    description: []const u8 = "",
    when: []const u8 = "",
    tags: []const []const u8 = &.{},
    inputs: []const WorkflowInput = &.{},
    /// `id (kind)` of each stage, in the order of the file.
    stages_summary: []const u8 = "",
    /// Why the file cannot start; null: it can.
    parse_error: ?[]const u8 = null,
    pub const omit_empty = .{ "description", "when", "tags", "inputs", "stages_summary" };
};

pub const WorkflowCatalogResult = struct {
    workflows: []const WorkflowCatalogEntry = &.{},
};

/// `name` (with `tier`, or the tier that wins), or `run_id` for a run and its snapshot.
pub const WorkflowGetParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    name: []const u8 = "",
    tier: ?WorkflowTier = null,
    run_id: []const u8 = "",
    pub const omit_empty = .{ "name", "run_id" };
};

pub const WorkflowGetResult = struct {
    name: []const u8 = "",
    /// Null: a run whose definition is in no tier now.
    tier: ?WorkflowTier = null,
    format: WorkflowFormat = .zon,
    path: []const u8 = "",
    source: []const u8 = "",
    /// Null: a Lua workflow, or a source with diagnostics.
    graph: ?WorkflowGraph = null,
    diagnostics: []const WorkflowDiagnostic = &.{},
    snapshot: ?WorkflowGraphSnapshot = null,
};

/// `tier` is the folder that holds the `callbacks` file of the source.
pub const WorkflowValidateParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    source: []const u8,
    tier: WorkflowTier = .project,
};

pub const WorkflowValidateResult = struct {
    ok: bool,
    diagnostics: []const WorkflowDiagnostic = &.{},
    graph: ?WorkflowGraph = null,
};

pub const WorkflowSaveParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    name: []const u8,
    tier: WorkflowTier,
    source: []const u8,
};

/// `saved` false: `diagnostics` holds the faults and no file changed.
pub const WorkflowSaveResult = struct {
    saved: bool,
    path: []const u8 = "",
    diagnostics: []const WorkflowDiagnostic = &.{},
};

/// Data that each agent of the workflow gets: the text of a project file (`path`) or a `value`.
pub const WorkflowContextRef = struct {
    key: []const u8,
    path: []const u8 = "",
    value: ?Raw = null,
    pub const omit_empty = .{"path"};
};

/// Exactly one of `name` and `source` (an inline `.zon`).
pub const WorkflowStartParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    /// The session that owns the run and gets its mail.
    session: []const u8,
    name: []const u8 = "",
    tier: ?WorkflowTier = null,
    source: []const u8 = "",
    /// An object with the inputs of the workflow.
    args: ?Raw = null,
    model: []const u8 = "",
    effort: ?SubagentEffort = null,
    context: []const WorkflowContextRef = &.{},
    pub const omit_empty = .{ "name", "source", "model", "context" };
};

pub const WorkflowStartResult = struct {
    run_id: []const u8,
};

pub const WorkflowControlParams = struct {
    run_id: []const u8,
    action: WorkflowControlAction,
    /// The answer text of a gate; "": the default answer of the action.
    note: []const u8 = "",
    /// The new source of `patch`.
    code: []const u8 = "",
    format: WorkflowFormat = .zon,
    pub const omit_empty = .{ "note", "code" };
};

pub const WorkflowControlResult = struct {
    run_id: []const u8,
    action: WorkflowControlAction,
    /// The pause takes effect at the end of the turn, or a hold keeps the resumed run.
    held: bool = false,
};

pub const XWorktreeListParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XWorktreeEntry = struct {
    path: []const u8,
    branch: []const u8 = "",
    head: []const u8 = "",
    is_main: bool = false,
    dirty: bool = false,
    ahead: i64 = 0,
    behind: i64 = 0,
    detached: bool = false,
    pub const omit_empty = .{
        "branch",
        "head",
        "is_main",
        "dirty",
        "ahead",
        "behind",
        "detached",
    };
};

pub const XWorktreeListResult = struct {
    worktrees: []const XWorktreeEntry = &.{},
};

/// `x-ymir/git/panel`: the repository of the session's working folder.
pub const XGitPanelParams = struct { session: []const u8 };

pub const XGitPaused = enum { none, merge, rebase, cherry_pick, revert };

pub const XGitFile = struct {
    path: []const u8,
    /// The old path of a rename.
    from: []const u8 = "",
    status: VcsFileStatus = .modified,
    added: u32 = 0,
    removed: u32 = 0,
    staged: bool = false,
    working: bool = false,
    conflicted: bool = false,
    pub const omit_empty = .{ "from", "added", "removed", "staged", "working", "conflicted" };
};

pub const XGitBranch = struct {
    name: []const u8,
    remote: bool = false,
    current: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    pub const omit_empty = .{ "remote", "current", "ahead", "behind" };
};

pub const XGitCommit = struct {
    hash: []const u8,
    short: []const u8,
    subject: []const u8,
    author: []const u8,
    age: []const u8,
};

pub const XGitStash = struct { ref: []const u8, message: []const u8, age: []const u8 };

pub const XGitPanelResult = struct {
    repo: bool = false,
    branch: []const u8 = "",
    detached: bool = false,
    upstream: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    paused: XGitPaused = .none,
    files: []const XGitFile = &.{},
    more_files: bool = false,
    branches: []const XGitBranch = &.{},
    commits: []const XGitCommit = &.{},
    more_commits: bool = false,
    stashes: []const XGitStash = &.{},
    /// Why git could not read the repository; empty when it could.
    failure: []const u8 = "",
};

pub const XGitOp = enum {
    stage,
    unstage,
    stage_all,
    unstage_all,
    discard,
    discard_all,
    commit,
    amend,
    undo_commit,
    fetch,
    pull,
    push,
    switch_branch,
    create_branch,
    delete_branch,
    rename_branch,
    merge,
    rebase,
    cherry_pick,
    revert,
    reset_soft,
    reset_mixed,
    reset_hard,
    stash,
    stash_apply,
    stash_pop,
    stash_drop,
    resume_paused,
    abort_paused,
};

/// `x-ymir/git/action`: `target` is the path, branch, commit or stash; `text` is the message or
/// the new name.
pub const XGitActionParams = struct {
    session: []const u8,
    op: XGitOp,
    target: []const u8 = "",
    text: []const u8 = "",
    /// `target` of `switch_branch` is a remote branch.
    remote: bool = false,
    untracked: bool = false,
    staged_only: bool = false,
    keep_index: bool = false,
};

/// `message` is what git said: the reason when `ok` is false.
pub const XGitActionResult = struct { ok: bool, message: []const u8 = "" };

pub const XWorktreeBranchesParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XWorktreeBranchEntry = struct {
    name: []const u8,
    remote: bool = false,
    current: bool = false,
    pub const omit_empty = .{ "remote", "current" };
};

pub const XWorktreeBranchesResult = struct {
    current: []const u8 = "",
    branches: []const XWorktreeBranchEntry = &.{},
    pub const omit_empty = .{"current"};
};

pub const XWorktreeRemoveParams = struct {
    path: []const u8,
    force: bool = false,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XWorktreeRemoveResult = struct {
    removed: bool = false,
    path: []const u8,
};

pub const XWorktreeMergeParams = struct {
    branch: []const u8,
    target: ?[]const u8 = null,
    path: ?[]const u8 = null,
    remove_after: bool = false,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XWorktreeMergeResult = struct {
    merged: bool = false,
    branch: []const u8,
    target: []const u8,
    removed: bool = false,
    pub const omit_empty = .{"removed"};
};

pub const PtyOpenParams = struct {
    session: []const u8,
    cols: i64,
    rows: i64,
    command: ?[]const u8 = null,
};

pub const PtyOpenResult = struct {
    pty: []const u8,
};

pub const PtyWriteParams = struct {
    session: []const u8,
    pty: []const u8,
    base64: []const u8,
};

pub const PtyResizeParams = struct {
    session: []const u8,
    pty: []const u8,
    cols: i64,
    rows: i64,
};

/// The params and result types of a method; `result` is null for a notification.
pub const MethodTypes = struct {
    name: []const u8,
    params: type,
    result: ?type,
};

fn types(comptime name: []const u8, comptime Params: type, comptime Result: ?type) MethodTypes {
    comptime assert(name.len > 0);
    return .{ .name = name, .params = Params, .result = Result };
}

/// The params and result types of every method of `methods.table`, in table order.
pub const method_types = [_]MethodTypes{
    types("initialize", InitializeParams, InitializeResult),
    types("initialized", Empty, null),
    types("event", Event, null),
    types("session/read", SessionParams, SessionReadResult),
    types("session/subscribe", SubscribeParams, SubscribeResult),
    types("session/unsubscribe", SessionParams, Empty),
    types("session/items", ItemsParams, ItemsResult),
    types("session/update", SessionUpdateParams, SessionUpdateResult),
    types("session/stats", SessionParams, SessionStats),
    types("session/policy_log", PolicyLogParams, PolicyLogResult),
    types("session/end", SessionParams, Empty),
    types("project/sessions", ProjectSessionsParams, ProjectSessionsResult),
    types("session/create", SessionCreateParams, SessionIdResult),
    types("session/close", SessionCloseParams, SessionCloseResult),
    types("session/export", SessionExportParams, SessionExportResult),
    types("turn/start", TurnStartParams, TurnStartResult),
    types("turn/interrupt", TurnInterruptParams, SeqResult),
    types("queue/list", SessionParams, QueueResult),
    types("queue/cancel", QueueCancelParams, QueueCancelResult),
    types("queue/update", QueueUpdateParams, QueueUpdateResult),
    types("queue/clear", MutateParams, QueueClearResult),
    types("command/exec", CommandExecParams, ItemResult),
    types("command/interrupt", CommandInterruptParams, SeqResult),
    types("model/list", SessionParams, ModelListResult),
    types("commands/list", SessionParams, CommandsListResult),
    types("files/history", FilesHistoryParams, FilesHistoryResult),
    types("files/undo", FilesUndoParams, FilesUndoResult),
    types("skills/set", SkillsSetParams, SeqResult),
    types("context/compact", MutateParams, ItemResult),
    types("context/fold", MutateParams, ItemResult),
    types("session/fork", ForkParams, SessionIdResult),
    types("session/revert", RevertParams, SeqResult),
    types("session/unrevert", MutateParams, SeqResult),
    types("context/attach", AttachParams, ItemResult),
    types("subagents/list", SessionParams, SubagentsListResult),
    types("subagents/start", SubagentsStartParams, SessionIdResult),
    types("subagents/resume", SessionParams, Empty),
    types("subagents/pause", SessionParams, Empty),
    types("subagents/cancel", SessionParams, Empty),
    types("subagents/discard", SessionParams, Empty),
    types("subagents/set_model", SubagentsSetModelParams, Empty),
    types("plan/read", PlanReadParams, PlanReadResult),
    types("inbox/list", SessionParams, InboxResult),
    types("inbox/release", InboxReleaseParams, SeqResult),
    types("x-ymir/continuation", XParams, XResult),
    types("mail/send", MailSendParams, MailIdResult),
    types("mail/call", MailSendParams, MailCallResult),
    types("mail/reply", MailReplyParams, MailIdResult),
    types("participants/list", SessionParams, PresenceResult),
    types("share/create", ShareCreateParams, ShareCreateResult),
    types("share/list", SessionParams, ShareListResult),
    types("share/revoke", ShareRevokeParams, Empty),
    types("settings/read", SettingsReadParams, SettingsReadResult),
    types("settings/write", SettingsWriteParams, SettingsWriteResult),
    types("settings/schema", SessionParams, SettingsSchemaResult),
    types("request/approval", Request, ApprovalResult),
    types("request/dialog", Request, DialogResult),
    types("request/respond", RespondParams, SeqResult),
    types("fs/list", FsListParams, FsListResult),
    types("fs/read", FsReadParams, FsReadResult),
    types("fs/write", FsWriteParams, Empty),
    types("vcs/status", SessionParams, VcsStatusResult),
    types("vcs/diff", VcsDiffParams, VcsDiffResult),
    types("x-ymir/pty/open", PtyOpenParams, PtyOpenResult),
    types("x-ymir/pty/write", PtyWriteParams, Empty),
    types("x-ymir/pty/resize", PtyResizeParams, Empty),
    types("x-ymir/mcp/inspect", SessionParams, XResult),
    types("x-ymir/mcp/reload", SessionParams, XResult),
    types("x-ymir/plugin/inspect", SessionParams, XResult),
    types("x-ymir/plugin/reload", SessionParams, XResult),
    types("x-ymir/plugin/command", PluginCommandParams, XResult),
    types("x-ymir/plugin/set", XPluginSetParams, XResult),
    types("x-ymir/settings/reload", SessionParams, XResult),
    types("x-ymir/payload", XParams, XResult),
    types("x-ymir/oracle", XParams, XResult),
    types("x-ymir/continue_at", XParams, XResult),
    types("x-ymir/usage", XParams, XResult),
    types("x-ymir/usage.summary", XUsageSummaryParams, XUsageSummaryResult),
    types("x-ymir/usage.price_override", XUsagePriceOverrideParams, XUsagePriceOverrideResult),
    types("x-ymir/usage.price_refresh", XUsagePriceRefreshParams, XUsagePriceRefreshResult),
    types("x-ymir/backlog/list", XBacklogListParams, XBacklogListResult),
    types("x-ymir/backlog/answer", XBacklogAnswerParams, XBacklogItemResult),
    types("x-ymir/backlog/set", XBacklogSetParams, XBacklogItemResult),
    types("x-ymir/backlog/clear", XBacklogClearParams, XBacklogClearResult),
    types("x-ymir/files/find", XFilesFindParams, XFilesFindResult),
    types("x-ymir/symbols/find", XSymbolsFindParams, XSymbolsFindResult),
    types("x-ymir/fs/exists", XFsExistsParams, XFsExistsResult),
    types("x-ymir/grammars/status", SessionParams, XGrammarsStatusResult),
    types("x-ymir/grammars/install", XGrammarsInstallParams, XGrammarsInstallResult),
    types("x-ymir/providers/list", SessionParams, XProvidersResult),
    types("x-ymir/providers/key", XProviderKeyParams, XProvidersResult),
    types("x-ymir/providers/signin", XProviderSigninParams, XProviderSigninResult),
    types("x-ymir/providers/custom", XProviderCustomParams, XProvidersResult),
    types("x-ymir/providers/models", XProviderModelsParams, XProviderModelsResult),
    types("x-ymir/providers/pool", XPoolParams, XPoolResult),
    types("x-ymir/session/trash", XSessionTrashParams, XSessionTrashResult),
    types("x-ymir/session/untrash", XSessionUntrashParams, XSessionUntrashResult),
    types("x-ymir/session/reload", XSessionReloadParams, XSessionReloadResult),
    types("x-ymir/session/profile", XSessionProfileParams, XSessionProfileResult),
    types("x-ymir/sessions/find", XSessionsFindParams, ProjectSessionsResult),
    types("x-ymir/sessions/open", XOpenSessionsParams, XOpenSessionsResult),
    types("x-ymir/host/summary", XHostSummaryParams, XHostSummaryResult),
    types("x-ymir/host/shutdown", XHostShutdownParams, XHostShutdownResult),
    types("x-ymir/host/closing", XHostClosingParams, null),
    types("x-ymir/subagents/cleanup", XSubagentCleanupParams, XSubagentCleanupResult),
    types("x-ymir/subagents/limits", XSubagentLimitsParams, Empty),
    types("workflow/catalog", WorkflowCatalogParams, WorkflowCatalogResult),
    types("workflow/get", WorkflowGetParams, WorkflowGetResult),
    types("workflow/validate", WorkflowValidateParams, WorkflowValidateResult),
    types("workflow/save", WorkflowSaveParams, WorkflowSaveResult),
    types("workflow/start", WorkflowStartParams, WorkflowStartResult),
    types("workflow/control", WorkflowControlParams, WorkflowControlResult),
    types("x-ymir/worktree/create", XWorktreeCreateParams, XWorktreeCreateResult),
    types("x-ymir/worktree/list", XWorktreeListParams, XWorktreeListResult),
    types("x-ymir/worktree/branches", XWorktreeBranchesParams, XWorktreeBranchesResult),
    types("x-ymir/worktree/remove", XWorktreeRemoveParams, XWorktreeRemoveResult),
    types("x-ymir/worktree/merge", XWorktreeMergeParams, XWorktreeMergeResult),
    types("x-ymir/git/panel", XGitPanelParams, XGitPanelResult),
    types("x-ymir/git/action", XGitActionParams, XGitActionResult),
};

comptime {
    // One row per method of the table, in the same order; a notification has no result.
    @setEvalBranchQuota(method_types.len * 256);
    if (method_types.len != methods.table.len)
        @compileError("method_types and methods.table differ in length");
    for (method_types, methods.table) |row, method| {
        if (!std.mem.eql(u8, row.name, method.name))
            @compileError("method_types row out of order: " ++ row.name);
        if ((row.result == null) != method.flags.notification)
            @compileError("result of a notification: " ++ row.name);
    }
}

const testing = std.testing;
const errors = @import("errors.zig");

/// A value with every member set: optionals and slices hold one value down to a depth of 4.
fn fill(comptime T: type, arena: std.mem.Allocator, depth: u32) error{OutOfMemory}!T {
    if (T == Raw) return .{ .json = "{\"k\":[1,\"t\\u2028\"]}" };
    switch (@typeInfo(T)) {
        .bool => return true,
        .int => return 7,
        .float => return 1.5,
        .@"enum" => {
            const values = comptime std.enums.values(T);
            return values[values.len - 1];
        },
        .optional => |optional| {
            if (depth > 4) return null;
            return try fill(optional.child, arena, depth + 1);
        },
        .pointer => |pointer| {
            if (pointer.child == u8) return "s \"é\"\n\u{2028}\u{2029}\x01";
            if (depth > 4) return &.{};
            const items = try arena.alloc(pointer.child, 1);
            items[0] = try fill(pointer.child, arena, depth + 1);
            return items;
        },
        .@"struct" => |info| {
            var value: T = undefined;
            _ = &value;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(value, name) = try fill(Field, arena, depth);
            }
            return value;
        },
        .array => |array| {
            var value: T = undefined;
            for (&value) |*item| item.* = try fill(array.child, arena, depth);
            return value;
        },
        else => @compileError("fill has no value for " ++ @typeName(T)),
    }
}

/// Encode, decode, encode: the two encodings are equal and hold no raw LF.
fn round_trip(comptime T: type, filled: bool, arena: std.mem.Allocator) !void {
    const value: T = if (filled) try fill(T, arena, 0) else std.mem.zeroes(T);
    var first: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&first.writer, value);
    var diagnostic: codec.Diagnostic = .{};
    const decoded = codec.decode(T, arena, first.written(), &diagnostic) catch |err| {
        std.debug.print(
            "{s}: decode failed at {s}: {s}\n{s}\n",
            .{ @typeName(T), diagnostic.path(), diagnostic.reason, first.written() },
        );
        return err;
    };
    var second: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&second.writer, decoded);
    testing.expectEqualStrings(first.written(), second.written()) catch |err| {
        std.debug.print("{s}: the round trip differs\n", .{@typeName(T)});
        return err;
    };
    try testing.expect(std.mem.findScalar(u8, first.written(), '\n') == null);
}

test "protocol: every message round-trips, empty and filled" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |filled| {
        inline for (method_types) |row| {
            try round_trip(row.params, filled, arena);
            if (row.result) |Result| try round_trip(Result, filled, arena);
        }
        inline for (comptime std.enums.values(EventType)) |event_type| {
            try round_trip(EventData(event_type), filled, arena);
        }
        inline for (comptime std.enums.values(ItemKind)) |kind| {
            try round_trip(ItemData(kind), filled, arena);
        }
        try round_trip(errors.RpcError, filled, arena);
    }
}

test "protocol: x-ymir/highlight round-trips on a tool item, a message and an update; empty is left out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool =
        \\{"tool":"codemode","args":{"code":"local x"},"x-ymir/highlight":[{"field":"args.code","spans":[[0,5,1]]},{"field":"x-ymir/nested","index":2,"spans":[[1,4,8],[6,2,12]]}]}
    ;
    const data = try codec.decode(ToolCallData, arena, tool, null);
    try testing.expectEqual(2, data.@"x-ymir/highlight".len);
    try testing.expectEqual(HighlightField.@"x-ymir/nested", data.@"x-ymir/highlight"[1].field);
    try testing.expectEqual(2, data.@"x-ymir/highlight"[1].index);
    const comment_role: u8 = @intCast(data.@"x-ymir/highlight"[1].spans[1][2]);
    try testing.expectEqual(
        HighlightRole.comment,
        @as(HighlightRole, @fromBackingInt(comment_role)),
    );
    var out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&out.writer, data);
    const tool_wanted =
        \\"x-ymir/highlight":[{"field":"args.code","spans":[[0,5,1]]},{"field":"x-ymir/nested","index":2,"spans":[[1,4,8],[6,2,12]]}]
    ;
    try testing.expect(std.mem.find(u8, out.written(), tool_wanted) != null);
    // A span is three numbers: two or four is refused.
    const two_numbers = "{\"field\":\"text\",\"spans\":[[0,5]]}";
    try testing.expectError(error.WrongKind, codec.decode(Highlight, arena, two_numbers, null));
    const four_numbers = "{\"field\":\"text\",\"spans\":[[0,5,1,2]]}";
    try testing.expectError(error.WrongKind, codec.decode(Highlight, arena, four_numbers, null));
    const unknown_field = "{\"field\":\"body\",\"spans\":[]}";
    try testing.expectError(error.UnknownName, codec.decode(Highlight, arena, unknown_field, null));
    // No spans: the member is left out, so an older client sees the item as before.
    var empty: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&empty.writer, AgentMessageData{ .text = "x" });
    try testing.expectEqualStrings("{\"text\":\"x\"}", empty.written());
    var update: std.Io.Writer.Allocating = .init(arena);
    const update_spans: []const HighlightSpan = &.{.{ 3, 2, 4 }};
    const update_highlights: []const Highlight = &.{.{ .field = .text, .spans = update_spans }};
    const updated: ItemUpdatedData = .{ .item = "a_1", .@"x-ymir/highlight" = update_highlights };
    try codec.encode(&update.writer, updated);
    const update_wanted =
        \\{"item":"a_1","x-ymir/highlight":[{"field":"text","spans":[[3,2,4]]}]}
    ;
    try testing.expectEqualStrings(update_wanted, update.written());
}

test "protocol: decode rules" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Unknown members are skipped; a missing optional is null; an absent omit_empty member is zero.
    var start = try codec.decode(TurnStartParams, arena,
        \\{"session":"s1","input":{"text":"hi","later":[1]},"zzz":{"a":null}}
    , null);
    try testing.expectEqualStrings("hi", start.input.text);
    try testing.expect(start.mode == null);
    try testing.expectEqual(@as(usize, 0), start.input.images.len);
    // Enums go by their wire names.
    start = try codec.decode(TurnStartParams, arena,
        \\{"session":"s1","input":{"text":""},"mode":"steer"}
    , null);
    try testing.expectEqual(TurnMode.steer, start.mode.?);
    try expect_json("\"queue\"", TurnMode.queue);
    try expect_json("\"item.delta\"", EventType.@"item.delta");
    // A null optional is null; an absent defaulted member takes its default.
    const subscribe = try codec.decode(
        SubscribeParams,
        arena,
        "{\"session\":\"s\",\"after_seq\":null}",
        null,
    );
    try testing.expect(subscribe.after_seq == null);
    try testing.expectEqual(SnapshotMode.auto, subscribe.snapshot);

    const cases = [_]struct { text: []const u8, path: []const u8, reason: []const u8 }{
        .{ .text = "{\"input\":{\"text\":\"x\"}}", .path = "session", .reason = "missing" },
        .{
            .text = "{\"session\":\"s\",\"input\":{\"text\":\"x\",\"images\":[{\"mime_type\":\"i" ++
                "mage/png\"}]}}",
            .path = "input.images[0].base64",
            .reason = "missing",
        },
        .{
            .text = "{\"session\":\"s\",\"input\":{\"text\":\"x\"},\"mode\":\"later\"}",
            .path = "mode",
            .reason = "unknown name",
        },
        .{
            .text = "{\"session\":7,\"input\":{\"text\":\"x\"}}",
            .path = "session",
            .reason = "expected a string",
        },
        .{
            .text = "{\"session\":\"s\",\"input\":[]}",
            .path = "input",
            .reason = "expected an object",
        },
        .{
            .text = "{\"session\":null,\"input\":{\"text\":\"x\"}}",
            .path = "session",
            .reason = "expected a string",
        },
    };
    for (cases) |case| {
        var diagnostic: codec.Diagnostic = .{};
        if (codec.decode(TurnStartParams, arena, case.text, &diagnostic)) |_| {
            return error.TestUnexpectedResult;
        } else |_| {}
        try testing.expectEqualStrings(case.path, diagnostic.path());
        try testing.expectEqualStrings(case.reason, diagnostic.reason);
    }
    // Integers: a whole number with a fraction part is read; a fraction or a value out of range
    // fails.
    const items = try codec.decode(ItemsParams, arena, "{\"session\":\"s\",\"limit\":3.0}", null);
    try testing.expectEqual(@as(i64, 3), items.limit.?);
    try testing.expectError(
        error.WrongKind,
        codec.decode(ItemsParams, arena, "{\"session\":\"s\",\"limit\":3.5}", null),
    );
    try testing.expectError(
        error.OutOfRange,
        codec.decode(ItemsParams, arena, "{\"session\":\"s\",\"limit\":9223372036854775808}", null),
    );
}

fn expect_json(
    expected: []const u8,
    // TODO: Cases use many wire types. Use a shared fixture with an explicit comptime type.
    value: anytype,
) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try codec.encode(&out.writer, value);
    try testing.expectEqualStrings(expected, out.written());
}

test "protocol: the grammar Install notice is an x-ymir event that is not stored" {
    try testing.expect(!EventType.@"x-ymir/grammar.notice".durable());
    try expect_json(
        "{\"id\":\"json\",\"version\":\"v1\",\"extensions\":[\"json\"]}",
        XGrammarNoticeData{ .id = "json", .version = "v1", .extensions = &.{"json"} },
    );
    try testing.expect(!EventType.@"x-ymir/grammar.progress".durable());
    try testing.expect(!EventType.@"x-ymir/grammars.installed".durable());
    try expect_json(
        "{\"id\":\"c\",\"state\":\"failed\",\"note\":\"c: no compiler\"}",
        XGrammarProgressData{ .id = "c", .state = .failed, .note = "c: no compiler" },
    );
    try expect_json(
        "{\"installed\":[\"json\"],\"failed\":[{\"id\":\"c\",\"note\":\"x\"}]}",
        XGrammarsInstalledData{
            .installed = &.{"json"},
            .failed = &.{.{ .id = "c", .note = "x" }},
        },
    );
}

test "protocol: backlog changes are an x-ymir event that is not stored; an item leaves out empty texts" {
    try testing.expect(!EventType.@"x-ymir/backlog.changed".durable());
    try expect_json("\"x-ymir/backlog.changed\"", EventType.@"x-ymir/backlog.changed");
    try expect_json(
        "{\"change\":\"answered\",\"id\":12}",
        XBacklogChangedData{ .change = .answered, .id = 12 },
    );
    try expect_json(
        "{\"id\":3,\"kind\":\"question\",\"text\":\"Use SQLite?\",\"state\":\"open\"," ++
            "\"rank\":0,\"created\":1,\"updated\":2}",
        BacklogItem{
            .id = 3,
            .kind = .question,
            .text = "Use SQLite?",
            .state = .open,
            .created = 1,
            .updated = 2,
        },
    );
}

test "protocol: omit rules and non-finite floats" {
    // A null optional and a zero omit_empty member are left out; a required zero member stays.
    try expect_json("{\"session\":\"s\"}", SubscribeParams{ .session = "s" });
    try expect_json("{\"text\":\"\"}", Input{ .text = "" });
    try expect_json(
        "{\"context_window\":0,\"cost\":0}",
        StatsUpdatedData{ .context_window = 0, .cost = 0 },
    );
    try expect_json(
        "{\"context_window\":1000,\"cost\":0.35," ++
            "\"tree_cost\":{\"main\":0.1,\"subagents\":0.25,\"total\":0.35,\"unknown\":0}}",
        StatsUpdatedData{
            .context_window = 1000,
            .cost = 0.35,
            .tree_cost = .{ .main = 0.1, .subagents = 0.25, .total = 0.35 },
        },
    );
    try expect_json(
        "{\"tokens\":10,\"cost\":0,\"context_window\":1000," ++
            "\"tree_cost\":{\"main\":0.1,\"subagents\":0.25,\"total\":0.35,\"unknown\":1}}",
        SessionStats{
            .tokens = 10,
            .cost = 0,
            .context_window = 1000,
            .tree_cost = .{ .main = 0.1, .subagents = 0.25, .total = 0.35, .unknown = 1 },
        },
    );
    try expect_json("{\"tool\":\"t\",\"args\":null}", ToolCallData{ .tool = "t", .args = .{} });
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try testing.expectError(error.NonFiniteFloat, codec.encode(
        &out,
        Usage{
            .input = 0,
            .output = 0,
            .cache_read = 0,
            .cache_write = 0,
            .cost = std.math.inf(f64),
        },
    ));
    try testing.expectError(
        error.NonFiniteFloat,
        codec.encode(&out, ItemUpdatedData{ .item = "i", .progress = std.math.nan(f64) }),
    );
}

test "protocol: plugins add no event type: no event name holds plugin" {
    for (std.meta.tags(EventType)) |tag| {
        try testing.expect(std.mem.find(u8, @tagName(tag), "plugin") == null);
    }
}

test "protocol: SubagentInfo has no net member and round-trips without net" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(!@hasField(SubagentInfo, "net"));
    const json = "{\"session\":\"yw_1\",\"state\":\"running\",\"task\":\"build\"}";
    const decoded = try codec.decode(SubagentInfo, arena, json, null);
    try testing.expectEqualStrings("yw_1", decoded.session);
    try testing.expectEqualStrings("running", decoded.state);
    try testing.expectEqualStrings("build", decoded.task);
    try expect_json(json, decoded);
}

test "protocol: SubagentInfo round-trips with and without workflow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(@hasField(SubagentInfo, "workflow"));
    const without = "{\"session\":\"yw_1\",\"state\":\"running\"}";
    const decoded_without = try codec.decode(SubagentInfo, arena, without, null);
    try expect_json(without, decoded_without);

    const with_wf =
        "{\"session\":\"yw_wf\",\"state\":\"running\",\"agent\":\"workflow\"," ++
        "\"role\":\"workflow\",\"workflow\":{\"name\":\"deploy\",\"step\":4," ++
        "\"verb\":\"check\",\"state\":\"failed\",\"reason\":\"the check failed\"}}";
    const decoded = try codec.decode(SubagentInfo, arena, with_wf, null);
    try testing.expectEqualStrings("yw_wf", decoded.session);
    try expect_json(with_wf, decoded);
}
