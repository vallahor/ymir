//! The wire messages the clients use: the vocabularies as enums, and the params and results of
//! the methods the TUI and the GUI call. The client decodes them from the wire text itself; it
//! imports no server code. A member the client does not read is skipped at decode.

const std = @import("std");

pub const Value = std.json.Value;

pub const PROTOCOL_VERSION: i64 = 1;
/// The longest message line the server sends or takes, without its LF.
pub const MESSAGE_BYTES_MAX: u32 = 4 * 1024 * 1024;
/// The server's output limit per client: a replay stops after the event that crosses it.
pub const OUTPUT_BYTES_MAX: u32 = 8 * 1024 * 1024;

// Vocabularies: each tag is its wire name.

pub const SessionStatus = enum { idle, running, interrupted };
pub const SessionLockState = enum { free, held, held_outside };
pub const TurnStatus = enum { running, completed, interrupted, failed };
pub const ItemStatus = enum { running, completed, failed };
pub const TurnMode = enum { steer, queue };
/// `session/subscribe` `snapshot`: `auto` sends a snapshot only to a client with no state.
pub const SnapshotMode = enum { auto, full, none };
pub const WriteScope = enum {
    session,
    project,
    global,

    pub fn layer(scope: WriteScope) SettingLayer {
        return switch (scope) {
            inline else => |which| @field(SettingLayer, @tagName(which)),
        };
    }
};
/// Who found the paths of `x-ymir/files/find`.
pub const SearchBackend = enum { fff, rg, builtin };
pub const Level = enum { view, mail, drive, admin };
pub const NoticeLevel = enum { info, warning, @"error" };
pub const RequestKind = enum { tool, command, file_change, select, confirm, input, editor };
pub const ApprovalDecision = enum { once, session, project, deny, cancel };
pub const FileChangeKind = enum { add, modify, delete, rename };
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
    @"x-ymir/grammar.progress",
    @"x-ymir/grammars.installed",
};
/// The `data.kind` of an error reply.
pub const ErrorKind = enum {
    parse,
    invalid_request,
    method_not_found,
    invalid_params,
    internal,
    overloaded,
    not_initialized,
    forbidden,
    unsupported,
    cursor_gone,
    conflict,
    setting_scope,
    not_found,
    unauthorized,
};

/// The client methods this client calls. The tag is the wire name.
pub const Method = enum {
    initialize,
    @"project/sessions",
    @"x-ymir/sessions/find",
    @"session/create",
    @"session/close",
    @"session/fork",
    @"session/update",
    @"session/subscribe",
    @"session/policy_log",
    @"session/unsubscribe",
    @"session/stats",
    @"session/read",
    @"session/export",
    @"session/items",
    @"files/history",
    @"files/undo",
    @"turn/start",
    @"turn/interrupt",
    @"queue/list",
    @"queue/cancel",
    @"queue/update",
    @"queue/clear",
    @"context/compact",
    @"command/exec",
    @"command/interrupt",
    @"request/respond",
    @"commands/list",
    @"skills/set",
    @"model/list",
    @"settings/read",
    @"settings/write",
    @"settings/schema",
    @"vcs/status",
    @"vcs/diff",
    @"fs/read",
    @"x-ymir/files/find",
    @"x-ymir/symbols/find",
    @"x-ymir/fs/exists",
    @"x-ymir/plugin/command",
    @"x-ymir/plugin/inspect",
    @"x-ymir/plugin/set",
    @"x-ymir/grammars/status",
    @"x-ymir/grammars/install",
    @"x-ymir/usage",
    @"x-ymir/providers/list",
    @"x-ymir/providers/key",
    @"x-ymir/providers/signin",
    @"x-ymir/providers/custom",
    @"x-ymir/providers/models",
    @"x-ymir/providers/pool",
    @"subagents/list",
    @"subagents/start",
    @"subagents/pause",
    @"subagents/resume",
    @"subagents/cancel",
    @"subagents/discard",
    @"subagents/set_model",
    @"plan/read",
    @"inbox/list",
    @"x-ymir/continuation",
    @"x-ymir/payload",
    @"x-ymir/session/trash",
    @"x-ymir/session/untrash",
    @"x-ymir/session/reload",
    @"x-ymir/session/profile",
    @"x-ymir/sessions/open",
    @"x-ymir/host/summary",
    @"x-ymir/host/shutdown",
    @"x-ymir/subagents/cleanup",
    @"x-ymir/subagents/limits",
    @"x-ymir/worktree/create",
    @"x-ymir/worktree/list",
    @"x-ymir/worktree/branches",
    @"x-ymir/worktree/remove",
    @"x-ymir/worktree/merge",
    @"x-ymir/git/panel",
    @"x-ymir/git/action",
    @"x-ymir/backlog/list",
    @"x-ymir/usage.summary",
    @"x-ymir/usage.price_override",
    @"x-ymir/usage.price_refresh",
};

/// The methods the server sends to this client.
pub const ServerMethod = enum {
    event,
    @"request/approval",
    @"request/dialog",
    @"x-ymir/host/closing",
};

// Model

pub const Author = struct {
    id: []const u8,
    name: []const u8 = "",
    via: []const u8 = "",
};

pub const ParentRef = struct {
    session: []const u8,
    item: []const u8,
};

pub const Session = struct {
    id: []const u8,
    project: []const u8 = "",
    title: []const u8 = "",
    parent: ?ParentRef = null,
    created_at: []const u8 = "",
    status: SessionStatus,
    settings_rev: i64 = 0,
    last_seq: i64,
    held: bool = false,
    held_outside: bool = false,
    lock: ?SessionLockState = null,
};

pub const Usage = struct {
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    cost: f64 = 0,
};

pub const Turn = struct {
    id: []const u8,
    started_seq: i64 = 0,
    status: TurnStatus,
    input_item: []const u8 = "",
    author: ?Author = null,
    started_at: []const u8 = "",
    ended_at: ?[]const u8 = null,
};

/// An item with its data as JSON: `timeline.zig` decodes the data of its kind.
pub const Item = struct {
    id: []const u8,
    turn: ?[]const u8 = null,
    kind: ItemKind,
    author: ?Author = null,
    status: ItemStatus,
    at: []const u8 = "",
    data: Value = .null,
};

/// An approval or a dialog: the params of `request/approval` and `request/dialog`, a snapshot
/// entry and the data of `request.opened`.
pub const Request = struct {
    request: []const u8,
    session: []const u8,
    item: ?[]const u8 = null,
    kind: RequestKind,
    reason: []const u8 = "",
    title: []const u8 = "",
    message: []const u8 = "",
    options: []const []const u8 = &.{},
    default: Value = .null,
    available_decisions: []const ApprovalDecision = &.{},
    @"x-ymir/timeout_ms": ?i64 = null,
};

/// Handoff state of a queued steer (`offered`: offered to the agent, not read yet).
pub const QueueHandoff = enum { waiting, offered, sent };

pub const QueueEntry = struct {
    id: []const u8,
    author: ?Author = null,
    text: []const u8,
    mode: TurnMode,
    at: []const u8 = "",
    image_count: u8 = 0,
    handoff: ?QueueHandoff = null,
};

/// A session id. `session/create` and `session/fork` reply with the id, or with an object
/// that has it.
pub const SessionRef = struct {
    id: []const u8,

    pub fn jsonParseFromValue(
        arena: std.mem.Allocator,
        source: Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!SessionRef {
        _ = arena;
        _ = options;
        const id = switch (source) {
            .string => source,
            .object => |object| object.get("id") orelse return error.MissingField,
            else => return error.UnexpectedToken,
        };
        return switch (id) {
            .string => |text| .{ .id = text },
            else => error.UnexpectedToken,
        };
    }
};

// Params and results

pub const Empty = struct {};

pub const ClientInfo = struct {
    name: []const u8,
    version: []const u8,
};

pub const ClientCapabilities = struct {
    /// The server requests this client answers: "approval" and "dialog".
    requests: []const []const u8 = &.{},
};

pub const InitializeParams = struct {
    protocol_version: i64 = PROTOCOL_VERSION,
    client_info: ClientInfo,
    capabilities: ClientCapabilities = .{},
};

pub const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
    backend: []const u8 = "",
    build: []const u8 = "",
    /// The id of the wire schema the server speaks.
    wire: []const u8 = "",
    pid: i64 = 0,
    /// The grammars built into the server, for the About page.
    grammars: []const GrammarLicence = &.{},
};

/// A grammar built into or installed on the server: `repo` is host/owner/name.
pub const GrammarLicence = struct {
    name: []const u8,
    version: []const u8,
    licence: []const u8,
    repo: []const u8,
    installed: bool = false,
    local: bool = false,
};

pub const ClientIdent = struct {
    id: []const u8,
    level: Level,
};

pub const ProjectRef = struct {
    id: []const u8,
    name: []const u8 = "",
    root: []const u8 = "",
};

pub const HostInfo = struct {
    id: []const u8,
    projects: []const ProjectRef = &.{},
};

pub const ServerCapabilities = struct {
    /// The methods the host answers. A client does not call another one.
    methods: []const []const u8 = &.{},
    /// `queue/cancel` returns the images of the prompt; false: the host is older.
    queue_cancel_images: bool = false,
};

pub const InitializeResult = struct {
    protocol_version: i64,
    server_info: ServerInfo,
    client: ClientIdent,
    capabilities: ServerCapabilities = .{},
    host: ?HostInfo = null,
};

/// `project` (an id) or `root` (an absolute folder) names the project.
pub const ProjectSessionsParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    limit: ?i64 = null,
    before: ?[]const u8 = null,
};
/// `ids` (at most 200) gives those sessions, `query` the ones whose title or id has the text.
pub const SessionsFindParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    query: ?[]const u8 = null,
    ids: []const []const u8 = &.{},
    limit: ?i64 = null,
    before: ?[]const u8 = null,
    pub const omit_empty = .{"ids"};
};

pub const SessionSummary = struct {
    id: []const u8,
    title: []const u8 = "",
    parent: ?ParentRef = null,
    last_active: []const u8 = "",
    status: SessionStatus,
    held: bool = false,
    held_outside: bool = false,
    lock: ?SessionLockState = null,
    size_bytes: ?u64 = null,
    events: ?i64 = null,
    /// Mail that waits for the user in this session.
    held_mail: u32 = 0,
};

pub const ProjectSessionsResult = struct {
    sessions: []const SessionSummary = &.{},
    next: ?[]const u8 = null,
};

/// `project` (an id) or `root` (an absolute folder) names the project.
pub const SessionCreateParams = struct {
    settings: ?struct { @"x-ymir/invocation-trust-root": []const u8 } = null,
    cwd: ?[]const u8 = null,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    title: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
};

pub const SessionCloseParams = struct {
    session: []const u8,
    force: ?bool = null,
};

pub const SessionCloseResult = struct {
    closed: bool,
    ended: ?bool = null,
    held: bool = false,
    held_outside: bool = false,
    lock: ?SessionLockState = null,
};

pub const SessionUpdateParams = struct {
    session: []const u8,
    title: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
};

pub const SessionUpdateResult = struct {
    session: Session,
    seq: i64 = 0,
};

pub const SessionResult = struct {
    session: SessionRef,
};

