//! The wire vocabularies and the records the GUI reads. Each enum variant maps to its wire name;
//! an unknown name is a decode error. A member a record does not name is skipped at decode.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A closed wire vocabulary: the enum, its wire names, and serde through those names.
macro_rules! wire_enum {
    ($(#[$meta:meta])* $name:ident { $($variant:ident = $wire:literal),+ $(,)? }) => {
        $(#[$meta])*
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
        pub enum $name {
            $($variant),+
        }

        impl $name {
            /// Every variant, in declaration order.
            pub const ALL: &'static [$name] = &[$($name::$variant),+];

            /// The wire name.
            pub const fn as_str(self) -> &'static str {
                match self {
                    $($name::$variant => $wire),+
                }
            }

            /// The variant of a wire name, or `None` for a name this client does not know.
            pub fn parse(text: &str) -> Option<$name> {
                match text {
                    $($wire => Some($name::$variant),)+
                    _ => None,
                }
            }
        }

        impl Serialize for $name {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                serializer.serialize_str(self.as_str())
            }
        }

        impl<'de> Deserialize<'de> for $name {
            fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<$name, D::Error> {
                let text = String::deserialize(deserializer)?;
                $name::parse(&text).ok_or_else(|| serde::de::Error::unknown_variant(&text, &[$($wire),+]))
            }
        }
    };
}
pub(crate) use wire_enum;

wire_enum!(SessionStatus { Idle = "idle", Running = "running", Interrupted = "interrupted" });

wire_enum!(TurnStatus { Running = "running", Completed = "completed", Interrupted = "interrupted", Failed = "failed" });

wire_enum!(ItemStatus { Running = "running", Completed = "completed", Failed = "failed" });

wire_enum!(ItemKind {
    UserMessage = "user_message",
    AgentMessage = "agent_message",
    Reasoning = "reasoning",
    ToolCall = "tool_call",
    Command = "command",
    FileChange = "file_change",
    Request = "request",
    Notice = "notice",
    Mail = "mail",
    Compaction = "compaction",
    Reference = "reference",
    Subagent = "subagent",
    Custom = "x-ymir/custom",
});

wire_enum!(EventType {
    SessionUpdated = "session.updated",
    TurnStarted = "turn.started",
    TurnCompleted = "turn.completed",
    ItemStarted = "item.started",
    ItemDelta = "item.delta",
    ItemUpdated = "item.updated",
    ItemCompleted = "item.completed",
    QueueUpdated = "queue.updated",
    RequestOpened = "request.opened",
    RequestResolved = "request.resolved",
    SettingsUpdated = "settings.updated",
    InboxUpdated = "inbox.updated",
    SubagentUpdated = "subagent.updated",
    PresenceUpdated = "presence.updated",
    StatusUpdated = "status.updated",
    StatsUpdated = "stats.updated",
    Resync = "resync",
    PtyOutput = "x-ymir/pty.output",
    Oracle = "x-ymir/oracle",
    GrammarNotice = "x-ymir/grammar.notice",
    BacklogChanged = "x-ymir/backlog.changed",
    GrammarProgress = "x-ymir/grammar.progress",
    GrammarsInstalled = "x-ymir/grammars.installed",
});

wire_enum!(
    /// The session's `mode` setting: what the agent may do without asking.
    Access { ReadOnly = "read-only", Ask = "ask", Auto = "auto", Full = "full" }
);

wire_enum!(
    /// The session's `thinking` setting: the reasoning effort.
    Thinking {
        Adaptive = "adaptive",
        Off = "off",
        Low = "low",
        Medium = "medium",
        High = "high",
        Xhigh = "xhigh",
    }
);

wire_enum!(
    /// The setting keys the GUI writes (`settings/write`): the composer's session keys, the
    /// theme and the sandbox keys (`server/src/settings/table.zig`).
    SettingKey {
        Model = "model",
        Mode = "mode",
        Thinking = "thinking",
        Theme = "theme",
        Sandbox = "sandbox",
        SandboxLevel = "sandbox_level",
        SandboxNet = "sandbox_net",
        PolicyEnabled = "policy_enabled",
        SecretGrants = "secret_grants",
        PolicyGrants = "policy_grants",
    }
);

