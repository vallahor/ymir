//! The session API's constants and the message types that the server encodes and decodes.
//! Member order is wire order: the codec writes members in declaration order.

const std = @import("std");
const codec = @import("codec.zig");
const methods = @import("methods.zig");
const frame = @import("frame.zig");

pub const Raw = codec.Raw;
pub const Level = methods.Level;

pub const protocol_version: i64 = 1;
/// The most queued prompts of one session.
pub const queue_max: u32 = 64;
pub const message_bytes_max = frame.message_bytes_max;
pub const output_bytes_max = frame.output_bytes_max;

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
    worker,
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
    @"worker.updated",
    @"presence.updated",
    @"status.updated",
    @"stats.updated",
    resync,
    @"x-ymir/pty.output",
    @"x-ymir/oracle",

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
            .@"worker.updated",
            => true,
            .@"item.delta",
            .@"item.updated",
            .@"presence.updated",
            .@"status.updated",
            .@"stats.updated",
            .resync,
            .@"x-ymir/pty.output",
            .@"x-ymir/oracle",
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
};

pub const ParentRef = struct {
    session: []const u8,
    item: []const u8,
};

pub const RunInfo = struct {
    supervisor: []const u8,
    plan: ?i64 = null,
    step: ?i64 = null,
    state: []const u8,
};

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

pub const Image = struct {
    mime_type: []const u8,
    base64: []const u8,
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

pub const AgentMessageData = struct {
    text: []const u8,
    /// The request failed after this text (status failed).
    @"x-ymir/error": []const u8 = "",
    pub const omit_empty = .{"x-ymir/error"};
};

pub const ToolCallData = struct {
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
    pub const omit_empty = .{
        "output",          "result",       "x-ymir/pending", "x-ymir/call_id",
        "x-ymir/no_id",    "x-ymir/message", "x-ymir/nested",
    };
};

pub const QueueEntry = struct {
    id: []const u8,
    author: Author,
    text: []const u8,
    mode: TurnMode,
    at: []const u8,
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
    field: []const u8,
    /// The byte offset in `field` where `text` goes.
    offset: i64,
    text: []const u8,
};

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

pub const ResyncData = struct {
    reason: []const u8,
    last_seq: i64,
};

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

pub const ServerInfo = struct {
    name: []const u8,
    version: []const u8,
    backend: []const u8,
    build: []const u8 = "",
    wire: []const u8 = "",
    pid: i64 = 0,
    started: i64 = 0,
    pub const omit_empty = .{ "build", "wire", "pid", "started" };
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
    pub const omit_empty = .{"ended"};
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
    requests: []const Raw = &.{},
    settings: []const SettingValue = &.{},
    workers: []const Raw = &.{},
    presence: []const Presence = &.{},
    history_cursor: ?[]const u8 = null,
    @"x-ymir/skills": []const SnapshotSkill = &.{},
    pub const omit_empty = .{ "items", "queue", "requests", "settings", "workers", "presence", "x-ymir/skills" };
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
