//! The ymir-server library: every server process links it.

pub const build_id: []const u8 = @import("build_options").build_id;
/// The product version (`-Dversion`, shared/Version.zig), or `dev` for a local build.
pub const version: []const u8 = @import("build_options").version;
/// The GitHub repository (OWNER/REPO) whose releases `ymir-server update --check` reads; empty
/// when the build names none.
pub const release_repo: []const u8 = @import("build_options").release_repo;
/// `ymir-server update --check`: the latest release against this build.
pub const update = @import("update.zig");
pub const sqlite = @import("store/sqlite.zig");
pub const store = @import("store/store.zig");
/// The project search index behind search{}.
pub const search = struct {
    pub const index = @import("search/search.zig");
    pub const sources = @import("search/sources.zig");
    /// The fff library behind the file search's first backend.
    pub const fff = @import("search/fff.zig");
    pub const stop = @import("search/stop.zig");
    /// The order of the file search backends: fff, rg, the walk.
    pub const backends = @import("search/backends.zig");
    /// The .gitignore rules of the server's walk.
    pub const ignore = @import("search/ignore.zig");
    /// The file finder's ranking when fff does not rank.
    pub const rank = @import("search/rank.zig");
    /// A client's path held inside the project folder: no link followed.
    pub const confine = @import("search/confine.zig");
};
/// The lesson store behind lessons{} and lesson{}.
pub const lessons = struct {
    pub const lesson = @import("lessons/lesson.zig");
    pub const store = @import("lessons/store.zig");
    pub const match = @import("lessons/match.zig");
    pub const calls = @import("lessons/calls.zig");
    pub const hints = @import("lessons/hints.zig");
};
/// ymir.db: the server's own global kv, answer log and model prices.
pub const ymir_db = @import("store/ymir_db.zig");
/// Spend: model prices, global usage ledger, and usage aggregation.
pub const spend = struct {
    pub const prices = @import("spend/prices.zig");
    pub const usage_ledger = @import("spend/usage_ledger.zig");
    pub const usage_summary = @import("spend/usage_summary.zig");
};
pub const clock = @import("clock.zig");
/// The lowered syntax facts of one file (docs/architecture/code-ir-design.md).
pub const code_ir = @import("code_ir/root.zig");
/// The bench telemetry files (YMIR_RUN_STATS, YMIR_CALL_BODY, YMIR_HTTP_LOG).
pub const telemetry = @import("telemetry.zig");
pub const loop = @import("loop/root.zig");
pub const process = @import("process/root.zig");
/// The sandbox layer: every agent process starts through it.
pub const sandbox = @import("sandbox/root.zig");
pub const paths = @import("platform/paths.zig");
pub const project = @import("platform/project.zig");
pub const lifeline = @import("platform/lifeline.zig");
/// The stack of a stuck process, read before a timeout kills it.
pub const proc_stacks = @import("platform/proc_stacks.zig");
/// Process hardening: no core files, no loader injection variables, no debugger in release.
pub const harden = @import("platform/harden.zig");
pub const file_lock = @import("platform/file_lock.zig");
pub const write_target = @import("platform/write_target.zig");
pub const settings = struct {
    pub const table = @import("settings/table.zig");
    pub const layers = @import("settings/layers.zig");
    pub const files = @import("settings/files.zig");
    pub const languages = @import("settings/languages.zig");
    pub const doc = @import("settings/doc.zig");
    /// The JSON5 reader of the config files that the user writes.
    pub const json5 = @import("settings/json5.zig");
};

