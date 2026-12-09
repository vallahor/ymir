//! The settings table: every setting the server knows, with its type, default, layers and
//! effect. Validation, the merge, the files and docs/configuration.md all read this table.

const std = @import("std");
const assert = std.debug.assert;
const Mode = @import("../policy/layers.zig").Mode;
const sandbox_level = @import("../sandbox/level.zig");
const strategy = @import("../subagent/strategy.zig");

/// The settings layers, lowest first: a later layer overrides an earlier one.
pub const Layer = enum(u8) {
    /// The table's defaults.
    default,
    /// The user's file: `~/.ymir/settings.json` (or `<state>/settings.json`).
    global,
    /// The repository's file, `<root>/.ymir/settings.json`: it only narrows security.
    project_shared,
    /// The project's local file, `<root>/.ymir/local/settings.json`.
    project,
    /// One session's file, `<root>/.ymir/local/sessions/<id>/settings.json`.
    session,

    pub fn name(layer: Layer) []const u8 {
        return switch (layer) {
            .default => "default",
            .global => "global",
            .project_shared => "project shared",
            .project => "project local",
            .session => "session",
        };
    }
};

pub const Layers = std.EnumSet(Layer);

/// The JSON value a setting takes.
pub const Kind = enum {
    /// Any JSON value.
    any,
    /// A string from the setting's `choices`.
    choice,
    /// A string `provider/id`.
    model,
    /// A JSON object.
    object,
    /// An object of `provider/id` to a `tools_mode` choice.
    tools_models,
    /// An array of absolute paths.
    paths,
    /// An array of non-empty strings.
    grants,
    /// A string: an absolute path or one that starts with `~/`.
    file,
    /// An object whose `rules`, when present, is an array of objects.
    policy,
    /// An array of language entries (each an object with a non-empty `id`).
    languages,
    /// An object of format name to a non-empty string or null.
    test_parsers,
    /// An array of `host` or `host:port` strings.
    hosts,
    /// An integer of 1 or more.
    positive_integer,
    /// An integer that fits in u32.
    unsigned_integer,
    /// true or false.
    boolean,
    /// An object of backend id to `{path, max_children}`.
    backends,
    /// An object of start verb (or `default`) to `{model, effort, allowed}`.
    verb_models,
    /// An object of task kind to a strategy reference string.
    strategies,
    /// A non-empty skill name consulted when no strategy mapping matches.
    strategy_skill,
    /// An object of task kind to `{candidate, every}` trial cadence configuration.
    strategy_trial,
    /// An object of route role to a non-empty array of `provider/model@effort` strings.
    subagent_routes,
};

pub const Setting = struct {
    /// The key's name; KEYS sets it from the key.
    name: []const u8 = "",
    kind: Kind,
    choices: []const []const u8 = &.{},
    /// JSON text; empty: no default.
    default: []const u8 = "",
    /// The layers that may set it; a value in another layer is refused.
    layers: Layers,
    /// What it changes, one sentence for docs/configuration.md.
    effect: []const u8,

    /// What a valid value is, as error texts and the doc name it.
    pub fn expect(comptime setting: Setting) []const u8 {
        return switch (setting.kind) {
            .any => "any JSON value",
            .choice => comptime blk: {
                var text: []const u8 = "one of";
                for (setting.choices, 0..) |choice, index| {
                    text = text ++ (if (index == 0) " " else ", ") ++ "\"" ++ choice ++ "\"";
                }
                break :blk text;
            },
            .model => "a string \"provider/id\"",
            .object => "a JSON object",
            .tools_models => "an object of \"provider/id\" to \"all\" or \"codemode\"",
            .paths => "an array of paths, each absolute or starting with \"~/\"",
            .grants => "an array of non-empty strings",
            .file => "a string: an absolute path or one that starts with \"~/\"",
            .policy => "an object whose \"rules\" is an array of objects",
            .languages => "an array of language entries, each an object with a non-empty \"id\"",
            .test_parsers => "an object of format name to Lua source, a .lua file or null",
            .hosts => "an array of \"host\" or \"host:port\" strings",
            .positive_integer => "an integer of 1 or more",
            .unsigned_integer => "an integer from 0 to 4294967295",
            .boolean => "true or false",
            .backends => "an object of backend id (\"claude-code\", \"antigravity\") to {path, max_children}",
            .verb_models => "an object of start verb or \"default\" to {model, effort, allowed}",
            .strategies => "an object of task kind (" ++ strategy.TaskKind.NAMES ++
                ") to a strategy reference",
            .strategy_skill => "a non-empty skill name string",
            .strategy_trial => "an object of task kind (" ++ strategy.TaskKind.NAMES ++
                ") to {\"candidate\": <strategy ref>, \"every\": <integer >= 1>}",
            .subagent_routes => "an object of route role (" ++ strategy.RouteRole.NAMES ++
                ") to a non-empty array of \"provider/model@effort\" strings (no Sonnet models)",
        };
    }
};