/// One of `before_item` and `through_turn`.
pub const ForkParams = struct {
    session: []const u8,
    root: ?[]const u8 = null,
    before_item: ?[]const u8 = null,
    through_turn: ?[]const u8 = null,
    title: ?[]const u8 = null,
    side: ?[]const u8 = null,
    seed: ?Value = null,
};

pub const SubscribeParams = struct {
    session: []const u8,
    root: ?[]const u8 = null,
    after_seq: ?i64 = null,
    snapshot: SnapshotMode = .auto,
};

pub const Snapshot = struct {
    snapshot_seq: i64,
    session: Session,
    turn: ?Turn = null,
    items: []const Item = &.{},
    queue: []const QueueEntry = &.{},
    requests: []const Request = &.{},
    history_cursor: ?[]const u8 = null,
    subagents: []const SubagentInfo = &.{},
    settings: []const SettingValue = &.{},
    stats: ?SessionStats = null,
};

/// No snapshot: the events after `after_seq` follow. A snapshot: the events after
/// `snapshot_seq` follow.
pub const SubscribeResult = struct {
    last_seq: i64,
    snapshot: ?Snapshot = null,
};

pub const SessionParams = struct {
    session: []const u8,
    root: ?[]const u8 = null,
};

/// The items before `before`: a snapshot's `history_cursor` or a page's `next`.
pub const ItemsParams = struct {
    session: []const u8,
    before: ?[]const u8 = null,
    limit: ?u32 = null,
};

/// Oldest first; no `next`: the page starts at the first item.
pub const ItemsResult = struct {
    items: []const Item = &.{},
    next: ?[]const u8 = null,
};

pub const ExportTarget = enum(u8) { stream, file };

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

pub const FilesHistoryParams = struct {
    session: []const u8,
    limit: ?i64 = null,
};

/// How a turn or an undo changed a file: added, modified, deleted.
pub const FileChange = enum(u8) { A, M, D };

pub const HistoryFile = struct {
    path: []const u8,
    change: FileChange,
    uncertain: bool = false,
};

pub const HistoryEntryKind = enum(u8) { turn, undo };

pub const HistoryEntry = struct {
    id: []const u8,
    kind: HistoryEntryKind,
    at: i64 = 0,
    files: []const HistoryFile = &.{},
};

pub const FilesHistoryResult = struct {
    on: bool = false,
    entries: []const HistoryEntry = &.{},
};

pub const FilesUndoParams = struct {
    session: []const u8,
    redo: bool = false,
    files: []const []const u8 = &.{},
    force: bool = false,
    client_request_id: ?[]const u8 = null,
};

pub const FilesUndoResult = struct {
    restored: []const []const u8 = &.{},
    left: []const []const u8 = &.{},
    text: []const u8 = "",
    seq: i64 = 0,
};

pub const ModelListParams = struct {
    session: []const u8,
    /// With no session, the project whose catalog the composer opens.
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const PolicyLogParams = struct {
    session: []const u8,
    limit: ?i64 = null,
};

pub const PolicyLogResult = struct {
    events: []const Row = &.{},

    pub const Decision = enum { deny, ask, sandbox_deny };
    pub const Row = struct {
        id: i64 = 0,
        at: i64 = 0,
        run: []const u8 = "",
        call_id: []const u8,
        tool: []const u8 = "",
        action: []const u8,
        decision: Decision,
        rule: []const u8 = "",
        layer: []const u8 = "",
        answer: []const u8 = "",
        answered_by: []const u8 = "",
        answered_at: i64 = 0,
        note: []const u8 = "",
    };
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
pub const CostAccounting = struct {
    reported: f64 = 0,
    estimated: f64 = 0,
    known: i64 = 0,
    estimates: i64 = 0,
    unknown: i64 = 0,
    input_usd: f64 = 0,
    output_usd: f64 = 0,
    cache_read_usd: f64 = 0,
    cache_write_usd: f64 = 0,
};

pub const TreeCost = struct {
    main: f64 = 0,
    subagents: f64 = 0,
    total: f64 = 0,
    unknown: i64 = 0,
};

pub const SessionStats = struct {
    tokens: i64 = 0,
    cost: ?f64 = null,
    /// The runner omits accounting when the agent cannot give it.
    cost_accounting: ?CostAccounting = null,
    /// Effective main vs subagents USD breakdown (reported + list-price estimated).
    tree_cost: ?TreeCost = null,
    /// Null: not measured, which differs from 0.
    context_tokens: ?i64 = null,
    context_window: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    turns: i64 = 0,
};

pub const Image = struct {
    mime_type: []const u8,
    base64: []const u8,
    /// The file name for a person; empty: the client gave none.
    name: []const u8 = "",
};

pub const Input = struct {
    text: []const u8,
    images: ?[]const Image = null,
};

pub const TurnStartParams = struct {
    session: []const u8,
    input: Input,
    /// Null: steer while a turn runs, else start a turn.
    mode: ?TurnMode = null,
    /// The queued message that the input goes in front of. A host without `queue/update`
    /// ignores it.
    before: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
};

pub const TurnStartResult = struct {
    item: []const u8,
    queued: bool,
    seq: i64,
};

pub const TurnInterruptParams = struct {
    session: []const u8,
    /// The next turn to start.
    then: ?Input = null,
    client_request_id: ?[]const u8 = null,
};

/// `images` are those of the cancelled prompt.
pub const QueueCancelResult = struct {
    seq: i64,
    images: []const Image = &.{},
};
pub const SeqResult = struct {
    seq: i64,
};

pub const MutateParams = struct {
    session: []const u8,
    client_request_id: ?[]const u8 = null,
};

pub const CompactParams = struct {
    session: []const u8,
    instructions: ?[]const u8 = null,
    client_request_id: ?[]const u8 = null,
};

pub const QueueResult = struct {
    queue: []const QueueEntry = &.{},
};

pub const QueueCancelParams = struct {
    session: []const u8,
    id: []const u8,
    client_request_id: ?[]const u8 = null,
};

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

pub const QueueClearResult = struct {
    withdrawn: []const QueueEntry = &.{},
    seq: i64,
};

/// `!cmd` runs a local shell command under the session policies and sandbox.
pub const CommandExecParams = struct {
    session: []const u8,
    command: []const u8,
    exclude: bool = false,
    client_request_id: ?[]const u8 = null,
};

pub const ItemResult = struct {
    item: []const u8,
    seq: i64,
};

pub const CommandInterruptParams = struct {
    session: []const u8,
    item: []const u8,
};

/// `decision`: an approval decision name (`ApprovalDecision`) or a dialog answer
/// (`{value}` or `{cancelled: true}`).
pub const RespondParams = struct {
    session: []const u8,
    request: []const u8,
    decision: Value,
};

/// A skill in (`on`) or out of the session's context.
pub const SkillsSetParams = struct {
    session: []const u8,
    name: []const u8,
    on: bool,
};

pub const CommandInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    source: []const u8 = "",
};

pub const SkillInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    path: []const u8 = "",
    on: bool = false,
};

pub const WorkflowInfo = struct {
    name: []const u8,
    description: []const u8 = "",
    when: []const u8 = "",
    tier: []const u8 = "",
};

pub const CommandsListResult = struct {
    commands: []const CommandInfo = &.{},
    skills: []const SkillInfo = &.{},
    workflows: []const WorkflowInfo = &.{},
};

pub const ModelInfo = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8 = "",
    context_window: i64 = 0,
};

pub const ModelListResult = struct {
    models: []const ModelInfo = &.{},
    /// The project's skills, in the answer to a request with no session.
    skills: []const SkillInfo = &.{},
};

/// One layer in the resolution chain of a setting from `settings/read`.
pub const SettingLayerValue = struct {
    scope: SettingLayer,
    value: Value = .null,
    refused: bool = false,
};

/// A setting in force. A snapshot without its source leaves the layer unknown.
pub const SettingValue = struct {
    scope: ?SettingLayer = null,
    key: []const u8,
    value: Value = .null,
    chain: []const SettingLayerValue = &.{},
};

pub const SessionReadResult = struct {
    session: Session,
    settings: []const SettingValue = &.{},
    stats: SessionStats = .{},
};

/// `query`: at most 256 bytes; null or empty: the files nearest the project root first.
/// `limit`: 50 by default, at most 500.
pub const FilesFindParams = struct {
    session: []const u8,
    query: ?[]const u8 = null,
    limit: ?i64 = null,
};

/// The paths are relative to the project root, with `/` separators, best first.
pub const FilesFindResult = struct {
    paths: []const []const u8 = &.{},
    backend: SearchBackend,
};

/// `paths`: each relative to the project root or absolute; at most 256.
pub const FsExistsParams = struct {
    session: []const u8,
    paths: []const []const u8,
};

/// `abs` is set only when `exists`: a regular file inside the project that the read policy
/// allows. A denied or outside path does not exist.
pub const FsExistsAnswer = struct {
    path: []const u8,
    exists: bool = false,
    abs: ?[]const u8 = null,
};

/// One answer per path, in the order of the request.
pub const FsExistsResult = struct {
    paths: []const FsExistsAnswer = &.{},
};

/// `path`: relative to the project root, a file or a folder; null or empty: the whole project.
/// `query`: at most 256 bytes.
pub const SymbolsFindParams = struct {
    session: []const u8,
    path: ?[]const u8 = null,
    query: ?[]const u8 = null,
};