/// The wire: framing, the JSON codec, the raw member scanner, the writers and the tables.
pub const wire = struct {
    pub const scan = @import("wire/scan.zig");
    pub const codec = @import("wire/codec.zig");
    pub const document = @import("wire/document.zig");
    pub const members = @import("wire/members.zig");
    pub const frame = @import("wire/frame.zig");
    pub const ids = @import("wire/ids.zig");
    pub const methods = @import("wire/methods.zig");
    pub const errors = @import("wire/errors.zig");
    pub const protocol = @import("wire/protocol.zig");
    pub const event = @import("wire/event.zig");
    pub const envelope = @import("wire/envelope.zig");
};
comptime {
    @import("std").debug.assert(wire.frame.OUTPUT_BYTES_MAX > wire.frame.MESSAGE_BYTES_MAX);
}
pub const script = @import("script.zig");
/// The policy: actions, rules, layers, the floor, the check and the audit log.
pub const policy = @import("policy/root.zig");
/// The encrypted credential vault: sealed storage and zeroized secret buffers.
pub const vault = @import("vault/root.zig");
pub const providers = @import("providers/root.zig");
/// The harness tools behind the tool catalog.
pub const harness = @import("harness/root.zig");
/// The MCP client: servers' tools in the tool catalog under the `mcp__` name space.
pub const mcp = @import("mcp/root.zig");
/// Plugins: their manifests, descriptors, registry and the Lua and native loaders.
pub const plugin = @import("plugin/root.zig");
/// session.db: the writer lock, durable appends, snapshot and replay reads.
pub const session = @import("session/session.zig");
pub const subagents = @import("subagent/subagents.zig");
/// Durable workflows: journaled Lua orchestration above codemode on the subagents actor.
pub const workflow = @import("workflow/root.zig");
/// Agent backends: external product clients driven with codemode as the only tool.
pub const backend = @import("backend/root.zig");
/// The session runner: one writer per session, its queue, its agent and its folders.
pub const runner = struct {
    pub const runner = @import("runner/runner.zig");
    pub const queue = @import("runner/queue.zig");
    pub const agent = @import("runner/agent.zig");
    pub const folders = @import("runner/folders.zig");
    pub const process = @import("runner/process.zig");
    pub const acp_server = @import("runner/acp_server.zig");
    pub const claude = @import("runner/claude.zig");
    pub const backend_driver = @import("runner/backend_driver.zig");
    pub const coordination = @import("runner/coordination.zig");
    pub const ask_card = @import("runner/ask_card.zig");
    pub const message_log = @import("runner/message_log.zig");
    pub const session_catalog = @import("runner/session_catalog.zig");
    pub const oracle_seed = @import("runner/oracle_seed.zig");
    pub const skills = @import("runner/skills.zig");
    pub const note_sources = @import("runner/note_sources.zig");
};

/// The native agent: history, folds and the system text with its prefix pin.
pub const agent = struct {
    pub const history = @import("agent/history.zig");
    pub const fold = @import("agent/fold.zig");
    pub const prompt = @import("agent/prompt.zig");
    pub const mention = @import("agent/mention.zig");
    pub const tools = @import("agent/tools.zig");
    pub const keepwarm = @import("agent/keepwarm.zig");
    pub const cache_watch = @import("agent/cache_watch.zig");
    pub const guide = @import("agent/guide.zig");
    pub const guide_phase = @import("agent/guide_phase.zig");
    pub const guide_composite = @import("agent/guide_composite.zig");
    pub const effort_escalate = @import("agent/effort_escalate.zig");
    pub const thinking = @import("agent/thinking.zig");
    pub const rewind = @import("agent/rewind.zig");
    pub const tree_print = @import("agent/tree_print.zig");
    pub const transcript = @import("agent/transcript.zig");
    pub const agent = @import("agent/agent.zig");
    pub const payload = @import("agent/payload.zig");
    pub const secret_mask = @import("agent/secret_mask.zig");
    pub const notes = @import("agent/notes.zig");
    pub const focus = @import("agent/focus.zig");
    pub const notice = @import("agent/notice.zig");
    pub const file_undo = @import("agent/file_undo.zig");
    pub const snapshot_store = @import("agent/snapshot_store.zig");
};
/// Pure-data model-facing prompts, descriptions, and guide prose.
pub const prompts = @import("prompts/root.zig");
pub const codemode_description = @import("codemode/description.zig");

/// The host: client connections, routing to the session runners, fan-out and subscribe reads.
pub const host = struct {
    pub const host = @import("host/host.zig");
    pub const runners = @import("host/runners.zig");
    pub const work = @import("host/work.zig");
    pub const records = @import("host/records.zig");
    pub const serve = @import("host/serve.zig");
    pub const session_index = @import("host/session_index.zig");
    pub const gui_ops = @import("host/gui_ops.zig");
    pub const pool_settings = @import("host/pool_settings.zig");
    pub const peer = @import("host/peer.zig");
};

pub const cli = struct {
    pub const pool = @import("cli/pool_cli.zig");
    pub const storage = @import("cli/storage_cli.zig");
    pub const usage = @import("cli/usage_cli.zig");
};