const ALL: Layers = .initMany(&.{ .global, .project_shared, .project, .session });
/// The shared project file may not set these either (shared narrowing).
const NO_SESSION: Layers = .initMany(&.{ .global, .project });
/// The shared project file too, in a trusted working tree only (`layers.shared_narrow`).
const NO_SESSION_TRUSTED: Layers = .initMany(&.{ .global, .project_shared, .project });
const PROJECT_TOO: Layers = .initMany(&.{ .global, .project_shared, .project });
const PROJECT_ONLY: Layers = .initMany(&.{.project});
const PROJECT_AND_SESSION: Layers = .initMany(&.{ .project, .session });
const NO_PROJECT_SHARED: Layers = .initMany(&.{ .global, .project, .session });

/// The words of the security modes, from the strictest (the order of `Mode`).
pub const MODES = words: {
    const modes = std.enums.values(Mode);
    var words: [modes.len][]const u8 = undefined;
    for (modes, &words) |mode, *word| word.* = mode.text();
    break :words words;
};
pub const SANDBOX_VALUES = [_][]const u8{ "on", "off" };
pub const SANDBOX_NET_VALUES = [_][]const u8{ "off", "localhost", "allowlist", "on" };
pub const SANDBOX_BASH_VALUES = [_][]const u8{ "ask", "read", "all" };
pub const TOOLS_MODES = [_][]const u8{ "all", "codemode" };
pub const THINKING_VALUES = [_][]const u8{ "adaptive", "off", "low", "medium", "high", "xhigh" };
/// The thinking values and the older names a stored value may still have (minimal, max).
/// Reference: src/settings_layers/settings_layers.odin:134 (`THINKING`).
pub const THINKING_CHOICES = THINKING_VALUES ++ [_][]const u8{ "minimal", "max" };
pub const ON_OFF = [_][]const u8{ "on", "off" };
pub const OFF_ON = [_][]const u8{ "off", "on" };
pub const GRAMMAR_OFFER_VALUES = [_][]const u8{ "ask", "never" };
/// The tags of `stream.Mode` (codemode/stream.zig; layers.zig checks that they agree).
pub const CODEMODE_STREAM_VALUES = [_][]const u8{ "on", "reads", "off" };
pub const PromptVariant = enum(u8) {
    reference,
    batch_reads,
    ready_edit,
    exact_anchor,
    scout_at_search,
    shell_pairs,
    check_in_edit_call,
    guide_single_read,
    shell_result,
};
const PROMPT_VARIANT_VALUES = values: {
    const variants = std.enums.values(PromptVariant);
    var names: [variants.len][]const u8 = undefined;
    for (variants, &names) |variant, *name| name.* = @tagName(variant);
    break :values names;
};
/// The keys of `verb_models`: the start verbs, and `default` for the fields a verb does not set.
pub const VerbModelKey = enum {
    default,
    code,
    fix,
    investigate,
    design,
    docs,
    review,
    eval,
    summarize,
    specialist,
    integrate,
    rework,
    repro,
    bench,
    cleanup,
    orchestrator,
    oracle,
};
/// The `effort` of a `verb_models` entry.
pub const VerbEffort = enum { low, medium, high, xhigh };
pub const EFFORT_ESCALATE_VALUES = [_][]const u8{ "off", "on", "force" };
pub const SESSION_START_VALUES = [_][]const u8{ "launch_folder", "git_root" };
/// The tags of `backends.Order` (search/backends.zig; layers.zig checks that they agree).
pub const SEARCH_VALUES = [_][]const u8{ "fff", "rg", "builtin" };
/// The tags of `claude_settings.Attribution` (runner/claude_settings.zig; layers.zig checks that
/// they agree).
pub const CLAUDE_ATTRIBUTION_VALUES = [_][]const u8{ "inherit", "off", "on" };
/// The ids of the theme presets of the clients (`ThemeId` in ui/ymui/themes.zig, in its order).
/// A client that does not know a stored id shows its default theme and a note.
pub const THEME_VALUES = [_][]const u8{
    "terminal",
    "targino",
    "catppuccin_mocha",
    "catppuccin_macchiato",
    "catppuccin_frappe",
    "catppuccin_latte",
    "rose_pine",
    "rose_pine_moon",
    "rose_pine_dawn",
    "nord",
    "dracula",
    "kanagawa_wave",
    "everforest_dark",
    "one_dark",
    "solarized_dark",
    "solarized_light",
    "github_dark",
    "github_light",
    "tokyo_night",
    "tokyo_night_storm",
    "tokyo_night_day",
    "gruvbox_dark",
    "gruvbox_light",
    "alduin",
    "asciinema",
    "aurora_light",
    "ayu_dark",
    "ayu_light",
    "everforest_light",
    "fahrenheit",
    "flexoki_dark",
    "flexoki_light",
    "harper",
    "hybrid_dark",
    "hybrid_light",
    "jellybeans",
    "macos_classic_dark",
    "macos_classic_light",
    "mellifluous_dark",
    "mellifluous_light",
    "molokai_dark",
    "molokai_light",
    "spaceduck",
    "tokyo_moon",
    "twilight",
};