wire_enum!(
    /// The `sandbox_level` words, from the least strict (`server/src/sandbox/level.zig`, `WORDS`).
    SandboxLevel {
        Off = "off",
        FloorState = "floor_state",
        FloorSecrets = "floor_secrets",
        FloorStartup = "floor_startup",
        Open = "open",
        Standard = "standard",
        Guarded = "guarded",
        Locked = "locked",
    }
);

wire_enum!(
    /// The `sandbox_net` values (`server/src/settings/table.zig`, `SANDBOX_NET_VALUES`).
    SandboxNet { Off = "off", Localhost = "localhost", Allowlist = "allowlist", On = "on" }
);

wire_enum!(
    /// An on/off setting such as `sandbox`.
    OnOff { On = "on", Off = "off" }
);

wire_enum!(
    /// The theme presets, in the order a list shows them (`ui/ymui/themes.zig`, `ThemeId`).
    ThemeId {
        Terminal = "terminal",
        Targino = "targino",
        CatppuccinMocha = "catppuccin_mocha",
        CatppuccinMacchiato = "catppuccin_macchiato",
        CatppuccinFrappe = "catppuccin_frappe",
        CatppuccinLatte = "catppuccin_latte",
        RosePine = "rose_pine",
        RosePineMoon = "rose_pine_moon",
        RosePineDawn = "rose_pine_dawn",
        Nord = "nord",
        Dracula = "dracula",
        KanagawaWave = "kanagawa_wave",
        EverforestDark = "everforest_dark",
        OneDark = "one_dark",
        SolarizedDark = "solarized_dark",
        SolarizedLight = "solarized_light",
        GithubDark = "github_dark",
        GithubLight = "github_light",
        TokyoNight = "tokyo_night",
        TokyoNightStorm = "tokyo_night_storm",
        TokyoNightDay = "tokyo_night_day",
        GruvboxDark = "gruvbox_dark",
        GruvboxLight = "gruvbox_light",
        Alduin = "alduin",
        Asciinema = "asciinema",
        AuroraLight = "aurora_light",
        AyuDark = "ayu_dark",
        AyuLight = "ayu_light",
        EverforestLight = "everforest_light",
        Fahrenheit = "fahrenheit",
        FlexokiDark = "flexoki_dark",
        FlexokiLight = "flexoki_light",
        Harper = "harper",
        HybridDark = "hybrid_dark",
        HybridLight = "hybrid_light",
        Jellybeans = "jellybeans",
        MacosClassicDark = "macos_classic_dark",
        MacosClassicLight = "macos_classic_light",
        MellifluousDark = "mellifluous_dark",
        MellifluousLight = "mellifluous_light",
        MolokaiDark = "molokai_dark",
        MolokaiLight = "molokai_light",
        Spaceduck = "spaceduck",
        TokyoMoon = "tokyo_moon",
        Twilight = "twilight",
    }
);

wire_enum!(
    /// The `data.kind` of an error reply.
    ErrorKind {
        Parse = "parse",
        InvalidRequest = "invalid_request",
        MethodNotFound = "method_not_found",
        InvalidParams = "invalid_params",
        Internal = "internal",
        Overloaded = "overloaded",
        NotInitialized = "not_initialized",
        Forbidden = "forbidden",
        Unsupported = "unsupported",
        CursorGone = "cursor_gone",
        Conflict = "conflict",
        SettingScope = "setting_scope",
        NotFound = "not_found",
        Unauthorized = "unauthorized",
    }
);