test {
    _ = workflow;
    _ = code_ir;
    _ = @import("code_ir/lower_approx.zig");
    _ = @import("catalog/model_catalog.zig");
    _ = sqlite;
    _ = store;
    _ = search.index;
    _ = search.sources;
    _ = search.fff;
    _ = search.stop;
    _ = search.backends;
    _ = search.ignore;
    _ = search.rank;
    _ = lessons.lesson;
    _ = lessons.store;
    _ = lessons.match;
    _ = lessons.calls;
    _ = lessons.hints;
    _ = ymir_db;
    _ = spend.prices;
    _ = spend.usage_ledger;
    _ = spend.usage_summary;
    _ = @import("spend/usage_summary_test.zig");
    _ = update;
    _ = @import("zip_pack.zig");
    _ = @import("update_install.zig");
    _ = wire.scan;
    _ = @import("platform/sleep_assertion.zig");
    _ = @import("host/keep_awake.zig");
    _ = @import("host/host_test.zig");
    _ = host.host;
    _ = host.host.plugin_settings;
    _ = host.session_index;
    _ = host.serve;
    _ = host.work;
    _ = host.gui_ops;
    _ = host.host.wal_fold;
    _ = host.peer;
    _ = wire.codec;
    _ = wire.document;
    _ = wire.members;
    _ = wire.frame;
    _ = wire.ids;
    _ = wire.methods;
    _ = wire.errors;
    _ = wire.protocol;
    _ = wire.event;
    _ = wire.envelope;
    _ = @import("wire/golden_test.zig");
    _ = @import("git/diff_meta.zig");
    _ = @import("git/ops.zig");
    _ = @import("git/untracked.zig");
    _ = clock;
    _ = telemetry;
    _ = loop;
    _ = process;
    _ = sandbox;
    _ = script;
    _ = policy;
    _ = vault;
    _ = @import("lua/script_lib.zig");
    _ = @import("lua/ast.zig");
    _ = @import("lua/lexer.zig");
    _ = @import("lua/parser.zig");
    _ = @import("lua/value.zig");
    _ = @import("lua/eval.zig");
    _ = @import("lua/eval_ast.zig");
    _ = @import("lua/engine.zig");
    _ = @import("lua/origin.zig");
    @import("std").testing.refAllDecls(@import("lua/table_meta.zig"));
    _ = @import("lua/support/text.zig");
    _ = @import("lua/support/json.zig");
    _ = @import("lua/support/unicode_print.zig");
    _ = @import("lua/parser_test.zig");
    _ = @import("lua/load.zig");
    _ = @import("lua/support/io.zig");
    _ = @import("lua/support/os_date.zig");
    _ = @import("lua/toon.zig");
    _ = @import("lua/lib_string.zig");
    _ = @import("regex/match.zig");
    _ = @import("regex/call.zig");
    _ = @import("regex/regex.zig");
    _ = @import("regex/pike.zig");
    _ = @import("regex/grep_syntax.zig");
    _ = @import("agent/rules.zig");
    _ = @import("lua/support/regex.zig");
    _ = @import("codemode/static_check.zig");
    _ = @import("codemode/codemode_test.zig");
    _ = @import("codemode/engine_query_test.zig");
    _ = @import("codemode/context_capture_test.zig");
    _ = @import("codemode/fuzz_codemode_test.zig");
    _ = @import("subagent/workflow_context.zig");
    _ = @import("codemode/codemode.zig");
    _ = @import("codemode/trace.zig");
    _ = @import("codemode/failure.zig");
    _ = @import("codemode/executed.zig");
    _ = @import("codemode/hint.zig");
    _ = @import("codemode/name_check.zig");
    _ = @import("codemode/slip.zig");
    _ = @import("codemode/repair.zig");
    _ = @import("codemode/resume.zig");
    _ = @import("codemode/agent_tool.zig");
    _ = @import("codemode/file_helpers_test.zig");
    _ = @import("codemode/stream.zig");
    _ = @import("codemode/tooling.zig");
    _ = @import("codemode/native_eval_test.zig");
    _ = @import("codemode/vm_golden_test.zig");
    _ = @import("codemode/helpers.zig");
    _ = @import("codemode/host_json.zig");
    _ = @import("codemode/decl_lines.zig");
    _ = @import("codemode/helpers_test.zig");
    _ = @import("codemode/contract_parity_test.zig");
    _ = @import("codemode/data_helpers.zig");
    _ = @import("codemode/codemode_perf_test.zig");
    _ = @import("codemode/trim.zig");
    _ = @import("codemode/loop_brake.zig");
    _ = @import("codemode/discovery.zig");
    _ = @import("codemode/tool_fields.zig");
    _ = @import("codemode/check_items.zig");
    _ = @import("checks/report.zig");
    _ = @import("checks/format_note.zig");
    _ = @import("checks/context.zig");
    _ = @import("runner/CheckCatalog.zig");
    _ = @import("codemode/checks_config.zig");
    _ = @import("codemode/test_report.zig");
    _ = @import("codemode/test_parsers.zig");
    _ = @import("codemode/lua_parsers.zig");
    _ = @import("codemode/description.zig");
    _ = @import("scout/line_finder.zig");
    _ = @import("syntax/grammars.zig");
    _ = @import("syntax/licences.zig");
    _ = @import("syntax/test_blocks.zig");
    _ = @import("syntax/tree_finder.zig");
    _ = @import("syntax/installer.zig");
    _ = @import("syntax/census.zig");
    _ = @import("syntax/install_tools.zig");
    _ = @import("syntax/syntax_test.zig");
    _ = @import("syntax/highlight.zig");
    _ = @import("syntax/highlight_test.zig");
    _ = @import("syntax/lua_prepare.zig");
    _ = @import("syntax/lua_display.zig");
    _ = @import("syntax/lua_display_test.zig");
    _ = @import("syntax/lua_display_wire.zig");
    _ = @import("scout/store.zig");
    _ = @import("scout/test_scope.zig");
    _ = @import("scout/ModuleRoots.zig");
    _ = @import("store/private.zig");
    _ = @import("store/plan_profile.zig");
    _ = @import("scout/tree.zig");
    _ = @import("scout/query.zig");
    _ = @import("scout/scout_test.zig");
    _ = paths;
    _ = @import("platform/glob.zig");
    _ = @import("platform/shell_words.zig");
    _ = project;
    _ = lifeline;
    _ = harden;
    _ = settings.table;
    _ = settings.layers;
    _ = settings.files;
    _ = settings.languages;
    _ = settings.doc;
    _ = settings.json5;
    _ = @import("settings/json5_test.zig");
    _ = providers;
    _ = host.pool_settings;
    _ = cli.pool;
    _ = cli.storage;
    _ = cli.usage;
    _ = harness;
    _ = mcp;
    _ = plugin;
    _ = session;
    _ = session.lock;
    _ = session.fold;
    _ = file_lock;
    _ = @import("session/session_test.zig");
    _ = @import("session/export.zig");
    _ = subagents;
    _ = backend;
    @import("std").testing.refAllDecls(runner.runner);
    _ = runner.runner;
    _ = runner.queue;
    _ = runner.agent;
    _ = runner.folders;
    _ = runner.process;
    _ = @import("runner/process_test.zig");
    _ = runner.acp_server;
    _ = @import("runner/acp_server_test.zig");
    _ = runner.coordination;
    _ = @import("runner/standalone_mail_test.zig");
    _ = runner.message_log;
    _ = runner.session_catalog;
    _ = @import("runner/session_catalog_test.zig");
    _ = runner.oracle_seed;
    _ = runner.skills;
    _ = runner.note_sources;
    _ = @import("runner/env_file.zig");
    _ = @import("runner/provider_keys.zig");
    _ = @import("runner/provider_check.zig");
    _ = @import("runner/api_catalog.zig");
    _ = @import("runner/chatgpt_login.zig");
    _ = @import("runner/claude_login.zig");
    _ = @import("runner/codex_login.zig");
    _ = @import("runner/chatgpt_signin.zig");
    _ = agent.history;
    _ = agent.fold;
    _ = agent.prompt;
    _ = agent.mention;
    _ = agent.tools;
    _ = agent.keepwarm;
    _ = agent.guide;
    _ = @import("agent/guide_test.zig");
    _ = agent.guide_phase;
    _ = agent.guide_composite;
    _ = agent.effort_escalate;
    _ = agent.rewind;
    _ = agent.tree_print;
    _ = agent.transcript;
    _ = agent.agent;
    _ = agent.payload;
    _ = agent.secret_mask;
    _ = agent.notes;
    _ = agent.focus;
    _ = agent.notice;
    _ = agent.file_undo;
    _ = agent.snapshot_store;
    _ = @import("agent/read_image.zig");
    _ = @import("agent/keeper.zig");
    _ = @import("agent/agent_test.zig");
    _ = prompts;
    _ = @import("runner/runner_test.zig");
    _ = @import("runner/reload_slot.zig");
    _ = @import("runner/symbols.zig");
    _ = @import("runner/codemode_text_golden_test.zig");
    _ = @import("runner/claude.zig");
    _ = @import("runner/claude_test.zig");
    _ = @import("runner/claude_catalog.zig");
    _ = @import("runner/codex_catalog.zig");
    _ = @import("runner/claude_settings_test.zig");
    _ = write_target;
    _ = @import("runner/backend_driver.zig");
    // These tests start shell scripts and talk over Unix sockets; the backend child refuses
    // on Windows.
    if (@import("builtin").os.tag != .windows) _ = @import("runner/backend_integration_test.zig");
}