/// Keys that no layer may set any more: they are not merged and a write of them is refused.
pub const REMOVED = [_][]const u8{"subagents_budget"};

/// The settings the server knows, in the order docs/configuration.md lists them. Text enters
/// as a key name only at the edge (`find`).
pub const Key = enum(u8) {
    mode,
    model,
    fallback,
    thinking,
    context,
    tools_mode,
    tools_mode_models,
    sandbox,
    sandbox_level,
    sandbox_net,
    net_allow,
    sandbox_bash,
    policy,
    secret_grants,
    policy_grants,
    env,
    secrets,
    roots_file,
    codemode_stream,
    codemode_preferred,
    effort_escalate,
    session_start,
    start_subagent_context,
    claim_policy,
    checks,
    gate,
    share_policy,
    cross_read,
    review_risky,
    review_model,
    review_timeout,
    summarize_model,
    verb_models,
    idle_alarm_min,
    keep_awake,
    languages,
    test_parsers,
    test_reuse,
    prompt_variant,
    auto_download,
    grammar_offer,
    search,
    theme,
    claude_attribution,
    backends,
    retention_days,
    handoff_on_resume,
    strategies,
    strategy_skill,
    strategy_trial,
    subagent_routes,
};

pub const KeepAwake = enum { when_working, never };

pub const CROSS_READ_VALUES = [_][]const u8{ "open", "locked" };
pub const CrossRead = enum { open, locked };

/// What a subagent run's folder keeps after the run went: its final report, or all of it.
pub const SubagentRunFolder = enum { report, all };

pub const IDLE_ALARM_DEFAULT_MIN: u32 = 20;
pub const RETENTION_DEFAULT_DAYS: u32 = 30;
/// Default cheap model from `providers/descriptor.zig` CATALOG for summarize runs.
pub const SUMMARIZE_MODEL_DEFAULT = "anthropic/claude-haiku-5-5";