/// What a definition is.
pub const SymbolKind = enum {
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

/// `ready`: every candidate file was read; `partial`: a limit cut the answer; `unavailable`: no
/// grammar reads the file; `hint`: no path and no query.
pub const SymbolsState = enum { ready, partial, unavailable, hint };

pub const Symbol = struct {
    path: []const u8,
    /// Dotted with its enclosing definitions: `Parser.next`.
    name: []const u8,
    kind: SymbolKind,
    /// The first line of the definition.
    signature: []const u8 = "",
    line: i64 = 0,
};

/// Best first; `bind_path`: the path is a folder, so a chosen symbol puts its own file in the
/// mention.
pub const SymbolsFindResult = struct {
    symbols: []const Symbol = &.{},
    state: SymbolsState,
    bind_path: bool = false,
};

/// `builtin`: compiled into the server; `installed`: in the global grammar store; `missing`:
/// pinned, not installed; `unknown`: no grammar.
pub const GrammarStatus = enum { builtin, installed, missing, unknown };

/// A language of the project: the grammar id, or the extension of an unknown one.
pub const GrammarLanguage = struct {
    name: []const u8,
    status: GrammarStatus,
    files: i64 = 0,
    /// The pinned version and the download size of a pinned grammar.
    version: ?[]const u8 = null,
    bytes: ?i64 = null,
};

pub const GrammarsStatusResult = struct {
    languages: []const GrammarLanguage = &.{},
    files: i64 = 0,
    truncated: bool = false,
};

pub const GrammarsInstallParams = struct {
    session: []const u8,
    ids: []const []const u8,
};

pub const GrammarsInstallResult = struct {
    ids: []const []const u8 = &.{},
};

/// Where a provider's key comes from: none, the shell's environment, or ymir's env file.
pub const KeySource = enum { none, shell, file };

pub const ProviderInfo = struct {
    id: []const u8,
    name: []const u8 = "",
    /// The variable of its key.
    key_env: []const u8 = "",
    key: KeySource = .none,
    /// It signs in in the browser (`x-ymir/providers/signin`).
    sign_in: bool = false,
    /// The provider checks a key before it is saved ("Verify & save").
    verify: bool = false,
};

/// A custom OpenAI-compatible provider of ymir's env file.
pub const CustomProvider = struct {
    name: []const u8,
    /// The base URL, up to `/v1`.
    url: []const u8 = "",
};

/// The state of the browser sign-in.
pub const SigninPhase = enum { none, waiting, signed_in, failed };

pub const Signin = struct {
    phase: SigninPhase = .none,
    /// The outcome to show; empty while none.
    message: []const u8 = "",
};

pub const ProvidersResult = struct {
    providers: []const ProviderInfo = &.{},
    /// ymir's env file, where a key set here goes.
    env_file: []const u8 = "",
    signin: Signin = .{},
    /// After a key or custom provider change: the outcome to show; empty otherwise.
    message: []const u8 = "",
    custom: []const CustomProvider = &.{},
    /// Claude Code's own login; `x-ymir/providers/list` only.
    claude: ClaudeLogin = .{},
};

/// Claude Code's login (`claude auth status`): the tile shows "Claude Code · plan · email".
pub const ClaudeLogin = struct {
    /// The status was asked.
    known: bool = false,
    logged_in: bool = false,
    method: []const u8 = "",
    email: []const u8 = "",
    plan: []const u8 = "",
};

pub const SigninAction = enum { sign_in, cancel, sign_out };

pub const ProviderSigninParams = struct {
    session: []const u8,
    provider: []const u8,
    action: SigninAction,
};

pub const ProviderSigninResult = struct {
    /// The sign-in page to open in the browser; null when none started.
    url: ?[]const u8 = null,
    list: ProvidersResult = .{},
};

pub const ProviderKeyParams = struct {
    session: []const u8,
    provider: []const u8,
    /// Null removes the key of ymir's env file.
    key: ?[]const u8 = null,
    /// With no session, the project whose host answers.
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const PoolAction = enum {
    list,
    add_slot,
    remove_slot,
    clear_auth,
    add_failover,
    remove_failover,
    set_safety_cap,
    import_env,
};

pub const PoolSlotKind = enum {
    api_key,
    oauth_token,
    cli_account,
};

pub const PoolScopeKind = enum {
    slot,
    batch,
    model_effort,
};

pub const PoolEffort = enum {
    adaptive,
    off,
    low,
    medium,
    high,
    xhigh,
};

pub const PoolParams = struct {
    action: PoolAction,
    id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    kind: ?PoolSlotKind = null,
    secret: ?[]const u8 = null,
    batch: ?[]const u8 = null,
    priority: ?i32 = null,
    scope_kind: ?PoolScopeKind = null,
    scope_key: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?PoolEffort = null,
    max_effort: ?PoolEffort = null,
    allow_provider_escalation: ?bool = null,
    allow_cross_tier_model_escalation: ?bool = null,
};

pub const PoolSlot = struct {
    id: []const u8,
    provider: []const u8,
    kind: PoolSlotKind,
    batch: []const u8 = "",
    priority: i32 = 0,
    active_leases: i64 = 0,
    cooldown_until_ms: i64 = 0,
    auth_failed: bool = false,
    last_error: []const u8 = "",
    credential_hint: []const u8 = "",
};

pub const PoolFailoverRule = struct {
    scope_kind: PoolScopeKind,
    scope_key: []const u8,
    priority: i32 = 0,
    provider: []const u8,
    model: []const u8,
    effort: PoolEffort,
    batch: []const u8 = "",
};

pub const PoolSafetyCap = struct {
    max_effort: PoolEffort = .xhigh,
    allow_provider_escalation: bool = false,
    allow_cross_tier_model_escalation: bool = false,
};

pub const PoolResult = struct {
    slots: []const PoolSlot = &.{},
    rules: []const PoolFailoverRule = &.{},
    safety_cap: PoolSafetyCap = .{},
    imported: u32 = 0,
    message: []const u8 = "",
};

pub const ProviderCustomParams = struct {
    session: []const u8,
    name: []const u8,
    url: []const u8 = "",
    /// Empty for a local server.
    key: []const u8 = "",
    /// Model ids, comma separated.
    models: []const u8 = "",
    /// True removes the provider.
    remove: bool = false,
    /// With no session, the project whose host answers.
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const ProviderModelsParams = struct {
    session: []const u8,
    provider: []const u8,
    /// With no session, the project whose host answers.
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const ProviderModelsResult = struct {
    /// The provider's list; on a failure its published models (or none).
    models: []const ModelInfo = &.{},
    /// Why no list came; empty when one came.
    message: []const u8 = "",
};

pub const ProvidersListParams = struct {
    session: []const u8,
    /// With no session, the project whose host answers.
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const GrammarProgressState = enum { running, installed, failed };

/// One grammar of an install: `note` says why it failed.
pub const GrammarProgressData = struct {
    id: []const u8,
    state: GrammarProgressState,
    note: ?[]const u8 = null,
};

pub const GrammarFailure = struct {
    id: []const u8,
    note: []const u8 = "",
};

/// The end of an install.
pub const GrammarsInstalledData = struct {
    installed: []const []const u8 = &.{},
    failed: []const GrammarFailure = &.{},
};

/// The values of `keys` (all when empty); `scope` reads only that layer.
pub const SettingsReadParams = struct {
    session: []const u8,
    /// With no session, the project whose launch settings the composer shows.
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    scope: ?SettingLayer = null,
    keys: []const []const u8 = &.{},
};

pub const SettingsReadResult = struct {
    settings: []const SettingValue = &.{},
};

/// `values` (an object of keys) or `key` and `value`.
pub const SettingsWriteParams = struct {
    session: []const u8,
    /// With no session, the project whose launch settings change.
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    scope: WriteScope,
    key: ?[]const u8 = null,
    value: ?Value = null,
    values: ?Value = null,
    client_request_id: ?[]const u8 = null,
};

pub const SettingType = enum { string, integer, number, boolean, array, object };
pub const SettingLayer = enum { default, global, project_shared, project, session };

/// A key the server knows: its JSON type, the layers that may set it and its default.
pub const SettingSchema = struct {
    key: []const u8,
    type: SettingType,
    scopes: []const SettingLayer = &.{},
    default: Value = .null,
};

pub const SettingsSchemaResult = struct {
    settings: []const SettingSchema = &.{},
};

pub const SettingsWriteResult = struct {
    rev: i64,
    seq: i64,
};

pub const HighlightSpan = [3]u32;

pub const VcsKind = enum(u8) { git, jj };

pub const VcsChange = struct {
    path: []const u8 = "",
    status: []const u8 = "",
};

pub const VcsStatusResult = struct {
    kind: VcsKind = .git,
    branch: []const u8 = "",
    changes: []const VcsChange = &.{},
};

pub const VcsFileStatus = enum(u8) { added, modified, deleted, renamed };

pub const VcsDiffFile = struct {
    path: []const u8,
    old_path: ?[]const u8 = null,
    status: VcsFileStatus = .modified,
    is_test: bool = false,
    added: i64 = 0,
    deleted: i64 = 0,
    spans: []const HighlightSpan = &.{},
};

pub const VcsDiffParams = struct {
    session: []const u8,
    path: ?[]const u8 = null,
    against: ?[]const u8 = null,
    /// Optional subagent run id: diff that subagent's worktree against its base (or `against`).
    subagent: ?[]const u8 = null,
    /// Return only per-file line counts without patch bodies or syntax highlights.
    stats_only: bool = false,
};

pub const VcsDiffOmitted = struct {
    path: []const u8,
    old_path: ?[]const u8 = null,
    added: i64 = 0,
    removed: i64 = 0,
    binary: bool = false,
    is_test: bool = false,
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
};

/// 1-based inclusive line range for bounded text excerpts (`fs/read`).
pub const LineRange = struct {
    start: i64,
    end: i64,
    /// Optional byte cap per line (0: no per-line cap).
    max_line_bytes: i64 = 0,
};

pub const FsReadParams = struct {
    session: []const u8,
    /// Optional subagent run id: read relative to that subagent's worktree.
    subagent: ?[]const u8 = null,
    path: []const u8,
    range: ?struct { offset: i64, length: i64 } = null,
    line_range: ?LineRange = null,
};

pub const FsReadResult = struct {
    text: ?[]const u8 = null,
    base64: ?[]const u8 = null,
    size: i64,
    first_line: ?i64 = null,
    last_line: ?i64 = null,
    total_lines: ?i64 = null,
    truncated: bool = false,
    /// The tree-sitter code spans of `text`; empty: no grammar.
    spans: []const HighlightSpan = &.{},
};

pub const XSessionTrashParams = struct {
    session: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    force: bool = false,
};

pub const XSessionTrashResult = struct {
    trashed: bool,
    trash_path: []const u8 = "",
    ended: bool = false,
    held: bool = false,
    held_outside: bool = false,
    lock: ?SessionLockState = null,
};

pub const XSessionUntrashParams = struct {
    session: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XSessionReloadParams = struct {
    session: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    force: bool = false,
};

pub const XSessionReloadResult = struct {
    session: []const u8,
    reloaded: bool,
    was_running: bool,
};
pub const XSessionUntrashResult = struct {
    restored: bool,
};

pub const XOpenSessionsOp = enum(u8) { get, set };

pub const XOpenSessionEntry = struct {
    session: []const u8,
    project: []const u8 = "",
    root: []const u8 = "",
    active: bool = false,
};

pub const XOpenSessionsParams = struct {
    op: XOpenSessionsOp = .get,
    sessions: []const XOpenSessionEntry = &.{},
};

pub const XOpenSessionsResult = struct {
    sessions: []const XOpenSessionEntry = &.{},
};

pub const SubagentsStartParams = struct {
    session: []const u8,
    task: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
    model: ?[]const u8 = null,
};

/// `subagents/set_model`: the user's pick for a subagent; at least one of `model` and `thinking`.
pub const SubagentsSetModelParams = struct {
    session: []const u8,
    /// `provider/id`.
    model: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
};

/// Open params of experimental methods (`x-ymir/continuation`, `x-ymir/payload`).
pub const XParams = struct {
    session: []const u8,
    value: ?Value = null,
};

/// Open result of experimental methods (`x-ymir/continuation`, `x-ymir/payload`).
pub const XResult = struct {
    value: Value = .null,
};

pub const XHostSummaryParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XCacheKind = enum(u8) { trash, worktree, cache };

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
};

pub const XHostSummaryResult = struct {
    active_subagents: []const SubagentInfo = &.{},
    cleanup_subagents: []const SubagentInfo = &.{},
    dirty_worktrees: []const XDirtyWorktree = &.{},
    caches: []const XCacheSummary = &.{},
    reclaimable_bytes: i64 = 0,
};

pub const XHostShutdownParams = struct {
    close_clients: bool = false,
};

pub const XHostShutdownResult = struct {
    ok: bool = false,
};

pub const XHostClosingParams = struct {
    close_clients: bool = false,
};

pub const XSubagentCleanupAction = enum(u8) { plan, keep, retry, discard };

pub const XSubagentCleanupParams = struct {
    action: XSubagentCleanupAction,
    runs: []const []const u8 = &.{},
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

/// Settings > Subagents: runs at once over every tree and in one main session's tree.
/// `missing`: write only where a project has no limits yet.
pub const XSubagentLimitsParams = struct {
    global: u32,
    session: u32,
    missing: bool = false,
};

pub const XSubagentCleanupPlanItem = struct {
    run_id: []const u8,
    path: []const u8,
    branch: []const u8 = "",
};

pub const XSubagentCleanupResult = struct {
    ended: []const []const u8 = &.{},
    failed: []const u8 = "",
    plan: []const XSubagentCleanupPlanItem = &.{},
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
    value: ?Value = null,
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
    args: ?Value = null,
    model: []const u8 = "",
    effort: ?SubagentEffort = null,
    context: []const WorkflowContextRef = &.{},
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
};

pub const WorkflowControlResult = struct {
    run_id: []const u8,
    action: WorkflowControlAction,
    /// The pause takes effect at the end of the turn, or a hold keeps the resumed run.
    held: bool = false,
};
/// The workflow methods. They are not tags of `Method`: a consumer that switches over each
/// `Method` does not know them.
pub const WorkflowMethod = enum {
    @"workflow/catalog",
    @"workflow/get",
    @"workflow/validate",
    @"workflow/save",
    @"workflow/start",
    @"workflow/control",
};

pub fn WorkflowParams(comptime method: WorkflowMethod) type {
    return switch (method) {
        .@"workflow/catalog" => WorkflowCatalogParams,
        .@"workflow/get" => WorkflowGetParams,
        .@"workflow/validate" => WorkflowValidateParams,
        .@"workflow/save" => WorkflowSaveParams,
        .@"workflow/start" => WorkflowStartParams,
        .@"workflow/control" => WorkflowControlParams,
    };
}

pub fn WorkflowResult(comptime method: WorkflowMethod) type {
    return switch (method) {
        .@"workflow/catalog" => WorkflowCatalogResult,
        .@"workflow/get" => WorkflowGetResult,
        .@"workflow/validate" => WorkflowValidateResult,
        .@"workflow/save" => WorkflowSaveResult,
        .@"workflow/start" => WorkflowStartResult,
        .@"workflow/control" => WorkflowControlResult,
    };
}

/// Writes the JSON-RPC request of one workflow method, with no line end.
pub fn write_workflow_request(
    w: *std.Io.Writer,
    comptime method: WorkflowMethod,
    id: i64,
    params: WorkflowParams(method),
) std.Io.Writer.Error!void {
    try std.json.Stringify.value(.{
        .jsonrpc = "2.0",
        .id = id,
        .method = @tagName(method),
        .params = params,
    }, .{ .emit_null_optional_fields = false }, w);
}

/// Decodes the `result` member of a reply; strings can point into `result`.
pub fn read_workflow_result(
    arena: std.mem.Allocator,
    comptime method: WorkflowMethod,
    result: []const u8,
) std.json.ParseError(std.json.Scanner)!WorkflowResult(method) {
    return std.json.parseFromSliceLeaky(WorkflowResult(method), arena, result, .{
        .ignore_unknown_fields = true,
    });
}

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
};

pub const XWorktreeListResult = struct {
    worktrees: []const XWorktreeEntry = &.{},
};

pub const XWorktreeBranchesParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

pub const XWorktreeBranchEntry = struct {
    name: []const u8,
    remote: bool = false,
    current: bool = false,
};

pub const XWorktreeBranchesResult = struct {
    current: []const u8 = "",
    branches: []const XWorktreeBranchEntry = &.{},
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
};
/// `x-ymir/git/panel`: the repository of the session's working folder.
pub const XGitPanelParams = struct { session: []const u8 };

pub const XGitPaused = enum { none, merge, rebase, cherry_pick, revert };

pub const XGitFile = struct {
    path: []const u8 = "",
    /// The old path of a rename.
    from: []const u8 = "",
    status: VcsFileStatus = .modified,
    added: u32 = 0,
    removed: u32 = 0,
    staged: bool = false,
    working: bool = false,
    conflicted: bool = false,
};

pub const XGitBranch = struct {
    name: []const u8 = "",
    remote: bool = false,
    current: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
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

pub const PluginCommandParams = struct {
    session: []const u8,
    plugin: []const u8,
    command: []const u8,
};

pub const PluginCommandResult = struct { value: Value };

/// `x-ymir/plugin/inspect`; with no session, the project whose host answers.
pub const PluginsParams = struct {
    session: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
};

/// The user's plugin controls of `ymir-server plugin`.
pub const PluginAction = enum { install, trust, enable, disable };

/// Where a trust, enable or disable holds: the project's working tree, or every working tree.
pub const PluginScope = enum { project, global };

pub const PluginSetParams = struct {
    session: []const u8,
    action: PluginAction,
    /// The package folder (an absolute path) for `install`, else the plugin id.
    plugin: []const u8,
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    scope: PluginScope = .project,
};

pub const PluginRuntime = enum { lua, native };
pub const PluginRoles = enum { client, server, both };

/// An installed plugin: its consent and state, never its configuration.
pub const PluginInfo = struct {
    id: []const u8,
    version: []const u8 = "",
    runtime: ?PluginRuntime = null,
    roles: ?PluginRoles = null,
    trusted: bool = false,
    enabled: bool = false,
    active: bool = false,
    @"error": []const u8 = "",
};

/// The reply of `x-ymir/plugin/inspect` and `x-ymir/plugin/set`: the installed plugins.
pub const PluginsResult = struct {
    value: struct { plugins: []const PluginInfo = &.{} },
};

/// The records a usage summary reads: all projects, one project, or one session.
pub const UsageScope = enum { global, project, session };

/// The time window of a usage summary. The wire names start with a digit.
pub const UsageWindow = enum {
    h24,
    d7,
    d30,
    d90,
    all,

    pub fn wire_name(window: UsageWindow) []const u8 {
        return switch (window) {
            .h24 => "24h",
            .d7 => "7d",
            .d30 => "30d",
            .d90 => "90d",
            .all => "all",
        };
    }

    /// The window of a wire name, or null for an unknown name.
    pub fn of_wire_name(name: []const u8) ?UsageWindow {
        const NAMES = std.StaticStringMap(UsageWindow).initComptime(.{
            .{ "24h", .h24 },
            .{ "7d", .d7 },
            .{ "30d", .d30 },
            .{ "90d", .d90 },
            .{ "all", .all },
        });
        return NAMES.get(name);
    }

    pub fn jsonStringify(window: UsageWindow, jws: anytype) !void {
        try jws.write(window.wire_name());
    }
};

/// The key of the breakdown rows of a usage summary.
pub const UsageGroupBy = enum { model, day, hour, project, session, provider };
pub const UsageResolution = enum { day, hour };

/// The params of `x-ymir/usage.summary`. `session` routes the call to a live runner.
pub const XUsageSummaryParams = struct {
    session: []const u8,
    scope: UsageScope = .global,
    project_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    include_subagents: bool = true,
    window: UsageWindow = .d30,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    group_by: UsageGroupBy = .model,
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

/// Costs in US dollars.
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

/// One provider on one local day.
pub const XUsageDailyPoint = struct {
    day_ymd: []const u8 = "",
    provider: []const u8 = "",
    total_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cache_savings_usd: f64 = 0,
    records: u64 = 0,
};

/// One provider on one local hour (`YYYY-MM-DDTHH:00`).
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

/// The reply of `x-ymir/usage.summary`.
pub const XUsageSummaryResult = struct {
    totals: XUsageTokenTotals = .{},
    cost: XUsageCostTotals = .{},
    resolution: UsageResolution = .day,
    daily: []const XUsageDailyPoint = &.{},
    hourly: []const XUsageHourlyPoint = &.{},
    rows: []const XUsageBreakdownRow = &.{},
    providers: []const []const u8 = &.{},
    unlisted_models: []const []const u8 = &.{},
    limits: []const XUsageLimit = &.{},
};

pub const XPriceOverrideAction = enum { list, set, delete };

/// The params of `x-ymir/usage.price_override`. Rates are US dollars per million tokens.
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

/// One manual price. `snapshot` holds the rates as JSON (`{"rates":{...}}`).
pub const XPriceOverrideRow = struct {
    provider: []const u8 = "",
    model: []const u8 = "",
    currency: []const u8 = "",
    unit: []const u8 = "",
    fetched_at: i64 = 0,
    snapshot: Value = .null,
};

/// The reply of `x-ymir/usage.price_override`.
pub const XUsagePriceOverrideResult = struct {
    action: XPriceOverrideAction = .list,
    overrides: []const XPriceOverrideRow = &.{},
    deleted: bool = false,
};

/// The params of `x-ymir/usage.price_refresh`.
pub const XUsagePriceRefreshParams = struct {
    session: []const u8,
    force: bool = false,
};

pub const XPriceSourceRefresh = struct {
    source_url: []const u8 = "",
    rows_written: u32 = 0,
    failure: ?[]const u8 = null,
};

/// The reply of `x-ymir/usage.price_refresh`.
pub const XUsagePriceRefreshResult = struct {
    skipped: bool = false,
    any_ok: bool = false,
    primary: ?XPriceSourceRefresh = null,
    secondary: ?XPriceSourceRefresh = null,
};

/// The params type of a method.
pub fn Params(comptime method: Method) type {
    return switch (method) {
        .initialize => InitializeParams,
        .@"project/sessions" => ProjectSessionsParams,
        .@"x-ymir/sessions/find" => SessionsFindParams,
        .@"session/create" => SessionCreateParams,
        .@"session/close" => SessionCloseParams,
        .@"session/fork" => ForkParams,
        .@"session/update" => SessionUpdateParams,
        .@"session/subscribe" => SubscribeParams,
        .@"session/policy_log" => PolicyLogParams,
        .@"session/unsubscribe",
        .@"session/stats",
        .@"session/read",
        .@"commands/list",
        .@"subagents/list",
        .@"subagents/pause",
        .@"subagents/resume",
        .@"subagents/cancel",
        .@"subagents/discard",
        .@"settings/schema",
        => SessionParams,
        .@"session/export" => SessionExportParams,
        .@"session/items" => ItemsParams,
        .@"files/history" => FilesHistoryParams,
        .@"files/undo" => FilesUndoParams,
        .@"subagents/start" => SubagentsStartParams,
        .@"subagents/set_model" => SubagentsSetModelParams,
        .@"x-ymir/continuation", .@"x-ymir/payload" => XParams,
        .@"model/list" => ModelListParams,
        .@"turn/start" => TurnStartParams,
        .@"turn/interrupt" => TurnInterruptParams,
        .@"queue/list" => SessionParams,
        .@"queue/cancel" => QueueCancelParams,
        .@"queue/update" => QueueUpdateParams,
        .@"queue/clear" => MutateParams,
        .@"context/compact" => CompactParams,
        .@"command/exec" => CommandExecParams,
        .@"command/interrupt" => CommandInterruptParams,
        .@"request/respond" => RespondParams,
        .@"skills/set" => SkillsSetParams,
        .@"settings/read" => SettingsReadParams,
        .@"settings/write" => SettingsWriteParams,
        .@"vcs/status" => SessionParams,
        .@"vcs/diff" => VcsDiffParams,
        .@"fs/read" => FsReadParams,
        .@"x-ymir/files/find" => FilesFindParams,
        .@"x-ymir/symbols/find" => SymbolsFindParams,
        .@"x-ymir/fs/exists" => FsExistsParams,
        .@"x-ymir/plugin/command" => PluginCommandParams,
        .@"x-ymir/plugin/inspect" => PluginsParams,
        .@"x-ymir/plugin/set" => PluginSetParams,
        .@"x-ymir/grammars/status" => SessionParams,
        .@"x-ymir/grammars/install" => GrammarsInstallParams,
        .@"x-ymir/usage" => SessionParams,
        .@"x-ymir/providers/list" => ProvidersListParams,
        .@"x-ymir/providers/key" => ProviderKeyParams,
        .@"x-ymir/providers/signin" => ProviderSigninParams,
        .@"x-ymir/providers/custom" => ProviderCustomParams,
        .@"x-ymir/providers/models" => ProviderModelsParams,
        .@"x-ymir/providers/pool" => PoolParams,
        .@"plan/read" => PlanReadParams,
        .@"inbox/list" => SessionParams,
        .@"x-ymir/backlog/list" => XBacklogListParams,
        .@"x-ymir/session/trash" => XSessionTrashParams,
        .@"x-ymir/session/untrash" => XSessionUntrashParams,
        .@"x-ymir/session/reload" => XSessionReloadParams,
        .@"x-ymir/session/profile" => XSessionProfileParams,
        .@"x-ymir/sessions/open" => XOpenSessionsParams,
        .@"x-ymir/host/summary" => XHostSummaryParams,
        .@"x-ymir/host/shutdown" => XHostShutdownParams,
        .@"x-ymir/subagents/cleanup" => XSubagentCleanupParams,
        .@"x-ymir/subagents/limits" => XSubagentLimitsParams,
        .@"x-ymir/worktree/create" => XWorktreeCreateParams,
        .@"x-ymir/worktree/list" => XWorktreeListParams,
        .@"x-ymir/worktree/branches" => XWorktreeBranchesParams,
        .@"x-ymir/worktree/remove" => XWorktreeRemoveParams,
        .@"x-ymir/worktree/merge" => XWorktreeMergeParams,
        .@"x-ymir/git/panel" => XGitPanelParams,
        .@"x-ymir/git/action" => XGitActionParams,
        .@"x-ymir/usage.summary" => XUsageSummaryParams,
        .@"x-ymir/usage.price_override" => XUsagePriceOverrideParams,
        .@"x-ymir/usage.price_refresh" => XUsagePriceRefreshParams,
    };
}

/// The result type of a method.
pub fn Result(comptime method: Method) type {
    return switch (method) {
        .initialize => InitializeResult,
        .@"project/sessions", .@"x-ymir/sessions/find" => ProjectSessionsResult,
        .@"session/create", .@"session/fork", .@"subagents/start" => SessionResult,
        .@"session/close" => SessionCloseResult,
        .@"session/update" => SessionUpdateResult,
        .@"session/subscribe" => SubscribeResult,
        .@"session/policy_log" => PolicyLogResult,
        .@"session/unsubscribe",
        .@"subagents/pause",
        .@"subagents/resume",
        .@"subagents/cancel",
        .@"subagents/discard",
        .@"subagents/set_model",
        => Empty,
        .@"subagents/list" => SubagentsListResult,
        .@"plan/read" => PlanReadResult,
        .@"inbox/list" => InboxResult,
        .@"x-ymir/backlog/list" => XBacklogListResult,
        .@"session/stats" => SessionStats,
        .@"session/read" => SessionReadResult,
        .@"session/export" => SessionExportResult,
        .@"session/items" => ItemsResult,
        .@"files/history" => FilesHistoryResult,
        .@"files/undo" => FilesUndoResult,
        .@"turn/start" => TurnStartResult,
        .@"turn/interrupt", .@"command/interrupt", .@"request/respond" => SeqResult,
        .@"skills/set" => SeqResult,
        .@"queue/list" => QueueResult,
        .@"queue/cancel" => QueueCancelResult,
        .@"queue/update" => QueueUpdateResult,
        .@"queue/clear" => QueueClearResult,
        .@"command/exec", .@"context/compact" => ItemResult,
        .@"commands/list" => CommandsListResult,
        .@"model/list" => ModelListResult,
        .@"settings/read" => SettingsReadResult,
        .@"settings/write" => SettingsWriteResult,
        .@"settings/schema" => SettingsSchemaResult,
        .@"vcs/status" => VcsStatusResult,
        .@"vcs/diff" => VcsDiffResult,
        .@"fs/read" => FsReadResult,
        .@"x-ymir/files/find" => FilesFindResult,
        .@"x-ymir/symbols/find" => SymbolsFindResult,
        .@"x-ymir/fs/exists" => FsExistsResult,
        .@"x-ymir/plugin/command" => PluginCommandResult,
        .@"x-ymir/plugin/inspect", .@"x-ymir/plugin/set" => PluginsResult,
        .@"x-ymir/grammars/status" => GrammarsStatusResult,
        .@"x-ymir/grammars/install" => GrammarsInstallResult,
        .@"x-ymir/providers/list",
        .@"x-ymir/providers/key",
        .@"x-ymir/providers/custom",
        => ProvidersResult,
        .@"x-ymir/providers/models" => ProviderModelsResult,
        .@"x-ymir/providers/pool" => PoolResult,
        .@"x-ymir/providers/signin" => ProviderSigninResult,
        .@"x-ymir/usage" => struct { value: Value },
        .@"x-ymir/continuation", .@"x-ymir/payload" => XResult,
        .@"x-ymir/session/trash" => XSessionTrashResult,
        .@"x-ymir/session/untrash" => XSessionUntrashResult,
        .@"x-ymir/session/reload" => XSessionReloadResult,
        .@"x-ymir/session/profile" => XSessionProfileResult,
        .@"x-ymir/sessions/open" => XOpenSessionsResult,
        .@"x-ymir/host/summary" => XHostSummaryResult,
        .@"x-ymir/host/shutdown" => XHostShutdownResult,
        .@"x-ymir/subagents/cleanup" => XSubagentCleanupResult,
        .@"x-ymir/subagents/limits" => Empty,
        .@"x-ymir/worktree/create" => XWorktreeCreateResult,
        .@"x-ymir/worktree/list" => XWorktreeListResult,
        .@"x-ymir/worktree/branches" => XWorktreeBranchesResult,
        .@"x-ymir/worktree/remove" => XWorktreeRemoveResult,
        .@"x-ymir/worktree/merge" => XWorktreeMergeResult,
        .@"x-ymir/git/panel" => XGitPanelResult,
        .@"x-ymir/git/action" => XGitActionResult,
        .@"x-ymir/usage.summary" => XUsageSummaryResult,
        .@"x-ymir/usage.price_override" => XUsagePriceOverrideResult,
        .@"x-ymir/usage.price_refresh" => XUsagePriceRefreshResult,
    };
}

// Events

/// The params of the `event` notification, with its data as JSON. `seq` is set on durable
/// events only.
pub const Event = struct {
    seq: ?i64 = null,
    session: []const u8,
    turn: ?[]const u8 = null,
    item: ?[]const u8 = null,
    type: EventType,
    author: ?Author = null,
    at: []const u8 = "",
    data: Value = .null,
};

pub const TurnCompletedData = struct {
    status: TurnStatus,
    usage: Usage = .{},
};

pub const ItemDeltaData = struct {
    item: []const u8,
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
    @"x-ymir/lua_display": ?Value = null,
    /// New code spans of the item's fields (`x-ymir/highlight` of an item).
    @"x-ymir/highlight": Value = .null,
};

pub const RequestResolvedData = struct {
    request: []const u8,
    decision: Value = .null,
};

pub const ResyncData = struct {
    reason: []const u8 = "",
    last_seq: i64,
};

pub const RetryStatus = struct {
    attempt: u32 = 0,
    max: u32 = 0,
    delay_ms: u64 = 0,
    @"x-ymir/error": ?[]const u8 = null,
    @"x-ymir/cause": ?[]const u8 = null,
};

pub const StatusUpdatedData = struct {
    busy: bool,
    retry: ?RetryStatus = null,
    @"x-ymir/exit": ?struct { code: ?i64 = null, signal: ?i64 = null } = null,
    @"x-ymir/running": ?bool = null,
    @"x-ymir/status_key": ?[]const u8 = null,
    @"x-ymir/editor_text": ?[]const u8 = null,
    widgets: ?Value = null,
    title: ?[]const u8 = null,
    status_line: ?[]const u8 = null,
    @"x-ymir/level": ?NoticeLevel = null,
};

pub const StatsUpdatedData = struct {
    context_tokens: ?i64 = null,
    context_window: i64 = 0,
    cost: ?f64 = null,
    tree_cost: ?TreeCost = null,
};

pub const SettingsUpdatedData = struct {
    scope: WriteScope,
    key: []const u8,
    value: Value = .null,
    rev: i64 = 0,
    stored: bool = false,
};

/// `subagent.updated`: a subagent session of this session and its run state.
pub const MailEntry = struct {
    id: []const u8 = "",
    from: []const u8 = "",
    text: []const u8 = "",
    at: []const u8 = "",
};

/// `inbox/list`: the mail that waits for the user, oldest first; `items` can hold fewer.
pub const InboxResult = struct {
    count: i64 = 0,
    items: []const MailEntry = &.{},
};

pub const InboxUpdatedData = struct {
    count: i64 = 0,
    items: []const MailEntry = &.{},
};

pub const SubagentUpdatedData = SubagentInfo;

/// Compact plan progress carried on `SubagentInfo.plan_summary`.
pub const SubagentPlanSummary = struct {
    id: i64,
    title: []const u8 = "",
    state: []const u8 = "",
    step_title: []const u8 = "",
    step_state: []const u8 = "",
    steps_total: i64 = 0,
    steps_done: i64 = 0,
};

/// Thinking/effort level of a subagent run on the wire.
pub const SubagentEffort = enum { adaptive, off, low, medium, high, xhigh };

/// The workflow progress of a workflow run on `SubagentInfo.workflow`.
pub const SubagentWorkflow = struct {
    name: []const u8 = "",
    step: u32 = 0,
    verb: []const u8 = "",
    state: []const u8 = "",
    reason: []const u8 = "",
    graph: ?WorkflowGraphSnapshot = null,
};

/// One subagent of `subagents/list`, `subagent.updated`, or a snapshot: its session (the run id)
/// and its run state plus optional S8 subagent metadata, hierarchy, diff counts, timing and plan.
pub const SubagentInfo = struct {
    session: []const u8,
    state: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
    model: []const u8 = "",
    effort: ?SubagentEffort = null,
    /// The run's own usage; null: the host sent none.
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
};

/// `subagents/list`: subagents whose tree has the session at its root. An empty list is left out.
pub const SubagentsListResult = struct {
    subagents: []const SubagentInfo = &.{},
};

/// Closed set of plan lifecycle states returned by `plan/read`.
pub const PlanState = enum(u8) { open, done, dropped };

/// Closed set of plan step states returned by `plan/read`.
pub const PlanStepState = enum(u8) { todo, active, done, skipped, blocked };

/// `plan/read`: `project` (an id) or `root` (an absolute folder) names the project.
pub const PlanReadParams = struct {
    project: ?[]const u8 = null,
    root: ?[]const u8 = null,
    plan: ?i64 = null,
};

/// One step of a plan returned by `plan/read`.
pub const PlanStep = struct {
    step: i64,
    title: []const u8,
    state: PlanStepState = .todo,
    subagent: ?[]const u8 = null,
};

/// One plan returned by `plan/read`.
pub const Plan = struct {
    id: i64,
    title: []const u8,
    state: PlanState = .open,
    steps: []const PlanStep = &.{},
};

/// `plan/read`: the matching plans for the project, newest updated first.
pub const PlanReadResult = struct {
    plans: []const Plan = &.{},
};

/// Closed set of backlog/request kinds returned by `x-ymir/backlog/list`.
pub const BacklogKind = enum { question, task, request, said, constraint };

/// Closed set of backlog/request lifecycle states returned by `x-ymir/backlog/list`.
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

/// Filter parameter for `x-ymir/backlog/list`.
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

/// Who set a backlog answer.
pub const BacklogAnswerBy = enum { user, fold };

/// One backlog/request item of the project.
pub const BacklogItem = struct {
    id: i64,
    kind: BacklogKind,
    text: []const u8,
    state: BacklogState,
    answer: []const u8 = "",
    answer_ref: []const u8 = "",
    answer_by: ?BacklogAnswerBy = null,
    need: []const u8 = "",
    done_ref: []const u8 = "",
    source: []const u8 = "",
    run: []const u8 = "",
    rank: i64 = 0,
    session: []const u8 = "",
    decision: []const u8 = "",
    created: i64 = 0,
    updated: i64 = 0,
};

/// `x-ymir/backlog/list`: list backlog/request rows for the session's project.
pub const XBacklogListParams = struct {
    session: []const u8,
    state: ?BacklogFilter = null,
    id: ?i64 = null,
    limit: ?i64 = null,
};

/// `x-ymir/backlog/list` reply.
pub const XBacklogListResult = struct {
    items: []const BacklogItem = &.{},
};

pub const SessionUpdatedData = struct {
    title: ?[]const u8 = null,
    status: ?SessionStatus = null,
};

// Item data, one type per kind (the ones the timeline shows).

/// `user_message` and `reasoning`.
pub const TextData = struct {
    text: []const u8 = "",
};

/// `user_message`.
pub const UserMessageData = struct {
    text: []const u8 = "",
    images: ?[]const Image = null,
    /// The end of the user's own bytes before a suffix the backend adds.
    @"x-ymir/mention-original-bytes": ?u64 = null,
    /// The agent's own message in the user role (a notice, held mail): not a prompt.
    @"x-ymir/notice": bool = false,
};

pub const AgentMessageData = struct {
    text: []const u8 = "",
    /// The request failed after this text (status failed).
    @"x-ymir/error": []const u8 = "",
    /// The code spans of `text`: its fenced code blocks.
    @"x-ymir/highlight": Value = .null,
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
    tool: []const u8 = "",
    args: Value = .null,
    output: []const u8 = "",
    @"error": ?[]const u8 = null,
    /// The item of the tool that runs this one.
    parent: ?[]const u8 = null,
    /// The model asked for the call and it has not started.
    @"x-ymir/pending": bool = false,
    /// The agent's id of the call; a script's call is `<parent call id>/<n>`.
    @"x-ymir/call_id": []const u8 = "",
    /// The agent gave the call no id.
    @"x-ymir/no_id": bool = false,
    @"x-ymir/message": bool = false,
    /// The calls a script ran.
    @"x-ymir/nested": ?Value = null,
    /// Tool details: a write or edit has its unified `patch`; a script has `nestedCalls`.
    result: Value = .null,
    /// The code spans of `args.code`, `output`, `result.patch` and each retained record.
    @"x-ymir/highlight": Value = .null,
    /// Wall-clock milliseconds when the call started (0: unknown).
    started_ms: i64 = 0,
    /// Wall-clock milliseconds when the call ended (0: running or unknown).
    ended_ms: i64 = 0,
    /// Elapsed milliseconds (`ended_ms - started_ms`); null while running or unknown.
    duration_ms: ?i64 = null,
    /// Action verb for Ymir's own tools ("Asked", "Waited for", ...); empty: derive from `tool`.
    tool_verb: []const u8 = "",
    /// Executed Lua form of a native codemode call; null when absent.
    executed: ?[]const u8 = null,
    /// A codemode call's display of its script; null when absent.
    @"x-ymir/lua_display": ?Value = null,
};

/// The role of a code span of `x-ymir/highlight`: the server sends its index. The names are
/// the server's names of the roles, in the server's order.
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

pub const CommandData = struct {
    command: []const u8 = "",
    exclude: bool = false,
    output: []const u8 = "",
    exit: ?i64 = null,
};

/// What said a notice (`NoticeData.code`): the codes a client words or places itself.
pub const NoticeCode = enum(u8) {
    /// No code, or one this client does not word.
    other,
    notify,
    retry_ok,
    /// The retries of a model call stopped; the failed answer after it carries the same error.
    retry_exhausted,

    pub fn parse(text: ?[]const u8) NoticeCode {
        return std.meta.stringToEnum(NoticeCode, text orelse return .other) orelse .other;
    }
};

pub const NoticeData = struct {
    level: NoticeLevel = .info,
    text: []const u8 = "",
    /// What said it.
    code: ?[]const u8 = null,
    /// The code's parts; a client words the notice from them.
    @"x-ymir/args": ?Value = null,
    from: ?[]const u8 = null,
    @"x-ymir/error": ?[]const u8 = null,
};

pub const FileChangeData = struct {
    path: []const u8 = "",
    kind: FileChangeKind = .modify,
    diff: []const u8 = "",
};

pub const MailData = struct {
    from: []const u8 = "",
    text: []const u8 = "",
};

/// How a compaction reduced context (`CompactionData.x-ymir/reduction_kind`).
pub const ReductionKind = enum(u8) {
    unknown,
    history_summary,
    tool_results,

    pub fn parse(text: []const u8) ReductionKind {
        return std.meta.stringToEnum(ReductionKind, text) orelse .unknown;
    }
};

pub const CompactionData = struct {
    summary: []const u8 = "",
    /// -1: not measured.
    tokens_before: i64 = -1,
    /// -1: not measured.
    tokens_after: i64 = -1,
    @"x-ymir/reason": []const u8 = "",
    @"x-ymir/reduction_kind": []const u8 = "",
    @"x-ymir/error": []const u8 = "",
    @"x-ymir/aborted": bool = false,
    @"x-ymir/quiet": bool = false,
};

pub const ReferenceData = struct {
    ref: []const u8 = "",
    summary: ?[]const u8 = null,
};

pub const SubagentData = struct {
    session: []const u8 = "",
};

/// `x-ymir/custom`: an agent's own row.
pub const CustomData = struct {
    custom_type: []const u8 = "",
    display: bool = false,
    text: []const u8 = "",
    details: ?Value = null,
};

/// A dialog's answer: the `decision` of `request/respond` and of `request.resolved`.
pub const DialogResult = struct {
    value: Value = .null,
    cancelled: bool = false,
};

pub const RequestData = struct {
    request: Request,
    answer: ?RequestResolvedData = null,
};

test "one-shot session close binding encodes the request and decodes the reply" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const method: Method = .@"session/close";
    try testing.expectEqualStrings("session/close", @tagName(method));
    const encode = std.json.Stringify.Options{ .emit_null_optional_fields = false };
    const plain: Params(method) = .{ .session = "s" };
    const forced: Params(method) = .{ .session = "s", .force = true };
    const plain_text = try std.json.Stringify.valueAlloc(arena, plain, encode);
    try testing.expectEqualStrings("{\"session\":\"s\"}", plain_text);
    const forced_text = try std.json.Stringify.valueAlloc(arena, forced, encode);
    try testing.expectEqualStrings("{\"session\":\"s\",\"force\":true}", forced_text);
    const T = Result(method);
    const closed = try std.json.parseFromSliceLeaky(T, arena, "{\"closed\":true}", .{});
    try testing.expect(closed.closed);
    try testing.expectEqual(null, closed.ended);
    const ended_text = "{\"closed\":true,\"ended\":true}";
    const ended = try std.json.parseFromSliceLeaky(T, arena, ended_text, .{});
    try testing.expectEqual(true, ended.ended);
    try testing.expectError(error.MissingField, std.json.parseFromSliceLeaky(T, arena, "{}", .{}));
}

test "wire: a session ref is a string or an object with an id" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    // The client decodes a result from its JSON value.
    const texts = [_][]const u8{
        "{\"session\":\"s_1\"}",
        "{\"session\":{\"id\":\"s_2\",\"title\":\"\"}}",
        "{\"session\":7}",
    };
    var values: [texts.len]Value = undefined;
    for (texts, &values) |text, *value| {
        value.* = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
    }
    const as_string = try std.json.parseFromValueLeaky(SessionResult, arena, values[0], options);
    try std.testing.expectEqualStrings("s_1", as_string.session.id);
    const as_object = try std.json.parseFromValueLeaky(SessionResult, arena, values[1], options);
    try std.testing.expectEqualStrings("s_2", as_object.session.id);
    const as_number = std.json.parseFromValueLeaky(SessionResult, arena, values[2], options);
    try std.testing.expectError(error.UnexpectedToken, as_number);
}

// no reference test: Zig wire S8 SubagentInfo contract (commit 28b6d01a:docs/wire.md:272)
test "wire: SubagentInfo decodes minimal legacy snapshots and full S8 records" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

    const minimal = try std.json.parseFromSliceLeaky(
        SubagentInfo,
        arena,
        "{\"session\":\"yw_old\",\"state\":\"running\"}",
        options,
    );
    try testing.expectEqualStrings("yw_old", minimal.session);
    try testing.expectEqualStrings("running", minimal.state);
    try testing.expectEqualStrings("", minimal.role);
    try testing.expectEqual(false, minimal.needs_you);
    try testing.expectEqual(false, minimal.diff_ready);
    try testing.expectEqual(null, minimal.plan_summary);
    try testing.expect(!@hasField(SubagentInfo, "net"));

    const full_json =
        \\{"session":"yw_full","state":"running","plan":4,"step":2,"model":"anthropic/claude-opus-5-5",
        \\"usage":{"input":12000,"output":1100,"cost":0.42},"name":"lane-a","task":"Fix sidebar",
        \\"agent":"reviewer","role":"orchestrator","phase":"active","reason":"waiting_lock",
        \\"activity":"thinking","needs_you":true,"paused":false,"held_by":"session",
        \\"held_reason":"session_limit","diff_add":120,"diff_del":14,"diff_files":3,"diff_ready":true,
        \\"parent_id":"yw_parent","of":"yw_target","depth":2,"started_ms":1700000000000,
        \\"ended_ms":1700000060000,"worktree":"/tmp/wt","base":"main","result":"Done","error":"",
        \\"plan_summary":{"id":4,"title":"GUI Parity","state":"open","step_title":"Sidebar",
        \\"step_state":"active","steps_total":5,"steps_done":2},
        \\"net":{"run":"nr_1","name":"review","state":"failed","transition":"build",
        \\"reason":"the check failed"}}
    ;
    const full = try std.json.parseFromSliceLeaky(SubagentInfo, arena, full_json, options);
    try testing.expectEqualStrings("yw_full", full.session);
    try testing.expectEqualStrings("anthropic/claude-opus-5-5", full.model);
    try testing.expectEqualStrings("lane-a", full.name);
    try testing.expectEqualStrings("reviewer", full.agent);
    try testing.expectEqualStrings("orchestrator", full.role);
    try testing.expectEqualStrings("waiting_lock", full.reason);
    try testing.expectEqualStrings("thinking", full.activity);
    try testing.expect(full.needs_you);
    try testing.expect(!full.paused);
    try testing.expectEqualStrings("session", full.held_by);
    try testing.expectEqualStrings("session_limit", full.held_reason);
    try testing.expectEqual(@as(i64, 120), full.diff_add);
    try testing.expectEqual(@as(i64, 14), full.diff_del);
    try testing.expectEqual(@as(i64, 3), full.diff_files);
    try testing.expect(full.diff_ready);
    try testing.expectEqualStrings("yw_parent", full.parent_id);
    try testing.expectEqualStrings("yw_target", full.of);
    try testing.expectEqual(@as(i64, 2), full.depth);
    try testing.expectEqual(@as(i64, 1700000000000), full.started_ms);
    try testing.expectEqual(@as(i64, 1700000060000), full.ended_ms);
    try testing.expectEqualStrings("/tmp/wt", full.worktree);
    try testing.expectEqualStrings("main", full.base);
    try testing.expectEqualStrings("Done", full.result);
    const summary = full.plan_summary orelse return error.MissingSummary;
    try testing.expectEqual(@as(i64, 4), summary.id);
    try testing.expectEqualStrings("GUI Parity", summary.title);
    try testing.expectEqual(@as(i64, 5), summary.steps_total);
    try testing.expectEqual(@as(i64, 2), summary.steps_done);
}

// no reference test: Zig wire client coverage of server/src/wire/protocol.zig methods and fields
test "wire: new S8/S9 method tags encode params and decode results" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const encode: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const decode: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

    const trash_p: Params(.@"x-ymir/session/trash") = .{
        .session = "s_1",
        .root = "/repo",
        .force = true,
    };
    const trash_txt = try std.json.Stringify.valueAlloc(arena, trash_p, encode);
    try testing.expect(std.mem.find(u8, trash_txt, "\"session\":\"s_1\"") != null);
    try testing.expect(std.mem.find(u8, trash_txt, "\"root\":\"/repo\"") != null);
    const trash_r = try std.json.parseFromSliceLeaky(
        Result(.@"x-ymir/session/trash"),
        arena,
        "{\"trashed\":true,\"trash_path\":\"/t/s_1\",\"ended\":true,\"lock\":\"free\"}",
        decode,
    );
    try testing.expect(trash_r.trashed);
    try testing.expectEqualStrings("/t/s_1", trash_r.trash_path);
    try testing.expectEqual(SessionLockState.free, trash_r.lock.?);

    const untrash_r = try std.json.parseFromSliceLeaky(
        Result(.@"x-ymir/session/untrash"),
        arena,
        "{\"restored\":true}",
        decode,
    );
    try testing.expect(untrash_r.restored);

    const open_p: Params(.@"x-ymir/sessions/open") = .{
        .op = .set,
        .sessions = &.{.{ .session = "s_1", .root = "/repo", .active = true }},
    };
    const open_txt = try std.json.Stringify.valueAlloc(arena, open_p, encode);
    try testing.expect(std.mem.find(u8, open_txt, "\"op\":\"set\"") != null);
    const open_r = try std.json.parseFromSliceLeaky(
        Result(.@"x-ymir/sessions/open"),
        arena,
        "{\"sessions\":[{\"session\":\"s_1\",\"root\":\"/repo\",\"active\":true}]}",
        decode,
    );
    try testing.expectEqual(@as(usize, 1), open_r.sessions.len);
    try testing.expect(open_r.sessions[0].active);

    const wstart_p: Params(.@"subagents/start") = .{
        .session = "s_1",
        .task = "audit",
        .plan = 2,
        .step = 1,
        .model = "antigravity/default",
    };
    const wstart_txt = try std.json.Stringify.valueAlloc(arena, wstart_p, encode);
    try testing.expect(std.mem.find(u8, wstart_txt, "\"task\":\"audit\"") != null);
    const wstart_val = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"session\":\"yw_1\"}",
        .{},
    );
    const wstart_r = try std.json.parseFromValueLeaky(
        Result(.@"subagents/start"),
        arena,
        wstart_val,
        decode,
    );
    try testing.expectEqualStrings("yw_1", wstart_r.session.id);

    const pause_p: Params(.@"subagents/pause") = .{ .session = "yw_1" };
    const resume_p: Params(.@"subagents/resume") = .{ .session = "yw_1" };
    const discard_p: Params(.@"subagents/discard") = .{ .session = "yw_1", .root = "/repo" };
    try testing.expectEqualStrings("yw_1", pause_p.session);
    try testing.expectEqualStrings("yw_1", resume_p.session);
    try testing.expectEqualStrings("/repo", discard_p.root.?);
    _ = try std.json.parseFromSliceLeaky(Result(.@"subagents/pause"), arena, "{}", decode);
    _ = try std.json.parseFromSliceLeaky(Result(.@"subagents/resume"), arena, "{}", decode);
    _ = try std.json.parseFromSliceLeaky(Result(.@"subagents/discard"), arena, "{}", decode);

    const cont_r = try std.json.parseFromSliceLeaky(
        Result(.@"x-ymir/continuation"),
        arena,
        "{\"value\":{\"text\":\"hello\"}}",
        decode,
    );
    try testing.expectEqualStrings("hello", cont_r.value.object.get("text").?.string);

    const payload_r = try std.json.parseFromSliceLeaky(
        Result(.@"x-ymir/payload"),
        arena,
        "{\"value\":{\"known\":true,\"ratio\":0.5}}",
        decode,
    );
    try testing.expect(payload_r.value.object.get("known").?.bool);

    const exp_p: Params(.@"session/export") = .{ .session = "s_1", .target = .stream };
    const exp_txt = try std.json.Stringify.valueAlloc(arena, exp_p, encode);
    try testing.expect(std.mem.find(u8, exp_txt, "\"target\":\"stream\"") != null);
    const exp_r = try std.json.parseFromSliceLeaky(
        Result(.@"session/export"),
        arena,
        "{\"text\":\"# Transcript\",\"more\":false}",
        decode,
    );
    try testing.expectEqualStrings("# Transcript", exp_r.text.?);
    try testing.expectEqual(false, exp_r.more.?);

    const fh_r = try std.json.parseFromSliceLeaky(
        Result(.@"files/history"),
        arena,
        "{\"on\":true,\"entries\":[{\"id\":\"1\",\"kind\":\"turn\",\"at\":42," ++
            "\"files\":[{\"path\":\"a.zig\",\"change\":\"M\",\"uncertain\":false}]}]}",
        decode,
    );
    try testing.expect(fh_r.on);
    try testing.expectEqual(FileChange.M, fh_r.entries[0].files[0].change);

    const fu_r = try std.json.parseFromSliceLeaky(
        Result(.@"files/undo"),
        arena,
        "{\"restored\":[\"a.zig\"],\"left\":[],\"text\":\"undone\",\"seq\":7}",
        decode,
    );
    try testing.expectEqual(@as(usize, 1), fu_r.restored.len);
    try testing.expectEqual(@as(i64, 7), fu_r.seq);
}

// no reference test: Zig wire client optional fields on existing structs
test "wire: optional fields on create, fork, stats, request and event payloads decode cleanly" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const encode: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const decode: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

    const create_p: SessionCreateParams = .{ .root = "/repo" };
    const create_txt = try std.json.Stringify.valueAlloc(arena, create_p, encode);
    try testing.expect(std.mem.find(u8, create_txt, "\"root\":\"/repo\"") != null);

    const fork_p: ForkParams = .{
        .session = "s_1",
        .root = "/repo",
        .side = "oracle",
        .seed = .{ .string = "/tmp/seed.json" },
    };
    const fork_txt = try std.json.Stringify.valueAlloc(arena, fork_p, encode);
    try testing.expect(std.mem.find(u8, fork_txt, "\"side\":\"oracle\"") != null);
    try testing.expect(std.mem.find(u8, fork_txt, "\"root\":\"/repo\"") != null);

    const req = try std.json.parseFromSliceLeaky(
        Request,
        arena,
        "{\"request\":\"r_1\",\"session\":\"s_1\",\"kind\":\"confirm\"," ++
            "\"x-ymir/timeout_ms\":30000}",
        decode,
    );
    try testing.expectEqual(@as(?i64, 30_000), req.@"x-ymir/timeout_ms");

    const upd = try std.json.parseFromSliceLeaky(
        ItemUpdatedData,
        arena,
        "{\"item\":\"i_1\",\"x-ymir/lua_display\":{\"lines\":[\"ok\"]}}",
        decode,
    );
    try testing.expect(upd.@"x-ymir/lua_display" != null);

    const st = try std.json.parseFromSliceLeaky(
        StatusUpdatedData,
        arena,
        "{\"busy\":true,\"retry\":{\"attempt\":2,\"max\":5,\"delay_ms\":1500," ++
            "\"x-ymir/error\":\"429\"},\"x-ymir/running\":true," ++
            "\"x-ymir/status_key\":\"retry\",\"x-ymir/editor_text\":\"hi\"," ++
            "\"widgets\":{\"a\":1}}",
        decode,
    );
    try testing.expectEqual(@as(u32, 2), st.retry.?.attempt);
    try testing.expectEqual(@as(u64, 1500), st.retry.?.delay_ms);
    try testing.expectEqualStrings("429", st.retry.?.@"x-ymir/error".?);
    try testing.expectEqual(@as(?bool, true), st.@"x-ymir/running");
    try testing.expectEqualStrings("retry", st.@"x-ymir/status_key".?);
    try testing.expectEqualStrings("hi", st.@"x-ymir/editor_text".?);
    try testing.expect(st.widgets != null);

    const um = try std.json.parseFromSliceLeaky(
        UserMessageData,
        arena,
        "{\"text\":\"hi\",\"images\":[{\"mime_type\":\"image/png\",\"base64\":\"AA==\"}]," ++
            "\"x-ymir/mention-original-bytes\":12}",
        decode,
    );
    try testing.expectEqual(@as(usize, 1), um.images.?.len);
    try testing.expectEqual(@as(?u64, 12), um.@"x-ymir/mention-original-bytes");

    const tc = try std.json.parseFromSliceLeaky(
        ToolCallData,
        arena,
        "{\"tool\":\"codemode\",\"x-ymir/message\":true,\"x-ymir/nested\":[{\"op\":\"read\"}]}",
        decode,
    );
    try testing.expect(tc.@"x-ymir/message");
    try testing.expect(tc.@"x-ymir/nested" != null);

    const notice = try std.json.parseFromSliceLeaky(
        NoticeData,
        arena,
        "{\"level\":\"warning\",\"text\":\"warn\",\"x-ymir/args\":[\"a\"]," ++
            "\"from\":\"host\",\"x-ymir/error\":\"boom\"}",
        decode,
    );
    try testing.expect(notice.@"x-ymir/args" != null);
    try testing.expectEqualStrings("host", notice.from.?);
    try testing.expectEqualStrings("boom", notice.@"x-ymir/error".?);

    const custom = try std.json.parseFromSliceLeaky(
        CustomData,
        arena,
        "{\"custom_type\":\"note\",\"display\":true,\"text\":\"x\",\"details\":{\"k\":1}}",
        decode,
    );
    try testing.expect(custom.details != null);

    const stats = try std.json.parseFromSliceLeaky(
        SessionStats,
        arena,
        "{\"tokens\":100,\"cost\":0.12,\"cost_accounting\":{\"reported\":0.1," ++
            "\"estimated\":0.02,\"known\":2,\"estimates\":1,\"unknown\":0," ++
            "\"input_usd\":0.05,\"output_usd\":0.04,\"cache_read_usd\":0.02," ++
            "\"cache_write_usd\":0.01},\"tree_cost\":{\"main\":0.12," ++
            "\"subagents\":0.3,\"total\":0.42,\"unknown\":1}}",
        decode,
    );
    const ca = stats.cost_accounting.?;
    try testing.expectEqual(@as(i64, 2), ca.known);
    try testing.expectEqual(@as(i64, 1), ca.estimates);
    try testing.expectApproxEqAbs(@as(f64, 0.1), ca.reported, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.01), ca.cache_write_usd, 1e-9);
    const tree = stats.tree_cost.?;
    try testing.expectApproxEqAbs(@as(f64, 0.12), tree.main, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.3), tree.subagents, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.42), tree.total, 1e-9);
    try testing.expectEqual(@as(i64, 1), tree.unknown);

    const legacy_stats = try std.json.parseFromSliceLeaky(
        SessionStats,
        arena,
        "{\"tokens\":10,\"cost\":0}",
        decode,
    );
    try testing.expectEqual(@as(?TreeCost, null), legacy_stats.tree_cost);

    const stats_upd = try std.json.parseFromSliceLeaky(
        StatsUpdatedData,
        arena,
        "{\"context_tokens\":512,\"context_window\":200000,\"cost\":0.42," ++
            "\"tree_cost\":{\"main\":0.12,\"subagents\":0.3,\"total\":0.42}}",
        decode,
    );
    try testing.expectApproxEqAbs(@as(f64, 0.42), stats_upd.cost.?, 1e-9);
    const stats_upd_tree = stats_upd.tree_cost.?;
    try testing.expectApproxEqAbs(@as(f64, 0.12), stats_upd_tree.main, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.3), stats_upd_tree.subagents, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.42), stats_upd_tree.total, 1e-9);
    try testing.expectEqual(@as(i64, 0), stats_upd_tree.unknown);

    const legacy_upd = try std.json.parseFromSliceLeaky(
        StatsUpdatedData,
        arena,
        "{\"context_window\":200000,\"cost\":0.1}",
        decode,
    );
    try testing.expectEqual(@as(?TreeCost, null), legacy_upd.tree_cost);
}
test "wire: worktree lifecycle params and results decode cleanly" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const decode: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const list = try std.json.parseFromSliceLeaky(
        XWorktreeListResult,
        arena,
        "{\"worktrees\":[" ++
            "{\"path\":\"/repo\",\"branch\":\"main\",\"head\":\"abc\",\"is_main\":true}," ++
            "{\"path\":\"/repo-feat\",\"branch\":\"feat\",\"dirty\":true," ++
            "\"ahead\":2,\"behind\":1}]}",
        decode,
    );
    try testing.expectEqual(@as(usize, 2), list.worktrees.len);
    try testing.expect(list.worktrees[0].is_main);
    try testing.expect(!list.worktrees[0].dirty);
    try testing.expectEqualStrings("feat", list.worktrees[1].branch);
    try testing.expect(list.worktrees[1].dirty);
    try testing.expectEqual(@as(i64, 2), list.worktrees[1].ahead);
    try testing.expectEqual(@as(i64, 1), list.worktrees[1].behind);

    const branches = try std.json.parseFromSliceLeaky(
        XWorktreeBranchesResult,
        arena,
        "{\"current\":\"main\",\"branches\":[{\"name\":\"main\",\"current\":true}," ++
            "{\"name\":\"origin/main\",\"remote\":true}]}",
        decode,
    );
    try testing.expectEqualStrings("main", branches.current);
    try testing.expectEqual(@as(usize, 2), branches.branches.len);
    try testing.expect(branches.branches[0].current);
    try testing.expect(branches.branches[1].remote);

    const removed = try std.json.parseFromSliceLeaky(
        XWorktreeRemoveResult,
        arena,
        "{\"removed\":true,\"path\":\"/repo-feat\"}",
        decode,
    );
    try testing.expect(removed.removed);
    try testing.expectEqualStrings("/repo-feat", removed.path);

    const merged = try std.json.parseFromSliceLeaky(
        XWorktreeMergeResult,
        arena,
        "{\"merged\":true,\"branch\":\"feat\",\"target\":\"main\",\"removed\":true}",
        decode,
    );
    try testing.expect(merged.merged);
    try testing.expect(merged.removed);
    try testing.expectEqualStrings("main", merged.target);

    const create_params: Params(.@"x-ymir/worktree/create") = .{
        .branch = "feat/new",
        .base_ref = "origin/main",
        .project = "p_1",
    };
    try testing.expectEqualStrings("origin/main", create_params.base_ref.?);
}

