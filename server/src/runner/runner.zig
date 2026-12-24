//! The session runner: the one writer of a session's session.db and the only source of its seq.
//!
//! - `open` takes the writer lock (waiting up to `lock_wait_ms`), opens project.db and
//!   session.db read-write, reads `last_seq`, settles the session's folders and ends a stale
//!   turn (a `turn.started` that no runner runs any more) as interrupted.
//! - `handle_line` serves one wire line from the host: the methods that `methods.table` marks
//!   `.runner`. A durable event is committed before its line goes out; its line is the same
//!   bytes that a replay sends.
//! - `step` moves the running turn one agent output forward. The process loop calls it while
//!   `wants_step` is true; tests call it directly.
//! - An agent's `approval` opens one request: `request.opened`, then a `request/approval`
//!   call to the host. The host's reply (or a `request/respond`) resolves it: `request.resolved`,
//!   the answer in the ask's audit row, then the agent goes on. A later answer gets conflict.
//! - After each model call the next step publishes one `usage` event and asks the session's
//!   limit: a `hold`, `stop` or `refuse` ends the turn as interrupted after that call. After a
//!   `hold`, the next turn asks the limit again (a `usage` event of point `hold`) before its
//!   first model call.
//! - `close` ends a running turn as interrupted, then releases the writer lock.
//!
//! Every output line goes to `out` with its LF; the caller flushes it.

const Runner = @This();

const std = @import("std");
const assert = std.debug.assert;
const session = @import("../session/session.zig");
const session_profile_module = @import("../session/profile.zig");
const store = @import("../store/store.zig");
const sqlite = @import("../store/sqlite.zig");
const prices = @import("../spend/prices.zig");
const usage_summary = @import("../spend/usage_summary.zig");
const protocol = @import("../wire/protocol.zig");
const methods = @import("../wire/methods.zig");
const envelope = @import("../wire/envelope.zig");
const event = @import("../wire/event.zig");
const errors = @import("../wire/errors.zig");
const codec = @import("../wire/codec.zig");
const paths = @import("../platform/paths.zig");
const project_module = @import("../platform/project.zig");
const table = @import("../settings/table.zig");
const SecurityMode = @import("../policy/layers.zig").Mode;
const layers = @import("../settings/layers.zig");
const files = @import("../settings/files.zig");
const languages_module = @import("../settings/languages.zig");
const Clock = @import("../clock.zig").Clock;
const telemetry = @import("../telemetry.zig");
const agent_module = @import("agent.zig");
const MessageLog = @import("message_log.zig");
const provider_types = @import("../providers/types.zig");
const Folders = @import("folders.zig");
const audit = @import("../policy/audit.zig");
const approval_module = @import("../policy/approval.zig");
const GRANTS_MAX = @import("../policy/check.zig").GRANTS_MAX;
const Host = @import("../plugin/host.zig");
const limit_module = @import("../subagent/limit.zig");
const SESSION_PREFIX = @import("../subagent/actor.zig").SESSION_PREFIX;
const subagent_db = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
const diff_meta = @import("../git/diff_meta.zig");
const untracked = @import("../git/untracked.zig");
const NoteSources = @import("note_sources.zig");
const Continuation = @import("continuation.zig");
const oracle_module = @import("../subagent/oracle.zig");
const oracle_seed = @import("oracle_seed.zig");
const skills_module = @import("skills.zig");
const checks_config = @import("../codemode/checks_config.zig");
const Procs = @import("../harness/procs.zig");
const bash_tool = @import("../harness/bash.zig");
const Spill = @import("../harness/spill.zig").Spill;
const harness_files = @import("../harness/files.zig");
const Searcher = @import("../search/backends.zig");
const fff_release = @import("../search/fff_release.zig");
const search_rank = @import("../search/rank.zig");
const confine = @import("../search/confine.zig");
const Finds = @import("finds.zig");
const symbols_module = @import("symbols.zig");
const GrammarJobs = @import("grammar_jobs.zig");
const provider_keys = @import("provider_keys.zig");
const provider_check = @import("provider_check.zig");
const api_catalog = @import("api_catalog.zig");
const codex_catalog = @import("codex_catalog.zig");
const model_catalog = @import("../catalog/model_catalog.zig");
const env_file = @import("env_file.zig");
const UsageSnapshot = @import("../providers/UsageSnapshot.zig");
const UsageCache = @import("../providers/UsageCache.zig");
const ChatgptSignin = @import("chatgpt_signin.zig");
const CodexLogin = @import("codex_login.zig");
const descriptor_module = @import("../providers/descriptor.zig");
const SUBSCRIPTION_PROVIDER = @import("claude_login.zig").PROVIDER;
const grammars = @import("../syntax/grammars.zig");
const Store = @import("../syntax/installer.zig");
const highlight = @import("../syntax/highlight.zig");
const lua_display_wire = @import("../syntax/lua_display_wire.zig");
const guard_module = @import("../sandbox/guard.zig");
const sandbox_level = @import("../sandbox/level.zig");
const SandboxLevel = sandbox_level.Level;

pub const Agent = agent_module.Agent;
const claude_module = @import("claude.zig");
const ask_card_module = @import("ask_card.zig");
const reload_slot_module = @import("reload_slot.zig");
const backlog_module = @import("../subagent/backlog.zig");
const commitments_module = @import("../subagent/commitments.zig");
pub const Backend = claude_module.Backend;
pub const OwnedInput = @import("OwnedInput.zig");
const Queue = @import("queue.zig");
pub const QUEUE_MAX = Queue.QUEUE_MAX;

gpa: std.mem.Allocator,
io: std.Io,
clock: Clock,
out: *std.Io.Writer,
agent: Agent,
grants: agent_module.GrantSink,
policy: agent_module.PolicySink,
reload: agent_module.ReloadSink,
backend_sink: agent_module.BackendSink,
subagent: bool = false,
subagent_model: []const u8 = "",
/// The level the parent gave this subagent run; null: none.
run_thinking: ?layers.ThinkingParent = null,
writer: session.Writer,
project_db: store.Db,
standalone_claimant: ?subagent_db.StandaloneClaimant = null,
session_id: []u8,
session_db_path: [:0]u8,
root: []u8,
/// Pins the project that file previews can read, even if an ancestor moves.
file_root: ?std.Io.Dir = null,
work: []u8,
home: []u8,
/// `Options.state_root`.
state_root: []u8,
/// The project id from `<root>/.ymir/local/project.json`; empty when the project has none.
project_id: []u8,
settings_files: files.Files,
/// `Options.state_db_named`.
state_db_named: bool,
/// Copies of `Options.checks_files`, in `settings_arena`.
checks_files: []const []const u8 = &.{},
settings_arena: std.heap.ArenaAllocator,
settings_rev: i64 = 0,
/// The settings in force. A reload or a write builds a whole new set in a new arena and
/// swaps it in, so every reader (a turn too) sees the old set or the new one, never a mix.
settings: files.Loaded,
settings_set_arena: std.heap.ArenaAllocator,
/// The file stamps of the last hand edit that a check refused: the same files are not read
/// again until one changes. Null: none.
refused_stamps: ?files.Stamps = null,
/// The last roots file of the settings that was refused as not protected, so its warning
/// goes out once.
roots_file_warned: [std.fs.max_path_bytes]u8 = undefined,
roots_file_warned_len: usize = 0,
/// The language table of `settings`, built from the layers on every load. It is built again
/// only when the layers' `languages` values change: `languages_texts` holds them.
languages: languages_module.Table = .{},
languages_texts: languages_module.Texts = .{},
languages_arena: std.heap.ArenaAllocator,
queue: Queue = .{},
/// The running turn's id; empty when idle.
turn: std.ArrayList(u8) = .empty,
turns: i64 = 0,
/// A warning for the person, shown once in the next turn; its storage outlives the runner.
start_notice: []const u8 = "",
/// Only the answers saved before this runner opened. Live call counters start at zero.
saved_usage: MessageLog.SavedUsage = .{},
/// The session's agent backend, settled at open.
backend: Backend = .ymir,
/// The last output of the running turn, until the store has the end of the turn; its text is
/// `last_text`.
taken_end: ?TakenEnd = null,
/// The open agent message: its id (empty: none) and its text so far.
message_id: std.ArrayList(u8) = .empty,
message_text: std.ArrayList(u8) = .empty,
/// The open reasoning item of the model call and its text so far; empty: none.
reasoning_id: std.ArrayList(u8) = .empty,
reasoning_text: std.ArrayList(u8) = .empty,
/// When the open reasoning item started: its `at` on each event, so a client can tell how
/// long the model thought (until the item after it).
reasoning_at_ms: i64 = 0,
/// Ids are `<prefix><epoch>.<n>`: the open time and a counter, unique across opens.
id_epoch: i64,
id_count: u64 = 0,
/// The open approval: its request id (empty: none), the tool call that waits, its audit
/// row (0: none) and the id of the `request/approval` call to the host.
approval_request: std.ArrayList(u8) = .empty,
approval_call: std.ArrayList(u8) = .empty,
/// The item of the open approval's card (kind request): opened with the card, completed
/// with its answer.
approval_item: std.ArrayList(u8) = .empty,
approval_audit: i64 = 0,
approval_nonce: agent_module.ApprovalNonce = .none,
approval_rpc: u64 = 0,
/// The asked actions of the open approval, each ended by a 0 byte: a session or project
/// answer grants them.
approval_asked: std.ArrayList(u8) = .empty,
/// The open request is a policy rule's card (`request/dialog`, a select), not the mode's
/// `request/approval`.
approval_dialog: bool = false,
/// The open request is the input of a deny's note: the tool call waits for the note.
approval_note: bool = false,
/// Serves the subagent approvals this session holds; null: none.
approvals: ?approval_module.Server = null,
approval_checked_ms: i64 = 0,
/// The subagent asks that only this top session's user answers, oldest first, each taken by
/// this runner, and the card that shows them.
approval_queue: std.ArrayList(i64) = .empty,
queue_card: QueueCard = .{},
/// The last resolved request: a later answer to it gets conflict.
resolved_request: std.ArrayList(u8) = .empty,
/// The user's question card of ask_user{} (ask_card.zig); null: this runner has none.
ask_card: ?*ask_card_module.Card = null,
/// The agent's reload_settings{} call (reload_slot.zig); null: this runner has none.
reload_slot: ?*reload_slot_module.Slot = null,
/// reload_settings{} ran in a turn: the MCP servers start again at the next turn's start.
mcp_reload: bool = false,
/// The open question card: its request id (empty: none) and its `request/dialog` call id.
ask_request: std.ArrayList(u8) = .empty,
ask_rpc: u64 = 0,
/// The item of the open question card (kind request).
ask_item: std.ArrayList(u8) = .empty,
/// The ids of the runner's calls to the host.
rpc_count: u64 = 0,
/// The agent said `pending`: no step until its wake (or the loop's fallback timeout).
agent_waiting: bool = false,
/// The tool calls that started and have not ended, in start order. Their call ids differ.
open_tools: std.ArrayList(OpenTool) = .empty,
/// The call id of each open tool call, at the index of the call in `open_tools`: each key is
/// the call's own `call_id`.
open_tool_ids: std.array_hash_map.String(void) = .empty,
/// How the last turn ended and the agent's last text in it (a subagent's answer).
last_status: protocol.TurnStatus = .running,
last_failure_kind: agent_module.FailureKind = .other,
/// The last turn's step limit came after commits or file changes in the turn.
last_failure_progress: bool = false,
last_provider_end: ?@import("../providers/transport.zig").Ended = null,
last_text: std.ArrayList(u8) = .empty,
plugins: ?*Host,
limit: ?limit_module.Hook,
shells: ?*Procs,
gate: agent_module.Gate,
search: ?*Searcher,
fff_jobs: fff_release.Jobs = .{},
highlighter: ?*highlight.Highlighter,
/// When the streaming agent message is highlighted again.
message_throttle: highlight.Throttle = .{},
/// Whether `message_text` has seen a fenced-code marker (` ``` ` or `~~~`) in this message.
message_has_fence: bool = false,
/// Prefix length already covered by a streaming highlight with no open fence; null otherwise.
message_highlight_closed_len: ?usize = null,
/// The user's shell line that waits for its card or runs; null: none.
user_command: ?UserCommand = null,
/// The user's ended shell lines that the next turn's prompt starts with; at most
/// COMMAND_CONTEXT_BYTES_MAX.
command_context: std.ArrayList(u8) = .empty,
/// Never set: the wait on an ended shell line has no stop.
command_stop: std.atomic.Value(bool) = .init(false),
/// The client and the model share one session's skill selection and payload.
skills: ?*@import("skill_session.zig") = null,
coordinator: ?*@import("../subagent/tools.zig") = null,
/// The process loop gates automatic turns while it owns a saved wait.
holds_mail_wait: bool = false,
mail_wait_cancelled: bool = false,
/// Main's mail waits unread for the user from the open: a user's prompt, Continue or a
/// continuation's grant ends the hold.
mail_hold: bool = false,
/// The held count the app heard last (`inbox.updated`).
mail_held: u32 = 0,
continuation: Continuation = .{},
/// The agent's totals at the last usage report.
calls_seen: agent_module.Stats = .{},
/// The model calls of the last usage report, and the reports so far (a subagent runner sends
/// each one to the host).
last_call: protocol.UsageCount = .{
    .input = 0,
    .output = 0,
    .cache_read = 0,
    .cache_write = 0,
    .calls = 0,
},
last_call_estimate: ?f64 = null,
call_reports: u32 = 0,
/// The model calls that ended in an error: each retried attempt and each failed turn. The
/// usage events leave them out; a subagent's end notice counts them as turns.
failed_calls: u32 = 0,
/// A limit `hold` ended a turn: the next turn asks the limit again before its first call.
limit_held: bool = false,
turn_started_ms: i64 = 0,
/// The agent's totals when the running turn began: `turn.completed` reports the difference.
turn_from: agent_module.Stats = .{},
/// The oracle cycle of a main session (`subagent/oracle.zig`), and the wall ms of the last
/// check (0: none yet).
oracle_cycle: oracle_module.Cycle = .{},
oracle_checked_ms: i64 = 0,
/// The last check saw an oracle that handles main's calls.
oracle_open: bool = false,
/// The path of main's newest seed file. The next ask, the end of the cycle and the close
/// remove it: no fork can take an older capture. Length 0: none.
oracle_seed_path: [oracle_seed.SEED_PATH_BYTES_MAX]u8 = undefined,
oracle_seed_path_len: u16 = 0,
/// The wall ms of the last mail watch (0: none yet).
mail_checked_ms: i64 = 0,
/// An oracle session: main's session id; empty: not an oracle. Owned by `gpa`.
oracle_source: []u8 = &.{},
/// An oracle session: its `oracleImport` as JSON. Owned by `gpa`.
oracle_import: []u8 = &.{},
/// planner.db for the backlog methods, opened at the first call; null: not yet.
backlog_db: ?store.Db = null,
/// `said` row ids in planner.db captured for the active user turn (and steers).
turn_said_ids: std.ArrayList(i64) = .empty,
/// After a failed step: the monotonic time of the next one. Null: no failure waits.
retry_at_ns: ?u64 = null,
/// The failed steps since the last good one.
retry_count: u8 = 0,
/// The clients show that the queue waits; the end of the wait replaces that line.
queue_waits: bool = false,
/// The last completed assistant message id of the running turn (empty: none yet).
last_answer_id: [ID_BYTES]u8 = undefined,
last_answer_id_len: usize = 0,
/// True when opening an existing main session (`turns > 0` and not a subagent): the first
/// prompt of the restarted runner prepends the open user requests ledger block (native path).
restart_ledger_pending: bool = false,

/// The running `x-ymir/files/find` searches, made at the first one; null: none yet.
finds: ?*Finds = null,
/// How an ended find wakes the loop (set by the process); none: the loop polls.
find_wake: agent_module.Wake = .none,
grammar_store: ?*Store = null,
/// The grammar census and installs, made at the first need; null: none yet.
grammar_jobs: ?*GrammarJobs = null,
/// Bounded background subagent pool for heavy read-only RPCs (`vcs/diff`, `x-ymir/usage.summary`).
rpc_jobs: ?*RpcJobs = null,
/// Wake callback for completed background RPC jobs; `.none` runs inline (unit tests without loop).
rpc_wake: agent_module.Wake = .none,
/// The process supplies the shell and file provider keys. Null: no key store.
keys: ?*provider_keys.Keys = null,
/// The ChatGPT sign-in of the Providers page. Null: none here.
signin: ?*ChatgptSignin = null,
/// The Codex CLI login of the runner. Null: none here.
codex_login: ?*CodexLogin = null,
/// Sends the check of a key before ymir's env file keeps it. Null: no check can go out, so
/// a key of a provider with a check URL is refused.
key_check: ?provider_check.Transport = null,
/// Shared model catalog folder; empty skips catalog cache persistence.
catalogs_dir: []const u8 = "",
/// Cached `claude auth status --json` for `x-ymir/providers/list` (5-minute TTL).
claude_status_cache: ClaudeStatusCache = .{},
usage_reader: ?UsageCache.Reader = null,
usage_cache: UsageCache = .empty,
summary_limit_caches: [SUMMARY_LIMIT_CACHES_MAX]ProviderLimitCache = @splat(.{}),
ymir_db: ?sqlite.Db = null,
pricer: prices.Pricer = .none,
price_source: ?prices.Source = null,
/// Wall ms of the last throttled live subagent tree-cost check (0: never).
subagent_cost_checked_ms: i64 = 0,
/// A subagent note came after the last `publish_stats`.
subagent_stats_due: bool = false,
/// The running tree cost of this session; each stats answer adds the new ledger rows.
tree_cost_reader: usage_summary.TreeCostReader,
/// Last published `tree_cost.total` and `tree_cost.subagents` (-1: never published).
last_published_tree_total: f64 = -1,
last_published_tree_subagents: f64 = -1,

/// How long `open` waits for the writer lock of another runner that is ending.
pub const LOCK_WAIT_MS: u32 = 15_000;
const LOCK_RETRY_MS: u32 = 100;
/// Limit the ready outputs read before a stats reply so a busy agent cannot delay it.
const STATS_STEPS_MAX = 64;
/// `overloaded` replies ask the client to try again after this time.
pub const RETRY_AFTER_MS: i64 = 1000;
/// Maximum number of per-provider limit cache slots kept for `x-ymir/usage.summary`.
const SUMMARY_LIMIT_CACHES_MAX: usize = 16;

const ProviderLimitCache = struct {
    provider_buf: [UsageCache.PROVIDER_BYTES_MAX]u8 = undefined,
    provider_len: u8 = 0,
    cache: UsageCache = .empty,

    fn provider(slot: *const ProviderLimitCache) []const u8 {
        return slot.provider_buf[0..slot.provider_len];
    }
};

const CLAUDE_STATUS_TTL_NS: u64 = 5 * std.time.ns_per_min;

const ClaudeStatusCache = struct {
    state: enum { empty, cached } = .empty,
    at_ns: u64 = 0,
    known: bool = false,
    logged_in: bool = false,
    method_buf: [64]u8 = undefined,
    method_len: u8 = 0,
    email_buf: [160]u8 = undefined,
    email_len: u8 = 0,
    plan_buf: [64]u8 = undefined,
    plan_len: u8 = 0,

    fn get(self: *const ClaudeStatusCache, now_ns: u64) ?protocol.XClaudeLogin {
        if (self.state != .cached) return null;
        if (now_ns -| self.at_ns >= CLAUDE_STATUS_TTL_NS) return null;
        return .{
            .known = self.known,
            .logged_in = self.logged_in,
            .method = self.method_buf[0..self.method_len],
            .email = self.email_buf[0..self.email_len],
            .plan = self.plan_buf[0..self.plan_len],
        };
    }

    fn put(self: *ClaudeStatusCache, now_ns: u64, status: protocol.XClaudeLogin) void {
        self.state = .cached;
        self.at_ns = now_ns;
        self.known = status.known;
        self.logged_in = status.logged_in;
        self.method_len = copy_clipped(&self.method_buf, status.method);
        self.email_len = copy_clipped(&self.email_buf, status.email);
        self.plan_len = copy_clipped(&self.plan_buf, status.plan);
    }

    fn copy_clipped(buf: []u8, src: []const u8) u8 {
        const n = @min(buf.len, src.len);
        @memcpy(buf[0..n], src[0..n]);
        return @intCast(n);
    }
};

/// The longest session id (`[A-Za-z0-9_-]`).
pub const SESSION_ID_BYTES_MAX = 128;
/// session.db settings rows of the runner itself: the working folder and the project root,
/// JSON strings. Without a work row the session works in its project root.
pub const WORK_DIR_KEY = "x-ymir/work_dir";
pub const PROJECT_ROOT_KEY = "x-ymir/project_root";
/// session.db settings row of the session's agent backend, a JSON string: the first open of a
/// new session stores it, later opens keep it; a session with events and no row runs ymir. The app
/// reads the same row to pick a session's agent.
pub const BACKEND_KEY = "backend";
/// The author of what the runner does on its own (and of requests without a host author).
pub const LOCAL_AUTHOR: protocol.Author = .{ .id = "local", .name = "", .via = "local" };
const ID_BYTES = 48;
/// The `client` of a user message: the text came through the local session API.
const USER_CLIENT = "local";
/// The oracle checks read project.db at most this often.
pub const ORACLE_CHECK_MS: i64 = 1000;
/// Live subagent tree-cost checks read `usage_ledger` at most this often when subagents run.
pub const SUBAGENT_COST_CHECK_MS: i64 = 5_000;
/// The most calls one oracle turn takes.
const ORACLE_CALLS_MAX = 32;
/// `sup:<session>`: the mail recipient of a session.
const RECIPIENT_BYTES = SESSION_PREFIX.len + SESSION_ID_BYTES_MAX;
/// The head of an oracle's turn: what it is and how it answers.
pub const ORACLE_INTRO = "[ymir oracle] Main is busy; answer its subagents from this " ++
    "conversation with msg reply (id=#number). Use the user's words, plan and decisions; " ++
    "ask_user if only " ++
    "the user can decide. No edits or new subagents. Main receives your answers.";
/// The client of an item that the agent itself puts in the user role.
const NOTICE_CLIENT = "ymir";
const PROJECT_FILE_BYTES_MAX = 4096;
/// The settings key of the user's session and project grants.
const GRANTS_KEY = "policy_grants";
/// A `turn/start` text that starts with this is no prompt: it writes the session's security
/// mode (the client's mode chip). The reply has item "".
const MODE_COMMAND = "/ymir-mode ";
/// `/ymir-sandbox on|off` as a `turn/start` text writes the session's `sandbox` setting. The
/// reply has item "".
const SANDBOX_COMMAND = "/ymir-sandbox";
/// `/ymir-sandbox level LEVEL` writes the session's `sandbox_level` setting.
const SANDBOX_LEVEL_WORD = "level ";
/// The level words of the refusal of an unknown one, in slider order.
const SANDBOX_LEVEL_CHOICES = choices: {
    var text: []const u8 = "";
    for (sandbox_level.WORDS, 0..) |word, index| {
        text = text ++ (if (index == 0) "" else "|") ++ word;
    }
    break :choices text;
};
/// The author `via` of a prompt that an agent wrote (a subagent's task).
pub const AGENT_VIA = protocol.Author.AGENT_VIA;
/// The `x-ymir/status_key` of the header line of the two switches (mode and sandbox).
const SWITCHES_STATUS_KEY = "switches";
/// A `turn/start` text that starts with this and is not a command of the runner is a client's
/// own command for its agent (as `/ymir-subagents {…}`): no prompt. The reply has item "".
const CLIENT_COMMAND = "/ymir-";
const RUN_COMMAND = "/ymir-run";
/// `/ymir-undo [force] [redo] [FILE...]` as a `turn/start` text is served as `files/undo`.
/// The reply has item "".
const UNDO_COMMAND = "/ymir-undo";
/// The most file names one undo takes.
const UNDO_FILES_MAX = 1000;
/// `files/history`: the entries of a reply without a limit.
const HISTORY_LIMIT_DEFAULT = 20;
/// `x-ymir/files/find`: the paths of a reply by default and at most.
const FIND_LIMIT_DEFAULT = 50;
const FIND_LIMIT_MAX = 500;
const FS_READ_BYTES_MAX = 64 * 1024;
const FS_READ_LINES_MAX = 200;
const FS_READ_LINE_SCAN_MAX = 1024 * 1024;
const FIND_RETRY_AFTER_MS: i64 = 500;
/// `/ymir-skill {"name","path"}` (the client's skills menu): the skill's text goes to the agent
/// as a hidden text of its next request; no turn and no user item. The reply has item "".
const SKILL_COMMAND = "/ymir-skill ";
/// `/ymir-skill-off {"name","path"}`: a hidden text that tells the model to stop using the skill.
const SKILL_OFF_COMMAND = "/ymir-skill-off ";
/// The app's Continue: the held mail starts its turn, as the mail watch would have.
const CONTINUE_COMMAND = "/ymir-continue";
/// The app's Compress (`/ymir-vault fold`: an app before 11/13): the fold now when idle,
/// else before the next request.
const COMPACT_COMMAND = "/compact";
const FOLD_COMMAND = "/ymir-vault fold";
/// The app's tooltip names this many held messages.
const HELD_NAMED_MAX: u32 = 8;
/// `/reload_settings` as a whole `turn/start` text, idle only: the settings files and
/// checks.json are read again, as `x-ymir/settings/reload` does. No turn and no user item.
const RELOAD_COMMAND = "/reload_settings";
/// The session key of the client's start settings, `{env?, model?, thinking?, fallback?}`:
/// write only, kept in memory.
pub const START_KEY = "x-ymir/start";

/// The notes the host sends to a runner: no id and no reply. A client cannot send one: the
/// host forwards only the methods of the table.
pub const HostNote = enum {
    /// `{data: SubagentUpdatedData}`: a subagent of this session changed. The runner stores the
    /// `subagent.updated` event, so it has a seq like the session's own events.
    @"host/subagent.updated",
};
/// Words of an x-ymir/start environment name that may hold a credential; codemode's os.getenv
/// check (codemode/capability.zig) reads the same list.
pub const START_SECRET_WORDS = [_][]const u8{
    "KEY",
    "TOKEN",
    "SECRET",
    "PASSWORD",
    "PASSWD",
    "CREDENTIAL",
    "AUTH",
    "COOKIE",
    "SESSION_ID",
};
/// x-ymir/start environment names that the host sets for a runner.
const START_HOST_OWNED = [_][]const u8{"YMIR_SUBAGENTS_DIR"};

fn start_env_secret(name: []const u8) bool {
    for (START_SECRET_WORDS) |word| {
        if (std.ascii.findIgnoreCase(name, word) != null) return true;
    }
    return false;
}

fn start_env_host_owned(name: []const u8) bool {
    for (START_HOST_OWNED) |owned| {
        if (std.mem.eql(u8, name, owned)) return true;
    }
    return false;
}

/// The words after `/ymir-undo` of a `turn/start` text; null: another text.
fn undo_words(text: []const u8) ?[]const u8 {
    return command_rest(text, UNDO_COMMAND);
}

/// The words after `command` of a `turn/start` text; null: another text.
fn command_rest(text: []const u8, command: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, command)) return null;
    const rest = text[command.len..];
    if (rest.len == 0) return rest;
    return if (std.ascii.isWhitespace(rest[0])) rest else null;
}

/// An agent wrote the text: a subagent's task, or a message of another session.
fn agent_author(author: protocol.Author) bool {
    return author.is_agent();
}

pub const OpenError = error{
    /// project.db could not be opened.
    Project,
    /// session.db could not be opened or has another schema.
    Session,
    /// The agent did not start.
    Agent,
    /// The backend is not one this build has.
    Backend,
    /// A newer ymir wrote project.db or session.db.
    Newer,
    /// Another runner holds the writer lock after the wait.
    Busy,
    OutOfMemory,
};

pub const Options = struct {
    /// The project root (absolute).
    root: []const u8,
    session: []const u8,
    /// The folder where the session was started (absolute); a new session works here unless
    /// `session_start` is `git_root`.
    launch_folder: []const u8,
    /// The settings files of each layer.
    settings_files: files.Files,
    /// The checks.json files (the user's, then the project's): a settings reload reads them
    /// again and names each bad one in its reply. Empty: none.
    checks_files: []const []const u8 = &.{},
    agent: Agent,
    clock: Clock,
    lock_wait_ms: u32 = LOCK_WAIT_MS,
    /// Where session and project answers go (the policy gate); none: they allow the call only.
    grants: agent_module.GrantSink = .none,
    /// Where each new set of settings in force goes (the policy gate); none: the policy stays.
    policy: agent_module.PolicySink = .none,
    /// Where reload_settings{} reads the skills and the MCP servers again; none: neither.
    reload: agent_module.ReloadSink = .none,
    /// session.db in another place than the session folder (a subagent run's); null: the
    /// session folder's.
    db_path: ?[]const u8 = null,
    /// Seeded answers in a subagent log are the caller's spend.
    subagent: bool = false,
    /// The subagent's authoritative `provider/id` model from `project.db`; empty when none.
    subagent_model: []const u8 = "",
    /// The level the parent gave this subagent run; null: none.
    run_thinking: ?layers.ThinkingParent = null,
    /// The authorized account reader for this runner; null: usage is unsupported.
    usage_reader: ?UsageCache.Reader = null,
    /// Global ymir.db for `x-ymir/usage.{summary,price_override,price_refresh}`; null: unsupported.
    ymir_db: ?sqlite.Db = null,
    /// Pricer backed by `ymir_db`; `.none` when unavailable.
    pricer: prices.Pricer = .none,
    /// Optional rate catalog source; defaults to live HTTP when null.
    price_source: ?prices.Source = null,
    /// The plugins of the session's working tree; it outlives the runner. Null: the plugin
    /// methods are unsupported.
    plugins: ?*Host = null,
    /// The backend that session/create named; null: none (ymir). A session keeps the backend of
    /// its first open.
    backend: ?Backend = null,
    /// Where a claude-code session moves to ymir's agent before its first turn; none: it
    /// keeps its backend.
    backend_sink: agent_module.BackendSink = .none,
    /// The user's home folder: commands/list lists its skills too. Empty: none.
    home: []const u8 = "",
    /// The limit asked after each model call of the session; null: none (a subagent run, whose
    /// usage the host's limit route decides on).
    limit: ?limit_module.Hook = null,
    /// The session's shells: x-ymir/start's `env` goes to the next ones, and the user's shell
    /// lines (`command/exec`) run there. Null: nowhere, and `command/exec` is unsupported.
    shells: ?*Procs = null,
    /// The policy check of the user's shell lines, the one of the agent's bash; none: each
    /// line runs.
    gate: agent_module.Gate = .none,
    /// The backends of `x-ymir/files/find`; null: the walk alone.
    search: ?*Searcher = null,
    /// Colours the code of the items; null: no item gets highlights.
    highlighter: ?*highlight.Highlighter = null,
    /// The grammar store of the session's tools (`x-ymir/grammars/*`); it outlives the runner.
    /// Null: no grammar counts as installed and `x-ymir/grammars/install` is unsupported.
    grammars: ?*Store = null,
    /// The global state folder: an oracle's seed file goes in its `oracle` folder. Empty: no
    /// seed file, so a main session asks for no oracle.
    state_root: []const u8 = "",
    /// Serves the subagent approvals this session holds; null: none.
    approvals: ?approval_module.Server = null,
    /// YMIR_STATE_DB names the user's ymir.db (`names_state_db`); false: settings/write
    /// refuses the global scope.
    state_db_named: bool = true,
};

/// The refusal of a global settings/write when YMIR_STATE_DB names no ymir.db.
/// Reference: src/runner/settings.odin:299 (`global_write`).
pub const NO_STATE_DB = "no global settings here: the runner knows no ymir.db (YMIR_STATE_DB)";

/// Whether `value` (YMIR_STATE_DB, else its old name YMIR_VAULT) is a JSON object with a
/// nonempty `db` string. Reference: src/runner/settings.odin:54-61 (`state_db_path`).
pub fn names_state_db(arena: std.mem.Allocator, value: []const u8) error{OutOfMemory}!bool {
    const Env = struct { db: []const u8 = "" };
    const parsed = std.json.parseFromSliceLeaky(Env, arena, value, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return parsed.db.len > 0;
}

/// `command` run in `folder` first: the line ends with 126 when the folder is gone.
fn in_folder(arena: std.mem.Allocator, folder: []const u8, command: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("cd -- '");
    for (folder) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeAll("' || exit 126\n");
    try w.writeAll(command);
    return out.written();
}

/// The end of `bytes` without a cut UTF-8 sequence at its end, and at least `from`: a delta
/// never splits a character.
fn utf8_end(bytes: []const u8, from: u64) usize {
    var end = bytes.len;
    // A sequence has at most 4 bytes: its lead byte is at most 3 bytes back.
    var back: usize = 0;
    while (back < 3 and back < end) : (back += 1) {
        const byte = bytes[end - 1 - back];
        if (byte & 0xC0 == 0x80) continue;
        const length = std.unicode.utf8ByteSequenceLength(byte) catch break;
        if (length > back + 1) end = end - 1 - back;
        break;
    }
    return @max(end, @as(usize, @intCast(from)));
}

/// A valid session id: 1 to 128 of `[A-Za-z0-9_-]`.
pub fn valid_session_id(id: []const u8) bool {
    if (id.len == 0 or id.len > SESSION_ID_BYTES_MAX) return false;
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// The text of an open failure, for `runner/failed` and the log.
pub fn open_error_text(
    buffer: []u8,
    session_id: []const u8,
    err: OpenError,
    holder_pid: u32,
) []const u8 {
    const result = switch (err) {
        error.Busy => if (holder_pid > 0)
            std.mem.print(
                buffer,
                "session {s} is busy: another ymir process (pid {d}) writes its session.db",
                .{ session_id, holder_pid },
            )
        else
            std.mem.print(
                buffer,
                "session {s} is busy: another ymir process writes its session.db",
                .{session_id},
            ),
        error.Backend => std.mem.print(
            buffer,
            "the session runner did not open: this build has no such backend",
            .{},
        ),
        else => std.mem.print(buffer, "the session runner did not open: {s}", .{@errorName(err)}),
    };
    return result catch buffer[0..0];
}

/// Writes the `runner/failed` line (with its LF).
pub fn write_failed(
    out: *std.Io.Writer,
    session_id: []const u8,
    message: []const u8,
) std.Io.Writer.Error!void {
    try out.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\",\"params\":{\"session\":");
    try codec.write_string(out, session_id);
    try out.writeAll(",\"message\":");
    try codec.write_string(out, message);
    try out.writeAll("}}\n");
}

const Forwarded = struct {
    author: ?protocol.Author = null,
    level: ?methods.Level = null,
};

/// The author and level the host appended to a forwarded request.
const Caller = struct {
    author: protocol.Author,
    /// The request named its author; false: `author` is `LOCAL_AUTHOR` by default.
    named: bool,
    /// Null: not through the host; the runner alone trusts its caller.
    level: ?methods.Level,

    fn admin(caller: Caller) bool {
        return caller.level == null or caller.level.? == .admin;
    }

    /// True when the caller is local (direct runner pipe or host-authenticated `"local"`).
    fn local(caller: Caller) bool {
        return std.mem.eql(u8, caller.author.via, "local");
    }

    /// The host lets a drive client call the admin methods: a local drive client is the
    /// session's user (docs/wire.md, Methods).
    fn drives(caller: Caller) bool {
        const level = caller.level orelse return true;
        return @backingInt(level) >= @backingInt(methods.Level.drive);
    }
};

/// A tool item that runs: its item id and what its events repeat. Owned by `gpa`.
const OpenTool = struct {
    item: []u8,
    call_id: []u8,
    name: []u8,
    args: []u8,
    /// The item of the tool call that runs this one; empty: none.
    parent: []u8 = &.{},
    /// The model asked for the call and it has not started.
    pending: bool = false,
    /// Wall-clock milliseconds when the tool call started (0: unknown).
    started_ms: i64 = 0,

    fn free(tool: *OpenTool, gpa: std.mem.Allocator) void {
        gpa.free(tool.item);
        gpa.free(tool.call_id);
        gpa.free(tool.name);
        gpa.free(tool.args);
        gpa.free(tool.parent);
        tool.* = undefined;
    }
};

/// A user's shell line from `command/exec`. Owned by `gpa`.
const UserCommand = struct {
    item: []u8,
    command: []u8,
    author_id: []u8,
    author_name: []u8,
    author_via: []u8,
    exclude: bool,
    slot: ?Procs.SlotId = null,
    /// The output bytes that went out as `item.delta`.
    sent: u64 = 0,

    fn author(command: *const UserCommand) protocol.Author {
        return .{ .id = command.author_id, .name = command.author_name, .via = command.author_via };
    }

    fn free(command: *UserCommand, gpa: std.mem.Allocator) void {
        gpa.free(command.item);
        gpa.free(command.command);
        gpa.free(command.author_id);
        gpa.free(command.author_name);
        gpa.free(command.author_via);
        command.* = undefined;
    }
};

/// A user's shell line runs at most as long as the bash tool's longest time limit.
const COMMAND_TIMEOUT_S: u32 = bash_tool.TIMEOUT_S_MAX;
/// The most bytes of shell lines that wait for the next turn: a few lines at the bash
/// tool's cap.
const COMMAND_CONTEXT_BYTES_MAX: u32 = 4 * @import("../harness/cap.zig").CAP;
/// The head of each shell line in the next prompt.
pub const COMMAND_CONTEXT_HEAD = "[the user ran a shell line]\n$ ";
/// The line after the output of a shell line that exited with a code other than 0.
pub const COMMAND_EXIT_LINE = "Command exited with code ";
/// The output of a shell line whose card the user denied.
pub const COMMAND_DENIED = "the user denied it";

/// The most tool calls open at once (the agent's batch limit).
const OPEN_TOOLS_MAX = 64;
/// The error of a tool call that the end of its turn stopped.
pub const TOOL_INTERRUPTED = "interrupted";

/// Why the runner ended an open tool call: the `stop_reason` of its details. Only `cancelled`
/// (the user) and `steered` (a message) are stops that a person asked for.
const ToolStop = enum {
    cancelled,
    steered,
    /// The turn ended with an error.
    turn_failed,
    /// The turn was done, and the call never ended.
    turn_ended,
    /// The backend's process or stream ended before the turn did.
    backend_ended,
    /// A limit of the session ended the turn.
    run_limit,
    /// A second call with the same id took its place.
    replaced,
    /// The session closed with the call open.
    host_closed,
    /// The runner of the call died: the session opened again.
    host_ended,

    /// The result of an open call that ends for this reason.
    fn output(stop: ToolStop) ToolOutput {
        return .{ .error_text = TOOL_INTERRUPTED, .details = switch (stop) {
            inline else => |tag| "{\"stop_reason\":\"" ++ @tagName(tag) ++ "\"}",
        } };
    }
};
/// The text of the notice that a stop adds (src/i18n/i18n.odin:892).
const INTERRUPTED_MARK = "Interrupted";

/// Opens the session. `out` takes every line the runner writes.
pub fn open(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    options: Options,
) OpenError!Runner {
    assert(valid_session_id(options.session));
    const now_ms = options.clock.wall_ms();
    const db_path = if (options.db_path) |path|
        try gpa.dupeSentinel(u8, path, 0)
    else
        session.db_path(gpa, options.root, options.session) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Session,
        };
    errdefer gpa.free(db_path);

    const file_root = open_file_root(io, options.root) catch |err| switch (err) {
        error.Canceled => return error.Session,
        error.Missing,
        error.Skipped,
        error.Refused,
        error.TooLong,
        error.Absolute,
        error.Drive,
        error.Parent,
        error.NulByte,
        error.TooDeep,
        => null,
    };
    errdefer if (file_root) |dir| dir.close(io);
    var project_db = try open_project_db(gpa, io, options.root);
    errdefer project_db.close();
    var writer = try open_writer(gpa, io, db_path, options, now_ms);
    errdefer writer.close();

    const session_id = try gpa.dupe(u8, options.session);
    errdefer gpa.free(session_id);
    const root = try gpa.dupe(u8, options.root);
    errdefer gpa.free(root);
    const state_root = try gpa.dupe(u8, options.state_root);
    errdefer gpa.free(state_root);
    const project_id = try read_project_id(gpa, io, options.root);
    errdefer gpa.free(project_id);

    var runner: Runner = .{
        .gpa = gpa,
        .io = io,
        .plugins = options.plugins,
        .limit = options.limit,
        .shells = options.shells,
        .gate = options.gate,
        .search = options.search,
        .highlighter = options.highlighter,
        .grammar_store = options.grammars,
        .clock = options.clock,
        .out = out,
        .agent = options.agent,
        .usage_reader = options.usage_reader,
        .ymir_db = options.ymir_db,
        .pricer = options.pricer,
        .tree_cost_reader = .init(options.pricer, session_id),
        .price_source = options.price_source,
        .grants = options.grants,
        .policy = options.policy,
        .reload = options.reload,
        .backend_sink = options.backend_sink,
        .subagent = options.subagent,
        .subagent_model = options.subagent_model,
        .run_thinking = options.run_thinking,
        .writer = writer,
        .project_db = project_db,
        .session_id = session_id,
        .session_db_path = db_path,
        .root = root,
        .file_root = file_root,
        .state_root = state_root,
        .approvals = options.approvals,
        .work = &.{},
        .home = &.{},
        .project_id = project_id,
        .settings_files = .{},
        .state_db_named = options.state_db_named,
        .settings_arena = .init(gpa),
        .settings = undefined,
        .settings_set_arena = .init(gpa),
        .languages_arena = .init(gpa),
        .id_epoch = now_ms,
    };
    errdefer runner.settings_arena.deinit();
    errdefer runner.settings_set_arena.deinit();
    errdefer runner.languages_arena.deinit();
    runner.settings_files = try copy_files(
        runner.settings_arena.allocator(),
        options.settings_files,
    );
    {
        const checks_files = try runner.settings_arena.allocator().alloc(
            []const u8,
            options.checks_files.len,
        );
        for (checks_files, options.checks_files) |*to, from| to.* =
            try runner.settings_arena.allocator().dupe(u8, from);
        runner.checks_files = checks_files;
    }
    {
        var read_arena: std.heap.ArenaAllocator = .init(gpa);
        defer read_arena.deinit();
        const raw = files.read_all(
            read_arena.allocator(),
            io,
            std.Io.Dir.cwd(),
            runner.settings_files,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Session,
        };
        // The first set: a bad file or value is named by the set and refused per value.
        var built = try runner.build_settings(&runner.settings_set_arena, &raw, true);
        runner.commit_languages(&built);
        runner.settings = built.loaded;
    }
    runner.sync_access_settings_to_db() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Session,
    };
    runner.work = try runner.settle_folders(options.launch_folder);
    errdefer gpa.free(runner.work);
    runner.home = try gpa.dupe(u8, options.home);
    errdefer gpa.free(runner.home);
    runner.backend = try runner.settle_backend(options.backend);
    runner.mail_hold = !options.subagent;
    if (runner.backend == .ymir and !options.subagent) {
        runner.saved_usage = MessageLog.restore_usage(gpa, runner.writer.db) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => no_usage: {
                std.log.warn("session: saved answer usage is not available: {t}", .{err});
                break :no_usage .{};
            },
        };
    }
    runner.turns = runner.count_turns() catch return error.Session;
    runner.end_stale_requests() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Session,
    };
    errdefer runner.turn.deinit(gpa);
    errdefer runner.queue.deinit(gpa);
    runner.queue.restore(gpa, runner.writer.db) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Session,
    };
    runner.end_stale_turn(options.session) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Session,
    };
    runner.restart_ledger_pending = !options.subagent and runner.turns > 0;
    if (runner.queue.len() > 0) runner.id_count = @intCast(runner.writer.last_seq);
    try runner.open_oracle();
    return runner;
}

/// An oracle session (its `x-ymir/oracle` setting row) reads its own history rows, which
/// the fork wrote; it never reads the seed. Before its first turn it takes main's calls.
/// Its report is the `oracleImport` of `session/read`.
fn open_oracle(runner: *Runner) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const setting = (oracle_seed.setting_of(arena, runner.writer.db) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => return,
    }) orelse return;
    var json: std.Io.Writer.Allocating = .init(arena);
    codec.encode(&json.writer, setting) catch return error.OutOfMemory;
    const report = try runner.gpa.dupe(u8, json.written());
    errdefer runner.gpa.free(report);
    const source = try runner.gpa.dupe(u8, setting.source);
    runner.oracle_import = report;
    runner.oracle_source = source;
    // A reopen after a turn does not take the calls back from main.
    if (runner.turns > 0) return;
    if (!valid_session_id(source)) return;
    var recipient_buffer: [RECIPIENT_BYTES]u8 = undefined;
    // A failure leaves main's calls with main: the oracle has nothing to answer.
    if (subagent_db.oracle_set(
        runner.project_db,
        recipient_of(&recipient_buffer, source),
        runner.session_id,
        "",
    )) |_| {} else |err| {
        std.log.warn("runner: main's calls stay with main: {t}", .{err});
    }
}

fn recipient_of(buffer: *[RECIPIENT_BYTES]u8, session_id: []const u8) []const u8 {
    return std.mem.print(buffer, SESSION_PREFIX ++ "{s}", .{session_id}) catch unreachable;
}

fn open_project_db(gpa: std.mem.Allocator, io: std.Io, root: []const u8) OpenError!store.Db {
    // The project's id first: its project.json and the local folder's .gitignore, which keeps
    // the databases and sessions out of the user's git status and of each tree print.
    _ = project_module.ensure_id(gpa, io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Project,
    };
    const state = paths.project_file(gpa, paths.Os.native, root, .state) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Project,
    };
    defer gpa.free(state);
    std.Io.Dir.cwd().createDirPath(io, state) catch return error.Project;
    const path = paths.project_file(
        gpa,
        paths.Os.native,
        root,
        .project_db,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Project,
    };
    defer gpa.free(path);
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    var refusal: store.Refusal = .{};
    return store.open(.project, path_z, .read_write, &refusal) catch |err| switch (err) {
        error.NoMemory => error.OutOfMemory,
        error.VersionNewer => error.Newer,
        else => error.Project,
    };
}

/// Takes the writer lock first: a second writer must never read MAX(seq) (lesson 275).
fn open_writer(
    gpa: std.mem.Allocator,
    io: std.Io,
    db_path: [:0]const u8,
    options: Options,
    now_ms: i64,
) OpenError!session.Writer {
    const tries_max = @divFloor(options.lock_wait_ms, LOCK_RETRY_MS) + 1;
    for (0..tries_max) |attempt| {
        const writer = session.Writer.open(gpa, io, db_path, options.session, now_ms);
        return writer catch |err| switch (err) {
            error.Busy => {
                if (attempt + 1 == tries_max) break;
                io.sleep(.fromMilliseconds(LOCK_RETRY_MS), .awake) catch return error.Busy;
                continue;
            },
            error.Newer => error.Newer,
            error.Session => error.Session,
            error.OutOfMemory => error.OutOfMemory,
        };
    }
    return error.Busy;
}

/// Reads `<root>/.ymir/local/project.json`'s `id`, falling back to `root` when absent.
pub fn read_project_id_or_root(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
) error{OutOfMemory}![]u8 {
    const id = try read_project_id(gpa, io, root);
    if (id.len > 0) return id;
    gpa.free(id);
    return gpa.dupe(u8, root);
}

fn read_project_id(gpa: std.mem.Allocator, io: std.Io, root: []const u8) error{OutOfMemory}![]u8 {
    const state = paths.project_file(gpa, paths.Os.native, root, .state) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return gpa.dupe(u8, ""),
    };
    defer gpa.free(state);
    const path = paths.join(
        gpa,
        paths.Os.native,
        &.{ state, "project.json" },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return gpa.dupe(u8, ""),
    };
    defer gpa.free(path);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(PROJECT_FILE_BYTES_MAX),
    ) catch return gpa.dupe(u8, "");
    const File = struct { id: []const u8 = "" };
    const file = codec.decode(File, arena, text, null) catch return gpa.dupe(u8, "");
    return gpa.dupe(u8, file.id);
}

fn copy_files(arena: std.mem.Allocator, from: files.Files) error{OutOfMemory}!files.Files {
    var to: files.Files = .{};
    if (from.global) |path| to.global = try arena.dupe(u8, path);
    if (from.shared) |path| to.shared = try arena.dupe(u8, path);
    if (from.local) |path| to.local = try arena.dupe(u8, path);
    if (from.session) |path| to.session = try arena.dupe(u8, path);
    return to;
}

/// The session's working folder: its stored row, else (a new session) the folder that
/// `session_start` picks, stored with the project root. A session with events and no row
/// works in its project root.
fn settle_folders(runner: *Runner, launch_folder: []const u8) OpenError![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (runner.setting_row(arena, WORK_DIR_KEY) catch return error.Session) |text| {
        if (layers.plain_string(text)) |path| return runner.gpa.dupe(u8, path);
    }
    if (runner.writer.last_seq > 0) return runner.gpa.dupe(u8, runner.root);
    const start = Folders.SessionStart.of((try layers.merge(
        arena,
        &runner.settings.stack,
        "session_start",
    )).value);
    const work = if (start == .git_root) runner.root else launch_folder;
    runner.store_setting_row(arena, WORK_DIR_KEY, work) catch return error.Session;
    runner.store_setting_row(arena, PROJECT_ROOT_KEY, runner.root) catch return error.Session;
    return runner.gpa.dupe(u8, work);
}

/// The session's backend: the stored one; at the first open of a new session the given one
/// (else ymir) is stored. A session with events and no row (another server wrote it) runs
/// ymir and gets no row: an open that reads a session writes nothing. A stored name that
/// this build does not know is an error.
fn settle_backend(runner: *Runner, given: ?Backend) OpenError!Backend {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (runner.setting_row(arena, BACKEND_KEY) catch return error.Session) |text| {
        const stored = try claude_module.backend_of(
            layers.plain_string(text) orelse return error.Backend,
        );
        if (runner.subagent and runner.backend_sink.can_switch()) {
            if (given) |target| if (target != stored and target != .fake) {
                runner.store_setting_row(
                    arena,
                    BACKEND_KEY,
                    @tagName(target),
                ) catch return error.Session;
                return target;
            };
        }
        return stored;
    }
    if (runner.writer.last_seq > 0) return .ymir;
    const backend = given orelse .ymir;
    runner.store_setting_row(arena, BACKEND_KEY, @tagName(backend)) catch return error.Session;
    return backend;
}

fn setting_row(runner: *Runner, arena: std.mem.Allocator, key: []const u8) !?[]const u8 {
    var statement = try runner.writer.db.prepare("SELECT value FROM setting WHERE key = ?");
    defer statement.finalize();
    try statement.bind_text(1, key);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

fn store_setting_row(
    runner: *Runner,
    arena: std.mem.Allocator,
    key: []const u8,
    path: []const u8,
) !void {
    var text: std.Io.Writer.Allocating = .init(arena);
    try codec.write_string(&text.writer, path);
    try runner.store_setting_json(key, text.written());
}

fn store_setting_json(runner: *Runner, key: []const u8, json_value: []const u8) !void {
    var statement = try runner.writer.db.prepare(
        "INSERT OR REPLACE INTO setting (key, value, author, at) VALUES (?, ?, 'local', ?)",
    );
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_text(2, json_value);
    try statement.bind_int(3, runner.clock.wall_ms());
    _ = try statement.step();
}

/// An access-control setting synchronized between layered JSON files and `session.db`. A key
/// with `clear` loses its row when no file holds it: a stale row would keep a removed rule or
/// host.
const SyncedKey = struct { name: []const u8, clear: bool = false };

/// Effective access-control settings synchronized between layered JSON files and `session.db`.
const SYNCED_ACCESS_KEYS = [_]SyncedKey{
    .{ .name = "policy_enabled" },
    .{ .name = "policy_default" },
    .{ .name = "sandbox" },
    .{ .name = "sandbox_level" },
    .{ .name = "sandbox_net" },
    .{ .name = "mode" },
    .{ .name = "policy", .clear = true },
    .{ .name = "net_allow", .clear = true },
    .{ .name = "sandbox_bash" },
};

/// Synchronizes the effective merged access-control settings into `session.db` whenever a value
/// differs from the currently persisted row (idempotent across restarts).
fn sync_access_settings_to_db(runner: *Runner) !void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (SYNCED_ACCESS_KEYS) |synced| {
        const merged = try layers.merge(arena, &runner.settings.stack, synced.name);
        const existing = try runner.setting_row(arena, synced.name);
        const value = merged.value orelse {
            if (synced.clear and existing != null) try runner.delete_setting_row(synced.name);
            continue;
        };
        if (existing) |row| {
            if (std.mem.eql(u8, row, value)) continue;
        }
        try runner.store_setting_json(synced.name, value);
    }
}

fn delete_setting_row(runner: *Runner, key: []const u8) !void {
    var statement = try runner.writer.db.prepare("DELETE FROM setting WHERE key = ?");
    defer statement.finalize();
    try statement.bind_text(1, key);
    _ = try statement.step();
}
fn count_turns(runner: *Runner) !i64 {
    var statement = try runner.writer.db.prepare(
        "SELECT COUNT(*) FROM event WHERE type = 'turn.started'",
    );
    defer statement.finalize();
    _ = try statement.step();
    return statement.column_int(0);
}

fn end_stale_requests(runner: *Runner) !void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const StaleReq = struct { request: []const u8, turn: ?[]const u8, item: ?[]const u8 };
    var stale: std.ArrayList(StaleReq) = .empty;
    {
        var statement = try runner.writer.db.prepare(
            "SELECT json_extract(o.data, '$.data.request'), o.turn, o.item FROM event o " ++
                "WHERE o.type = 'request.opened' AND json_valid(o.data) " ++
                "AND NOT EXISTS (SELECT 1 FROM event r WHERE r.type = 'request.resolved' " ++
                "AND json_valid(r.data) AND json_extract(r.data, '$.data.request') = " ++
                "json_extract(o.data, '$.data.request')) ORDER BY o.seq ASC",
        );
        defer statement.finalize();
        while (try statement.step()) {
            const req = statement.column_text(0);
            if (req.len == 0) continue;
            const turn = statement.column_text(1);
            const item = statement.column_text(2);
            try stale.append(arena, .{
                .request = try arena.dupe(u8, req),
                .turn = if (turn.len > 0) try arena.dupe(u8, turn) else null,
                .item = if (item.len > 0) try arena.dupe(u8, item) else null,
            });
        }
    }
    for (stale.items) |entry| {
        const resolved: protocol.RequestResolvedData = .{
            .request = entry.request,
            .decision = .{ .json = "{\"cancelled\":true}" },
            .author = LOCAL_AUTHOR,
        };
        _ = try runner.publish(
            .@"request.resolved",
            entry.turn,
            entry.item,
            LOCAL_AUTHOR,
            resolved,
            null,
        );
    }
}

fn end_stale_turn(runner: *Runner, session_id: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const ids: []const []const u8 = if (runner.queue.len() > 0)
        try Queue.read_by_agent(arena_state.allocator(), runner.writer.db, session_id)
    else
        &.{};
    var buffer: [256]u8 = undefined;
    const turn = try runner.writer.stale_turn(&buffer) orelse {
        // The turn ended without these user items: the next turn shows them and does not send them.
        for (ids) |id| {
            const index = runner.queue.find(id) orelse continue;
            runner.queue.entries.items[index].handoff = .offered;
        }
        return;
    };
    var copy: [256]u8 = undefined;
    @memcpy(copy[0..turn.len], turn);
    try runner.end_stale_tools(copy[0..turn.len]);
    if (ids.len > 0) {
        try runner.turn.appendSlice(runner.gpa, copy[0..turn.len]);
        defer runner.turn.clearRetainingCapacity();
        for (ids) |id| {
            const index = runner.queue.find(id) orelse continue;
            try runner.publish_read(index, runner.queue.entries.items[index].user_item());
        }
    }
    _ = try runner.publish(.@"turn.completed", copy[0..turn.len], null, null, protocol
        .TurnCompletedData{
        .status = .interrupted,
        .usage = zero_usage,
    }, null);
}

/// The tool calls that `turn` left open when its runner died end failed, in start order.
fn end_stale_tools(runner: *Runner, turn: []const u8) !void {
    assert(!runner.busy());
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stale: std.ArrayList(OpenTool) = .empty;
    {
        var statement = try runner.writer.db.prepare(
            "SELECT id, json_extract(data, '$.data.\"x-ymir/call_id\"'), " ++
                "json_extract(data, '$.data.tool'), json_extract(data, '$.data.args'), " ++
                "json_extract(data, '$.data.parent'), json_extract(data, '$.data.started_ms') " ++
                "FROM item WHERE kind = 'tool_call' AND json_valid(data) " ++
                "AND json_extract(data, '$.status') = 'running' " ++
                "AND json_extract(data, '$.turn') = ? ORDER BY seq LIMIT ?",
        );
        defer statement.finalize();
        try statement.bind_text(1, turn);
        try statement.bind_int(2, OPEN_TOOLS_MAX);
        while (try statement.step()) try stale.append(arena, .{
            .item = try arena.dupe(u8, statement.column_text(0)),
            .call_id = try arena.dupe(u8, statement.column_text(1)),
            .name = try arena.dupe(u8, statement.column_text(2)),
            .args = try arena.dupe(u8, statement.column_text(3)),
            .parent = try arena.dupe(u8, statement.column_text(4)),
            .started_ms = statement.column_int(5),
        });
    }
    if (stale.items.len == 0) return;
    // The items name the turn that ran them.
    try runner.turn.appendSlice(runner.gpa, turn);
    defer runner.turn.clearRetainingCapacity();
    for (stale.items) |*tool| {
        const ended = ToolStop.host_ended.output();
        try runner.publish_tool_item(.@"item.completed", tool, .failed, ended);
    }
}

/// Ends the finds and the grammar jobs and waits for their threads. Call it before the
/// loop that their wakes post to goes; `close` calls it too.
pub fn end_jobs(runner: *Runner) void {
    if (runner.finds) |finds| finds.destroy();
    runner.finds = null;
    if (runner.grammar_jobs) |jobs| jobs.destroy();
    runner.grammar_jobs = null;
    if (runner.rpc_jobs) |jobs| jobs.destroy();
    runner.rpc_jobs = null;
    runner.fff_jobs.deinit(runner.gpa, runner.io);
}

/// Ends a running turn as interrupted, then writes nothing more and releases the lock.
pub fn close(runner: *Runner) void {
    runner.close_ask() catch |err| std.log.warn(
        "runner: the question card was not closed at close: {t}",
        .{err},
    );
    if (runner.turn.items.len > 0) {
        _ = runner.agent.abort();
        runner.cancel_approval() catch |err| std.log.warn(
            "runner: the approval was not cancelled at close: {t}",
            .{err},
        );
        runner.end_turn(.interrupted, .host_closed, false) catch |err| std.log.warn(
            "runner: the turn did not end at close: {t}",
            .{err},
        );
    }
    if (runner.user_command) |command| {
        if (command.slot) |id| runner.shells.?.cancel(id, .kill);
        runner.finish_command(.failed, TOOL_INTERRUPTED, null) catch |err| std.log.warn(
            "runner: the shell line did not end at close: {t}",
            .{err},
        );
    }
    // The finds and the grammar jobs end before the root and the searcher go.
    runner.end_jobs();
    for (runner.open_tools.items) |*tool| tool.free(runner.gpa);
    runner.open_tool_ids.deinit(runner.gpa);
    runner.open_tools.deinit(runner.gpa);
    runner.approval_request.deinit(runner.gpa);
    runner.approval_call.deinit(runner.gpa);
    runner.approval_item.deinit(runner.gpa);
    runner.approval_asked.deinit(runner.gpa);
    runner.approval_queue.deinit(runner.gpa);
    runner.queue_card.deinit(runner.gpa);
    runner.resolved_request.deinit(runner.gpa);
    runner.ask_request.deinit(runner.gpa);
    runner.ask_item.deinit(runner.gpa);
    // A closing oracle gives main's calls back; it cannot end a later oracle.
    if (runner.oracle_source.len > 0 and valid_session_id(runner.oracle_source)) {
        var recipient_buffer: [RECIPIENT_BYTES]u8 = undefined;
        if (subagent_db.oracle_set(
            runner.project_db,
            recipient_of(&recipient_buffer, runner.oracle_source),
            "",
            runner.session_id,
        )) |_| {} else |err| {
            std.log.warn("runner: main's calls were not given back: {t}", .{err});
        }
    }
    runner.drop_seed_file();
    runner.gpa.free(runner.oracle_source);
    runner.gpa.free(runner.oracle_import);
    runner.release_standalone_claims();
    runner.writer.close();
    runner.project_db.close();
    if (runner.file_root) |dir| dir.close(runner.io);
    if (runner.backlog_db) |*db| db.close();
    runner.turn_said_ids.deinit(runner.gpa);
    runner.queue.deinit(runner.gpa);
    runner.command_context.deinit(runner.gpa);
    runner.turn.deinit(runner.gpa);
    runner.message_id.deinit(runner.gpa);
    runner.message_text.deinit(runner.gpa);
    runner.reasoning_id.deinit(runner.gpa);
    runner.reasoning_text.deinit(runner.gpa);
    runner.last_text.deinit(runner.gpa);
    runner.settings_arena.deinit();
    runner.settings_set_arena.deinit();
    runner.languages_arena.deinit();
    runner.tree_cost_reader.deinit();
    runner.gpa.free(runner.session_id);
    runner.gpa.free(runner.root);
    runner.gpa.free(runner.session_db_path);
    runner.gpa.free(runner.state_root);
    runner.gpa.free(runner.work);
    runner.gpa.free(runner.home);
    runner.gpa.free(runner.project_id);
    runner.* = undefined;
}

/// Release claims before the session lock goes. The next waiter takes them in the same
/// transaction, just as it does when the scheduler ends a subagent.
fn release_standalone_claims(runner: *const Runner) void {
    const claimant = runner.standalone_claimant orelse return;
    var memory: std.heap.ArenaAllocator = .init(runner.gpa);
    defer memory.deinit();
    const notes = subagent_db.claim_standalone_release(
        runner.project_db,
        memory.allocator(),
        claimant,
        runner.clock.wall_ms(),
    ) catch |err| {
        std.log.warn("runner: standalone claims were not released: {t}", .{err});
        return;
    };
    if (notes.len == 0) return;
    const Bell = @import("../subagent/bell.zig");
    var bell = Bell.open(runner.io) catch |err| {
        std.log.warn("runner: could not ring claim recipients: {t}", .{err});
        return;
    };
    defer bell.close(runner.io);
    for (notes) |note| {
        var buffer: [16]u16 = undefined;
        const ports = subagent_db.bell_ports(runner.project_db, note.to, &buffer) catch continue;
        for (ports) |port| bell.ring(runner.io, port);
    }
}

pub fn last_seq(runner: *const Runner) i64 {
    return runner.writer.last_seq;
}

pub fn busy(runner: *const Runner) bool {
    return runner.turn.items.len > 0;
}

/// The loop has an oracle check to make: an oracle session, a busy main, an open cycle,
/// or the first check after the open.
pub fn oracle_wants_check(runner: *const Runner) bool {
    if (runner.oracle_source.len > 0 or runner.busy()) return true;
    return runner.oracle_cycle.asked_ms != 0 or runner.oracle_open or runner.oracle_checked_ms == 0;
}

/// One oracle check, at most once per `ORACLE_CHECK_MS`. Main: reads its calls and its
/// handler row, asks `oracle.check` and publishes `x-ymir/oracle` for an ask or an end.
/// An oracle: an idle one takes the calls that wait into a turn. A failed read changes
/// nothing: the next check reads again.
pub fn oracle_check(runner: *Runner) !void {
    const now = runner.clock.wall_ms();
    if (runner.oracle_checked_ms != 0 and now - runner.oracle_checked_ms < ORACLE_CHECK_MS) return;
    runner.oracle_checked_ms = now;
    if (runner.oracle_source.len > 0) return runner.oracle_answer();
    var recipient_buffer: [RECIPIENT_BYTES]u8 = undefined;
    const recipient = recipient_of(&recipient_buffer, runner.session_id);
    const db = runner.project_db;
    var ids: [ORACLE_CALLS_MAX]i64 = undefined;
    const waiting = subagent_db.calls_waiting(db, recipient, &ids) catch return;
    var handler_buffer: [SESSION_ID_BYTES_MAX]u8 = undefined;
    const handler = (subagent_db.oracle_handler(
        db,
        &handler_buffer,
        recipient,
    ) catch return) orelse "";
    const routed: u32 = if (handler.len > 0)
        subagent_db.oracle_routed_open(db, recipient, handler) catch return
    else
        0;
    runner.oracle_open = handler.len > 0;
    const input: oracle_module.Input = .{
        .busy = oracle_module.busy(runner.busy(), .disabled),
        .asking = runner.approval_request.items.len > 0,
        .waiting = @intCast(waiting.ids.len),
        .oldest_at_ms = waiting.oldest_at_ms,
        .oracle_open = handler.len > 0,
        .routed_open = routed,
    };
    const decision = oracle_module.check(runner.oracle_cycle, input, now);
    switch (decision) {
        .none => return,
        .ask => {
            const generation = runner.oracle_cycle.generation + 1;
            // The seed is the path of a new seed file of the capture of the last provider
            // request: the host gets it with the capture row in its note, the clients get
            // it in the event. No request yet or no file: no oracle; the cycle waits
            // ORACLE_AGAIN_MS.
            const row = runner.agent.capture();
            var seed_buffer: [oracle_seed.SEED_PATH_BYTES_MAX]u8 = undefined;
            const seed_file: ?[]const u8 = if (row > 0)
                try runner.oracle_seed_file(&seed_buffer, generation, row)
            else
                null;
            if (seed_file) |seed| {
                runner.drop_seed_file();
                @memcpy(runner.oracle_seed_path[0..seed.len], seed);
                runner.oracle_seed_path_len = @intCast(seed.len);
                try oracle_seed.write_note(
                    runner.out,
                    .{ .seed = seed, .generation = generation, .row = row },
                );
                _ = try runner.publish(.@"x-ymir/oracle", null, null, null, protocol.XOracleData{
                    .end = false,
                    .session = runner.session_id,
                    .seed = seed,
                    .generation = generation,
                    .asking = input.asking,
                    .calls = waiting.ids,
                }, null);
            }
        },
        .end => {
            // The unanswered calls of the oracle are main's again.
            if (handler.len > 0) {
                _ = subagent_db.oracle_set(db, recipient, "", handler) catch return;
            }
            runner.oracle_open = false;
            runner.drop_seed_file();
            _ = try runner.publish(.@"x-ymir/oracle", null, null, null, protocol.XOracleData{
                .end = true,
                .session = runner.session_id,
                .seed = "",
                .generation = runner.oracle_cycle.generation,
                .asking = false,
                .calls = &.{},
            }, null);
        },
    }
    runner.oracle_cycle = oracle_module.apply(runner.oracle_cycle, decision, now);
}

/// Removes main's newest seed file, if any.
fn drop_seed_file(runner: *Runner) void {
    if (runner.oracle_seed_path_len == 0) return;
    oracle_seed.remove_seed_file(
        runner.io,
        runner.oracle_seed_path[0..runner.oracle_seed_path_len],
    );
    runner.oracle_seed_path_len = 0;
}

/// Writes the seed file of capture row `row` for the ask of `generation`, with a new
/// capture id. Returns its path in `buffer`; null: no state folder, or the history or the
/// file failed (logged).
fn oracle_seed_file(
    runner: *Runner,
    buffer: *[oracle_seed.SEED_PATH_BYTES_MAX]u8,
    generation: u32,
    row: i64,
) error{OutOfMemory}!?[]const u8 {
    assert(row > 0);
    if (runner.state_root.len == 0) return null;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = oracle_seed.capture_rows(
        arena,
        runner.writer.db,
        row,
        runner.clock.wall_ms(),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |rest| {
            std.log.warn("oracle: the capture of row {d} was not read: {t}", .{ row, rest });
            return null;
        },
    };
    // The capture id and the folder's name: two version 4 UUIDs.
    var random: [32]u8 = undefined;
    runner.io.random(&random);
    const id = oracle_seed.capture_id(random[0..16].*);
    var text: std.Io.Writer.Allocating = .init(arena);
    oracle_seed.encode_seed(&text, .{
        .source = runner.session_id,
        .generation = generation,
        .id = &id,
        .cache_key = runner.session_id,
    }, rows) catch return error.OutOfMemory;
    return oracle_seed.write_seed_file(
        runner.io,
        buffer,
        runner.state_root,
        oracle_seed.capture_id(random[16..32].*),
        text.written(),
    ) catch |err| {
        std.log.warn("oracle: the seed file was not written: {t}", .{err});
        return null;
    };
}

/// An idle oracle takes the calls that wait for main (only calls, only while it is their
/// handler) and answers them in one turn.
fn oracle_answer(runner: *Runner) !void {
    if (runner.busy() or runner.queue.over_full()) return;
    if (!valid_session_id(runner.oracle_source)) return;
    var recipient_buffer: [RECIPIENT_BYTES]u8 = undefined;
    const recipient = recipient_of(&recipient_buffer, runner.oracle_source);
    const mails = subagent_db.oracle_take(
        runner.project_db,
        runner.gpa,
        recipient,
        runner.session_id,
        ORACLE_CALLS_MAX,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer subagent_db.Mail.free_all(runner.gpa, mails);
    if (mails.len == 0) return;
    var text: std.Io.Writer.Allocating = .init(runner.gpa);
    defer text.deinit();
    text.writer.writeAll(ORACLE_INTRO) catch return error.OutOfMemory;
    for (mails) |*mail| {
        text.writer.writeAll("\n\n") catch return error.OutOfMemory;
        mail.write_prompt(&text.writer) catch return error.OutOfMemory;
    }
    var id_buffer: [ID_BYTES]u8 = undefined;
    const user_id = runner.new_id(&id_buffer, "u");
    try runner.begin_turn(user_id, .{ .text = text.written() }, .steer, LOCAL_AUTHOR);
}

/// Main's mail watch, at most once per `ORACLE_CHECK_MS`: an idle main takes the mail for
/// `sup:<session>` into a new turn, each row as `Mail.write_notice` (ymir's own as its text).
/// Busy, its mail waits (a call may go to an oracle);
/// while an oracle cycle is open (an ask or a handler row), the calls wait for its end:
/// the oracle check ends it first. A failed read changes nothing.
pub fn mail_watch(runner: *Runner) !void {
    return runner.mail_watch_inner(false);
}

/// Immediate mail watch triggered by a UDP bell ring, bypassing the `ORACLE_CHECK_MS` throttle.
pub fn wake_mail_watch(runner: *Runner) MailTurnError!void {
    return runner.mail_watch_inner(true);
}
fn mail_watch_inner(runner: *Runner, force: bool) !void {
    if (runner.oracle_source.len > 0) return;
    if (runner.mail_hold) {
        const held_ms = runner.clock.wall_ms();
        const recent = held_ms - runner.mail_checked_ms < ORACLE_CHECK_MS;
        if (!force and runner.mail_checked_ms != 0 and recent) return;
        runner.mail_checked_ms = held_ms;
        return runner.held_tell();
    }
    // Released: the app hides Continue.
    if (runner.mail_held != 0) try runner.held_tell();
    if (runner.busy() or runner.oracle_open) return;
    if (runner.user_command != null) return;
    if (runner.oracle_cycle.asked_ms != 0) return;
    const now = runner.clock.wall_ms();
    if (!force and runner.mail_checked_ms != 0 and now - runner.mail_checked_ms < ORACLE_CHECK_MS) {
        return;
    }
    runner.mail_checked_ms = now;
    var recipient_buffer: [RECIPIENT_BYTES]u8 = undefined;
    const recipient = recipient_of(&recipient_buffer, runner.session_id);
    // The handler row of an oracle that opened after the last oracle check.
    var handler_buffer: [SESSION_ID_BYTES_MAX]u8 = undefined;
    const handler = subagent_db.oracle_handler(
        runner.project_db,
        &handler_buffer,
        recipient,
    ) catch return;
    if (handler != null and handler.?.len > 0) return;
    if (runner.holds_mail_wait) return;
    const mails = subagent_db.mail_take_idle(
        runner.project_db,
        runner.gpa,
        recipient,
        ORACLE_CALLS_MAX,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer subagent_db.Mail.free_all(runner.gpa, mails);
    if (mails.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const text = try NoteSources.mail_delivery(arena_state.allocator(), runner.io, mails);
    try runner.begin_mail_turn(text);
}

/// The user acts (a prompt, Continue, a continuation's grant): held mail goes with it, and
/// later mail starts turns again. The next watch runs at once. A client can have the count of this
/// mail from `project/sessions`, before this runner told one: then the next watch tells zero.
fn mail_release(runner: *Runner) void {
    if (!runner.mail_hold) return;
    runner.mail_hold = false;
    runner.mail_checked_ms = 0;
    if (runner.mail_held > 0) return;
    var recipient_buffer: [RECIPIENT_BYTES]u8 = undefined;
    const recipient = recipient_of(&recipient_buffer, runner.session_id);
    runner.mail_held = subagent_db.mail_unread(runner.project_db, recipient) catch |err| {
        std.log.warn("runner: the held mail was not counted: {t}", .{err});
        return;
    };
}

/// Main's held mail as the app's inbox: the unread count, and one entry per line of
/// `who: kind` for the first `HELD_NAMED_MAX` rows (then `… N more`). Released: zero. Told
/// only when the count changes. A failed read changes nothing.
fn held_tell(runner: *Runner) !void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lines: std.Io.Writer.Allocating = .init(arena);
    var count: u32 = 0;
    if (runner.mail_hold) {
        var recipient_buffer: [RECIPIENT_BYTES]u8 = undefined;
        const recipient = recipient_of(&recipient_buffer, runner.session_id);
        const db = runner.project_db;
        const heads = subagent_db.mail_unread_heads(
            db,
            arena,
            recipient,
            HELD_NAMED_MAX,
        ) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
        count = subagent_db.mail_unread(db, recipient) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        for (heads, 0..) |*mail, index| {
            const separator: []const u8 = if (index > 0) "\n" else "";
            lines.writer.print("{s}{s}: {s}", .{
                separator, who_name(mail.sender), held_kind(mail),
            }) catch return error.OutOfMemory;
        }
        if (count > HELD_NAMED_MAX) lines.writer.print(
            "\n… {d} more",
            .{count - HELD_NAMED_MAX},
        ) catch return error.OutOfMemory;
    }
    if (count == runner.mail_held) return;
    runner.mail_held = count;
    var entries: std.ArrayList(protocol.MailEntry) = .empty;
    if (count > 0) {
        var time_buffer: [24]u8 = undefined;
        const at = runner.now_text(&time_buffer);
        var split = std.mem.splitScalar(u8, lines.written(), '\n');
        while (split.next()) |line| {
            try entries.append(arena, .{
                .id = try arena.print("held-{d}", .{entries.items.len + 1}),
                .from = "",
                .text = std.mem.trimEnd(u8, line, "\r"),
                .at = at,
            });
        }
    }
    _ = try runner.publish(
        .@"inbox.updated",
        runner.turn_or_null(),
        null,
        null,
        protocol.InboxUpdatedData{ .count = count, .items = entries.items },
        null,
    );
}

/// Who a mail is from, read: "everyone" for `*`, "orchestrator" for `orchestrator` and the
/// `sup:<session>` ids.
fn who_name(sender: []const u8) []const u8 {
    if (std.mem.eql(u8, sender, "*")) return "everyone";
    if (std.mem.eql(u8, sender, "orchestrator")) return "orchestrator";
    if (std.mem.startsWith(u8, sender, SESSION_PREFIX)) return "orchestrator";
    return sender;
}

/// A held mail's kind: the tag of a `[tag] …` text (`[ymir_subagent completed] …`), else call
/// or message.
fn held_kind(mail: *const subagent_db.Mail) []const u8 {
    if (std.mem.startsWith(u8, mail.text, "[")) {
        if (std.mem.findScalar(u8, mail.text, ']')) |end| {
            if (end > 1) return mail.text[1..end];
        }
    }
    return if (mail.call) "call" else "message";
}

pub const MailTurnError = @typeInfo(@typeInfo(
    @TypeOf(begin_turn),
).@"fn".return_type.?).error_union.error_set;

/// Submit a wake as mail, not as a user instruction.
pub fn begin_mail_turn(runner: *Runner, text: []const u8) MailTurnError!void {
    var id_buffer: [ID_BYTES]u8 = undefined;
    const user_id = runner.new_id(&id_buffer, "u");
    try runner.begin_prompt(user_id, .{ .text = text }, .steer, LOCAL_AUTHOR, .mail);
}

/// The running turn has output to pull: call `step`. An open approval waits for its answer.
pub fn wants_step(runner: *const Runner) bool {
    if (runner.retry_wait_ns() != null) return false;
    if (!runner.busy()) return runner.user_command == null and runner.queue.next_prompt() != null;
    return runner.approval_request.items.len == 0 and !runner.agent_waiting;
}

/// The time until the step after a failed one; null: no wait.
pub fn retry_wait_ns(runner: *const Runner) ?u64 {
    const at = runner.retry_at_ns orelse return null;
    const now = runner.clock.monotonic_ns();
    return if (at > now) at - now else null;
}

/// The next step waits: RETRY_STEP_NS after the first failure, two times longer after each more.
fn delay_step(runner: *Runner) void {
    const shift: u6 = @intCast(@min(runner.retry_count, RETRY_DOUBLINGS_MAX));
    runner.retry_at_ns = runner.clock.monotonic_ns() + (RETRY_STEP_NS << shift);
    runner.retry_count +|= 1;
}

fn step_worked(runner: *Runner) void {
    runner.retry_at_ns = null;
    runner.retry_count = 0;
}

/// Ends the wait of an old failure. `line` takes the place of the error that the clients show.
fn end_wait(runner: *Runner, line: []const u8) !void {
    runner.step_worked();
    if (!runner.queue_waits) return;
    runner.queue_waits = false;
    _ = try runner.publish(
        .@"status.updated",
        runner.turn_or_null(),
        null,
        null,
        protocol.StatusUpdatedData{
            .busy = runner.busy(),
            .status_line = line,
            .@"x-ymir/level" = .info,
        },
        null,
    );
}

/// The running turn waits for the agent's own thread: the loop waits for its wake.
pub fn waits_for_agent(runner: *const Runner) bool {
    return runner.busy() and runner.agent_waiting;
}

/// The agent's wake came (or the loop's fallback timeout passed): pull again.
pub fn agent_woke(runner: *Runner) void {
    runner.agent_waiting = false;
}

/// The id of the open approval request; empty: none.
pub fn open_request(runner: *const Runner) []const u8 {
    return runner.approval_request.items;
}

/// Writes the `runner/ready` line.
pub fn write_ready(runner: *Runner) std.Io.Writer.Error!void {
    try runner.out.writeAll(
        "{\"jsonrpc\":\"2.0\",\"method\":\"runner/ready\",\"params\":{\"session\":",
    );
    try codec.write_string(runner.out, runner.session_id);
    try runner.out.print(
        ",\"last_seq\":{d},\"queue_update\":true}}}}\n",
        .{runner.writer.last_seq},
    );
}

// Events

const zero_usage: protocol.Usage = .{
    .input = 0,
    .output = 0,
    .cache_read = 0,
    .cache_write = 0,
    .cost = 0,
};

fn new_id(runner: *Runner, buffer: *[ID_BYTES]u8, prefix: []const u8) []const u8 {
    runner.id_count += 1;
    return std.mem.print(
        buffer,
        "{s}{d}.{d}",
        .{ prefix, runner.id_epoch, runner.id_count },
    ) catch unreachable;
}

fn now_text(runner: *Runner, buffer: *[24]u8) []const u8 {
    return session.rfc3339_ms(buffer, runner.clock.wall_ms());
}

/// Publishes one event: a durable one is stored first (with `item` when it is not null),
/// then its line goes out. Returns its seq (0: not durable). An event that is not stored
/// goes out without a seq, then an error `status.updated`, and the call fails.
fn publish(
    runner: *Runner,
    comptime event_type: protocol.EventType,
    turn: ?[]const u8,
    item_id: ?[]const u8,
    author: ?protocol.Author,
    // TODO: Event payloads vary by type; derive the payload type from the event tag.
    data: anytype,
    // TODO: Items vary by kind or are absent; use typed item envelopes.
    item: anytype,
) !i64 {
    var time_buffer: [24]u8 = undefined;
    const at_ms = runner.clock.wall_ms();
    const params: protocol.EventOf(@TypeOf(data)) = .{
        .session = runner.session_id,
        .turn = turn,
        .item = item_id,
        .type = event_type,
        .author = author,
        .at = session.rfc3339_ms(&time_buffer, at_ms),
        .data = data,
    };
    if (!comptime event_type.durable()) {
        try event.write_event(runner.out, params);
        try runner.out.writeByte('\n');
        return 0;
    }
    const sink = telemetry.route_trace();
    const started = if (sink != null) runner.clock.monotonic_ns() else 0;
    const seq = runner.writer.append(at_ms, params, item) catch |err| switch (err) {
        error.Store => {
            try runner.out.writeAll(session.EVENT_PREFIX);
            try codec.encode(runner.out, params);
            try runner.out.writeAll("}\n");
            _ = try runner.publish(.@"status.updated", runner.turn_or_null(), null, null, protocol
                .StatusUpdatedData{
                .busy = runner.busy(),
                .status_line = "session.db: an event was not stored",
                .@"x-ymir/level" = .@"error",
            }, null);
            return error.Store;
        },
        else => |e| return e,
    };
    if (sink) |trace| {
        const stop = runner.clock.monotonic_ns();
        const turn_id = if (turn) |value| std.hash.Wyhash.hash(0, value) else 0;
        const slot = if (item_id) |value| std.hash.Wyhash.hash(0, value) else 0;
        var record: telemetry.RouteTrace.Record = .{
            .phase = .db,
            .action = trace.current,
            .start_ns = started,
            .elapsed_ns = stop - started,
            .turn = turn_id,
            .slot = slot,
            .id = @intCast(seq),
        };
        trace.put(record);
        record.start_ns = stop;
        record.elapsed_ns = 0;
        const phase: ?telemetry.RouteTrace.Phase = switch (event_type) {
            .@"turn.started" => .turn_start,
            .@"turn.completed" => .turn_end,
            .@"item.started", .@"item.completed" => if (@hasField(@TypeOf(data), "kind") and
                data.kind == .tool_call) (if (event_type == .@"item.started")
                .tool_start
            else
                .tool_end) else null,
            else => null,
        };
        if (phase) |tag| {
            record.phase = tag;
            trace.put(record);
        }
    }
    var parts = [_][]const u8{ session.EVENT_PREFIX, runner.writer.params_json(), "}\n" };
    try runner.out.writeVecAll(&parts);
    return seq;
}

/// The Install notice of a missing grammar (not stored).
pub fn publish_grammar_notice(runner: *Runner, data: protocol.XGrammarNoticeData) !void {
    _ = try runner.publish(.@"x-ymir/grammar.notice", null, null, null, data, null);
}

fn turn_or_null(runner: *const Runner) ?[]const u8 {
    return if (runner.turn.items.len > 0) runner.turn.items else null;
}

fn publish_queue(runner: *Runner, arena: std.mem.Allocator) !i64 {
    return runner.publish(
        .@"queue.updated",
        runner.turn_or_null(),
        null,
        null,
        try runner.queue.view(arena),
        null,
    );
}

/// The queue after the entry `id` goes, which stays in memory until the event is stored.
fn publish_queue_without(runner: *Runner, arena: std.mem.Allocator, id: []const u8) !i64 {
    const view = try runner.queue.view_without(arena, id);
    return runner.publish(.@"queue.updated", runner.turn_or_null(), null, null, view, null);
}

/// The user's text as an item of the running turn: item.started, then item.completed. The
/// text is whole when it comes, so both events carry the completed item.
/// The agent's notice in the user role as a completed item of the running turn: a resume
/// reads it from the session, so it is neither lost nor sent again.
fn publish_notice_item(runner: *Runner, text: []const u8) !void {
    var id_buffer: [ID_BYTES]u8 = undefined;
    const id = runner.new_id(&id_buffer, "u");
    try runner.publish_notice_input(id, text);
}

fn publish_notice_input(runner: *Runner, id: []const u8, text: []const u8) !void {
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.UserMessageData);
    const item: Item = .{
        .id = id,
        .turn = runner.turn.items,
        .kind = .user_message,
        .status = .completed,
        .at = runner.now_text(&time_buffer),
        .data = .{
            .text = text,
            .mode = .steer,
            .client = NOTICE_CLIENT,
            .@"x-ymir/notice" = true,
        },
    };
    _ = try runner.publish(.@"item.completed", runner.turn.items, id, null, item, item);
}

/// The agent's warning as a completed `notice` item of the running turn: level warning,
/// code `notify`.
fn publish_warning_item(runner: *Runner, text: []const u8) !void {
    return runner.publish_notice(.{ .level = .warning, .text = text, .code = "notify" });
}

fn publish_notice(runner: *Runner, data: protocol.NoticeData) !void {
    var id_buffer: [ID_BYTES]u8 = undefined;
    const id = runner.new_id(&id_buffer, "i");
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.NoticeData);
    const item: Item = .{
        .id = id,
        .turn = runner.turn.items,
        .kind = .notice,
        .status = .completed,
        .at = runner.now_text(&time_buffer),
        .data = data,
    };
    _ = try runner.publish(.@"item.completed", runner.turn.items, id, null, item, item);
}

/// Both item events describe the same fold. The counts are not known in the running item.
fn publish_compaction(runner: *Runner, compaction: agent_module.Compaction) !void {
    var id_buffer: [ID_BYTES]u8 = undefined;
    const id = runner.new_id(&id_buffer, "i");
    const turn = runner.turn_or_null();
    var time_buffer: [24]u8 = undefined;
    var item: protocol.ItemOf(protocol.CompactionData) = .{
        .id = id,
        .turn = turn,
        .kind = .compaction,
        .status = .running,
        .at = runner.now_text(&time_buffer),
        .data = .{
            .summary = "",
            .tokens_before = -1,
            .tokens_after = -1,
            .@"x-ymir/reason" = "threshold",
        },
    };
    _ = try runner.publish(.@"item.started", turn, id, null, item, item);
    item.status = .completed;
    item.at = runner.now_text(&time_buffer);
    item.data.summary = compaction.summary;
    item.data.tokens_before = compaction.tokens_before;
    item.data.tokens_after = compaction.tokens_after;
    item.data.@"x-ymir/reduction_kind" = compaction.reduction_kind.wire();
    _ = try runner.publish(.@"item.completed", turn, id, null, item, item);
}

/// The provider waits before it sends the failed request again: the status carries the retry,
/// so a client counts the wait down.
fn publish_retry(runner: *Runner, retry: provider_types.Retry) !void {
    _ = try runner.publish(.@"status.updated", runner.turn_or_null(), null, null, protocol
        .StatusUpdatedData{ .busy = runner.busy(), .retry = .{
        .attempt = retry.attempt,
        .max = retry.max,
        .delay_ms = retry.delay_ms,
        .@"x-ymir/error" = retry.message,
        .@"x-ymir/cause" = @tagName(retry.class),
    } }, null);
}

/// A series of retries ended: a notice says the retry went through, or why the retries
/// stopped (a usage limit in its own words).
fn publish_retry_end(runner: *Runner, end: provider_types.RetryEnd) !void {
    if (end.success) {
        const ok: protocol.NoticeData = .{
            .level = .info,
            .text = "retry succeeded",
            .code = "retry_ok",
        };
        return runner.publish_notice(ok);
    }
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = switch (end.class) {
        .quota => try arena.print("usage limit reached: {s}", .{end.message}),
        .transient, .auth, .permanent => try arena.print(
            "retries exhausted ({t}): {s}",
            .{ end.class, end.message },
        ),
    };
    return runner.publish_notice(.{
        .level = .@"error",
        .text = text,
        .code = "retry_exhausted",
        .@"x-ymir/args" = &.{end.message},
    });
}

fn publish_user_item(runner: *Runner, user: agent_module.UserItem) !void {
    const id = user.id;
    const author = user.author;
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.UserMessageData);
    const item: Item = .{
        .id = id,
        .turn = runner.turn.items,
        .kind = .user_message,
        .author = author,
        .status = .completed,
        .at = runner.now_text(&time_buffer),
        .data = .{
            .text = user.input.text,
            .images = user.input.images,
            .mode = user.mode,
            .client = USER_CLIENT,
        },
    };
    _ = try runner.publish(.@"item.started", runner.turn.items, id, author, item, item);
    _ = try runner.publish(.@"item.completed", runner.turn.items, id, author, item, item);
}

/// The agent read the queue entry `index`: its user item, the end of its saved row and the queue
/// without it go out in one transaction. `user` can be a view of the entry.
fn publish_read(runner: *Runner, index: usize, user: agent_module.UserItem) !void {
    const entry = &runner.queue.entries.items[index];
    assert(std.mem.eql(u8, entry.id, user.id));
    try runner.turn_said_ids.ensureUnusedCapacity(runner.gpa, 1);
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    var lines: std.Io.Writer.Allocating = .init(runner.gpa);
    defer lines.deinit();
    const wire = try runner.begin_atomic(&lines);
    errdefer runner.drop_atomic(wire, &lines);
    try runner.publish_user_item(user);
    try Queue.discard(runner.writer.db, entry.id);
    _ = try runner.publish_queue_without(arena_state.allocator(), entry.id);
    try runner.end_publish_batch(wire, &lines);
    if (entry.said_id) |sid| runner.turn_said_ids.appendAssumeCapacity(sid);
    runner.queue.remove(runner.gpa, index);
}

/// The agent's run ended; the turn is still busy until `end_turn` completes it.
fn publish_run_ended(runner: *Runner) !void {
    _ = try runner.publish(
        .@"status.updated",
        runner.turn_or_null(),
        null,
        null,
        protocol.StatusUpdatedData{ .busy = runner.busy(), .@"x-ymir/running" = false },
        null,
    );
}

fn publish_busy(runner: *Runner) !void {
    _ = try runner.publish(
        .@"status.updated",
        runner.turn_or_null(),
        null,
        null,
        protocol.StatusUpdatedData{ .busy = runner.busy() },
        null,
    );
}

fn publish_stats(runner: *Runner) !void {
    try runner.publish_stats_of(runner.stats());
    runner.subagent_stats_due = false;
}

fn publish_stats_of(runner: *Runner, current: protocol.SessionStats) !void {
    if (current.tree_cost == null and current.context_tokens == null) return;
    if (current.tree_cost) |tc| {
        runner.last_published_tree_total = tc.total;
        runner.last_published_tree_subagents = tc.subagents;
    }
    _ = try runner.publish(
        .@"stats.updated",
        runner.turn_or_null(),
        null,
        null,
        protocol.StatsUpdatedData{
            .context_tokens = current.context_tokens,
            .context_window = current.context_window,
            .cost = if (current.tree_cost) |tc| tc.total else current.cost,
            .tree_cost = current.tree_cost,
        },
        null,
    );
}

fn has_active_subagents(runner: *const Runner) bool {
    var statement = runner.project_db.prepare(
        "SELECT 1 FROM run WHERE session = ?1 " ++
            "AND state IN ('queued', 'running', 'sleeping') LIMIT 1",
    ) catch return false;
    defer statement.finalize();
    statement.bind_text(1, runner.session_id) catch return false;
    return statement.step() catch false;
}

/// The time until the stats that a subagent note asked for may go out; null: none are due.
pub fn subagent_stats_wait_ms(runner: *const Runner) ?i64 {
    if (!runner.subagent_stats_due) return null;
    return runner.subagent_cost_wait_ms();
}

fn subagent_cost_wait_ms(runner: *const Runner) i64 {
    if (runner.subagent_cost_checked_ms == 0) return 0;
    const elapsed = runner.clock.wall_ms() - runner.subagent_cost_checked_ms;
    // A wall clock that went back does not hold the check.
    if (elapsed < 0) return 0;
    return @max(0, SUBAGENT_COST_CHECK_MS - elapsed);
}

/// Pushes `stats.updated` at most once per `SUBAGENT_COST_CHECK_MS`: after a subagent note, so
/// that a burst of notes gives one now and one after its last note, and while active subagents
/// run and `tree_cost.total` or `tree_cost.subagents` changed in `usage_ledger`.
pub fn subagent_cost_poll(runner: *Runner) !void {
    if (runner.ymir_db == null) return;
    const due = runner.subagent_stats_due;
    if (!due and (runner.subagent or runner.oracle_source.len > 0)) return;
    if (runner.subagent_cost_wait_ms() > 0) return;
    runner.subagent_cost_checked_ms = runner.clock.wall_ms();
    if (due) return runner.publish_stats();
    if (!runner.has_active_subagents()) return;
    const current = runner.stats();
    const tc = current.tree_cost orelse return;
    if (tc.total == runner.last_published_tree_total and
        tc.subagents == runner.last_published_tree_subagents) return;
    try runner.publish_stats_of(current);
}

fn publish_agent_item(
    runner: *Runner,
    comptime event_type: protocol.EventType,
    status: protocol.ItemStatus,
) !void {
    return runner.publish_agent_item_text(event_type, status, runner.message_text.items, "");
}

fn publish_agent_item_error(
    runner: *Runner,
    comptime event_type: protocol.EventType,
    status: protocol.ItemStatus,
    error_text: []const u8,
) !void {
    return runner.publish_agent_item_text(
        event_type,
        status,
        runner.message_text.items,
        error_text,
    );
}

fn publish_agent_item_text(
    runner: *Runner,
    comptime event_type: protocol.EventType,
    status: protocol.ItemStatus,
    message_text: []const u8,
    error_text: []const u8,
) !void {
    var time_buffer: [24]u8 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    // A finished message is highlighted once; a running one gets `item.updated` spans.
    const highlighter = if (event_type == .@"item.completed" and has_fence_marker(message_text))
        runner.highlighter
    else
        null;
    const highlights: []const protocol.Highlight = if (highlighter) |active|
        try highlight.message_highlights(active, arena_state.allocator(), message_text)
    else
        &.{};
    const Item = protocol.ItemOf(protocol.AgentMessageData);
    const item: Item = .{
        .id = runner.message_id.items,
        .turn = runner.turn.items,
        .kind = .agent_message,
        .status = status,
        .at = runner.now_text(&time_buffer),
        .data = .{
            .text = message_text,
            .@"x-ymir/error" = error_text,
            .@"x-ymir/highlight" = highlights,
        },
    };
    _ = try runner.publish(
        event_type,
        runner.turn.items,
        runner.message_id.items,
        null,
        item,
        item,
    );
}

fn open_agent_message(runner: *Runner) !void {
    assert(runner.message_id.items.len == 0);
    var id_buffer: [ID_BYTES]u8 = undefined;
    try runner.message_id.appendSlice(runner.gpa, runner.new_id(&id_buffer, "a"));
    runner.message_text.clearRetainingCapacity();
    runner.message_throttle = .{};
    runner.message_has_fence = false;
    runner.message_highlight_closed_len = null;
    try runner.publish_agent_item(.@"item.started", .running);
}

fn close_agent_message(runner: *Runner, status: protocol.ItemStatus) !void {
    return runner.close_agent_message_text(status, runner.message_text.items);
}

fn close_agent_message_text(
    runner: *Runner,
    status: protocol.ItemStatus,
    message_text: []const u8,
) !void {
    assert(runner.message_id.items.len > 0);
    if (status == .completed and runner.message_id.items.len <= runner.last_answer_id.len) {
        @memcpy(runner.last_answer_id[0..runner.message_id.items.len], runner.message_id.items);
        runner.last_answer_id_len = runner.message_id.items.len;
    }
    try runner.publish_agent_item_text(.@"item.completed", status, message_text, "");
    runner.message_id.clearRetainingCapacity();
    runner.message_text.clearRetainingCapacity();
    runner.message_has_fence = false;
    runner.message_highlight_closed_len = null;
}

/// A stop completes the open reasoning and agent message with their streamed text and no
/// error (src/runner/runner.odin:770-771), then adds an info notice "Interrupted", also when
/// no text came, so the last text does not read like a finished answer
/// (src/agent/adapter.odin:132 run_settled, :189 marker: a System item).
fn mark_interrupted(runner: *Runner) !void {
    try runner.close_reasoning(.completed);
    if (runner.message_id.items.len > 0) try runner.close_agent_message(.completed);
    try runner.sweep_steers();
    try runner.publish_notice(.{ .level = .info, .text = INTERRUPTED_MARK });
}

/// Thinking text grows the open reasoning item; the first text opens one.
/// reference: src/runner/runner.odin:644-657 (item_delta)
fn reasoning_delta(runner: *Runner, text: []const u8) !void {
    if (runner.reasoning_id.items.len == 0) {
        var id_buffer: [ID_BYTES]u8 = undefined;
        try runner.reasoning_id.appendSlice(runner.gpa, runner.new_id(&id_buffer, "r"));
        runner.reasoning_text.clearRetainingCapacity();
        runner.reasoning_at_ms = runner.clock.wall_ms();
        try runner.publish_reasoning_item(.@"item.started", .running);
    }
    const offset: i64 = @intCast(runner.reasoning_text.items.len);
    try runner.reasoning_text.appendSlice(runner.gpa, text);
    const id = runner.reasoning_id.items;
    _ = try runner.publish(.@"item.delta", runner.turn.items, id, null, protocol.ItemDeltaData{
        .item = id,
        .field = "text",
        .offset = offset,
        .text = text,
    }, null);
}

/// The open reasoning item, if any, completes with its text: the answer, a tool call or the
/// turn's end follows it. reference: src/runner/runner.odin:660-668 (thinking_end)
fn close_reasoning(runner: *Runner, status: protocol.ItemStatus) !void {
    if (runner.reasoning_id.items.len == 0) return;
    try runner.publish_reasoning_item(.@"item.completed", status);
    runner.reasoning_id.clearRetainingCapacity();
    runner.reasoning_text.clearRetainingCapacity();
}

fn publish_reasoning_item(
    runner: *Runner,
    comptime event_type: protocol.EventType,
    status: protocol.ItemStatus,
) !void {
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.ReasoningData);
    const item: Item = .{
        .id = runner.reasoning_id.items,
        .turn = runner.turn.items,
        .kind = .reasoning,
        .status = status,
        .at = session.rfc3339_ms(&time_buffer, runner.reasoning_at_ms),
        .data = .{ .text = runner.reasoning_text.items },
    };
    const id = runner.reasoning_id.items;
    _ = try runner.publish(event_type, runner.turn.items, id, null, item, item);
}

/// Maximum lines scanned when checking whether a streaming message has an open code fence.
const FENCE_SCAN_LINES_MAX: u32 = 16_384;

fn has_fence_marker(bytes: []const u8) bool {
    return std.mem.find(u8, bytes, "```") != null or std.mem.find(u8, bytes, "~~~") != null;
}

/// True when `text` ends inside an unclosed fenced code block (or on a closing fence line that
/// has not yet received its terminating newline).
fn has_open_fence(text: []const u8) bool {
    var fence_open = false;
    var open_mark: u8 = 0;
    var open_count: u32 = 0;
    var position: usize = 0;
    var lines: u32 = 0;
    while (position < text.len and lines < FENCE_SCAN_LINES_MAX) : (lines += 1) {
        const end = std.mem.findScalarPos(u8, text, position, '\n') orelse text.len;
        const line = text[position..end];
        const has_newline = end < text.len;
        position = if (has_newline) end + 1 else end;
        var at: usize = 0;
        while (at < line.len and at < 3 and line[at] == ' ') at += 1;
        if (at == line.len) continue;
        const mark = line[at];
        if (mark != '`' and mark != '~') continue;
        var count: u32 = 0;
        while (at < line.len and line[at] == mark) : (at += 1) count += 1;
        if (count < 3) continue;
        const info = std.mem.trim(u8, line[at..], " \t\r");
        if (fence_open) {
            if (mark == open_mark and count >= open_count and info.len == 0 and has_newline) {
                fence_open = false;
            }
        } else {
            fence_open = true;
            open_mark = mark;
            open_count = count;
        }
    }
    if (position < text.len) return false;
    return fence_open;
}

/// The spans of the streaming agent message's fenced blocks, at most once per
/// `highlight.STREAM_INTERVAL_NS`; skips full-buffer passes when no fence exists or no new
/// fence marker arrived after the last closed block.
fn publish_message_highlights(runner: *Runner) !void {
    const highlighter = runner.highlighter orelse return;
    if (!runner.message_has_fence) return;
    const message_text = runner.message_text.items;
    if (runner.message_highlight_closed_len) |closed_len| {
        const scan_from = closed_len -| 2;
        if (!has_fence_marker(message_text[scan_from..])) return;
        runner.message_highlight_closed_len = null;
    }
    if (!runner.message_throttle.due(runner.clock.monotonic_ns())) return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    const highlights = try highlight.message_highlights(highlighter, scratch, message_text);
    if (!has_open_fence(message_text)) {
        runner.message_highlight_closed_len = message_text.len;
    }
    if (highlights.len == 0) return;
    const id = runner.message_id.items;
    const update: protocol.ItemUpdatedData = .{ .item = id, .@"x-ymir/highlight" = highlights };
    _ = try runner.publish(.@"item.updated", runner.turn.items, id, null, update, null);
}

/// What a tool item carries when its call ends; empty while the call runs.
const ToolOutput = struct {
    output: []const u8 = "",
    error_text: ?[]const u8 = null,
    details: []const u8 = "",
};

const VerbTool = enum {
    ymir_msg,
    msg,
    ymir_wait,
    wait,
    ymir_subagent,
    subagent,
    ymir_claim,
    claim,
    ymir_link,
    read_link,
    checkpoint,
    rewind,
    check,
};

const MsgAction = enum { call, reply, read, sent };
const SubagentVerbAction = enum {
    start,
    status,
    list,
    wait,
    steer,
    cancel,
    @"resume",
    give,
    cleanup,
};
const ClaimAction = enum { release };

/// The display verb for Ymir's own tools based on the tool name and its `action` argument.
/// Empty for tools whose verb comes from their name alone.
pub fn tool_verb_of(arena: std.mem.Allocator, tool_name: []const u8, args_json: []const u8) []const u8 {
    const kind = std.meta.stringToEnum(VerbTool, tool_name) orelse return "";
    const ActionArg = struct { action: []const u8 = "" };
    const action_text: []const u8 = if (args_json.len > 0)
        (codec.decode(ActionArg, arena, args_json, null) catch ActionArg{}).action
    else
        "";
    return switch (kind) {
        .ymir_msg, .msg => if (std.meta.stringToEnum(MsgAction, action_text)) |action| switch (action) {
            .call => "Asked",
            .reply => "Replied",
            .read => "Read messages",
            .sent => "Checked sent messages",
        } else "Sent to",
        .ymir_wait, .wait => "Waited for",
        .ymir_subagent, .subagent => if (std.meta.stringToEnum(
            SubagentVerbAction,
            action_text,
        )) |action| switch (action) {
            .start => "Started subagent",
            .status, .list => "Checked subagents",
            .wait => "Waited for subagent",
            .steer => "Steered",
            .give => "Handed over",
            .cancel => "Cancelled subagent",
            .@"resume" => "Resumed subagent",
            .cleanup => "Approved cleanup of",
        } else "Subagent",
        .ymir_claim, .claim => if (std.meta.stringToEnum(ClaimAction, action_text)) |action| switch (action) {
            .release => "Released",
        } else "Claimed",
        .ymir_link, .read_link => "Read link",
        .checkpoint => "Checkpoint",
        .rewind => "Rewound",
        .check => "Checked",
    };
}

fn publish_tool_item(
    runner: *Runner,
    comptime event_type: protocol.EventType,
    tool: *const OpenTool,
    status: protocol.ItemStatus,
    out: ToolOutput,
) !void {
    var time_buffer: [24]u8 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The result goes out with sorted keys, whatever order the tool wrote its details in.
    const result = if (out.details.len == 0)
        ""
    else
        try codec.sorted_json(arena, out.details);
    const tool_item: highlight.ToolItem = .{
        .tool = tool.name,
        .args = tool.args,
        .output = out.output,
        .details = out.details,
        .failed = status == .failed,
    };
    const shown = try highlight.present_tool(runner.highlighter, arena, tool_item);
    // The client has no Lua grammar: a script's display goes on both its started and completed
    // items, so live runs, snapshots, replays and subagents all have it while the call runs.
    const display = try lua_display_wire.of_tool(arena, runner.highlighter, tool.name, tool.args);
    const now_ms = runner.clock.wall_ms();
    const ended_ms: i64 = if (event_type == .@"item.completed") now_ms else 0;
    const duration_ms: ?i64 = if (event_type == .@"item.completed" and tool.started_ms > 0)
        @max(0, ended_ms - tool.started_ms)
    else
        null;
    const Item = protocol.ItemOf(protocol.ToolCallData);
    const item: Item = .{
        .id = tool.item,
        .turn = runner.turn.items,
        .kind = .tool_call,
        .status = status,
        .at = session.rfc3339_ms(&time_buffer, now_ms),
        .data = .{
            .tool = tool.name,
            .args = .{ .json = if (tool.args.len > 0) tool.args else "{}" },
            .output = out.output,
            .result = .{ .json = result },
            .@"error" = out.error_text,
            .parent = if (tool.parent.len > 0) tool.parent else null,
            .started_ms = tool.started_ms,
            .ended_ms = ended_ms,
            .duration_ms = duration_ms,
            .tool_verb = tool_verb_of(arena, tool.name, tool.args),
            .@"x-ymir/pending" = event_type == .@"item.started" and tool.pending,
            .@"x-ymir/call_id" = tool.call_id,
            .@"x-ymir/highlight" = shown.highlights,
            .@"x-ymir/presentation" = if (status == .running) null else shown.presentation,
            .@"x-ymir/lua_display" = .{ .json = display },
        },
    };
    const source = session.Writer.ItemSource.event_data;
    _ = try runner.publish(event_type, runner.turn.items, tool.item, null, item, source);
}

fn tool_started(runner: *Runner, start: agent_module.ToolStart) !void {
    if (start.opens_message and runner.message_id.items.len == 0) try runner.open_agent_message();
    const started_ms = runner.clock.wall_ms();
    const gpa = runner.gpa;
    if (runner.open_tool_index(start.call_id)) |index| {
        const open_tool = &runner.open_tools.items[index];
        if (open_tool.pending) {
            if (start.name.len > 0 and !std.mem.eql(u8, open_tool.name, start.name)) {
                const fresh_name = try gpa.dupe(u8, start.name);
                gpa.free(open_tool.name);
                open_tool.name = fresh_name;
            }
            if (start.parent.len > 0 and open_tool.parent.len == 0) {
                if (runner.open_tool_item(start.parent)) |parent| {
                    open_tool.parent = try gpa.dupe(u8, parent);
                }
            }
            if (start.args.len > 0) {
                const fresh_args = try gpa.dupe(u8, start.args);
                gpa.free(open_tool.args);
                open_tool.args = fresh_args;
            }
            if (!start.pending) {
                // The call the model asked for runs now: its item starts.
                open_tool.pending = false;
                open_tool.started_ms = started_ms;
            }
            return runner.publish_tool_item(.@"item.started", open_tool, .running, .{});
        }
        // A second start of an open call id: the older item ends first, so each item that
        // started ends once, and the end of the call goes to the newer one.
        var stale = runner.take_open_tool(index);
        defer stale.free(gpa);
        const replaced = ToolStop.replaced.output();
        try runner.publish_tool_item(.@"item.completed", &stale, .failed, replaced);
    }
    if (runner.open_tools.items.len >= OPEN_TOOLS_MAX) return;
    try runner.open_tools.ensureUnusedCapacity(gpa, 1);
    try runner.open_tool_ids.ensureUnusedCapacity(gpa, 1);
    var id_buffer: [ID_BYTES]u8 = undefined;
    var tool: OpenTool = .{ .item = &.{}, .call_id = &.{}, .name = &.{}, .args = &.{} };
    {
        // After the append the list owns the tool: a failed publish must not free it.
        errdefer tool.free(gpa);
        tool.item = try gpa.dupe(u8, runner.new_id(&id_buffer, "t"));
        tool.call_id = try gpa.dupe(u8, start.call_id);
        tool.name = try gpa.dupe(u8, start.name);
        tool.args = try gpa.dupe(u8, start.args);
        tool.pending = start.pending;
        tool.started_ms = if (start.pending) 0 else started_ms;
        if (start.parent.len > 0) {
            if (runner.open_tool_item(start.parent)) |parent| {
                tool.parent = try gpa.dupe(u8, parent);
            }
        }
    }
    runner.open_tools.appendAssumeCapacity(tool);
    runner.open_tool_ids.putAssumeCapacityNoClobber(tool.call_id, {});
    assert(runner.open_tool_ids.count() == runner.open_tools.items.len);
    const opened = &runner.open_tools.items[runner.open_tools.items.len - 1];
    try runner.publish_tool_item(.@"item.started", opened, .running, .{});
}

fn tool_args_delta(runner: *Runner, delta: agent_module.ToolArgsDelta) !void {
    const gpa = runner.gpa;
    const item_id: []const u8 = if (runner.open_tool_index(delta.call_id)) |index|
        runner.open_tools.items[index].item
    else blk: {
        if (runner.open_tools.items.len >= OPEN_TOOLS_MAX) return;
        try runner.close_reasoning(.completed);
        if (runner.message_id.items.len == 0) try runner.open_agent_message();
        try runner.open_tools.ensureUnusedCapacity(gpa, 1);
        try runner.open_tool_ids.ensureUnusedCapacity(gpa, 1);
        var id_buffer: [ID_BYTES]u8 = undefined;
        var tool: OpenTool = .{ .item = &.{}, .call_id = &.{}, .name = &.{}, .args = &.{} };
        {
            errdefer tool.free(gpa);
            tool.item = try gpa.dupe(u8, runner.new_id(&id_buffer, "t"));
            tool.call_id = try gpa.dupe(u8, delta.call_id);
            tool.name = try gpa.dupe(u8, delta.name);
            tool.args = try gpa.dupe(u8, "{}");
            tool.pending = true;
            tool.started_ms = 0;
        }
        runner.open_tools.appendAssumeCapacity(tool);
        runner.open_tool_ids.putAssumeCapacityNoClobber(tool.call_id, {});
        assert(runner.open_tool_ids.count() == runner.open_tools.items.len);
        const opened = &runner.open_tools.items[runner.open_tools.items.len - 1];
        try runner.publish_tool_item(.@"item.started", opened, .running, .{});
        break :blk opened.item;
    };
    _ = try runner.publish(.@"item.delta", runner.turn.items, item_id, null, protocol.ItemDeltaData{
        .item = item_id,
        .field = "args",
        .offset = @intCast(delta.offset),
        .text = delta.text,
    }, null);
}

/// The index in `open_tools` of the open tool call `call_id`; null: no such call runs.
fn open_tool_index(runner: *const Runner, call_id: []const u8) ?usize {
    const index = runner.open_tool_ids.getIndex(call_id) orelse return null;
    assert(runner.open_tool_ids.keys()[index].ptr == runner.open_tools.items[index].call_id.ptr);
    return index;
}

/// Takes the open tool call at `index` out of `open_tools` and its id out of the index; the
/// others keep their order. The caller frees the call.
fn take_open_tool(runner: *Runner, index: usize) OpenTool {
    runner.open_tool_ids.orderedRemoveAt(index);
    const tool = runner.open_tools.orderedRemove(index);
    assert(runner.open_tool_ids.count() == runner.open_tools.items.len);
    return tool;
}

/// The item id of the open tool call `call_id`; null: no such call runs.
fn open_tool_item(runner: *const Runner, call_id: []const u8) ?[]const u8 {
    const index = runner.open_tool_index(call_id) orelse return null;
    return runner.open_tools.items[index].item;
}

fn tool_ended(runner: *Runner, end: agent_module.ToolEnd) !void {
    if (end.closes_message and runner.message_id.items.len > 0) {
        try runner.close_agent_message(.completed);
    }
    const index = runner.open_tool_index(end.call_id) orelse return;
    var taken = runner.take_open_tool(index);
    defer taken.free(runner.gpa);
    const status: protocol.ItemStatus = if (end.is_error) .failed else .completed;
    // An ended call always has a result: its details, else an empty object.
    return runner.publish_tool_item(.@"item.completed", &taken, status, .{
        .output = end.output,
        .error_text = if (end.is_error) end.output else null,
        .details = if (end.details.len == 0) "{}" else end.details,
    });
}

/// The turn ends before its tool calls: each open one ends failed with "interrupted" and the
/// reason `stop`, in start order. Their events take one session transaction; their lines go out
/// after it commits.
fn fail_open_tools(runner: *Runner, stop: ToolStop) !void {
    if (runner.open_tools.items.len == 0) return;
    var lines: std.Io.Writer.Allocating = .init(runner.gpa);
    defer lines.deinit();
    const wire = runner.begin_publish_batch(&lines, runner.open_tools.items.len);
    errdefer runner.abort_publish_batch(wire, &lines);
    {
        var ended: usize = 0;
        defer runner.drop_open_tools(ended);
        for (runner.open_tools.items) |*tool| {
            // A call whose end was not stored stays open: the next attempt ends it.
            try runner.publish_tool_item(.@"item.completed", tool, .failed, stop.output());
            ended += 1;
        }
    }
    try runner.end_publish_batch(wire, &lines);
}

/// Frees the first `count` open tool calls and drops them; the others keep their order.
fn drop_open_tools(runner: *Runner, count: usize) void {
    assert(count <= runner.open_tools.items.len);
    if (count == runner.open_tools.items.len) {
        for (runner.open_tools.items) |*tool| tool.free(runner.gpa);
        runner.open_tools.clearRetainingCapacity();
        return runner.open_tool_ids.clearRetainingCapacity();
    }
    // Only after a failed publish: at most OPEN_TOOLS_MAX calls move down.
    for (0..count) |_| {
        var tool = runner.take_open_tool(0);
        tool.free(runner.gpa);
    }
}

/// Opens a publish batch for a burst of `events` durable events: they take one session
/// transaction, and every line meanwhile waits in `lines`. Returns the wire writer that
/// `end_publish_batch` restores; null: no batch of its own. Then each event commits alone, or
/// in the batch that is open already, whose owner commits it and sends the lines.
fn begin_publish_batch(
    runner: *Runner,
    lines: *std.Io.Writer.Allocating,
    events: usize,
) ?*std.Io.Writer {
    // One event commits alone: a batch would only add its savepoint.
    if (events < 2) return null;
    if (runner.writer.batch_open()) return null;
    runner.writer.begin_batch() catch |err| {
        std.log.warn("runner: the publish batch did not open: {t}", .{err});
        return null;
    };
    const wire = runner.out;
    runner.out = &lines.writer;
    return wire;
}

/// Commits the publish batch, then sends its lines in their order: no line of an event goes
/// out before its row is stored. When the commit fails, no event of the batch is stored: their
/// lines name seqs that no row holds, so they are dropped and an error status goes out.
fn end_publish_batch(
    runner: *Runner,
    wire: ?*std.Io.Writer,
    lines: *std.Io.Writer.Allocating,
) !void {
    const out = wire orelse return;
    assert(runner.out == &lines.writer);
    assert(runner.writer.batch_open());
    runner.out = out;
    runner.writer.commit_batch() catch |err| switch (err) {
        error.Store => {
            _ = try runner.publish(.@"status.updated", runner.turn_or_null(), null, null, protocol
                .StatusUpdatedData{
                .busy = runner.busy(),
                .status_line = "session.db: the events were not stored",
                .@"x-ymir/level" = .@"error",
            }, null);
            return error.Store;
        },
    };
    try out.writeAll(lines.written());
}

/// After an error inside a publish batch: the events stored before the error commit and their
/// lines go out, as when each event committed alone. Does nothing when the batch has ended.
fn abort_publish_batch(
    runner: *Runner,
    wire: ?*std.Io.Writer,
    lines: *std.Io.Writer.Allocating,
) void {
    if (wire == null) return;
    if (runner.out != &lines.writer) return;
    runner.end_publish_batch(wire, lines) catch |err| {
        std.log.warn("runner: the events before the error were not sent: {t}", .{err});
    };
}

/// The durable events that close the open reasoning and agent message: 0 to 2.
fn open_items_count(runner: *const Runner) usize {
    var count: usize = 0;
    if (runner.reasoning_id.items.len > 0) count += 1;
    if (runner.message_id.items.len > 0) count += 1;
    return count;
}

// Turns

fn begin_turn(
    runner: *Runner,
    user_id: []const u8,
    input: protocol.Input,
    mode: protocol.TurnMode,
    author: protocol.Author,
) !void {
    try runner.begin_prompt(user_id, input, mode, author, .user);
}

/// `queued`: a prompt that has its queue row. `continuation` and `mail`: the agent's own text in
/// the user role, stored as a notice (src/agent_core/agent_core.odin:849 notice_message), so the
/// app draws it as one.
const PromptSource = enum { user, queued, continuation, mail };

/// Starts a transaction for events and rows; the lines wait in `lines`. The result is the wire.
/// `end_publish_batch` commits it. `drop_atomic` is for each failure from here.
fn begin_atomic(runner: *Runner, lines: *std.Io.Writer.Allocating) !*std.Io.Writer {
    try runner.writer.begin_batch();
    const wire = runner.out;
    runner.out = &lines.writer;
    return wire;
}

/// Takes back all that the transaction has. After a COMMIT that failed there is none.
fn drop_atomic(runner: *Runner, wire: *std.Io.Writer, lines: *std.Io.Writer.Allocating) void {
    if (runner.out != &lines.writer) return;
    runner.out = wire;
    runner.writer.rollback_batch();
}

/// Starts the turn `runner.turn`: its event and the queue without the prompt `user_id`, in one
/// transaction.
fn publish_turn_started(runner: *Runner, user_id: []const u8, author: protocol.Author) !void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    var lines: std.Io.Writer.Allocating = .init(runner.gpa);
    defer lines.deinit();
    const wire = try runner.begin_atomic(&lines);
    errdefer runner.drop_atomic(wire, &lines);
    var time_buffer: [24]u8 = undefined;
    _ = try runner.publish(.@"turn.started", runner.turn.items, null, author, protocol.Turn{
        .id = runner.turn.items,
        .started_seq = runner.writer.last_seq + 1,
        .status = .running,
        .input_item = user_id,
        .author = author,
        .started_at = runner.now_text(&time_buffer),
    }, null);
    try runner.publish_busy();
    _ = try runner.publish_queue_without(arena_state.allocator(), user_id);
    try runner.end_publish_batch(wire, &lines);
}

/// The user item of a prompt and the end of its queue row, in one transaction. The result is its
/// queue entry, if it has one; the caller frees it, because `user` can be a view of it.
fn publish_prompt(runner: *Runner, user: agent_module.UserItem) !?Queue.Entry {
    try runner.turn_said_ids.ensureUnusedCapacity(runner.gpa, 1);
    var lines: std.Io.Writer.Allocating = .init(runner.gpa);
    defer lines.deinit();
    const wire = try runner.begin_atomic(&lines);
    errdefer runner.drop_atomic(wire, &lines);
    try runner.publish_user_item(user);
    try Queue.discard(runner.writer.db, user.id);
    try runner.end_publish_batch(wire, &lines);
    const index = runner.queue.find(user.id) orelse return null;
    const entry = runner.queue.entries.orderedRemove(index);
    if (entry.said_id) |sid| runner.turn_said_ids.appendAssumeCapacity(sid);
    return entry;
}

/// The agent has the prompt `user`, but its user item is not stored. The entry stays in the queue
/// as one that the agent read: `sweep_steers` stores the item later.
fn hold_prompt(runner: *Runner, user: agent_module.UserItem) !void {
    const index = runner.queue.find(user.id) orelse index: {
        var time_buffer: [24]u8 = undefined;
        const at = runner.now_text(&time_buffer);
        try runner.queue.push(runner.gpa, user.id, user.author, user.input, user.mode, at);
        break :index runner.queue.len() - 1;
    };
    runner.queue.entries.items[index].handoff = .offered;
}

fn begin_prompt(
    runner: *Runner,
    user_id: []const u8,
    input: protocol.Input,
    mode: protocol.TurnMode,
    author: protocol.Author,
    source: PromptSource,
) !void {
    try runner.start_prompt(user_id, input, mode, author, source);
    try runner.end_wait("a turn started: the queue goes on");
}

fn start_prompt(
    runner: *Runner,
    user_id: []const u8,
    input: protocol.Input,
    mode: protocol.TurnMode,
    author: protocol.Author,
    source: PromptSource,
) !void {
    assert(!runner.busy());
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    // The turn runs with the files as they are now and the model of that set.
    try runner.refresh_settings(arena_state.allocator());
    // reload_settings{} in the last turn: the MCP servers start again at this idle point.
    if (runner.mcp_reload) {
        runner.mcp_reload = false;
        try runner.reload.mcp();
    }
    const model = try runner.model_in_force(arena_state.allocator());
    try runner.switch_backend_for_model(arena_state.allocator(), model);
    try runner.agent.select_model(model);
    var id_buffer: [ID_BYTES]u8 = undefined;
    const turn_id = runner.new_id(&id_buffer, "t");
    try runner.turn.appendSlice(runner.gpa, turn_id);
    runner.last_failure_kind = .other;
    runner.last_failure_progress = false;
    runner.last_provider_end = null;
    runner.last_answer_id_len = 0;
    {
        errdefer runner.turn.clearRetainingCapacity();
        try runner.publish_turn_started(user_id, author);
    }
    // The clients know the turn now: when the agent does not take the prompt, the turn ends.
    errdefer {
        runner.complete_turn(.failed, .turn_failed) catch |err|
            std.log.warn("runner: a turn that did not start has no end event: {t}", .{err});
        runner.turn.clearRetainingCapacity();
    }
    runner.turns += 1;
    runner.turn_started_ms = runner.clock.wall_ms();
    runner.turn_from = runner.agent.stats();
    // A prompt of an earlier turn that has no user item yet goes before this one.
    try runner.sweep_steers();
    if (runner.start_notice.len > 0) {
        try runner.publish_warning_item(runner.start_notice);
        runner.start_notice = "";
    }
    switch (source) {
        .user, .queued => {},
        .continuation, .mail => {
            try runner.publish_notice_input(user_id, input.text);
            return runner.agent.prompt(input);
        },
    }
    const user: agent_module.UserItem = .{
        .id = user_id,
        .input = input,
        .mode = mode,
        .author = author,
    };
    const arena = arena_state.allocator();
    const restart_ledger = if (runner.restart_ledger_pending) ledger: {
        if (runner.backend == .ymir) break :ledger try runner.ledger_block(arena);
        break :ledger "";
    } else "";
    // The model sees the restart ledger, shell lines, and workflow chip directives first;
    // the user item keeps clean user text. They stay for the next prompt when this one fails.
    const wf_directive = try runner.workflow_directive(arena, input.text, author);
    var prefix_parts: std.ArrayList([]const u8) = .empty;
    if (restart_ledger.len > 0) try prefix_parts.append(arena, restart_ledger);
    if (runner.command_context.items.len > 0) {
        try prefix_parts.append(arena, runner.command_context.items);
    }
    if (wf_directive.len > 0) try prefix_parts.append(arena, wf_directive);
    const model_prefix = if (prefix_parts.items.len == 0)
        ""
    else blk: {
        var pb: std.Io.Writer.Allocating = .init(arena);
        for (prefix_parts.items, 0..) |part, pi| {
            if (pi > 0) try pb.writer.writeAll("\n\n");
            try pb.writer.writeAll(part);
        }
        if (restart_ledger.len > 0 or wf_directive.len > 0) {
            try pb.writer.writeAll("\n\n");
        }
        break :blk pb.written();
    };
    // The agent saves the input before the runner can save its user item. With this row the next
    // runner knows a prompt that is only in the history, and gives a lost one to the agent.
    if (source == .user) {
        assert(!runner.queue.over_full());
        const db = runner.writer.db;
        const position = runner.writer.last_seq + 1;
        try Queue.save(user, arena, db, position, runner.clock.wall_ms());
    }
    const submitted = runner.agent.submit(user, .prompt, model_prefix) catch |err| {
        if (source == .user) runner.discard_failed_prompt(user.id);
        return err;
    };
    if (submitted) |accepted| {
        assert(accepted);
        // Shown now: a stop drops the outputs that the runner did not take yet.
        const output = runner.agent.next() orelse unreachable;
        runner.prefix_sent();
        var entry = runner.publish_prompt(output.user_item) catch |err| {
            std.log.warn("runner: the user item of a prompt waits: {t}", .{err});
            return runner.hold_prompt(output.user_item);
        };
        if (entry) |*read| read.deinit(runner.gpa);
        return;
    }
    var entry = runner.publish_prompt(user) catch |err| {
        if (source == .user) runner.discard_failed_prompt(user.id);
        return err;
    };
    defer if (entry) |*read| read.deinit(runner.gpa);
    const text = if (model_prefix.len == 0)
        input.text
    else
        try std.mem.concat(arena, u8, &.{ model_prefix, input.text });
    try runner.agent.prompt(.{ .text = text, .images = input.images });
    runner.prefix_sent();
}

/// The sender gets the error: the prompt must not start again at the next open.
fn discard_failed_prompt(runner: *Runner, id: []const u8) void {
    Queue.discard_unread(runner.writer.db, runner.session_id, id) catch |err|
        std.log.warn("runner: the row of a failed prompt was not deleted: {t}", .{err});
}

/// The agent has the restart ledger and the shell lines.
fn prefix_sent(runner: *Runner) void {
    runner.restart_ledger_pending = false;
    runner.command_context.clearRetainingCapacity();
}

/// The directive for the `/workflow:<name>` chips of a user message; "" when it has none. Only the
/// user selects with a chip: in the text of an agent (a subagent's brief) it is a quote.
fn workflow_directive(
    runner: *Runner,
    arena: std.mem.Allocator,
    text: []const u8,
    author: protocol.Author,
) error{OutOfMemory}![]const u8 {
    if (author.is_agent()) return "";
    const chips = @import("../workflow/prompt_chips.zig");
    return chips.build_directive(arena, runner.io, runner.work, runner.home, text);
}

/// The end that the agent gave: it gives it one time, and a write of it can fail.
const TakenEnd = struct {
    status: protocol.TurnStatus,
    stop: ToolStop,
    /// The failed message that shows the text of the end.
    message: enum { missing, open, closed },
};

/// Ends the running turn; `stop` is the reason that its open tool calls name. `drain`: the first
/// queued prompt starts the next turn. An end that the agent gave before has priority.
fn end_turn(
    runner: *Runner,
    status: protocol.TurnStatus,
    stop: ToolStop,
    drain: bool,
) !void {
    if (runner.taken_end) |*end| {
        try runner.show_taken_end(end);
        try runner.publish_run_ended();
        try runner.complete_turn(end.status, end.stop);
    } else {
        try runner.complete_turn(status, stop);
    }
    if (!drain) return;
    if (runner.queue.next_prompt() == null) return runner.continuation_poll();
    try runner.begin_queued_turn();
}

/// Does only the writes that did not work before.
fn show_taken_end(runner: *Runner, end: *TakenEnd) !void {
    const text = runner.last_text.items;
    switch (end.message) {
        .closed => return,
        .open => try runner.publish_agent_item_error(.@"item.completed", .failed, text),
        .missing => {
            // The failed message starts and ends in one burst.
            var lines: std.Io.Writer.Allocating = .init(runner.gpa);
            defer lines.deinit();
            const wire = runner.begin_publish_batch(&lines, 2);
            errdefer runner.abort_publish_batch(wire, &lines);
            // A new attempt keeps the id: the clients can have the event that was not stored.
            if (runner.message_id.items.len == 0) {
                var id_buffer: [ID_BYTES]u8 = undefined;
                try runner.message_id.appendSlice(runner.gpa, runner.new_id(&id_buffer, "a"));
            }
            runner.message_text.clearRetainingCapacity();
            try runner.publish_agent_item(.@"item.started", .running);
            runner.publish_agent_item_error(.@"item.completed", .failed, text) catch |err| {
                end.message = .open;
                return err;
            };
            try runner.end_publish_batch(wire, &lines);
        },
    }
    end.message = .closed;
    runner.message_id.clearRetainingCapacity();
    runner.message_text.clearRetainingCapacity();
    runner.message_has_fence = false;
    runner.message_highlight_closed_len = null;
}

fn complete_turn(runner: *Runner, status: protocol.TurnStatus, stop: ToolStop) !void {
    assert(runner.busy());
    runner.agent_waiting = false;
    {
        // The items the turn leaves open end in one burst, before the turn ends.
        var lines: std.Io.Writer.Allocating = .init(runner.gpa);
        defer lines.deinit();
        const events = runner.open_tools.items.len + runner.open_items_count();
        const wire = runner.begin_publish_batch(&lines, events);
        errdefer runner.abort_publish_batch(wire, &lines);
        try runner.fail_open_tools(stop);
        try runner.close_reasoning(if (status == .failed) .failed else .completed);
        // A stop is no failure of the streamed answer: the turn says it was interrupted
        // (reference: src/runner/runner.odin:770-771). A failure closes its message with the
        // error before it ends the turn.
        if (runner.message_id.items.len > 0) {
            try runner.close_agent_message(if (status == .failed) .failed else .completed);
        }
        try runner.end_publish_batch(wire, &lines);
    }
    try runner.sweep_steers();
    try runner.close_answered_turn_said(status);
    var id_buffer: [ID_BYTES]u8 = undefined;
    const turn = id_buffer[0..runner.turn.items.len];
    @memcpy(turn, runner.turn.items);
    runner.turn.clearRetainingCapacity();
    runner.taken_end = null;
    {
        var scratch: std.heap.ArenaAllocator = .init(runner.gpa);
        defer scratch.deinit();
        try runner.flush_skills(scratch.allocator());
    }
    runner.last_status = status;
    switch (status) {
        .failed => runner.continuation.invalidate(.Provider_Error),
        .interrupted => runner.continuation.invalidate(.Stop),
        else => {},
    }
    _ = try runner.publish(
        .@"turn.completed",
        turn,
        null,
        null,
        protocol.TurnCompletedData{ .status = status, .usage = runner.turn_usage() },
        null,
    );
    try runner.publish_busy();
    try runner.publish_stats();
}

/// Takes each unread steer back from the agent, for the next turn. One that the agent read gets
/// its user item now: the agent's own output of it can be gone with a stop.
fn sweep_steers(runner: *Runner) !void {
    var returned = false;
    var index: usize = 0;
    while (index < runner.queue.len()) {
        const entry = &runner.queue.entries.items[index];
        const offered = entry.handoff == .offered;
        if (runner.take_back(entry)) {
            returned = returned or offered;
            index += 1;
        } else {
            runner.publish_read(index, entry.user_item()) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return err,
                // The entry stays; the next sweep or the next open stores its item.
                else => {
                    std.log.warn("runner: the user item of a steer waits: {t}", .{err});
                    index += 1;
                },
            };
        }
    }
    if (!returned) return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    _ = try runner.publish_queue(arena_state.allocator());
}

fn begin_queued_turn(runner: *Runner) !void {
    if (runner.user_command != null) return;
    const index = runner.queue.next_prompt() orelse return;
    const entry = &runner.queue.entries.items[index];
    assert(entry.handoff == .waiting);
    // The entry keeps its place until the agent has the prompt and its user item is stored. The
    // start gets a copy: it can remove an earlier entry that the agent read, which moves this one.
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = try arena.dupe(u8, entry.id);
    const prompt: OwnedInput = try .init(arena, entry.prompt.input);
    const author: protocol.Author = .{
        .id = try arena.dupe(u8, entry.author.id),
        .name = try arena.dupe(u8, entry.author.name),
        .via = try arena.dupe(u8, entry.author.via),
    };
    runner.begin_prompt(
        id,
        prompt.input,
        entry.mode,
        author,
        .queued,
    ) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return err,
        else => {
            assert(!runner.busy());
            runner.delay_step();
            return runner.publish_queue_waits(@errorName(err));
        },
    };
}

/// The first queued prompt did not start: the clients get the queue with it and the reason.
fn publish_queue_waits(runner: *Runner, reason: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wait_s = @divCeil(runner.retry_wait_ns() orelse 0, std.time.ns_per_s);
    runner.queue_waits = true;
    _ = try runner.publish(.@"status.updated", null, null, null, protocol.StatusUpdatedData{
        .busy = false,
        .status_line = try arena.print(
            "the queue waits: the next message did not start ({s}); new attempt in {d} s",
            .{ reason, wait_s },
        ),
        .@"x-ymir/level" = .@"error",
    }, null);
    _ = runner.publish_queue(arena) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return err,
        // The store fails: `publish` sent the event without a seq.
        else => {},
    };
}

const RETRY_STEP_NS: u64 = std.time.ns_per_s;
/// The longest wait is 64 s.
const RETRY_DOUBLINGS_MAX = 6;

/// Moves the running turn one agent output forward, or starts the turn of the first queued prompt.
/// After a failure `wants_step` is false for a time, so that the loop does not spin.
pub fn step(runner: *Runner) !void {
    if (!runner.busy()) return runner.begin_queued_turn();
    runner.step_turn() catch |err| {
        runner.delay_step();
        return err;
    };
    // The step can end the turn and fail to start the next one, which waits then.
    if (runner.busy()) runner.step_worked();
}

/// A queued steer goes in at a message boundary first.
fn step_turn(runner: *Runner) !void {
    if (runner.taken_end) |end| return runner.end_turn(end.status, end.stop, true);
    // A held session asks its limit again before the turn's first model call.
    if (runner.limit_held) try runner.recheck_limit();
    if (!runner.busy()) return;
    // The calls before this output: a limit may end the turn here.
    try runner.report_calls();
    if (!runner.busy()) return;
    if (runner.approval_request.items.len > 0) return;
    if (runner.queue.first_waiting_steer()) |index| {
        const entry = &runner.queue.entries.items[index];
        const user = entry.user_item();
        var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const prefix = entry.steer_prefix orelse made: {
            const directive =
                try runner.workflow_directive(arena, user.input.text, entry.author);
            const gap = if (directive.len == 0) "" else "\n\n";
            const text = try std.mem.concat(runner.gpa, u8, &.{ directive, gap });
            entry.steer_prefix = text;
            break :made text;
        };
        // A turn can finish before its final output reaches the runner.
        const tracked = try runner.agent.submit(user, .steer, prefix);
        if (tracked orelse try runner.agent.steer(.{
            .text = try std.mem.concat(arena, u8, &.{ prefix, user.input.text }),
            .images = user.input.images,
        })) {
            // A tracked steer stays in the queue until its user item says that the agent read it.
            if (tracked == null) return runner.publish_read(index, user);
            entry.handoff = .offered;
            runner.place_offered(index);
            _ = try runner.publish_queue(arena);
            return;
        }
    }
    const output = runner.agent.next() orelse
        return runner.end_turn(.completed, .turn_ended, true);
    switch (output) {
        .user_item => |user| if (runner.queue.find(user.id)) |index|
            try runner.publish_read(index, user)
        else
            try runner.publish_user_item(user),
        .message_start => {
            var lines: std.Io.Writer.Allocating = .init(runner.gpa);
            defer lines.deinit();
            const wire = runner.begin_publish_batch(&lines, runner.open_items_count() + 1);
            errdefer runner.abort_publish_batch(wire, &lines);
            try runner.close_reasoning(.completed);
            if (runner.message_id.items.len == 0) try runner.open_agent_message();
            try runner.end_publish_batch(wire, &lines);
        },
        .delta => |text| {
            const prev_len = runner.message_text.items.len;
            const offset: i64 = @intCast(prev_len);
            try runner.message_text.appendSlice(runner.gpa, text);
            if (!runner.message_has_fence) {
                const scan_from = prev_len -| 2;
                if (has_fence_marker(runner.message_text.items[scan_from..])) {
                    runner.message_has_fence = true;
                }
            }
            _ = try runner.publish(.@"item.delta", runner.turn.items, runner.message_id
                .items, null, protocol.ItemDeltaData{
                .item = runner.message_id.items,
                .field = "text",
                .offset = offset,
                .text = text,
            }, null);
            try runner.publish_message_highlights();
        },
        .message_end => |text| {
            if (std.mem.eql(u8, runner.message_text.items, text)) {
                std.mem.swap(std.ArrayList(u8), &runner.last_text, &runner.message_text);
            } else {
                runner.last_text.clearRetainingCapacity();
                try runner.last_text.appendSlice(runner.gpa, text);
            }
            try runner.close_agent_message_text(.completed, runner.last_text.items);
        },
        .thinking => |text| try runner.reasoning_delta(text),
        .done => {
            try runner.publish_run_ended();
            try runner.end_turn(.completed, .turn_ended, true);
        },
        .approval => |approval| try runner.open_approval(approval),
        .pending => runner.agent_waiting = true,
        .tool_start => |start| {
            var lines: std.Io.Writer.Allocating = .init(runner.gpa);
            defer lines.deinit();
            var events: usize = 1;
            if (runner.reasoning_id.items.len > 0) events += 1;
            if (start.opens_message and runner.message_id.items.len == 0) events += 1;
            const wire = runner.begin_publish_batch(&lines, events);
            errdefer runner.abort_publish_batch(wire, &lines);
            try runner.close_reasoning(.completed);
            try runner.tool_started(start);
            try runner.end_publish_batch(wire, &lines);
        },
        .tool_args_delta => |delta| try runner.tool_args_delta(delta),
        .tool_status => |status| if (runner.open_tool_item(status.call_id)) |id| {
            const update: protocol.ItemUpdatedData = .{ .item = id, .status_text = status.text };
            _ = try runner.publish(.@"item.updated", runner.turn.items, id, null, update, null);
        },
        .tool_end => |end| {
            var lines: std.Io.Writer.Allocating = .init(runner.gpa);
            defer lines.deinit();
            var events: usize = 1;
            if (end.closes_message and runner.message_id.items.len > 0) events += 1;
            const wire = runner.begin_publish_batch(&lines, events);
            errdefer runner.abort_publish_batch(wire, &lines);
            try runner.tool_ended(end);
            try runner.end_publish_batch(wire, &lines);
        },
        .notice => |text| try runner.publish_notice_item(text),
        .warning => |text| try runner.publish_warning_item(text),
        .note => |note| try runner.publish_notice(.{
            .level = note.level,
            .text = note.text,
            .code = "notify",
        }),
        .compaction => |compaction| try runner.publish_compaction(compaction),
        .retry_start => |retry| {
            runner.failed_calls += 1;
            try runner.publish_retry(retry);
        },
        .retry_end => |end| try runner.publish_retry_end(end),
        .failure, .ended => {
            const text = if (output == .failure) output.failure.text else output.ended;
            if (output == .failure) {
                runner.last_failure_kind = output.failure.kind;
                runner.last_failure_progress = output.failure.progress;
                runner.last_provider_end = output.failure.provider_end;
                runner.failed_calls += 1;
            }
            runner.last_text.clearRetainingCapacity();
            try runner.last_text.appendSlice(runner.gpa, text);
            const end: TakenEnd = .{
                .status = if (output == .ended) .interrupted else .failed,
                .stop = if (output == .ended) .backend_ended else .turn_failed,
                .message = if (runner.message_id.items.len == 0) .missing else .open,
            };
            runner.taken_end = end;
            try runner.end_turn(end.status, end.stop, true);
        },
    }
}

/// Asks the limit about the model calls that the agent counted since the last report (none:
/// nothing). A `hold`, `stop` or `refuse` ends the
/// running turn as interrupted with the reasons in a notice; the session has no process
/// to hold, so a hold ends its turn too.
pub fn report_calls(runner: *Runner) !void {
    const of = runner.agent.stats();
    const seen = runner.calls_seen;
    const calls = calls_of(of) - calls_of(seen);
    if (calls <= 0) return;
    runner.calls_seen = of;
    const priced = (of.reported + of.estimates) - (seen.reported + seen.estimates);
    runner.last_call = .{
        .input = of.input - seen.input,
        .output = of.output - seen.output,
        .cache_read = of.cache_read - seen.cache_read,
        .cache_write = of.cache_write - seen.cache_write,
        .cost = if (priced > 0) of.cost - seen.cost else null,
        .calls = calls,
    };
    runner.last_call_estimate = if (of.cost_estimates > seen.cost_estimates)
        of.cost_estimate - seen.cost_estimate
    else
        null;
    runner.call_reports += 1;
    const now = runner.clock.wall_ms();
    var run_buffer: [SESSION_PREFIX.len + SESSION_ID_BYTES_MAX]u8 = undefined;
    const run_id = std.mem.print(&run_buffer, SESSION_PREFIX ++
        "{s}", .{runner.session_id}) catch unreachable;
    // The runner sees its own calls only: the session's tree total is its own.
    const total = count_of(of);
    const data: protocol.UsageData = .{
        .run = run_id,
        .session = runner.session_id,
        .parent = "",
        .subagent = "",
        .model = of.model,
        .point = .call,
        .call = runner.last_call,
        .turns = runner.turns,
        .wall_ms = if (runner.turn_started_ms > 0) @max(now - runner.turn_started_ms, 0) else 0,
        .run_total = total,
        .tree_total = total,
    };
    try runner.ask_limit(&data, now);
    if (runner.busy()) try runner.publish_stats();
}

/// The re-check of a held session at the start of a turn: the limit gets a usage of point
/// `hold` with a zero call. `continue` lets the turn go on; another decision ends it.
fn recheck_limit(runner: *Runner) !void {
    assert(runner.limit_held);
    const of = runner.agent.stats();
    const now = runner.clock.wall_ms();
    var run_buffer: [SESSION_PREFIX.len + SESSION_ID_BYTES_MAX]u8 = undefined;
    const run_id = std.mem.print(&run_buffer, SESSION_PREFIX ++
        "{s}", .{runner.session_id}) catch unreachable;
    const total = count_of(of);
    const data: protocol.UsageData = .{
        .run = run_id,
        .session = runner.session_id,
        .parent = "",
        .subagent = "",
        .model = of.model,
        .point = .hold,
        .call = .{ .input = 0, .output = 0, .cache_read = 0, .cache_write = 0, .calls = 0 },
        .turns = runner.turns,
        .wall_ms = 0,
        .run_total = total,
        .tree_total = total,
    };
    try runner.ask_limit(&data, now);
}

/// Asks the session's limit about `data` and writes one audit row per answer. `continue`
/// does nothing; `hold`, `stop` or `refuse` ends the running turn as interrupted with the
/// reasons in a notice, and only `hold` makes the next turn ask again.
fn ask_limit(runner: *Runner, data: *const protocol.UsageData, now: i64) !void {
    const hook = runner.limit orelse {
        runner.limit_held = false;
        return;
    };
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answers = try hook.ask(arena, try limit_module.input_of(arena, .usage, null, data));
    for (answers) |answer| {
        limit_module.audit_write(
            runner.project_db,
            arena,
            now,
            data.run,
            .usage,
            answer,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.log.warn(
                "limit: the audit row of {s} was not written: {t}",
                .{ data.run, err },
            ),
        };
    }
    const decision = limit_module.strictest(answers);
    runner.limit_held = decision == .hold;
    switch (decision) {
        .@"continue" => return,
        .hold, .stop, .refuse => {},
    }
    if (!runner.busy() or !runner.agent.abort()) return;
    try runner.cancel_approval();
    const text = try arena.print(
        "[ymir limit] {s}",
        .{try limit_module.reasons_text(arena, answers)},
    );
    try runner.publish_notice_item(text);
    runner.last_text.clearRetainingCapacity();
    try runner.last_text.appendSlice(runner.gpa, text);
    try runner.end_turn(.interrupted, .run_limit, true);
}

// Approvals

const TITLE_BYTES_MAX = 128;
/// The mode's card: the call runs once or not.
const APPROVAL_DECISIONS = [_]protocol.ApprovalDecision{ .once, .deny };
/// A policy rule's card: a select of these options, each with its decision.
const POLICY_OPTIONS = [_][]const u8{
    "Allow once",
    "Allow for this session",
    "Always in this project",
    "Deny",
};
const POLICY_DECISIONS = [_]protocol.ApprovalDecision{ .once, .session, .project, .deny };
comptime {
    assert(POLICY_OPTIONS.len == POLICY_DECISIONS.len);
}
/// The bytes of the asked actions that one card keeps.
const ASKED_BYTES_MAX = 64 << 10;

/// Opens the user's card for a tool call: `request.opened`, then a request to the host,
/// which sends it to the drive clients. The mode's ask is `request/approval` (once or
/// deny); a policy rule's ask is a `request/dialog` select that also offers the session
/// and project grants.
fn open_approval(runner: *Runner, approval: agent_module.Approval) !void {
    assert(runner.approval_request.items.len == 0);
    var id_buffer: [ID_BYTES]u8 = undefined;
    try runner.approval_request.appendSlice(runner.gpa, runner.new_id(&id_buffer, "rq"));
    errdefer runner.approval_request.clearRetainingCapacity();
    runner.approval_call.clearRetainingCapacity();
    try runner.approval_call.appendSlice(runner.gpa, approval.call_id);
    runner.approval_audit = approval.audit_id;
    runner.approval_nonce = approval.nonce;
    runner.approval_dialog = approval.policy.len > 0;
    runner.approval_asked.clearRetainingCapacity();
    if (approval.asked.len <= ASKED_BYTES_MAX)
        try runner.approval_asked.appendSlice(runner.gpa, approval.asked);
    runner.rpc_count += 1;
    runner.approval_rpc = runner.rpc_count;
    // The card's title names the tool, as clients show it ("Allow write?").
    var title_buffer: [TITLE_BYTES_MAX]u8 = undefined;
    const title = if (approval.tool.len > 0)
        std.mem.print(&title_buffer, "Allow {s}?", .{approval.tool}) catch "Allow the tool call?"
    else
        "Allow the tool call?";
    const item = try runner.new_request_item(&runner.approval_item);
    if (!runner.approval_dialog) {
        const request: protocol.Request = .{
            .request = runner.approval_request.items,
            .session = runner.session_id,
            .item = item,
            .kind = .tool,
            .reason = approval.what,
            .title = title,
            .message = approval.what,
            .available_decisions = &APPROVAL_DECISIONS,
        };
        try runner.start_request_item(request);
        _ = try runner.publish(
            .@"request.opened",
            runner.turn_or_null(),
            item,
            null,
            request,
            null,
        );
        try event.write_request(runner.out, runner.approval_rpc, "request/approval", request);
        try runner.out.writeByte('\n');
        return;
    }
    const text = try runner.gpa.print(
        "{s}\n\n{s}\n\n{s}",
        .{ title, approval.what, approval.policy },
    );
    defer runner.gpa.free(text);
    const request: protocol.Request = .{
        .request = runner.approval_request.items,
        .session = runner.session_id,
        .item = item,
        .kind = .select,
        .title = text,
        .options = &POLICY_OPTIONS,
    };
    try runner.start_request_item(request);
    _ = try runner.publish(.@"request.opened", runner.turn_or_null(), item, null, request, null);
    try event.write_request(runner.out, runner.approval_rpc, "request/dialog", request);
    try runner.out.writeByte('\n');
}

/// Makes the id of a new request item in `slot`: each card has its own item, as the
/// reference runner does for each ask. Returns the id.
fn new_request_item(runner: *Runner, slot: *std.ArrayList(u8)) ![]const u8 {
    var id_buffer: [ID_BYTES]u8 = undefined;
    slot.clearRetainingCapacity();
    try slot.appendSlice(runner.gpa, runner.new_id(&id_buffer, "i"));
    return slot.items;
}

/// Starts the request item of a card (`item.started`, kind request, running), before its
/// `request.opened`.
fn start_request_item(runner: *Runner, request: protocol.Request) !void {
    const id = request.item orelse unreachable;
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.RequestData);
    const item: Item = .{
        .id = id,
        .turn = runner.turn_or_null(),
        .kind = .request,
        .status = .running,
        .at = runner.now_text(&time_buffer),
        .data = .{ .request = request },
    };
    _ = try runner.publish(.@"item.started", runner.turn_or_null(), id, null, item, item);
}

/// Completes the request item of a card after its `request.resolved`: the request's ids
/// (kind tool for an approval, input for any dialog) and the answer.
fn complete_request_item(
    runner: *Runner,
    id: []const u8,
    kind: protocol.RequestKind,
    answer: protocol.RequestResolvedData,
) !void {
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.RequestData);
    const item: Item = .{
        .id = id,
        .turn = runner.turn_or_null(),
        .kind = .request,
        .status = .completed,
        .at = runner.now_text(&time_buffer),
        .data = .{
            .request = .{
                .request = answer.request,
                .session = runner.session_id,
                .item = id,
                .kind = kind,
            },
            .answer = answer,
        },
    };
    _ = try runner.publish(.@"item.completed", runner.turn_or_null(), id, null, item, item);
}

/// The decision of a policy card's option; null: not an option.
fn option_decision(option: []const u8) ?protocol.ApprovalDecision {
    for (POLICY_OPTIONS, POLICY_DECISIONS) |item, decision| {
        if (std.mem.eql(u8, item, option)) return decision;
    }
    return null;
}

/// The answer to a policy card: a `DialogResult` (a cancelled select is a deny) or a
/// decision name. Null: neither.
fn dialog_decision(arena: std.mem.Allocator, json: []const u8) ?protocol.ApprovalDecision {
    if (codec.decode(
        protocol.ApprovalDecision,
        arena,
        json,
        null,
    )) |decision| return decision else |_| {}
    const Answer = struct { value: ?[]const u8 = null, cancelled: bool = false };
    const answer = codec.decode(Answer, arena, json, null) catch return null;
    if (answer.cancelled) return .deny;
    return option_decision(answer.value orelse return null);
}

/// Resolves the open approval: `request.resolved`, the audit answer, then the agent goes
/// on. Returns the event's seq.
fn resolve_approval(
    runner: *Runner,
    decision: protocol.ApprovalDecision,
    author: protocol.Author,
    answer_agent: bool,
) !i64 {
    assert(runner.approval_request.items.len > 0);
    if (!runner.approval_dialog) assert(decision != .session and decision != .project);
    // An approval resolves with the decision's name, a dialog with its `DialogResult`.
    var decision_buffer: [64]u8 = undefined;
    const decision_json = if (!runner.approval_dialog)
        std.mem.print(&decision_buffer, "\"{s}\"", .{@tagName(decision)}) catch unreachable
    else if (decision == .cancel)
        "{\"cancelled\":true}"
    else
        std.mem.print(
            &decision_buffer,
            "{{\"value\":\"{s}\"}}",
            .{dialog_option(decision)},
        ) catch unreachable;
    const answer: protocol.RequestResolvedData = .{
        .request = runner.approval_request.items,
        .decision = .{ .json = decision_json },
        .author = author,
    };
    const item = runner.approval_item.items;
    const turn = runner.turn_or_null();
    const seq = try runner.publish(.@"request.resolved", turn, item, author, answer, null);
    try runner.complete_request_item(item, if (runner.approval_dialog) .input else .tool, answer);
    if (runner.approval_audit != 0) {
        // Best effort, as every audit write: a lost answer loses nothing else.
        audit.write_answer(
            runner.writer.db,
            runner.approval_audit,
            audit_answer(decision),
            author.id,
            runner.clock.wall_ms(),
        ) catch |err| std.log.warn("runner: the audit answer was not written: {t}", .{err});
    }
    runner.resolved_request.clearRetainingCapacity();
    try runner.resolved_request.appendSlice(runner.gpa, runner.approval_request.items);
    runner.approval_request.clearRetainingCapacity();
    runner.approval_audit = 0;
    const nonce = runner.approval_nonce;
    runner.approval_nonce = .none;
    if (decision == .session or decision == .project)
        try runner.store_grants(decision, author, runner.approval_asked.items);
    runner.approval_asked.clearRetainingCapacity();
    const allow = decision == .once or decision == .session or decision == .project;
    // A user's shell line waits for this card: it runs, or it ends denied.
    if (runner.user_command) |command| if (command.slot == null) {
        if (allow)
            try runner.start_command()
        else
            try runner.end_command(.failed, COMMAND_DENIED, null);
        return seq;
    };
    // A policy card's Deny asks for the note that the model sees; the call waits for it.
    if (answer_agent and runner.approval_dialog and decision == .deny and !runner.approval_note) {
        runner.approval_nonce = nonce;
        try runner.open_approval_note();
        return seq;
    }
    runner.approval_note = false;
    if (answer_agent) runner.agent.answer(.{
        .call_id = runner.approval_call.items,
        .nonce = nonce,
    }, allow);
    return seq;
}

/// After a policy card's Deny: an input dialog asks for the note that the model sees.
fn open_approval_note(runner: *Runner) !void {
    assert(runner.approval_request.items.len == 0);
    var id_buffer: [ID_BYTES]u8 = undefined;
    try runner.approval_request.appendSlice(runner.gpa, runner.new_id(&id_buffer, "rq"));
    runner.approval_note = true;
    runner.rpc_count += 1;
    runner.approval_rpc = runner.rpc_count;
    const item = try runner.new_request_item(&runner.approval_item);
    const request: protocol.Request = .{
        .request = runner.approval_request.items,
        .session = runner.session_id,
        .item = item,
        .kind = .input,
        .title = approval_module.NOTE_TITLE,
    };
    try runner.start_request_item(request);
    _ = try runner.publish(.@"request.opened", runner.turn_or_null(), item, null, request, null);
    try event.write_request(runner.out, runner.approval_rpc, "request/dialog", request);
    try runner.out.writeByte('\n');
}

/// The answer to the deny's note input (null: cancelled, no note): `request.resolved`, then
/// the waiting call is refused with the note. Returns the event's seq.
fn resolve_approval_note(
    runner: *Runner,
    arena: std.mem.Allocator,
    value: ?[]const u8,
    author: protocol.Author,
) !i64 {
    assert(runner.approval_note);
    assert(runner.approval_request.items.len > 0);
    var decision: std.Io.Writer.Allocating = .init(arena);
    if (value) |text| {
        try decision.writer.writeAll("{\"value\":");
        try codec.write_string(&decision.writer, text);
        try decision.writer.writeByte('}');
    } else try decision.writer.writeAll("{\"cancelled\":true}");
    const answer: protocol.RequestResolvedData = .{
        .request = runner.approval_request.items,
        .decision = .{ .json = decision.written() },
        .author = author,
    };
    const item = runner.approval_item.items;
    const turn = runner.turn_or_null();
    const seq = try runner.publish(.@"request.resolved", turn, item, author, answer, null);
    try runner.complete_request_item(item, .input, answer);
    runner.resolved_request.clearRetainingCapacity();
    try runner.resolved_request.appendSlice(runner.gpa, runner.approval_request.items);
    runner.approval_request.clearRetainingCapacity();
    runner.approval_note = false;
    const nonce = runner.approval_nonce;
    runner.approval_nonce = .none;
    runner.agent.deny(.{
        .call_id = runner.approval_call.items,
        .nonce = nonce,
    }, note_of(value orelse ""));
    return seq;
}

/// The note of a deny as the model gets it: trimmed, and cut at a character boundary to
/// NOTE_BYTES_MAX bytes.
fn note_of(value: []const u8) []const u8 {
    const note = std.mem.trim(u8, value, &std.ascii.whitespace);
    if (note.len <= agent_module.NOTE_BYTES_MAX) return note;
    var end: usize = agent_module.NOTE_BYTES_MAX;
    // A UTF-8 character has at most 3 continuation bytes.
    for (0..3) |_| {
        if (note[end] & 0xC0 != 0x80) break;
        end -= 1;
    }
    return note[0..end];
}

/// A session or project answer: the asked actions (`asked_list`, each ended by a 0 byte) go
/// to the policy check at once, then to `policy_grants` in the session or the project local
/// settings file, so a later runner keeps them. A file that does not load or write keeps the
/// grants for this runner only.
fn store_grants(
    runner: *Runner,
    decision: protocol.ApprovalDecision,
    author: protocol.Author,
    asked_list: []const u8,
) !void {
    assert(decision == .session or decision == .project);
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var asked: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, asked_list, 0);
    while (parts.next()) |entry| {
        if (asked.items.len >= GRANTS_MAX) break;
        try runner.grants.grant(entry);
        try asked.append(arena, entry);
    }
    if (asked.items.len == 0) return;
    const layer: table.Layer = if (decision == .project) .project else .session;
    const path = runner.settings_files.of(layer) orelse return;
    // The layer's own list first, then the new entries, each once.
    var own = layers.empty_stack();
    own.set(layer, runner.settings.stack.get(layer));
    var entries: std.ArrayList([]const u8) = .empty;
    try entries.appendSlice(arena, try layers.grants_of(arena, &own, GRANTS_KEY));
    for (asked.items) |entry| {
        if (entries.items.len >= GRANTS_MAX) break;
        var known = false;
        for (entries.items) |item| known = known or std.mem.eql(u8, item, entry);
        if (!known) try entries.append(arena, entry);
    }
    var json: std.Io.Writer.Allocating = .init(arena);
    try json.writer.writeByte('[');
    for (entries.items, 0..) |entry, index| {
        if (index > 0) try json.writer.writeByte(',');
        try codec.write_string(&json.writer, entry);
    }
    try json.writer.writeByte(']');
    const pairs = [_]files.Pair{.{ .key = GRANTS_KEY, .value = json.written() }};
    switch (try files.write_checked(arena, runner.io, std.Io.Dir.cwd(), path, &pairs, null)) {
        .refused, .unchanged => return,
        .written => |members| try runner.settings_written(layer, path, members, false),
    }
    runner.settings_rev += 1;
    _ = try runner.publish(.@"settings.updated", runner.turn_or_null(), null, author, protocol
        .SettingsUpdatedData{
        .scope = if (layer == .project) .project else .session,
        .key = GRANTS_KEY,
        .value = .{ .json = json.written() },
        .rev = runner.settings_rev,
        .stored = true,
    }, null);
}

fn dialog_option(decision: protocol.ApprovalDecision) []const u8 {
    for (POLICY_OPTIONS, POLICY_DECISIONS) |item, known| {
        if (known == decision) return item;
    }
    unreachable;
}

/// The most subagent asks the top session's queue holds; a row past it is given back, so a
/// later pass takes it again.
const APPROVAL_QUEUE_MAX = 4 * approval_module.TAKE_MAX;

/// The card of the top session's approval queue: the dialog open now, the rows its answer
/// settles and the state of a deny's note.
const QueueCard = struct {
    /// The open dialog's request id (empty: none) and its `request/dialog` call id.
    request: std.ArrayList(u8) = .empty,
    rpc: u64 = 0,
    /// The rows its answer settles.
    ids: std.ArrayList(i64) = .empty,
    /// The subagent of the "Deny all from subagent" option (empty: not offered).
    deny_from: std.ArrayList(u8) = .empty,
    /// The open dialog is the deny's note input.
    note: bool = false,
    /// The card's end (wall ms): then its rows get a timeout.
    until_ms: i64 = 0,
    /// The row the user asked to answer on its own ("One by one"); 0: none.
    single: i64 = 0,

    fn deinit(card: *QueueCard, gpa: std.mem.Allocator) void {
        card.request.deinit(gpa);
        card.ids.deinit(gpa);
        card.deny_from.deinit(gpa);
        card.* = undefined;
    }
};

/// Serves the subagent approvals this session holds, at most once per `ORACLE_CHECK_MS`:
/// its policy answers them and an ask goes on up the chain. At the top the rows that only
/// the user can answer join the queue, which each pass serves (`queue_pass`). A failed read
/// changes nothing.
pub fn approval_watch(runner: *Runner) !void {
    const server = runner.approvals orelse return;
    if (runner.oracle_source.len > 0) return;
    const now = runner.clock.wall_ms();
    if (runner.approval_checked_ms != 0 and
        now - runner.approval_checked_ms < ORACLE_CHECK_MS) return;
    runner.approval_checked_ms = now;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A subagent holds as its run id under its parent; a session as `sup:<id>`, at the top.
    var parent_buffer: [approval_module.ID_BYTES_MAX]u8 = undefined;
    const parent = approval_module.parent_of(
        runner.project_db,
        &parent_buffer,
        runner.session_id,
    ) catch return;
    var holder_buffer: [RECIPIENT_BYTES]u8 = undefined;
    const holder = if (parent != null)
        runner.session_id
    else
        recipient_of(&holder_buffer, runner.session_id);
    const for_user = server.serve_rows(
        runner.project_db,
        arena,
        now,
        holder,
        parent orelse "",
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    // Only the top's user answers a row: a subagent's serve passes every ask on.
    if (parent != null) return;
    try runner.queue_pass(arena, now, holder, for_user);
}

/// One pass of the top session's queue: the rows `add` join it; then each row whose deadline
/// passed ends as a timeout and each row of an ended subagent as unattended, also while a card
/// is open; then the open card's own end; then the next card.
fn queue_pass(
    runner: *Runner,
    arena: std.mem.Allocator,
    now: i64,
    holder: []const u8,
    add: []const approval_module.ForUser,
) !void {
    for (add) |item| {
        if (runner.approval_queue.items.len < APPROVAL_QUEUE_MAX) {
            try runner.approval_queue.append(runner.gpa, item.row.id);
            continue;
        }
        if (approval_module.release(
            runner.project_db,
            item.row.id,
            holder,
        )) |_| {} else |err| std.log.warn(
            "runner: approval {d} was not given back: {t}",
            .{ item.row.id, err },
        );
    }
    const card = &runner.queue_card;
    var index: usize = 0;
    while (index < runner.approval_queue.items.len) {
        const id = runner.approval_queue.items[index];
        if (!try runner.queue_row_ended(arena, now, holder, id)) {
            index += 1;
            continue;
        }
        _ = runner.approval_queue.orderedRemove(index);
        // The card goes; the next one shows the rows that are left.
        if (std.mem.findScalar(i64, card.ids.items, id) != null) try runner.queue_card_close();
    }
    if (card.request.items.len > 0 and now >= card.until_ms) {
        // No answer in time: a timeout. A deny whose note did not come stays a deny.
        if (card.note)
            try runner.queue_settle(arena, now, holder, .deny, .user, "", LOCAL_AUTHOR)
        else
            try runner.queue_settle(arena, now, holder, .timeout, .policy, "", LOCAL_AUTHOR);
    }
    if (card.request.items.len == 0 and runner.approval_queue.items.len > 0) {
        try runner.queue_card_show(arena, now, holder);
    }
}

/// Whether queued row `id` leaves the queue: gone, answered, passed on, past its deadline (a
/// timeout) or of a subagent that ended (unattended).
fn queue_row_ended(
    runner: *Runner,
    arena: std.mem.Allocator,
    now: i64,
    holder: []const u8,
    id: i64,
) !bool {
    const db = runner.project_db;
    const row = try approval_module.get(db, arena, id) orelse return true;
    if (row.answer != .none or !std.mem.eql(u8, row.holder, holder)) return true;
    if (try approval_module.Body.decode(arena, row.body)) |body| {
        if (body.deadline > 0 and now >= body.deadline) {
            _ = try approval_module.answer(db, now, id, holder, .timeout, "", .policy);
            return true;
        }
    }
    if (try approval_module.ended(db, row.origin)) {
        const note = try arena.print("{s} ended", .{row.origin});
        _ = try approval_module.answer(db, now, id, holder, .unattended, note, .policy);
        return true;
    }
    return false;
}

/// The card of the queue's head: the queued asks of the same actions (one answer settles them
/// all), who else waits, and its end: the earliest deadline of its rows, at most the top's own
/// ask timeout away. A head that does not parse is a deny.
fn queue_card_show(runner: *Runner, arena: std.mem.Allocator, now: i64, holder: []const u8) !void {
    const server = runner.approvals.?;
    const db = runner.project_db;
    const card = &runner.queue_card;
    assert(card.request.items.len == 0);
    const head_id = runner.approval_queue.items[0];
    const head_row = try approval_module.get(db, arena, head_id);
    const head_body = if (head_row) |row|
        try approval_module.Body.decode(arena, row.body)
    else
        null;
    if (head_row == null or head_body == null) {
        if (head_row != null) _ = try approval_module.answer(
            db,
            now,
            head_id,
            holder,
            .deny,
            "the request did not parse",
            .holder,
        );
        _ = runner.approval_queue.orderedRemove(0);
        return;
    }
    const head = head_row.?;
    const body = head_body.?;
    const facts = try server.card_facts(arena, body);
    const key = try approval_module.actions_key(arena, body.actions);
    card.ids.clearRetainingCapacity();
    var group: std.ArrayList(u8) = .empty;
    var others: std.ArrayList([]const u8) = .empty;
    var more: u32 = 0;
    var from_head: u32 = 0;
    var earliest = body.deadline;
    for (runner.approval_queue.items) |id| {
        const row = try approval_module.get(db, arena, id) orelse continue;
        const request = try approval_module.Body.decode(arena, row.body);
        if (std.mem.eql(u8, row.origin, head.origin)) from_head += 1;
        const same = id == head.id or (request != null and card.single != head.id and
            std.mem.eql(u8, try approval_module.actions_key(arena, request.?.actions), key));
        if (same) {
            const asked = request orelse body;
            try card.ids.append(runner.gpa, id);
            try group.appendSlice(arena, try approval_module.group_line(arena, row.origin, asked));
            if (asked.deadline > 0 and (earliest == 0 or asked.deadline < earliest)) {
                earliest = asked.deadline;
            }
            continue;
        }
        more += 1;
        var known = false;
        for (others.items) |name| known = known or std.mem.eql(u8, name, row.origin);
        if (!known) try others.append(arena, row.origin);
    }
    var text: std.ArrayList(u8) = .empty;
    const head_text = try approval_module.card_text(arena, head.origin, body, facts.rule);
    try text.appendSlice(arena, head_text);
    if (card.ids.items.len > 1) try text.appendSlice(arena, try arena.print(
        "\n\n{d} asks of the same actions; one answer settles all:{s}",
        .{ card.ids.items.len, group.items },
    ));
    if (more > 0) try text.appendSlice(arena, try arena.print(
        "\n\n{d} more waiting ({s})",
        .{ more, try std.mem.join(arena, ", ", others.items) },
    ));
    card.deny_from.clearRetainingCapacity();
    if (from_head > 1) try card.deny_from.appendSlice(runner.gpa, head.origin);
    var timeout_ms: i64 = facts.timeout_ms;
    if (earliest > 0) timeout_ms = @min(timeout_ms, earliest - now);
    timeout_ms = @max(timeout_ms, 1);
    card.until_ms = now + timeout_ms;
    const options = try approval_module.card_options(
        arena,
        card.ids.items.len,
        card.deny_from.items,
    );
    const labels = try arena.alloc([]const u8, options.len);
    for (labels, options) |*label, option| label.* = option.label;
    try runner.queue_dialog_open(.select, text.items, labels, timeout_ms);
}

/// Opens a dialog of the queue's card: `request.opened`, then a `request/dialog` to the host.
fn queue_dialog_open(
    runner: *Runner,
    kind: protocol.RequestKind,
    title: []const u8,
    options: []const []const u8,
    timeout_ms: i64,
) !void {
    const card = &runner.queue_card;
    assert(card.request.items.len == 0);
    var id_buffer: [ID_BYTES]u8 = undefined;
    try card.request.appendSlice(runner.gpa, runner.new_id(&id_buffer, "rq"));
    runner.rpc_count += 1;
    card.rpc = runner.rpc_count;
    const request: protocol.Request = .{
        .request = card.request.items,
        .session = runner.session_id,
        .kind = kind,
        .title = title,
        .options = options,
        .@"x-ymir/timeout_ms" = timeout_ms,
    };
    _ = try runner.publish(.@"request.opened", runner.turn_or_null(), null, null, request, null);
    try event.write_request(runner.out, card.rpc, "request/dialog", request);
    try runner.out.writeByte('\n');
}

/// The card goes; its rows stay queued unless settled. A dialog still open resolves as
/// cancelled, so the clients close it.
fn queue_card_close(runner: *Runner) !void {
    const card = &runner.queue_card;
    if (card.request.items.len > 0) {
        _ = try runner.publish(.@"request.resolved", runner
            .turn_or_null(), null, LOCAL_AUTHOR, protocol.RequestResolvedData{
            .request = card.request.items,
            .decision = .{ .json = "{\"cancelled\":true}" },
            .author = LOCAL_AUTHOR,
        }, null);
        runner.resolved_request.clearRetainingCapacity();
        try runner.resolved_request.appendSlice(runner.gpa, card.request.items);
        card.request.clearRetainingCapacity();
    }
    card.ids.clearRetainingCapacity();
    card.deny_from.clearRetainingCapacity();
    card.note = false;
}

/// The card's answer to each of its rows, then the card goes. A session or project grant is
/// written once, from the first row's actions: the rows share them.
fn queue_settle(
    runner: *Runner,
    arena: std.mem.Allocator,
    now: i64,
    holder: []const u8,
    given: approval_module.Answer,
    by: approval_module.By,
    note: []const u8,
    author: protocol.Author,
) !void {
    const card = &runner.queue_card;
    const db = runner.project_db;
    const grant: ?protocol.ApprovalDecision = switch (given) {
        .allow_session => .session,
        .allow_project => .project,
        .none, .allow_once, .deny, .timeout, .unattended => null,
    };
    if (grant) |decision| if (card.ids.items.len > 0) {
        const row = try approval_module.get(db, arena, card.ids.items[0]);
        const body = if (row) |first| try approval_module.Body.decode(arena, first.body) else null;
        if (body) |request| {
            var asked: std.ArrayList(u8) = .empty;
            for (request.actions) |entry| {
                try asked.appendSlice(arena, entry);
                try asked.append(arena, 0);
            }
            try runner.store_grants(decision, author, asked.items);
        }
    };
    for (card.ids.items) |id| {
        if (approval_module.answer(db, now, id, holder, given, note, by)) |_| {} else |err| {
            std.log.warn("runner: the answer to approval {d} was not written: {t}", .{ id, err });
        }
        if (std.mem.findScalar(i64, runner.approval_queue.items, id)) |at| {
            _ = runner.approval_queue.orderedRemove(at);
        }
    }
    try runner.queue_card_close();
}

fn is_queue_card_reply(runner: *const Runner, message: envelope.Message) bool {
    if (runner.queue_card.request.items.len == 0) return false;
    const id = std.fmt.parseInt(u64, message.id.json, 10) catch return false;
    return id == runner.queue_card.rpc;
}

/// The host's reply to the queue card's `request/dialog`; an error reply cancels it.
fn queue_card_reply(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const failed = message.@"error" != null or message.result.json.len == 0;
    const answer = if (failed) AskAnswer{ .value = null } else ask_answer_of(
        arena,
        message.result.json,
    ) orelse AskAnswer{ .value = null };
    _ = try runner.queue_card_answer(arena, answer, answer.author orelse LOCAL_AUTHOR);
}

/// The user's answer to the queue's card: `request.resolved`, then the rows get it (a cancel
/// is a deny), a deny asks for its note first and "One by one" shows the head alone; then the
/// next card opens. Returns the event's seq.
fn queue_card_answer(
    runner: *Runner,
    arena: std.mem.Allocator,
    answer: AskAnswer,
    author: protocol.Author,
) !i64 {
    const card = &runner.queue_card;
    assert(card.request.items.len > 0);
    var decision: std.Io.Writer.Allocating = .init(arena);
    if (answer.value) |value| {
        try decision.writer.writeAll("{\"value\":");
        try codec.write_string(&decision.writer, value);
        try decision.writer.writeByte('}');
    } else try decision.writer.writeAll("{\"cancelled\":true}");
    const seq = try runner.publish(.@"request.resolved", runner
        .turn_or_null(), null, author, protocol.RequestResolvedData{
        .request = card.request.items,
        .decision = .{ .json = decision.written() },
        .author = author,
    }, null);
    runner.resolved_request.clearRetainingCapacity();
    try runner.resolved_request.appendSlice(runner.gpa, card.request.items);
    card.request.clearRetainingCapacity();
    const now = runner.clock.wall_ms();
    var holder_buffer: [RECIPIENT_BYTES]u8 = undefined;
    const holder = recipient_of(&holder_buffer, runner.session_id);
    try runner.queue_choose(arena, now, holder, answer.value, author);
    try runner.queue_pass(arena, now, holder, &.{});
    return seq;
}

/// What the answer `value` (null: cancelled) does to the card's rows.
fn queue_choose(
    runner: *Runner,
    arena: std.mem.Allocator,
    now: i64,
    holder: []const u8,
    value: ?[]const u8,
    author: protocol.Author,
) !void {
    const card = &runner.queue_card;
    const given = value orelse
        return runner.queue_settle(arena, now, holder, .deny, .user, "", author);
    if (card.note) {
        const note = std.mem.trim(u8, given, &std.ascii.whitespace);
        return runner.queue_settle(arena, now, holder, .deny, .user, note, author);
    }
    const options = try approval_module.card_options(
        arena,
        card.ids.items.len,
        card.deny_from.items,
    );
    const choice = approval_module.card_choice(options, given) orelse
        return runner.queue_settle(arena, now, holder, .deny, .user, "", author);
    switch (choice) {
        .once => try runner.queue_settle(arena, now, holder, .allow_once, .user, "", author),
        .session => try runner.queue_settle(arena, now, holder, .allow_session, .user, "", author),
        .project => try runner.queue_settle(arena, now, holder, .allow_project, .user, "", author),
        .one_by_one => {
            card.single = card.ids.items[0];
            try runner.queue_card_close();
        },
        .deny, .deny_from => {
            if (choice == .deny_from) {
                card.ids.clearRetainingCapacity();
                for (runner.approval_queue.items) |id| {
                    const db = runner.project_db;
                    const row = try approval_module.get(db, arena, id) orelse continue;
                    if (std.mem.eql(u8, row.origin, card.deny_from.items)) {
                        try card.ids.append(runner.gpa, id);
                    }
                }
            }
            card.note = true;
            const left = @max(card.until_ms - now, 1);
            try runner.queue_dialog_open(.input, approval_module.NOTE_TITLE, &.{}, left);
        },
    }
}

/// The turn ends while its approval is open: the request resolves as cancelled. The
/// agent's turn is already aborted, so it gets no answer.
fn cancel_approval(runner: *Runner) !void {
    if (runner.approval_request.items.len == 0) return;
    _ = try runner.resolve_approval(.cancel, LOCAL_AUTHOR, false);
}

fn audit_answer(decision: protocol.ApprovalDecision) audit.Answer {
    return switch (decision) {
        .once => .allow_once,
        .session => .allow_session,
        .project => .allow_project,
        .deny, .cancel => .deny,
    };
}

/// The host's reply to `request/approval`: the first client answer, with its author. An
/// error reply is a client that cannot answer: the request stays open, and
/// `request/respond` or a stop still ends it.
fn approval_reply(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    if (runner.approval_request.items.len == 0) return;
    const id = std.fmt.parseInt(u64, message.id.json, 10) catch return;
    if (id != runner.approval_rpc) return;
    if (message.@"error" != null) return;
    if (runner.approval_note) {
        const answer = if (message.result.json.len == 0)
            AskAnswer{ .value = null }
        else
            ask_answer_of(arena, message.result.json) orelse AskAnswer{ .value = null };
        const author = answer.author orelse LOCAL_AUTHOR;
        _ = try runner.resolve_approval_note(arena, answer.value, author);
        return;
    }
    if (message.result.json.len == 0) {
        _ = try runner.resolve_approval(.cancel, LOCAL_AUTHOR, true);
        return;
    }
    if (runner.approval_dialog) {
        // A select's answer: an option; any other value is a deny, as a cancelled select.
        const Answer = struct { value: ?[]const u8 = null, cancelled: bool =
            false,
            author: ?protocol.Author = null };
        const answer = codec.decode(
            Answer,
            arena,
            message.result.json,
            null,
        ) catch Answer{ .cancelled = true };
        const decision = if (answer.value) |value| option_decision(value) orelse .deny else .deny;
        _ = try runner.resolve_approval(decision, answer.author orelse LOCAL_AUTHOR, true);
        return;
    }
    const Answer = struct { decision: protocol.ApprovalDecision, author: ?protocol.Author = null };
    const answer = codec.decode(
        Answer,
        arena,
        message.result.json,
        null,
    ) catch Answer{ .decision = .cancel };
    // The mode's card offers no grant: a session or project answer is a deny.
    const decision: protocol.ApprovalDecision = switch (answer.decision) {
        .session, .project => .deny,
        else => answer.decision,
    };
    _ = try runner.resolve_approval(decision, answer.author orelse LOCAL_AUTHOR, true);
}

// The question card

/// ask_user{}'s card: a posted card opens as a `request/dialog` select whose title is
/// ASK_TITLE and the questions; a card whose call stopped waiting resolves as cancelled.
pub fn ask_poll(runner: *Runner) !void {
    const card = runner.ask_card orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (card.take_withdrawn()) {
        if (runner.ask_request.items.len > 0)
            _ = try runner.resolve_ask(arena, .{ .value = null }, LOCAL_AUTHOR);
        return;
    }
    if (runner.ask_request.items.len > 0) return;
    const questions = try card.take_posted(arena) orelse return;
    var id_buffer: [ID_BYTES]u8 = undefined;
    try runner.ask_request.appendSlice(runner.gpa, runner.new_id(&id_buffer, "rq"));
    runner.rpc_count += 1;
    runner.ask_rpc = runner.rpc_count;
    const item = try runner.new_request_item(&runner.ask_item);
    const request: protocol.Request = .{
        .request = runner.ask_request.items,
        .session = runner.session_id,
        .item = item,
        .kind = .select,
        .title = try std.mem.concat(arena, u8, &.{ ask_card_module.ASK_TITLE, questions }),
        .options = &.{},
    };
    try runner.start_request_item(request);
    _ = try runner.publish(.@"request.opened", runner.turn_or_null(), item, null, request, null);
    try event.write_request(runner.out, runner.ask_rpc, "request/dialog", request);
    try runner.out.writeByte('\n');
}

/// The session closes: the call that waits on the question card stops, and an open card
/// resolves as cancelled, once.
fn close_ask(runner: *Runner) !void {
    const card = runner.ask_card orelse return;
    card.close();
    if (runner.ask_request.items.len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    _ = try runner.resolve_ask(arena_state.allocator(), .{ .value = null }, LOCAL_AUTHOR);
}

/// A select's answer to the card: the answers (the value as sent, or the text of a string
/// value); null value: cancelled.
const AskAnswer = struct { value: ?[]const u8, author: ?protocol.Author = null };

/// The answer of a `DialogResult`; null: not one.
fn ask_answer_of(arena: std.mem.Allocator, json: []const u8) ?AskAnswer {
    const Result = struct { value: codec.Raw = .{}, cancelled: bool =
        false,
        author: ?protocol.Author = null };
    const result = codec.decode(Result, arena, json, null) catch return null;
    const value = result.value.json;
    if (result.cancelled or value.len == 0 or
        std.mem.eql(u8, value, "null")) return .{ .value = null, .author = result.author };
    if (value[0] != '"') return .{ .value = value, .author = result.author };
    const text = codec.decode([]const u8, arena, value, null) catch return null;
    return .{ .value = text, .author = result.author };
}

fn is_ask_reply(runner: *const Runner, message: envelope.Message) bool {
    if (runner.ask_request.items.len == 0) return false;
    const id = std.fmt.parseInt(u64, message.id.json, 10) catch return false;
    return id == runner.ask_rpc;
}

/// The host's reply to the card's `request/dialog`. An error reply leaves the card open,
/// as for `request/approval`.
fn ask_reply(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    if (message.@"error" != null) return;
    const answer = if (message.result.json.len == 0) AskAnswer{ .value = null } else ask_answer_of(
        arena,
        message.result.json,
    ) orelse AskAnswer{ .value = null };
    _ = try runner.resolve_ask(arena, answer, answer.author orelse LOCAL_AUTHOR);
}

/// Resolves the open card: `request.resolved`, then the waiting call gets the answer.
/// Returns the event's seq.
fn resolve_ask(
    runner: *Runner,
    arena: std.mem.Allocator,
    answer: AskAnswer,
    author: protocol.Author,
) !i64 {
    assert(runner.ask_request.items.len > 0);
    var decision: std.Io.Writer.Allocating = .init(arena);
    if (answer.value) |value| {
        try decision.writer.writeAll("{\"value\":");
        try codec.write_string(&decision.writer, value);
        try decision.writer.writeByte('}');
    } else try decision.writer.writeAll("{\"cancelled\":true}");
    const resolved: protocol.RequestResolvedData = .{
        .request = runner.ask_request.items,
        .decision = .{ .json = decision.written() },
        .author = author,
    };
    const item = runner.ask_item.items;
    const turn = runner.turn_or_null();
    const seq = try runner.publish(.@"request.resolved", turn, item, author, resolved, null);
    try runner.complete_request_item(item, .input, resolved);
    runner.resolved_request.clearRetainingCapacity();
    try runner.resolved_request.appendSlice(runner.gpa, runner.ask_request.items);
    runner.ask_request.clearRetainingCapacity();
    const card = runner.ask_card orelse return seq;
    const value = answer.value orelse {
        try card.resolve(null);
        return seq;
    };
    try card.resolve(if (value.len <= ask_card_module.ANSWER_BYTES_MAX) value else null);
    return seq;
}

// The backlog

/// The backlog's project key: the project id, or the root when the project has none.
pub fn backlog_project(runner: *const Runner) []const u8 {
    return if (runner.project_id.len > 0) runner.project_id else runner.root;
}

/// Opens planner.db of the state folder lazily without sending an RPC reply; null when the
/// runner has no state folder or the database cannot be opened.
fn open_backlog_db(runner: *Runner, arena: std.mem.Allocator) error{OutOfMemory}!?store.Db {
    if (runner.backlog_db) |db| return db;
    if (runner.state_root.len == 0) return null;
    const path = try arena.dupeSentinel(u8, try std.fs.path.join(
        arena,
        &.{ runner.state_root, "planner.db" },
    ), 0);
    var refusal: store.Refusal = .{};
    runner.backlog_db = store.open(.planner, path, .read_write, &refusal) catch |err| switch (err) {
        error.NoMemory => return error.OutOfMemory,
        else => {
            std.log.warn("backlog: planner.db did not open: {t}", .{err});
            return null;
        },
    };
    return runner.backlog_db;
}

/// The host-written open user requests ledger block of this session, from planner.db; "" when
/// none or unavailable. What the user said in another session is not in it.
pub fn ledger_block(runner: *Runner, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    const db = try runner.open_backlog_db(arena) orelse return "";
    const project = runner.backlog_project();
    return backlog_module.block_lines_for_session(db, arena, project, runner.session_id) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.warn("backlog: ledger block read failed: {t}", .{err});
                return "";
            },
        };
}

/// Captures a user-authored prompt or steer verbatim as a `said` row in planner.db before the
/// next model call. Agent-authored prompts and ymir notices are skipped.
fn capture_user_said(
    runner: *Runner,
    arena: std.mem.Allocator,
    text: []const u8,
    author: protocol.Author,
) error{OutOfMemory}!?i64 {
    if (agent_author(author)) return null;
    const db = try runner.open_backlog_db(arena) orelse return null;
    const new: backlog_module.New = .{
        .kind = .said,
        .text = text,
        .state = .open,
        .source = runner.session_id,
        .run = if (runner.subagent) runner.session_id else "",
        .session = runner.session_id,
        .actor = .user,
    };
    const added = backlog_module.add(
        db,
        runner.backlog_project(),
        new,
        runner.clock.wall_ms(),
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("backlog: user message capture failed: {t}", .{err});
            return null;
        },
    };
    return switch (added) {
        .ok => |id| id,
        .refused => null,
    };
}

/// Closes open, unowned, untriaged `said` rows of a completed user turn when the model answered
/// them directly without linking an open commitment or lane.
fn close_answered_turn_said(
    runner: *Runner,
    status: protocol.TurnStatus,
) error{OutOfMemory}!void {
    defer runner.turn_said_ids.clearRetainingCapacity();
    if (status != .completed or runner.subagent) return;
    if (runner.turn_said_ids.items.len == 0 or runner.last_answer_id_len == 0) return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const db = try runner.open_backlog_db(arena) orelse return;
    const project = runner.backlog_project();
    const answer_ref = runner.last_answer_id[0..runner.last_answer_id_len];
    const now = runner.clock.wall_ms();
    for (runner.turn_said_ids.items) |said_id| {
        _ = commitments_module.close_answered_request(
            runner.project_db,
            db,
            arena,
            project,
            said_id,
            answer_ref,
            now,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                std.log.warn("backlog: close answered request #{d} failed: {t}", .{
                    said_id,
                    err,
                });
            },
        };
    }
}

/// planner.db of the state folder, opened at the first backlog call; null after an error
/// reply.
fn backlog_open(runner: *Runner, arena: std.mem.Allocator, id: codec.Raw) !?store.Db {
    if (runner.backlog_db) |db| return db;
    if (runner.state_root.len == 0) {
        try runner.reply_unsupported(id, "x-ymir/backlog", "this runner has no state folder");
        return null;
    }
    const path = try arena.dupeSentinel(u8, try std.fs.path.join(
        arena,
        &.{ runner.state_root, "planner.db" },
    ), 0);
    var refusal: store.Refusal = .{};
    runner.backlog_db = store.open(.planner, path, .read_write, &refusal) catch |err| {
        try runner.reply_kind(id, .internal, try arena.print(
            "backlog: planner.db did not open: {t}",
            .{err},
        ));
        return null;
    };
    return runner.backlog_db;
}

fn backlog_failed(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    err: backlog_module.Error,
) !void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return runner.reply_kind(id, .internal, try arena.print("backlog: {t}", .{err}));
}

fn backlog_refused(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    refusal: backlog_module.Refusal,
    item: i64,
) !void {
    return switch (refusal) {
        .no_item => runner.reply_kind(id, .not_found, try arena.print(
            "no backlog item #{d}; x-ymir/backlog/list gives the items (state open, approved, " ++
                "rejected, done, blocked, queued, in_lane, dropped or all)",
            .{item},
        )),
        .empty_text,
        .too_long,
        .drop_requires_decision,
        .user_only,
        .said_host_only,
        => runner.reply_kind(
            id,
            .invalid_params,
            refusal.text(),
        ),
    };
}

/// `x-ymir/backlog/list`: one item by id, or the items of a state (default: open and
/// approved), newest first.
fn backlog_list(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XBacklogListParams, arena, message) orelse return;
    const db = try runner.backlog_open(arena, message.id) orelse return;
    const project = runner.backlog_project();
    if (params.id) |item_id| {
        const found = backlog_module.get(db, arena, project, item_id) catch |err|
            return runner.backlog_failed(arena, message.id, err);
        const item = found orelse return runner.backlog_refused(
            arena,
            message.id,
            .no_item,
            item_id,
        );
        return runner.reply(message.id, protocol.XBacklogListResult{ .items = &.{item} });
    }
    const asked = params.limit orelse backlog_module.LIST_MAX;
    if (asked < 1) return runner.reply_path(message.id, "limit", "limit: at least 1");
    const limit: u32 = @intCast(@min(asked, backlog_module.LIST_MAX));
    const items = backlog_module.list(
        db,
        arena,
        project,
        params.state,
        limit,
    ) catch |err| return runner.backlog_failed(arena, message.id, err);
    try runner.reply(message.id, protocol.XBacklogListResult{ .items = items });
}

/// `x-ymir/backlog/answer`: the user's verdict and answer. Only a client sends it; no agent
/// tool sets an answer.
fn backlog_answer(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(
        protocol.XBacklogAnswerParams,
        arena,
        message,
    ) orelse return;
    const db = try runner.backlog_open(arena, message.id) orelse return;
    const given: backlog_module.Answer = .{
        .verdict = params.state,
        .text = params.answer,
        .ref = params.answer_ref,
    };
    const result = backlog_module.answer(
        db,
        runner.backlog_project(),
        params.id,
        given,
        runner.clock.wall_ms(),
    ) catch |err| return runner.backlog_failed(arena, message.id, err);
    if (result == .refused)
        return runner.backlog_refused(arena, message.id, result.refused, params.id);
    return runner.backlog_changed(arena, message.id, .answered, params.id);
}

/// `x-ymir/backlog/set`: add, edit, done, blocked or open.
fn backlog_set(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XBacklogSetParams, arena, message) orelse return;
    const db = try runner.backlog_open(arena, message.id) orelse return;
    const project = runner.backlog_project();
    const now = runner.clock.wall_ms();
    const change: backlog_module.Change = switch (params.op) {
        .add => {
            const new: backlog_module.New = .{
                .kind = params.kind orelse .task,
                .text = params.text,
                .source = runner.session_id,
                .run = params.run,
                .rank = params.rank orelse 0,
                .session = runner.session_id,
                .decision = params.decision,
                .actor = .user,
            };
            const added = backlog_module.add(db, project, new, now) catch |err|
                return runner.backlog_failed(arena, message.id, err);
            return switch (added) {
                .ok => |item_id| runner.backlog_changed(arena, message.id, .added, item_id),
                .refused => |refusal| runner.backlog_refused(arena, message.id, refusal, 0),
            };
        },
        .edit => .{ .edit = params.text },
        .done => .{ .done = params.ref },
        .blocked => .{ .blocked = params.need },
        .open => .open,
        .queued => .{ .queued = .{
            .run = params.run,
            .rank = params.rank,
            .decision = params.decision,
        } },
        .in_lane => .{ .in_lane = .{
            .run = params.run,
            .rank = params.rank,
            .decision = params.decision,
        } },
        .dropped => .{ .dropped = .{ .decision = params.decision, .actor = .user } },
    };
    const item_id = params.id orelse return runner.reply_path(
        message.id,
        "id",
        "id: required for edit, done, blocked and open",
    );
    const result = backlog_module.set(db, project, item_id, change, now) catch |err|
        return runner.backlog_failed(arena, message.id, err);
    if (result == .refused)
        return runner.backlog_refused(arena, message.id, result.refused, item_id);
    return runner.backlog_changed(arena, message.id, .set, item_id);
}

/// `x-ymir/backlog/clear`: by default the done and rejected items; one state, one id, or
/// every item with `confirm`. Only a client sends it.
fn backlog_clear(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XBacklogClearParams, arena, message) orelse return;
    if (params.id != null and params.state != null)
        return runner.reply_path(message.id, "id", "give id or state, not both");
    const what: backlog_module.Clear = if (params.id) |item_id|
        .{ .id = item_id }
    else if (params.state) |state| switch (state) {
        .all => if (params.confirm) .all else return runner.reply_path(
            message.id,
            "confirm",
            "clear all removes every item of the project: send confirm true",
        ),
        inline else => |tag| .{ .state = @field(backlog_module.State, @tagName(tag)) },
    } else .finished;
    const db = try runner.backlog_open(arena, message.id) orelse return;
    const removed = backlog_module.clear(
        db,
        runner.backlog_project(),
        what,
    ) catch |err| return runner.backlog_failed(arena, message.id, err);
    if (what == .id and
        removed == 0) return runner.backlog_refused(arena, message.id, .no_item, what.id);
    _ = try runner.publish(
        .@"x-ymir/backlog.changed",
        null,
        null,
        null,
        protocol.XBacklogChangedData{ .change = .cleared, .removed = removed },
        null,
    );
    if (removed > 0) try runner.agent.notice(try arena.print(
        "[ymir backlog] The user removed {d} backlog item{s}.",
        .{ removed, if (removed == 1) "" else "s" },
    ));
    try runner.reply(message.id, protocol.XBacklogClearResult{ .removed = removed });
}

/// After a change of one item: `x-ymir/backlog.changed`, one notice line for the agent, and
/// the item as the reply.
fn backlog_changed(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    change: protocol.BacklogChange,
    item_id: i64,
) !void {
    const db = runner.backlog_db.?;
    const found = backlog_module.get(
        db,
        arena,
        runner.backlog_project(),
        item_id,
    ) catch |err| return runner.backlog_failed(arena, id, err);
    const item = found orelse return runner.backlog_refused(arena, id, .no_item, item_id);
    _ = try runner.publish(
        .@"x-ymir/backlog.changed",
        null,
        null,
        null,
        protocol.XBacklogChangedData{ .change = change, .id = item_id },
        null,
    );
    try runner.agent.notice(try backlog_module.notice_line(arena, change, item));
    try runner.reply(id, protocol.XBacklogItemResult{ .item = item });
}

// Requests

/// Serves one line from the host. Replies and events go to `out`.
pub fn handle_line(runner: *Runner, line: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const message = switch (try envelope.parse(line, arena)) {
        .failure => |failure| return runner.reply_error(failure.id, failure.rpc_error),
        .message => |message| message,
    };
    // Notifications get no reply; a reply answers the runner's own call.
    if (message.kind == .reply) {
        if (runner.is_ask_reply(message)) return runner.ask_reply(arena, message);
        if (runner.is_queue_card_reply(message)) return runner.queue_card_reply(arena, message);
        return runner.approval_reply(arena, message);
    }
    if (message.kind == .notification) {
        const note = std.meta.stringToEnum(HostNote, message.method) orelse return;
        return switch (note) {
            .@"host/subagent.updated" => runner.subagent_updated(arena, message),
        };
    }
    if (message.kind != .request) return;
    const index = methods.find(message.method) orelse {
        return runner.reply_error(message.id, envelope.method_not_found(message.method));
    };
    const method = methods.get(index);
    if (method.served != .runner or method.side != .client) {
        return runner.reply_unsupported(message.id, message.method, "not served by the runner");
    }
    const forwarded = codec.decode(Forwarded, arena, if (message.params.json.len == 0)
        "{}"
    else
        message.params.json, null) catch Forwarded{};
    const caller: Caller = .{
        .author = forwarded.author orelse LOCAL_AUTHOR,
        .named = forwarded.author != null,
        .level = forwarded.level,
    };
    return switch (index) {
        .@"vcs/status" => runner.vcs_status(arena, message),
        .@"vcs/diff" => runner.vcs_diff(arena, message),
        .@"session/read" => runner.session_read(arena, message),
        .@"session/items" => runner.session_items(arena, message),
        .@"session/export" => runner.session_export(arena, message, caller),
        .@"session/stats" => runner.session_stats(arena, message),
        .@"session/update" => runner.session_update(arena, message),
        .@"turn/start" => runner.turn_start(arena, message, caller),
        .@"turn/interrupt" => runner.turn_interrupt(arena, message, caller),
        .@"session/policy_log" => runner.policy_log(arena, message),
        .@"x-ymir/session/profile" => runner.session_profile(arena, message),
        .@"command/exec" => runner.command_exec(arena, message, caller),
        .@"command/interrupt" => runner.command_interrupt(arena, message),
        .@"context/compact" => runner.context_compact(arena, message),
        .@"skills/set" => runner.skills_set(arena, message),
        .@"queue/list" => runner.queue_list(arena, message),
        .@"queue/cancel" => runner.queue_cancel(arena, message, caller),
        .@"queue/update" => runner.queue_update(arena, message, caller),
        .@"queue/clear" => runner.queue_clear(arena, message),
        .@"request/respond" => runner.request_respond(arena, message, caller),
        .@"settings/read" => runner.settings_read(arena, message),
        .@"settings/write" => runner.settings_write(arena, message, caller),
        .@"settings/schema" => runner.settings_schema(arena, message),
        .@"x-ymir/settings/reload" => runner.settings_reload(arena, message),
        .@"x-ymir/plugin/inspect" => runner.plugin_inspect(arena, message),
        .@"x-ymir/plugin/reload" => runner.plugin_reload(arena, message),
        .@"x-ymir/plugin/command" => runner.plugin_command(arena, message, caller),
        .@"model/list" => runner.model_list(arena, message),
        .@"commands/list" => runner.commands_list(arena, message),
        .@"files/history" => runner.files_history(arena, message),
        .@"files/undo" => runner.files_undo(arena, message),
        .@"x-ymir/payload" => runner.payload(arena, message),
        .@"x-ymir/usage" => runner.provider_usage(arena, message),
        .@"x-ymir/usage.summary" => runner.usage_summary_rpc(arena, message, caller),
        .@"x-ymir/usage.price_override" => runner.usage_price_override(arena, message, caller),
        .@"x-ymir/usage.price_refresh" => runner.usage_price_refresh(arena, message, caller),
        .@"x-ymir/continuation" => runner.continuation_rpc(arena, message, caller),
        .@"x-ymir/backlog/list" => runner.backlog_list(arena, message),
        .@"x-ymir/backlog/answer" => runner.backlog_answer(arena, message),
        .@"x-ymir/backlog/set" => runner.backlog_set(arena, message),
        .@"x-ymir/backlog/clear" => runner.backlog_clear(arena, message),
        .@"x-ymir/files/find" => runner.files_find(arena, message),
        .@"fs/read" => runner.fs_read(arena, message),
        .@"x-ymir/fs/exists" => runner.fs_exists(arena, message),
        .@"x-ymir/symbols/find" => runner.symbols_find(arena, message),
        .@"x-ymir/grammars/status" => runner.grammars_status(arena, message),
        .@"x-ymir/grammars/install" => runner.grammars_install(arena, message),
        .@"x-ymir/providers/list" => runner.providers_list(arena, message),
        .@"x-ymir/providers/key" => runner.provider_key(arena, message),
        .@"x-ymir/providers/signin" => runner.provider_signin(arena, message),
        .@"x-ymir/providers/custom" => runner.provider_custom(arena, message),
        .@"x-ymir/providers/models" => runner.provider_models(arena, message),
        else => runner.reply_unsupported(
            message.id,
            message.method,
            "not served by the fake agent",
        ),
    };
}

/// The host's note of a subagent change: the `subagent.updated` event is stored and goes out
/// with its seq. A note that does not decode is dropped.
fn subagent_updated(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const Note = struct { data: protocol.SubagentUpdatedData };
    const note = codec.decode(Note, arena, message.params.json, null) catch return;
    _ = try runner.publish(.@"subagent.updated", null, null, null, note.data, null);
    if (runner.ymir_db == null) return;
    runner.subagent_stats_due = true;
    try runner.subagent_cost_poll();
}

fn reply(
    runner: *Runner,
    id: codec.Raw,
    // TODO: Result types vary by RPC; derive the type from the method tag.
    result: anytype,
) !void {
    try event.write_result(runner.out, id, result);
    try runner.out.writeByte('\n');
}

fn reply_error(runner: *Runner, id: codec.Raw, rpc_error: errors.RpcError) !void {
    try event.write_error(runner.out, id, rpc_error);
    try runner.out.writeByte('\n');
}

fn reply_kind(runner: *Runner, id: codec.Raw, kind: errors.ErrorKind, text: []const u8) !void {
    return runner.reply_error(id, errors.rpc_error(kind, text));
}

/// An `invalid_params` error of the member `path`.
fn reply_path(runner: *Runner, id: codec.Raw, path: []const u8, text: []const u8) !void {
    var rpc_error = errors.rpc_error(.invalid_params, text);
    rpc_error.data.?.path = path;
    return runner.reply_error(id, rpc_error);
}

fn reply_unsupported(runner: *Runner, id: codec.Raw, method: []const u8, text: []const u8) !void {
    var rpc_error = errors.rpc_error(.unsupported, text);
    rpc_error.data.?.capability = method;
    return runner.reply_error(id, rpc_error);
}

/// The params as a `T`, or null after an error reply (bad params, another session).
fn params_of(
    runner: *Runner,
    comptime T: type,
    arena: std.mem.Allocator,
    message: envelope.Message,
) !?T {
    const params = switch (try envelope.decode_params(T, message, arena)) {
        .failure => |rpc_error| {
            try runner.reply_error(message.id, rpc_error);
            return null;
        },
        .params => |params| params,
    };
    if (!std.mem.eql(u8, params.session, runner.session_id)) {
        try runner.reply_kind(message.id, .not_found, "not this runner's session");
        return null;
    }
    return params;
}

fn session_info(runner: *Runner, buffer: *[24]u8) protocol.Session {
    return .{
        .id = runner.session_id,
        .project = runner.root,
        .title = runner.writer.title,
        .created_at = session.rfc3339_ms(buffer, runner.writer.created_ms),
        .status = if (runner.busy()) .running else .idle,
        .settings_rev = runner.settings_rev,
        .last_seq = runner.writer.last_seq,
        .held = true,
        .held_outside = false,
        .lock = .held,
    };
}

/// The tokens and cost of the model calls since the running turn began.
fn turn_usage(runner: *Runner) protocol.Usage {
    const of = runner.agent.stats();
    const from = runner.turn_from;
    return .{
        .input = of.input - from.input,
        .output = of.output - from.output,
        .cache_read = of.cache_read - from.cache_read,
        .cache_write = of.cache_write - from.cache_write,
        .cost = of.cost - from.cost,
    };
}

/// The model calls the agent counted: with a reported cost, priced or unknown.
fn calls_of(of: agent_module.Stats) i64 {
    return of.reported + of.estimates + of.unknown;
}

/// The wire count of the agent's totals; the cost is null when no call has one.
fn count_of(of: agent_module.Stats) protocol.UsageCount {
    return .{
        .input = of.input,
        .output = of.output,
        .cache_read = of.cache_read,
        .cache_write = of.cache_write,
        .cost = if (of.reported + of.estimates > 0) of.cost else null,
        .calls = calls_of(of),
    };
}

fn stats(runner: *Runner) protocol.SessionStats {
    const of = runner.agent.stats();
    const saved = &runner.saved_usage;
    const input = of.input +| saved.input;
    const output = of.output +| saved.output;
    const cache_read = of.cache_read +| saved.cache_read;
    const cache_write = of.cache_write +| saved.cache_write;
    var out: protocol.SessionStats = .{
        .tokens = input +| output +| cache_read +| cache_write,
        // The reported cost only (src/agent_core/session.odin:294).
        .cost = of.cost + saved.cost.reported,
        // Saved answers restore totals, not a measurement of the current context.
        .context_tokens = of.context_tokens,
        .context_window = of.context_window,
        .input = input,
        .output = output,
        .cache_read = cache_read,
        .cache_write = cache_write,
    };
    if (of.model.len > 0 or saved.has_answers or calls_of(of) > 0)
        out.cost_accounting = accounting_read(.{
            .reported = of.cost + saved.cost.reported,
            .estimated = of.estimated + saved.cost.estimated,
            .known = of.reported +| saved.cost.known,
            .estimates = of.estimates +| saved.cost.estimates,
            .unknown = of.unknown +| saved.cost.unknown,
            .input_usd = 0,
            .output_usd = 0,
            .cache_read_usd = 0,
            .cache_write_usd = 0,
        });
    out.tree_cost = runner.tree_cost(of, out.cost_accounting);
    return out;
}

fn finite_non_negative(value: f64) f64 {
    return if (std.math.isFinite(value) and value > 0) value else 0;
}

fn tree_cost(
    runner: *Runner,
    of: agent_module.Stats,
    accounting: ?protocol.CostAccounting,
) ?protocol.TreeCost {
    const saved = &runner.saved_usage;
    const local_main = if (accounting) |acc|
        finite_non_negative(acc.reported + acc.estimated)
    else
        0;
    const raw_local_unknown = of.unknown +| saved.cost.unknown;

    if (!runner.subagent and runner.oracle_source.len == 0) {
        if (runner.ymir_db) |db| {
            if (runner.tree_cost_reader.read(db)) |ledger| {
                if (ledger.priced_calls > 0 or ledger.unknown_calls > 0) {
                    const main_usd = @max(finite_non_negative(ledger.main_usd), local_main);
                    const subagents_usd = finite_non_negative(ledger.subagents_usd);
                    const ledger_unknown: i64 = @intCast(@min(
                        ledger.unknown_calls,
                        @as(u64, std.math.maxInt(i64)),
                    ));
                    return .{
                        .main = main_usd,
                        .subagents = subagents_usd,
                        .total = main_usd + subagents_usd,
                        .unknown = @max(ledger_unknown, raw_local_unknown),
                    };
                }
            } else |err| {
                std.log.warn("runner: the tree cost did not read: {t}", .{err});
            }
        }
    }

    const acc = accounting orelse return null;
    return .{
        .main = local_main,
        .subagents = 0,
        .total = local_main,
        .unknown = acc.unknown,
    };
}

/// The accounting as the session reports it: no counted call, a negative count, or a negative
/// or non-finite amount reads as one call of unknown cost and nothing else.
fn accounting_read(of: protocol.CostAccounting) protocol.CostAccounting {
    const counts_valid = of.known >= 0 and of.estimates >= 0 and of.unknown >= 0 and
        of.known +| of.estimates +| of.unknown > 0;
    const amounts_valid = of.reported >= 0 and std.math.isFinite(of.reported) and
        of.estimated >= 0 and std.math.isFinite(of.estimated);
    if (counts_valid and amounts_valid) return of;
    return .{
        .reported = 0,
        .estimated = 0,
        .known = 0,
        .estimates = 0,
        .unknown = 1,
        .input_usd = 0,
        .output_usd = 0,
        .cache_read_usd = 0,
        .cache_write_usd = 0,
    };
}

/// The `model` and `x-ymir/state` settings of an agent with a model: JSON values. Not
/// `usable`: the agent cannot run the model (no key), and the state's model says so.
fn model_settings(
    runner: *const Runner,
    arena: std.mem.Allocator,
    of: agent_module.Stats,
    usable: bool,
) !struct { model: []const u8, state: []const u8 } {
    var model: std.Io.Writer.Allocating = .init(arena);
    const full = try arena.print("{s}/{s}", .{ of.provider, of.model });
    try codec.write_string(&model.writer, full);
    var state: std.Io.Writer.Allocating = .init(arena);
    const w = &state.writer;
    try w.writeAll("{\"continuation\":{\"accepted\":true,\"cause\":\"None\",\"first\":0,\"genera" ++
        "tion\":1,\"last\":0,\"plan\":0,\"remaining\":0,\"state\":\"Disabled\",\"text\":\"Contin" ++
        "uation: Disabled, cause None, plan 0, steps 0\u{2013}0, remaining 0, generation 1\"}");
    try w.print(",\"display_description\":\"\",\"display_title\":\"\",\"isStreaming\":{},\"model" ++
        "\":{{\"contextWindow\":{d},\"id\":", .{ of.streaming, of.context_window });
    try codec.write_string(w, of.model);
    try w.writeAll(",\"name\":");
    try codec.write_string(w, of.model);
    try w.writeAll(",\"provider\":");
    try codec.write_string(w, of.provider);
    if (!usable) try w.writeAll(",\"x-ymir/usable\":false");
    try w.writeAll("},\"oracleImport\":");
    if (runner.oracle_import.len > 0)
        try w.writeAll(runner.oracle_import)
    else
        try codec.encode(w, oracle_seed.Import{});
    try w.writeAll(",\"sessionFile\":");
    try codec.write_string(w, runner.session_id);
    try w.writeAll(",\"sessionId\":");
    try codec.write_string(w, runner.session_id);
    const thinking = layers.thinking_in_force(&runner.settings.stack, runner.run_thinking);
    try w.print(
        ",\"thinkingLevel\":\"{t}\",\"thinkingSource\":\"{t}\"," ++
            "\"workspaceTrust\":{{\"root\":\"\",\"trusted\":true}}}}",
        .{ thinking.level, thinking.source },
    );
    return .{ .model = model.written(), .state = state.written() };
}

/// The model that `session/read` shows: the one the agent runs; with none yet, the one it is
/// set to run (before Claude's first init line, or a model with no key); in a claude-code
/// session with neither, Claude's own default. Empty model: none.
fn shown_model(
    runner: *Runner,
    arena: std.mem.Allocator,
) !struct { stats: agent_module.Stats, usable: bool } {
    var of = runner.agent.stats();
    if (of.model.len > 0) return .{ .stats = of, .usable = true };
    const chosen = try runner.agent.selected(arena);
    if (chosen.len == 0 and runner.backend == .@"claude-code") {
        // Claude runs its own default when it is given no model.
        of.provider = claude_module.PROVIDER;
        of.model = claude_module.DEFAULT_MODEL;
        return .{ .stats = of, .usable = true };
    }
    const slash = std.mem.findScalar(u8, chosen, '/') orelse
        return .{ .stats = of, .usable = true };
    if (slash == 0 or slash + 1 == chosen.len) return .{ .stats = of, .usable = true };
    of.provider = chosen[0..slash];
    of.model = chosen[slash + 1 ..];
    return .{ .stats = of, .usable = try runner.agent.usable(arena, chosen) };
}

fn session_read(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    var time_buffer: [24]u8 = undefined;
    var settings: [2]protocol.SettingValue = undefined;
    var setting_count: usize = 0;
    try runner.select_idle(arena);
    const shown = try runner.shown_model(arena);
    if (shown.stats.model.len > 0) {
        const values = try runner.model_settings(arena, shown.stats, shown.usable);
        settings[0] = .{ .key = "model", .value = .{ .json = values.model }, .scope = .session };
        settings[1] = .{
            .key = "x-ymir/state",
            .value = .{ .json = values.state },
            .scope = .session,
        };
        setting_count = 2;
    }
    try runner.reply(message.id, protocol.SessionReadResult{
        .session = runner.session_info(&time_buffer),
        .settings = settings[0..setting_count],
        .stats = runner.stats(),
    });
}

/// `session/items` as it goes out: each item is its stored object.
const ItemsReply = struct {
    items: []const codec.Raw = &.{},
    next: ?[]const u8 = null,
    pub const omit_empty = .{"items"};
};

/// `session/items`: the page of items before `before` (a snapshot's `history_cursor` or a
/// page's `next`), so that a client that loaded a cut snapshot reads older items on demand.
fn session_items(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.ItemsParams, arena, message) orelse return;
    var before: ?i64 = null;
    if (params.before) |text| {
        const seq = std.fmt.parseInt(i64, text, 10) catch 0;
        if (seq <= 0) {
            const why = "before: a history_cursor or next value";
            return runner.reply_path(message.id, "before", why);
        }
        before = seq;
    }
    const asked = params.limit orelse session.SNAPSHOT_ITEMS;
    if (asked < 1 or asked > session.SNAPSHOT_ITEMS) {
        return runner.reply_path(message.id, "limit", "limit: 1 to 200");
    }
    const page = (session.read_items(
        arena,
        runner.writer.db,
        before,
        @intCast(asked),
        params.kinds,
        runner.highlighter,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return runner.reply_kind(message.id, .internal, "the session items did not read"),
    }) orelse return runner.reply_kind(
        message.id,
        .internal,
        "an item does not fit in one message",
    );
    const items = try arena.alloc(codec.Raw, page.items.len);
    for (page.items, items) |data, *out| out.* = .{ .json = data };
    const next: ?[]const u8 = if (page.next > 0) try arena.print("{d}", .{page.next}) else null;
    try runner.reply(message.id, ItemsReply{ .items = items, .next = next });
}

/// What the last request sent, by segment (the app's Payload list).
fn payload(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.XParams, arena, message) orelse return;
    try runner.reply(
        message.id,
        protocol.XResult{ .value = .{ .json = try runner.agent.payload(arena) } },
    );
}

const UsageParams = struct {
    session: []const u8,
    author: ?protocol.Author = null,
};

const ProviderUsageReply = struct {
    version: u32 = UsageSnapshot.VERSION,
    state: UsageCache.State,
    provider: ?[]const u8 = null,
    updated_at_ms: ?i64 = null,
    windows: ?[]const UsageSnapshot.WireRow = null,
    /// "HTTP <status>" of the last failed read, as the reference's usage line
    /// (src/gui/app_usage.odin:247); absent when no status came.
    @"error": ?[]const u8 = null,
    /// Why the last read failed; absent after a good read.
    failure: ?UsageCache.Failure = null,
    /// The hold's time left before the next read; absent when none is held.
    retry_in_ms: ?u32 = null,
};

fn provider_usage(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
) (std.mem.Allocator.Error || codec.EncodeError)!void {
    // The host replaces `author` with its authenticated value. Direct runners trust their pipe.
    const params = try runner.params_of(UsageParams, arena, message) orelse return;
    if (params.author) |author| {
        if (!std.mem.eql(u8, author.via, "local"))
            return runner.reply_kind(message.id, .forbidden, "account usage is local only");
    }
    const reader = runner.usage_reader orelse
        return runner.reply_unsupported(message.id, message.method, "no account usage reader");
    // Reading usage must not select a model or load a provider's model catalog.
    const idle_model = if (runner.busy()) "" else try runner.model_in_force(arena);
    const model = if (idle_model.len == 0) try runner.agent.selected(arena) else idle_model;
    const prefix = model[0..@min(model.len, UsageCache.PROVIDER_BYTES_MAX + 1)];
    const provider = if (std.mem.findScalar(u8, prefix, '/')) |slash| blk: {
        if (slash + 1 == model.len) break :blk "";
        break :blk model[0..slash];
    } else if (model.len == 0 and runner.backend == .@"claude-code")
        // As in shown_model: with no model yet Claude runs its default on Claude Code's login.
        claude_module.PROVIDER
    else
        "";
    const view = runner.usage_cache.pull(reader, .{
        .project_root = runner.root,
        .session = runner.session_id,
        .provider = provider,
    }, runner.clock, arena);
    var value: ProviderUsageReply = .{
        .state = view.state,
        .provider = if (view.authorized or view.failure != .none) provider else null,
        .failure = if (view.failure == .none) null else view.failure,
        .retry_in_ms = if (view.retry_in_ms == 0) null else view.retry_in_ms,
    };
    if (view.status != 0) value.@"error" = try arena.print("HTTP {d}", .{view.status});
    var rows: [UsageSnapshot.ROWS_MAX]UsageSnapshot.WireRow = undefined;
    if (view.snapshot) |*snapshot| {
        value.updated_at_ms = snapshot.updated_at_ms;
        value.windows = snapshot.wire_rows(&rows);
    }
    try runner.reply(message.id, .{ .value = value });
}

fn current_selected_provider(
    runner: *Runner,
    arena: std.mem.Allocator,
) std.mem.Allocator.Error![]const u8 {
    const idle_model = if (runner.busy()) "" else try runner.model_in_force(arena);
    const model = if (idle_model.len == 0) try runner.agent.selected(arena) else idle_model;
    const prefix = model[0..@min(model.len, UsageCache.PROVIDER_BYTES_MAX + 1)];
    if (std.mem.findScalar(u8, prefix, '/')) |slash| {
        if (slash + 1 == model.len) return "";
        return model[0..slash];
    }
    return "";
}

fn summary_limit_cache(runner: *Runner, provider: []const u8) ?*UsageCache {
    if (provider.len == 0 or provider.len > UsageCache.PROVIDER_BYTES_MAX) return null;
    for (&runner.summary_limit_caches) |*slot| {
        if (slot.provider_len > 0 and std.mem.eql(u8, slot.provider(), provider)) {
            return &slot.cache;
        }
    }
    for (&runner.summary_limit_caches) |*slot| {
        if (slot.provider_len == 0) {
            @memcpy(slot.provider_buf[0..provider.len], provider);
            slot.provider_len = @intCast(provider.len);
            slot.cache = .empty;
            return &slot.cache;
        }
    }
    return null;
}

fn convert_token_totals(totals: usage_summary.TokenTotals) protocol.XUsageTokenTotals {
    return .{
        .input_tokens = totals.input_tokens,
        .cache_read_tokens = totals.cache_read_tokens,
        .cache_write_tokens = totals.cache_write_tokens,
        .cache_write_1h_tokens = totals.cache_write_1h_tokens,
        .output_tokens = totals.output_tokens,
        .reasoning_tokens = totals.reasoning_tokens,
        .total_tokens = totals.total_tokens,
        .model_calls = totals.model_calls,
        .records = totals.records,
        .unpriced_records = totals.unpriced_records,
        .unpriced_tokens = totals.unpriced_tokens,
        .sessions_count = totals.sessions_count,
        .projects_count = totals.projects_count,
    };
}

fn convert_cost_totals(cost: usage_summary.CostTotals) protocol.XUsageCostTotals {
    return .{
        .total = cost.total,
        .input = cost.input,
        .cache_read = cost.cache_read,
        .cache_write = cost.cache_write,
        .output = cost.output,
        .other = cost.other,
        .cache_savings = cost.cache_savings,
        .speed_premium = cost.speed_premium,
        .provider_reported_usd = cost.provider_reported_usd,
        .estimated_usd = cost.estimated_usd,
        .summary_cost_usd = cost.summary_cost_usd,
    };
}

fn pull_provider_limit(
    runner: *Runner,
    arena: std.mem.Allocator,
    reader: UsageCache.Reader,
    provider: []const u8,
    selected_provider: []const u8,
) std.mem.Allocator.Error!?protocol.XUsageLimit {
    if (provider.len == 0 or provider.len > UsageCache.PROVIDER_BYTES_MAX) return null;
    const scope: UsageCache.Scope = .{
        .project_root = runner.root,
        .session = runner.session_id,
        .provider = provider,
    };
    const resolved = reader.vtable.resolve(reader.context, scope);
    if (resolved == null) {
        const reason = if (reader.vtable.reason) |reason_fn|
            reason_fn(reader.context, scope)
        else
            .none;
        if (reason == .none) return null;
        return .{
            .provider = try arena.dupe(u8, provider),
            .state = @tagName(UsageCache.State.unavailable),
            .failure = @tagName(reason),
        };
    }
    const cache: *UsageCache = if (std.mem.eql(u8, provider, selected_provider))
        &runner.usage_cache
    else
        runner.summary_limit_cache(provider) orelse return null;
    const view = cache.pull(reader, scope, runner.clock, arena);
    var windows_out: []const protocol.XUsageLimitWindow = &.{};
    var updated_at_ms: ?i64 = null;
    if (view.snapshot) |*snapshot| {
        updated_at_ms = snapshot.updated_at_ms;
        var wire_buf: [UsageSnapshot.ROWS_MAX]UsageSnapshot.WireRow = undefined;
        const wire_rows = snapshot.wire_rows(&wire_buf);
        const converted = try arena.alloc(protocol.XUsageLimitWindow, wire_rows.len);
        for (wire_rows, converted) |row, *out| {
            out.* = .{
                .kind = @tagName(row.kind),
                .label = try arena.dupe(u8, row.label),
                .used_fraction = row.used_fraction,
                .resets_at_ms = row.resets_at_ms,
                .period_ms = row.period_ms,
                .amount = row.amount,
                .unit = if (row.unit) |u| try arena.dupe(u8, u) else null,
            };
        }
        windows_out = converted;
    }
    const err_text: ?[]const u8 = if (view.status != 0)
        try arena.print("HTTP {d}", .{view.status})
    else
        null;
    return .{
        .provider = try arena.dupe(u8, provider),
        .state = @tagName(view.state),
        .updated_at_ms = updated_at_ms,
        .windows = windows_out,
        .@"error" = err_text,
        .failure = if (view.failure == .none) null else @tagName(view.failure),
        .retry_in_ms = if (view.retry_in_ms == 0) null else view.retry_in_ms,
    };
}

fn collect_summary_limits(
    runner: *Runner,
    arena: std.mem.Allocator,
    caller: Caller,
    provider_filter: ?[]const u8,
    summary_providers: []const []const u8,
) std.mem.Allocator.Error![]const protocol.XUsageLimit {
    if (!caller.local()) return &.{};
    const reader = runner.usage_reader orelse return &.{};
    const selected = try runner.current_selected_provider(arena);
    var candidates: std.ArrayList([]const u8) = .empty;
    if (provider_filter) |prov| {
        if (prov.len > 0) try candidates.append(arena, prov);
    } else {
        if (selected.len > 0) try candidates.append(arena, selected);
        for (summary_providers) |prov| {
            if (prov.len == 0) continue;
            var seen = false;
            for (candidates.items) |existing| {
                if (std.mem.eql(u8, existing, prov)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try candidates.append(arena, prov);
        }
    }
    var limits: std.ArrayList(protocol.XUsageLimit) = .empty;
    for (candidates.items) |prov| {
        if (try runner.pull_provider_limit(arena, reader, prov, selected)) |limit| {
            try limits.append(arena, limit);
        }
    }
    return limits.items;
}

fn usage_summary_rpc(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) (std.mem.Allocator.Error || codec.EncodeError)!void {
    const params = try runner.params_of(protocol.XUsageSummaryParams, arena, message) orelse return;
    if (params.tz_offset_min < -840 or params.tz_offset_min > 840) {
        return runner.reply_path(
            message.id,
            "tz_offset_min",
            "tz_offset_min must be between -840 and 840",
        );
    }
    const default_project = if (runner.project_id.len > 0) runner.project_id else runner.root;
    if (!caller.local()) {
        switch (params.scope) {
            .global => return runner.reply_kind(
                message.id,
                .forbidden,
                "global usage summary is local only",
            ),
            .project => if (params.project_id) |pid| {
                if (pid.len > 0 and !std.mem.eql(u8, pid, default_project)) {
                    return runner.reply_kind(
                        message.id,
                        .forbidden,
                        "cross-project usage summary is local only",
                    );
                }
            },
            .session => if (params.session_id) |sid| {
                if (sid.len > 0 and !std.mem.eql(u8, sid, runner.session_id)) {
                    return runner.reply_kind(
                        message.id,
                        .forbidden,
                        "cross-session usage summary is local only",
                    );
                }
            },
        }
    }
    const db = runner.ymir_db orelse return runner.reply_unsupported(
        message.id,
        message.method,
        "ymir.db is not available",
    );
    const scope: usage_summary.Scope = switch (params.scope) {
        .global => .global,
        .project => .{ .project = if (params.project_id) |pid|
            (if (pid.len > 0) pid else default_project)
        else
            default_project },
        .session => .{ .session = .{
            .session_id = if (params.session_id) |sid|
                (if (sid.len > 0) sid else runner.session_id)
            else
                runner.session_id,
            .include_subagents = params.include_subagents,
        } },
    };
    const window: usage_summary.Window = switch (params.window) {
        .@"24h" => .h24,
        .@"7d" => .d7,
        .@"30d" => .d30,
        .@"90d" => .d90,
        .all => .all,
    };
    const group_by: usage_summary.GroupBy = switch (params.group_by) {
        .model => .model,
        .day => .day,
        .hour => .hour,
        .project => .project,
        .session => .session,
        .provider => .provider,
    };
    const provider_filter: ?[]const u8 = if (params.provider) |p|
        (if (p.len > 0) p else null)
    else
        null;
    const model_filter: ?[]const u8 = if (params.model) |m|
        (if (m.len > 0) m else null)
    else
        null;
    const job: RpcJobs.UsageSummaryJob = .{
        .id = message.id.json,
        .caller = caller,
        .scope = scope,
        .window = window,
        .group_by = group_by,
        .provider_filter = provider_filter,
        .model_filter = model_filter,
        .include_summaries = params.include_summaries,
        .tz_offset_min = params.tz_offset_min,
        .now_ms = runner.clock.wall_ms(),
    };
    if (runner.rpc_wake.function != null) {
        const jobs = try runner.rpc_jobs_of();
        jobs.start(.{ .usage_summary = job }, runner.rpc_wake) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Busy => return runner.reply_find_overloaded(
                message.id,
                "Too many read-only queries run: ask again.",
            ),
        };
        return;
    }
    const outcome = compute_usage_summary(db, runner.pricer, null, arena, job);
    try runner.reply_usage_summary(arena, message.id, caller, provider_filter, outcome);
}

fn compute_usage_summary(
    db: sqlite.Db,
    pricer: prices.Pricer,
    cancel: ?*const std.atomic.Value(bool),
    arena: std.mem.Allocator,
    job: RpcJobs.UsageSummaryJob,
) RpcJobs.UsageSummaryOutcome {
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const summary = usage_summary.summarize(db, arena, pricer, .{
        .scope = job.scope,
        .window = job.window,
        .now_ms = job.now_ms,
        .provider = job.provider_filter,
        .model = job.model_filter,
        .group_by = job.group_by,
        .include_summaries = job.include_summaries,
        .tz_offset_min = job.tz_offset_min,
    }) catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        else => return .failed,
    };
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;

    const daily = arena.alloc(protocol.XUsageDailyPoint, summary.daily.len) catch
        return .out_of_memory;
    for (summary.daily, daily) |point, *out| {
        out.* = .{
            .day_ymd = arena.dupe(u8, &point.day_ymd) catch return .out_of_memory,
            .provider = point.provider,
            .total_tokens = point.total_tokens,
            .cost_usd = point.cost_usd,
            .cache_savings_usd = point.cache_savings_usd,
            .records = point.records,
        };
    }
    const hourly = arena.alloc(protocol.XUsageHourlyPoint, summary.hourly.len) catch
        return .out_of_memory;
    for (summary.hourly, hourly) |point, *out| {
        out.* = .{
            .hour_iso = arena.dupe(u8, &point.hour_iso) catch return .out_of_memory,
            .provider = point.provider,
            .total_tokens = point.total_tokens,
            .cost_usd = point.cost_usd,
            .cache_savings_usd = point.cache_savings_usd,
            .records = point.records,
        };
    }
    const rows = arena.alloc(protocol.XUsageBreakdownRow, summary.rows.len) catch
        return .out_of_memory;
    for (summary.rows, rows) |row, *out| {
        out.* = .{
            .key = row.key,
            .label = row.label,
            .provider = row.provider,
            .totals = convert_token_totals(row.totals),
            .cost = convert_cost_totals(row.cost),
            .records = row.records,
            .sessions_count = row.sessions_count,
        };
    }
    return .{ .ok = .{
        .totals = convert_token_totals(summary.totals),
        .cost = convert_cost_totals(summary.cost),
        .resolution = switch (summary.resolution) {
            .day => .day,
            .hour => .hour,
        },
        .daily = daily,
        .hourly = hourly,
        .rows = rows,
        .providers = summary.providers,
        .unlisted_models = summary.unlisted_models,
    } };
}

fn reply_usage_summary(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    caller: Caller,
    provider_filter: ?[]const u8,
    outcome: RpcJobs.UsageSummaryOutcome,
) (std.mem.Allocator.Error || codec.EncodeError)!void {
    switch (outcome) {
        .canceled => return,
        .out_of_memory => return runner.reply_kind(
            id,
            .internal,
            "usage summary ran out of memory",
        ),
        .failed => return runner.reply_kind(id, .internal, "usage summary query failed"),
        .ok => |data| {
            const limits = try runner.collect_summary_limits(
                arena,
                caller,
                provider_filter,
                data.providers,
            );
            try runner.reply(id, protocol.XUsageSummaryResult{
                .totals = data.totals,
                .cost = data.cost,
                .resolution = data.resolution,
                .daily = data.daily,
                .hourly = data.hourly,
                .rows = data.rows,
                .providers = data.providers,
                .unlisted_models = data.unlisted_models,
                .limits = limits,
            });
        },
    }
}

fn rate_value_valid(value: f64) bool {
    return std.math.isFinite(value) and value >= 0.0 and value <= prices.MAX_RATE_PER_MILLION;
}

fn list_manual_price_rows(
    db: sqlite.Db,
    arena: std.mem.Allocator,
) prices.Error![]const protocol.XPriceOverrideRow {
    const manual_rows = try prices.list_manual(db, arena);
    const out = try arena.alloc(protocol.XPriceOverrideRow, manual_rows.len);
    for (manual_rows, out) |row, *dst| {
        dst.* = .{
            .provider = row.provider,
            .model = row.model,
            .currency = @tagName(row.currency),
            .unit = @tagName(row.unit),
            .fetched_at = row.fetched_at,
            .snapshot = .{ .json = row.snapshot },
        };
    }
    return out;
}

fn encode_manual_rate_snapshot(
    arena: std.mem.Allocator,
    input: f64,
    output: f64,
    cache_read: ?f64,
    cache_write: ?f64,
    cache_write_1h: ?f64,
) (std.mem.Allocator.Error || codec.EncodeError)![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"rates\":{\"input\":");
    try codec.write_float(w, input);
    try w.writeAll(",\"output\":");
    try codec.write_float(w, output);
    if (cache_read) |v| {
        try w.writeAll(",\"cache_read\":");
        try codec.write_float(w, v);
    }
    if (cache_write) |v| {
        try w.writeAll(",\"cache_write\":");
        try codec.write_float(w, v);
    }
    if (cache_write_1h) |v| {
        try w.writeAll(",\"cache_write_1h\":");
        try codec.write_float(w, v);
    }
    try w.writeAll("}}");
    return out.written();
}

fn usage_price_override(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) (std.mem.Allocator.Error || codec.EncodeError)!void {
    const params = try runner.params_of(
        protocol.XUsagePriceOverrideParams,
        arena,
        message,
    ) orelse return;
    if (!caller.drives()) {
        return runner.reply_kind(message.id, .forbidden, "price overrides require drive access");
    }
    const db = runner.ymir_db orelse return runner.reply_unsupported(
        message.id,
        message.method,
        "ymir.db is not available",
    );
    switch (params.action) {
        .list => {
            const rows = list_manual_price_rows(db, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return runner.reply_kind(
                    message.id,
                    .internal,
                    "failed to list manual price overrides",
                ),
            };
            try runner.reply(message.id, protocol.XUsagePriceOverrideResult{
                .action = .list,
                .overrides = rows,
            });
        },
        .set => {
            const provider = std.mem.trim(u8, params.provider orelse "", " \t\r\n");
            if (provider.len == 0) {
                return runner.reply_path(message.id, "provider", "provider is required");
            }
            const model = std.mem.trim(u8, params.model orelse "", " \t\r\n");
            if (model.len == 0) {
                return runner.reply_path(message.id, "model", "model is required");
            }
            const input = params.input orelse {
                return runner.reply_path(message.id, "input", "input rate is required");
            };
            if (!rate_value_valid(input)) {
                return runner.reply_path(message.id, "input", "input rate is out of range");
            }
            const output = params.output orelse {
                return runner.reply_path(message.id, "output", "output rate is required");
            };
            if (!rate_value_valid(output)) {
                return runner.reply_path(message.id, "output", "output rate is out of range");
            }
            if (params.cache_read) |v| if (!rate_value_valid(v)) {
                return runner.reply_path(
                    message.id,
                    "cache_read",
                    "cache_read rate is out of range",
                );
            };
            if (params.cache_write) |v| if (!rate_value_valid(v)) {
                return runner.reply_path(
                    message.id,
                    "cache_write",
                    "cache_write rate is out of range",
                );
            };
            if (params.cache_write_1h) |v| if (!rate_value_valid(v)) {
                return runner.reply_path(
                    message.id,
                    "cache_write_1h",
                    "cache_write_1h rate is out of range",
                );
            };
            const snapshot = try encode_manual_rate_snapshot(
                arena,
                input,
                output,
                params.cache_read,
                params.cache_write,
                params.cache_write_1h,
            );
            prices.put_manual(db, arena, .{
                .provider = provider,
                .model = model,
                .kind = .manual,
                .source_url = "",
                .fetched_at = runner.clock.wall_ms(),
                .snapshot = snapshot,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadValue => return runner.reply_kind(
                    message.id,
                    .invalid_params,
                    "invalid manual price override",
                ),
                else => return runner.reply_kind(
                    message.id,
                    .internal,
                    "failed to save manual price override",
                ),
            };
            const rows = list_manual_price_rows(db, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => &.{},
            };
            try runner.reply(message.id, protocol.XUsagePriceOverrideResult{
                .action = .set,
                .overrides = rows,
            });
        },
        .delete => {
            const provider = std.mem.trim(u8, params.provider orelse "", " \t\r\n");
            if (provider.len == 0) {
                return runner.reply_path(message.id, "provider", "provider is required");
            }
            const model = std.mem.trim(u8, params.model orelse "", " \t\r\n");
            if (model.len == 0) {
                return runner.reply_path(message.id, "model", "model is required");
            }
            const deleted = prices.delete_manual(db, provider, model) catch {
                return runner.reply_kind(
                    message.id,
                    .internal,
                    "failed to delete manual price override",
                );
            };
            try runner.reply(message.id, protocol.XUsagePriceOverrideResult{
                .action = .delete,
                .deleted = deleted,
            });
        },
    }
}

fn usage_price_refresh(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) (std.mem.Allocator.Error || codec.EncodeError)!void {
    const params = try runner.params_of(
        protocol.XUsagePriceRefreshParams,
        arena,
        message,
    ) orelse return;
    if (!caller.drives()) {
        return runner.reply_kind(message.id, .forbidden, "price refresh requires drive access");
    }
    const db = runner.ymir_db orelse return runner.reply_unsupported(
        message.id,
        message.method,
        "ymir.db is not available",
    );
    const now_ms = runner.clock.wall_ms();
    if (!params.force) {
        const need_primary = prices.needs_refresh(db, prices.SOURCE_URL, now_ms) catch {
            return runner.reply_kind(message.id, .internal, "failed to check price cache age");
        };
        const need_secondary = prices.needs_refresh(
            db,
            prices.SECONDARY_SOURCE_URL,
            now_ms,
        ) catch {
            return runner.reply_kind(message.id, .internal, "failed to check price cache age");
        };
        if (!need_primary and !need_secondary) {
            return runner.reply(message.id, protocol.XUsagePriceRefreshResult{
                .skipped = true,
                .any_ok = true,
            });
        }
    }
    var http_client: std.http.Client = .{ .allocator = runner.gpa, .io = runner.io };
    defer http_client.deinit();
    var http_source: prices.HttpSource = .{ .client = &http_client };
    const source = runner.price_source orelse http_source.source();
    const report = prices.refresh_all(db, arena, source, now_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return runner.reply_kind(message.id, .internal, "price refresh failed"),
    };
    try runner.reply(message.id, protocol.XUsagePriceRefreshResult{
        .skipped = false,
        .any_ok = report.any_ok(),
        .primary = .{
            .source_url = report.primary.source_url,
            .rows_written = report.primary.rows_written,
            .failure = report.primary.failure,
        },
        .secondary = .{
            .source_url = report.secondary.source_url,
            .rows_written = report.secondary.rows_written,
            .failure = report.secondary.failure,
        },
    });
}

/// `x-ymir/session/profile`: the timeline of the session and the runs under it.
fn session_profile(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XSessionProfileParams, arena, message) orelse
        return;
    const profile = try session_profile_module.read(
        arena,
        runner.project_db,
        runner.writer.db,
        runner.root,
        params.session,
    );
    try runner.reply(message.id, profile);
}

/// `session/policy_log`: the audit rows of the session, newest first.
fn policy_log(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.PolicyLogParams, arena, message) orelse return;
    const asked = params.limit orelse 0;
    const limit: u32 = @intCast(std.math.clamp(asked, 0, audit.READ_LIMIT_MAX));
    const rows = try audit.read_log(arena, runner.writer.db, limit);
    const events = try arena.alloc(protocol.PolicyEvent, rows.len);
    for (rows, events) |row, *out| out.* = .{
        .id = row.id,
        .at = row.at,
        .run = row.run,
        .call_id = row.call_id,
        .tool = row.tool,
        .action = row.action,
        .decision = @tagName(row.decision),
        .rule = row.rule,
        .layer = row.layer,
        .answer = row.answer,
        .answered_by = row.answered_by,
        .answered_at = row.answered_at,
        .note = row.note,
    };
    try runner.reply(message.id, protocol.PolicyLogResult{ .events = events });
}

fn session_stats(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    // A stats poll and the agent's wake can reach the same loop pass. Send the ready
    // turn events first. Some one-shot clients stop reading a batch at the reply.
    if (runner.busy()) runner.agent_woke();
    const turn = runner.turns;
    for (0..STATS_STEPS_MAX) |_| {
        if (!runner.busy() or runner.turns != turn or !runner.wants_step()) break;
        runner.step() catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return err,
            // The runner reports the failure on the event stream.
            else => break,
        };
    }
    try runner.reply(message.id, runner.stats());
}

fn context_compact(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.CompactParams, arena, message) orelse return;
    const instructions = std.mem.trim(u8, params.instructions orelse "", " \t\r\n");
    const compacted = runner.agent.compact_with(arena, instructions) catch |err| switch (err) {
        error.OutOfMemory => return runner.reply_kind(message.id, .internal, "out of memory"),
    };
    switch (compacted) {
        .none => {},
        .changed => |compaction| try runner.publish_compaction(compaction),
        .failed => |reason| return runner.reply_kind(message.id, .internal, reason),
    }
    try runner.reply(message.id, protocol.ItemResult{ .item = "", .seq = runner.last_seq() });
}

/// `/compact` (the app's Compress): the fold of `context/compact`, now when idle, else before
/// the next request; no turn and no user item.
fn compact_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    instructions: []const u8,
) !void {
    const compacted = runner.agent.compact_with(arena, instructions) catch |err| switch (err) {
        error.OutOfMemory => return runner.reply_kind(message.id, .internal, "out of memory"),
    };
    switch (compacted) {
        .none => {},
        .changed => |compaction| try runner.publish_compaction(compaction),
        .failed => |reason| return runner.reply_kind(message.id, .internal, reason),
    }
    return runner.reply(message.id, protocol.TurnStartResult{
        .item = "",
        .queued = false,
        .seq = runner.writer.last_seq,
    });
}

/// The rename is the runner's own event: its author is `LOCAL_AUTHOR`, whoever asked.
fn session_update(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.SessionUpdateParams, arena, message) orelse return;
    var seq = runner.writer.last_seq;
    if (params.title) |title| {
        var statement = try runner.writer.db.prepare("UPDATE meta SET title = ? WHERE k = 0");
        defer statement.finalize();
        try statement.bind_text(1, title);
        _ = try statement.step();
        const copy = try runner.gpa.dupe(u8, title);
        runner.gpa.free(runner.writer.title);
        runner.writer.title = copy;
        seq = try runner.publish(
            .@"session.updated",
            null,
            null,
            LOCAL_AUTHOR,
            protocol.SessionUpdatedData{ .title = title },
            null,
        );
    }
    var time_buffer: [24]u8 = undefined;
    try runner.reply(
        message.id,
        protocol.SessionUpdateResult{ .session = runner.session_info(&time_buffer), .seq = seq },
    );
}

/// Valid UTF-8 with no C0 or C1 control character and no DEL.
fn plain_text(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var points = view.iterator();
    while (points.nextCodepoint()) |point| switch (point) {
        0...0x1f, 0x7f...0x9f => return false,
        else => {},
    };
    return true;
}

fn input_problem(arena: std.mem.Allocator, input: protocol.Input) !?[]const u8 {
    if (input.images.len == 0) return if (input.text.len == 0) "input.text: empty" else null;
    if (input.images.len > protocol.INPUT_IMAGES_MAX) return "input.images: at most 8 images";
    const decoder = &std.base64.standard.Decoder;
    var left: usize = protocol.INPUT_IMAGE_BYTES_MAX;
    for (input.images) |image| {
        const Mime = enum { @"image/png", @"image/jpeg", @"image/gif", @"image/webp" };
        if (std.meta.stringToEnum(Mime, image.mime_type) == null)
            return "input.images: expected PNG, JPEG, GIF or WebP";
        const size = decoder.calcSizeForSlice(image.base64) catch
            return "input.images: invalid base64";
        if (size == 0) return "input.images: empty image";
        if (size > left) return "input.images: more than 2 MiB of image data";
        left -= size;
        if (image.name.len > protocol.INPUT_IMAGE_NAME_BYTES_MAX)
            return "input.images: a name is longer than 255 bytes";
        if (!plain_text(image.name))
            return "input.images: a name has a control character or broken UTF-8";
        const bytes = try arena.alloc(u8, size);
        decoder.decode(bytes, image.base64) catch return "input.images: invalid base64";
    }
    // Leave room for item, event and snapshot fields added to the supplied input.
    var counter: std.Io.Writer.Discarding = .init(&.{});
    codec.encode(&counter.writer, input) catch unreachable;
    if (counter.fullCount() > session.SNAPSHOT_FULL_BYTES)
        return "input: too large to publish as a user item";
    return null;
}

test "runner: each approval decision gives the answer of its audit row" {
    const testing = std.testing;
    try testing.expectEqualStrings("allow_once", audit.answer_text(audit_answer(.once)));
    try testing.expectEqualStrings("allow_session", audit.answer_text(audit_answer(.session)));
    try testing.expectEqualStrings("allow_project", audit.answer_text(audit_answer(.project)));
    try testing.expectEqualStrings("deny", audit.answer_text(audit_answer(.deny)));
    try testing.expectEqualStrings("deny", audit.answer_text(audit_answer(.cancel)));
}

test "image input: enforce the count and decoded byte limits" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count_max = protocol.INPUT_IMAGES_MAX;
    const byte_max = protocol.INPUT_IMAGE_BYTES_MAX;
    const small: protocol.Image = .{ .mime_type = "image/png", .base64 = "YWJj" };
    const images: [count_max + 1]protocol.Image = @splat(small);
    try testing.expectEqual(null, try input_problem(arena, .{
        .text = "",
        .images = images[0..count_max],
    }));
    try testing.expectEqualStrings("input.images: at most 8 images", (try input_problem(arena, .{
        .text = "",
        .images = &images,
    })).?);
    const encoder = &std.base64.standard.Encoder;
    const encoded = try arena.alloc(u8, encoder.calcSize(byte_max));
    @memset(encoded, 'A');
    encoded[encoded.len - 1] = '='; // 2 MiB leaves two bytes in the last base64 group.
    const large: protocol.Image = .{ .mime_type = "image/png", .base64 = encoded };
    try testing.expectEqual(null, try input_problem(arena, .{ .text = "", .images = &.{large} }));
    try testing.expectEqualStrings(
        "input.images: more than 2 MiB of image data",
        (try input_problem(arena, .{ .text = "", .images = &.{ large, small } })).?,
    );
}

test "image input: a name has a length limit and no control character" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = "input.images: a name is longer than 255 bytes";
    const control = "input.images: a name has a control character or broken UTF-8";
    const Case = struct { name: []const u8, why: ?[]const u8 };
    for ([_]Case{
        .{ .name = "", .why = null },
        .{ .name = "my é 😀.png", .why = null },
        .{ .name = &@as([255]u8, @splat('a')), .why = null },
        .{ .name = &@as([256]u8, @splat('a')), .why = long },
        .{ .name = "a\nb.png", .why = control },
        .{ .name = "\x1b[31m.png", .why = control },
        .{ .name = "a\x7f.png", .why = control },
        .{ .name = "a\xc2\x9b.png", .why = control },
        .{ .name = "a\xff.png", .why = control },
    }) |case| {
        const why = try input_problem(arena, .{ .text = "", .images = &.{
            .{ .mime_type = "image/png", .base64 = "YWJj", .name = case.name },
        } });
        if (case.why) |expected| {
            try testing.expectEqualStrings(expected, why orelse return error.NoProblem);
        } else try testing.expectEqual(null, why);
    }
}

fn turn_start(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.TurnStartParams, arena, message) orelse return;
    const input = params.input;
    const text = std.mem.trim(u8, input.text, " \t\r\n");
    if (std.mem.eql(u8, text, RUN_COMMAND) or std.mem.startsWith(u8, text, RUN_COMMAND ++ " ")) {
        if (input.images.len != 0) {
            return runner.reply_kind(
                message.id,
                .invalid_params,
                "/ymir-run takes no images and no queue row",
            );
        }
        const raw = std.mem.trim(u8, text[RUN_COMMAND.len..], " \t\r\n");
        _ = try runner.continuation_control(arena, caller, if (raw.len == 0)
            "{\"action\":\"status\",\"generation\":0}"
        else
            raw);
        return runner.reply(message.id, protocol.TurnStartResult{
            .item = "",
            .queued = false,
            .seq = runner.writer.last_seq,
        });
    }
    if (try input_problem(arena, input)) |why|
        return runner.reply_kind(message.id, .invalid_params, why);
    // Local commands do not consume attachments. An attached input is a model prompt.
    if (input.images.len == 0) {
        if (undo_words(input.text)) |words|
            return runner.undo_command(arena, message, words);
        if (command_rest(input.text, SANDBOX_COMMAND)) |rest| {
            const word = std.mem.trim(u8, rest, " \t\r\n");
            return runner.sandbox_command(arena, message, caller, word);
        }
        if (std.mem.startsWith(u8, input.text, MODE_COMMAND)) {
            const word = std.mem.trim(u8, input.text[MODE_COMMAND.len..], " \t\r\n");
            return runner.mode_command(arena, message, caller, word);
        }
        if (std.mem.startsWith(u8, input.text, SKILL_COMMAND)) {
            return runner.skill_command(arena, message, false, input.text[SKILL_COMMAND.len..]);
        }
        if (std.mem.startsWith(u8, input.text, SKILL_OFF_COMMAND)) {
            return runner.skill_command(arena, message, true, input.text[SKILL_OFF_COMMAND.len..]);
        }
        if (std.mem.eql(u8, std.mem.trim(u8, input.text, " \t\r\n"), RELOAD_COMMAND)) {
            return runner.reload_command(arena, message);
        }
        if (command_rest(input.text, "/ymir-subagents")) |routes| {
            if (runner.coordinator) |coordinator| try coordinator.subagents_routes(arena, routes);
        }
        if (std.mem.eql(u8, input.text, CONTINUE_COMMAND)) {
            runner.mail_release();
            return runner.reply(message.id, protocol.TurnStartResult{
                .item = "",
                .queued = false,
                .seq = runner.writer.last_seq,
            });
        }
        if (std.mem.eql(u8, input.text, COMPACT_COMMAND) or
            std.mem.eql(u8, input.text, FOLD_COMMAND))
        {
            return runner.compact_command(arena, message, "");
        }
        if (std.mem.startsWith(u8, input.text, COMPACT_COMMAND ++ " ")) {
            const extra = std.mem.trim(u8, input.text[COMPACT_COMMAND.len + 1 ..], " \t\r\n");
            return runner.compact_command(arena, message, extra);
        }
        if (std.mem.startsWith(u8, input.text, FOLD_COMMAND ++ " ")) {
            const extra = std.mem.trim(u8, input.text[FOLD_COMMAND.len + 1 ..], " \t\r\n");
            return runner.compact_command(arena, message, extra);
        }
        if (std.mem.startsWith(u8, input.text, CLIENT_COMMAND)) {
            return runner.reply(message.id, protocol.TurnStartResult{
                .item = "",
                .queued = false,
                .seq = runner.writer.last_seq,
            });
        }
    }
    // A prompt waits for a user's shell line as for a turn.
    const was_busy = runner.busy() or runner.user_command != null or runner.queue.len() > 0;
    if (was_busy and runner.queue.full()) return runner.refuse_full_queue(message.id);
    // The user acts: held mail goes with this message.
    runner.mail_release();
    const said_id = try runner.capture_user_said(arena, input.text, caller.author);
    var id_buffer: [ID_BYTES]u8 = undefined;
    const user_id = runner.new_id(&id_buffer, "u");
    runner.continuation.invalidate(.User_Input);
    const mode = params.mode orelse .steer;
    if (was_busy) {
        var time_buffer: [24]u8 = undefined;
        const at_ms = runner.clock.wall_ms();
        try runner.queue.push(
            runner.gpa,
            user_id,
            caller.author,
            input,
            mode,
            session.rfc3339_ms(&time_buffer, at_ms),
        );
        const last = runner.queue.len() - 1;
        runner.queue.entries.items[last].said_id = said_id;
        const slot = if (params.before) |id| runner.queue.find(id) orelse last else last;
        runner.queue.place_last(slot);
        errdefer runner.queue.remove(runner.gpa, slot);
        _ = try runner.store_queue(arena, .{ .added = .{ .index = slot, .at_ms = at_ms } });
    } else {
        if (said_id) |sid| try runner.turn_said_ids.append(runner.gpa, sid);
        try runner.begin_turn(user_id, input, mode, caller.author);
    }
    try runner.reply(message.id, protocol.TurnStartResult{
        .item = user_id,
        .queued = was_busy,
        .seq = runner.writer.last_seq,
    });
}

fn refuse_full_queue(runner: *Runner, id: codec.Raw) !void {
    var rpc_error = errors.rpc_error(.overloaded, "the queue is full; retry later");
    rpc_error.data.?.retry_after_ms = RETRY_AFTER_MS;
    return runner.reply_error(id, rpc_error);
}

/// The same user control is available to a client without a slash-command parser.
fn continuation_rpc(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.XParams, arena, message) orelse return;
    const result = try runner.continuation_control(arena, caller, params.value.json);
    var json: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&json.writer, result);
    return runner.reply(message.id, protocol.XResult{ .value = .{ .json = json.written() } });
}

fn continuation_control(
    runner: *Runner,
    arena: std.mem.Allocator,
    caller: Caller,
    raw: []const u8,
) !Continuation.Result {
    const refusal: ?Continuation.Cause = refused: {
        if (!caller.drives() or agent_author(caller.author)) break :refused .Foreign_Plan;
        const request = try Continuation.Request.parse(arena, raw) orelse
            break :refused .Invalid_Request;
        const busy_now = runner.busy() or runner.user_command != null or
            runner.queue.next_prompt() != null or runner.ask_request.items.len != 0 or
            runner.approval_request.items.len != 0;
        const owner = if (runner.oracle_source.len == 0) runner.coordinator else null;
        break :refused try runner.continuation.control(arena, request, owner, busy_now);
    };
    const result = try runner.continuation.result(arena, refusal);
    try runner.publish_continuation(arena, result);
    if (refusal == null) try runner.continuation_poll();
    return result;
}

fn publish_continuation(
    runner: *Runner,
    arena: std.mem.Allocator,
    report: Continuation.Result,
) !void {
    var id_buffer: [ID_BYTES]u8 = undefined;
    const id = runner.new_id(&id_buffer, "i");
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.NoticeData);
    const item: Item = .{
        .id = id,
        .turn = runner.turn.items,
        .kind = .notice,
        .status = .completed,
        .at = runner.now_text(&time_buffer),
        .data = .{
            .level = if (report.accepted) .info else .warning,
            .text = try report.notice(arena),
        },
    };
    _ = try runner.publish(.@"item.completed", runner.turn_or_null(), id, null, item, item);
}

/// Called at turn end and by the idle owner when a subagent may have made progress.
pub fn continuation_poll(runner: *Runner) !void {
    if (!runner.continuation.live() or runner.busy() or runner.user_command != null) return;
    if (runner.queue.next_prompt() != null) return;
    const owner = runner.coordinator orelse return;
    if (runner.holds_mail_wait) return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = runner.continuation.state;
    if (runner.approval_request.items.len != 0 or runner.ask_request.items.len != 0) {
        runner.continuation.invalidate(.Pending_Ask);
    } else if (try runner.continuation.advance(arena, owner)) |text| {
        var id_buffer: [ID_BYTES]u8 = undefined;
        const id = runner.new_id(&id_buffer, "u");
        errdefer runner.continuation.invalidate(.Provider_Error);
        // The user's grant: held mail goes with its first request.
        runner.mail_release();
        return runner.begin_prompt(id, .{ .text = text }, .steer, LOCAL_AUTHOR, .continuation);
    }
    if (before != runner.continuation.state) {
        try runner.publish_continuation(arena, try runner.continuation.result(arena, null));
    }
}

/// `/ymir-mode WORD`: a session settings write of `mode`, idle or busy; no turn and no
/// user item. The policy check uses the mode from its next call.
fn mode_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
    word: []const u8,
) !void {
    if (SecurityMode.parse(word) == null) {
        return runner.reply_kind(message.id, .invalid_params, try arena.print(
            "unknown security mode \"{s}\": one of read-only, ask, auto, full",
            .{word},
        ));
    }
    var value: std.Io.Writer.Allocating = .init(arena);
    try codec.write_string(&value.writer, word);
    const pairs = [_]files.Pair{.{ .key = "mode", .value = value.written() }};
    // As the reference: no status line here; the next turn's status.updated follows.
    switch (try runner.store_settings(arena, .session, &pairs, caller.author)) {
        .refused => |refused| return runner.reply_kind(message.id, refused.kind, refused.text),
        .seq => |seq| return runner.reply(
            message.id,
            protocol.TurnStartResult{ .item = "", .queued = false, .seq = seq },
        ),
    }
}

/// `/ymir-sandbox on|off`: a session settings write of `sandbox`, idle or busy; no turn and
/// no user item. The shells read it at their next command. Only the user turns the sandbox
/// off: an agent's text (a subagent's task, a session's message) is refused.
fn sandbox_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
    word: []const u8,
) !void {
    if (std.mem.startsWith(u8, word, SANDBOX_LEVEL_WORD)) {
        const rest = std.mem.trim(u8, word[SANDBOX_LEVEL_WORD.len..], " \t");
        return runner.sandbox_level_command(arena, message, caller, rest);
    }
    const value = std.meta.stringToEnum(guard_module.SandboxSwitch, word) orelse {
        return runner.reply_kind(message.id, .invalid_params, try arena.print(
            "/ymir-sandbox on|off, not \"{s}\"",
            .{word},
        ));
    };
    if (value == .off and agent_author(caller.author)) {
        return runner.reply_kind(message.id, .forbidden, "only the user turns the sandbox off");
    }
    const json = switch (value) {
        .on => "\"on\"",
        .off => "\"off\"",
    };
    const pairs = [_]files.Pair{.{ .key = "sandbox", .value = json }};
    switch (try runner.store_settings(arena, .session, &pairs, caller.author)) {
        .refused => |refused| return runner.reply_kind(message.id, refused.kind, refused.text),
        .seq => |seq| {
            try runner.publish_switches(arena);
            return runner.reply(
                message.id,
                protocol.TurnStartResult{ .item = "", .queued = false, .seq = seq },
            );
        },
    }
}

/// `/ymir-sandbox level LEVEL`: a session settings write of `sandbox_level`, and of `sandbox`
/// on for a level that is not off; idle or busy, no turn and no user item. Only the user makes
/// the level less strict: an agent's text that lowers it is refused.
fn sandbox_level_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
    word: []const u8,
) !void {
    const level = SandboxLevel.parse(word) orelse {
        return runner.reply_kind(message.id, .invalid_params, try arena.print(
            "/ymir-sandbox level {s}, not \"{s}\"",
            .{ SANDBOX_LEVEL_CHOICES, word },
        ));
    };
    const current = try runner.sandbox_level_in_force(arena);
    if (level.rank() < current.rank() and agent_author(caller.author)) {
        return runner.reply_kind(message.id, .forbidden, "only the user lowers the sandbox level");
    }
    const pairs = [_]files.Pair{
        .{ .key = "sandbox_level", .value = try arena.print("\"{s}\"", .{level.text()}) },
        .{ .key = "sandbox", .value = "\"on\"" },
    };
    const written = pairs[0..if (level == .off) 1 else 2];
    switch (try runner.store_settings(arena, .session, written, caller.author)) {
        .refused => |refused| return runner.reply_kind(message.id, refused.kind, refused.text),
        .seq => |seq| {
            try runner.publish_switches(arena);
            return runner.reply(
                message.id,
                protocol.TurnStartResult{ .item = "", .queued = false, .seq = seq },
            );
        },
    }
}

/// The sandbox level of the runner's settings; a value that bypassed the settings check reads
/// as the default.
fn sandbox_level_in_force(runner: *Runner, arena: std.mem.Allocator) !SandboxLevel {
    return layers.sandbox_level_of(arena, &runner.settings.stack) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownLevel => SandboxLevel.default,
    };
}

/// The session header of the two switches in force, as a `status.updated` line:
/// `auto · sandbox` or `auto · no sandbox`.
fn publish_switches(runner: *Runner, arena: std.mem.Allocator) !void {
    const mode_value = try layers.merge(arena, &runner.settings.stack, "mode");
    const mode_word = if (mode_value.value) |json| layers.plain_string(json) orelse "" else "";
    const mode = SecurityMode.parse(mode_word) orelse .auto;
    const os_level = layers.sandbox_os_level_of(arena, &runner.settings.stack) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownLevel => SandboxLevel.default,
        };
    var buffer: [guard_module.SWITCH_HEADER_MAX]u8 = undefined;
    _ = try runner.publish(.@"status.updated", runner.turn_or_null(), null, null, protocol
        .StatusUpdatedData{
        .busy = runner.busy(),
        .status_line = guard_module.switch_header(
            &buffer,
            mode.text(),
            os_level != .off,
        ),
        .@"x-ymir/status_key" = SWITCHES_STATUS_KEY,
    }, null);
}

// File undo

fn open_file_root(io: std.Io, path: []const u8) confine.OpenError!std.Io.Dir {
    if (!std.fs.path.isAbsolute(path)) return error.Refused;
    const anchor = std.fs.path.parsePath(path).root;
    assert(anchor.len > 0);
    const volume = std.Io.Dir.openDirAbsolute(io, anchor, .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.Refused,
        };
    defer volume.close(io);
    return confine.open_dir(io, volume, path[anchor.len..]);
}

const ExportError = codec.EncodeError || std.mem.Allocator.Error;
const EXPORT_CHUNK_BYTES_MAX = 4096;
// At most 6 bytes of JSON per Markdown byte, plus the envelope for each chunk.
const EXPORT_STREAM_BYTES_MAX = 1 << 20;

fn session_export(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) ExportError!void {
    const params = try runner.params_of(protocol.SessionExportParams, arena, message) orelse return;
    const id = message.id;
    const path = switch (params.target) {
        .stream => null,
        .file => blk: {
            if (!caller.drives()) {
                var refusal = errors.rpc_error(.forbidden, "file export requires drive access");
                refusal.data.?.need = .drive;
                return runner.reply_error(id, refusal);
            }
            const path = params.path orelse return runner.reply_path(id, "path", "path: required");
            if (std.mem.trim(u8, path, " \t\r\n\x0b\x0c").len == 0 or
                path.len >= std.fs.max_path_bytes or std.mem.findScalar(u8, path, 0) != null)
                return runner.reply_path(id, "path", "path: expected a nonempty file path");
            break :blk (try runner.export_destination(arena, id, path)) orelse return;
        },
    };
    const exporter = @import("../session/export.zig");
    const subagent_dir = paths.project_file(arena, .native, runner.root, .state) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return runner.reply_kind(id, .internal, "cannot locate export subagents"),
        };
    const subagent_dirs = [_][]const u8{ subagent_dir, runner.state_root };
    const count: usize = if (runner.state_root.len == 0) 1 else subagent_dirs.len;
    var exported = exporter.read(
        arena,
        runner.session_db_path,
        subagent_dirs[0..count],
    ) catch |err|
        switch (err) {
            error.NoSession => return runner.reply_kind(id, .not_found, "no such session"),
            error.OutOfMemory => return error.OutOfMemory,
            else => return runner.reply_kind(id, .internal, "cannot read session for export"),
        };
    const live = runner.stats();
    const live_reported = if (live.cost_accounting) |acc| acc.reported else live.cost;
    const live_estimated = if (live.cost_accounting) |acc| acc.estimated else 0;
    const live_cost_usd = finite_non_negative(live_reported + live_estimated);
    if (live.input > 0 or live.output > 0 or live.cache_read > 0 or
        live.cache_write > 0 or live_cost_usd > 0)
    {
        exported.totals = .{
            .input = @max(exported.totals.input, live.input),
            .output = @max(exported.totals.output, live.output),
            .cache_read = @max(exported.totals.cache_read, live.cache_read),
            .cache_write = @max(exported.totals.cache_write, live.cache_write),
            .reported_usd = @max(exported.totals.reported_usd, live_reported),
            .estimated_usd = @max(exported.totals.estimated_usd, live_estimated),
            .cost_usd = @max(exported.totals.cost_usd, live_cost_usd),
            .has_usage = true,
        };
    }
    const markdown = try exporter.markdown(arena, exported);
    if (path) |file| return runner.export_file(id, file, markdown);
    if (markdown.len > EXPORT_STREAM_BYTES_MAX)
        return runner.reply_kind(id, .unsupported, "export exceeds 1 MiB: use target file");
    if (!std.unicode.utf8ValidateSlice(markdown))
        return runner.reply_kind(id, .unsupported, "export is not UTF-8: use target file");
    var rest = markdown;
    const chunks_max = @divCeil(EXPORT_STREAM_BYTES_MAX, EXPORT_CHUNK_BYTES_MAX - 3);
    for (0..chunks_max) |_| {
        var end = @min(rest.len, EXPORT_CHUNK_BYTES_MAX);
        if (end < rest.len) {
            for (0..3) |_| {
                if (rest[end] & 0xc0 != 0x80) break;
                end -= 1;
            }
        }
        const more = end < rest.len;
        try runner.reply(id, protocol.SessionExportResult{ .text = rest[0..end], .more = more });
        if (!more) return;
        rest = rest[end..];
    }
    unreachable; // The size check and the minimum chunk size bound the reply count.
}

fn export_destination(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    path: []const u8,
) ExportError!?[]const u8 {
    const io = runner.io;
    const lexical = try paths.tool_path(arena, runner.root, runner.home, path);
    const shell_words = @import("../platform/shell_words.zig");
    const full = try shell_words.real_path(arena, io, lexical);
    // Check the spelling supplied by the caller as well as the destination used for the write.
    for ([_][]const u8{ lexical, full }, 0..) |candidate, index| {
        if (index == 1 and std.mem.eql(u8, lexical, full)) break;
        var args: std.Io.Writer.Allocating = .init(arena);
        try codec.encode(&args.writer, .{ .path = candidate });
        switch (runner.gate.check(.{
            .id = id.json,
            .name = "write",
            .args = args.written(),
            .ask_denied = true,
        })) {
            .allow => {},
            .deny => |text| {
                try runner.reply_kind(id, .forbidden, text);
                return null;
            },
            .ask => |approval| {
                try runner.reply_kind(id, .forbidden, approval.refused);
                return null;
            },
        }
    }
    return full;
}

fn export_file(
    runner: *Runner,
    id: codec.Raw,
    full: []const u8,
    markdown: []const u8,
) ExportError!void {
    const io = runner.io;
    const parent = std.fs.path.dirname(full) orelse
        return runner.reply_path(id, "path", "path: expected a file, not a volume root");
    const dir = open_file_root(io, parent) catch
        return runner.reply_kind(id, .internal, "cannot open export folder");
    defer dir.close(io);
    // Replace by name under the checked parent handle; do not follow a new leaf symlink.
    var atomic = dir.createFileAtomic(io, std.fs.path.basename(full), .{
        .replace = true,
        .permissions = if (@import("builtin").os.tag == .windows)
            .default_file
        else
            .fromMode(0o600),
    }) catch return runner.reply_kind(id, .internal, "cannot create export file");
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, markdown) catch
        return runner.reply_kind(id, .internal, "cannot write export file");
    atomic.replace(io) catch return runner.reply_kind(id, .internal, "cannot replace export file");
    try runner.reply(id, protocol.SessionExportResult{ .path = full });
}

const FsReadError = codec.EncodeError || std.mem.Allocator.Error || std.Io.Cancelable;

/// `fs/read`: bounded data or a line excerpt from a regular file allowed by the read policy.
fn fs_read(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.FsReadParams, arena, message) orelse return;
    const id = message.id;
    const range = params.range;
    const line_range = params.line_range;
    if (range != null and line_range != null) {
        return runner.reply_path(id, "line_range", "cannot combine range and line_range");
    }
    if (range) |window| {
        if (window.offset < 0) return runner.reply_path(id, "range.offset", "negative offset");
        if (window.length < 0 or window.length > FS_READ_BYTES_MAX) {
            return runner.reply_path(id, "range.length", "expected 0 to 65536 bytes");
        }
    }
    if (line_range) |lines| {
        if (lines.start < 1) return runner.reply_path(id, "line_range.start", "expected >= 1");
        if (lines.end < lines.start) {
            return runner.reply_path(id, "line_range.end", "expected >= line_range.start");
        }
        if (lines.end - lines.start + 1 > FS_READ_LINES_MAX) {
            return runner.reply_path(id, "line_range.end", "at most 200 lines per request");
        }
        if (lines.max_line_bytes < 0) {
            return runner.reply_path(id, "line_range.max_line_bytes", "negative max_line_bytes");
        }
    }
    const io = runner.io;
    const root = runner.file_root orelse
        return runner.reply_kind(id, .forbidden, "Project folder unavailable");
    // Enforce the read policy before touching the file system.
    confine.check_text(params.path) catch |err| switch (err) {
        error.TooLong, error.Absolute, error.Drive, error.Parent, error.NulByte, error.TooDeep => {
            return runner.reply_path(id, "path", "expected a relative path inside the project");
        },
    };
    const folder = if (params.subagent) |subagent| blk: {
        const tree = try runner.subagent_worktree(arena, id, subagent) orelse return;
        break :blk tree.folder;
    } else runner.root;
    const abs = try std.fs.path.resolveAlloc(arena, &.{ folder, params.path });
    if (!try runner.policy.allows_read(arena, abs)) {
        return runner.reply_kind(id, .forbidden, "Cannot read this file");
    }
    // Start at the pinned project handle even for a subagent. No component of the recorded
    // worktree or the requested path can redirect the open through a symlink.
    const subagent_dir = if (params.subagent != null) blk: {
        const relative = try std.fs.path.relativeAlloc(arena, ".", null, runner.root, folder);
        break :blk confine.open_dir(io, root, relative) catch |err|
            return runner.fs_read_refused(id, err);
    } else null;
    defer if (subagent_dir) |dir| dir.close(io);
    const file = confine.open_file(io, subagent_dir orelse root, params.path) catch |err|
        return runner.fs_read_refused(id, err);
    defer file.close(io);
    const size = file.length(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return runner.reply_kind(id, .internal, "File size unavailable"),
    };
    if (size > std.math.maxInt(i64)) {
        return runner.reply_kind(id, .unsupported, "File size exceeds protocol limit");
    }
    if (line_range) |lines| {
        return runner.fs_read_lines(arena, id, file, size, lines);
    }
    const offset: u64 = if (range) |window| @intCast(window.offset) else 0;
    const length: u64 = if (range) |window| @intCast(window.length) else size;
    if (length > FS_READ_BYTES_MAX) {
        return runner.reply_path(id, "range", "files over 65536 bytes require a range");
    }
    const buffer = try arena.alloc(u8, @intCast(@min(length, size -| offset)));
    const read = file.readPositionalAll(io, buffer, offset) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return runner.reply_kind(id, .internal, "File read failed"),
    };
    const bytes = buffer[0..read];
    var result: protocol.FsReadResult = .{ .size = @intCast(size) };
    if (std.unicode.utf8ValidateSlice(bytes)) {
        result.text = bytes;
        if (runner.highlighter) |highlighter| {
            var budget: highlight.Budget = .{};
            const found = try highlighter.file_spans(arena, params.path, bytes, &budget);
            if (found.len > 0) result.spans = try highlight.wire_spans(arena, found);
        }
    } else {
        const encoder = std.base64.standard.Encoder;
        result.base64 = encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
    }
    try runner.reply(id, result);
}

fn fs_read_refused(runner: *Runner, id: codec.Raw, err: confine.OpenError) FsReadError!void {
    switch (err) {
        error.TooLong, error.Absolute, error.Drive, error.Parent, error.NulByte, error.TooDeep => {
            return runner.reply_path(id, "path", "expected a relative path inside the project");
        },
        error.Missing => return runner.reply_kind(id, .not_found, "File not found"),
        error.Skipped, error.Refused => {
            return runner.reply_kind(id, .forbidden, "Cannot read this file");
        },
        error.Canceled => return error.Canceled,
    }
}

fn utf8_prefix_cap(bytes: []const u8, cap: usize) []const u8 {
    if (bytes.len <= cap) return bytes;
    var end = cap;
    while (end > 0 and (bytes[end] & 0xC0) == 0x80) end -= 1;
    return bytes[0..end];
}

fn fs_read_lines(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    file: std.Io.File,
    size: u64,
    lines: protocol.LineRange,
) FsReadError!void {
    const io = runner.io;
    const scan_limit: u64 = @min(size, FS_READ_LINE_SCAN_MAX);
    const max_line: ?usize = if (lines.max_line_bytes > 0) @intCast(lines.max_line_bytes) else null;

    var out: std.ArrayList(u8) = .empty;
    var line_buf: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    var pos: u64 = 0;
    var line_no: i64 = 1;
    var first_line: ?i64 = null;
    var last_line: ?i64 = null;
    var truncated = false;
    var stop_output = false;
    var saw_any_byte = false;

    const flush_line = struct {
        fn call(
            alloc: std.mem.Allocator,
            buf: *std.ArrayList(u8),
            dst: *std.ArrayList(u8),
            cur_line: i64,
            start: i64,
            end: i64,
            line_cap: ?usize,
            first_out: *?i64,
            last_out: *?i64,
            trunc_out: *bool,
            stop_out: *bool,
        ) error{OutOfMemory}!void {
            defer buf.clearRetainingCapacity();
            if (stop_out.* or cur_line < start or cur_line > end) return;
            var raw = buf.items;
            if (raw.len > 0 and raw[raw.len - 1] == '\r') raw = raw[0 .. raw.len - 1];
            var text: []const u8 = raw;
            if (line_cap) |cap| {
                if (text.len > cap) {
                    text = utf8_prefix_cap(text, cap);
                    trunc_out.* = true;
                }
            }
            const sep_len: usize = if (first_out.* != null) 1 else 0;
            if (dst.items.len + sep_len + text.len > FS_READ_BYTES_MAX) {
                const room = FS_READ_BYTES_MAX -| dst.items.len -| sep_len;
                if (room > 0) {
                    if (sep_len == 1) try dst.append(alloc, '\n');
                    try dst.appendSlice(alloc, utf8_prefix_cap(text, room));
                    if (first_out.* == null) first_out.* = cur_line;
                    last_out.* = cur_line;
                }
                trunc_out.* = true;
                stop_out.* = true;
                return;
            }
            if (sep_len == 1) try dst.append(alloc, '\n');
            try dst.appendSlice(alloc, text);
            if (first_out.* == null) first_out.* = cur_line;
            last_out.* = cur_line;
        }
    }.call;

    while (pos < scan_limit) {
        const want: usize = @intCast(@min(chunk.len, scan_limit - pos));
        const got = file.readPositionalAll(io, chunk[0..want], pos) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return runner.reply_kind(id, .internal, "File read failed"),
        };
        if (got == 0) break;
        saw_any_byte = true;
        pos += got;
        for (chunk[0..got]) |byte| {
            if (byte == '\n') {
                try flush_line(
                    arena,
                    &line_buf,
                    &out,
                    line_no,
                    lines.start,
                    lines.end,
                    max_line,
                    &first_line,
                    &last_line,
                    &truncated,
                    &stop_output,
                );
                line_no += 1;
            } else if (!stop_output and line_no >= lines.start and line_no <= lines.end) {
                if (line_buf.items.len < FS_READ_BYTES_MAX + 4) {
                    try line_buf.append(arena, byte);
                } else {
                    truncated = true;
                }
            }
        }
        if (size > FS_READ_LINE_SCAN_MAX and line_no > lines.end) break;
    }
    const had_tail = saw_any_byte and line_buf.items.len > 0;
    if (had_tail) {
        try flush_line(
            arena,
            &line_buf,
            &out,
            line_no,
            lines.start,
            lines.end,
            max_line,
            &first_line,
            &last_line,
            &truncated,
            &stop_output,
        );
    }
    if (!std.unicode.utf8ValidateSlice(out.items)) {
        return runner.reply_kind(id, .unsupported, "line_range requires UTF-8 text");
    }
    const total_lines: ?i64 = if (pos >= size)
        (if (!saw_any_byte) 0 else if (had_tail) line_no else line_no - 1)
    else
        null;
    try runner.reply(id, protocol.FsReadResult{
        .text = out.items,
        .size = @intCast(size),
        .first_line = first_line,
        .last_line = last_line,
        .total_lines = total_lines,
        .truncated = truncated,
    });
}

/// `x-ymir/fs/exists`: the paths of one request at most.
const FS_EXISTS_PATHS_MAX = 256;

/// `x-ymir/fs/exists`: for each path (relative to the project root or absolute) whether it
/// names a regular file inside the root that the read policy allows, with its absolute path.
/// A path outside the root, through a link or denied answers `exists: false` and no `abs`:
/// the reply tells nothing about it. The policy is asked before the file is looked up.
fn fs_exists(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
) FsReadError!void {
    const params = try runner.params_of(protocol.XFsExistsParams, arena, message) orelse return;
    const id = message.id;
    if (params.paths.len > FS_EXISTS_PATHS_MAX)
        return runner.reply_path(id, "paths", "paths: at most 256");
    const root = runner.file_root orelse
        return runner.reply_kind(id, .forbidden, "Project folder unavailable");
    const answers = try arena.alloc(protocol.XFsExistsAnswer, params.paths.len);
    for (params.paths, answers) |path, *answer| {
        answer.* = .{ .path = path, .exists = false };
        const relative = project_relative(runner.root, path) orelse continue;
        confine.check_text(relative) catch continue;
        const abs = try std.fs.path.resolveAlloc(arena, &.{ runner.root, relative });
        if (!try runner.policy.allows_read(arena, abs)) continue;
        const kind = confine.kind_of(runner.io, root, relative) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (kind != .file) continue;
        answer.exists = true;
        answer.abs = abs;
    }
    try runner.reply(id, protocol.XFsExistsResult{ .paths = answers });
}

/// `path` relative to `root`: as it is when relative, the rest after `root` when absolute;
/// null for an absolute path outside `root`.
fn project_relative(root: []const u8, path: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(path)) return path;
    if (!std.mem.startsWith(u8, path, root)) return null;
    const rest = path[root.len..];
    if (rest.len == 0) return rest;
    if (!std.fs.path.isSep(rest[0])) return null;
    return rest[1..];
}

/// `x-ymir/files/find`: the project's files for a client's file finder, best first. The
/// backends go in the order of the `search` setting. The search runs on its own thread
/// (finds.zig); `find_poll` sends the reply at its end.
fn files_find(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XFilesFindParams, arena, message) orelse return;
    const query = params.query orelse "";
    if (query.len > search_rank.QUERY_BYTES_MAX)
        return runner.reply_path(message.id, "query", "query: at most 256 bytes");
    const asked = params.limit orelse FIND_LIMIT_DEFAULT;
    if (asked < 1) return runner.reply_path(message.id, "limit", "limit: at least 1");
    const limit: u32 = @intCast(@min(asked, FIND_LIMIT_MAX));
    const path_query: ?harness_files.PathQuery = switch (try harness_files.resolve_path_query(
        arena,
        runner.io,
        runner.root,
        runner.home,
        query,
    )) {
        .not_path => null,
        .unavailable => return runner.reply(
            message.id,
            protocol.XFilesFindResult{ .paths = &.{}, .backend = .builtin },
        ),
        .resolved => |res| blk: {
            if (!try runner.policy.allows_read(arena, res.query.base)) {
                return runner.reply(
                    message.id,
                    protocol.XFilesFindResult{ .paths = &.{}, .backend = .builtin },
                );
            }
            if (res.raw_real) |raw_real| {
                if (!try runner.policy.allows_read(arena, raw_real)) {
                    return runner.reply(
                        message.id,
                        protocol.XFilesFindResult{ .paths = &.{}, .backend = .builtin },
                    );
                }
            }
            break :blk res.query;
        },
    };
    const finds = try runner.finds_of();
    finds.start(
        .{ .id = message.id.json, .query = query, .limit = limit, .path_query = path_query },
        runner.find_wake,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => return runner.reply_find_overloaded(
            message.id,
            "Too many file searches run: ask again.",
        ),
    };
}

fn finds_of(runner: *Runner) error{OutOfMemory}!*Finds {
    if (runner.finds) |finds| return finds;
    const made = try Finds.create(
        runner.gpa,
        runner.io,
        runner.search,
        runner.grammar_store,
        runner.root,
        runner.home,
    );
    runner.finds = made;
    return made;
}

/// `x-ymir/symbols/find`: the definitions that a client's `@path:symbol` mention can name,
/// best first (symbols.zig). It shares the find threads of `x-ymir/files/find`.
fn symbols_find(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(
        protocol.XSymbolsFindParams,
        arena,
        message,
    ) orelse return;
    const query = params.query orelse "";
    if (query.len > symbols_module.QUERY_BYTES_MAX) return runner.reply_path(
        message.id,
        "query",
        "query: at most 256 bytes",
    );
    const path = params.path orelse "";
    confine.check_text(path) catch return runner.reply_path(
        message.id,
        "path",
        "path: relative to the project root, without .., at most 1024 bytes",
    );
    const finds = try runner.finds_of();
    finds.start(
        .{
            .id = message.id.json,
            .kind = .symbols,
            .query = query,
            .limit = symbols_module.ROWS_MAX,
            .path = path,
        },
        runner.find_wake,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => return runner.reply_find_overloaded(
            message.id,
            "Too many file searches run: ask again.",
        ),
    };
}

fn reply_find_overloaded(runner: *Runner, id: codec.Raw, text: []const u8) !void {
    var rpc_error = errors.rpc_error(.overloaded, text);
    rpc_error.data.?.retry_after_ms = FIND_RETRY_AFTER_MS;
    return runner.reply_error(id, rpc_error);
}

/// Replies to each ended `x-ymir/files/find`. The loop calls it at each pass.
pub fn find_poll(runner: *Runner) !void {
    const finds = runner.finds orelse return;
    for (0..Finds.SLOTS_MAX) |_| {
        const index = finds.ended() orelse return;
        defer finds.release(index);
        const id: codec.Raw = .{ .json = finds.request_of(index).id };
        switch (finds.outcome_of(index)) {
            .out_of_memory => try runner.reply_kind(
                id,
                .internal,
                "The file search ran out of memory.",
            ),
            .stopped => try runner.reply_find_overloaded(id, "The file search did not end in " ++
                "time (the first scan of a large project): ask again."),
            .symbols => |found| {
                const rows = try runner.gpa.alloc(protocol.XSymbol, found.entries.len);
                defer runner.gpa.free(rows);
                for (rows, found.entries) |*row, entry| row.* = .{
                    .path = entry.path,
                    .name = entry.name,
                    .kind = switch (entry.kind) {
                        inline else => |kind| @field(protocol.XSymbolKind, @tagName(kind)),
                    },
                    .signature = entry.signature,
                    .line = entry.line,
                };
                try runner.reply(id, protocol.XSymbolsFindResult{
                    .symbols = rows,
                    .state = switch (found.state) {
                        inline else => |state| @field(protocol.XSymbolsState, @tagName(state)),
                    },
                    .bind_path = found.bind_path,
                });
            },
            .found => |found| try runner.reply(id, protocol.XFilesFindResult{
                .paths = found.paths,
                .backend = switch (found.backend) {
                    .fff => .fff,
                    .rg => .rg,
                    .builtin => .builtin,
                },
            }),
        }
    }
}

// Grammars

fn jobs_of(runner: *Runner) error{OutOfMemory}!*GrammarJobs {
    if (runner.grammar_jobs) |jobs| return jobs;
    const jobs = try GrammarJobs.create(
        runner.gpa,
        runner.io,
        runner.grammar_store,
        runner.root,
        runner.find_wake,
    );
    runner.grammar_jobs = jobs;
    return jobs;
}

/// The census of the project's languages starts at the session's open, so the first
/// `x-ymir/grammars/status` finds it done. No thread: the first status request tries again.
pub fn grammars_census_start(runner: *Runner) error{OutOfMemory}!void {
    const jobs = try runner.jobs_of();
    jobs.start_census() catch |err| switch (err) {
        error.Busy => std.log.info("grammar census: no thread started", .{}),
    };
}

/// `x-ymir/grammars/status`: the project's languages, each with its file count and its
/// grammar's status. Before the census ends the reply waits for it (`grammar_poll`).
fn grammars_status(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    const jobs = try runner.jobs_of();
    if (jobs.census_of()) |census| return runner.reply_census(arena, message.id, census);
    jobs.wait_census(message.id.json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => return runner.reply_find_overloaded(
            message.id,
            "The language census is busy: ask again.",
        ),
    };
}

fn reply_census(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    census: *const GrammarJobs.Census,
) !void {
    const listed = try arena.alloc(protocol.XGrammarLanguage, census.languages.len);
    for (census.languages, listed) |language, *out| out.* = .{
        .name = language.name,
        .status = switch (language.status) {
            .builtin => .builtin,
            .installed => .installed,
            .missing => .missing,
            .unknown => .unknown,
        },
        .files = language.files,
        .version = if (language.version.len > 0) language.version else null,
        .bytes = if (language.bytes > 0) language.bytes else null,
    };
    try runner.reply(id, protocol.XGrammarsStatusResult{
        .languages = listed,
        .files = census.files,
        .truncated = census.truncated,
    });
}

/// `x-ymir/grammars/install`: the user's install of pinned grammars. It runs on its own
/// thread with the store's network and compiler checks; `auto_download` does not apply. The
/// reply names the ids taken; `x-ymir/grammar.progress` and `x-ymir/grammars.installed`
/// follow.
fn grammars_install(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
) !void {
    const params =
        try runner.params_of(protocol.XGrammarsInstallParams, arena, message) orelse return;
    if (runner.grammar_store == null) {
        return runner.reply_unsupported(
            message.id,
            message.method,
            "this session has no grammar store",
        );
    }
    if (params.ids.len == 0) return runner.reply_path(message.id, "ids", "ids: at least one");
    if (params.ids.len > GrammarJobs.DOWNLOADS_MAX) {
        return runner.reply_path(message.id, "ids", "ids: each pinned grammar at most once");
    }
    var ids: [GrammarJobs.DOWNLOADS_MAX]grammars.Download = undefined;
    for (params.ids, 0..) |name, index| {
        const download = std.meta.stringToEnum(grammars.Download, name) orelse
            return runner.reply_path(message.id, "ids", "ids: not a pinned grammar");
        if (std.mem.findScalar(grammars.Download, ids[0..index], download) != null) {
            return runner.reply_path(
                message.id,
                "ids",
                "ids: each pinned grammar at most once",
            );
        }
        ids[index] = download;
    }
    const jobs = try runner.jobs_of();
    jobs.start_install(ids[0..params.ids.len]) catch |err| switch (err) {
        error.Busy => return runner.reply_find_overloaded(
            message.id,
            "A grammar install runs: ask again at its end.",
        ),
    };
    try runner.reply(message.id, protocol.XGrammarsInstallResult{ .ids = params.ids });
}

/// Replies to the status requests that waited for the census, and publishes the steps and
/// the end of a running install. The loop calls it at each pass.
pub fn grammar_poll(runner: *Runner) !void {
    const jobs = runner.grammar_jobs orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const waiting = jobs.waiting_ready();
    if (waiting.len > 0) {
        defer jobs.release_waiting();
        for (waiting) |id| try runner.reply_census(arena, .{ .json = id }, jobs.census_of().?);
    }
    if (jobs.install_count == 0) return;
    // The end is read first: then every step below is final.
    const ended = jobs.install_ended();
    const count = jobs.install_count;
    const ids = jobs.install_ids[0..count];
    const notes = jobs.notes[0..count];
    for (jobs.published[0..count], ids, notes, 0..) |*last, download, note, index| {
        const grammar_step = jobs.step_of(@intCast(index));
        if (grammar_step == last.* or grammar_step == .queued) continue;
        last.* = grammar_step;
        const id = @tagName(download);
        const data: protocol.XGrammarProgressData = switch (grammar_step) {
            .queued => unreachable,
            .running => .{ .id = id, .state = .running },
            .installed => .{ .id = id, .state = .installed },
            .failed => .{ .id = id, .state = .failed, .note = note },
        };
        if (grammar_step == .installed) jobs.mark_installed(id);
        _ = try runner.publish(.@"x-ymir/grammar.progress", null, null, null, data, null);
    }
    if (!ended) return;
    var installed: std.ArrayList([]const u8) = .empty;
    var failed: std.ArrayList(protocol.XGrammarFailure) = .empty;
    for (ids, notes, 0..) |download, note, index| {
        switch (jobs.step_of(@intCast(index))) {
            .installed => try installed.append(arena, @tagName(download)),
            .failed => try failed.append(arena, .{ .id = @tagName(download), .note = note }),
            .queued, .running => unreachable,
        }
    }
    jobs.install_count = 0;
    jobs.release_install();
    const installed_data: protocol.XGrammarsInstalledData = .{
        .installed = installed.items,
        .failed = failed.items,
    };
    _ = try runner.publish(
        .@"x-ymir/grammars.installed",
        null,
        null,
        null,
        installed_data,
        null,
    );
}

/// The leading `git` arguments of `vcs_diff` and `vcs_status` that make a read-only Git call
/// safe before trust.
const GIT_SAFE_ARGS = 15;

fn vcs_status(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    const safe_args = [_][]const u8{
        "git",
        "--no-optional-locks",
        "--literal-pathspecs",
        "-C",
        runner.work,
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.quotePath=false",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.pager=cat",
        "-c",
        "diff.external=",
    };
    comptime std.debug.assert(safe_args.len == GIT_SAFE_ARGS);

    var sym_args: [GIT_SAFE_ARGS + 4][]const u8 = undefined;
    @memcpy(sym_args[0..GIT_SAFE_ARGS], &safe_args);
    sym_args[GIT_SAFE_ARGS..].* = .{ "symbolic-ref", "--short", "-q", "HEAD" };

    var branch: []const u8 = "";
    if (run_diff_git(arena, runner.io, &sym_args)) |sym| {
        if (sym.term == .exited and sym.term.exited == 0) {
            branch = std.mem.trim(u8, sym.stdout, " \t\r\n");
        }
    } else |_| {}

    if (branch.len == 0) {
        var rev_args: [GIT_SAFE_ARGS + 3][]const u8 = undefined;
        @memcpy(rev_args[0..GIT_SAFE_ARGS], &safe_args);
        rev_args[GIT_SAFE_ARGS..].* = .{ "rev-parse", "--short", "HEAD" };
        if (run_diff_git(arena, runner.io, &rev_args)) |rev| {
            if (rev.term == .exited and rev.term.exited == 0) {
                branch = std.mem.trim(u8, rev.stdout, " \t\r\n");
            }
        } else |_| {}
    }

    return runner.reply(message.id, protocol.VcsStatusResult{
        .kind = .git,
        .branch = branch,
    });
}
/// Output byte cap for `vcs/diff` patches. `server/src/wire/frame.zig:12` fixes
/// `MESSAGE_BYTES_MAX = 4 * 1024 * 1024`: at worst-case 6-byte JSON escapes, 512 KiB
/// expands to 3 MiB, leaving 1 MiB for file metadata, omitted rows, spans and framing.
const DIFF_BYTES_MAX: usize = 512 * 1024;
const DIFF_TIMEOUT_MS: u32 = 2000;
const DIFF_OMITTED_MAX: usize = 1024;

fn vcs_diff(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.VcsDiffParams, arena, message) orelse return;
    if (params.path) |path| {
        if (path.len == 0 or path.len > std.fs.max_path_bytes or std.fs.path.isAbsolute(path) or
            std.mem.findAny(u8, path, "\\:\x00") != null)
        {
            return runner.reply_path(message.id, "path", "expected a relative Git path");
        }
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, ".."))
            return runner.reply_path(message.id, "path", "path leaves the working folder");
    }
    var target_dir: []const u8 = runner.work;
    var against: ?[]const u8 = params.against;
    var worktree_out: ?[]const u8 = null;
    var base_out: ?[]const u8 = null;
    var shared = false;

    if (params.subagent) |subagent_id| {
        const tree = try runner.subagent_worktree(arena, message.id, subagent_id) orelse return;
        target_dir = tree.folder;
        worktree_out = tree.worktree orelse runner.root;
        base_out = tree.base;
        if (against == null) against = tree.base;
        shared = tree.worktree == null;
        if (tree.worktree) |folder| {
            std.Io.Dir.cwd().access(runner.io, folder, .{}) catch |err| switch (err) {
                error.FileNotFound => return runner.reply(message.id, protocol.VcsDiffResult{
                    .diff = "",
                    .worktree = folder,
                    .base = base_out,
                    .shared = false,
                    .removed = true,
                }),
                else => {},
            };
        }
    }

    // Override repo-local helper settings so read-only Git diff is safe even before trust
    // (a0301b53d:src/git/run.odin:12).
    const fixed = [_][]const u8{
        "git",
        "--no-optional-locks",
        "--literal-pathspecs",
        "-C",
        target_dir,
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.quotePath=false",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.pager=cat",
        "-c",
        "diff.external=",
        // GIT_SAFE_ARGS ends here.
        if (against == null) "diff-files" else "diff-index",
        "--patch",
        "--relative",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "-M",
        "--ignore-submodules=all",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        "--output-indicator-new=+",
        "--output-indicator-old=-",
        "--output-indicator-context= ",
    };
    std.debug.assert(std.mem.eql(u8, fixed[GIT_SAFE_ARGS - 1], "diff.external="));
    if (against) |base| {
        if (base.len == 0 or base.len > 255 or base[0] == '-' or
            std.mem.find(u8, base, "..") != null)
            return runner.reply_path(message.id, "against", "expected a commit or ref name");
        for (base) |c| {
            const allowed = std.ascii.isAlphanumeric(c) or
                std.mem.findScalar(u8, "_./-", c) != null;
            if (!allowed) return runner.reply_path(
                message.id,
                "against",
                "expected a commit or ref name",
            );
        }
    }
    var ls_args: [GIT_SAFE_ARGS + 6][]const u8 = undefined;
    @memcpy(ls_args[0..GIT_SAFE_ARGS], fixed[0..GIT_SAFE_ARGS]);
    ls_args[GIT_SAFE_ARGS..].* = .{
        "ls-files", "--others", "--exclude-standard", "-z", "--", params.path orelse ".",
    };
    const sink = telemetry.route_trace();
    const start = if (sink != null) runner.clock.monotonic_ns() else 0;
    // Both Git commands only read. Give the listing its own arena while the diff runs.
    var list_memory: std.heap.ArenaAllocator = .init(runner.gpa);
    defer list_memory.deinit();
    if (params.stats_only) {
        var numstat_args: [GIT_SAFE_ARGS + 9][]const u8 = undefined;
        @memcpy(numstat_args[0..GIT_SAFE_ARGS], fixed[0..GIT_SAFE_ARGS]);
        numstat_args[GIT_SAFE_ARGS..][0..6].* = .{
            if (against == null) "diff-files" else "diff-index",
            "--numstat",
            "-z",
            "--relative",
            "-M",
            "--ignore-submodules=all",
        };
        var numstat_len: usize = GIT_SAFE_ARGS + 6;
        if (against) |base| {
            numstat_args[numstat_len] = base;
            numstat_len += 1;
        }
        numstat_args[numstat_len..][0..2].* = .{ "--", params.path orelse "." };
        numstat_len += 2;
        var listing = runner.io.async(
            run_diff_git,
            .{ list_memory.allocator(), runner.io, &ls_args },
        );
        const tracked = run_diff_bounded(
            arena,
            runner.io,
            numstat_args[0..numstat_len],
            DIFF_BYTES_MAX,
        );
        const use_list = if (tracked) |tracked_out| tracked_out.term.eql(.success) else |_| false;
        const list_result = if (use_list) listing.await(runner.io) else listing.cancel(runner.io);
        const out = tracked catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => return runner.reply_kind(
                message.id,
                .internal,
                "Git diff timed out.",
            ),
            else => return runner.reply_kind(message.id, .internal, "Git diff failed."),
        };
        if (!out.term.eql(.success)) {
            if (try diff_has_no_git(runner.io, arena, target_dir)) return runner.reply_unsupported(
                message.id,
                "git-worktree",
                "Not a git repository",
            );
            return runner.reply_kind(
                message.id,
                .not_found,
                "The working tree or comparison revision is unavailable.",
            );
        }
        var tracked_stats: std.ArrayList(protocol.VcsDiffOmitted) = .empty;
        try diff_meta.parse_numstat_z(
            arena,
            out.stdout,
            &.{},
            &tracked_stats,
            DIFF_OMITTED_MAX,
        );
        var stat_files: std.ArrayList(protocol.VcsDiffFile) = .empty;
        try stat_files.ensureTotalCapacity(arena, tracked_stats.items.len);
        for (tracked_stats.items) |entry| {
            stat_files.appendAssumeCapacity(.{
                .path = entry.path,
                .old_path = entry.old_path,
                .status = if (entry.old_path != null) .renamed else .modified,
                .is_test = entry.is_test,
                .added = entry.added,
                .deleted = entry.removed,
            });
        }
        var truncated = out.truncated;
        const listed = list_result catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (listed) |names| if (names.term.eql(.success)) {
            if (try append_untracked_stats(
                runner.io,
                arena,
                target_dir,
                names.stdout,
                &stat_files,
                DIFF_OMITTED_MAX,
            )) truncated = true;
        };
        try runner.reply(message.id, protocol.VcsDiffResult{
            .diff = "",
            .files = stat_files.items,
            .truncated = truncated,
            .worktree = worktree_out,
            .base = base_out,
            .shared = shared,
        });
        if (sink) |trace| trace.put(.{
            .phase = .diff,
            .action = trace.current,
            .start_ns = start,
            .elapsed_ns = runner.clock.monotonic_ns() - start,
            .id = trace.request,
        });
        return;
    }
    const job: RpcJobs.DiffJob = .{
        .id = message.id.json,
        .target_dir = target_dir,
        .against = against,
        .path = params.path orelse ".",
        .worktree_out = worktree_out,
        .base_out = base_out,
        .shared = shared,
        .start_ns = start,
    };
    if (runner.rpc_wake.function != null) {
        const jobs = try runner.rpc_jobs_of();
        jobs.start(.{ .vcs_diff = job }, runner.rpc_wake) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Busy => return runner.reply_find_overloaded(
                message.id,
                "Too many read-only queries run: ask again.",
            ),
        };
        return;
    }
    const outcome = compute_full_vcs_diff(
        runner.gpa,
        runner.io,
        runner.highlighter,
        null,
        arena,
        job,
    );
    try runner.reply_vcs_diff(message.id, start, outcome);
}

fn compute_full_vcs_diff(
    gpa: std.mem.Allocator,
    io: std.Io,
    highlighter_opt: ?*highlight.Highlighter,
    cancel: ?*const std.atomic.Value(bool),
    arena: std.mem.Allocator,
    job: RpcJobs.DiffJob,
) RpcJobs.DiffOutcome {
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const fixed = [_][]const u8{
        "git",
        "--no-optional-locks",
        "--literal-pathspecs",
        "-C",
        job.target_dir,
        "-c",
        "core.fsmonitor=false",
        "-c",
        "core.quotePath=false",
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.pager=cat",
        "-c",
        "diff.external=",
        // GIT_SAFE_ARGS ends here.
        if (job.against == null) "diff-files" else "diff-index",
        "--patch",
        "--relative",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "-M",
        "--ignore-submodules=all",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        "--output-indicator-new=+",
        "--output-indicator-old=-",
        "--output-indicator-context= ",
    };
    var ls_args: [GIT_SAFE_ARGS + 6][]const u8 = undefined;
    @memcpy(ls_args[0..GIT_SAFE_ARGS], fixed[0..GIT_SAFE_ARGS]);
    ls_args[GIT_SAFE_ARGS..].* = .{
        "ls-files", "--others", "--exclude-standard", "-z", "--", job.path,
    };
    var args: [fixed.len + 3][]const u8 = undefined;
    @memcpy(args[0..fixed.len], &fixed);
    var len: usize = fixed.len;
    if (job.against) |base| {
        args[len] = base;
        len += 1;
    }
    args[len..][0..2].* = .{ "--", job.path };
    len += 2;
    var list_memory: std.heap.ArenaAllocator = .init(gpa);
    defer list_memory.deinit();
    var listing = io.async(run_diff_git, .{ list_memory.allocator(), io, &ls_args });
    const tracked = run_diff_patch(arena, io, args[0..len], DIFF_BYTES_MAX);
    const use_list = if (tracked) |patch| patch.term.eql(.success) else |_| false;
    const list_result = if (use_list) listing.await(io) else listing.cancel(io);
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const out = tracked catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        error.Timeout => return .timed_out,
        else => return .failed,
    };
    if (!out.term.eql(.success)) {
        const no_git = diff_has_no_git(io, arena, job.target_dir) catch return .out_of_memory;
        if (no_git) return .no_git;
        return .not_found;
    }
    var text: std.ArrayList(u8) = .fromOwnedSlice(out.stdout);
    var untracked_omitted: std.ArrayList(protocol.VcsDiffOmitted) = .empty;
    var truncated = out.truncated;
    const listed = list_result catch |err| switch (err) {
        error.OutOfMemory => return .out_of_memory,
        else => null,
    };
    if (listed) |names| if (names.term.eql(.success)) {
        const appended = untracked.append_patches(
            io,
            arena,
            job.target_dir,
            names.stdout,
            &text,
            DIFF_BYTES_MAX,
            &untracked_omitted,
            DIFF_OMITTED_MAX,
        ) catch return .out_of_memory;
        if (appended) truncated = true;
    };
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const diff_text = display_patch(arena, text.items) catch return .out_of_memory;
    const parsed_files = diff_meta.parse_diff_files(arena, text.items) catch return .out_of_memory;
    var omitted: std.ArrayList(protocol.VcsDiffOmitted) = .empty;
    if (out.truncated) {
        var numstat_args: [GIT_SAFE_ARGS + 9][]const u8 = undefined;
        @memcpy(numstat_args[0..GIT_SAFE_ARGS], fixed[0..GIT_SAFE_ARGS]);
        numstat_args[GIT_SAFE_ARGS..][0..6].* = .{
            if (job.against == null) "diff-files" else "diff-index",
            "--numstat",
            "-z",
            "--relative",
            "-M",
            "--ignore-submodules=all",
        };
        var numstat_len: usize = GIT_SAFE_ARGS + 6;
        if (job.against) |base| {
            numstat_args[numstat_len] = base;
            numstat_len += 1;
        }
        numstat_args[numstat_len..][0..2].* = .{ "--", job.path };
        numstat_len += 2;
        const numstat = run_diff_bounded(
            arena,
            io,
            numstat_args[0..numstat_len],
            DIFF_BYTES_MAX,
        ) catch |err| switch (err) {
            error.OutOfMemory => return .out_of_memory,
            error.Timeout => return .timed_out,
            else => return .failed,
        };
        if (!numstat.term.eql(.success)) return .failed;
        diff_meta.parse_numstat_z(
            arena,
            numstat.stdout,
            parsed_files,
            &omitted,
            DIFF_OMITTED_MAX,
        ) catch return .out_of_memory;
    }
    for (untracked_omitted.items) |entry| {
        if (omitted.items.len >= DIFF_OMITTED_MAX) break;
        omitted.append(arena, entry) catch return .out_of_memory;
    }
    if (cancel) |flag| if (flag.load(.acquire)) return .canceled;
    const diff_files = if (highlighter_opt) |highlighter|
        highlight.attach_diff_highlights(highlighter, arena, diff_text, parsed_files) catch
            return .out_of_memory
    else
        parsed_files;
    return .{ .ok = .{
        .diff = diff_text,
        .files = diff_files,
        .omitted = omitted.items,
        .truncated = truncated,
        .worktree = job.worktree_out,
        .base = job.base_out,
        .shared = job.shared,
    } };
}

fn reply_vcs_diff(
    runner: *Runner,
    id: codec.Raw,
    start: u64,
    outcome: RpcJobs.DiffOutcome,
) (std.mem.Allocator.Error || codec.EncodeError)!void {
    switch (outcome) {
        .canceled => return,
        .out_of_memory => return error.OutOfMemory,
        .timed_out => return runner.reply_kind(id, .internal, "Git diff timed out."),
        .failed => return runner.reply_kind(id, .internal, "Git diff failed."),
        .no_git => return runner.reply_unsupported(id, "git-worktree", "Not a git repository"),
        .not_found => return runner.reply_kind(
            id,
            .not_found,
            "The working tree or comparison revision is unavailable.",
        ),
        .ok => |result| {
            try runner.reply(id, result);
            if (telemetry.route_trace()) |trace| trace.put(.{
                .phase = .diff,
                .action = trace.current,
                .start_ns = start,
                .elapsed_ns = runner.clock.monotonic_ns() - start,
                .id = trace.request,
            });
        },
    }
}

fn rpc_jobs_of(runner: *Runner) error{OutOfMemory}!*RpcJobs {
    if (runner.rpc_jobs) |jobs| return jobs;
    const made = try RpcJobs.create(
        runner.gpa,
        runner.io,
        runner.highlighter,
        runner.ymir_db,
        runner.pricer,
    );
    runner.rpc_jobs = made;
    return made;
}

/// Drains finished background read-only RPC jobs (`vcs/diff`, `x-ymir/usage.summary`), sends
/// their JSON-RPC replies on the runner thread, and starts any queued jobs on freed slots.
pub fn rpc_poll(runner: *Runner) (std.mem.Allocator.Error || codec.EncodeError)!void {
    const jobs = runner.rpc_jobs orelse return;
    for (0..RpcJobs.SLOTS_MAX) |_| {
        const index = jobs.ended() orelse break;
        defer jobs.release(index);
        const slot = &jobs.slots[index];
        switch (slot.job) {
            .vcs_diff => |diff_job| {
                const id: codec.Raw = .{ .json = diff_job.id };
                const outcome = switch (slot.outcome) {
                    .vcs_diff => |d| d,
                    else => RpcJobs.DiffOutcome.canceled,
                };
                try runner.reply_vcs_diff(id, diff_job.start_ns, outcome);
            },
            .usage_summary => |sum_job| {
                const id: codec.Raw = .{ .json = sum_job.id };
                const outcome = switch (slot.outcome) {
                    .usage_summary => |u| u,
                    else => RpcJobs.UsageSummaryOutcome.canceled,
                };
                try runner.reply_usage_summary(
                    slot.arena.allocator(),
                    id,
                    sum_job.caller,
                    sum_job.provider_filter,
                    outcome,
                );
            },
        }
    }
    jobs.start_pending(runner.rpc_wake);
}

/// Bounded background subagent pool for heavy read-only runner RPCs (`vcs/diff` full patches and
/// `x-ymir/usage.summary`). Runs up to `SLOTS_MAX` jobs concurrently on dedicated threads with
/// a bounded FIFO overflow queue, wakes the runner event loop on completion, and joins cleanly
/// on `destroy()`.
const RpcJobs = struct {
    pub const SLOTS_MAX: usize = 2;
    pub const PENDING_MAX: usize = 8;

    const State = enum(u8) { idle, running, ended };

    const DiffJob = struct {
        id: []const u8,
        target_dir: []const u8,
        against: ?[]const u8,
        path: []const u8,
        worktree_out: ?[]const u8,
        base_out: ?[]const u8,
        shared: bool,
        start_ns: u64,
    };

    const UsageSummaryJob = struct {
        id: []const u8,
        caller: Caller,
        scope: usage_summary.Scope,
        window: usage_summary.Window,
        group_by: usage_summary.GroupBy,
        provider_filter: ?[]const u8,
        model_filter: ?[]const u8,
        include_summaries: bool,
        tz_offset_min: i32,
        now_ms: i64,
    };

    const Job = union(enum) {
        vcs_diff: DiffJob,
        usage_summary: UsageSummaryJob,
    };

    const DiffOutcome = union(enum) {
        ok: protocol.VcsDiffResult,
        timed_out,
        failed,
        no_git,
        not_found,
        out_of_memory,
        canceled,
    };

    const UsageSummaryOutcome = union(enum) {
        ok: struct {
            totals: protocol.XUsageTokenTotals,
            cost: protocol.XUsageCostTotals,
            resolution: protocol.XUsageResolution,
            daily: []const protocol.XUsageDailyPoint,
            hourly: []const protocol.XUsageHourlyPoint,
            rows: []const protocol.XUsageBreakdownRow,
            providers: []const []const u8,
            unlisted_models: []const []const u8,
        },
        failed,
        out_of_memory,
        canceled,
    };

    const Outcome = union(enum) {
        vcs_diff: DiffOutcome,
        usage_summary: UsageSummaryOutcome,
        canceled,
    };

    const Slot = struct {
        state: std.atomic.Value(State) = .init(.idle),
        thread: ?std.Thread = null,
        arena: std.heap.ArenaAllocator,
        job: Job = undefined,
        wake: agent_module.Wake = .none,
        outcome: Outcome = .canceled,
    };

    const Pending = struct {
        arena: std.heap.ArenaAllocator,
        job: Job,
    };

    gpa: std.mem.Allocator,
    io: std.Io,
    highlighter: ?*highlight.Highlighter,
    ymir_db: ?sqlite.Db,
    pricer: prices.Pricer,
    cancel: std.atomic.Value(bool) = .init(false),
    slots: [SLOTS_MAX]Slot,
    pending: std.ArrayList(*Pending) = .empty,

    fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        highlighter: ?*highlight.Highlighter,
        ymir_db: ?sqlite.Db,
        pricer: prices.Pricer,
    ) error{OutOfMemory}!*RpcJobs {
        const jobs = try gpa.create(RpcJobs);
        jobs.* = .{
            .gpa = gpa,
            .io = io,
            .highlighter = highlighter,
            .ymir_db = ymir_db,
            .pricer = pricer,
            .slots = undefined,
        };
        for (&jobs.slots) |*slot| slot.* = .{ .arena = .init(gpa) };
        return jobs;
    }

    fn destroy(jobs: *RpcJobs) void {
        jobs.cancel.store(true, .release);
        for (jobs.pending.items) |entry| {
            entry.arena.deinit();
            jobs.gpa.destroy(entry);
        }
        jobs.pending.deinit(jobs.gpa);
        for (&jobs.slots) |*slot| {
            if (slot.thread) |thread| thread.join();
            slot.arena.deinit();
        }
        jobs.gpa.destroy(jobs);
    }

    fn clone_job(arena: std.mem.Allocator, job: Job) error{OutOfMemory}!Job {
        return switch (job) {
            .vcs_diff => |d| .{ .vcs_diff = .{
                .id = try arena.dupe(u8, d.id),
                .target_dir = try arena.dupe(u8, d.target_dir),
                .against = if (d.against) |a| try arena.dupe(u8, a) else null,
                .path = try arena.dupe(u8, d.path),
                .worktree_out = if (d.worktree_out) |w| try arena.dupe(u8, w) else null,
                .base_out = if (d.base_out) |b| try arena.dupe(u8, b) else null,
                .shared = d.shared,
                .start_ns = d.start_ns,
            } },
            .usage_summary => |u| .{ .usage_summary = .{
                .id = try arena.dupe(u8, u.id),
                .caller = u.caller,
                .scope = switch (u.scope) {
                    .global => .global,
                    .project => |pid| .{ .project = try arena.dupe(u8, pid) },
                    .session => |s| .{ .session = .{
                        .session_id = try arena.dupe(u8, s.session_id),
                        .include_subagents = s.include_subagents,
                    } },
                },
                .window = u.window,
                .group_by = u.group_by,
                .provider_filter = if (u.provider_filter) |p| try arena.dupe(u8, p) else null,
                .model_filter = if (u.model_filter) |m| try arena.dupe(u8, m) else null,
                .include_summaries = u.include_summaries,
                .tz_offset_min = u.tz_offset_min,
                .now_ms = u.now_ms,
            } },
        };
    }

    fn start(
        jobs: *RpcJobs,
        job: Job,
        wake: agent_module.Wake,
    ) error{ OutOfMemory, Busy }!void {
        if (jobs.free_slot()) |index| {
            const slot = &jobs.slots[index];
            _ = slot.arena.reset(.retain_capacity);
            slot.job = try clone_job(slot.arena.allocator(), job);
            slot.wake = wake;
            slot.outcome = .canceled;
            slot.state.store(.running, .release);
            slot.thread = std.Thread.spawn(.{}, run_slot, .{ jobs, index }) catch {
                slot.state.store(.idle, .release);
                return error.Busy;
            };
            return;
        }
        if (jobs.pending.items.len >= PENDING_MAX) return error.Busy;
        const entry = try jobs.gpa.create(Pending);
        errdefer jobs.gpa.destroy(entry);
        entry.* = .{ .arena = .init(jobs.gpa), .job = undefined };
        errdefer entry.arena.deinit();
        entry.job = try clone_job(entry.arena.allocator(), job);
        try jobs.pending.append(jobs.gpa, entry);
    }

    fn start_pending(jobs: *RpcJobs, wake: agent_module.Wake) void {
        while (jobs.pending.items.len > 0) {
            const index = jobs.free_slot() orelse return;
            const entry = jobs.pending.orderedRemove(0);
            const slot = &jobs.slots[index];
            slot.arena.deinit();
            slot.arena = entry.arena;
            slot.job = entry.job;
            slot.wake = wake;
            slot.outcome = .canceled;
            jobs.gpa.destroy(entry);
            slot.state.store(.running, .release);
            slot.thread = std.Thread.spawn(.{}, run_slot, .{ jobs, index }) catch {
                slot.outcome = switch (slot.job) {
                    .vcs_diff => .{ .vcs_diff = .failed },
                    .usage_summary => .{ .usage_summary = .failed },
                };
                slot.state.store(.ended, .release);
                return;
            };
        }
    }

    fn free_slot(jobs: *RpcJobs) ?usize {
        for (&jobs.slots, 0..) |*slot, index| {
            if (slot.state.load(.acquire) == .idle) return index;
        }
        return null;
    }

    fn ended(jobs: *RpcJobs) ?usize {
        for (&jobs.slots, 0..) |*slot, index| {
            if (slot.state.load(.acquire) == .ended) return index;
        }
        return null;
    }

    fn release(jobs: *RpcJobs, index: usize) void {
        const slot = &jobs.slots[index];
        if (slot.thread) |thread| {
            thread.join();
            slot.thread = null;
        }
        _ = slot.arena.reset(.retain_capacity);
        slot.state.store(.idle, .release);
    }

    fn run_slot(jobs: *RpcJobs, index: usize) void {
        const slot = &jobs.slots[index];
        const arena = slot.arena.allocator();
        slot.outcome = switch (slot.job) {
            .vcs_diff => |diff_job| .{ .vcs_diff = compute_full_vcs_diff(
                jobs.gpa,
                jobs.io,
                jobs.highlighter,
                &jobs.cancel,
                arena,
                diff_job,
            ) },
            .usage_summary => |sum_job| if (jobs.ymir_db) |db|
                .{ .usage_summary = compute_usage_summary(
                    db,
                    jobs.pricer,
                    &jobs.cancel,
                    arena,
                    sum_job,
                ) }
            else
                .{ .usage_summary = .failed },
        };
        slot.state.store(.ended, .release);
        slot.wake.call();
    }
};

/// Counts lines of readable untracked text files for `vcs/diff` with `stats_only = true`,
/// matching `untracked.append_patches` limits and filters without building unified patches.
fn append_untracked_stats(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: []const u8,
    names: []const u8,
    out_files: *std.ArrayList(protocol.VcsDiffFile),
    files_max: usize,
) std.mem.Allocator.Error!bool {
    const binary_probe: usize = 8 * 1024;
    var inspected: u32 = 0;
    var truncated = false;
    var parts = std.mem.splitScalar(u8, names, 0);
    var scratch: []u8 = &.{};
    const cwd = std.Io.Dir.cwd();
    while (parts.next()) |name| {
        if (name.len == 0) continue;
        var quoted = false;
        for (name) |c| {
            if (c < 0x20 or c == 0x7f or c == '"' or c == '\\') {
                quoted = true;
                break;
            }
        }
        if (quoted) continue;
        if (inspected == untracked.FILES_MAX) return truncated;
        inspected += 1;
        const full = try std.fs.path.join(arena, &.{ dir, name });
        const kind = cwd.statFile(io, full, .{ .follow_symlinks = false }) catch continue;
        if (kind.kind != .file or kind.size > untracked.FILE_BYTES_MAX) continue;
        const file = cwd.openFile(io, full, .{ .follow_symlinks = false }) catch continue;
        defer file.close(io);
        const stat = file.stat(io) catch continue;
        if (stat.kind != .file or stat.size > untracked.FILE_BYTES_MAX) continue;
        const size: usize = @intCast(stat.size);
        if (size > scratch.len) {
            scratch = try arena.alloc(u8, size);
        }
        const data = scratch[0..size];
        const read = file.readPositionalAll(io, data, 0) catch continue;
        if (read != size) continue;
        const probe = data[0..@min(data.len, binary_probe)];
        if (std.mem.findScalar(u8, probe, 0) != null) continue;
        if (out_files.items.len >= files_max) {
            truncated = true;
            break;
        }
        const added: i64 = if (data.len == 0) 0 else blk: {
            const body = if (data[data.len - 1] == '\n') data[0 .. data.len - 1] else data;
            break :blk @intCast(std.mem.countScalar(u8, body, '\n') + 1);
        };
        const path = try arena.dupe(u8, name);
        if (!std.unicode.utf8ValidateSlice(path)) {
            for (path) |*byte| {
                if (byte.* >= 0x80) byte.* = '?';
            }
        }
        try out_files.append(arena, .{
            .path = path,
            .status = .added,
            .is_test = diff_meta.is_test_file(path),
            .added = added,
            .deleted = 0,
        });
    }
    return truncated;
}

/// Keep valid sections byte-for-byte. For an unreadable section send its headers and
/// a binary marker. Metadata still borrows the paths from the original (bounded) patch.
fn display_patch(arena: std.mem.Allocator, patch: []u8) std.mem.Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(patch)) return patch;
    var display: std.ArrayList(u8) = .empty;
    var offset: usize = 0;
    while (offset < patch.len) {
        const end = if (std.mem.findPos(u8, patch, offset, "\ndiff --git ")) |next|
            next + 1
        else
            patch.len;
        const section = patch[offset..end];
        offset = end;
        if (std.unicode.utf8ValidateSlice(section)) {
            try display.appendSlice(arena, section);
            continue;
        }
        const headers = if (std.mem.find(u8, section, "\n@@ ")) |hunk|
            section[0 .. hunk + 1]
        else
            section;
        // Paths too must be valid JSON strings. Preserve valid non-ASCII paths.
        if (!std.unicode.utf8ValidateSlice(headers)) {
            var lines = std.mem.splitScalar(u8, headers, '\n');
            while (lines.next()) |line| {
                if (!std.unicode.utf8ValidateSlice(line)) {
                    for (@constCast(line)) |*byte| {
                        if (byte.* >= 0x80) byte.* = '?';
                    }
                }
            }
        }
        try display.appendSlice(arena, headers);
        try display.appendSlice(arena, "Binary files differ\n");
    }
    return display.items;
}

const DiffRunResult = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    truncated: bool,
};

fn run_diff_git(
    arena: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
) std.process.RunError!std.process.RunResult {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(DIFF_TIMEOUT_MS),
        .clock = .awake,
    } };
    return std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(DIFF_BYTES_MAX),
        .stderr_limit = .limited(4096),
        .timeout = timeout.toDeadline(io),
    });
}

/// Runs a read-only Git command, reading stdout up to `bytes_max`. Past the cap, stops Git
/// and returns the bounded prefix with `truncated = true`.
fn run_diff_bounded(
    arena: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    bytes_max: usize,
) std.process.RunError!DiffRunResult {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(DIFF_TIMEOUT_MS),
        .clock = .awake,
    } };
    const deadline = timeout.toDeadline(io);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(arena, io, multi_reader_buffer.toStreams(), &.{
        child.stdout.?,
        child.stderr.?,
    });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    var truncated = false;
    while (multi_reader.fill(64, deadline)) |_| {
        if (stdout_reader.buffered().len > bytes_max) {
            truncated = true;
            break;
        }
        if (stderr_reader.buffered().len > 4096) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }

    if (truncated) {
        const kept = try arena.dupe(u8, stdout_reader.buffered()[0..bytes_max]);
        return .{
            .term = .{ .exited = 0 },
            .stdout = kept,
            .truncated = true,
        };
    }
    try multi_reader.checkAnyError();
    const term = try child.wait(io);
    return .{
        .term = term,
        .stdout = try multi_reader.toOwnedSlice(0),
        .truncated = false,
    };
}

/// Runs a unified-diff Git command and keeps only complete whole-file sections inside `bytes_max`.
fn run_diff_patch(
    arena: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    bytes_max: usize,
) std.process.RunError!DiffRunResult {
    var result = try run_diff_bounded(arena, io, argv, bytes_max);
    if (result.truncated) {
        result.stdout = result.stdout[0..trim_whole_files(result.stdout).len];
    }
    return result;
}

/// Drops the trailing incomplete file section from a truncated unified patch.
fn trim_whole_files(patch: []const u8) []const u8 {
    const at = std.mem.findLast(u8, patch, "\ndiff --git ") orelse return patch[0..0];
    return patch[0 .. at + 1];
}

// A rendezvous at the process boundary detects serial Git reads without a speed threshold.
// Git still produces the data, and the normal runner encodes the highlighted patch.
test "runner: vcs/diff overlaps Git reads and preserves patch and spans" {
    const t = std.testing;
    const Gate = struct {
        var tracked: std.Io.Event = .unset;
        var listed: std.Io.Event = .unset;

        fn spawn(
            userdata: ?*anyopaque,
            opts: std.process.SpawnOptions,
        ) std.process.SpawnError!std.process.Child {
            if (opts.argv.len > GIT_SAFE_ARGS) {
                const Command = enum { @"diff-files", @"ls-files" };
                if (std.meta.stringToEnum(Command, opts.argv[GIT_SAFE_ARGS])) |command| {
                    const arrived, const other = switch (command) {
                        .@"diff-files" => .{ &tracked, &listed },
                        .@"ls-files" => .{ &listed, &tracked },
                    };
                    arrived.set(t.io);
                    other.waitTimeout(t.io, .{ .duration = .{
                        .raw = .fromSeconds(2),
                        .clock = .awake,
                    } }) catch return error.Unexpected;
                }
            }
            return t.io.vtable.processSpawn(userdata, opts);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const init = try std.process.run(t.allocator, t.io, .{
        .argv = &.{ "git", "-C", root, "init", "-q" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    });
    defer t.allocator.free(init.stdout);
    defer t.allocator.free(init.stderr);
    try t.expect(init.term.eql(.success));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.lua", .data = "local n = 9\n" });

    var fake: agent_module.FakeAgent = .init(t.allocator);
    defer fake.deinit();
    var clock: @import("../clock.zig").FakeClock = .{};
    var highlighter: highlight.Highlighter = .init(t.allocator, t.io, null);
    defer highlighter.deinit();
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var runner = try Runner.open(t.allocator, t.io, &out.writer, .{
        .root = root,
        .launch_folder = root,
        .session = "s_1",
        .agent = fake.agent(),
        .clock = clock.clock(),
        .settings_files = .{},
        .highlighter = &highlighter,
    });
    defer runner.close();
    out.clearRetainingCapacity();
    var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .limited(1) });
    defer threaded.deinit();
    var vtable = threaded.io().vtable.*;
    vtable.processSpawn = Gate.spawn;
    runner.io = .{ .userdata = threaded.io().userdata, .vtable = &vtable };
    defer runner.io = t.io;
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/diff\"," ++
        "\"params\":{\"session\":\"s_1\",\"path\":\"a.lua\"}}");
    try t.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"result":{"diff":"diff --git a/a.lua b/a.lua\n
    ++
        \\new file mode 100644\n--- /dev/null\n+++ b/a.lua\n@@ -0,0 +1 @@\n+local n = 9\n",
    ++
        \\"files":[{"path":"a.lua","status":"added","added":1,
    ++
        \\"spans":[[89,5,1],[97,1,18],[99,1,10]]}]}}
    ++ "\n", out.written());
}

test "runner: vcs/diff timeout names the time limit" {
    // skip: requires POSIX sleep binary.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const SlowGit = struct {
        fn spawn(
            userdata: ?*anyopaque,
            opts: std.process.SpawnOptions,
        ) std.process.SpawnError!std.process.Child {
            if (opts.argv.len > GIT_SAFE_ARGS and
                std.mem.eql(u8, opts.argv[GIT_SAFE_ARGS], "diff-files"))
            {
                var slow = opts;
                slow.argv = &.{ "sleep", "5" };
                return t.io.vtable.processSpawn(userdata, slow);
            }
            return t.io.vtable.processSpawn(userdata, opts);
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const init = try std.process.run(t.allocator, t.io, .{
        .argv = &.{ "git", "-C", root, "init", "-q" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    });
    defer t.allocator.free(init.stdout);
    defer t.allocator.free(init.stderr);
    try t.expect(init.term.eql(.success));

    var fake: agent_module.FakeAgent = .init(t.allocator);
    defer fake.deinit();
    var clock: @import("../clock.zig").FakeClock = .{};
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    var runner = try Runner.open(t.allocator, t.io, &out.writer, .{
        .root = root,
        .launch_folder = root,
        .session = "s_1",
        .agent = fake.agent(),
        .clock = clock.clock(),
        .settings_files = .{},
    });
    defer runner.close();
    out.clearRetainingCapacity();
    var threaded: std.Io.Threaded = .init(t.allocator, .{ .async_limit = .limited(1) });
    defer threaded.deinit();
    var vtable = threaded.io().vtable.*;
    vtable.processSpawn = SlowGit.spawn;
    runner.io = .{ .userdata = threaded.io().userdata, .vtable = &vtable };
    defer runner.io = t.io;
    try runner.handle_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"vcs/diff\"," ++
        "\"params\":{\"session\":\"s_1\"}}");
    try t.expect(std.mem.find(u8, out.written(), "\"Git diff timed out.\"") != null);
    try t.expect(std.mem.find(u8, out.written(), "output limit") == null);
}

const SubagentWorktree = struct {
    folder: []const u8,
    worktree: ?[]const u8, // Null for a subagent that shares the session's working folder.
    base: ?[]const u8,
};

/// Resolve only a run recorded in this runner's project. Null means we sent the refusal.
fn subagent_worktree(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    subagent: []const u8,
) !?SubagentWorktree {
    if (subagent.len == 0) {
        try runner.reply_path(id, "subagent", "expected a subagent run id");
        return null;
    }
    const run = try lookup_subagent_run(runner.project_db, arena, subagent) orelse {
        try runner.reply_kind(id, .not_found, "no such subagent");
        return null;
    };
    const base = if (run.wt_base.len > 0) run.wt_base else null;
    if (run.wt_path.len == 0 or std.mem.eql(u8, run.wt_path, runner.root)) {
        return .{ .folder = runner.work, .worktree = null, .base = base };
    }
    const local = try paths.project_file(arena, .native, runner.root, .state);
    const parent = try paths.join(arena, .native, &.{ local, "worktrees" });
    const folder = try std.fs.path.resolveAlloc(arena, &.{run.wt_path});
    if (!path_within(folder, parent)) {
        try runner.reply_kind(
            id,
            .forbidden,
            "Subagent worktree is outside the project worktree folder.",
        );
        return null;
    }
    return .{ .folder = folder, .worktree = folder, .base = base };
}

fn path_within(candidate: []const u8, folder: []const u8) bool {
    if (candidate.len <= folder.len) return false;
    if (!std.mem.startsWith(u8, candidate, folder)) return false;
    return candidate[folder.len] == std.fs.path.sep;
}

fn lookup_subagent_run(
    db: store.Db,
    arena: std.mem.Allocator,
    run_id: []const u8,
) !?run_module.Run {
    var statement = db.prepare("SELECT data FROM run WHERE id = ?1 LIMIT 1") catch return null;
    defer statement.finalize();
    statement.bind_text(1, run_id) catch return null;
    if (!(statement.step() catch return null)) return null;
    const raw = statement.column_text(0);
    if (raw.len == 0) return null;
    return run_module.Run.decode(arena, raw) catch return null;
}

fn diff_has_no_git(io: std.Io, arena: std.mem.Allocator, work: []const u8) paths.Error!bool {
    const cwd = std.Io.Dir.cwd();
    cwd.access(io, work, .{}) catch return false;
    const probe: paths.FileSystemProbe = .{ .io = io };
    const root = try paths.project_root(arena, .native, work, probe.probe());
    const marker = try paths.join(arena, .native, &.{ root, ".git" });
    cwd.access(io, marker, .{}) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return false,
    };
    return false;
}

fn files_history(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.FilesHistoryParams, arena, message) orelse return;
    const asked = params.limit orelse HISTORY_LIMIT_DEFAULT;
    if (asked < 1) return runner.reply_path(message.id, "limit", "limit: at least 1");
    const off: protocol.FilesHistoryResult = .{ .on = false, .entries = &.{} };
    try runner.reply(message.id, off);
}

/// `files/undo`: per-turn file snapshots are off; snapshots run only on checkpoint/rewind.
fn files_undo(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
) !void {
    const params = try runner.params_of(protocol.FilesUndoParams, arena, message) orelse return;
    if (params.files.len > UNDO_FILES_MAX) return runner.reply_path(
        message.id,
        "files",
        std.fmt.comptimePrint("files: at most {d}", .{UNDO_FILES_MAX}),
    );
    return runner.reply_undo_off(message.id);
}

/// `/ymir-undo [force] [redo] [FILE...]`: handled as `files/undo` without starting a turn.
fn undo_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    words: []const u8,
) !void {
    _ = arena;
    _ = words;
    return runner.reply_undo_off(message.id);
}

fn reply_undo_off(runner: *Runner, id: codec.Raw) !void {
    if (runner.busy() or runner.user_command != null) {
        var rpc_error = errors.rpc_error(.conflict, "a turn is running; undo after it ends");
        rpc_error.data.?.reason = .busy;
        return runner.reply_error(id, rpc_error);
    }
    var rpc_error = errors.rpc_error(.unsupported, "file snapshots are off in this session");
    rpc_error.data.?.capability = "file_undo";
    return runner.reply_error(id, rpc_error);
}

/// `/ymir-skill` and `/ymir-skill-off`: the hidden text goes to the agent, idle or busy. A
/// skill already active adds nothing; a skill taken out adds only a short text when it is
/// loaded again (its text is still in the context); an off of a skill not active adds nothing.
fn skill_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    off: bool,
    value: []const u8,
) !void {
    const Skill = struct { name: []const u8 = "", path: []const u8 = "" };
    const skill = codec.decode(Skill, arena, value, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return runner.reply_kind(
            message.id,
            .invalid_params,
            "the skill command takes {\"name\",\"path\"}",
        ),
    };
    if (!try runner.change_skill(arena, message.id, skill.name, skill.path, off)) return;
    try runner.reply(
        message.id,
        protocol.TurnStartResult{ .item = "", .queued = false, .seq = runner.writer.last_seq },
    );
}

fn skills_set(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.SkillsSetParams, arena, message) orelse return;
    if (!try runner.change_skill(arena, message.id, params.name, null, !params.on)) return;
    try runner.reply(message.id, protocol.SeqResult{ .seq = runner.writer.last_seq });
}

fn change_skill(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    name: []const u8,
    path: ?[]const u8,
    off: bool,
) !bool {
    if (name.len == 0) {
        try runner.reply_kind(id, .invalid_params, "no skill name");
        return false;
    }
    const skills = runner.skills orelse {
        try runner.reply_kind(id, .unsupported, "skills are not available in this session");
        return false;
    };
    const result = try skills.client(arena, name, path, off);
    if (result.failed) {
        try runner.reply_kind(id, .invalid_params, result.text);
        return false;
    }
    if (!runner.busy() or is_cli_backend(runner.backend)) {
        try runner.flush_skills(arena);
    }
    return true;
}

fn is_cli_backend(backend: Backend) bool {
    return switch (backend) {
        .@"claude-code", .antigravity, .codex => true,
        .ymir, .fake => false,
    };
}

fn flush_skills(runner: *Runner, arena: std.mem.Allocator) std.mem.Allocator.Error!void {
    const skills = runner.skills orelse return;
    var message_log: @import("message_log.zig") = .{ .db = runner.writer.db };
    _ = try skills.flush(arena, message_log.log(), runner.clock.wall_ms());
}
fn turn_interrupt(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.TurnInterruptParams, arena, message) orelse return;
    const then = params.then;
    const has_then = if (then) |input| input.text.len > 0 or input.images.len > 0 else false;
    if (has_then) {
        if (try input_problem(arena, then.?)) |why|
            return runner.reply_kind(message.id, .invalid_params, why);
    }
    if (has_then) {
        const text = std.mem.trim(u8, then.?.text, " \t\r\n");
        if (std.mem.eql(u8, text, RUN_COMMAND) or
            std.mem.startsWith(u8, text, RUN_COMMAND ++ " "))
        {
            return runner.reply_kind(
                message.id,
                .invalid_params,
                "/ymir-run takes no images and no queue row",
            );
        }
    }
    // The row of `then` comes on top of the queue, and an open reads one row over QUEUE_MAX.
    if (has_then and runner.queue.over_full()) return runner.refuse_full_queue(message.id);
    // The agent's stop flag is set also when no turn runs: the next prompt clears it.
    _ = runner.agent.abort();
    runner.mail_wait_cancelled = true;
    if (!runner.busy()) {
        // No turn runs: the stop is no refusal. It ends the continuation, a then-input
        // starts a turn, and the reply is the seq.
        if (runner.continuation.live()) runner.continuation.invalidate(.Stop);
        if (has_then) {
            const said_id = try runner.capture_user_said(arena, then.?.text, caller.author);
            if (said_id) |sid| try runner.turn_said_ids.append(runner.gpa, sid);
            var id_buffer: [ID_BYTES]u8 = undefined;
            const user_id = runner.new_id(&id_buffer, "u");
            try runner.begin_turn(user_id, then.?, .steer, caller.author);
        }
        return runner.reply(message.id, protocol.SeqResult{ .seq = runner.writer.last_seq });
    }
    try runner.cancel_approval();
    // A turn that ended by itself waits for the store: the stop only ends the wait.
    if (runner.taken_end == null) try runner.mark_interrupted();
    try runner.end_turn(.interrupted, if (has_then) .steered else .cancelled, !has_then);
    if (has_then) {
        const said_id = try runner.capture_user_said(arena, then.?.text, caller.author);
        if (said_id) |sid| try runner.turn_said_ids.append(runner.gpa, sid);
        var id_buffer: [ID_BYTES]u8 = undefined;
        const user_id = runner.new_id(&id_buffer, "u");
        try runner.begin_turn(user_id, then.?, .steer, caller.author);
    }
    try runner.reply(message.id, protocol.SeqResult{ .seq = runner.writer.last_seq });
}

// User shell lines

/// `command/exec`: the user's shell line runs in the session's working folder, on the
/// agent's bash route: the policy check (the hard locks too) first, then a shell of the
/// session's sandbox profile, whose network goes through the allowlist proxy. A deny ends
/// the item failed with the rule and its layer; an ask opens the card first. Refused while
/// a turn or another line runs.
fn command_exec(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.CommandExecParams, arena, message) orelse return;
    if (runner.busy()) return runner.reply_kind(
        message.id,
        .conflict,
        "a turn runs: a shell line waits for its end",
    );
    if (runner.user_command != null)
        return runner.reply_kind(message.id, .conflict, "a shell line runs: interrupt it first");
    if (std.mem.trim(u8, params.command, " \t\r\n").len == 0)
        return runner.reply_kind(message.id, .invalid_params, "command: empty");
    if (runner.shells == null or runner.shells.?.shell_kind != .bash)
        return runner.reply_unsupported(message.id, message.method, "this runner has no shell");
    var id_buffer: [ID_BYTES]u8 = undefined;
    const item = runner.new_id(&id_buffer, "c");
    try runner.begin_command(item, params.command, params.exclude, caller.author);
    try runner.publish_command_item(.@"item.started", .running, "", null);
    var args: std.Io.Writer.Allocating = .init(arena);
    try args.writer.writeAll("{\"command\":");
    try codec.write_string(&args.writer, params.command);
    try args.writer.writeByte('}');
    switch (runner.gate.check(.{ .id = item, .name = "bash", .args = args.written() })) {
        .allow => try runner.start_command(),
        .deny => |text| try runner.end_command(.failed, text, null),
        .ask => |approval| try runner.open_approval(approval),
    }
    try runner.reply(
        message.id,
        protocol.ItemResult{ .item = item, .seq = runner.writer.last_seq },
    );
}

/// `command/interrupt`: the running line ends interrupted at its next poll; a line whose
/// card waits ends at once (the card resolves as cancelled).
fn command_interrupt(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(
        protocol.CommandInterruptParams,
        arena,
        message,
    ) orelse return;
    if (runner.busy())
        return runner.reply_kind(message.id, .conflict, "a turn runs: no shell line to interrupt");
    const command = if (runner.user_command) |*command| command else null;
    if (command == null or !std.mem.eql(u8, command.?.item, params.item)) {
        return runner.reply_kind(message.id, .not_found, "no shell line with this item runs");
    }
    if (command.?.slot) |id| {
        runner.shells.?.cancel(id, .interrupt);
    } else {
        _ = try runner.resolve_approval(.cancel, LOCAL_AUTHOR, false);
    }
    try runner.reply(message.id, protocol.SeqResult{ .seq = runner.writer.last_seq });
}

fn begin_command(
    runner: *Runner,
    item: []const u8,
    command: []const u8,
    exclude: bool,
    author: protocol.Author,
) !void {
    assert(runner.user_command == null);
    const gpa = runner.gpa;
    var taken: UserCommand = .{
        .item = &.{},
        .command = &.{},
        .author_id = &.{},
        .author_name = &.{},
        .author_via = &.{},
        .exclude = exclude,
    };
    taken.item = try gpa.dupe(u8, item);
    taken.command = try gpa.dupe(u8, command);
    taken.author_id = try gpa.dupe(u8, author.id);
    taken.author_name = try gpa.dupe(u8, author.name);
    taken.author_via = try gpa.dupe(u8, author.via);
    runner.user_command = taken;
}

fn drop_command(runner: *Runner) void {
    if (runner.user_command) |*command| command.free(runner.gpa);
    runner.user_command = null;
}

fn publish_command_item(
    runner: *Runner,
    comptime event_type: protocol.EventType,
    status: protocol.ItemStatus,
    output: []const u8,
    exit: ?i64,
) !void {
    const command = &runner.user_command.?;
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.CommandData);
    const item: Item = .{
        .id = command.item,
        .kind = .command,
        .author = command.author(),
        .status = status,
        .at = runner.now_text(&time_buffer),
        .data = .{
            .command = command.command,
            .exclude = command.exclude,
            .output = output,
            .exit = exit,
        },
    };
    _ = try runner.publish(event_type, null, command.item, command.author(), item, item);
}

/// Hands the line to the shells. The shells start in the project root, so a line of a
/// session with another working folder goes there first.
fn start_command(runner: *Runner) !void {
    const command = &runner.user_command.?;
    assert(command.slot == null);
    const shells = runner.shells.?;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const text = if (std.mem.eql(u8, runner.work, shells.root))
        command.command
    else
        try in_folder(arena_state.allocator(), runner.work, command.command);
    command.slot = shells.submit(.{
        .command = text,
        .timeout_ns = @as(u64, COMMAND_TIMEOUT_S) * std.time.ns_per_s,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Busy => return runner.end_command(
            .failed,
            "the shells are busy: too many shells and jobs run",
            null,
        ),
        error.CommandTooLong => return runner.end_command(.failed, "the command is too long", null),
        error.BadCommand => return runner.end_command(.failed, "the command has a NUL byte", null),
        // A shell line is no background job.
        error.TooManyJobs => unreachable,
    };
}

/// Ends the user's shell line with `item.completed`; then a prompt that waited for it
/// starts its turn.
fn end_command(runner: *Runner, status: protocol.ItemStatus, output: []const u8, exit: ?i64) !void {
    try runner.finish_command(status, output, exit);
    if (!runner.busy()) try runner.begin_queued_turn();
}

/// Ends the user's shell line: `item.completed`, then the line is gone even when the publish
/// failed.
fn finish_command(
    runner: *Runner,
    status: protocol.ItemStatus,
    output: []const u8,
    exit: ?i64,
) !void {
    defer runner.drop_command();
    try runner.keep_command_context(output, exit);
    try runner.publish_command_item(.@"item.completed", status, output, exit);
}

/// Keeps the ended line for the next turn's prompt, unless it has `exclude`: the command,
/// its output as the item keeps it, then COMMAND_EXIT_LINE for an exit code other than 0. A
/// line past COMMAND_CONTEXT_BYTES_MAX is left out.
fn keep_command_context(runner: *Runner, output: []const u8, exit: ?i64) !void {
    const command = &runner.user_command.?;
    if (command.exclude) return;
    var exit_buffer: [COMMAND_EXIT_LINE.len + 24]u8 = undefined;
    const code = exit orelse 0;
    const exit_line = if (code == 0)
        ""
    else
        std.mem.print(&exit_buffer, COMMAND_EXIT_LINE ++ "{d}\n", .{code}) catch unreachable;
    const context = &runner.command_context;
    const size = COMMAND_CONTEXT_HEAD.len + command.command.len + output.len + exit_line.len + 3;
    if (context.items.len + size > COMMAND_CONTEXT_BYTES_MAX) return;
    try context.ensureUnusedCapacity(runner.gpa, size);
    context.appendSliceAssumeCapacity(COMMAND_CONTEXT_HEAD);
    context.appendSliceAssumeCapacity(command.command);
    context.appendAssumeCapacity('\n');
    context.appendSliceAssumeCapacity(output);
    if (output.len > 0 and output[output.len - 1] != '\n') context.appendAssumeCapacity('\n');
    context.appendSliceAssumeCapacity(exit_line);
    context.appendAssumeCapacity('\n');
}

/// A user's shell line runs: the loop calls `command_poll` until it ends.
pub fn command_runs(runner: *const Runner) bool {
    const command = runner.user_command orelse return false;
    return command.slot != null;
}

/// Sends the new output of the running shell line as `item.delta`; at its end, the item
/// completes with the bash tool's text. The deltas stop at the bash tool's cap (the bytes
/// the process thread keeps first); the item keeps the cut end.
pub fn command_poll(runner: *Runner) !void {
    const command = if (runner.user_command) |*command| command else return;
    const id = command.slot orelse return;
    const shells = runner.shells.?;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const peek = try shells.peek(id, arena);
    const until = utf8_end(peek.head, command.sent);
    if (until > command.sent) {
        const from: usize = @intCast(command.sent);
        _ = try runner.publish(.@"item.delta", null, command.item, null, protocol.ItemDeltaData{
            .item = command.item,
            .field = "output",
            .offset = @intCast(from),
            .text = peek.head[from..until],
        }, null);
        command.sent = until;
    }
    if (peek.end == null) return;
    if (!shells.wait(id, &runner.command_stop, 0, false)) return;
    const finished = try shells.take(id, arena);
    var spill: Spill = .{ .io = runner.io, .dir = shells.spill_dir };
    const end = try bash_tool.user_end(arena, &spill, finished, COMMAND_TIMEOUT_S, shells.root);
    try runner.end_command(if (end.failed)
        .failed
    else
        .completed, end.text, if (end.exit) |code| code else null);
}

fn queue_list(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    try runner.reply(message.id, protocol.QueueResult{ .queue = try runner.queue.view(arena) });
}

/// The answer to a cancel that came after the agent read the prompt.
const READ_ALREADY = "The agent already read this message";
/// The answer to a move past a prompt that the agent read.
const NEIGHBOR_READ = "The agent already read the message that this one changes places with";
/// A cancel or a clear removed the message that waits: the next one tries at once.
const QUEUE_CHANGED = "the queue changed: it does not wait now";

/// Takes the agent's unread copy of `entry` back. False: the agent read it, and its user item
/// follows in this turn.
fn take_back(runner: *Runner, entry: *Queue.Entry) bool {
    switch (entry.handoff) {
        .waiting => return true,
        .offered => switch (runner.agent.withdraw(entry.id)) {
            .withdrawn => entry.handoff = .waiting,
            .taken => return false,
        },
    }
    return true;
}

fn queue_cancel(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.QueueCancelParams, arena, message) orelse return;
    const index = runner.queue.find(params.id) orelse {
        const read = try Queue.delivered(runner.writer.db, params.id);
        const why = if (read) READ_ALREADY else "no queued prompt with this id";
        return runner.reply_kind(message.id, .not_found, why);
    };
    const entry = &runner.queue.entries.items[index];
    if (!std.mem.eql(u8, entry.author.id, caller.author.id) and !caller.admin()) {
        return runner.reply_kind(
            message.id,
            .forbidden,
            "only its author or an admin cancels a queued prompt",
        );
    }
    if (!runner.take_back(entry)) return runner.reply_kind(message.id, .not_found, READ_ALREADY);
    // The entry frees its input: the answer needs a copy.
    const images = try arena.alloc(protocol.Image, entry.prompt.input.images.len);
    for (images, entry.prompt.input.images) |*out, image| out.* = .{
        .mime_type = try arena.dupe(u8, image.mime_type),
        .base64 = try arena.dupe(u8, image.base64),
        .name = try arena.dupe(u8, image.name),
    };
    const next = runner.queue.next_prompt() == index;
    const seq = try runner.store_queue(arena, .{ .cancelled = index });
    runner.queue.remove(runner.gpa, index);
    runner.continuation.invalidate(.Queue_Edit);
    if (next and !runner.busy()) try runner.end_wait(QUEUE_CHANGED);
    try runner.reply(message.id, protocol.QueueCancelResult{ .seq = seq, .images = images });
}

/// The queue while a cancel puts the other entries back: the first `back` entries other than
/// `target`, then the entries still held (the target and the others not back yet), in order.
fn cancel_view(
    arena: std.mem.Allocator,
    entries: []const Queue.Entry,
    target: usize,
    back: usize,
) error{OutOfMemory}![]const protocol.QueueEntry {
    assert(target < entries.len);
    assert(back < entries.len);
    const out = try arena.alloc(protocol.QueueEntry, entries.len);
    var filled: usize = 0;
    for (entries, 0..) |*entry, index| {
        const other = if (index < target) index else index -| 1;
        if (index != target and other < back) {
            out[filled] = entry.view();
            filled += 1;
        }
    }
    for (entries, 0..) |*entry, index| {
        const other = if (index < target) index else index -| 1;
        if (index == target or other >= back) {
            out[filled] = entry.view();
            filled += 1;
        }
    }
    assert(filled == entries.len);
    return out;
}

fn queue_clear(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.MutateParams, arena, message) orelse return;
    // All the memory first: a failure leaves each prompt in the queue and in its saved row.
    const entries = runner.queue.entries.items;
    const copies = try arena.alloc(protocol.QueueEntry, entries.len);
    for (entries, copies) |*entry, *copy| copy.* = .{
        .id = try arena.dupe(u8, entry.id),
        .author = .{
            .id = try arena.dupe(u8, entry.author.id),
            .name = try arena.dupe(u8, entry.author.name),
            .via = try arena.dupe(u8, entry.author.via),
        },
        .text = try arena.dupe(u8, entry.prompt.input.text),
        .mode = entry.mode,
        .at = try arena.dupe(u8, entry.at),
    };
    var withdrawn: std.ArrayList(protocol.QueueEntry) = try .initCapacity(arena, entries.len);
    var kept: std.ArrayList(protocol.QueueEntry) = try .initCapacity(arena, entries.len);
    for (entries, copies) |*entry, copy| {
        // The agent read this one: it stays until its user item comes.
        if (runner.take_back(entry)) {
            withdrawn.appendAssumeCapacity(copy);
        } else {
            kept.appendAssumeCapacity(entry.view());
        }
    }
    const seq = try runner.store_queue(arena, .{ .cleared = .{
        .withdrawn = withdrawn.items,
        .kept = kept.items,
    } });
    for (withdrawn.items) |entry| {
        runner.queue.remove(runner.gpa, runner.queue.find(entry.id).?);
    }
    if (withdrawn.items.len > 0) {
        runner.continuation.invalidate(.Queue_Edit);
        if (!runner.busy()) try runner.end_wait(QUEUE_CHANGED);
    }
    try runner.reply(message.id, protocol.QueueClearResult{
        .withdrawn = withdrawn.items,
        .seq = seq,
    });
}

/// Changes the mode of a queued prompt or its place among the prompts of its mode.
fn queue_update(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.QueueUpdateParams, arena, message) orelse return;
    if ((params.mode == null) == (params.move == null)) {
        return runner.reply_kind(message.id, .invalid_params, "give one of mode and move");
    }
    const index = runner.queue.find(params.id) orelse {
        if (try Queue.delivered(runner.writer.db, params.id))
            return runner.reply_kind(message.id, .conflict, READ_ALREADY);
        return runner.reply_kind(message.id, .not_found, "no queued prompt with this id");
    };
    const author = runner.queue.entries.items[index].author;
    if (!std.mem.eql(u8, author.id, caller.author.id) and !caller.admin()) {
        return runner.reply_kind(
            message.id,
            .forbidden,
            "only its author or an admin changes a queued prompt",
        );
    }
    const change = if (params.mode) |mode|
        try runner.change_mode(arena, index, mode)
    else
        try runner.move_entry(arena, index, params.move.?);
    switch (change) {
        .taken => return runner.reply_kind(message.id, .conflict, READ_ALREADY),
        .neighbor_taken => return runner.reply_kind(message.id, .conflict, NEIGHBOR_READ),
        .same => return runner.reply(message.id, protocol.QueueUpdateResult{
            .seq = runner.writer.last_seq,
            .changed = false,
        }),
        .changed => |seq| {
            runner.continuation.invalidate(.Queue_Edit);
            // The next step offers a waiting steer to the running turn.
            if (runner.busy()) runner.agent_woke();
            return runner.reply(message.id, protocol.QueueUpdateResult{
                .seq = seq,
                .changed = true,
            });
        },
    }
}

const QueueChanged = union(enum) {
    /// The agent read the prompt; the queue is as before.
    taken,
    /// The agent read the message that the prompt changes places with.
    neighbor_taken,
    same,
    /// The seq of the new `queue.updated`.
    changed: i64,
};

fn change_mode(
    runner: *Runner,
    arena: std.mem.Allocator,
    index: usize,
    mode: protocol.TurnMode,
) !QueueChanged {
    const entry = &runner.queue.entries.items[index];
    if (entry.mode == mode) return .same;
    // After a failure below the steer waits, and the next step offers it again.
    if (!runner.take_back(entry)) return .taken;
    const old = entry.mode;
    entry.mode = mode;
    errdefer entry.mode = old;
    return .{ .changed = try runner.store_queue(arena, .order) };
}

fn move_entry(
    runner: *Runner,
    arena: std.mem.Allocator,
    index: usize,
    move: protocol.QueueMove,
) !QueueChanged {
    const other = runner.queue.neighbor(index, move) orelse return .same;
    const entries = runner.queue.entries.items;
    const a = &entries[index];
    const b = &entries[other];
    const both_offered = a.handoff == .offered and b.handoff == .offered;
    if (both_offered) {
        // The agent takes its steers from the front: with `b` in front, `a` can be unread.
        if (!runner.agent.swap_steers(a.id, b.id)) return switch (move) {
            .up => .neighbor_taken,
            .down => .taken,
        };
    } else if (!runner.take_back(a)) {
        return .taken;
    } else if (!runner.take_back(b)) return .neighbor_taken;
    std.mem.swap(Queue.Entry, a, b);
    errdefer {
        std.mem.swap(Queue.Entry, a, b);
        // False: the agent read one of them after the exchange, and the other one follows it.
        if (both_offered) _ = runner.agent.swap_steers(a.id, b.id);
    }
    return .{ .changed = try runner.store_queue(arena, .order) };
}

/// Puts the agent's copy of the steer at `index`, which it got last, in front of its copies of the
/// steers that follow in the queue.
fn place_offered(runner: *Runner, index: usize) void {
    const entries = runner.queue.entries.items;
    assert(entries[index].handoff == .offered);
    var later = entries.len;
    while (later > index + 1) {
        later -= 1;
        if (entries[later].handoff != .offered) continue;
        // The agent took one of them, and with it all that it has in front.
        if (!runner.agent.swap_steers(entries[index].id, entries[later].id)) return;
    }
}

const QueueChange = union(enum) {
    /// The queue has a new entry at `index`.
    added: struct { index: usize, at_ms: i64 },
    /// The queue has its new order and modes.
    order,
    /// The entry at this index goes.
    cancelled: usize,
    cleared: struct {
        withdrawn: []const protocol.QueueEntry,
        kept: []const protocol.QueueEntry,
    },
};

/// Writes the rows of `change` and publishes the queue in one transaction.
fn store_queue(runner: *Runner, arena: std.mem.Allocator, change: QueueChange) !i64 {
    var lines: std.Io.Writer.Allocating = .init(runner.gpa);
    defer lines.deinit();
    const wire = try runner.begin_atomic(&lines);
    errdefer runner.drop_atomic(wire, &lines);
    const seq = stored: {
        const db = runner.writer.db;
        switch (change) {
            .added => |added| {
                const user = runner.queue.entries.items[added.index].user_item();
                try Queue.save(user, arena, db, runner.writer.last_seq + 1, added.at_ms);
                try runner.queue.save_order(db);
            },
            .order => try runner.queue.save_order(db),
            .cancelled => |index| {
                // The pull of the agent's queue publishes the queue as it is. Each other entry then
                // goes back in its order, and the queue shows the entries back so far before the
                // held ones. The queue without the cancelled entry follows.
                _ = try runner.publish_queue(arena);
                const entries = runner.queue.entries.items;
                const turn = runner.turn_or_null();
                for (1..entries.len) |back| {
                    const view = try cancel_view(arena, entries, index, back);
                    _ = try runner.publish(.@"queue.updated", turn, null, null, view, null);
                }
                try Queue.discard(db, entries[index].id);
                break :stored try runner.publish_queue_without(arena, entries[index].id);
            },
            .cleared => |cleared| {
                // The pull, then the cleared queue.
                _ = try runner.publish_queue(arena);
                for (cleared.withdrawn) |entry| try Queue.discard(db, entry.id);
                const turn = runner.turn_or_null();
                break :stored try runner.publish(
                    .@"queue.updated",
                    turn,
                    null,
                    null,
                    cleared.kept,
                    null,
                );
            },
        }
        break :stored try runner.publish_queue(arena);
    };
    try runner.end_publish_batch(wire, &lines);
    return seq;
}

/// An answer by `request/respond`: the open request resolves; a resolved one gets conflict.
fn request_respond(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.RespondParams, arena, message) orelse return;
    if (runner.ask_request.items.len > 0 and
        std.mem.eql(u8, params.request, runner.ask_request.items))
    {
        const answer = ask_answer_of(arena, params.decision.json) orelse {
            return runner.reply_kind(
                message.id,
                .invalid_params,
                "decision: {\"value\": the answers} or {\"cancelled\": true}",
            );
        };
        const seq = try runner.resolve_ask(arena, answer, caller.author);
        return runner.reply(message.id, protocol.SeqResult{ .seq = seq });
    }
    const card_request = runner.queue_card.request.items;
    if (card_request.len > 0 and std.mem.eql(u8, params.request, card_request)) {
        const answer = ask_answer_of(arena, params.decision.json) orelse {
            return runner.reply_kind(
                message.id,
                .invalid_params,
                "decision: {\"value\": the answer} or {\"cancelled\": true}",
            );
        };
        const seq = try runner.queue_card_answer(arena, answer, caller.author);
        return runner.reply(message.id, protocol.SeqResult{ .seq = seq });
    }
    if (runner.approval_request.items.len == 0 or
        !std.mem.eql(u8, params.request, runner.approval_request.items))
    {
        if (std.mem.eql(u8, params.request, runner.resolved_request.items) and
            params.request.len > 0)
        {
            return runner.reply_kind(message.id, .conflict, "the request is resolved");
        }
        return runner.reply_kind(message.id, .not_found, "no such open request");
    }
    if (runner.approval_note) {
        const answer = ask_answer_of(arena, params.decision.json) orelse {
            return runner.reply_kind(
                message.id,
                .invalid_params,
                "decision: {\"value\": the note} or {\"cancelled\": true}",
            );
        };
        const seq = try runner.resolve_approval_note(arena, answer.value, caller.author);
        return runner.reply(message.id, protocol.SeqResult{ .seq = seq });
    }
    if (runner.approval_dialog) {
        const decision = dialog_decision(arena, params.decision.json) orelse {
            return runner.reply_kind(
                message.id,
                .invalid_params,
                "decision: an option of the select, or once, session, project, deny or cancel",
            );
        };
        const seq = try runner.resolve_approval(decision, caller.author, true);
        return runner.reply(message.id, protocol.SeqResult{ .seq = seq });
    }
    const decision = codec.decode(
        protocol.ApprovalDecision,
        arena,
        params.decision.json,
        null,
    ) catch {
        return runner.reply_kind(message.id, .invalid_params, "decision: once, deny or cancel");
    };
    if (decision == .session or decision == .project) {
        return runner.reply_kind(message.id, .invalid_params, "decision: once, deny or cancel");
    }
    const seq = try runner.resolve_approval(decision, caller.author, true);
    try runner.reply(message.id, protocol.SeqResult{ .seq = seq });
}

// Settings

fn api_layer(layer: table.Layer) protocol.SettingLayer {
    return switch (layer) {
        .default => .default,
        .global => .global,
        .project_shared => .project_shared,
        .project => .project,
        .session => .session,
    };
}

/// The JSON type of a setting kind on the wire. The wire has no type for any JSON value:
/// those keys (`secrets`, `checks`, `gate`, `claim_policy`, `share_policy`) take objects.
fn api_type(kind: table.Kind) protocol.SettingType {
    return switch (kind) {
        .choice, .model, .file, .strategy_skill => .string,
        .object,
        .tools_models,
        .policy,
        .test_parsers,
        .any,
        .backends,
        .verb_models,
        .strategies,
        .strategy_trial,
        .subagent_routes,
        => .object,
        .paths, .grants, .languages, .hosts => .array,
        .positive_integer, .unsigned_integer => .integer,
        .boolean => .boolean,
    };
}

/// The `settings/schema` entries, in the order of the settings table.
const SETTINGS_SCHEMA: [table.SETTINGS.len]protocol.SettingSchema = schema: {
    @setEvalBranchQuota(20_000);
    var entries: [table.SETTINGS.len]protocol.SettingSchema = undefined;
    for (table.SETTINGS, &entries) |setting, *entry| {
        var scopes: []const protocol.SettingLayer = &.{};
        for (std.enums.values(table.Layer)) |layer| {
            if (!setting.layers.contains(layer)) continue;
            scopes = scopes ++ &[_]protocol.SettingLayer{api_layer(layer)};
        }
        entry.* = .{
            .key = setting.name,
            .type = api_type(setting.kind),
            .scopes = scopes,
            .default = .{ .json = setting.default },
            .choices = setting.choices,
        };
    }
    const final = entries;
    break :schema final;
};

fn write_layer(scope: protocol.WriteScope) table.Layer {
    return switch (scope) {
        .session => .session,
        .project => .project,
        .global => .global,
    };
}

fn wanted(keys: []const []const u8, key: []const u8) bool {
    if (keys.len == 0) return true;
    for (keys) |name| {
        if (std.mem.eql(u8, name, key)) return true;
    }
    return false;
}

fn raw_or_null(text: ?[]const u8) codec.Raw {
    return .{ .json = text orelse "" };
}

/// A set built and not yet in force.
const Built = struct {
    loaded: files.Loaded,
    /// The new language table in its own arena; null: the table in force stays.
    languages_next: ?LanguagesNext = null,
};

const LanguagesNext = struct {
    arena: std.heap.ArenaAllocator,
    table: languages_module.Table,
    texts: languages_module.Texts,
};

/// Builds the set of `raw` in `set_arena` with its language table: a new table only when
/// the `languages` values changed (or `first`). Nothing is in force yet.
fn build_settings(
    runner: *Runner,
    set_arena: *std.heap.ArenaAllocator,
    raw: *const files.Raw,
    first: bool,
) !Built {
    const arena = set_arena.allocator();
    const loaded = try files.build(
        arena,
        try raw.copy(arena),
        runner.settings_files,
    );
    const texts = try languages_module.texts_of(arena, &loaded.stack);
    if (!first and same_texts(&texts, &runner.languages_texts)) return .{ .loaded = loaded };
    var next: std.heap.ArenaAllocator = .init(runner.gpa);
    errdefer next.deinit();
    const languages_arena = next.allocator();
    var kept: languages_module.Texts = .{ .len = texts.len };
    for (texts.slice(), 0..) |text, index| kept.items[index] = try languages_arena.dupe(u8, text);
    const table_of = try languages_module.merge(languages_arena, kept.slice());
    return .{
        .loaded = loaded,
        .languages_next = .{ .arena = next, .table = table_of, .texts = kept },
    };
}

fn commit_languages(runner: *Runner, built: *Built) void {
    const next = built.languages_next orelse return;
    runner.languages_arena.deinit();
    runner.languages_arena = next.arena;
    runner.languages = next.table;
    runner.languages_texts = next.texts;
    built.languages_next = null;
}

fn same_texts(a: *const languages_module.Texts, b: *const languages_module.Texts) bool {
    if (a.len != b.len) return false;
    for (a.slice(), b.slice()) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

/// Builds the set of `raw` in a new arena and swaps it in whole, with the policy of the
/// new set: a failure before the swap keeps the old set and the old policy.
/// `mode_written`: see `PolicySink.swap`.
fn install_settings(runner: *Runner, raw: *const files.Raw, mode_written: bool) !void {
    var next: std.heap.ArenaAllocator = .init(runner.gpa);
    errdefer next.deinit();
    var built = try runner.build_settings(&next, raw, false);
    errdefer if (built.languages_next) |*languages_next| languages_next.arena.deinit();
    try runner.policy.swap(&built.loaded.stack, mode_written);
    {
        errdefer comptime unreachable;
        runner.commit_languages(&built);
        runner.settings_set_arena.deinit();
        runner.settings_set_arena = next;
        runner.settings = built.loaded;
    }
    try runner.sync_access_settings_to_db();
}
/// The file of `layer` now holds `members`: the set in force takes them, with no file read.
fn settings_written(
    runner: *Runner,
    layer: table.Layer,
    path: []const u8,
    members: []const layers.Member,
    mode_written: bool,
) !void {
    var raw = runner.settings.raw;
    raw.values.set(layer, .{ .members = members });
    raw.failures.set(layer, null);
    raw.stamps.set(layer, try files.stamp(runner.io, std.Io.Dir.cwd(), path));
    try runner.install_settings(&raw, mode_written);
}

/// The members of `layer` in force when its file did not change since they were read; null:
/// read the file again.
fn layer_in_force(runner: *Runner, layer: table.Layer, path: []const u8) !?[]const layers.Member {
    const raw = &runner.settings.raw;
    if (raw.failures.get(layer) != null) return null;
    const now = try files.stamp(runner.io, std.Io.Dir.cwd(), path);
    const then = raw.stamps.get(layer);
    if (!now.eql(then)) return null;
    return raw.values.get(layer).members;
}

fn same_raw(a: *const files.Raw, b: *const files.Raw) bool {
    for (std.enums.values(table.Layer)) |layer| {
        const fa = a.failures.get(layer);
        const fb = b.failures.get(layer);
        if ((fa == null) != (fb == null)) return false;
        if (fa != null and !std.mem.eql(u8, fa.?, fb.?)) return false;
        const ma = a.values.get(layer).members;
        const mb = b.values.get(layer).members;
        if (ma.len != mb.len) return false;
        for (ma, mb) |x, y| {
            if (!std.mem.eql(u8, x.key, y.key) or !std.mem.eql(u8, x.value, y.value)) return false;
        }
    }
    return true;
}

/// x-ymir/plugin/inspect: the installed plugins, their consent and the published set.
/// Runs no plugin code.
fn plugin_inspect(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    const host = runner.plugins orelse return runner.reply_unsupported(
        message.id,
        message.method,
        "this runner has no plugins",
    );
    try runner.reply(message.id, protocol.XResult{ .value = .{ .json = try host.inspect(arena) } });
}

/// x-ymir/plugin/reload: loads, registers and publishes the plugins again, at an idle point
/// only. A failed reload keeps the old set and names why.
fn plugin_reload(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    const host = runner.plugins orelse return runner.reply_unsupported(
        message.id,
        message.method,
        "this runner has no plugins",
    );
    if (runner.turn.items.len > 0) return runner.reply_kind(
        message.id,
        .conflict,
        "a plugin reload waits for an idle point: a turn runs",
    );
    var refused: Host.Diagnostics = .{};
    host.reload(arena, &refused) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return runner.reply_kind(
            message.id,
            .invalid_params,
            try Host.describe(arena, refusal, refused),
        ),
    };
    try runner.reply(message.id, protocol.XResult{ .value = .{ .json = try host.inspect(arena) } });
}

/// x-ymir/plugin/command: runs `command.<id>` of the plugin with `args` (default `{}`); its
/// JSON text is the value.
fn plugin_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.PluginCommandParams, arena, message) orelse return;
    if (std.mem.eql(u8, params.plugin, fff_release.COMMAND_NAMESPACE)) {
        return runner.fff_command(arena, message, caller, params);
    }
    const host = runner.plugins orelse return runner.reply_unsupported(
        message.id,
        message.method,
        "this runner has no plugins",
    );
    const args = if (params.args.json.len == 0) "{}" else params.args.json;
    const outcome = try host.command(arena, params.plugin, params.command, args);
    if (outcome.is_error) return runner.reply_kind(message.id, .internal, outcome.text);
    if (!try std.json.validate(arena, outcome.text))
        return runner.reply_kind(message.id, .internal, "the command result is not JSON");
    try runner.reply(message.id, protocol.XResult{ .value = .{ .json = outcome.text } });
}

fn fff_command(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
    params: protocol.PluginCommandParams,
) !void {
    if (!caller.drives()) return runner.reply_kind(message.id, .forbidden, "drive access required");
    if (params.args.json.len > 0) {
        return runner.reply_kind(message.id, .invalid_params, "fff commands take no arguments");
    }
    const command = std.meta.stringToEnum(fff_release.Command, params.command) orelse
        return runner.reply_kind(message.id, .invalid_params, "unknown fff command");
    const search = runner.search orelse return runner.reply_unsupported(
        message.id,
        message.method,
        "this runner has no search backend",
    );
    const result = runner.fff_jobs.request(
        arena,
        runner.gpa,
        runner.io,
        search.places,
        command,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ConcurrencyUnavailable => {
            return runner.reply_kind(message.id, .internal, "cannot start fff job");
        },
        error.NoRelease => {
            return runner.reply_kind(message.id, .conflict, "check for an fff release first");
        },
    };
    const json = try std.json.Stringify.valueAlloc(arena, result, .{});
    try runner.reply(message.id, protocol.XResult{ .value = .{ .json = json } });
}

/// `/reload_settings`: the checked reload of `x-ymir/settings/reload`. The outcome goes out
/// as a `status.updated` line of the key `settings`; a refused file gives an error reply
/// too. The reply of a reload has item "".
fn reload_command(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    if (runner.busy() or runner.user_command != null) {
        const why = "busy: /reload_settings runs when the agent is idle";
        return runner.reply_kind(message.id, .conflict, why);
    }
    const checks = try checks_config.load(arena, runner.io, runner.checks_files);
    const reloaded = try runner.reload_checked(arena);
    const line: []const u8, const level: protocol.NoticeLevel = switch (reloaded) {
        .refused => |text| .{ text, .warning },
        .changed => |changed| .{
            if (changed.any) "settings: reloaded" else "settings: no key changed",
            .info,
        },
    };
    _ = try runner.publish(.@"status.updated", null, null, null, protocol.StatusUpdatedData{
        .busy = false,
        .status_line = if (checks.problems.len > 0)
            try arena.print("{s}\n{s}", .{ line, checks.problems })
        else
            line,
        .@"x-ymir/status_key" = "settings",
        .@"x-ymir/level" = if (checks.problems.len > 0) .warning else level,
    }, null);
    switch (reloaded) {
        .refused => |text| return runner.reply_kind(message.id, .invalid_params, text),
        .changed => {
            const handled: protocol.TurnStartResult = .{
                .item = "",
                .queued = false,
                .seq = runner.writer.last_seq,
            };
            try runner.reply(message.id, handled);
        },
    }
}

/// x-ymir/settings/reload: reads and checks every layer first. A file that does not parse
/// or a refused value keeps the whole set in force and names the file and the error; else
/// the new set replaces the old one at once. It reads checks.json again too: a bad file
/// gives its line (`checks: error: PATH is not valid JSON`) in the extension member
/// `x-ymir/checks` of the reply, or after the refusal text.
fn settings_reload(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    const checks = try checks_config.load(arena, runner.io, runner.checks_files);
    switch (try runner.reload_checked(arena)) {
        .refused => |text| return runner.reply_kind(message.id, .invalid_params, if (checks
            .problems.len > 0) try arena.print("{s}\n{s}", .{ text, checks.problems }) else text),
        .changed => |changed| {
            const value = if (checks.problems.len > 0)
                try arena.print(
                    "{{\"rev\":{d},\"changed\":{},\"x-ymir/checks\":{f}}}",
                    .{ runner.settings_rev, changed.any, std.json.fmt(checks.problems, .{}) },
                )
            else
                try arena.print(
                    "{{\"rev\":{d},\"changed\":{}}}",
                    .{ runner.settings_rev, changed.any },
                );
            try runner.reply(message.id, protocol.XResult{ .value = .{ .json = value } });
        },
    }
}

const Reloaded = union(enum) {
    /// The text that names each bad file and its error; the set in force stays.
    refused: []const u8,
    /// The new set is in force.
    changed: Changed,

    const Changed = struct {
        /// The new set differs from the old one.
        any: bool,
        /// `LAYER KEY` of each key set, changed or removed, sorted.
        keys: []const []const u8,
    };
};

/// Reads and checks every layer, then puts the new set in force at once, or keeps the
/// whole set in force when a file does not parse or a value is refused.
fn reload_checked(runner: *Runner, arena: std.mem.Allocator) !Reloaded {
    const raw = try files.read_all(arena, runner.io, std.Io.Dir.cwd(), runner.settings_files);
    const checked = try files.build(arena, raw, runner.settings_files);
    if (checked.bad.len > 0) {
        var text: std.Io.Writer.Allocating = .init(arena);
        try text.writer.writeAll("settings not reloaded, the settings in force stay: ");
        for (checked.bad, 0..) |item, index| {
            if (index > 0) try text.writer.writeAll("; ");
            try text.writer.writeAll(item);
        }
        runner.refused_stamps = raw.stamps;
        return .{ .refused = text.written() };
    }
    const changed = !same_raw(&raw, &runner.settings.raw);
    const keys = try changed_keys(arena, &runner.settings.raw, &raw);
    try runner.install_settings(&raw, false);
    runner.refused_stamps = null;
    if (changed) runner.settings_rev += 1;
    try runner.warn_roots_file(arena);
    return .{ .changed = .{ .any = changed, .keys = keys } };
}

/// `LAYER KEY` of each key that `now` sets, changes or removes against `then`, sorted.
fn changed_keys(
    arena: std.mem.Allocator,
    then: *const files.Raw,
    now: *const files.Raw,
) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (std.enums.values(table.Layer)) |layer| {
        const old = then.values.get(layer).members;
        const new = now.values.get(layer).members;
        for (old) |member| {
            const value = member_value(new, member.key);
            if (value == null or !std.mem.eql(u8, value.?, member.value)) {
                try out.append(arena, try arena.print("{t} {s}", .{ layer, member.key }));
            }
        }
        for (new) |member| {
            if (member_value(old, member.key) == null) {
                try out.append(arena, try arena.print("{t} {s}", .{ layer, member.key }));
            }
        }
    }
    std.mem.sort([]const u8, out.items, {}, text_less);
    return out.items;
}

fn member_value(members: []const layers.Member, key: []const u8) ?[]const u8 {
    for (members) |member| {
        if (std.mem.eql(u8, member.key, key)) return member.value;
    }
    return null;
}

fn text_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// reload_settings{}: the agent's reload, taken from its slot at the loop's poll. The summary
/// goes back to the waiting call.
pub fn reload_poll(runner: *Runner) !void {
    const slot = runner.reload_slot orelse return;
    if (!slot.take()) return;
    var arena_state: std.heap.ArenaAllocator = .init(runner.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const summary = runner.reload_summary(arena) catch |err| switch (err) {
        error.OutOfMemory => {
            try slot.finish("reload_settings: out of memory");
            return error.OutOfMemory;
        },
        else => try arena.print("reload_settings: {t}", .{err}),
    };
    try slot.finish(summary);
}

/// The settings files with their checked reload (a bad layer keeps the whole set in force and
/// names the file and its error), the skills, checks.json and the plugins at once; the MCP
/// servers at the next turn's start.
fn reload_summary(runner: *Runner, arena: std.mem.Allocator) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    switch (try runner.reload_checked(arena)) {
        .refused => |text| try w.writeAll(text),
        .changed => |changed| if (changed.keys.len == 0) {
            try w.writeAll("settings: no key changed");
        } else {
            try w.print("settings: {d} changed: ", .{changed.keys.len});
            for (changed.keys, 0..) |key, index| {
                if (index > 0) try w.writeAll(", ");
                try w.writeAll(key);
            }
        },
    }
    const skills = try runner.reload.skills(runner.work);
    try w.print("\nskills: {d} (before: {d})", .{ skills.after, skills.before });
    const checks = try checks_config.load(arena, runner.io, runner.checks_files);
    if (checks.problems.len > 0) try w.print("\n{s}", .{checks.problems});
    try runner.reload_plugins(arena, w);
    runner.mcp_reload = true;
    try w.writeAll("\nMCP servers: reload at the start of the next turn");
    return out.written();
}

/// The plugins line of reload_settings{}: the plugins loaded and unloaded, the count active,
/// and the error of a set that did not load (the old set stays).
fn reload_plugins(runner: *Runner, arena: std.mem.Allocator, w: *std.Io.Writer) !void {
    const host = runner.plugins orelse return w.writeAll("\nplugins: off");
    const before = try plugin_ids(arena, host);
    var refused: Host.Diagnostics = .{};
    const failure: ?[]const u8 = if (host.reload(arena, &refused)) null else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| try Host.describe(arena, refusal, refused),
    };
    const after = try plugin_ids(arena, host);
    try w.writeAll("\nplugins:");
    try write_missing(w, " loaded ", after, before);
    try write_missing(w, " unloaded ", before, after);
    try w.print(" active: {d}", .{after.len});
    if (failure) |text| try w.print(
        "\nplugins: error ({s}): {s}; the previous set stays",
        .{ host.plugins_dir, text },
    );
}

/// The ids of the active plugins, in id order.
fn plugin_ids(arena: std.mem.Allocator, host: *Host) error{OutOfMemory}![]const []const u8 {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    const ids = try arena.alloc([]const u8, host.active.len);
    for (host.active, ids) |package, *id| id.* = try arena.dupe(u8, package.manifest.id);
    return ids;
}

/// `LABEL a, b;` of the ids of `from` that `other` lacks; nothing when there are none.
fn write_missing(
    w: *std.Io.Writer,
    label: []const u8,
    from: []const []const u8,
    other: []const []const u8,
) std.Io.Writer.Error!void {
    var count: u32 = 0;
    for (from) |id| {
        if (contains_text(other, id)) continue;
        try w.writeAll(if (count == 0) label else ", ");
        try w.writeAll(id);
        count += 1;
    }
    if (count > 0) try w.writeByte(';');
}

fn contains_text(items: []const []const u8, text: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

/// A roots file in the settings that no shell protected at session start is not used: the
/// default roots files are in force. One `status.updated` warning names it, once per path.
fn warn_roots_file(runner: *Runner, arena: std.mem.Allocator) !void {
    const file = try layers.library_roots_file(arena, &runner.settings.stack);
    if (try runner.policy.allows_roots_file(arena, file)) {
        runner.roots_file_warned_len = 0;
        return;
    }
    const size = @min(file.len, runner.roots_file_warned.len);
    const warned = runner.roots_file_warned[0..runner.roots_file_warned_len];
    if (std.mem.eql(u8, warned, file[0..size])) return;
    @memcpy(runner.roots_file_warned[0..size], file[0..size]);
    runner.roots_file_warned_len = size;
    const folder = try std.fs.path.join(arena, &.{ runner.root, ".ymir", "roots.d" });
    const text = try arena.print("roots_file: {s} is not in use; the default roots files are " ++
        "in force. The shell sandbox did not protect it at session start. Use the roots file " ++
        "that the session started with, or a file in {s}{c}.", .{ file, folder, std.fs.path.sep });
    _ = try runner.publish(.@"status.updated", runner
        .turn_or_null(), null, null, protocol.StatusUpdatedData{
        .busy = runner.busy(),
        .status_line = text,
        .@"x-ymir/status_key" = "roots_file",
        .@"x-ymir/level" = .warning,
    }, null);
}

/// A hand edit: when a file's modification time or size moved since the set in force was
/// read, the checked reload runs. A refused edit keeps the set in force and names each bad
/// file and its error once, in a `status.updated` warning.
fn refresh_settings(runner: *Runner, arena: std.mem.Allocator) !void {
    const now = try files.stamps_of(runner.io, std.Io.Dir.cwd(), runner.settings_files);
    if (files.stamps_equal(&now, &runner.settings.raw.stamps)) return;
    if (runner.refused_stamps) |*refused| {
        if (files.stamps_equal(&now, refused)) return;
    }
    switch (try runner.reload_checked(arena)) {
        .changed => {},
        .refused => |text| _ = try runner.publish(.@"status.updated", runner
            .turn_or_null(), null, null, protocol.StatusUpdatedData{
            .busy = runner.busy(),
            .status_line = text,
            .@"x-ymir/status_key" = "settings",
            .@"x-ymir/level" = .warning,
        }, null),
    }
}

/// Updates the subagent's authoritative model (`provider/id`) read from `project.db`.
pub fn set_subagent_model(runner: *Runner, model: []const u8) void {
    runner.subagent_model = model;
}

pub const SwitchBackendError = error{ OutOfMemory, WriteFailed } ||
    @import("../store/sqlite.zig").Error;

/// Switches the session's active backend to `target` and persists `BACKEND_KEY` in session.db.
pub fn switch_backend_to(
    runner: *Runner,
    arena: std.mem.Allocator,
    target: Backend,
) SwitchBackendError!void {
    if (runner.busy() or runner.backend == .fake or target == .fake) return;
    if (!runner.backend_sink.can_switch()) return;
    if (target == runner.backend) return;
    try runner.store_setting_row(arena, BACKEND_KEY, @tagName(target));
    runner.backend = target;
    runner.backend_sink.switch_backend(target);
}

/// The `model` setting in force as `provider/id`; empty when none is set.
fn model_in_force(runner: *Runner, arena: std.mem.Allocator) ![]const u8 {
    if (runner.subagent and runner.subagent_model.len > 0) return runner.subagent_model;
    const value = try layers.merge(arena, &runner.settings.stack, "model");
    const text = value.value orelse return "";
    return layers.plain_string(text) orelse "";
}

fn settings_read(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.SettingsReadParams, arena, message) orelse return;
    try runner.refresh_settings(arena);
    const loaded = &runner.settings;
    var out: std.ArrayList(protocol.SettingValue) = .empty;
    if (params.scope) |scope| {
        var members: std.ArrayList(layers.Member) = .empty;
        if (scope == .default) {
            for (table.SETTINGS) |setting| {
                if (setting.default.len > 0) try members.append(
                    arena,
                    .{ .key = setting.name, .value = setting.default },
                );
            }
        } else {
            const layer: table.Layer = switch (scope) {
                .default => unreachable,
                .global => .global,
                .project_shared => .project_shared,
                .project => .project,
                .session => .session,
            };
            try members.appendSlice(arena, loaded.stack.get(layer).members);
        }
        std.mem.sort(layers.Member, members.items, {}, struct {
            fn less(_: void, a: layers.Member, b: layers.Member) bool {
                return std.mem.order(u8, a.key, b.key) == .lt;
            }
        }.less);
        for (members.items) |member| {
            if (!wanted(params.keys, member.key)) continue;
            // The create-only key is never a setting: a layer file that holds it is refused.
            try out.append(
                arena,
                .{ .key = member.key, .value = .{ .json = member.value }, .scope = scope },
            );
        }
    } else {
        const values = try layers.merge_all(arena, &loaded.stack);
        for (values) |value| {
            if (!wanted(params.keys, value.key)) continue;
            var chain: std.ArrayList(protocol.SettingLayerValue) = .empty;
            for (std.enums.values(table.Layer)) |layer| {
                const text = value.chain.get(layer) orelse continue;
                try chain.append(arena, .{
                    .scope = api_layer(layer),
                    .value = .{ .json = text },
                    .refused = value.refused.contains(layer),
                });
            }
            if (value.value == null and chain.items.len == 0) continue;
            try out.append(arena, .{
                .key = value.key,
                .value = raw_or_null(value.value),
                .scope = api_layer(value.from),
                .chain = chain.items,
            });
        }
    }
    try runner.reply(message.id, protocol.SettingsReadResult{ .settings = out.items });
}

/// `settings/schema`: each key of the settings table with its JSON type, the layers that may
/// set it, its default, and its allowed choices for closed-set settings.
fn settings_schema(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    try runner.reply(message.id, protocol.SettingsSchemaResult{ .settings = &SETTINGS_SCHEMA });
}

fn settings_write(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    caller: Caller,
) !void {
    const params = try runner.params_of(protocol.SettingsWriteParams, arena, message) orelse return;
    if (params.scope != .session and !caller.drives()) {
        var rpc_error = errors.rpc_error(.forbidden, "project and global settings need admin");
        rpc_error.data.?.need = .admin;
        return runner.reply_error(message.id, rpc_error);
    }
    var pairs: std.ArrayList(files.Pair) = .empty;
    if (params.values.json.len > 0) {
        switch (try files.parse_members(arena, params.values.json)) {
            .failed => return runner.reply_kind(
                message.id,
                .invalid_params,
                "values: an object of key to value (null removes)",
            ),
            .members => |members| {
                if (members.len == 0) return runner.reply_kind(
                    message.id,
                    .invalid_params,
                    "values: an object of key to value (null removes)",
                );
                for (members) |member| try pairs.append(
                    arena,
                    .{ .key = member.key, .value = member.value },
                );
            },
        }
    } else if (params.key.len > 0) {
        const value = if (params.value.json.len == 0) "null" else params.value.json;
        try pairs.append(arena, .{ .key = params.key, .value = value });
    } else {
        return runner.reply_kind(
            message.id,
            .invalid_params,
            "values (or key and value): the settings to write",
        );
    }
    if (pairs.items.len == 1 and std.mem.eql(u8, pairs.items[0].key, START_KEY)) {
        return runner.start_write(
            arena,
            message,
            params.scope,
            pairs.items[0].value,
            caller.author,
        );
    }
    const layer = write_layer(params.scope);
    for (pairs.items) |*pair| {
        if (pair.value) |text| {
            if (std.mem.eql(u8, text, "null")) pair.value = null;
        }
        if (table.is_own_key(pair.key)) {
            return runner.reply_kind(
                message.id,
                .setting_scope,
                try arena.print("{s}: the runner's own key", .{pair.key}),
            );
        }
        // Compact once: the file, the set in force and the event take this text. A text that
        // does not compact is not JSON, so only a known setting's value needs its check.
        var check = try layers.write_check(arena, layer, pair.key, null);
        if (check == .ok) {
            if (pair.value) |text| {
                if (files.compact(arena, text)) |compact_text| {
                    pair.value = compact_text;
                    if (table.find(pair.key) != null)
                        check = try layers.write_check(arena, layer, pair.key, compact_text);
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => check = .bad_value,
                }
            }
        }
        if (check == .ok) continue;
        if (check == .bad_value) {
            const value = pair.value orelse "null";
            if (table.key_of(pair.key)) |key| switch (key) {
                .mode => return runner.reply_kind(
                    message.id,
                    .invalid_params,
                    try arena.print(
                        "unknown security mode {s} (read-only, ask, auto or full)",
                        .{value},
                    ),
                ),
                .strategies, .strategy_trial, .subagent_routes => {
                    var refusal: std.Io.Writer.Allocating = .init(arena);
                    try layers.write_refusal(&refusal.writer, layer, pair.key, check);
                    return runner.reply_kind(message.id, .invalid_params, refusal.written());
                },
                else => {},
            };
            return runner.reply_kind(
                message.id,
                .invalid_params,
                try arena.print("{s}: not a valid value: {s}", .{ pair.key, value }),
            );
        }
        if (check == .scope) {
            // src/runner/settings.odin:248.
            return runner.reply_kind(message.id, .setting_scope, try arena.print(
                "{s}: not a {t} setting",
                .{ pair.key, params.scope },
            ));
        }
        var text: std.Io.Writer.Allocating = .init(arena);
        try layers.write_refusal(&text.writer, layer, pair.key, check);
        return runner.reply_kind(message.id, .invalid_params, text.written());
    }
    switch (try runner.store_settings(arena, params.scope, pairs.items, caller.author)) {
        .refused => |refused| return runner.reply_kind(message.id, refused.kind, refused.text),
        .seq => |seq| {
            try runner.move_on_pick(arena, params.scope, pairs.items);
            return runner.reply(
                message.id,
                protocol.SettingsWriteResult{ .rev = runner.settings_rev, .seq = seq },
            );
        },
    }
}

const StartValue = struct {
    env: std.json.Value = .null,
    model: ?[]const u8 = null,
    fallback: ?[]const u8 = null,
};

/// x-ymir/start: the client's start settings. `env` goes to the session's next shells.
/// `fallback` runs, with a warning
/// notice, when the agent cannot run `model` (or the model that it is set to run). A session
/// with no `model` setting keeps the model as its own. The value stays in no file and no
/// event: `env` can hold credentials. This runner does not apply `thinking`.
fn start_write(
    runner: *Runner,
    arena: std.mem.Allocator,
    message: envelope.Message,
    scope: protocol.WriteScope,
    text: ?[]const u8,
    author: protocol.Author,
) !void {
    const bad = "value: the session's start settings (an object, scope session)";
    if (scope != .session) return runner.reply_kind(message.id, .invalid_params, bad);
    const start = std.json.parseFromSliceLeaky(
        StartValue,
        arena,
        text orelse "null",
        .{ .ignore_unknown_fields = true },
    ) catch {
        return runner.reply_kind(message.id, .invalid_params, bad);
    };
    if (start.env == .object)
        if (runner.shells) |shells| try start_env(arena, shells, start.env.object);
    var model = start.model orelse "";
    const fallback = start.fallback orelse "";
    const current = if (model.len > 0) model else try runner.agent.selected(arena);
    if (fallback.len > 0 and !std.mem.eql(u8, fallback, current) and
        !try runner.agent.usable(arena, current) and try runner.agent.usable(arena, fallback))
    {
        try runner.publish_warning(try arena.print(
            "{s} is not available here: this session runs {s}",
            .{ current, fallback },
        ));
        model = fallback;
    }
    const slash = std.mem.findScalar(u8, model, '/') orelse 0;
    if (slash > 0 and runner.settings.stack.get(.session).get("model") == null) {
        var value: std.Io.Writer.Allocating = .init(arena);
        try codec.write_string(&value.writer, model);
        const pairs = [_]files.Pair{.{ .key = "model", .value = value.written() }};
        switch (try runner.store_settings(arena, .session, &pairs, author)) {
            .refused => |refused| return runner.reply_kind(message.id, refused.kind, refused.text),
            .seq => {},
        }
    }
    runner.settings_rev += 1;
    try runner.reply(
        message.id,
        protocol.SettingsWriteResult{ .rev = runner.settings_rev, .seq = runner.writer.last_seq },
    );
}

/// Sets x-ymir/start's `env` in the shells: a string sets a name, null unsets it. A name
/// that may hold a credential is not the client's to set; a name the host set stays.
fn start_env(arena: std.mem.Allocator, shells: *Procs, env: std.json.ObjectMap) !void {
    var changes: std.ArrayList(Procs.EnvChange) = .empty;
    var entries = env.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        if (name.len == 0 or start_env_secret(name)) continue;
        const host_set = if (shells.env_get(name)) |value| value.len > 0 else false;
        if (start_env_host_owned(name) and host_set) continue;
        switch (entry.value_ptr.*) {
            .string => |value| try changes.append(arena, .{ .name = name, .value = value }),
            .null => try changes.append(arena, .{ .name = name, .value = null }),
            else => {},
        }
    }
    if (changes.items.len > 0) try shells.set_env(changes.items);
}

/// A warning notice item, in the running turn when one runs.
fn publish_warning(runner: *Runner, text: []const u8) !void {
    var id_buffer: [ID_BYTES]u8 = undefined;
    const id = runner.new_id(&id_buffer, "i");
    var time_buffer: [24]u8 = undefined;
    const Item = protocol.ItemOf(protocol.NoticeData);
    const item: Item = .{
        .id = id,
        .turn = runner.turn.items,
        .kind = .notice,
        .status = .completed,
        .at = runner.now_text(&time_buffer),
        .data = .{ .level = .warning, .text = text },
    };
    _ = try runner.publish(.@"item.completed", runner.turn_or_null(), id, null, item, item);
}

/// An idle runner puts the `model` setting in force before a reply that shows the agent's
/// model: the reply shows the model of the next turn, also one that `x-ymir/start` set.
/// Routes the idle session to the backend of `model` when unified switching is enabled.
fn switch_backend_for_model(runner: *Runner, arena: std.mem.Allocator, model: []const u8) !void {
    if (runner.busy() or runner.backend == .fake or model.len == 0) return;
    if (!runner.backend_sink.can_switch()) return;
    const target = runner.backend_sink.target_backend(model) orelse return;
    try runner.switch_backend_to(arena, target);
}

fn select_idle(runner: *Runner, arena: std.mem.Allocator) !void {
    if (runner.busy()) return;
    const model = try runner.model_in_force(arena);
    try runner.switch_backend_for_model(arena, model);
    try runner.agent.select_model(model);
}

/// A claude-code session that no turn has started yet, with a sink to move it: it can still
/// move to ymir's agent.
fn cold_claude(runner: *const Runner) bool {
    if (runner.backend != .@"claude-code") return false;
    if (runner.turns > 0) return false;
    return runner.backend_sink.can_move();
}

/// `value` (a setting's JSON text; null: removed) names a model of the Claude subscription's
/// published list.
fn subscription_model(
    runner: *Runner,
    arena: std.mem.Allocator,
    value: ?[]const u8,
) error{OutOfMemory}!bool {
    const text = value orelse return false;
    const model = layers.plain_string(text) orelse return false;
    if (!std.mem.startsWith(u8, model, SUBSCRIPTION_PROVIDER ++ "/")) return false;
    return agent_module.listed(try runner.backend_sink.native_models(arena), model);
}

/// After a stored settings/write: when unified backend switching is enabled, any `model` write
/// routes the idle session to the target backend (even after `turns > 0`) and persists
/// `BACKEND_KEY`. Otherwise preserves the legacy cold claude-code move to ymir on an explicit
/// session pick of a listed Claude subscription model.
fn move_on_pick(
    runner: *Runner,
    arena: std.mem.Allocator,
    scope: protocol.WriteScope,
    pairs: []const files.Pair,
) !void {
    if (runner.backend_sink.can_switch() and runner.backend != .fake) {
        const has_model = for (pairs) |pair| {
            if (std.mem.eql(u8, pair.key, "model")) break true;
        } else false;
        if (!has_model) return;
        const model = try runner.model_in_force(arena);
        try runner.switch_backend_for_model(arena, model);
        return;
    }
    if (scope != .session or !runner.cold_claude()) return;
    const picked = for (pairs) |pair| {
        if (std.mem.eql(u8, pair.key, "model")) {
            break try runner.subscription_model(arena, pair.value);
        }
    } else false;
    if (!picked) return;
    try runner.store_setting_row(arena, BACKEND_KEY, @tagName(Backend.ymir));
    runner.backend = .ymir;
    runner.backend_sink.to_ymir();
}

fn model_info_of(
    arena: std.mem.Allocator,
    model: agent_module.Model,
) error{OutOfMemory}!protocol.ModelInfo {
    var efforts: []const protocol.ModelEffort = &.{};
    const count = model.efforts.count();
    if (count > 0) {
        const list = try arena.alloc(protocol.ModelEffort, count);
        var it = model.efforts.iterator();
        var index: usize = 0;
        while (it.next()) |effort| : (index += 1) list[index] = effort;
        efforts = list;
    }
    return .{
        .provider = model.provider,
        .id = model.id,
        .name = model.name,
        .context_window = model.context_window,
        .efforts = efforts,
        .default_effort = model.default_effort,
        .hidden = model.hidden,
        .origin = model.origin,
    };
}

/// model/list: the models that the agent lists, and the model that it runs.
fn model_list(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    try runner.signin_sync(arena);
    try runner.select_idle(arena);
    var models: std.ArrayList(protocol.ModelInfo) = .empty;
    for (try runner.agent.models(arena)) |model| {
        try models.append(arena, try model_info_of(arena, model));
    }
    // A cold child session can offer the live subscription catalog for an explicit pick.
    const has_subscription = for (models.items) |model| {
        if (std.mem.eql(u8, model.provider, SUBSCRIPTION_PROVIDER)) break true;
    } else false;
    if (runner.cold_claude() and !has_subscription) {
        for (try runner.backend_sink.native_models(arena)) |model| {
            if (!std.mem.eql(u8, model.provider, SUBSCRIPTION_PROVIDER)) continue;
            try models.append(arena, try model_info_of(arena, model));
        }
    }
    const shown = try runner.shown_model(arena);
    const of = shown.stats;
    const subscription = std.mem.eql(u8, of.provider, SUBSCRIPTION_PROVIDER) or
        std.mem.eql(u8, of.provider, ChatgptSignin.PROVIDER);
    if (of.provider.len > 0 and of.model.len > 0 and (shown.usable or !subscription)) {
        const listed = for (models.items) |model| {
            if (std.mem.eql(u8, model.provider, of.provider) and
                std.mem.eql(u8, model.id, of.model)) break true;
        } else false;
        if (!listed) try models.append(arena, .{
            .provider = of.provider,
            .id = of.model,
            .name = of.model,
            .context_window = @intCast(of.context_window),
        });
    }
    for (models.items) |*model| {
        if (model.context_window == 0) model.context_window = descriptor_module.WINDOW_DEFAULT;
    }
    const agent_catalogs = try runner.agent.catalogs(arena);
    const catalogs = try arena.alloc(protocol.CatalogInfo, agent_catalogs.len);
    for (agent_catalogs, catalogs) |cat, *out| out.* = .{
        .provider = cat.provider,
        .origin = cat.origin,
        .age_s = cat.age_s,
        .failure = cat.failure,
    };
    try runner.reply(message.id, protocol.ModelListResult{
        .models = models.items,
        .catalogs = catalogs,
    });
}

const CredentialStrategy = @import("../plugin/descriptor.zig").CredentialStrategy;

fn subscription_enabled(runner: *const Runner, id: []const u8) ?CredentialStrategy {
    return subscription_of(runner.plugins, id);
}

/// The credential strategy of the enabled provider plugin `id`; null: no enabled plugin
/// publishes it.
pub fn subscription_of(plugins: ?*Host, id: []const u8) ?CredentialStrategy {
    const host = plugins orelse return null;
    for (host.registry.entries, 0..) |entry, index| {
        if (entry.descriptor != .provider) continue;
        const provider = entry.descriptor.provider;
        if (!std.mem.eql(u8, provider.id, id)) continue;
        if (!host.provider_available(host.provider_link(index).owner)) return null;
        return provider.credential_strategy;
    }
    return null;
}

fn subscription_key(strategy: CredentialStrategy) []const u8 {
    return switch (strategy) {
        .@"claude-subscription" => @import("claude_login.zig").TOKEN_ENV,
        .@"chatgpt-oauth" => @import("chatgpt_login.zig").ACCESS_ENV,
        .@"codex-oauth" => CodexLogin.TOKEN_ENV,
    };
}

/// `x-ymir/providers/list`: public providers and enabled subscription account controls.
fn providers_list(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    const keys = runner.keys orelse
        return runner.reply_unsupported(message.id, message.method, "no provider keys here");
    try runner.signin_sync(arena);
    var list = try providers_of(arena, runner.provider_sources(keys));
    const now_ns = runner.clock.monotonic_ns();
    if (!@import("builtin").is_test) {
        if (runner.claude_status_cache.get(now_ns)) |cached| {
            list.claude = cached;
        } else {
            const fresh = try provider_check.claude_status(arena, runner.io, keys.shell);
            runner.claude_status_cache.put(now_ns, fresh);
            list.claude = fresh;
        }
    } else {
        list.claude = try provider_check.claude_status(arena, runner.io, keys.shell);
    }
    try runner.reply(message.id, list);
}

/// `x-ymir/providers/key`: writes or removes a provider's key in ymir's env file.
/// The next model selection reads it; the reply is the new list.
fn provider_key(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XProviderKeyParams, arena, message) orelse
        return;
    const keys = runner.keys orelse
        return runner.reply_unsupported(message.id, message.method, "no provider keys here");
    const sources = runner.provider_sources(keys);
    const outcome = try provider_key_set(arena, sources, params.provider, params.key);
    try runner.reply_outcome(message.id, outcome);
}

fn reply_outcome(runner: *Runner, id: codec.Raw, outcome: KeyOutcome) !void {
    switch (outcome) {
        .list => |list| try runner.reply(id, list),
        .models => |models| try runner.reply(id, models),
        .refused => |refused| try runner.reply_path(id, refused.path, refused.text),
        .failed => |text| try runner.reply_kind(id, .internal, text),
    }
}

/// `x-ymir/providers/models`: "Refresh models" of a provider whose API lists its models.
fn provider_models(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XProviderModelsParams, arena, message) orelse
        return;
    const keys = runner.keys orelse
        return runner.reply_unsupported(message.id, message.method, "no provider keys here");
    const sources = runner.provider_sources(keys);
    try runner.reply_outcome(message.id, try provider_models_get(arena, sources, params.provider));
}

/// The list of `provider`'s API, read with its key. A provider with no list here or with no
/// key is refused at `provider`; no list gives the published models and the reference's text.
pub fn provider_models_get(
    arena: std.mem.Allocator,
    sources: ProviderSources,
    provider: []const u8,
) error{OutOfMemory}!KeyOutcome {
    const no_list: KeyOutcome =
        .{ .refused = .{ .path = "provider", .text = "this provider has no model list" } };
    if (!api_catalog.managed(provider)) return no_list;
    const login = api_catalog.Login.of(provider);
    var key_env: []const u8 = undefined;
    var url: []const u8 = undefined;
    if (login) |route| {
        key_env = route.key_env();
        url = route.url();
    } else {
        const descriptor = descriptor_module.find(provider) orelse return no_list;
        key_env = descriptor.key_env;
        url = try api_catalog.models_url(arena, descriptor.base_url);
    }
    var key = sources.keys.env.get(key_env) orelse "";
    var no_key_text: []const u8 = if (login == .codex)
        CodexLogin.Failure.unavailable.text()
    else
        "this provider has no key";
    if (key.len == 0 and login == .codex and
        subscription_of(sources.plugins, provider) == .@"codex-oauth")
    {
        if (sources.codex_login) |codex| switch (try codex.credential(arena, .none)) {
            .token => |token| key = token,
            .failure => |failure| no_key_text = failure.text(),
        };
    }
    if (key.len == 0 or !provider_check.secret_ok(key)) {
        return .{ .refused = .{ .path = "provider", .text = no_key_text } };
    }
    const headers = if (login) |route| try route.headers(arena, key) else &.{};
    var listed: []const api_catalog.Listed = &.{};
    if (try api_catalog.fetch(arena, sources.transport, url, key, headers)) |body| {
        listed = try api_catalog.parse(arena, provider, body);
    }
    if (sources.catalogs_dir.len > 0) {
        if (sources.io) |io| {
            const lock_now = std.Io.Clock.real.now(io).toMilliseconds();
            const now_ms = if (sources.clock) |clock| clock.wall_ms() else lock_now;
            if (login == .codex) {
                const entries = try arena.alloc(model_catalog.Entry, listed.len);
                for (listed, entries) |model, *entry| entry.* = .{
                    .id = model.id,
                    .name = model.name,
                    .window = model.window,
                };
                _ = try codex_catalog.save_http_entries(
                    arena,
                    io,
                    sources.catalogs_dir,
                    key,
                    entries,
                    now_ms,
                    lock_now,
                );
            } else if (std.mem.eql(u8, provider, api_catalog.OPENAI_ROUTE)) {
                _ = try api_catalog.save_openai_entries(
                    arena,
                    io,
                    sources.catalogs_dir,
                    key,
                    listed,
                    now_ms,
                    lock_now,
                );
            }
        }
    }
    var message: []const u8 = "";
    if (listed.len == 0) {
        listed = api_catalog.fallback(provider);
        message = api_catalog.UNAVAILABLE;
    }
    const models = try arena.alloc(protocol.ModelInfo, listed.len);
    for (listed, models) |model, *out| out.* = .{
        .provider = provider,
        .id = model.id,
        .name = model.name,
        .context_window = if (model.window > 0) model.window else descriptor_module.WINDOW_DEFAULT,
    };
    return .{ .models = .{ .models = models, .message = message } };
}

/// Where the Providers list reads from: the env file's keys, the provider plugins and the
/// ChatGPT sign-in of this process.
pub const ProviderSources = struct {
    keys: *provider_keys.Keys,
    plugins: ?*Host,
    signin: ?*ChatgptSignin = null,
    /// The Codex CLI login: used for `openai-codex` when no env token is set.
    codex_login: ?*CodexLogin = null,
    /// The ChatGPT row signs in in the browser (`x-ymir/providers/signin`).
    sign_in: bool,
    /// Sends the check of a key; null: no check can go out.
    transport: ?provider_check.Transport = null,
    /// Shared model catalog folder; empty skips cache persistence.
    catalogs_dir: []const u8 = "",
    io: ?std.Io = null,
    clock: ?Clock = null,
};

/// How a key change of `x-ymir/providers/key` ends.
pub const KeyOutcome = union(enum) {
    /// The new list.
    list: protocol.XProvidersResult,
    /// An `invalid_params` refusal of the member `path`.
    refused: struct { path: []const u8, text: []const u8 },
    /// An `internal` error: the env file did not change.
    failed: []const u8,
    /// `x-ymir/providers/models`: the provider's list.
    models: protocol.XProviderModelsResult,
};

/// Writes or removes (`key` null) the key of `provider` in ymir's env file.
pub fn provider_key_set(
    arena: std.mem.Allocator,
    sources: ProviderSources,
    provider: []const u8,
    key: ?[]const u8,
) error{OutOfMemory}!KeyOutcome {
    const key_env = if (descriptor_module.find(provider)) |descriptor|
        descriptor.key_env
    else if (subscription_of(sources.plugins, provider)) |strategy|
        subscription_key(strategy)
    else
        return .{ .refused = .{ .path = "provider", .text = "provider is not available" } };
    if (key_env.len == 0) {
        return .{ .refused = .{ .path = "provider", .text = "this provider takes no key" } };
    }
    var message: []const u8 = provider_check.REMOVED;
    if (key) |text| {
        if (!provider_keys.valid_key(text)) return .{ .refused = .{
            .path = "key",
            .text = "one line of printable ASCII with no space or quote",
        } };
        message = provider_check.UNCHECKED;
        // The provider answers first: a key it refuses is not saved.
        if (provider_check.verify_of(provider)) |verify| {
            const code = try provider_check.check(
                arena,
                sources.transport,
                verify.url,
                text,
                verify.header,
            );
            if (!provider_check.passed(code)) return .{ .refused = .{
                .path = "key",
                .text = try arena.print(provider_check.REFUSED, .{&code}),
            } };
            message = provider_check.CHECKED;
        }
    }
    sources.keys.set(arena, key_env, key) catch |err| {
        return .{ .failed = try key_error_text(arena, sources.keys, err) };
    };
    var list = try providers_of(arena, sources);
    list.message = message;
    return .{ .list = list };
}

/// `x-ymir/providers/custom`: adds, changes or removes a custom OpenAI-compatible provider in
/// ymir's env file. The reply is the new list.
fn provider_custom(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XProviderCustomParams, arena, message) orelse
        return;
    const keys = runner.keys orelse
        return runner.reply_unsupported(message.id, message.method, "no provider keys here");
    const change: CustomChange = .{
        .name = params.name,
        .url = params.url,
        .key = params.key,
        .models = params.models,
        .remove = params.remove,
    };
    const outcome = try provider_custom_set(arena, runner.provider_sources(keys), change);
    try runner.reply_outcome(message.id, outcome);
}

/// A change of `x-ymir/providers/custom`.
pub const CustomChange = struct {
    name: []const u8,
    url: []const u8 = "",
    key: []const u8 = "",
    models: []const u8 = "",
    remove: bool = false,
};

/// The most bytes of a custom provider's name.
const CUSTOM_NAME_BYTES_MAX = 64;

/// Saves a custom provider once `<url>/models` answers with its key, or removes its variables
/// (`remove`). The steps and texts of the reference's custom form (odin/ymir a0301b53d,
/// src/gui/app_providers.odin:836-862, 470-479, 868-872).
pub fn provider_custom_set(
    arena: std.mem.Allocator,
    sources: ProviderSources,
    change: CustomChange,
) error{OutOfMemory}!KeyOutcome {
    const space = " \t\r\n";
    const name = std.mem.trim(u8, change.name, space);
    if (name.len == 0 or name.len > CUSTOM_NAME_BYTES_MAX) {
        return .{ .refused = .{ .path = "name", .text = "a name of 1 to 64 bytes" } };
    }
    const names = [3][]const u8{
        try provider_check.custom_var(arena, name, "URL"),
        try provider_check.custom_var(arena, name, "KEY"),
        try provider_check.custom_var(arena, name, "MODELS"),
    };
    var message: []const u8 = provider_check.REMOVED;
    var values = [3]?[]const u8{ null, null, null };
    if (!change.remove) {
        const url = std.mem.trimEnd(u8, std.mem.trim(u8, change.url, space), "/");
        if (url.len == 0) return .{ .refused = .{ .path = "url", .text = "a base URL" } };
        const key = std.mem.trim(u8, change.key, space);
        const models = std.mem.trim(u8, change.models, space);
        const fits = url.len <= provider_keys.KEY_BYTES_MAX and
            key.len <= provider_keys.KEY_BYTES_MAX and
            models.len <= provider_keys.KEY_BYTES_MAX;
        if (!fits or !provider_check.secret_ok(key) or !provider_check.secret_ok(url) or
            !provider_check.secret_ok(models))
        {
            return .{ .refused = .{
                .path = "key",
                .text = try arena.print(provider_check.REFUSED, .{"?"}),
            } };
        }
        const models_url = try std.mem.concat(arena, u8, &.{ url, "/models" });
        const code = try provider_check.check(arena, sources.transport, models_url, key, .bearer);
        if (!provider_check.passed(code)) return .{ .refused = .{
            .path = "url",
            .text = try arena.print(provider_check.REFUSED, .{&code}),
        } };
        values = .{ url, key, models };
        message = provider_check.CHECKED;
    }
    var changes: [3]env_file.Change = undefined;
    for (names, values, &changes) |variable, value, *out| {
        out.* = .{ .name = variable, .value = value };
    }
    sources.keys.write(arena, &changes) catch |err| {
        return .{ .failed = try key_error_text(arena, sources.keys, err) };
    };
    var list = try providers_of(arena, sources);
    list.message = message;
    return .{ .list = list };
}

fn provider_sources(runner: *Runner, keys: *provider_keys.Keys) ProviderSources {
    return .{
        .keys = keys,
        .plugins = runner.plugins,
        .signin = runner.signin,
        .codex_login = runner.codex_login,
        .sign_in = runner.signin != null,
        .transport = runner.key_check,
        .catalogs_dir = runner.catalogs_dir,
        .io = runner.io,
        .clock = runner.clock,
    };
}

/// `x-ymir/providers/signin`: starts or cancels the ChatGPT sign-in in the browser, or signs
/// out (the login's names leave ymir's env file). A started sign-in gives the URL that the
/// client opens; `x-ymir/providers/list` shows its state until it ends.
fn provider_signin(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    const params = try runner.params_of(protocol.XProviderSigninParams, arena, message) orelse
        return;
    const keys = runner.keys orelse
        return runner.reply_unsupported(message.id, message.method, "no provider keys here");
    const signin = runner.signin orelse
        return runner.reply_unsupported(message.id, message.method, "no sign-in here");
    if (!std.mem.eql(u8, params.provider, ChatgptSignin.PROVIDER)) {
        return runner.reply_path(message.id, "provider", "this provider has no sign-in here");
    }
    if (params.action == .sign_in) {
        if (runner.subscription_enabled(params.provider) != .@"chatgpt-oauth")
            return runner.reply_path(message.id, "provider", "provider is not available");
    }
    var url: ?[]const u8 = null;
    switch (params.action) {
        .sign_in => switch (try signin.start(arena)) {
            .url => |link| url = link,
            // The list's sign-in state shows why.
            .failure => {},
        },
        .cancel => signin.stop(),
        .sign_out => {
            signin.reset();
            keys.remove(arena, &ChatgptSignin.KEYS) catch |err| {
                return runner.reply_key_error(arena, message.id, keys, err);
            };
            if (signin.login) |login| login.forget();
        },
    }
    try runner.signin_sync(arena);
    try runner.reply(message.id, protocol.XProviderSigninResult{
        .url = url,
        .list = try providers_of(arena, runner.provider_sources(keys)),
    });
}

/// After a sign-in saved its tokens, the keys read them from ymir's env file again.
fn signin_sync(runner: *Runner, arena: std.mem.Allocator) error{OutOfMemory}!void {
    const signin = runner.signin orelse return;
    const keys = runner.keys orelse return;
    if (signin.take_saved()) try keys.reload(arena, &ChatgptSignin.KEYS);
}

fn reply_key_error(
    runner: *Runner,
    arena: std.mem.Allocator,
    id: codec.Raw,
    keys: *const provider_keys.Keys,
    err: provider_keys.SetError,
) !void {
    return runner.reply_kind(id, .internal, try key_error_text(arena, keys, err));
}

fn key_error_text(
    arena: std.mem.Allocator,
    keys: *const provider_keys.Keys,
    err: provider_keys.SetError,
) error{OutOfMemory}![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileSystem => try std.fmt.allocPrint(arena, "cannot write {s}", .{keys.path}),
        error.LockTimeout => "Could not lock env (timed out)",
        error.LockUnavailable => "Could not lock env (file error)",
    };
}

/// The Providers list: the built-in providers, then each subscription account whose provider
/// plugin is enabled.
pub fn providers_of(
    arena: std.mem.Allocator,
    sources: ProviderSources,
) error{OutOfMemory}!protocol.XProvidersResult {
    const keys = sources.keys;
    const built_in = descriptor_module.BUILT_IN;
    const subscriptions = [_]struct { id: []const u8, name: []const u8 }{
        .{ .id = SUBSCRIPTION_PROVIDER, .name = "Claude Subscription" },
        .{ .id = ChatgptSignin.PROVIDER, .name = "ChatGPT Subscription (direct API)" },
    };
    const listed = try arena.alloc(protocol.XProvider, built_in.len + subscriptions.len);
    for (built_in, listed[0..built_in.len]) |descriptor, *out| out.* = provider_setting(
        keys,
        descriptor.id,
        if (descriptor.name.len > 0) descriptor.name else descriptor.id,
        descriptor.key_env,
        false,
    );
    var count = built_in.len;
    for (subscriptions) |account| {
        const strategy = subscription_of(sources.plugins, account.id) orelse continue;
        listed[count] = provider_setting(
            keys,
            account.id,
            account.name,
            subscription_key(strategy),
            sources.sign_in and strategy == .@"chatgpt-oauth",
        );
        count += 1;
    }
    var signin: protocol.XSignin = .{};
    if (sources.signin) |own| {
        const status = try own.status(arena);
        signin = .{
            .phase = switch (status.phase) {
                .none => .none,
                .waiting => .waiting,
                .signed_in => .signed_in,
                .failed => .failed,
            },
            .message = status.message,
        };
    }
    return .{
        .providers = listed[0..count],
        .env_file = keys.path,
        .signin = signin,
        .custom = try provider_check.custom_of(arena, keys),
    };
}

fn provider_setting(
    keys: *const provider_keys.Keys,
    id: []const u8,
    name: []const u8,
    key_env: []const u8,
    sign_in: bool,
) protocol.XProvider {
    return .{
        .id = id,
        .name = name,
        .key_env = key_env,
        .key = switch (keys.source(key_env)) {
            .none => .none,
            .shell => .shell,
            .file => .file,
        },
        .sign_in = sign_in,
        .verify = provider_check.verify_of(id) != null,
    };
}

/// commands/list: the runner's own commands and the skills that the session sees.
fn commands_list(runner: *Runner, arena: std.mem.Allocator, message: envelope.Message) !void {
    _ = try runner.params_of(protocol.SessionParams, arena, message) orelse return;
    const commands = [_]protocol.CommandInfo{ .{
        .name = MODE_COMMAND[1 .. MODE_COMMAND.len - 1],
        .description = "ymir's own agent: the security mode is enforced here",
        .source = "extension",
    }, .{
        .name = RELOAD_COMMAND[1..],
        .description = "read settings, skills, checks, plugins and MCP servers again",
        .source = "extension",
    } };
    const skills = try skills_module.list(arena, runner.io, runner.work, runner.home);
    if (runner.skills) |context| context.mark_loaded(skills);
    const project_workflows = @import("../workflow/project_workflows.zig");
    const wf_entries = try project_workflows.list_catalog(
        arena,
        runner.io,
        runner.work,
        runner.home,
    );
    const workflows = try arena.alloc(protocol.WorkflowInfo, wf_entries.len);
    for (wf_entries, workflows) |entry, *out_wf| {
        out_wf.* = .{
            .name = entry.name,
            .description = entry.description,
            .when = entry.when,
            .tier = @tagName(entry.tier),
        };
    }
    try runner.reply(
        message.id,
        protocol.CommandsListResult{
            .commands = &commands,
            .skills = skills,
            .workflows = workflows,
        },
    );
}

const Stored = union(enum) {
    /// The seq of the last `settings.updated`, or the last seq when nothing changed.
    seq: i64,
    refused: struct { kind: errors.ErrorKind, text: []const u8 },
};

/// Writes checked `pairs` to the scope's settings file, one `settings.updated` each; values
/// that are already there write nothing. The new set and its policy go in force in one
/// swap. A `mode` pair puts the merged mode in force, also when the file had it: the start
/// may have taken another one (YMIR_SECURITY).
fn store_settings(
    runner: *Runner,
    arena: std.mem.Allocator,
    scope: protocol.WriteScope,
    pairs: []const files.Pair,
    author: protocol.Author,
) !Stored {
    // The key checks came first (settings_write); the reference refuses here, before any
    // write (src/runner/settings.odin:281-282).
    if (scope == .global and !runner.state_db_named) return .{ .refused = .{
        .kind = .unsupported,
        .text = NO_STATE_DB,
    } };
    const layer = write_layer(scope);
    var has_mode = false;
    for (pairs) |pair| {
        switch (table.key_of(pair.key) orelse continue) {
            .mode => has_mode = true,
            else => {},
        }
    }
    const path = runner.settings_files.of(layer) orelse {
        return .{ .refused = .{
            .kind = .unsupported,
            .text = "no settings file of this scope here",
        } };
    };
    for (pairs) |pair| {
        switch (table.key_of(pair.key) orelse continue) {
            .roots_file => {
                const text = pair.value orelse continue;
                const file = std.json.parseFromSliceLeaky([]const u8, arena, text, .{}) catch |err|
                    switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => continue,
                    };
                if (!try runner.policy.allows_roots_file(arena, file)) return .{ .refused = .{
                    .kind = .forbidden,
                    .text = agent_module.PolicySink.ROOTS_FILE_REFUSAL,
                } };
            },
            .strategy_skill => {
                const text = pair.value orelse continue;
                const skill_name = std.json.parseFromSliceLeaky(
                    []const u8,
                    arena,
                    text,
                    .{},
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                const discovered = skills_module.list(
                    arena,
                    runner.io,
                    runner.work,
                    runner.home,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CatalogFull => return .{ .refused = .{
                        .kind = .internal,
                        .text = "strategy_skill: skill catalog is full",
                    } },
                };
                var found = false;
                for (discovered) |info| {
                    if (std.mem.eql(u8, info.name, skill_name)) {
                        found = true;
                        break;
                    }
                }
                if (!found) return .{ .refused = .{
                    .kind = .invalid_params,
                    .text = try arena.print("strategy_skill: unknown skill \"{s}\"", .{skill_name}),
                } };
            },
            else => continue,
        }
    }
    switch (try files.write_checked(
        arena,
        runner.io,
        std.Io.Dir.cwd(),
        path,
        pairs,
        try runner.layer_in_force(layer, path),
    )) {
        .refused => |refusal| return .{ .refused = .{ .kind = .internal, .text = refusal } },
        .unchanged => {
            if (has_mode) try runner.policy.swap(&runner.settings.stack, true);
            return .{ .seq = runner.writer.last_seq };
        },
        .written => |members| try runner.settings_written(layer, path, members, has_mode),
    }
    var seq = runner.writer.last_seq;
    for (pairs) |pair| {
        runner.settings_rev += 1;
        seq = try runner.publish(.@"settings.updated", runner
            .turn_or_null(), null, author, protocol.SettingsUpdatedData{
            .scope = scope,
            .key = pair.key,
            .value = raw_or_null(pair.value),
            .rev = runner.settings_rev,
            .stored = true,
        }, null);
    }
    return .{ .seq = seq };
}

test "runner: usage.summary aggregates scopes, refuses bad enums, and includes limits" {
    const t = std.testing;
    const ymir_db = @import("../store/ymir_db.zig");
    const usage_ledger = @import("../spend/usage_ledger.zig");
    const FakeClock = @import("../clock.zig").FakeClock;

    const FakeLimitReader = struct {
        project: []const u8,
        reads: u32 = 0,
        const vtable: UsageCache.Reader.VTable = .{ .resolve = resolve_fn, .read = read_fn };

        fn reader(self: *@This()) UsageCache.Reader {
            return .{ .context = self, .vtable = &vtable };
        }

        fn resolve_fn(context: *anyopaque, scope: UsageCache.Scope) ?UsageCache.Key {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!std.mem.eql(u8, scope.project_root, self.project)) return null;
            if (std.mem.eql(u8, scope.provider, "prov_a")) {
                return .{
                    .credential = @fromBackingInt(1),
                    .provider = @fromBackingInt(1),
                    .plugin = @fromBackingInt(0),
                };
            }
            return null;
        }

        fn read_fn(
            context: *anyopaque,
            _: UsageCache.Key,
            _: u64,
            buffer: *[UsageSnapshot.RESPONSE_BYTES_MAX]u8,
        ) UsageCache.ReadError!UsageCache.ReadResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.reads += 1;
            const body =
                "{\"version\":1,\"updated_at_ms\":1800000000000," ++
                "\"windows\":[{\"kind\":\"quota\",\"label\":\"5h\",\"used_fraction\":0.25}]}";
            @memcpy(buffer[0..body.len], body);
            return .{ .snapshot = @intCast(body.len) };
        }
    };

    var home = try ymir_db.TestHome.init();
    defer home.deinit();
    var db = try home.open_db();
    defer db.close();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);

    try prices.put_manual(db, t.allocator, .{
        .provider = "prov_a",
        .model = "model_1",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3,\"output\":15,\"cache_read\":0.3}}",
    });
    const now_ms: i64 = 1_800_000_000_000;
    var fake: agent_module.FakeAgent = .init(t.allocator);
    defer fake.deinit();
    var clock: FakeClock = .{};
    clock.set_wall_ms(now_ms);
    var db_pricer: prices.DbPricer = .{ .db = db, .gpa = t.allocator };
    var limit_reader: FakeLimitReader = .{ .project = root };
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();

    var runner = try Runner.open(t.allocator, t.io, &out.writer, .{
        .root = root,
        .launch_folder = root,
        .session = "s_1",
        .agent = fake.agent(),
        .clock = clock.clock(),
        .settings_files = .{},
        .ymir_db = db,
        .pricer = db_pricer.pricer(),
        .usage_reader = limit_reader.reader(),
    });
    defer runner.close();

    const current_project_id = if (runner.project_id.len > 0) runner.project_id else root;
    _ = try usage_ledger.record(db, .{
        .ts_ms = now_ms - 1000,
        .project_id = current_project_id,
        .project_path = root,
        .session_id = "s_1",
        .root_session_id = "s_1",
        .provider = "prov_a",
        .model = "model_1",
        .kind = .conversation,
        .tokens = .{ .input = 100_000, .output = 10_000, .cache_read = 50_000 },
        .dedupe_key = "rpc:1",
    });
    _ = try usage_ledger.record(db, .{
        .ts_ms = now_ms - 500,
        .project_id = current_project_id,
        .project_path = root,
        .session_id = "w_child",
        .root_session_id = "s_1",
        .run_id = "w_child",
        .provider = "prov_b",
        .model = "model_2",
        .kind = .summary,
        .tokens = .{ .input = 10_000, .output = 2_000 },
        .reported_cost_usd = 0.05,
        .dedupe_key = "rpc:2",
    });
    _ = try usage_ledger.record(db, .{
        .ts_ms = now_ms - 250,
        .project_id = "/other/project",
        .project_path = "/other/project",
        .session_id = "s_other",
        .root_session_id = "s_other",
        .provider = "prov_b",
        .model = "model_2",
        .kind = .conversation,
        .tokens = .{ .input = 50_000, .output = 5_000 },
        .reported_cost_usd = 0.10,
        .dedupe_key = "rpc:3",
    });

    // Global default scope includes all 3 records plus provider limits for prov_a.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":3") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"cache_savings\":0.135") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"other\":0.05") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"limits\":[{\"provider\":\"prov_a\"") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"used_fraction\":0.25") != null);

    // Session scope with include_subagents=true vs false.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"session\",\"include_subagents\":true}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":2") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"session\",\"include_subagents\":false}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":1") != null);

    // Project scope defaults to runner's current project (2 records, excludes /other/project).
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"project\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":2") != null);

    // Local caller can inspect another project or session explicitly.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"project\"," ++
            "\"project_id\":\"/other/project\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":1") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"session\"," ++
            "\"session_id\":\"s_other\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":1") != null);

    // Remote caller is refused global scope (both default and explicit) and foreign ids.
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"author\":{\"id\":\"u\",\"name\":\"U\"," ++
            "\"via\":\"link:remote\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"global\"," ++
            "\"author\":{\"id\":\"u\",\"name\":\"U\",\"via\":\"link:remote\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":52,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"project\"," ++
            "\"project_id\":\"/other/project\"," ++
            "\"author\":{\"id\":\"u\",\"name\":\"U\",\"via\":\"link:remote\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":53,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"session\"," ++
            "\"session_id\":\"s_other\"," ++
            "\"author\":{\"id\":\"u\",\"name\":\"U\",\"via\":\"link:remote\"}}}",
    }) |req| {
        out.clearRetainingCapacity();
        try runner.handle_line(req);
        try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"forbidden\"") != null);
    }

    // Remote caller can read its own session and project scopes with empty limits.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":54,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"session\"," ++
            "\"author\":{\"id\":\"u\",\"name\":\"U\",\"via\":\"link:remote\"}}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":2") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"limits\":[]") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":55,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"project\"," ++
            "\"author\":{\"id\":\"u\",\"name\":\"U\",\"via\":\"link:remote\"}}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"records\":2") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"limits\":[]") != null);

    // Invalid closed enum tags are rejected cleanly.
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"scope\":\"galaxy\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"window\":\"10y\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"x-ymir/usage.summary\"," ++
            "\"params\":{\"session\":\"s_1\",\"group_by\":\"host\"}}",
    }) |req| {
        out.clearRetainingCapacity();
        try runner.handle_line(req);
        try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"invalid_params\"") != null);
    }
}

test "runner: usage.price_override manages manual prices and refuses invalid requests" {
    const t = std.testing;
    const ymir_db = @import("../store/ymir_db.zig");
    const FakeClock = @import("../clock.zig").FakeClock;

    var home = try ymir_db.TestHome.init();
    defer home.deinit();
    var db = try home.open_db();
    defer db.close();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);

    var fake: agent_module.FakeAgent = .init(t.allocator);
    defer fake.deinit();
    var clock: FakeClock = .{};
    clock.set_wall_ms(1_800_000_000_000);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();

    var runner = try Runner.open(t.allocator, t.io, &out.writer, .{
        .root = root,
        .launch_folder = root,
        .session = "s_1",
        .agent = fake.agent(),
        .clock = clock.clock(),
        .settings_files = .{},
        .ymir_db = db,
    });
    defer runner.close();

    // Set a manual override with cache rates.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"action\":\"set\",\"provider\":\"acme\"," ++
            "\"model\":\"m-1\",\"input\":4,\"output\":16,\"cache_read\":0.4," ++
            "\"cache_write\":5,\"cache_write_1h\":8}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"action\":\"set\"") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"cache_write_1h\":8") != null);

    // List returns the persisted manual override.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"action\":\"list\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"provider\":\"acme\"") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"model\":\"m-1\"") != null);

    // Delete removes it and reports deleted=true, then deleted=false on repeat.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"action\":\"delete\",\"provider\":\"acme\"," ++
            "\"model\":\"m-1\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"deleted\":true") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"action\":\"delete\",\"provider\":\"acme\"," ++
            "\"model\":\"m-1\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"deleted\":false") != null);

    // Unknown action enum and negative rate are refused.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"action\":\"purge\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"invalid_params\"") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"action\":\"set\",\"provider\":\"acme\"," ++
            "\"model\":\"m-1\",\"input\":-1,\"output\":2}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"invalid_params\"") != null);

    // Local drive callers can manage manual overrides; view and mail callers are forbidden.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"level\":\"drive\",\"action\":\"set\"," ++
            "\"provider\":\"acme\",\"model\":\"m-drive\",\"input\":1,\"output\":3}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"action\":\"set\"") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"model\":\"m-drive\"") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"level\":\"drive\",\"action\":\"delete\"," ++
            "\"provider\":\"acme\",\"model\":\"m-drive\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"deleted\":true") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"level\":\"view\",\"action\":\"list\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"forbidden\"") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"x-ymir/usage.price_override\"," ++
            "\"params\":{\"session\":\"s_1\",\"level\":\"mail\",\"action\":\"list\"}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"forbidden\"") != null);
}

test "runner: usage.price_refresh respects TTL unless forced and reports source outcomes" {
    const t = std.testing;
    const ymir_db = @import("../store/ymir_db.zig");
    const FakeClock = @import("../clock.zig").FakeClock;

    const MockPriceSource = struct {
        fetches: u32 = 0,
        fail_secondary: bool = false,

        fn source(self: *@This()) prices.Source {
            return .{ .context = self, .fetch_fn = fetch_fn };
        }

        fn fetch_fn(
            context: *anyopaque,
            arena: std.mem.Allocator,
            url: []const u8,
            _: u32,
        ) std.mem.Allocator.Error!prices.Source.Fetched {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.fetches += 1;
            if (std.mem.eql(u8, url, prices.SOURCE_URL)) {
                return .{ .data = try arena.dupe(
                    u8,
                    "{\"acme\":{\"models\":{\"m1\":{\"cost\":{\"input\":2,\"output\":8}}}}}",
                ) };
            }
            if (self.fail_secondary) return .{ .failure = "secondary offline" };
            return .{ .data = try arena.dupe(
                u8,
                "{\"acme/m2\":{\"litellm_provider\":\"acme\"," ++
                    "\"input_cost_per_token\":0.000001,\"output_cost_per_token\":0.000004}}",
            ) };
        }
    };

    var home = try ymir_db.TestHome.init();
    defer home.deinit();
    var db = try home.open_db();
    defer db.close();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);

    var fake: agent_module.FakeAgent = .init(t.allocator);
    defer fake.deinit();
    var clock: FakeClock = .{};
    clock.set_wall_ms(1_800_000_000_000);
    var mock_source: MockPriceSource = .{};
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();

    var runner = try Runner.open(t.allocator, t.io, &out.writer, .{
        .root = root,
        .launch_folder = root,
        .session = "s_1",
        .agent = fake.agent(),
        .clock = clock.clock(),
        .settings_files = .{},
        .ymir_db = db,
        .price_source = mock_source.source(),
    });
    defer runner.close();

    // First refresh fetches both catalogs when empty.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x-ymir/usage.price_refresh\"," ++
            "\"params\":{\"session\":\"s_1\"}}",
    );
    try t.expectEqual(@as(u32, 2), mock_source.fetches);
    try t.expect(std.mem.find(u8, out.written(), "\"skipped\":false") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"any_ok\":true") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"rows_written\":1") != null);

    // Second refresh within TTL skips without fetching.
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"x-ymir/usage.price_refresh\"," ++
            "\"params\":{\"session\":\"s_1\",\"force\":false}}",
    );
    try t.expectEqual(@as(u32, 2), mock_source.fetches);
    try t.expect(std.mem.find(u8, out.written(), "\"skipped\":true") != null);

    // Forced refresh re-fetches even within TTL and surfaces per-source failure cleanly.
    mock_source.fail_secondary = true;
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x-ymir/usage.price_refresh\"," ++
            "\"params\":{\"session\":\"s_1\",\"force\":true}}",
    );
    try t.expectEqual(@as(u32, 4), mock_source.fetches);
    try t.expect(std.mem.find(u8, out.written(), "\"skipped\":false") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"any_ok\":true") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"failure\":\"secondary offline\"") != null);

    // Local drive callers can refresh prices; view and mail callers are forbidden.
    mock_source.fail_secondary = false;
    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"x-ymir/usage.price_refresh\"," ++
            "\"params\":{\"session\":\"s_1\",\"level\":\"drive\",\"force\":false}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"skipped\":true") != null);
    try t.expect(std.mem.find(u8, out.written(), "\"any_ok\":true") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x-ymir/usage.price_refresh\"," ++
            "\"params\":{\"session\":\"s_1\",\"level\":\"view\",\"force\":true}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"forbidden\"") != null);

    out.clearRetainingCapacity();
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"x-ymir/usage.price_refresh\"," ++
            "\"params\":{\"session\":\"s_1\",\"level\":\"mail\",\"force\":true}}",
    );
    try t.expect(std.mem.find(u8, out.written(), "\"kind\":\"forbidden\"") != null);
}