wire_enum!(
    /// The methods a client calls.
    Method {
        Initialize = "initialize",
        ProjectSessions = "project/sessions",
        SessionCreate = "session/create",
        SessionClose = "session/close",
        SessionFork = "session/fork",
        SessionUpdate = "session/update",
        SessionSubscribe = "session/subscribe",
        SessionPolicyLog = "session/policy_log",
        SessionUnsubscribe = "session/unsubscribe",
        SessionStats = "session/stats",
        SessionRead = "session/read",
        SessionExport = "session/export",
        SessionItems = "session/items",
        FilesHistory = "files/history",
        FilesUndo = "files/undo",
        TurnStart = "turn/start",
        TurnInterrupt = "turn/interrupt",
        QueueList = "queue/list",
        QueueCancel = "queue/cancel",
        QueueClear = "queue/clear",
        ContextCompact = "context/compact",
        CommandExec = "command/exec",
        CommandInterrupt = "command/interrupt",
        RequestRespond = "request/respond",
        CommandsList = "commands/list",
        SkillsSet = "skills/set",
        ModelList = "model/list",
        SettingsRead = "settings/read",
        SettingsWrite = "settings/write",
        SettingsSchema = "settings/schema",
        VcsStatus = "vcs/status",
        VcsDiff = "vcs/diff",
        FsRead = "fs/read",
        FilesFind = "x-ymir/files/find",
        SymbolsFind = "x-ymir/symbols/find",
        FsExists = "x-ymir/fs/exists",
        PluginCommand = "x-ymir/plugin/command",
        PluginInspect = "x-ymir/plugin/inspect",
        PluginSet = "x-ymir/plugin/set",
        GrammarsStatus = "x-ymir/grammars/status",
        GrammarsInstall = "x-ymir/grammars/install",
        Usage = "x-ymir/usage",
        ProvidersList = "x-ymir/providers/list",
        ProvidersKey = "x-ymir/providers/key",
        ProvidersSignin = "x-ymir/providers/signin",
        ProvidersCustom = "x-ymir/providers/custom",
        ProvidersModels = "x-ymir/providers/models",
        ProvidersPool = "x-ymir/providers/pool",
        SubagentsList = "subagents/list",
        SubagentsStart = "subagents/start",
        SubagentsPause = "subagents/pause",
        SubagentsResume = "subagents/resume",
        SubagentsCancel = "subagents/cancel",
        SubagentsDiscard = "subagents/discard",
        SubagentsSetModel = "subagents/set_model",
        PlanRead = "plan/read",
        Continuation = "x-ymir/continuation",
        Payload = "x-ymir/payload",
        SessionTrash = "x-ymir/session/trash",
        SessionUntrash = "x-ymir/session/untrash",
        SessionReload = "x-ymir/session/reload",
        SessionsOpen = "x-ymir/sessions/open",
        HostSummary = "x-ymir/host/summary",
        HostShutdown = "x-ymir/host/shutdown",
        SubagentsCleanup = "x-ymir/subagents/cleanup",
        SubagentsLimits = "x-ymir/subagents/limits",
        WorktreeCreate = "x-ymir/worktree/create",
        WorktreeList = "x-ymir/worktree/list",
        WorktreeBranches = "x-ymir/worktree/branches",
        WorktreeRemove = "x-ymir/worktree/remove",
        WorktreeMerge = "x-ymir/worktree/merge",
        BacklogList = "x-ymir/backlog/list",
        UsageSummary = "x-ymir/usage.summary",
        UsagePriceOverride = "x-ymir/usage.price_override",
        UsagePriceRefresh = "x-ymir/usage.price_refresh",
    }
);

wire_enum!(
    /// The methods the server sends to a client.
    ServerMethod {
        Event = "event",
        RequestApproval = "request/approval",
        RequestDialog = "request/dialog",
        HostClosing = "x-ymir/host/closing",
    }
);

/// Who wrote an item or started a turn.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Author {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub via: String,
}

/// A session as `project/sessions` and `session.updated` give it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Session {
    pub id: String,
    #[serde(default)]
    pub project: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub created_at: String,
    pub status: SessionStatus,
    #[serde(default)]
    pub settings_rev: i64,
    #[serde(default)]
    pub last_seq: i64,
    #[serde(default)]
    pub held: bool,
    #[serde(default)]
    pub held_outside: bool,
}

/// The params of an `event` notification. `data` is the JSON of the event type.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Event {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seq: Option<i64>,
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub item: Option<String>,
    #[serde(rename = "type")]
    pub kind: EventType,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<Author>,
    #[serde(default)]
    pub at: String,
    #[serde(default)]
    pub data: Value,
}