test "wire workflow: each method writes its request and reads its result" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);

    try write_workflow_request(&out.writer, .@"workflow/catalog", 1, .{ .project = "p_1" });
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"workflow/catalog\"," ++
            "\"params\":{\"project\":\"p_1\"}}",
        out.written(),
    );
    const catalog = try read_workflow_result(arena, .@"workflow/catalog",
        \\{"workflows":[{"name":"ship","tier":"project","format":"zon",
        \\"path":".ymir/workflows/ship.zon","inputs":[{"name":"task","required":true}],
        \\"stages_summary":"ask (gate)","later":1},
        \\{"name":"bad","tier":"user","format":"lua","path":"bad.lua","parse_error":"no"}]}
    );
    try testing.expectEqual(.project, catalog.workflows[0].tier);
    try testing.expect(catalog.workflows[0].inputs[0].required);
    try testing.expectEqual(null, catalog.workflows[0].parse_error);
    try testing.expectEqualStrings("no", catalog.workflows[1].parse_error.?);

    out.clearRetainingCapacity();
    try write_workflow_request(&out.writer, .@"workflow/get", 2, .{
        .name = "ship",
        .tier = .bundled,
    });
    try testing.expect(std.mem.find(u8, out.written(), "\"tier\":\"bundled\"") != null);
    const got = try read_workflow_result(arena, .@"workflow/get",
        \\{"name":"ship","tier":"bundled","format":"zon","path":"ship.zon","source":".{}",
        \\"graph":{"entry":"ask","max_revisions":2,
        \\"stages":[{"id":"ask","kind":"gate","options":["yes","no"]}],
        \\"edges":[{"from":"ask","to":"done","label":"ok"}]},"diagnostics":[]}
    );
    try testing.expectEqual(.gate, got.graph.?.stages[0].kind);
    try testing.expectEqual(.ok, got.graph.?.edges[0].label);

    out.clearRetainingCapacity();
    try write_workflow_request(&out.writer, .@"workflow/validate", 3, .{ .source = ".{\n}" });
    try testing.expect(std.mem.find(u8, out.written(), "\"source\":\".{\\n}\"") != null);
    const checked = try read_workflow_result(arena, .@"workflow/validate",
        \\{"ok":false,"diagnostics":[{"line":2,"col":5,"field":"stages","message":"bad"}]}
    );
    try testing.expect(!checked.ok);
    try testing.expectEqual(2, checked.diagnostics[0].line);
    try testing.expectEqualStrings("stages", checked.diagnostics[0].field);

    out.clearRetainingCapacity();
    try write_workflow_request(&out.writer, .@"workflow/save", 4, .{
        .name = "ship",
        .tier = .user,
        .source = ".{}",
    });
    try testing.expect(std.mem.find(u8, out.written(), "\"tier\":\"user\"") != null);
    const saved = try read_workflow_result(arena, .@"workflow/save",
        \\{"saved":true,"path":"~/.ymir/workflows/ship.zon","diagnostics":[]}
    );
    try testing.expect(saved.saved);

    out.clearRetainingCapacity();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"task\":\"x\"}", .{});
    try write_workflow_request(&out.writer, .@"workflow/start", 5, .{
        .session = "s_1",
        .name = "ship",
        .args = args,
        .effort = .high,
        .context = &.{.{ .key = "spec", .path = "docs/spec.md" }},
    });
    for ([_][]const u8{
        "\"args\":{\"task\":\"x\"}",
        "\"effort\":\"high\"",
        "\"path\":\"docs/spec.md\"",
    }) |part| try testing.expect(std.mem.find(u8, out.written(), part) != null);
    const started = try read_workflow_result(arena, .@"workflow/start", "{\"run_id\":\"yw_1\"}");
    try testing.expectEqualStrings("yw_1", started.run_id);

    out.clearRetainingCapacity();
    try write_workflow_request(&out.writer, .@"workflow/control", 6, .{
        .run_id = "yw_1",
        .action = .reject_gate,
        .note = "stop",
    });
    try testing.expect(std.mem.find(u8, out.written(), "\"action\":\"reject_gate\"") != null);
    const controlled = try read_workflow_result(arena, .@"workflow/control",
        \\{"run_id":"yw_1","action":"pause","held":true}
    );
    try testing.expectEqual(.pause, controlled.action);
    try testing.expect(controlled.held);
    const unknown = "{\"run_id\":\"yw_1\",\"action\":\"explode\",\"held\":true}";
    try testing.expectError(
        error.InvalidEnumTag,
        read_workflow_result(arena, .@"workflow/control", unknown),
    );
}