/// Every setting by its key: its check, its default and the layers that may set it.
pub const KEYS: std.EnumArray(Key, Setting) = keys: {
    @setEvalBranchQuota(20_000);
    var keys: std.EnumArray(Key, Setting) = .init(.{
        .mode = .{
            .kind = .choice,
            .choices = &MODES,
            .default = "\"auto\"",
            .layers = ALL,
            .effect = "The security mode: what asks. read-only denies writes, ask asks for " ++
                "every action that is not a read inside the workspace, auto and full allow " ++
                "all. The shared project file applies it only when it is not wider than the " ++
                "layers below.",
        },
        .model = .{ .kind = .model, .layers = ALL, .effect = "The model a session runs." },
        .fallback = .{
            .kind = .model,
            .layers = ALL,
            .effect = "The model to use when model is not usable here.",
        },
        .thinking = .{
            .kind = .choice,
            .choices = &THINKING_CHOICES,
            .default = "\"adaptive\"",
            .layers = ALL,
            .effect = "The thinking level of requests.",
        },
        .context = .{
            .kind = .object,
            .layers = ALL,
            .effect = "Context window limits; each layer's object merges field by field into " ++
                "the fold policy. at: the context size in tokens past which the agent " ++
                "summarizes its older steps, at most 85% of the model's window. The environment " ++
                "variable CTX_AT (the bench's) overrides at in a main session.",
        },
        .tools_mode = .{
            .kind = .choice,
            .choices = &TOOLS_MODES,
            .default = "\"codemode\"",
            .layers = ALL,
            .effect = "The tools the provider gets: all sends every tool and codemode, codemode " ++
                "sends codemode alone. The environment variable YMIR_TOOLS overrides it.",
        },
        .tools_mode_models = .{
            .kind = .tools_models,
            .layers = ALL,
            .effect = "A model's own tools mode, over tools_mode. A layer replaces the object " ++
                "of the layers below whole.",
        },
        .sandbox = .{
            .kind = .choice,
            .choices = &SANDBOX_VALUES,
            .default = "\"on\"",
            .layers = ALL,
            .effect = "The OS sandbox around the agent's shells, in every mode. The shared " ++
                "project file may only set it to on.",
        },
        .sandbox_level = .{
            .kind = .choice,
            .choices = &sandbox_level.WORDS,
            .default = "\"standard\"",
            .layers = ALL,
            .effect = "How strict the sandbox is, from the least strict: off (no lock, the " ++
                "floor too), floor_state, floor_secrets and floor_startup (the floor locks one " ++
                "by one), open (the whole floor; writes and network open), standard, guarded " ++
                "(writes in the project only, no tool caches, the network at most the " ++
                "allowlist, a short environment), locked (writes in the scratch folder only, " ++
                "no network). sandbox off turns off the OS sandbox only. The shared project " ++
                "file may only make it stricter.",
        },
        .sandbox_net = .{
            .kind = .choice,
            .choices = &SANDBOX_NET_VALUES,
            .default = "\"allowlist\"",
            .layers = ALL,
            .effect = "The network of sandboxed shells: off, localhost only, the hosts of " ++
                "net_allow, or open. The shared project file may only narrow it (off < " ++
                "localhost < allowlist < on).",
        },
        .net_allow = .{ .kind = .hosts, .layers = NO_SESSION_TRUSTED, .effect = "The hosts " ++
            "sandboxed shells may reach when sandbox_net is allowlist. A leading *. matches " ++
            "every subdomain; no port means ports 80 and 443; :* means every port. The shared " ++
            "project file adds hosts only in a trusted working tree, and only those the user " ++
            "accepted with the trust." },
        .sandbox_bash = .{
            .kind = .choice,
            .choices = &SANDBOX_BASH_VALUES,
            .default = "\"all\"",
            .layers = ALL,
            .effect = "In ask mode, which sandboxed bash calls run without a card: none, " ++
                "read-only commands, or all. The shared project file may only narrow it (ask " ++
                "< read < all).",
        },
        .policy = .{ .kind = .policy, .layers = ALL, .effect = "The security policy rules. " ++
            "Every layer keeps its own rules; the shared project file gives only its deny and " ++
            "ask rules. A bad value fails closed." },
        .secret_grants = .{
            .kind = .paths,
            .layers = PROJECT_AND_SESSION,
            .effect = "Hidden paths the user allowed. The project local and session lists add up.",
        },
        .policy_grants = .{
            .kind = .grants,
            .layers = PROJECT_AND_SESSION,
            .effect = "Asked actions the user allowed (\"<kind> <target>\"). The project local " ++
                "and session lists add up.",
        },
        .env = .{
            .kind = .object,
            .layers = NO_SESSION,
            .effect = "Environment variables for the agent's processes.",
        },
        .secrets = .{
            .kind = .any,
            .layers = NO_SESSION,
            .effect = "Secret values the server masks in tool results and spill files; " ++
                "tools do not get them.",
        },
        .roots_file = .{
            .kind = .file,
            .layers = NO_SESSION,
            .effect = "The user's library roots file, in place of ~/.ymir/roots.json. A change " ++
                "in a running session takes only a file that the shell sandbox protected at " ++
                "session start: the roots file that the session started with, or a file in " ++
                "`<project>/.ymir/roots.d/` (make that folder before the session starts). " ++
                "Another file is refused; a hand edit keeps the default roots files and gives " ++
                "a `roots_file` warning.",
        },
        .codemode_stream = .{
            .kind = .choice,
            .choices = &CODEMODE_STREAM_VALUES,
            .default = "\"on\"",
            .layers = ALL,
            .effect = "What a codemode call runs while the model still writes it: on runs each " ++
                "complete statement at once, effects too, while no policy layer is set (under " ++
                "a layer, as reads); reads starts its literal reads early and the rest at the " ++
                "end; off runs it all at the end. The environment variable YMIR_CODEMODE_STREA" ++
                "M overrides it.",
        },
        .codemode_preferred = .{
            .kind = .boolean,
            .default = "true",
            .layers = ALL,
            .effect = "The codemode description starts with the line that prefers codemode for " ++
                "chains of calls, and bash's description ends with one. It is prompt text " ++
                "only: it allows or refuses no tool.",
        },
        .effort_escalate = .{
            .kind = .choice,
            .choices = &EFFORT_ESCALATE_VALUES,
            .default = "\"off\"",
            .layers = ALL,
            .effect = "After a structured failure, send the next request one effort level up: " ++
                "on where the prompt cache keeps, force always, off never.",
        },
        .session_start = .{
            .kind = .choice,
            .choices = &SESSION_START_VALUES,
            .default = "\"launch_folder\"",
            .layers = PROJECT_TOO,
            .effect = "Where a new session starts: the folder where ymir was started (or the " ++
                "path given), or the project root (the first folder at or above it with a " ++
                ".git entry).",
        },
        .start_subagent_context = .{
            .kind = .any,
            .layers = .initOne(.project),
            .effect = "Receiver-local files and role-specific signatures in a " ++
                "subagent's first notice.",
        },
        .claim_policy = .{
            .kind = .any,
            .layers = PROJECT_TOO,
            .effect = "How subagents claim files.",
        },
        .checks = .{ .kind = .any, .layers = PROJECT_TOO, .effect = "The project's checks." },
        .gate = .{
            .kind = .any,
            .layers = PROJECT_TOO,
            .effect = "The gate a subagent's result passes before a merge.",
        },
        .share_policy = .{
            .kind = .any,
            .layers = PROJECT_TOO,
            .effect = "What a shared session may show.",
        },
        .cross_read = .{
            .kind = .choice,
            .choices = &CROSS_READ_VALUES,
            .default = "\"open\"",
            .layers = ALL,
            .effect = "Whether another session may read this session's or project's " ++
                "conversations, runs, mail and plans (open or locked). The shared project " ++
                "file applies it only when it narrows the layers below.",
        },
        .review_risky = .{
            .kind = .choice,
            .choices = &OFF_ON,
            .default = "\"off\"",
            .layers = ALL,
            .effect = "A risky diff in a subagent's report gets an independent review.",
        },
        .review_model = .{ .kind = .model, .layers = ALL, .effect = "The model of that review; " ++
            "unset: the next model of the subagent's provider after its own in the agent's " ++
            "model list, else the subagent's own model (the notice says so)." },
        .review_timeout = .{
            .kind = .positive_integer,
            .default = "15",
            .layers = ALL,
            .effect = "Minutes before a review counts as failed.",
        },
        .summarize_model = .{
            .kind = .model,
            .default = "\"" ++ SUMMARIZE_MODEL_DEFAULT ++ "\"",
            .layers = ALL,
            .effect = "The cheap model used by subagent.summarize{} and agent.summarize{} " ++
                "when model= is not given.",
        },
        .verb_models = .{
            .kind = .verb_models,
            .layers = ALL,
            .effect = "The model per start verb: model is the verb's default model, effort its " ++
                "effort (low, medium, high, xhigh), allowed the only models a model= override " ++
                "may name. A field the verb does not set comes from default. A layer replaces " ++
                "the object of the layers below whole.",
        },
        .keep_awake = .{
            .kind = .choice,
            .choices = std.meta.fieldNames(KeepAwake),
            .default = "\"when_working\"",
            .layers = .initOne(.global),
            .effect = "Block system sleep.",
        },
        .idle_alarm_min = .{
            .kind = .unsigned_integer,
            .default = std.fmt.comptimePrint("{d}", .{IDLE_ALARM_DEFAULT_MIN}),
            .layers = NO_SESSION,
            .effect = "Minutes before a subagent sends its parent an idle notice; 0 turns it off.",
        },
        .languages = .{ .kind = .languages, .layers = ALL, .effect = "What the server knows per " ++
            "language, merged over the built-in list: an entry with a known id replaces the " ++
            "fields it gives, \"remove\": true removes the id, a new id goes first." },
        .test_parsers = .{ .kind = .test_parsers, .layers = ALL, .effect = "Test-output parsers " ++
            "in Lua by format name, over the bundled ones; null removes a name. Only the " ++
            "global layer may name a .lua file." },
        .prompt_variant = .{
            .kind = .choice,
            .choices = &PROMPT_VARIANT_VALUES,
            .default = "\"reference\"",
            .layers = NO_SESSION,
            .effect = "Select one experimental codemode hint for a new session. " ++
                "Reference keeps the original text.",
        },
        .test_reuse = .{
            .kind = .choice,
            .choices = &ON_OFF,
            .default = "\"on\"",
            .layers = ALL,
            .effect = "Reuse passing test results when no project file changed; off always runs.",
        },
        .auto_download = .{
            .kind = .choice,
            .choices = &OFF_ON,
            .default = "\"off\"",
            .layers = NO_SESSION,
            .effect = "Install a pinned tree-sitter grammar the first time a file needs it: the " ++
                "server downloads its files and compiles them. Off, nothing downloads or " ++
                "compiles by itself; the grammar stays not installed and its files get the " ++
                "line finder.",
        },
        .grammar_offer = .{
            .kind = .choice,
            .choices = &GRAMMAR_OFFER_VALUES,
            .default = "\"ask\"",
            .layers = NO_SESSION,
            .effect = "Whether a client offers the missing tree-sitter grammars of the " ++
                "project's languages when it opens the project. never: no offer card; the " ++
                "grammars command still shows it.",
        },
        .search = .{
            .kind = .choice,
            .choices = &SEARCH_VALUES,
            .default = "\"fff\"",
            .layers = ALL,
            .effect = "Where grep and find look for files first: fff, then rg, then the " ++
                "server's own walk. YMIR_SEARCH overrides this setting with fff, rg or builtin. " ++
                "rg starts at rg, builtin uses the walk alone. " ++
                "A backend that is missing or cannot take a search gives way to the next one. " ++
                "Every backend skips the files that .rgignore, .ignore, .gitignore (in each " ++
                "folder from the project root down) or .git/info/exclude ignores; read and " ++
                "edit still take them by path.",
        },
        .theme = .{
            .kind = .choice,
            .choices = &THEME_VALUES,
            .layers = ALL,
            .effect = "The color theme of the clients. Unset, the terminal client uses terminal " ++
                "(the terminal's own colors) and the window client targino; the " ++
                "window client does not list terminal and shows its default for it.",
        },
        .claude_attribution = .{
            .kind = .choice,
            .choices = &CLAUDE_ATTRIBUTION_VALUES,
            .default = "\"inherit\"",
            .layers = NO_SESSION,
            .effect = "The attribution of the Claude Code backend's commits and pull requests. " ++
                "inherit adds nothing to the settings file ymir gives Claude, so Claude's own " ++
                "settings decide; off sets the commit and pr texts to empty and " ++
                "includeCoAuthoredBy to false; on adds nothing either and leaves Claude's " ++
                "default attribution.",
        },
        .backends = .{
            .kind = .backends,
            .layers = NO_SESSION,
            .effect = "Agent backend overrides by backend id (claude-code, antigravity): path " ++
                "overrides the discovered executable (absolute path or starting with ~/), and " ++
                "max_children sets the concurrent child limit (positive integer). No setting " ++
                "adds argv.",
        },
        .retention_days = .{
            .kind = .positive_integer,
            .default = std.fmt.comptimePrint("{d}", .{RETENTION_DEFAULT_DAYS}),
            .layers = NO_SESSION,
            .effect = "Days to keep stored bundles of rejected or superseded branches before " ++
                "automatic pruning.",
        },
        .handoff_on_resume = .{
            .kind = .boolean,
            .default = "false",
            .layers = ALL,
            .effect = "Append the deterministic handoff packet after the resume note when " ++
                "resuming a subagent run.",
        },
        .strategies = .{
            .kind = .strategies,
            .layers = PROJECT_AND_SESSION,
            .effect = "Strategy reference per task kind, overriding the baked default. A layer " ++
                "replaces the object of the layers below whole.",
        },
        .strategy_skill = .{
            .kind = .strategy_skill,
            .layers = PROJECT_AND_SESSION,
            .effect = "Skill name consulted when a task kind has no entry in strategies.",
        },
        .strategy_trial = .{
            .kind = .strategy_trial,
            .layers = PROJECT_ONLY,
            .effect = "Candidate strategy and cadence ({candidate, every}) per task kind; " ++
                "every Nth start without explicit strategy= runs the candidate from trial.",
        },
        .subagent_routes = .{
            .kind = .subagent_routes,
            .layers = NO_PROJECT_SHARED,
            .effect = "Ordered \"provider/model@effort\" routes per subagent role (exec, " ++
                "think, urgent); Sonnet model ids are refused.",
        },
    });
    for (std.enums.values(Key)) |key| keys.getPtr(key).name = @tagName(key);
    break :keys keys;
};