/// The `data` of an `item.delta` event: `text` goes at byte `offset` of the item's `field`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ItemDeltaData {
    pub item: String,
    pub field: DeltaField,
    pub offset: i64,
    pub text: String,
}

wire_enum!(
    /// The field of an item an `item.delta` writes to.
    DeltaField { Text = "text", Output = "output" }
);

wire_enum!(
    /// The snapshot a `session/subscribe` asks for.
    SnapshotMode { Auto = "auto", Full = "full", Skip = "none" }
);

/// A turn as `turn.started` and a snapshot give it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Turn {
    pub id: String,
    #[serde(default)]
    pub started_seq: i64,
    pub status: TurnStatus,
    #[serde(default)]
    pub input_item: String,
}

/// An item with its data as JSON; the timeline reads the fields of its kind.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Item {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn: Option<String>,
    pub kind: ItemKind,
    pub status: ItemStatus,
    #[serde(default)]
    pub data: Value,
}

/// The state of a session when a client subscribes; the events after `snapshot_seq` follow.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Snapshot {
    pub snapshot_seq: i64,
    pub session: Session,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn: Option<Turn>,
    #[serde(default)]
    pub items: Vec<Item>,
    /// The open requests of the session.
    #[serde(default)]
    pub requests: Vec<Request>,
}

/// The result of `session/subscribe`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SubscribeResult {
    pub last_seq: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<Snapshot>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SubscribeParams {
    pub session: String,
    pub snapshot: SnapshotMode,
}

/// The params of `session/unsubscribe` and `turn/interrupt`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SessionParams {
    pub session: String,
}

/// `root` (an absolute folder) names the project.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ProjectSessionsParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ProjectSessionsResult {
    #[serde(default)]
    pub sessions: Vec<Session>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ClientInfo {
    pub name: String,
    pub version: String,
}

wire_enum!(
    /// The server requests a client says it answers in `initialize`.
    RequestCapability { Approval = "approval", Dialog = "dialog" }
);

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ClientCapabilities {
    /// The server requests this client answers (`request/approval`, `request/dialog`).
    #[serde(default)]
    pub requests: Vec<RequestCapability>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct InitializeParams {
    pub protocol_version: i64,
    pub client_info: ClientInfo,
    #[serde(default)]
    pub capabilities: ClientCapabilities,
}

wire_enum!(
    /// How `turn/start` treats a turn that runs: `steer` sends it into the turn, `queue` waits.
    TurnMode { Steer = "steer", Queue = "queue" }
);

wire_enum!(
    /// Who found the paths of `x-ymir/files/find`.
    SearchBackend { Fff = "fff", Rg = "rg", Builtin = "builtin" }
);

/// An image of a prompt: `base64` holds the file's bytes.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Image {
    pub mime_type: String,
    pub base64: String,
}

impl Image {
    pub fn png(bytes: &[u8]) -> Image {
        Image {
            mime_type: "image/png".into(),
            base64: base64(bytes),
        }
    }
}

/// Standard base64 with padding (RFC 4648 section 4).
pub fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(char::from(ALPHABET[(n >> (18 - 6 * i)) as usize & 63]));
            } else {
                out.push('=');
            }
        }
    }
    out
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Input {
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub images: Option<Vec<Image>>,
}

wire_enum!(
    /// The layer a `settings/write` changes.
    WriteScope { Session = "session", Project = "project", Global = "global" }
);

/// `settings/write` of one key. With no session, `root` names the project whose settings
/// change.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SettingsWriteParams {
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
    pub scope: WriteScope,
    pub key: SettingKey,
    pub value: Value,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TurnStartParams {
    pub session: String,
    pub input: Input,
    /// Null: steer while a turn runs, else start a turn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<TurnMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_request_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TurnStartResult {
    pub item: String,
    pub queued: bool,
    #[serde(default)]
    pub seq: i64,
}

/// The result of `queue/cancel` and of the other mutations that give only a sequence number.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SeqResult {
    #[serde(default)]
    pub seq: i64,
}

/// The params of `queue/clear`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MutateParams {
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_request_id: Option<String>,
}

