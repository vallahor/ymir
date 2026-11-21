//! The settings table: every setting the server knows, with its type, default, layers and
//! effect. Validation, the merge, the files and docs/configuration.md all read this table.

const std = @import("std");
const assert = std.debug.assert;
const Mode = @import("../policy/layers.zig").Mode;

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
};

pub const Setting = struct {
    name: []const u8,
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
            .paths => "an array of absolute paths",
            .grants => "an array of non-empty strings",
            .file => "a string: an absolute path or one that starts with \"~/\"",
            .policy => "an object whose \"rules\" is an array of objects",
            .languages => "an array of language entries, each an object with a non-empty \"id\"",
            .test_parsers => "an object of format name to Lua source, a .lua file or null",
            .hosts => "an array of \"host\" or \"host:port\" strings",
            .positive_integer => "an integer of 1 or more",
        };
    }
};

const ALL: Layers = .initMany(&.{ .global, .project_shared, .project, .session });
/// The shared project file may not set these either (shared narrowing).
const NO_SESSION: Layers = .initMany(&.{ .global, .project });
const PROJECT_TOO: Layers = .initMany(&.{ .global, .project_shared, .project });
const PROJECT_AND_SESSION: Layers = .initMany(&.{ .project, .session });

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
pub const ON_OFF = [_][]const u8{ "on", "off" };
pub const OFF_ON = [_][]const u8{ "off", "on" };
/// The tags of `stream.Mode` (codemode/stream.zig; layers.zig checks that they agree).
pub const CODEMODE_STREAM_VALUES = [_][]const u8{ "on", "reads", "off" };
pub const EFFORT_ESCALATE_VALUES = [_][]const u8{ "off", "on", "force" };
pub const SESSION_START_VALUES = [_][]const u8{ "launch_folder", "git_root" };

/// Keys that no layer may set any more: they are not merged and a write of them is refused.
pub const REMOVED = [_][]const u8{"workers_budget"};