/// Every setting, in key order.
pub const SETTINGS = KEYS.values;

comptime {
    @setEvalBranchQuota(20_000);
    for (SETTINGS) |setting| {
        assert(setting.name.len > 0);
        assert(!setting.layers.contains(.default));
        assert((setting.kind == .choice) == (setting.choices.len > 0));
    }
}

/// The key named `name`; null: a key the table does not know (any value, any layer).
pub fn key_of(name: []const u8) ?Key {
    return std.meta.stringToEnum(Key, name);
}

/// The setting named `name`; null: a key the table does not know (any value, any layer).
pub fn find(name: []const u8) ?*const Setting {
    const key = key_of(name) orelse return null;
    return KEYS.getPtrConst(key);
}

/// The index of a setting in SETTINGS.
pub fn index_of(name: []const u8) ?u32 {
    const key = key_of(name) orelse return null;
    return @backingInt(key);
}

/// The `expect` text of the setting at `index`.
pub fn expect_of(index: u32) []const u8 {
    assert(index < SETTINGS.len);
    inline for (SETTINGS, 0..) |setting, at| {
        if (at == index) return comptime setting.expect();
    }
    unreachable;
}

/// Keys that old settings files may still carry: ignored on load with one log line, not an error.
pub const IGNORED = [_][]const u8{"driver"};