/// An input the host keeps for the session, as `queue/list` and `queue.updated` give it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct QueueEntry {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<Author>,
    pub text: String,
    pub mode: TurnMode,
    #[serde(default)]
    pub at: String,
    #[serde(default)]
    pub image_count: u8,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct QueueResult {
    #[serde(default)]
    pub queue: Vec<QueueEntry>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct QueueCancelParams {
    pub session: String,
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_request_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct QueueClearResult {
    #[serde(default)]
    pub withdrawn: Vec<QueueEntry>,
    #[serde(default)]
    pub seq: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CommandInfo {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub source: String,
}

/// A skill in (`on`) or out of the session's context.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SkillInfo {
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub on: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct CommandsListResult {
    #[serde(default)]
    pub commands: Vec<CommandInfo>,
    #[serde(default)]
    pub skills: Vec<SkillInfo>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ModelInfo {
    pub provider: String,
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub context_window: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ModelListParams {
    pub session: String,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ModelListResult {
    #[serde(default)]
    pub models: Vec<ModelInfo>,
}

/// `query`: at most 256 bytes; `limit`: 50 by default, at most 500.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FilesFindParams {
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<i64>,
}

/// The paths are relative to the project root, with `/` separators, best first.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FilesFindResult {
    #[serde(default)]
    pub paths: Vec<String>,
    pub backend: SearchBackend,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct TurnCompletedData {
    pub status: TurnStatus,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ItemUpdatedData {
    pub item: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status_text: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SessionUpdatedData {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<SessionStatus>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct StatusUpdatedData {
    pub busy: bool,
}

wire_enum!(
    /// What a request asks: an approval of a tool, a command or a file change, or a dialog.
    RequestKind {
        Tool = "tool",
        Command = "command",
        FileChange = "file_change",
        Select = "select",
        Confirm = "confirm",
        Input = "input",
        Editor = "editor",
    }
);

impl RequestKind {
    /// An approval (answered with a decision name), not a dialog (answered with a value).
    pub const fn is_approval(self) -> bool {
        matches!(
            self,
            RequestKind::Tool | RequestKind::Command | RequestKind::FileChange
        )
    }
}

wire_enum!(
    /// The answer of an approval.
    ApprovalDecision {
        Once = "once",
        Session = "session",
        Project = "project",
        Deny = "deny",
        Cancel = "cancel",
    }
);

wire_enum!(
    /// The state of a plan step.
    PlanStepState {
        Todo = "todo",
        Active = "active",
        Done = "done",
        Skipped = "skipped",
        Blocked = "blocked",
    }
);

/// An approval or a dialog: the params of `request/approval` and `request/dialog`, and the data
/// of `request.opened`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Request {
    pub request: String,
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub item: Option<String>,
    pub kind: RequestKind,
    #[serde(default)]
    pub reason: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub message: String,
    #[serde(default)]
    pub options: Vec<String>,
    #[serde(default)]
    pub default: Value,
    #[serde(default)]
    pub available_decisions: Vec<ApprovalDecision>,
    /// The host answers the request itself after this many milliseconds.
    #[serde(
        rename = "x-ymir/timeout_ms",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub timeout_ms: Option<i64>,
}

/// The data of `request.resolved`: `decision` is an approval decision name or a dialog's
/// `{value}` or `{cancelled: true}`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RequestResolvedData {
    pub request: String,
    #[serde(default)]
    pub decision: Value,
}

/// The `data` of a `request` item: the request and its answer once resolved.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RequestData {
    pub request: Request,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answer: Option<RequestResolvedData>,
}

/// The params of `request/respond`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RespondParams {
    pub session: String,
    pub request: String,
    pub decision: Value,
}

wire_enum!(
    /// How the host presents the result of a tool call.
    Presentation {
        Source = "source",
        SourceUnknown = "source_unknown",
        SourceCut = "source_cut",
        Patch = "patch",
        PatchCut = "patch_cut",
        Stdout = "stdout",
        StdoutAnsi = "stdout_ansi",
        Failed = "failed",
    }
);

/// The `data` of a `tool_call` item, as far as the timeline shows it.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ToolCallData {
    #[serde(
        rename = "x-ymir/presentation",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub presentation: Option<Presentation>,
    #[serde(default)]
    pub tool: String,
    #[serde(default)]
    pub args: Value,
    #[serde(default)]
    pub output: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// Tool details: a write or an edit has its unified `patch`.
    #[serde(default)]
    pub result: Value,
}

/// 1-based inclusive line range for bounded text excerpts (`fs/read`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LineRange {
    pub start: i64,
    pub end: i64,
    /// A byte cap per line (0: none).
    #[serde(default)]
    pub max_line_bytes: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct FsReadParams {
    pub session: String,
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line_range: Option<LineRange>,
}

/// A tree-sitter code span of a text: `[start, end, kind]`.
pub type HighlightSpan = [u32; 3];

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct FsReadResult {
    #[serde(default)]
    pub text: Option<String>,
    #[serde(default)]
    pub size: i64,
    #[serde(default)]
    pub total_lines: Option<i64>,
    #[serde(default)]
    pub truncated: bool,
    #[serde(default)]
    pub spans: Vec<HighlightSpan>,
}

wire_enum!(
    /// The change of a file in a diff.
    VcsFileStatus { Added = "added", Modified = "modified", Deleted = "deleted", Renamed = "renamed" }
);

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct VcsDiffParams {
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub against: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct VcsDiffFile {
    pub path: String,
    #[serde(default)]
    pub old_path: Option<String>,
    #[serde(default = "modified")]
    pub status: VcsFileStatus,
    #[serde(default)]
    pub added: i64,
    #[serde(default)]
    pub deleted: i64,
}

fn modified() -> VcsFileStatus {
    VcsFileStatus::Modified
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct VcsDiffResult {
    #[serde(default)]
    pub diff: String,
    #[serde(default)]
    pub files: Vec<VcsDiffFile>,
    #[serde(default)]
    pub truncated: bool,
}

wire_enum!(
    /// A layer of the resolution chain of a setting.
    SettingLayer {
        Default = "default",
        Global = "global",
        ProjectShared = "project_shared",
        Project = "project",
        Session = "session",
    }
);

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SettingLayerValue {
    pub scope: SettingLayer,
    #[serde(default)]
    pub value: Value,
    #[serde(default)]
    pub refused: bool,
}

/// A setting in force.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SettingValue {
    #[serde(default)]
    pub scope: Option<SettingLayer>,
    pub key: String,
    #[serde(default)]
    pub value: Value,
    #[serde(default)]
    pub chain: Vec<SettingLayerValue>,
}

/// `settings/read`: the values of `keys` (all when empty). With no session, `root` names the
/// project whose settings are read.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SettingsReadParams {
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub keys: Vec<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct SettingsReadResult {
    #[serde(default)]
    pub settings: Vec<SettingValue>,
}

wire_enum!(
    /// Where a provider's key comes from.
    KeySource { None = "none", Shell = "shell", File = "file" }
);

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ProviderInfo {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub key_env: String,
    #[serde(default = "no_key")]
    pub key: KeySource,
    #[serde(default)]
    pub sign_in: bool,
}

fn no_key() -> KeySource {
    KeySource::None
}

/// `x-ymir/providers/list`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ProvidersResult {
    #[serde(default)]
    pub providers: Vec<ProviderInfo>,
    #[serde(default)]
    pub env_file: String,
    #[serde(default)]
    pub message: String,
    #[serde(default)]
    pub signin: crate::admin::Signin,
    #[serde(default)]
    pub custom: Vec<crate::admin::CustomProvider>,
    #[serde(default)]
    pub claude: crate::admin::ClaudeLogin,
}

/// `x-ymir/providers/list` and `x-ymir/plugin/inspect`; with an empty session, the project
/// whose host answers.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct HostParams {
    pub session: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
}

wire_enum!(
    /// The user's plugin controls.
    PluginAction { Install = "install", Trust = "trust", Enable = "enable", Disable = "disable" }
);

wire_enum!(
    /// Where a trust, enable or disable holds.
    PluginScope { Project = "project", Global = "global" }
);

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PluginSetParams {
    pub session: String,
    pub action: PluginAction,
    pub plugin: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root: Option<String>,
    pub scope: PluginScope,
}

/// An installed plugin: its consent and state.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct PluginInfo {
    pub id: String,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub trusted: bool,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub active: bool,
    #[serde(default)]
    pub error: String,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct PluginList {
    #[serde(default)]
    pub plugins: Vec<PluginInfo>,
}

/// The reply of `x-ymir/plugin/inspect` and `x-ymir/plugin/set`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct PluginsResult {
    #[serde(default)]
    pub value: PluginList,
}

wire_enum!(
    /// The records a usage summary reads.
    UsageScope { Global = "global", Project = "project", Session = "session" }
);

wire_enum!(
    /// The time window of a usage summary.
    UsageWindow { H24 = "24h", D7 = "7d", D30 = "30d", D90 = "90d", All = "all" }
);

wire_enum!(
    /// The key of the breakdown rows of a usage summary.
    UsageGroupBy {
        Model = "model",
        Day = "day",
        Hour = "hour",
        Project = "project",
        Session = "session",
        Provider = "provider",
    }
);

/// `x-ymir/usage.summary`. `session` routes the call to a live runner.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct UsageSummaryParams {
    pub session: String,
    pub scope: UsageScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub include_subagents: bool,
    pub window: UsageWindow,
    pub group_by: UsageGroupBy,
    pub tz_offset_min: i32,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageTokenTotals {
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub total_tokens: u64,
    #[serde(default)]
    pub sessions_count: u64,
}

/// Costs in US dollars.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageCostTotals {
    #[serde(default)]
    pub total: f64,
}