test "wire workflow: a run has its graph beside the old progress fields" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const decode: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const old = try std.json.parseFromSliceLeaky(
        SubagentWorkflow,
        arena,
        "{\"name\":\"ship\",\"step\":2,\"verb\":\"check\",\"state\":\"running\"}",
        decode,
    );
    try testing.expectEqual(2, old.step);
    try testing.expect(old.graph == null);

    const live: SubagentWorkflow = .{ .name = "ship", .graph = .{
        .run_id = "yw_1",
        .workflow_name = "ship",
        .state = .sleeping,
        .active_stage = "ask",
        .iteration = 1,
        .max_revisions = 3,
        .cost_usd = 0.5,
        .elapsed_ms = 1200,
        .stages = &.{
            .{ .id = "code", .kind = .agent, .state = .done, .role = "code", .run_id = "yw_2" },
            .{ .id = "ask", .kind = .gate, .state = .waiting, .elapsed_ms = 200 },
        },
        .edges = &.{.{ .from = "code", .to = "ask", .label = .ok }},
        .pending_gate = .{ .stage_id = "ask", .question = "Ship?", .options = &.{ "yes", "no" } },
    } };
    const text = try std.json.Stringify.valueAlloc(arena, live, .{});
    const back = try std.json.parseFromSliceLeaky(SubagentWorkflow, arena, text, decode);
    try testing.expectEqualDeep(live, back);
}