pub fn is_removed(name: []const u8) bool {
    for (REMOVED) |removed| {
        if (std.mem.eql(u8, removed, name)) return true;
    }
    return false;
}

pub fn is_ignored(name: []const u8) bool {
    for (IGNORED) |ignored| {
        if (std.mem.eql(u8, ignored, name)) return true;
    }
    return false;
}

/// The layers that may set `name`: the table's, or every layer for an unknown key.
pub const CreateKey = enum { @"x-ymir/invocation-trust-root" };

pub fn layers_of(name: []const u8) Layers {
    if (std.meta.stringToEnum(CreateKey, name) != null) return .{};
    if (find(name)) |setting| return setting.layers;
    return ALL;
}

/// The key belongs to the server, not to settings files: settings/write refuses it.
pub fn is_own_key(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "x-ymir/");
}

const testing = std.testing;

test "settings table: lookups and expect texts" {
    try testing.expectEqualStrings("mode", find("mode").?.name);
    try testing.expect(find("nope") == null);
    try testing.expectEqualStrings(
        "one of \"read-only\", \"ask\", \"auto\", \"full\"",
        expect_of(index_of("mode").?),
    );
    try testing.expect(layers_of("x").contains(.session));
    try testing.expect(!layers_of("env").contains(.session));
    try testing.expect(!layers_of("env").contains(.project_shared));
    try testing.expect(is_removed("subagents_budget"));
    try testing.expect(is_own_key("x-ymir/start"));
}

test "settings table: verb_models lookup and expect text" {
    const setting = find("verb_models") orelse return error.MissingKey;
    try testing.expectEqual(Kind.verb_models, setting.kind);
    try testing.expectEqualStrings(
        "an object of start verb or \"default\" to {model, effort, allowed}",
        expect_of(index_of("verb_models").?),
    );
    try testing.expect(layers_of("verb_models").contains(.session));
    try testing.expectEqual(VerbModelKey.default, std.meta.stringToEnum(VerbModelKey, "default").?);
    try testing.expectEqual(VerbModelKey.oracle, std.meta.stringToEnum(VerbModelKey, "oracle").?);
    try testing.expect(std.meta.stringToEnum(VerbModelKey, "nope") == null);
}