/// One provider on one local day.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageDailyPoint {
    #[serde(default)]
    pub day_ymd: String,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub total_tokens: u64,
    #[serde(default)]
    pub cost_usd: f64,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageBreakdownRow {
    #[serde(default)]
    pub key: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub totals: UsageTokenTotals,
    #[serde(default)]
    pub cost: UsageCostTotals,
    #[serde(default)]
    pub sessions_count: u64,
}

wire_enum!(
    /// The points a usage summary charts: one per local day, or one per local hour (24h).
    UsageResolution { Day = "day", Hour = "hour" }
);

// `wire_enum!` takes no `#[default]` on a variant.
#[allow(clippy::derivable_impls)]
impl Default for UsageResolution {
    fn default() -> UsageResolution {
        UsageResolution::Day
    }
}

/// One provider on one local hour (`YYYY-MM-DDTHH:00`).
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageHourlyPoint {
    #[serde(default)]
    pub hour_iso: String,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub total_tokens: u64,
    #[serde(default)]
    pub cost_usd: f64,
}

/// The reply of `x-ymir/usage.summary`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct UsageSummaryResult {
    #[serde(default)]
    pub totals: UsageTokenTotals,
    #[serde(default)]
    pub cost: UsageCostTotals,
    #[serde(default)]
    pub resolution: UsageResolution,
    #[serde(default)]
    pub daily: Vec<UsageDailyPoint>,
    #[serde(default)]
    pub hourly: Vec<UsageHourlyPoint>,
    #[serde(default)]
    pub rows: Vec<UsageBreakdownRow>,
    #[serde(default)]
    pub providers: Vec<String>,
}
#[cfg(test)]
mod tests {
    use super::*;