/// Every setting, in the order docs/configuration.md lists them.
pub const SETTINGS = [_]Setting{
    .{ .name = "mode", .kind = .choice, .choices = &MODES, .default = "\"auto\"", .layers = ALL, .effect = "The security mode: what asks. read-only denies writes, ask asks for every action that is not a read inside the workspace, auto and full allow all. The shared project file applies it only when it is not wider than the layers below." },
    .{ .name = "model", .kind = .model, .layers = ALL, .effect = "The model a session runs." },
    .{ .name = "fallback", .kind = .model, .layers = ALL, .effect = "The model to use when model is not usable here." },
    .{ .name = "thinking", .kind = .choice, .choices = &THINKING_VALUES, .default = "\"adaptive\"", .layers = ALL, .effect = "The thinking level of requests." },
    .{ .name = "context", .kind = .object, .layers = ALL, .effect = "Context window limits; each layer's object merges field by field into the fold policy." },
    .{ .name = "tools_mode", .kind = .choice, .choices = &TOOLS_MODES, .default = "\"all\"", .layers = ALL, .effect = "The tools the provider gets: all sends every tool and codemode, codemode sends codemode alone. The environment variable YMIR_TOOLS overrides it." },
    .{ .name = "tools_mode_models", .kind = .tools_models, .layers = ALL, .effect = "A model's own tools mode, over tools_mode. A layer replaces the object of the layers below whole." },
    .{ .name = "sandbox", .kind = .choice, .choices = &SANDBOX_VALUES, .default = "\"on\"", .layers = ALL, .effect = "The OS sandbox around the agent's shells, in every mode. The shared project file may only set it to on." },
    .{ .name = "sandbox_net", .kind = .choice, .choices = &SANDBOX_NET_VALUES, .default = "\"allowlist\"", .layers = ALL, .effect = "The network of sandboxed shells: off, localhost only, the hosts of net_allow, or open. The shared project file may only narrow it (off < localhost < allowlist < on)." },
    .{ .name = "net_allow", .kind = .hosts, .layers = NO_SESSION, .effect = "The hosts sandboxed shells may reach when sandbox_net is allowlist. A leading *. matches every subdomain; no port means ports 80 and 443; :* means every port." },
    .{ .name = "sandbox_bash", .kind = .choice, .choices = &SANDBOX_BASH_VALUES, .default = "\"all\"", .layers = ALL, .effect = "In ask mode, which sandboxed bash calls run without a card: none, read-only commands, or all. The shared project file may only narrow it (ask < read < all)." },
    .{ .name = "policy", .kind = .policy, .layers = ALL, .effect = "The security policy rules. Every layer keeps its own rules; the shared project file gives only its deny and ask rules. A bad value fails closed." },
    .{ .name = "secret_grants", .kind = .paths, .layers = PROJECT_AND_SESSION, .effect = "Hidden paths the user allowed. The project local and session lists add up." },
    .{ .name = "policy_grants", .kind = .grants, .layers = PROJECT_AND_SESSION, .effect = "Asked actions the user allowed (\"<kind> <target>\"). The project local and session lists add up." },
    .{ .name = "env", .kind = .object, .layers = NO_SESSION, .effect = "Environment variables for the agent's processes." },
    .{ .name = "secrets", .kind = .any, .layers = NO_SESSION, .effect = "Secret values the server masks and passes to tools." },
    .{ .name = "roots_file", .kind = .file, .layers = NO_SESSION, .effect = "The user's library roots file, in place of ~/.ymir/roots.json." },
    .{ .name = "codemode_stream", .kind = .choice, .choices = &CODEMODE_STREAM_VALUES, .default = "\"on\"", .layers = ALL, .effect = "What a codemode call runs while the model still writes it: on runs each complete statement at once, effects too, while no policy layer is set (under a layer, as reads); reads starts its literal reads early and the rest at the end; off runs it all at the end. The environment variable YMIR_CODEMODE_STREAM overrides it." },
    .{ .name = "effort_escalate", .kind = .choice, .choices = &EFFORT_ESCALATE_VALUES, .default = "\"off\"", .layers = ALL, .effect = "After a structured failure, send the next request one effort level up: on where the prompt cache keeps, force always, off never." },
    .{ .name = "session_start", .kind = .choice, .choices = &SESSION_START_VALUES, .default = "\"launch_folder\"", .layers = PROJECT_TOO, .effect = "Where a new session starts: the folder where ymir was started (or the path given), or the project root (the first folder at or above it with a .git entry)." },
    .{ .name = "claim_policy", .kind = .any, .layers = PROJECT_TOO, .effect = "How workers claim files." },
    .{ .name = "checks", .kind = .any, .layers = PROJECT_TOO, .effect = "The project's checks." },
    .{ .name = "gate", .kind = .any, .layers = PROJECT_TOO, .effect = "The gate a worker's result passes before a merge." },
    .{ .name = "share_policy", .kind = .any, .layers = PROJECT_TOO, .effect = "What a shared session may show." },
    .{ .name = "review_risky", .kind = .choice, .choices = &OFF_ON, .default = "\"off\"", .layers = ALL, .effect = "A risky diff in a worker's report gets an independent review." },
    .{ .name = "review_model", .kind = .model, .layers = ALL, .effect = "The model of that review; unset: the reviewer of the workers' settings." },
    .{ .name = "review_timeout", .kind = .positive_integer, .default = "15", .layers = ALL, .effect = "Minutes before a review counts as failed." },
    .{ .name = "languages", .kind = .languages, .layers = ALL, .effect = "What the server knows per language, merged over the built-in list: an entry with a known id replaces the fields it gives, \"remove\": true removes the id, a new id goes first." },
    .{ .name = "test_parsers", .kind = .test_parsers, .layers = ALL, .effect = "Test-output parsers in Lua by format name, over the bundled ones; null removes a name. Only the global layer may name a .lua file." },
    .{ .name = "auto_download", .kind = .choice, .choices = &OFF_ON, .default = "\"off\"", .layers = NO_SESSION, .effect = "Install a pinned tree-sitter grammar the first time a file needs it: the server downloads its files and compiles them. Off, nothing downloads or compiles by itself; the grammar stays not installed and its files get the line finder." },
};

comptime {
    @setEvalBranchQuota(20_000);
    for (SETTINGS, 0..) |setting, index| {
        assert(setting.name.len > 0);
        assert(!setting.layers.contains(.default));
        assert((setting.kind == .choice) == (setting.choices.len > 0));
        for (SETTINGS[0..index]) |earlier| assert(!std.mem.eql(u8, earlier.name, setting.name));
    }
}

/// The setting named `name`; null: a key the table does not know (any value, any layer).
pub fn find(name: []const u8) ?*const Setting {
    inline for (&SETTINGS) |*setting| {
        if (std.mem.eql(u8, setting.name, name)) return setting;
    }
    return null;
}

/// The index of a setting in SETTINGS.
pub fn index_of(name: []const u8) ?u32 {
    inline for (SETTINGS, 0..) |setting, index| {
        if (std.mem.eql(u8, setting.name, name)) return index;
    }
    return null;
}

/// The `expect` text of the setting at `index`.
pub fn expect_of(index: u32) []const u8 {
    assert(index < SETTINGS.len);
    inline for (SETTINGS, 0..) |setting, at| {
        if (at == index) return comptime setting.expect();
    }
    unreachable;
}

pub fn is_removed(name: []const u8) bool {
    for (REMOVED) |removed| {
        if (std.mem.eql(u8, removed, name)) return true;
    }
    return false;
}

/// The layers that may set `name`: the table's, or every layer for an unknown key.
pub fn layers_of(name: []const u8) Layers {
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
    try testing.expectEqualStrings("one of \"read-only\", \"ask\", \"auto\", \"full\"", expect_of(index_of("mode").?));
    try testing.expect(layers_of("x").contains(.session));
    try testing.expect(!layers_of("env").contains(.session));
    try testing.expect(!layers_of("env").contains(.project_shared));
    try testing.expect(is_removed("workers_budget"));
    try testing.expect(is_own_key("x-ymir/start"));
}