    fn round_trip<T: Serialize + for<'de> Deserialize<'de> + PartialEq + std::fmt::Debug + Copy>(
        all: &[T],
        name: fn(T) -> &'static str,
    ) {
        for &value in all {
            let json = serde_json::to_string(&value).unwrap();
            assert_eq!(json, format!("\"{}\"", name(value)));
            assert_eq!(serde_json::from_str::<T>(&json).unwrap(), value);
        }
    }

    #[test]
    fn every_vocabulary_round_trips_through_its_wire_names() {
        round_trip(SessionStatus::ALL, SessionStatus::as_str);
        round_trip(TurnStatus::ALL, TurnStatus::as_str);
        round_trip(ItemStatus::ALL, ItemStatus::as_str);
        round_trip(ItemKind::ALL, ItemKind::as_str);
        round_trip(EventType::ALL, EventType::as_str);
        round_trip(ErrorKind::ALL, ErrorKind::as_str);
        round_trip(Method::ALL, Method::as_str);
        round_trip(ServerMethod::ALL, ServerMethod::as_str);
        round_trip(DeltaField::ALL, DeltaField::as_str);
        round_trip(SnapshotMode::ALL, SnapshotMode::as_str);
        round_trip(TurnMode::ALL, TurnMode::as_str);
        round_trip(SearchBackend::ALL, SearchBackend::as_str);
        round_trip(WriteScope::ALL, WriteScope::as_str);
        round_trip(Access::ALL, Access::as_str);
        round_trip(Thinking::ALL, Thinking::as_str);
        round_trip(SettingKey::ALL, SettingKey::as_str);
        round_trip(RequestCapability::ALL, RequestCapability::as_str);
        round_trip(RequestKind::ALL, RequestKind::as_str);
        round_trip(ApprovalDecision::ALL, ApprovalDecision::as_str);
        round_trip(PlanStepState::ALL, PlanStepState::as_str);
        round_trip(Presentation::ALL, Presentation::as_str);
        round_trip(SandboxLevel::ALL, SandboxLevel::as_str);
        round_trip(SandboxNet::ALL, SandboxNet::as_str);
        round_trip(OnOff::ALL, OnOff::as_str);
        round_trip(ThemeId::ALL, ThemeId::as_str);
        round_trip(UsageResolution::ALL, UsageResolution::as_str);
        assert_eq!(base64(b""), "");
        assert_eq!(base64(b"f"), "Zg==");
        assert_eq!(base64(b"fo"), "Zm8=");
        assert_eq!(base64(b"foobar"), "Zm9vYmFy");
        assert_eq!(ItemKind::Custom.as_str(), "x-ymir/custom");
        assert_eq!(Method::ProjectSessions.as_str(), "project/sessions");
    }

    #[test]
    fn an_unknown_name_is_a_decode_error() {
        assert!(serde_json::from_str::<SessionStatus>("\"sleeping\"").is_err());
        assert!(serde_json::from_str::<EventType>("\"turn.paused\"").is_err());
        assert_eq!(EventType::parse("turn.paused"), None);
    }

    #[test]
    fn a_session_skips_members_it_does_not_name() {
        let json = r#"{"id":"s1","title":"Fix","status":"running","last_seq":7,"lock":"free","parent":null}"#;
        let session: Session = serde_json::from_str(json).unwrap();
        assert_eq!(session.id, "s1");
        assert_eq!(session.status, SessionStatus::Running);
        assert_eq!(session.last_seq, 7);
        assert_eq!(session.project, "");
    }

    #[test]
    fn an_item_delta_event_decodes_its_data() {
        let json = r#"{"seq":3,"session":"s1","item":"i1","type":"item.delta","at":"t",
            "data":{"item":"i1","field":"text","offset":5,"text":"lo"}}"#;
        let event: Event = serde_json::from_str(json).unwrap();
        assert_eq!(event.kind, EventType::ItemDelta);
        assert_eq!(event.seq, Some(3));
        let delta: ItemDeltaData = serde_json::from_value(event.data).unwrap();
        assert_eq!(
            delta,
            ItemDeltaData {
                item: "i1".into(),
                field: DeltaField::Text,
                offset: 5,
                text: "lo".into()
            }
        );
    }

    #[test]
    fn a_usage_summary_decodes_its_hourly_points() {
        let json = r#"{"resolution":"hour","hourly":[{"hour_iso":"2026-12-16T09:00",
            "provider":"anthropic","total_tokens":12,"cost_usd":0.5}],"daily":[]}"#;
        let summary: UsageSummaryResult = serde_json::from_str(json).unwrap();
        assert_eq!(summary.resolution, UsageResolution::Hour);
        assert_eq!(summary.hourly[0].hour_iso, "2026-12-16T09:00");
        assert_eq!(summary.hourly[0].total_tokens, 12);
        let day: UsageSummaryResult = serde_json::from_str("{}").unwrap();
        assert_eq!(day.resolution, UsageResolution::Day);
    }
}
