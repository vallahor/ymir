//! The settings layers and their merge. A layer is the ordered members of one settings file,
//! each value as compact JSON text. The most specific layer that sets a key wins; a value that
//! fails its setting's check, or sits in a layer that may not set the key, is refused and the
//! layer below gives the key. Two keys add up instead: `policy` (every layer keeps its rules)
//! and the grant lists (`secret_grants`, `policy_grants`: the project local and session lists).
//! The shared project file comes from the repository, so it only narrows (`shared_narrow`).

const std = @import("std");
const assert = std.debug.assert;
const table = @import("table.zig");
const paths = @import("../platform/paths.zig");
const Document = @import("../wire/document.zig");
const Index = Document.Index;
const codec = @import("../wire/codec.zig");
const StreamMode = @import("../codemode/stream.zig").Mode;
const EffortMode = @import("../agent/effort_escalate.zig").Mode;
const ToolsMode = @import("../agent/tools.zig").Mode;
const ThinkingLevel = @import("../agent/thinking.zig").Level;
const ThinkingDisplay = @import("../providers/types.zig").ThinkingDisplay;
const notice_module = @import("../agent/notice.zig");
pub const NoticeCategory = notice_module.Category;
pub const NoticeToggles = notice_module.Toggles;
const SearchOrder = @import("../search/backends.zig").Order;
const ClaudeAttribution = @import("../runner/claude_settings.zig").Attribution;
const backend_products = @import("../backend/products.zig");
pub const BackendId = backend_products.ProductId;
const sandbox_level = @import("../sandbox/level.zig");
const Level = sandbox_level.Level;
const policy_layers = @import("../policy/layers.zig");
const strategy = @import("../subagent/strategy.zig");

pub const Layer = table.Layer;
pub const Layers = table.Layers;
pub const PolicySwitch = table.PolicySwitch;
pub const PolicyDefault = table.PolicyDefault;
/// The most members a layer holds; a file with more is refused.
pub const MEMBERS_MAX: u32 = 1024;
/// The most entries of one layer's `languages` value; a longer value is refused.
pub const LANGUAGE_ENTRIES_MAX: u32 = 256;

pub const Member = struct {
    key: []const u8,
    /// Compact JSON text.
    value: []const u8,
};

/// One layer's members in file order; keys are unique.
pub const Values = struct {
    members: []const Member = &.{},

    pub fn get(values: Values, key: []const u8) ?[]const u8 {
        for (values.members) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }
};

/// Every layer; `.default` is not read (the table holds the defaults).
pub const Stack = std.EnumArray(Layer, Values);

pub fn empty_stack() Stack {
    return .initFill(.{});
}

/// Is `text` a valid value of `setting`? Text that is not JSON is never valid.
pub fn valid(
    gpa: std.mem.Allocator,
    setting: *const table.Setting,
    text: []const u8,
) std.mem.Allocator.Error!bool {
    var document = Document.parse(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer document.deinit(gpa);
    return valid_document(&document, setting);
}

/// Is `text` one JSON value?
pub fn is_json(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!bool {
    var document = Document.parse(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    document.deinit(gpa);
    return true;
}

fn valid_document(document: *const Document, setting: *const table.Setting) bool {
    const root: Index = .root;
    const tag = document.tag(root);
    switch (setting.kind) {
        .any => return true,
        .choice => return tag == .string and is_choice(setting.choices, document.string(root)),
        .model => return tag == .string and is_model(document.string(root)),
        .object => return tag == .object,
        .tools_models => {
            if (tag != .object) return false;
            for (0..document.len(root)) |position| {
                const entry = document.member(root, @intCast(position));
                if (!is_model(entry.name)) return false;
                if (document.tag(entry.value) != .string) return false;
                if (!is_choice(&table.TOOLS_MODES, document.string(entry.value))) return false;
            }
            return true;
        },
        .paths, .grants, .hosts => {
            if (tag != .array) return false;
            for (0..document.len(root)) |position| {
                const item = document.element(root, @intCast(position));
                if (document.tag(item) != .string) return false;
                const text = document.string(item);
                const ok = switch (setting.kind) {
                    .paths => paths.is_absolute(paths.Os.native, text) or
                        std.mem.startsWith(u8, text, HOME_PREFIX),
                    .grants => text.len > 0,
                    .hosts => is_host(text),
                    else => unreachable,
                };
                if (!ok) return false;
            }
            return true;
        },
        .file => {
            if (tag != .string) return false;
            const text = document.string(root);
            return paths.is_absolute(paths.Os.native, text) or std.mem.startsWith(u8, text, "~/");
        },
        .policy => {
            if (tag != .object) return false;
            for (std.enums.values(policy_layers.SimpleRuleList)) |list_kind| {
                const list = document.find(root, @tagName(list_kind)) orelse continue;
                if (document.tag(list) != .array) return false;
                for (0..document.len(list)) |position| {
                    const item = document.element(list, @intCast(position));
                    if (document.tag(item) != .string) return false;
                    if (std.mem.trim(u8, document.string(item), " \t").len == 0) return false;
                }
            }
            const rules = document.find(root, "rules") orelse return true;
            if (document.tag(rules) != .array) return false;
            for (0..document.len(rules)) |position| {
                if (document.tag(document.element(rules, @intCast(position))) != .object)
                    return false;
            }
            return true;
        },
        .languages => return valid_languages(document),
        .test_parsers => {
            if (tag != .object) return false;
            for (0..document.len(root)) |position| {
                const entry = document.member(root, @intCast(position));
                if (entry.name.len == 0) return false;
                switch (document.tag(entry.value)) {
                    .null => {},
                    .string => if (document.string(entry.value).len == 0) return false,
                    else => return false,
                }
            }
            return true;
        },
        .positive_integer => return tag == .integer and document.integer(root) >= 1,
        .unsigned_integer => return tag == .integer and
            std.math.cast(u32, document.integer(root)) != null,
        .boolean => return tag == .true or tag == .false,
        .backends => return valid_backends(document),
        .verb_models => return valid_verb_models(document),
        .strategies => return valid_strategies(document),
        .strategy_skill => return valid_strategy_skill(document),
        .strategy_trial => return valid_strategy_trial(document),
        .subagent_routes => return valid_subagent_routes(document),
    }
}

/// The fields of one `verb_models` entry.
const VerbModelField = enum { model, effort, allowed };

/// The most models of one `verb_models` `allowed` list; a longer list is refused.
pub const VERB_ALLOWED_MAX: u32 = 64;

/// An object of start verb (or `default`) to `{model?, effort?, allowed?}`.
fn valid_verb_models(document: *const Document) bool {
    if (document.tag(.root) != .object) return false;
    for (0..document.len(.root)) |position| {
        const entry = document.member(.root, @intCast(position));
        if (std.meta.stringToEnum(table.VerbModelKey, entry.name) == null) return false;
        if (!valid_verb_entry(document, entry.value)) return false;
    }
    return true;
}

fn valid_verb_entry(document: *const Document, entry: Index) bool {
    if (document.tag(entry) != .object) return false;
    for (0..document.len(entry)) |position| {
        const item = document.member(entry, @intCast(position));
        const field = std.meta.stringToEnum(VerbModelField, item.name) orelse return false;
        const ok = switch (field) {
            .model => document.tag(item.value) == .string and
                is_model(document.string(item.value)),
            .effort => document.tag(item.value) == .string and
                std.meta.stringToEnum(table.VerbEffort, document.string(item.value)) != null,
            .allowed => valid_allowed_models(document, item.value),
        };
        if (!ok) return false;
    }
    return true;
}

/// A non-empty array of at most VERB_ALLOWED_MAX `provider/id` strings.
fn valid_allowed_models(document: *const Document, list: Index) bool {
    if (document.tag(list) != .array) return false;
    const count = document.len(list);
    if (count == 0 or count > VERB_ALLOWED_MAX) return false;
    for (0..count) |position| {
        const item = document.element(list, @intCast(position));
        if (document.tag(item) != .string) return false;
        if (!is_model(document.string(item))) return false;
    }
    return true;
}

/// The most route entries per role in `subagent_routes`.
pub const SUBAGENT_ROUTES_MAX: u32 = 16;

/// The most bytes of a `strategy_skill` name.
pub const STRATEGY_SKILL_BYTES_MAX: usize = 256;

/// An object of `TaskKind` to a parsed `StrategyRef` string.
fn valid_strategies(document: *const Document) bool {
    if (document.tag(.root) != .object) return false;
    for (0..document.len(.root)) |position| {
        const entry = document.member(.root, @intCast(position));
        _ = strategy.TaskKind.parse(entry.name) catch return false;
        if (document.tag(entry.value) != .string) return false;
        _ = strategy.StrategyRef.parse(document.string(entry.value)) catch return false;
    }
    return true;
}

const StrategyTrialField = enum { candidate, every };

/// An object of `TaskKind` to `{"candidate": <StrategyRef>, "every": <positive integer>}`.
fn valid_strategy_trial(document: *const Document) bool {
    if (document.tag(.root) != .object) return false;
    for (0..document.len(.root)) |position| {
        const entry = document.member(.root, @intCast(position));
        _ = std.meta.stringToEnum(strategy.TaskKind, entry.name) orelse return false;
        if (document.tag(entry.value) != .object) return false;
        var has_candidate = false;
        var has_every = false;
        for (0..document.len(entry.value)) |field_pos| {
            const field = document.member(entry.value, @intCast(field_pos));
            const tag = std.meta.stringToEnum(StrategyTrialField, field.name) orelse return false;
            switch (tag) {
                .candidate => {
                    if (has_candidate) return false;
                    if (document.tag(field.value) != .string) return false;
                    _ = strategy.StrategyRef.parse(document.string(field.value)) catch
                        return false;
                    has_candidate = true;
                },
                .every => {
                    if (has_every) return false;
                    if (document.tag(field.value) != .integer) return false;
                    const every = document.integer(field.value);
                    if (every < 1 or std.math.cast(u32, every) == null) return false;
                    has_every = true;
                },
            }
        }
        if (!has_candidate or !has_every) return false;
    }
    return true;
}

/// A non-empty skill name without leading/trailing whitespace or control bytes.
fn valid_strategy_skill(document: *const Document) bool {
    if (document.tag(.root) != .string) return false;
    const name = document.string(.root);
    if (name.len == 0 or name.len > STRATEGY_SKILL_BYTES_MAX) return false;
    for (name) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
    }
    return true;
}

/// An object of `RouteRole` to a non-empty array of `provider/model@effort` strings.
fn valid_subagent_routes(document: *const Document) bool {
    if (document.tag(.root) != .object) return false;
    for (0..document.len(.root)) |position| {
        const entry = document.member(.root, @intCast(position));
        _ = strategy.RouteRole.parse(entry.name) catch return false;
        if (document.tag(entry.value) != .array) return false;
        const count = document.len(entry.value);
        if (count == 0 or count > SUBAGENT_ROUTES_MAX) return false;
        for (0..count) |index| {
            const item = document.element(entry.value, @intCast(index));
            if (document.tag(item) != .string) return false;
            _ = strategy.RouteEntry.parse(document.string(item)) catch return false;
        }
    }
    return true;
}

fn is_choice(choices: []const []const u8, text: []const u8) bool {
    for (choices) |choice| {
        if (std.mem.eql(u8, choice, text)) return true;
    }
    return false;
}

/// The most bytes of a model setting.
pub const MODEL_BYTES_MAX = 256;

/// `provider/id`: both parts not empty, at most MODEL_BYTES_MAX bytes, no space or control byte.
fn is_model(text: []const u8) bool {
    if (text.len > MODEL_BYTES_MAX) return false;
    for (text) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
    }
    const slash = std.mem.findScalar(u8, text, '/') orelse return false;
    return slash > 0 and slash < text.len - 1;
}

/// `host` or `host:port`: a name or an IP literal (IPv6 in brackets), an optional leading `*.`,
/// a port of 1 to 65535 or `*`.
fn is_host(text: []const u8) bool {
    if (text.len == 0 or text.len > 255) return false;
    var host = text;
    var port: []const u8 = "";
    if (host[0] == '[') {
        const close = std.mem.findScalar(u8, host, ']') orelse return false;
        if (close < 2) return false;
        const rest = host[close + 1 ..];
        if (rest.len > 0) {
            if (rest[0] != ':') return false;
            port = rest[1..];
            if (port.len == 0) return false;
        }
        host = host[1..close];
        for (host) |c| {
            if (!std.ascii.isHex(c) and c != ':' and c != '.') return false;
        }
    } else {
        if (std.mem.findScalarLast(u8, host, ':')) |colon| {
            port = host[colon + 1 ..];
            host = host[0..colon];
            if (port.len == 0) return false;
        }
        if (std.mem.startsWith(u8, host, "*.")) host = host[2..];
        if (host.len == 0) return false;
        for (host) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_') return false;
        }
    }
    if (port.len == 0 or std.mem.eql(u8, port, "*")) return true;
    const number = std.fmt.parseInt(u16, port, 10) catch return false;
    return number >= 1;
}

/// A language list: an array of objects, each with a non-empty string `id`; known fields only,
/// each of its type or null (null removes the field); `"remove": true` removes the id.
fn valid_languages(document: *const Document) bool {
    const root: Index = .root;
    if (document.tag(root) != .array) return false;
    if (document.len(root) > LANGUAGE_ENTRIES_MAX) return false;
    for (0..document.len(root)) |position| {
        const entry = document.element(root, @intCast(position));
        if (document.tag(entry) != .object) return false;
        const id = document.find(entry, "id") orelse return false;
        if (document.tag(id) != .string or document.string(id).len == 0) return false;
        for (0..document.len(entry)) |field| {
            const item = document.member(entry, @intCast(field));
            if (!valid_language_field(document, item.name, item.value)) return false;
        }
    }
    return true;
}

/// Allowed sub-keys of one `backends.<id>` object. Arbitrary argv or flags are never permitted.
pub const BackendField = enum {
    path,
    max_children,
};

/// Typed configuration for one agent backend from merged `backends.<id>`.
pub const BackendConfig = struct {
    path: ?[]const u8 = null,
    max_children: ?u32 = null,
};

fn valid_backends(document: *const Document) bool {
    const root: Index = .root;
    if (document.tag(root) != .object) return false;
    for (0..document.len(root)) |position| {
        const entry = document.member(root, @intCast(position));
        if (backend_products.parse_id(entry.name) == null) return false;
        if (document.tag(entry.value) != .object) return false;
        for (0..document.len(entry.value)) |field| {
            const item = document.member(entry.value, @intCast(field));
            const kind = std.meta.stringToEnum(BackendField, item.name) orelse return false;
            switch (kind) {
                .path => {
                    if (document.tag(item.value) != .string) return false;
                    const text = document.string(item.value);
                    if (text.len == 0) return false;
                    if (!paths.is_absolute(paths.Os.native, text) and
                        !std.mem.startsWith(u8, text, HOME_PREFIX)) return false;
                },
                .max_children => {
                    if (document.tag(item.value) != .integer) return false;
                    const n = std.math.cast(u32, document.integer(item.value)) orelse return false;
                    if (n < 1) return false;
                },
            }
        }
    }
    return true;
}

/// The fields of a language entry.
pub const LanguageField = enum {
    id,
    grammar,
    comment,
    icon,
    remove,
    extensions,
    files,
    markers,
    block,
    interpreters,
    tools,
    test_files,
    skills,
    lint,
    @"test",
    test_commands,
    check_commands,
};

fn valid_language_field(document: *const Document, name: []const u8, value: Index) bool {
    const field = std.meta.stringToEnum(LanguageField, name) orelse return false;
    const tag = document.tag(value);
    if (tag == .null) return field != .id and field != .remove;
    switch (field) {
        .id, .grammar, .comment, .icon => return tag == .string and document.string(
            value,
        ).len > 0,
        .remove => return tag == .true or tag == .false,
        .files,
        .markers,
        .block,
        .interpreters,
        .tools,
        .test_files,
        .skills,
        => return is_word_list(
            document,
            value,
        ),
        .extensions => {
            if (!is_word_list(document, value)) return false;
            for (0..document.len(value)) |position| {
                const text = document.string(document.element(value, @intCast(position)));
                if (text[0] != '.') return false;
            }
            return true;
        },
        .lint => {
            if (tag != .object) return false;
            const id = document.find(value, "id") orelse return false;
            return document.tag(id) == .string and document.string(id).len > 0;
        },
        .@"test" => return is_command(document, value),
        .test_commands => {
            if (tag != .array) return false;
            for (0..document.len(value)) |position| {
                if (!is_command(document, document.element(value, @intCast(position))))
                    return false;
            }
            return true;
        },
        .check_commands => {
            if (tag != .array) return false;
            for (0..document.len(value)) |position| {
                const argv = document.element(value, @intCast(position));
                if (!is_word_list(document, argv) or document.len(argv) == 0) return false;
            }
            return true;
        },
    }
}

/// An array of non-empty strings.
fn is_word_list(document: *const Document, value: Index) bool {
    if (document.tag(value) != .array) return false;
    for (0..document.len(value)) |position| {
        const item = document.element(value, @intCast(position));
        if (document.tag(item) != .string or document.string(item).len == 0) return false;
    }
    return true;
}

/// `{"run": a non-empty argv, "args"?: string[], "filter"?: a string, "format"?: a string}`.
fn is_command(document: *const Document, value: Index) bool {
    if (document.tag(value) != .object) return false;
    var has_run = false;
    for (0..document.len(value)) |position| {
        const entry = document.member(value, @intCast(position));
        const field = std.meta.stringToEnum(
            enum { run, args, filter, format },
            entry.name,
        ) orelse return false;
        switch (field) {
            .run => {
                if (!is_word_list(document, entry.value) or document.len(entry.value) == 0)
                    return false;
                has_run = true;
            },
            .args => if (!is_word_list(document, entry.value)) return false,
            .filter, .format => if (document.tag(entry.value) != .string) return false,
        }
    }
    return has_run;
}

/// One key's effective value.
pub const Value = struct {
    key: []const u8,
    /// Compact JSON text; null: no layer and no default gives it.
    value: ?[]const u8 = null,
    from: Layer = .default,
    /// Each layer's own value; `.default` holds the default.
    chain: std.EnumArray(Layer, ?[]const u8) = .initFill(null),
    /// The layers whose value failed the check or that may not set the key.
    refused: Layers = .{},
};

/// The effective value of `key`. The strings are views into `stack` and the table.
pub fn merge(
    gpa: std.mem.Allocator,
    stack: *const Stack,
    key: []const u8,
) std.mem.Allocator.Error!Value {
    var result: Value = .{ .key = key };
    if (table.is_removed(key) or table.is_ignored(key)) return result;
    const setting = table.find(key);
    if (setting) |known| {
        if (known.default.len > 0) {
            result.chain.set(.default, known.default);
            result.value = known.default;
        }
    }
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        const text = stack.get(layer).get(key) orelse continue;
        result.chain.set(layer, text);
        const allowed = table.layers_of(key).contains(layer);
        const ok = if (setting) |known| try valid(gpa, known, text) else true;
        if (!allowed or !ok or
            (layer == .project_shared and !shared_allows(key, text, result.value orelse "")))
        {
            result.refused.insert(layer);
            continue;
        }
        result.value = text;
        result.from = layer;
    }
    return result;
}

/// The effective values of every table setting and every other key a layer sets, by name.
/// Removed keys are left out. Free the slice with `gpa`; the strings are views.
pub fn merge_all(gpa: std.mem.Allocator, stack: *const Stack) std.mem.Allocator.Error![]Value {
    const names = try key_names(gpa, &.{stack});
    defer gpa.free(names);
    const out = try gpa.alloc(Value, names.len);
    errdefer gpa.free(out);
    for (names, out) |name, *value| value.* = try merge(gpa, stack, name);
    return out;
}

/// Every table setting and every key of the stacks, once, sorted by name, removed keys left out.
fn key_names(
    gpa: std.mem.Allocator,
    stacks: []const *const Stack,
) std.mem.Allocator.Error![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(gpa);
    for (table.SETTINGS) |setting| try names.append(gpa, setting.name);
    for (stacks) |stack| {
        for (stack.values) |values| {
            for (values.members) |entry| {
                if (table.is_removed(entry.key) or table.is_ignored(entry.key)) continue;
                if (contains(names.items, entry.key)) continue;
                try names.append(gpa, entry.key);
            }
        }
    }
    std.mem.sort([]const u8, names.items, {}, less_than);
    return names.toOwnedSlice(gpa);
}

fn contains(list: []const []const u8, text: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The keys whose effective value differs between two stacks, sorted by name: one
/// `settings.updated` each. The names are views into the stacks and the table.
pub fn changed_keys(
    gpa: std.mem.Allocator,
    before: *const Stack,
    after: *const Stack,
) std.mem.Allocator.Error![][]const u8 {
    const names = try key_names(gpa, &.{ before, after });
    defer gpa.free(names);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (names) |name| {
        const old = try merge(gpa, before, name);
        const new = try merge(gpa, after, name);
        const same = if (old.value) |a|
            (if (new.value) |b| std.mem.eql(u8, a, b) else false)
        else
            new.value == null;
        if (!same) try out.append(gpa, name);
    }
    return out.toOwnedSlice(gpa);
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "settings idle alarm: the settings edge refuses invalid values" {
    for ([_][]const u8{ "-1", "1.5", "\"20\"", "4294967296" }) |value| {
        try testing.expectEqual(.bad_value, try write_check(
            testing.allocator,
            .project,
            "idle_alarm_min",
            value,
        ));
    }
    try testing.expectEqual(.ok, try write_check(
        testing.allocator,
        .project,
        "idle_alarm_min",
        "0",
    ));
}

pub const WriteCheck = enum {
    ok,
    /// The layer may not set the key (wire error setting_scope).
    scope,
    /// Not JSON, or not the setting's kind of value (wire error invalid_params).
    bad_value,
    /// A removed key: no layer takes it (invalid_params).
    removed,
};

/// May `layer` set `key` to `value` (compact JSON text; null removes the key)?
pub fn write_check(
    gpa: std.mem.Allocator,
    layer: Layer,
    key: []const u8,
    value: ?[]const u8,
) std.mem.Allocator.Error!WriteCheck {
    if (table.is_removed(key)) return .removed;
    if (table.is_own_key(key)) return .scope;
    if (layer == .default or !table.layers_of(key).contains(layer)) return .scope;
    const text = value orelse return .ok;
    if (layer == .project_shared and table.key_of(key) == .net_allow) return .scope;
    if (table.find(key)) |setting| {
        if (!try valid(gpa, setting, text)) return .bad_value;
        return .ok;
    }
    return if (try is_json(gpa, text)) .ok else .bad_value;
}

/// The text of a refusal, as files and settings/write report it.
pub fn write_refusal(
    w: *std.Io.Writer,
    layer: Layer,
    key: []const u8,
    check: WriteCheck,
) std.Io.Writer.Error!void {
    switch (check) {
        .ok => unreachable,
        .scope => {
            try w.print("the {s} layer may not set ", .{layer.name()});
            try codec.write_string(w, key);
        },
        .bad_value => {
            try codec.write_string(w, key);
            if (table.index_of(key)) |index| {
                try w.print(": the value must be {s}", .{table.expect_of(index)});
            } else try w.writeAll(": the value is not JSON");
        },
        .removed => {
            try codec.write_string(w, key);
            try w.writeAll(": this setting was removed and is not read");
        },
    }
}

/// The text of a JSON string value without its quotes; null when `text` is not a string
/// without escapes (choice values never hold one).
pub fn plain_string(text: []const u8) ?[]const u8 {
    if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return null;
    const inner = text[1 .. text.len - 1];
    if (std.mem.findAny(u8, inner, "\\\"") != null) return null;
    return inner;
}

/// The user roots file named by the global or project-local settings.
pub fn library_roots_file(
    arena: std.mem.Allocator,
    stack: *const Stack,
) error{OutOfMemory}![]const u8 {
    const value = (try merge(arena, stack, "roots_file")).value orelse return "";
    return std.json.parseFromSliceLeaky([]const u8, arena, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => "",
    };
}

pub const PolicyText = struct {
    from: Layer,
    /// JSON text, a view into the stack.
    text: []const u8,
};

pub const PolicyTexts = struct {
    items: [4]PolicyText = undefined,
    len: u32 = 0,

    pub fn slice(texts: *const PolicyTexts) []const PolicyText {
        return texts.items[0..texts.len];
    }
};

/// Each layer's policy, lowest first. A value that fails the check stays in: the caller fails
/// that layer closed (deny all); it never drops a layer's rules.
pub fn policy_merge(stack: *const Stack) PolicyTexts {
    var out: PolicyTexts = .{};
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        const text = stack.get(layer).get("policy") orelse continue;
        out.items[out.len] = .{ .from = layer, .text = text };
        out.len += 1;
    }
    return out;
}

/// The grants of the project local and session layers (`secret_grants` or `policy_grants`),
/// each once. A value that fails the check is skipped. The strings live in `arena`.
pub fn grants_of(
    arena: std.mem.Allocator,
    stack: *const Stack,
    key: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    const setting = table.find(key).?;
    assert(setting.kind == .paths or setting.kind == .grants);
    var out: std.ArrayList([]const u8) = .empty;
    for ([_]Layer{ .project, .session }) |layer| {
        const text = stack.get(layer).get(key) orelse continue;
        var document = Document.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!valid_document(&document, setting)) continue;
        for (0..document.len(.root)) |position| {
            const item = document.string(document.element(.root, @intCast(position)));
            if (!contains(out.items, item)) try out.append(arena, item);
        }
    }
    return out.toOwnedSlice(arena);
}

/// The start of a path under the home folder in a paths value. `~user/` is not one: the
/// value check refuses it.
pub const HOME_PREFIX = "~/";

/// The granted secret paths of the project local and session layers, each once, with a
/// leading `~/` read as `home`, the home folder of the process. A `~/` path is left out when
/// `home` is empty. The strings live in `arena`.
pub fn secret_grants_of(
    arena: std.mem.Allocator,
    stack: *const Stack,
    home: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    const grants = try grants_of(arena, stack, "secret_grants");
    var out: std.ArrayList([]const u8) = try .initCapacity(arena, grants.len);
    for (grants) |grant| {
        const path = if (std.mem.startsWith(u8, grant, HOME_PREFIX)) path: {
            if (home.len == 0) continue;
            break :path try std.fs.path.join(arena, &.{ home, grant[HOME_PREFIX.len..] });
        } else grant;
        if (!contains(out.items, path)) out.appendAssumeCapacity(path);
    }
    return out.items;
}

/// The tools mode of `model`: the environment value (YMIR_TOOLS) `all` or `codemode` decides
/// first; else the model's row of the effective `tools_mode_models`; else `tools_mode`.
pub fn tools_mode_of(
    gpa: std.mem.Allocator,
    stack: *const Stack,
    model: []const u8,
    env_value: ?[]const u8,
) std.mem.Allocator.Error!ToolsMode {
    if (env_value) |value| {
        if (std.meta.stringToEnum(ToolsMode, value)) |mode| return mode;
    }
    const rows = try merge(gpa, stack, "tools_mode_models");
    if (rows.value) |text| {
        var document = Document.parse(gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // merge gives only valid values
        };
        defer document.deinit(gpa);
        // merge gives only valid rows, and their values are the mode's tags.
        if (document.find(.root, model)) |row|
            return std.meta.stringToEnum(ToolsMode, document.string(row)).?;
    }
    const mode = try merge(gpa, stack, "tools_mode");
    // merge gives only one of the table's choices, and they are the mode's tags.
    return std.meta.stringToEnum(ToolsMode, plain_string(mode.value.?).?).?;
}

/// The members of `keys` in each layer of `stack`, copied into `arena`.
pub fn keep_keys(
    arena: std.mem.Allocator,
    stack: *const Stack,
    keys: []const []const u8,
) std.mem.Allocator.Error!Stack {
    var out = empty_stack();
    for (std.enums.values(Layer)) |layer| {
        var kept: std.ArrayList(Member) = .empty;
        for (stack.get(layer).members) |member| {
            for (keys) |key| {
                if (!std.mem.eql(u8, member.key, key)) continue;
                try kept.append(
                    arena,
                    .{ .key = try arena.dupe(
                        u8,
                        member.key,
                    ), .value = try arena.dupe(u8, member.value) },
                );
                break;
            }
        }
        out.set(layer, .{ .members = kept.items });
    }
    return out;
}

/// The `thinking` setting as the requests' level.
pub fn thinking_level(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!ThinkingLevel {
    const merged = try merge(gpa, stack, "thinking");
    // merge gives only one of the table's choices: a level's tag or an older name of one.
    return ThinkingLevel.parse(plain_string(merged.value.?).?).?;
}

/// Where the thinking level in force came from: `thinkingSource` of the session's
/// `x-ymir/state`.
pub const ThinkingSource = enum { session, start_subagent, subagents, project, general, default };

/// The level a parent gave a subagent run, and how: `start{effort=}` or Settings → Subagents.
pub const ThinkingParent = struct {
    level: ThinkingLevel,
    from: enum { start_subagent, subagents },
};

pub const Thinking = struct { level: ThinkingLevel, source: ThinkingSource };

/// The level in force and its source. The first set wins: the session's pick, the parent's
/// level, the project's setting, the global one, adaptive.
/// Reference: src/agent_core/thinking.odin:23 (`thinking_resolve`).
pub fn thinking_in_force(stack: *const Stack, parent: ?ThinkingParent) Thinking {
    if (layer_thinking(stack, .session)) |level| return .{ .level = level, .source = .session };
    if (parent) |given| return .{ .level = given.level, .source = switch (given.from) {
        .start_subagent => .start_subagent,
        .subagents => .subagents,
    } };
    // The project's local file first, then the shared one.
    const project = layer_thinking(stack, .project) orelse layer_thinking(stack, .project_shared);
    if (project) |level| return .{ .level = level, .source = .project };
    if (layer_thinking(stack, .global)) |level| return .{ .level = level, .source = .general };
    return .{ .level = .adaptive, .source = .default };
}

/// The `thinking` value of one layer; null: none or not a level.
fn layer_thinking(stack: *const Stack, layer: Layer) ?ThinkingLevel {
    const json = stack.get(layer).get("thinking") orelse return null;
    return ThinkingLevel.parse(plain_string(json) orelse return null);
}

/// An explicit session pick wins over the parent's effort. The parent wins over other layers.
pub fn thinking_level_with_parent(
    gpa: std.mem.Allocator,
    stack: *const Stack,
    parent: ?ThinkingLevel,
) std.mem.Allocator.Error!ThinkingLevel {
    if (stack.get(.session).get("thinking")) |json| {
        if (plain_string(json)) |text| {
            if (ThinkingLevel.parse(text)) |level| return level;
        }
    }
    if (parent) |level| return level;
    return thinking_level(gpa, stack);
}

comptime {
    assert(table.THINKING_VALUES.len == std.enums.values(ThinkingLevel).len);
    for (table.THINKING_VALUES) |text| assert(std.meta.stringToEnum(ThinkingLevel, text) != null);
}

comptime {
    assert(table.TOOLS_MODES.len == std.enums.values(ToolsMode).len);
    for (table.TOOLS_MODES) |text| assert(std.meta.stringToEnum(ToolsMode, text) != null);
}

/// One name of the test_parsers setting: Lua source, or (`file`) the path of a .lua file that
/// the global layer names.
pub const TestParser = struct { name: []const u8, text: []const u8, file: bool };

/// The user's test-output parsers now: each layer's test_parsers merges over the one below by
/// name, and a null removes the name. A value that names a .lua file (absolute or `~/`, one
/// line) is that file. Only the global layer (the user's own file) may name a file: a path in
/// another layer (the repository's, or one the agent writes) is skipped, so it cannot read a
/// file past the policy into a parser's error text. A layer whose value is not valid is
/// skipped. The strings live in `arena`.
pub fn test_parsers(
    arena: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error![]const TestParser {
    var out: std.ArrayList(TestParser) = .empty;
    const setting = table.find("test_parsers").?;
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        const text = stack.get(layer).get("test_parsers") orelse continue;
        const document = Document.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!valid_document(&document, setting)) continue;
        for (0..document.len(.root)) |position| {
            const entry = document.member(.root, @intCast(position));
            const is_string = document.tag(entry.value) == .string;
            const source = if (is_string) document.string(entry.value) else "";
            const file = is_string and names_lua_file(source);
            if (file and layer != .global) continue;
            for (out.items, 0..) |known, i| {
                if (std.mem.eql(u8, known.name, entry.name)) {
                    _ = out.orderedRemove(i);
                    break;
                }
            }
            if (is_string)
                try out.append(arena, .{ .name = entry.name, .text = source, .file = file });
        }
    }
    return out.items;
}

fn names_lua_file(text: []const u8) bool {
    if (!std.mem.endsWith(u8, text, ".lua") or std.mem.findScalar(u8, text, '\n') != null)
        return false;
    return std.mem.startsWith(u8, text, "/") or std.mem.startsWith(u8, text, "~/");
}

/// The `auto_download` setting: true when it is on.
pub fn auto_download(gpa: std.mem.Allocator, stack: *const Stack) std.mem.Allocator.Error!bool {
    const merged = try merge(gpa, stack, "auto_download");
    // merge gives only one of the table's choices, and they are the tags.
    return std.meta.stringToEnum(OnOff, plain_string(merged.value.?).?).? == .on;
}

/// The `summarize_model` setting (`"provider/id"`), defaulting to `table.SUMMARIZE_MODEL_DEFAULT`.
pub fn summarize_model(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error![]const u8 {
    const val = try merge(gpa, stack, "summarize_model");
    if (val.value) |raw| {
        if (plain_string(raw)) |s| {
            if (is_model(s)) return s;
        }
    }
    return table.SUMMARIZE_MODEL_DEFAULT;
}

pub const VerbModelKey = table.VerbModelKey;
pub const VerbEffort = table.VerbEffort;

/// One verb's `verb_models` entry, with the `default` entry's fields where the verb sets none.
pub const VerbModelSpec = struct {
    model: ?[]const u8 = null,
    effort: ?VerbEffort = null,
    /// Empty: any model may be named.
    allowed: []const []const u8 = &.{},
};

/// The effective `verb_models` entry of `verb`. The strings live in `arena` and `stack`.
pub fn verb_model_of(
    arena: std.mem.Allocator,
    stack: *const Stack,
    verb: VerbModelKey,
) std.mem.Allocator.Error!VerbModelSpec {
    const merged = try merge(arena, stack, @tagName(table.Key.verb_models));
    const text = merged.value orelse return .{};
    const document = Document.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // merge gives only valid values
    };
    var spec: VerbModelSpec = .{};
    // The default entry first; the verb's own fields go over it.
    try verb_entry_apply(arena, &document, .default, &spec);
    if (verb != .default) try verb_entry_apply(arena, &document, verb, &spec);
    return spec;
}

/// Set the fields of `spec` that the entry of `verb` in the valid `document` gives.
fn verb_entry_apply(
    arena: std.mem.Allocator,
    document: *const Document,
    verb: VerbModelKey,
    spec: *VerbModelSpec,
) std.mem.Allocator.Error!void {
    const entry = document.find(.root, @tagName(verb)) orelse return;
    for (0..document.len(entry)) |position| {
        const item = document.member(entry, @intCast(position));
        // valid_verb_models admits only the known fields and values.
        switch (std.meta.stringToEnum(VerbModelField, item.name).?) {
            .model => spec.model = try arena.dupe(u8, document.string(item.value)),
            .effort => spec.effort = std.meta.stringToEnum(
                VerbEffort,
                document.string(item.value),
            ).?,
            .allowed => {
                const count = document.len(item.value);
                assert(count > 0 and count <= VERB_ALLOWED_MAX);
                const models = try arena.alloc([]const u8, count);
                for (models, 0..) |*model, index| {
                    const element = document.element(item.value, @intCast(index));
                    model.* = try arena.dupe(u8, document.string(element));
                }
                spec.allowed = models;
            },
        }
    }
}

/// May a `model=` override name `requested_model` under `spec`?
pub fn is_model_allowed_for_verb(spec: VerbModelSpec, requested_model: []const u8) bool {
    if (spec.allowed.len == 0) return true;
    for (spec.allowed) |model| {
        if (std.mem.eql(u8, model, requested_model)) return true;
    }
    return false;
}

/// Parses the `strategies` setting from a single layer (`.project` or `.session`).
/// Returns an empty map if the layer is disallowed, unset, or holds an invalid value.
pub fn strategies_of_layer(
    arena: std.mem.Allocator,
    stack: *const Stack,
    layer: Layer,
) std.mem.Allocator.Error!strategy.KindMap {
    var out = strategy.empty_kind_map();
    const setting = table.find(@tagName(table.Key.strategies)).?;
    if (!setting.layers.contains(layer)) return out;
    const raw = stack.get(layer).get(@tagName(table.Key.strategies)) orelse return out;
    var document = Document.parse(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return out,
    };
    defer document.deinit(arena);
    if (!valid_strategies(&document)) return out;
    for (0..document.len(.root)) |position| {
        const entry = document.member(.root, @intCast(position));
        const kind = strategy.TaskKind.parse(entry.name) catch unreachable;
        const parsed = strategy.StrategyRef.parse(document.string(entry.value)) catch unreachable;
        const owned: strategy.StrategyRef = switch (parsed) {
            .baked => |b| .{ .baked = b },
            .named => |n| .{ .named = try arena.dupe(u8, n) },
            .file => |p| .{ .file = try arena.dupe(u8, p) },
        };
        out.set(kind, owned);
    }
    return out;
}

/// Reads the `strategy_skill` setting from a single layer (`.project` or `.session`).
/// Returns null if the layer is disallowed, unset, or holds an invalid value.
pub fn strategy_skill_of_layer(
    arena: std.mem.Allocator,
    stack: *const Stack,
    layer: Layer,
) std.mem.Allocator.Error!?[]const u8 {
    const setting = table.find(@tagName(table.Key.strategy_skill)).?;
    if (!setting.layers.contains(layer)) return null;
    const raw = stack.get(layer).get(@tagName(table.Key.strategy_skill)) orelse return null;
    var document = Document.parse(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer document.deinit(arena);
    if (!valid_strategy_skill(&document)) return null;
    return try arena.dupe(u8, document.string(.root));
}

/// Parses the project-only `strategy_trial` setting from a single layer.
/// Returns an empty map if the layer is disallowed, unset, or holds an invalid value.
pub fn strategy_trial_of_layer(
    arena: std.mem.Allocator,
    stack: *const Stack,
    layer: Layer,
) std.mem.Allocator.Error!strategy.TrialMap {
    var out = strategy.empty_trial_map();
    const setting = table.find(@tagName(table.Key.strategy_trial)).?;
    if (!setting.layers.contains(layer)) return out;
    const raw = stack.get(layer).get(@tagName(table.Key.strategy_trial)) orelse return out;
    var document = Document.parse(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return out,
    };
    defer document.deinit(arena);
    if (!valid_strategy_trial(&document)) return out;
    for (0..document.len(.root)) |position| {
        const entry = document.member(.root, @intCast(position));
        const kind = std.meta.stringToEnum(strategy.TaskKind, entry.name) orelse unreachable;
        var candidate: ?strategy.StrategyRef = null;
        var every: u32 = 0;
        for (0..document.len(entry.value)) |field_pos| {
            const field = document.member(entry.value, @intCast(field_pos));
            const tag = std.meta.stringToEnum(StrategyTrialField, field.name) orelse unreachable;
            switch (tag) {
                .candidate => {
                    const parsed = strategy.StrategyRef.parse(document.string(field.value)) catch
                        unreachable;
                    candidate = switch (parsed) {
                        .baked => |b| .{ .baked = b },
                        .named => |n| .{ .named = try arena.dupe(u8, n) },
                        .file => |p| .{ .file = try arena.dupe(u8, p) },
                    };
                },
                .every => {
                    every = @intCast(document.integer(field.value));
                },
            }
        }
        out.set(kind, .{ .candidate = candidate.?, .every = every });
    }
    return out;
}

/// Reads the merged `subagent_routes` table across allowed layers
/// (session over project over global, merged per role).
pub fn subagent_routes_table(
    arena: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!strategy.RouteTable {
    const key = @tagName(table.Key.subagent_routes);
    const allowed = table.layers_of(key);
    var out: strategy.RouteTable = .empty;
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        if (!allowed.contains(layer)) continue;
        const text = stack.get(layer).get(key) orelse continue;
        const parsed = strategy.parse_subagent_routes(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        out = out.merge(parsed);
    }
    return out;
}

/// Reads the merged `subagent_routes` list for `role` across allowed layers
/// (session over project over global, merged per role).
pub fn subagent_routes_of(
    arena: std.mem.Allocator,
    stack: *const Stack,
    role: strategy.RouteRole,
) std.mem.Allocator.Error![]const strategy.RouteEntry {
    const routes = try subagent_routes_table(arena, stack);
    return routes.get(role);
}

/// The idle alarm delay. `merge` refuses a layer whose value is not a u32 JSON integer.
pub fn idle_alarm_min(gpa: std.mem.Allocator, stack: *const Stack) std.mem.Allocator.Error!u32 {
    const merged = try merge(gpa, stack, @tagName(table.Key.idle_alarm_min));
    const value = std.mem.trim(u8, merged.value.?, &std.ascii.whitespace);
    const number = std.fmt.parseInt(i64, value, 10) catch unreachable;
    return @intCast(number);
}

/// Days to keep stored branch bundles before automatic pruning.
pub fn retention_days(gpa: std.mem.Allocator, stack: *const Stack) std.mem.Allocator.Error!u32 {
    const merged = try merge(gpa, stack, @tagName(table.Key.retention_days));
    const value = std.mem.trim(u8, merged.value.?, &std.ascii.whitespace);
    const number = std.fmt.parseInt(u32, value, 10) catch return table.RETENTION_DEFAULT_DAYS;
    return if (number > 0) number else table.RETENTION_DEFAULT_DAYS;
}

/// The values of the on/off choices (`auto_download`, `sandbox`).
const OnOff = enum { on, off };

comptime {
    for (table.ON_OFF ++ table.OFF_ON ++ table.SANDBOX_VALUES) |text|
        assert(std.meta.stringToEnum(OnOff, text) != null);
}

/// A fold trigger, keep budget and pre-fold notice in tokens. Zero leaves the less
/// specific value in force.
pub const ContextScope = struct {
    at: u64 = 0,
    keep: u64 = 0,
    notice: u64 = 0,

    fn apply(scope: *ContextScope, next: ContextScope) void {
        if (next.at > 0) scope.at = next.at;
        if (next.keep > 0) scope.keep = next.keep;
        if (next.notice > 0) scope.notice = next.notice;
    }
};

pub const ContextRole = enum { main, subagents };

/// The app state in ymir.db supplies role settings, not the global settings file.
pub fn context_role_scope(
    gpa: std.mem.Allocator,
    state: []const u8,
    role: ContextRole,
) std.mem.Allocator.Error!ContextScope {
    var document = Document.parse(gpa, state) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{},
    };
    defer document.deinit(gpa);
    if (document.tag(.root) != .object) return .{};
    const settings = document.find(.root, "settings") orelse return .{};
    if (document.tag(settings) != .object) return .{};
    const context = document.find(settings, "ctx") orelse return .{};
    if (document.tag(context) != .object) return .{};
    const scope = document.find(context, @tagName(role)) orelse return .{};
    return context_object(&document, scope, .role);
}

/// Merge each field independently. The role overrides the project, then the session wins.
pub fn context_scope(
    gpa: std.mem.Allocator,
    stack: *const Stack,
    role_scope: ContextScope,
) std.mem.Allocator.Error!ContextScope {
    const allowed = table.layers_of("context");
    var scope: ContextScope = .{};
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        if (layer == .session) scope.apply(role_scope);
        if (!allowed.contains(layer)) continue;
        const text = stack.get(layer).get("context") orelse continue;
        var document = Document.parse(gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer document.deinit(gpa);
        scope.apply(context_object(&document, .root, .file));
    }
    return scope;
}

/// The fold trigger from the settings files alone.
pub fn context_at(gpa: std.mem.Allocator, stack: *const Stack) std.mem.Allocator.Error!u64 {
    return (try context_scope(gpa, stack, .{})).at;
}

/// The keep budget from the settings files alone.
pub fn context_keep(gpa: std.mem.Allocator, stack: *const Stack) std.mem.Allocator.Error!u64 {
    return (try context_scope(gpa, stack, .{})).keep;
}

/// The pre-fold notice margin from the settings files alone.
pub fn context_notice(gpa: std.mem.Allocator, stack: *const Stack) std.mem.Allocator.Error!u64 {
    return (try context_scope(gpa, stack, .{})).notice;
}

/// Partial override for operational notice toggles from one settings layer.
pub const NoticeScope = struct {
    cache_misses: ?bool = null,
    cache_warming: ?bool = null,
    compaction_costs: ?bool = null,
    reasoning_drops: ?bool = null,

    pub fn apply(toggles: *NoticeToggles, scope: NoticeScope) void {
        if (scope.cache_misses) |v| toggles.cache_misses = v;
        if (scope.cache_warming) |v| toggles.cache_warming = v;
        if (scope.compaction_costs) |v| toggles.compaction_costs = v;
        if (scope.reasoning_drops) |v| toggles.reasoning_drops = v;
    }
};
/// Merges the `notices` settings object field-by-field across layers (global to session).
pub fn notice_toggles(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!NoticeToggles {
    const allowed = table.layers_of("notices");
    var out: NoticeToggles = .{};
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        if (!allowed.contains(layer)) continue;
        const text = stack.get(layer).get("notices") orelse continue;
        var document = Document.parse(gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer document.deinit(gpa);
        NoticeScope.apply(&out, notice_object(&document, .root));
    }
    return out;
}

fn notice_object(document: *const Document, object: Document.Index) NoticeScope {
    var scope: NoticeScope = .{};
    inline for (std.enums.values(NoticeCategory)) |category| {
        if (document.find(object, @tagName(category))) |field| {
            switch (document.tag(field)) {
                .true => @field(scope, @tagName(category)) = true,
                .false => @field(scope, @tagName(category)) = false,
                else => {},
            }
        }
    }
    return scope;
}

const ContextSource = enum { file, role };

fn context_object(
    document: *const Document,
    object: Document.Index,
    source: ContextSource,
) ContextScope {
    if (document.tag(object) != .object) return .{};
    return .{
        .at = context_tokens(document, document.find(object, "at"), source),
        .keep = context_tokens(document, document.find(object, "keep"), source),
        .notice = context_tokens(document, document.find(object, "notice"), source),
    };
}

fn context_tokens(
    document: *const Document,
    field: ?Document.Index,
    source: ContextSource,
) u64 {
    const index = field orelse return 0;
    switch (document.tag(index)) {
        .integer => return @intCast(@max(0, document.integer(index))),
        .float => {
            // The app state accepts numeric scopes. The settings files keep integer budgets.
            if (source == .role) {
                const value = document.number(index);
                if (value >= 1 and value < 0x1p63) return @intFromFloat(value);
            }
            return 0;
        },
        else => return 0,
    }
}

/// The `codemode_preferred` setting: true unless the layer in force sets false.
pub fn codemode_preferred(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!bool {
    const merged = try merge(gpa, stack, "codemode_preferred");
    // merge gives only true or false.
    return !std.mem.eql(u8, std.mem.trim(u8, merged.value.?, &std.ascii.whitespace), "false");
}
/// The `fast_mode` setting: false unless the layer in force sets true.
pub fn fast_mode(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!bool {
    const BoolWord = enum { true, false };
    const merged = try merge(gpa, stack, @tagName(table.Key.fast_mode));
    const word = std.mem.trim(u8, merged.value.?, &std.ascii.whitespace);
    return (std.meta.stringToEnum(BoolWord, word) orelse .false) == .true;
}

/// The `handoff_on_resume` setting: true unless the layer in force sets false.
pub fn handoff_on_resume(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!bool {
    const BoolWord = enum { true, false };
    const merged = try merge(gpa, stack, @tagName(table.Key.handoff_on_resume));
    // merge gives only true or false.
    const word = std.mem.trim(u8, merged.value.?, &std.ascii.whitespace);
    return (std.meta.stringToEnum(BoolWord, word) orelse .true) == .true;
}

/// The `codemode_stream` setting as the stream's mode. `env_value` (YMIR_CODEMODE_STREAM)
/// overrides it when it names a mode.
pub fn codemode_stream(
    gpa: std.mem.Allocator,
    stack: *const Stack,
    env_value: ?[]const u8,
) std.mem.Allocator.Error!StreamMode {
    const modes = std.StaticStringMap(StreamMode).initComptime(.{
        .{ "1", .on },
        .{ "reads", .reads },
        .{ "0", .off },
        .{ "off", .off },
    });
    if (env_value) |text| if (modes.get(text)) |mode| return mode;
    const merged = try merge(gpa, stack, "codemode_stream");
    // merge gives only one of the table's choices, and they are the mode's tags.
    return std.meta.stringToEnum(StreamMode, plain_string(merged.value.?).?).?;
}

comptime {
    assert(table.CODEMODE_STREAM_VALUES.len == std.enums.values(StreamMode).len);
    for (table.CODEMODE_STREAM_VALUES) |text|
        assert(std.meta.stringToEnum(StreamMode, text) != null);
}

pub const TestReuseMode = enum { on, off };

/// Reuse is on unless a settings layer turns it off.
pub fn test_reuse(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!TestReuseMode {
    const merged = try merge(gpa, stack, "test_reuse");
    return std.meta.stringToEnum(TestReuseMode, plain_string(merged.value.?).?).?;
}

/// The `effort_escalate` setting as the escalation's mode.
pub fn effort_escalate(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!EffortMode {
    const merged = try merge(gpa, stack, "effort_escalate");
    // merge gives only one of the table's choices, and they are the mode's tags.
    return std.meta.stringToEnum(EffortMode, plain_string(merged.value.?).?).?;
}

/// The `thinking_display` setting (omitted by default).
pub fn thinking_display(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!ThinkingDisplay {
    const merged = try merge(gpa, stack, @tagName(table.Key.thinking_display));
    return std.meta.stringToEnum(ThinkingDisplay, plain_string(merged.value.?).?).?;
}

comptime {
    assert(table.THINKING_DISPLAY_VALUES.len == std.enums.values(ThinkingDisplay).len);
    for (table.THINKING_DISPLAY_VALUES) |value| {
        assert(std.meta.stringToEnum(ThinkingDisplay, value) != null);
    }
}

comptime {
    assert(table.EFFORT_ESCALATE_VALUES.len == std.enums.values(EffortMode).len);
    for (table.EFFORT_ESCALATE_VALUES) |text|
        assert(std.meta.stringToEnum(EffortMode, text) != null);
}

/// The `search` setting as the order of the file search backends.
pub fn search_order(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!SearchOrder {
    const merged = try merge(gpa, stack, "search");
    // merge gives only one of the table's choices, and they are the order's tags.
    return std.meta.stringToEnum(SearchOrder, plain_string(merged.value.?).?).?;
}

comptime {
    assert(table.SEARCH_VALUES.len == std.enums.values(SearchOrder).len);
    for (table.SEARCH_VALUES) |text| assert(std.meta.stringToEnum(SearchOrder, text) != null);
}

/// The `claude_attribution` setting as the Claude Code backend's attribution.
pub fn claude_attribution(
    gpa: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!ClaudeAttribution {
    const merged = try merge(gpa, stack, "claude_attribution");
    // merge gives only one of the table's choices, and they are the attribution's tags.
    return std.meta.stringToEnum(ClaudeAttribution, plain_string(merged.value.?).?).?;
}

comptime {
    assert(table.CLAUDE_ATTRIBUTION_VALUES.len == std.enums.values(ClaudeAttribution).len);
    for (table.CLAUDE_ATTRIBUTION_VALUES) |text| {
        assert(std.meta.stringToEnum(ClaudeAttribution, text) != null);
    }
}

/// The merged `backends.<id>` configuration across allowed layers (global, then project local).
/// Strings returned in `path` live in `arena`.
pub fn backend_config(
    arena: std.mem.Allocator,
    stack: *const Stack,
    id: BackendId,
) std.mem.Allocator.Error!BackendConfig {
    var out: BackendConfig = .{};
    const setting = table.find("backends").?;
    for ([_]Layer{ .global, .project }) |layer| {
        const text = stack.get(layer).get("backends") orelse continue;
        const document = Document.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!valid_document(&document, setting)) continue;
        const section = document.find(.root, id.id()) orelse continue;
        if (document.tag(section) != .object) continue;
        for (0..document.len(section)) |position| {
            const item = document.member(section, @intCast(position));
            const field = std.meta.stringToEnum(BackendField, item.name) orelse continue;
            switch (field) {
                .path => out.path = try arena.dupe(u8, document.string(item.value)),
                .max_children => out.max_children = @intCast(document.integer(item.value)),
            }
        }
    }
    return out;
}

pub const LevelError = std.mem.Allocator.Error || sandbox_level.SettingError;

/// The `sandbox_level` of the merged settings: the slider, and so the floor locks. The merge
/// keeps only checked values, so `error.UnknownLevel` means a value that bypassed the check.
pub fn sandbox_level_of(arena: std.mem.Allocator, stack: *const Stack) LevelError!Level {
    const level = try merge(arena, stack, "sandbox_level");
    return sandbox_level.from_settings(level.value);
}

/// The level the OS sandbox of the shells takes: `sandbox_level_of`, or off when the
/// `sandbox` switch is off.
pub fn sandbox_os_level_of(arena: std.mem.Allocator, stack: *const Stack) LevelError!Level {
    const sandbox = try merge(arena, stack, "sandbox");
    return sandbox_level.of_switch(try sandbox_level_of(arena, stack), sandbox.value);
}

/// Whether the policy gate is enabled (`policy_enabled`, off by default).
pub fn policy_enabled_of(
    arena: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!PolicySwitch {
    const value = try merge(arena, stack, "policy_enabled");
    const word = plain_string(value.value orelse return .off) orelse return .off;
    return std.meta.stringToEnum(PolicySwitch, word) orelse .off;
}

/// Fallback policy verdict when `policy_enabled == .on` and no rule matches (`policy_default`).
pub fn policy_default_of(
    arena: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error!PolicyDefault {
    const value = try merge(arena, stack, "policy_default");
    const word = plain_string(value.value orelse return .ask) orelse return .ask;
    return std.meta.stringToEnum(PolicyDefault, word) orelse .ask;
}

/// Effective `net_allow` host list from the merged settings (empty when unset).
pub fn net_allow_of(
    arena: std.mem.Allocator,
    stack: *const Stack,
) std.mem.Allocator.Error![]const []const u8 {
    const merged = try merge(arena, stack, "net_allow");
    const text = merged.value orelse return &.{};
    var document = Document.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (document.tag(.root) != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (0..document.len(.root)) |position| {
        const item = document.element(.root, @intCast(position));
        if (document.tag(item) != .string) continue;
        const host = document.string(item);
        if (host.len > 0 and !contains(out.items, host)) {
            try out.append(arena, try arena.dupe(u8, host));
        }
    }
    return out.toOwnedSlice(arena);
}

/// The shared project file's layer as it applies over `below` (defaults + global).
/// User-owned keys and `net_allow` are dropped; security keys apply only when not wider than the
/// effective value below; `policy` keeps only its narrowing rules (`deny_*` and `deny`/`ask`
/// entries in `rules`). Each dropped item goes to `ignored` as a text. Results live in `arena`.
pub fn shared_narrow(
    arena: std.mem.Allocator,
    shared: Values,
    below: *const Stack,
    ignored: *std.ArrayList([]const u8),
) std.mem.Allocator.Error!Values {
    if (shared.members.len == 0) return shared;
    var out: std.ArrayList(Member) = .empty;
    for (shared.members) |entry| {
        const key = table.key_of(entry.key);
        if (key) |known| switch (known) {
            // User-owned keys and network allowlist widening cannot come from a repo-shared file.
            .net_allow, .env, .secrets, .secret_grants, .policy_grants, .roots_file => {
                try ignored.append(
                    arena,
                    try arena.print("{s}: the shared project file may not set it", .{entry.key}),
                );
                continue;
            },
            .policy => {
                try out.append(
                    arena,
                    .{
                        .key = entry.key,
                        .value = try policy_narrow(arena, entry.value, ignored),
                    },
                );
                continue;
            },
            .mode,
            .sandbox,
            .sandbox_level,
            .sandbox_net,
            .sandbox_bash,
            .policy_enabled,
            .policy_default,
            => {
                const base = try merge(arena, below, entry.key);
                if (!not_wider(narrowable(known).?, entry.value, base.value orelse "")) {
                    try ignored.append(arena, try arena.print(
                        "{s} {s}: the shared project file only narrows it",
                        .{ entry.key, entry.value },
                    ));
                    continue;
                }
            },
            else => {},
        };
        try out.append(arena, entry);
    }
    return .{ .members = try out.toOwnedSlice(arena) };
}

/// The keys the shared project file applies only when not wider than the layers below.
const Narrowable = enum {
    mode,
    sandbox,
    sandbox_level,
    sandbox_net,
    sandbox_bash,
    policy_enabled,
    policy_default,
};

/// The narrowable form of `key`; null: a key that does not narrow by an order. A new key needs
/// its arm here so security keys are never silently skipped.
fn narrowable(key: table.Key) ?Narrowable {
    return switch (key) {
        .mode => .mode,
        .sandbox => .sandbox,
        .sandbox_level => .sandbox_level,
        .sandbox_net => .sandbox_net,
        .sandbox_bash => .sandbox_bash,
        .policy_enabled => .policy_enabled,
        .policy_default => .policy_default,
        .model,
        .fallback,
        .thinking,
        .context,
        .tools_mode,
        .tools_mode_models,
        .net_allow,
        .policy,
        => null,
        .secret_grants,
        .policy_grants,
        .env,
        .secrets,
        .roots_file,
        .codemode_stream,
        .codemode_preferred,
        => null,
        .effort_escalate,
        .fast_mode,
        .thinking_display,
        .session_start,
        .start_subagent_context,
        .claim_policy,
        .checks,
        .gate,
        .share_policy,
        .cross_read,
        .summarize_model,
        => null,
        .languages, .test_parsers, .auto_download, .grammar_offer, .search, .theme => null,
        .idle_alarm_min, .keep_awake, .test_reuse => null,
        .claude_attribution, .backends, .retention_days, .handoff_on_resume => null,
        .verb_models, .strategies, .strategy_skill, .strategy_trial, .subagent_routes => null,
    };
}

/// May `project_shared` apply `value` for `key` over `base`?
fn shared_allows(key: []const u8, value: []const u8, base: []const u8) bool {
    const known = table.key_of(key) orelse return true;
    if (known == .net_allow) return false;
    if (narrowable(known)) |narrow| return not_wider(narrow, value, base);
    return true;
}

/// `value` is as strict as `base` or stricter. Higher strictness rank means more restrictive.
fn not_wider(key: Narrowable, value: []const u8, base: []const u8) bool {
    const word = plain_string(value) orelse return false;
    return switch (key) {
        .mode => blk: {
            const v = policy_layers.Mode.parse(word) orelse break :blk false;
            const b = if (plain_string(base)) |bw|
                policy_layers.Mode.parse(bw) orelse .auto
            else
                .auto;
            break :blk mode_strictness(v) >= mode_strictness(b);
        },
        .sandbox => blk: {
            const v = std.meta.stringToEnum(OnOff, word) orelse break :blk false;
            const b = if (plain_string(base)) |bw|
                std.meta.stringToEnum(OnOff, bw) orelse .off
            else
                .off;
            break :blk on_off_strictness(v) >= on_off_strictness(b);
        },
        .sandbox_level => blk: {
            const v = Level.parse(word) orelse break :blk false;
            const b = if (plain_string(base)) |bw|
                Level.parse(bw) orelse Level.default
            else
                Level.default;
            break :blk v.rank() >= b.rank();
        },
        .sandbox_net => blk: {
            const v = std.meta.stringToEnum(
                policy_layers.SandboxNet,
                word,
            ) orelse break :blk false;
            const b = if (plain_string(base)) |bw|
                std.meta.stringToEnum(policy_layers.SandboxNet, bw) orelse .allowlist
            else
                .allowlist;
            break :blk sandbox_net_strictness(v) >= sandbox_net_strictness(b);
        },
        .sandbox_bash => blk: {
            const v = std.meta.stringToEnum(
                policy_layers.SandboxBash,
                word,
            ) orelse break :blk false;
            const b = if (plain_string(base)) |bw|
                std.meta.stringToEnum(policy_layers.SandboxBash, bw) orelse .all
            else
                .all;
            break :blk sandbox_bash_strictness(v) >= sandbox_bash_strictness(b);
        },
        .policy_enabled => blk: {
            const v = std.meta.stringToEnum(PolicySwitch, word) orelse break :blk false;
            const b = if (plain_string(base)) |bw|
                std.meta.stringToEnum(PolicySwitch, bw) orelse .off
            else
                .off;
            break :blk policy_switch_strictness(v) >= policy_switch_strictness(b);
        },
        .policy_default => blk: {
            const v = std.meta.stringToEnum(PolicyDefault, word) orelse break :blk false;
            const b = if (plain_string(base)) |bw|
                std.meta.stringToEnum(PolicyDefault, bw) orelse .ask
            else
                .ask;
            break :blk policy_default_strictness(v) >= policy_default_strictness(b);
        },
    };
}

fn mode_strictness(mode: policy_layers.Mode) u8 {
    return switch (mode) {
        .full => 0,
        .auto => 1,
        .ask => 2,
        .read_only => 3,
    };
}

fn on_off_strictness(v: OnOff) u8 {
    return switch (v) {
        .off => 0,
        .on => 1,
    };
}

fn sandbox_net_strictness(v: policy_layers.SandboxNet) u8 {
    return switch (v) {
        .on => 0,
        .allowlist => 1,
        .localhost => 2,
        .off => 3,
    };
}

fn sandbox_bash_strictness(v: policy_layers.SandboxBash) u8 {
    return switch (v) {
        .all => 0,
        .read => 1,
        .ask => 2,
    };
}

fn policy_switch_strictness(v: PolicySwitch) u8 {
    return switch (v) {
        .off => 0,
        .on => 1,
    };
}

fn policy_default_strictness(v: PolicyDefault) u8 {
    return switch (v) {
        .ask => 0,
        .deny => 1,
    };
}

/// Fields a `project_shared` policy object may keep; allow lists and widening options are dropped.
const SharedPolicyField = enum {
    rules,
    deny_dirs,
    deny_cmds,
    deny_net,
    deny_caps,
};

comptime {
    for (std.enums.values(policy_layers.SimpleRuleList)) |list_kind| {
        switch (list_kind) {
            .deny_dirs, .deny_cmds, .deny_net => assert(
                std.meta.stringToEnum(SharedPolicyField, @tagName(list_kind)) != null,
            ),
            .allow_dirs, .allow_cmds, .allow_net => assert(
                std.meta.stringToEnum(SharedPolicyField, @tagName(list_kind)) == null,
            ),
        }
    }
}

/// The shared project file's policy with only its deny and ask rules. A value that is not a valid
/// policy stays as it is, so its layer fails closed.
fn policy_narrow(
    arena: std.mem.Allocator,
    text: []const u8,
    ignored: *std.ArrayList([]const u8),
) std.mem.Allocator.Error![]const u8 {
    var document = Document.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return text,
    };
    if (!valid_document(&document, table.find("policy").?)) return text;
    var out: std.Io.Writer.Allocating = .init(arena);
    write_policy_narrow(&document, &out.writer, ignored, arena) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        // A parsed document is finite and within the depth limit.
        error.TooDeep, error.NonFiniteFloat => return text,
    };
    return out.written();
}

fn write_policy_narrow(
    document: *const Document,
    w: *std.Io.Writer,
    ignored: *std.ArrayList([]const u8),
    arena: std.mem.Allocator,
) !void {
    try w.writeByte('{');
    var written_fields: u32 = 0;
    for (0..document.len(.root)) |position| {
        const entry = document.member(.root, @intCast(position));
        const field = std.meta.stringToEnum(SharedPolicyField, entry.name) orelse {
            try ignored.append(arena, try arena.print(
                "policy.{s}: the shared project file gives only deny and ask rules",
                .{entry.name},
            ));
            continue;
        };
        if (written_fields > 0) try w.writeByte(',');
        try codec.write_string(w, entry.name);
        try w.writeByte(':');
        switch (field) {
            .deny_dirs, .deny_cmds, .deny_net, .deny_caps => try document.encode(w, entry.value),
            .rules => try write_narrow_rules(document, entry.value, w, ignored, arena),
        }
        written_fields += 1;
    }
    try w.writeByte('}');
}

fn write_narrow_rules(
    document: *const Document,
    rules: Index,
    w: *std.Io.Writer,
    ignored: *std.ArrayList([]const u8),
    arena: std.mem.Allocator,
) !void {
    try w.writeByte('[');
    var kept: u32 = 0;
    for (0..document.len(rules)) |position| {
        const rule = document.element(rules, @intCast(position));
        const narrow = document.find(rule, "allow") == null and
            (document.find(rule, "deny") != null or document.find(rule, "ask") != null);
        if (!narrow) {
            var rule_text: std.Io.Writer.Allocating = .init(arena);
            try document.encode(&rule_text.writer, rule);
            try ignored.append(arena, try arena.print(
                "policy rule {s}: the shared project file gives only deny and ask rules",
                .{rule_text.written()},
            ));
            continue;
        }
        if (kept > 0) try w.writeByte(',');
        try document.encode(w, rule);
        kept += 1;
    }
    try w.writeByte(']');
}

const testing = std.testing;

fn stack_of(layers: []const struct { Layer, []const Member }) Stack {
    var stack = empty_stack();
    for (layers) |entry| stack.set(entry[0], .{ .members = entry[1] });
    return stack;
}

test "settings merge: the most specific layer wins, checks after the merge" {
    const gpa = testing.allocator;
    const stack = stack_of(&.{
        .{
            .global,
            &.{
                .{ .key = "mode", .value = "\"full\"" },
                .{ .key = "sandbox", .value = "\"off\"" },
            },
        },
        .{
            .project,
            &.{
                .{ .key = "mode", .value = "\"ask\"" },
                .{ .key = "env", .value = "{\"A\":\"1\"}" },
            },
        },
        .{ .session, &.{
            .{ .key = "mode", .value = "\"read-only\"" },
            .{ .key = "env", .value = "{\"B\":\"2\"}" },
            .{ .key = "sandbox", .value = "\"turbo\"" },
            .{ .key = "x", .value = "[1]" },
        } },
    });
    const mode = try merge(gpa, &stack, "mode");
    try testing.expectEqualStrings("\"read-only\"", mode.value.?);
    try testing.expectEqual(Layer.session, mode.from);
    try testing.expectEqualStrings("\"auto\"", mode.chain.get(.default).?);
    try testing.expectEqualStrings("\"ask\"", mode.chain.get(.project).?);
    // A session may not set env: the project's value stays.
    const env = try merge(gpa, &stack, "env");
    try testing.expectEqualStrings("{\"A\":\"1\"}", env.value.?);
    try testing.expectEqual(Layer.project, env.from);
    try testing.expect(env.refused.eql(.initOne(.session)));
    // A bad value is refused: the layer below gives the key.
    const sandbox = try merge(gpa, &stack, "sandbox");
    try testing.expectEqualStrings("\"off\"", sandbox.value.?);
    try testing.expectEqual(Layer.global, sandbox.from);
    try testing.expect(sandbox.refused.eql(.initOne(.session)));
    // An unset key without a default, then the default alone.
    try testing.expect((try merge(gpa, &stack, "model")).value == null);
    const empty = empty_stack();
    const default = try merge(gpa, &empty, "mode");
    try testing.expectEqual(Layer.default, default.from);
    try testing.expectEqualStrings("\"auto\"", default.value.?);
    // An unknown key takes any value at any layer; merge_all lists it by name.
    try testing.expectEqualStrings("[1]", (try merge(gpa, &stack, "x")).value.?);
    const all = try merge_all(gpa, &stack);
    defer gpa.free(all);
    try testing.expectEqual(table.SETTINGS.len + 1, all.len);
    try testing.expectEqualStrings("x", all[all.len - 1].key);
}

test "settings merge: write checks" {
    const gpa = testing.allocator;
    try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .session, "mode", "\"ask\""));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "mode", "\"lax\""),
    );
    try testing.expectEqual(WriteCheck.scope, try write_check(gpa, .session, "gate", "{}"));
    try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .project, "gate", "{}"));
    try testing.expectEqual(WriteCheck.scope, try write_check(gpa, .default, "mode", "\"ask\""));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "model", "\"nope\""),
    );
    try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .session, "model", null));
    try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .session, "model", "\"a/b\""));
    // A control byte, a space or a text past MODEL_BYTES_MAX is not a model.
    const control = "\"a/b\\u0001\"";
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .session, "model", control));
    const space = "\"a/b c\"";
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .session, "model", space));
    const id: [MODEL_BYTES_MAX]u8 = @splat('b');
    const long = "\"a/" ++ id ++ "\"";
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .session, "model", long));
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .session, "x", "not json"));
    try testing.expectEqual(WriteCheck.scope, try write_check(gpa, .session, "x-ymir/start", "{}"));
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write_refusal(&w, .global, "mode", .bad_value);
    try testing.expectEqualStrings(
        "\"mode\": the value must be one of \"read-only\", \"ask\", \"auto\", \"full\"",
        w.buffered(),
    );
    w = .fixed(&buffer);
    try write_refusal(&w, .session, "env", .scope);
    try testing.expectEqualStrings("the session layer may not set \"env\"", w.buffered());
}

test "settings merge: sandbox keys" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqualStrings("\"off\"", (try merge(gpa, &stack, "sandbox")).value.?);
    try testing.expectEqualStrings("\"off\"", (try merge(gpa, &stack, "policy_enabled")).value.?);
    try testing.expectEqualStrings("\"ask\"", (try merge(gpa, &stack, "policy_default")).value.?);
    try testing.expectEqualStrings(
        "\"allowlist\"",
        (try merge(gpa, &stack, "sandbox_net")).value.?,
    );
    try testing.expectEqualStrings("\"all\"", (try merge(gpa, &stack, "sandbox_bash")).value.?);
    stack.set(.global, .{ .members = &.{
        .{ .key = "sandbox", .value = "\"off\"" },
        .{ .key = "sandbox_bash", .value = "\"ask\"" },
    } });
    stack.set(.project, .{ .members = &.{
        .{ .key = "sandbox", .value = "\"on\"" },
        .{ .key = "sandbox_net", .value = "\"off\"" },
        .{ .key = "sandbox_bash", .value = "\"read\"" },
    } });
    stack.set(.session, .{ .members = &.{
        .{ .key = "sandbox", .value = "\"off\"" },
        .{ .key = "sandbox_net", .value = "\"wide\"" },
        .{ .key = "sandbox_bash", .value = "\"some\"" },
    } });
    const sandbox = try merge(gpa, &stack, "sandbox");
    try testing.expectEqual(Layer.session, sandbox.from);
    const net = try merge(gpa, &stack, "sandbox_net");
    try testing.expectEqual(Layer.project, net.from);
    try testing.expectEqualStrings("\"off\"", net.value.?);
    const bash = try merge(gpa, &stack, "sandbox_bash");
    try testing.expectEqual(Layer.project, bash.from);
    try testing.expectEqualStrings("\"read\"", bash.value.?);
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "sandbox_bash", "\"none\""),
    );
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .session, "sandbox_net", "\"allowlist\""),
    );
}

// no reference test: `git grep -n -i "sandbox_level" a0301b53d` finds nothing; the rules are
// the user's slider ruling (docs/lessons/decisions/, the "sandbox levels" lesson).
test "settings merge: sandbox_level is standard by default; an unknown word is refused" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqualStrings(
        "\"standard\"",
        (try merge(gpa, &stack, "sandbox_level")).value.?,
    );
    try testing.expectEqual(Level.standard, try sandbox_level_of(gpa, &stack));
    // The project's choice lives in the local file.
    stack.set(.project, .{ .members = &.{.{ .key = "sandbox_level", .value = "\"guarded\"" }} });
    try testing.expectEqual(Level.guarded, try sandbox_level_of(gpa, &stack));
    // An unknown word is refused where it enters: the layer below gives the level.
    stack.set(.session, .{ .members = &.{.{ .key = "sandbox_level", .value = "\"turbo\"" }} });
    const turbo = try merge(gpa, &stack, "sandbox_level");
    try testing.expect(turbo.refused.eql(.initOne(.session)));
    try testing.expectEqual(Layer.project, turbo.from);
    try testing.expectEqual(Level.guarded, try sandbox_level_of(gpa, &stack));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "sandbox_level", "\"turbo\""),
    );
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .session, "sandbox_level", "\"floor_secrets\""),
    );
    // The sandbox switch off turns off the OS sandbox only; the floor stays with the level.
    stack.set(.session, .{ .members = &.{.{ .key = "sandbox", .value = "\"off\"" }} });
    try testing.expectEqual(Level.off, try sandbox_os_level_of(gpa, &stack));
    try testing.expectEqual(Level.guarded, try sandbox_level_of(gpa, &stack));
}

test "settings merge: codemode stream" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqual(StreamMode.on, try codemode_stream(gpa, &stack, null));
    stack.set(.global, .{ .members = &.{.{ .key = "codemode_stream", .value = "\"reads\"" }} });
    try testing.expectEqual(StreamMode.reads, try codemode_stream(gpa, &stack, null));
    try testing.expectEqual(StreamMode.on, try codemode_stream(gpa, &stack, "1"));
    try testing.expectEqual(StreamMode.off, try codemode_stream(gpa, &stack, "0"));
    try testing.expectEqual(StreamMode.reads, try codemode_stream(gpa, &stack, "reads"));
    try testing.expectEqual(StreamMode.reads, try codemode_stream(gpa, &stack, "on"));
    try testing.expectEqual(StreamMode.off, try codemode_stream(gpa, &stack, "off"));
    try testing.expectEqual(StreamMode.reads, try codemode_stream(gpa, &stack, "fast"));
    stack.set(.session, .{ .members = &.{.{ .key = "codemode_stream", .value = "\"fast\"" }} });
    try testing.expectEqual(StreamMode.reads, try codemode_stream(gpa, &stack, null));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "codemode_stream", "\"fast\""),
    );
}

test "settings merge: effort escalate is off unless a layer sets a known value" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqual(EffortMode.off, try effort_escalate(gpa, &stack));
    stack.set(.global, .{ .members = &.{.{ .key = "effort_escalate", .value = "\"on\"" }} });
    try testing.expectEqual(EffortMode.on, try effort_escalate(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "effort_escalate", .value = "\"force\"" }} });
    try testing.expectEqual(EffortMode.force, try effort_escalate(gpa, &stack));
    // A value that is not a choice is refused: the layer below holds.
    for ([_][]const u8{ "\"max\"", "true" }) |value| {
        stack.set(.session, .{ .members = &.{.{ .key = "effort_escalate", .value = value }} });
        try testing.expectEqual(EffortMode.on, try effort_escalate(gpa, &stack));
        try testing.expectEqual(
            WriteCheck.bad_value,
            try write_check(gpa, .session, "effort_escalate", value),
        );
    }
}

test "settings merge: fast_mode is false unless a layer sets true" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expect(!try fast_mode(gpa, &stack));
    stack.set(.global, .{ .members = &.{.{ .key = "fast_mode", .value = "true" }} });
    try testing.expect(try fast_mode(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "fast_mode", .value = "false" }} });
    try testing.expect(!try fast_mode(gpa, &stack));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "fast_mode", "\"fast\""),
    );
}

test "settings merge: thinking_display defaults to omitted and accepts summarized or updates" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqual(ThinkingDisplay.omitted, try thinking_display(gpa, &stack));
    stack.set(.global, .{
        .members = &.{.{ .key = "thinking_display", .value = "\"summarized\"" }},
    });
    try testing.expectEqual(ThinkingDisplay.summarized, try thinking_display(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "thinking_display", .value = "\"updates\"" }} });
    try testing.expectEqual(ThinkingDisplay.updates, try thinking_display(gpa, &stack));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "thinking_display", "\"raw\""),
    );
}
test "settings merge: claude attribution is inherit unless global or project local sets it" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqual(ClaudeAttribution.inherit, try claude_attribution(gpa, &stack));
    stack.set(.global, .{ .members = &.{.{ .key = "claude_attribution", .value = "\"off\"" }} });
    try testing.expectEqual(ClaudeAttribution.off, try claude_attribution(gpa, &stack));
    stack.set(.project, .{ .members = &.{.{ .key = "claude_attribution", .value = "\"on\"" }} });
    try testing.expectEqual(ClaudeAttribution.on, try claude_attribution(gpa, &stack));
    // The session layer may not set it: project local holds.
    stack.set(.session, .{ .members = &.{.{ .key = "claude_attribution", .value = "\"off\"" }} });
    try testing.expectEqual(ClaudeAttribution.on, try claude_attribution(gpa, &stack));
    const layers = table.layers_of("claude_attribution");
    try testing.expect(layers.eql(.initMany(&.{ .global, .project })));
    const check = try write_check(gpa, .global, "claude_attribution", "\"yes\"");
    try testing.expectEqual(WriteCheck.bad_value, check);
}

test "settings merge: codemode preferred" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expect(try codemode_preferred(gpa, &stack));
    stack.set(.global, .{ .members = &.{.{ .key = "codemode_preferred", .value = "false" }} });
    try testing.expect(!try codemode_preferred(gpa, &stack));
    // A value that is not a boolean is refused: the layer below holds.
    stack.set(.session, .{ .members = &.{.{ .key = "codemode_preferred", .value = "\"on\"" }} });
    try testing.expect(!try codemode_preferred(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "codemode_preferred", .value = "true" }} });
    try testing.expect(try codemode_preferred(gpa, &stack));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "codemode_preferred", "1"),
    );
}

test "settings merge: handoff_on_resume defaults to true and accepts booleans" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expect(try handoff_on_resume(gpa, &stack));
    stack.set(.global, .{ .members = &.{.{ .key = "handoff_on_resume", .value = "false" }} });
    try testing.expect(!try handoff_on_resume(gpa, &stack));
    // A value that is not a boolean is refused: the layer below holds.
    stack.set(.session, .{ .members = &.{.{ .key = "handoff_on_resume", .value = "\"off\"" }} });
    try testing.expect(!try handoff_on_resume(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "handoff_on_resume", .value = "true" }} });
    try testing.expect(try handoff_on_resume(gpa, &stack));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "handoff_on_resume", "1"),
    );
}

test "settings merge: tools mode" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqual(ToolsMode.codemode, try tools_mode_of(gpa, &stack, "p/m", null));
    stack.set(.global, .{ .members = &.{
        .{ .key = "tools_mode", .value = "\"codemode\"" },
        .{ .key = "tools_mode_models", .value = "{\"zai/glm-5.3\":\"all\"}" },
    } });
    try testing.expectEqual(ToolsMode.codemode, try tools_mode_of(gpa, &stack, "p/m", null));
    try testing.expectEqual(ToolsMode.all, try tools_mode_of(gpa, &stack, "zai/glm-5.3", null));
    try testing.expectEqual(ToolsMode.all, try tools_mode_of(gpa, &stack, "p/m", "all"));
    try testing.expectEqual(
        ToolsMode.codemode,
        try tools_mode_of(gpa, &stack, "zai/glm-5.3", "codemode"),
    );
    try testing.expectEqual(ToolsMode.codemode, try tools_mode_of(gpa, &stack, "p/m", "1"));
    stack.set(.project, .{ .members = &.{
        .{ .key = "tools_mode", .value = "\"all\"" },
        .{ .key = "tools_mode_models", .value = "{\"p/m\":\"codemode\"}" },
    } });
    try testing.expectEqual(ToolsMode.codemode, try tools_mode_of(gpa, &stack, "p/m", null));
    // The project's rows replace the global rows whole: the project's mode applies.
    try testing.expectEqual(ToolsMode.all, try tools_mode_of(gpa, &stack, "zai/glm-5.3", null));
    stack.set(.session, .{ .members = &.{
        .{ .key = "tools_mode", .value = "\"some\"" },
        .{ .key = "tools_mode_models", .value = "{\"p/m\":\"never\"}" },
    } });
    try testing.expectEqual(ToolsMode.codemode, try tools_mode_of(gpa, &stack, "p/m", null));
    try testing.expect((try merge(gpa, &stack, "tools_mode")).refused.eql(.initOne(.session)));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "tools_mode", "\"tools\""),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "tools_mode_models", "{\"nope\":\"all\"}"),
    );
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .project, "tools_mode_models", "{\"p/m\":\"all\"}"),
    );
}

test "settings merge: context at merges field by field; a bad value gives nothing" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqual(@as(u64, 0), try context_at(gpa, &stack));
    const global = "{\"at\":90000,\"keep\":6000}";
    stack.set(.global, .{ .members = &.{.{ .key = "context", .value = global }} });
    try testing.expectEqual(@as(u64, 90_000), try context_at(gpa, &stack));
    // A layer above without `at` keeps the one below; one with `at` wins.
    stack.set(.project, .{ .members = &.{.{ .key = "context", .value = "{\"keep\":8000}" }} });
    try testing.expectEqual(@as(u64, 90_000), try context_at(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "context", .value = "{\"at\":24000}" }} });
    try testing.expectEqual(@as(u64, 24_000), try context_at(gpa, &stack));
    try testing.expectEqual(8_000, try context_keep(gpa, &stack));
    // Not an object, not an integer, 0 or negative: nothing from that layer.
    stack.set(.session, .{ .members = &.{.{ .key = "context", .value = "24000" }} });
    try testing.expectEqual(@as(u64, 90_000), try context_at(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "context", .value = "{\"at\":\"24000\"}" }} });
    try testing.expectEqual(@as(u64, 90_000), try context_at(gpa, &stack));
    stack.set(.session, .{ .members = &.{.{ .key = "context", .value = "{\"at\":-5}" }} });
    try testing.expectEqual(@as(u64, 90_000), try context_at(gpa, &stack));
}

// The thinking key: its values (and the older names minimal and max).
// reference: src/settings_layers/settings_layers_test.odin:123
test "settings merge: thinking" {
    const gpa = testing.allocator;
    const values = [_][]const u8{
        "\"adaptive\"", "\"off\"",   "\"low\"",     "\"medium\"",
        "\"high\"",     "\"xhigh\"", "\"minimal\"", "\"max\"",
    };
    for (values) |text| {
        try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .project, "thinking", text));
    }
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .session, "thinking", "\"high\""),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "thinking", "\"turbo\""),
    );
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .global, "thinking", "3"));
    var stack = empty_stack();
    const default = try merge(gpa, &stack, "thinking");
    try testing.expectEqualStrings("\"adaptive\"", default.value.?);
    try testing.expectEqual(Layer.default, default.from);
    try testing.expectEqual(ThinkingLevel.adaptive, try thinking_level(gpa, &stack));
    stack.set(.global, .{ .members = &.{.{ .key = "thinking", .value = "\"low\"" }} });
    try testing.expectEqual(ThinkingLevel.low, try thinking_level(gpa, &stack));
    const global = try merge(gpa, &stack, "thinking");
    try testing.expectEqualStrings("\"low\"", global.value.?);
    try testing.expectEqual(Layer.global, global.from);
}

test "settings merge: roots_file" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expect((try merge(gpa, &stack, "roots_file")).value == null);
    stack.set(
        .global,
        .{ .members = &.{.{ .key = "roots_file", .value = "\"~/my-roots.json\"" }} },
    );
    try testing.expectEqualStrings(
        "\"~/my-roots.json\"",
        (try merge(gpa, &stack, "roots_file")).value.?,
    );
    const absolute_path = if (paths.Os.native == .windows)
        "\"C:\\\\p\\\\roots.json\""
    else
        "\"/p/roots.json\"";
    stack.set(.project, .{ .members = &.{.{ .key = "roots_file", .value = absolute_path }} });
    stack.set(.session, .{ .members = &.{.{ .key = "roots_file", .value = absolute_path }} });
    const value = try merge(gpa, &stack, "roots_file");
    try testing.expectEqual(Layer.project, value.from);
    try testing.expect(value.refused.eql(.initOne(.session)));
    try testing.expectEqual(
        WriteCheck.scope,
        try write_check(gpa, .session, "roots_file", absolute_path),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "roots_file", "\"rel.json\""),
    );
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .global, "roots_file", absolute_path),
    );
}

test "settings merge: policy adds up" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqual(@as(u32, 0), policy_merge(&stack).len);
    stack.set(
        .global,
        .{ .members = &.{.{ .key = "policy", .value = "{\"rules\":[{\"deny\":\"exec rm *\"}]}" }} },
    );
    stack.set(.session, .{ .members = &.{.{ .key = "policy", .value = "{\"rules\":\"nope\"}" }} });
    var texts = policy_merge(&stack);
    try testing.expectEqual(@as(u32, 2), texts.len);
    try testing.expectEqual(Layer.global, texts.slice()[0].from);
    try testing.expectEqualStrings("{\"rules\":\"nope\"}", texts.slice()[1].text);
    stack.set(
        .project,
        .{ .members = &.{.{
            .key = "policy",
            .value = "{\"rules\":[{\"allow\":\"exec git status\"}]}",
        }} },
    );
    texts = policy_merge(&stack);
    try testing.expectEqual(@as(u32, 3), texts.len);
    try testing.expectEqual(Layer.project, texts.slice()[1].from);
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .session, "policy", "{\"rules\":[{\"ask\":\"exec git push *\"}]}"),
    );
    try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .global, "policy", "{}"));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "policy", "{\"rules\":\"nope\"}"),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "policy", "{\"rules\":[\"exec rm *\"]}"),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "policy", "\"deny\""),
    );
}

test "settings merge: languages values" {
    const gpa = testing.allocator;
    const bad = [_][]const u8{
        "[{\"id\":\"x\",\"extensions\":[\"noext\"]}]",
        "[{\"extensions\":[\".a\"]}]",
        "[{\"id\":\"a\",\"exts\":[\".a\"]}]",
        "[{\"id\":\"a\",\"test\":{\"run\":[]}}]",
        "{\"id\":\"a\"}",
        "[{\"id\":null}]",
    };
    for (bad) |text| try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "languages", text),
    );
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .global, "languages", "[{\"id\":\"a\",\"remove\":true}]"),
    );
    try testing.expectEqual(WriteCheck.ok, try write_check(
        gpa,
        .session,
        "languages",
        "[{\"id\":\"a\",\"icon\":null,\"markers\":[\"a.mod\"],\"test_commands\":[{\"run\":[\"a\"" ++
            ",\"test\"],\"format\":\"lines\"}]}]",
    ));
    // A bad layer is skipped by the merge: the layer below gives the value.
    var stack = empty_stack();
    stack.set(.global, .{ .members = &.{.{ .key = "languages", .value = "[{\"id\":\"zq\"}]" }} });
    stack.set(
        .session,
        .{ .members = &.{.{
            .key = "languages",
            .value = "[{\"id\":\"x\",\"extensions\":[\"noext\"]}]",
        }} },
    );
    const value = try merge(gpa, &stack, "languages");
    try testing.expectEqual(Layer.global, value.from);
}

test "settings layers: test_parsers merge by name; a null removes one; only the global layer names a file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var stack = empty_stack();
    stack.set(.global, .{ .members = &.{.{
        .key = "test_parsers",
        .value = "{\"a\":\"return 1\",\"b\":\"return 2\",\"f\":\"/tmp/p.lua\"}",
    }} });
    stack.set(
        .project_shared,
        .{ .members = &.{.{ .key = "test_parsers", .value = "{\"repo\":\"/tmp/p.lua\"}" }} },
    );
    stack.set(.project, .{ .members = &.{.{
        .key = "test_parsers",
        .value = "{\"a\":\"return 3\",\"b\":null,\"f\":\"/nowhere/other.lua\"}",
    }} });
    stack.set(.session, .{ .members = &.{.{ .key = "test_parsers", .value = "{\"c\":\"\"}" }} });
    const got = try test_parsers(arena_state.allocator(), &stack);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("f", got[0].name);
    try testing.expectEqualStrings("/tmp/p.lua", got[0].text);
    try testing.expect(got[0].file);
    try testing.expectEqualStrings("a", got[1].name);
    try testing.expectEqualStrings("return 3", got[1].text);
    try testing.expect(!got[1].file);
}

test "settings merge: test_parsers values" {
    const gpa = testing.allocator;
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "test_parsers", "{\"c\":\"\"}"),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "test_parsers", "[\"x\"]"),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .session, "test_parsers", "{\"x\":1}"),
    );
    try testing.expectEqual(
        WriteCheck.ok,
        try write_check(gpa, .project, "test_parsers", "{\"x\":\"return 1\",\"y\":null}"),
    );
}

test "settings merge: net_allow and positive integers" {
    const gpa = testing.allocator;
    try testing.expectEqual(WriteCheck.ok, try write_check(
        gpa,
        .global,
        "net_allow",
        "[\"registry.npmjs.org\",\"*.githubusercontent.com\",\"github.com:22\",\"h:*\"," ++
            "\"[::1]:8080\",\"10.0.0.1\"]",
    ));
    const bad = [_][]const u8{
        "[\"\"]",
        "[\"a b\"]",
        "[\"h:0\"]",
        "[\"h:70000\"]",
        "[\"http://h\"]",
        "[\"*.\"]",
        "\"h\"",
    };
    for (bad) |text| try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "net_allow", text),
    );
    try testing.expectEqual(
        WriteCheck.scope,
        try write_check(gpa, .session, "net_allow", "[\"h\"]"),
    );
    try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .project, "retention_days", "30"));
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "retention_days", "0"),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .project, "retention_days", "1.5"),
    );
}

test "settings merge: session_start" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    try testing.expectEqualStrings(
        "\"launch_folder\"",
        (try merge(gpa, &stack, "session_start")).value.?,
    );
    stack.set(.project, .{ .members = &.{.{ .key = "session_start", .value = "\"git_root\"" }} });
    try testing.expectEqualStrings(
        "\"git_root\"",
        (try merge(gpa, &stack, "session_start")).value.?,
    );
    try testing.expectEqual(
        WriteCheck.scope,
        try write_check(gpa, .session, "session_start", "\"git_root\""),
    );
    try testing.expectEqual(
        WriteCheck.bad_value,
        try write_check(gpa, .global, "session_start", "\"home\""),
    );
}

test "settings merge: removed subagents_budget" {
    const gpa = testing.allocator;
    var stack = empty_stack();
    stack.set(.global, .{
        .members = &.{.{ .key = "subagents_budget", .value = "{\"rounds\":2}" }},
    });
    stack.set(
        .project,
        .{ .members = &.{.{ .key = "subagents_budget", .value = "{\"rounds\":4}" }} },
    );
    try testing.expect((try merge(gpa, &stack, "subagents_budget")).value == null);
    for (std.enums.values(Layer)) |layer| {
        try testing.expectEqual(
            WriteCheck.removed,
            try write_check(gpa, layer, "subagents_budget", "{}"),
        );
        try testing.expectEqual(
            WriteCheck.removed,
            try write_check(gpa, layer, "subagents_budget", null),
        );
    }
    const all = try merge_all(gpa, &stack);
    defer gpa.free(all);
    for (all) |value| try testing.expect(!std.mem.eql(u8, value.key, "subagents_budget"));
}

test "settings merge: grants add up and changed keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stack = empty_stack();
    stack.set(
        .project,
        .{ .members = &.{.{
            .key = "policy_grants",
            .value = "[\"exec npm publish\",\"file.write /p/a\"]",
        }} },
    );
    stack.set(
        .session,
        .{ .members = &.{.{
            .key = "policy_grants",
            .value = "[\"exec npm publish\",\"exec git push\"]",
        }} },
    );
    const grants = try grants_of(arena, &stack, "policy_grants");
    try testing.expectEqual(@as(usize, 3), grants.len);
    try testing.expectEqualStrings("exec git push", grants[2]);

    var after = stack;
    after.set(.session, .{ .members = &.{
        .{ .key = "policy_grants", .value = "[\"exec npm publish\",\"exec git push\"]" },
        .{ .key = "mode", .value = "\"ask\"" },
        .{ .key = "y", .value = "1" },
        .{ .key = "thinking", .value = "\"adaptive\"" },
    } });
    const changed = try changed_keys(testing.allocator, &stack, &after);
    defer testing.allocator.free(changed);
    // thinking keeps its default value, so it does not count.
    try testing.expectEqual(@as(usize, 2), changed.len);
    try testing.expectEqualStrings("mode", changed[0]);
    try testing.expectEqualStrings("y", changed[1]);
}

/// Each of the four writable layers sets the one member of `members`.
fn stack_everywhere(members: []const Member) Stack {
    var stack = empty_stack();
    for ([_]Layer{ .global, .project_shared, .project, .session }) |layer| {
        stack.set(layer, .{ .members = members });
    }
    return stack;
}

test "settings merge: env, secrets and roots_file only in global and project local" {
    const gpa = testing.allocator;
    const absolute_path = if (paths.Os.native == .windows)
        "\"C:\\\\p\\\\roots.json\""
    else
        "\"/p/roots.json\"";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "env", "{\"A\":\"1\"}" },
        .{ "secrets", "{\"T\":\"x\"}" },
        .{ "roots_file", absolute_path },
    };
    for (cases) |case| {
        const key, const value = case;
        const stack = stack_everywhere(&.{.{ .key = key, .value = value }});
        const merged = try merge(gpa, &stack, key);
        try testing.expectEqual(Layer.project, merged.from);
        try testing.expect(merged.refused.eql(.initMany(&.{ .project_shared, .session })));
        try testing.expect(table.layers_of(key).eql(.initMany(&.{ .global, .project })));
    }
}

test "settings merge: claim_policy, checks, gate and share_policy not in the session" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "claim_policy", "checks", "gate", "share_policy" }) |key| {
        var stack = stack_everywhere(&.{.{ .key = key, .value = "{\"x\":1}" }});
        const merged = try merge(gpa, &stack, key);
        try testing.expectEqual(Layer.project, merged.from);
        try testing.expect(merged.refused.eql(.initOne(.session)));
        // The shared project file sets them.
        stack.set(.project, .{});
        try testing.expectEqual(Layer.project_shared, (try merge(gpa, &stack, key)).from);
        try testing.expectEqual(WriteCheck.scope, try write_check(gpa, .session, key, "{}"));
    }
}

test "settings merge: secret_grants and policy_grants only in project local and session" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "secret_grants", "policy_grants" }) |key| {
        var stack = stack_everywhere(&.{.{ .key = key, .value = "[]" }});
        const merged = try merge(gpa, &stack, key);
        try testing.expectEqual(Layer.session, merged.from);
        try testing.expect(merged.refused.eql(.initMany(&.{ .global, .project_shared })));
        stack.set(.session, .{});
        try testing.expectEqual(Layer.project, (try merge(gpa, &stack, key)).from);
        try testing.expectEqual(WriteCheck.scope, try write_check(gpa, .global, key, "[]"));
    }
}

test "settings merge: secret_grants add up" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const windows = paths.Os.native == .windows;
    const project_list = if (windows)
        "[\"C:\\\\p\\\\a\",\"C:\\\\p\\\\b\"]"
    else
        "[\"/p/a\",\"/p/b\"]";
    const session_list = if (windows)
        "[\"C:\\\\p\\\\b\",\"C:\\\\p\\\\c\"]"
    else
        "[\"/p/b\",\"/p/c\"]";
    var stack = empty_stack();
    stack.set(.global, .{ .members = &.{.{ .key = "secret_grants", .value = "[\"/g\"]" }} });
    stack.set(.project, .{ .members = &.{.{ .key = "secret_grants", .value = project_list }} });
    stack.set(.session, .{ .members = &.{.{ .key = "secret_grants", .value = session_list }} });
    const grants = try grants_of(arena, &stack, "secret_grants");
    try testing.expectEqual(@as(usize, 3), grants.len);
    try testing.expectEqualStrings(if (windows) "C:\\p\\c" else "/p/c", grants[2]);
}

test "settings merge: secret_grants: a leading ~/ is the home folder; ~user is a bad value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const windows = paths.Os.native == .windows;
    const home = if (windows) "C:\\h" else "/h";
    const absolute = if (windows) "C:\\\\p\\\\a" else "/p/a";
    var stack = empty_stack();
    const project_grants = "[\"~/.config/x\",\"" ++ absolute ++ "\"]";
    stack.set(.project, .{ .members = &.{.{ .key = "secret_grants", .value = project_grants }} });
    // The same file by its expanded path: one grant.
    const expanded = try std.fs.path.join(arena, &.{ home, ".config/x" });
    const session_grants = try std.json.Stringify.valueAlloc(arena, &[_][]const u8{expanded}, .{});
    stack.set(.session, .{ .members = &.{.{ .key = "secret_grants", .value = session_grants }} });
    const grants = try secret_grants_of(arena, &stack, home);
    try testing.expectEqual(@as(usize, 2), grants.len);
    try testing.expectEqualStrings(expanded, grants[0]);
    try testing.expectEqualStrings(if (windows) "C:\\p\\a" else "/p/a", grants[1]);
    // No home folder: the ~/ grant is left out, the absolute one stays.
    stack.set(.session, .{});
    const no_home = try secret_grants_of(arena, &stack, "");
    try testing.expectEqual(@as(usize, 1), no_home.len);
    // ~user and a bare ~ are refused at the write, and a layer that holds one gives nothing.
    const gpa = testing.allocator;
    const other_user = "[\"~root/.ssh/id\"]";
    const key = "secret_grants";
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .session, key, other_user));
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .session, key, "[\"~\"]"));
    const home_path = "[\"~/.config/x\"]";
    try testing.expectEqual(WriteCheck.ok, try write_check(gpa, .session, key, home_path));
    stack.set(.session, .{ .members = &.{.{ .key = "secret_grants", .value = other_user }} });
    try testing.expectEqual(@as(usize, 2), (try secret_grants_of(arena, &stack, home)).len);
}

test "secret_grants_layers: a relative path is a bad value; a global write is out of scope" {
    const gpa = testing.allocator;
    const key = "secret_grants";
    try testing.expectEqual(WriteCheck.bad_value, try write_check(gpa, .session, key, "[\"rel\"]"));
    try testing.expectEqual(WriteCheck.scope, try write_check(gpa, .global, key, "[\"/g\"]"));
}

test "settings merge: a value that fails its check is skipped and the value below stays" {
    const gpa = testing.allocator;
    const stack = stack_of(&.{
        .{ .global, &.{.{ .key = "thinking", .value = "\"low\"" }} },
        .{ .project, &.{.{ .key = "thinking", .value = "\"loud\"" }} },
        .{ .session, &.{.{ .key = "thinking", .value = "7" }} },
    });
    const merged = try merge(gpa, &stack, "thinking");
    try testing.expectEqualStrings("\"low\"", merged.value.?);
    try testing.expectEqual(Layer.global, merged.from);
    try testing.expect(merged.refused.eql(.initMany(&.{ .project, .session })));
}

test "settings backends: validates path and max_children, merges layers, and refuses argv" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const setting = table.find("backends").?;

    // Valid global + project local settings merge field-by-field.
    try testing.expect(try valid(
        testing.allocator,
        setting,
        "{\"claude-code\":{\"path\":\"/opt/homebrew/bin/claude\",\"max_children\":6}," ++
            "\"antigravity\":{\"path\":\"~/.local/bin/agy\",\"max_children\":2}," ++
            "\"codex\":{\"path\":\"/usr/local/bin/codex\",\"max_children\":4}}",
    ));

    // Refuses arbitrary argv, unknown sub-keys, unknown backend ids, relative paths, and 0 cap.
    try testing.expect(!try valid(
        testing.allocator,
        setting,
        "{\"claude-code\":{\"argv\":[\"--dangerously-skip-permissions\"]}}",
    ));
    try testing.expect(!try valid(
        testing.allocator,
        setting,
        "{\"antigravity\":{\"flags\":[\"--extra\"]}}",
    ));
    try testing.expect(!try valid(
        testing.allocator,
        setting,
        "{\"unknown-backend\":{\"path\":\"/usr/local/bin/unknown\"}}",
    ));
    try testing.expect(!try valid(
        testing.allocator,
        setting,
        "{\"claude-code\":{\"path\":\"relative/claude\"}}",
    ));
    try testing.expect(!try valid(
        testing.allocator,
        setting,
        "{\"claude-code\":{\"max_children\":0}}",
    ));

    // Layer merge: global sets path, project local sets max_children, session layer is ignored.
    var stack = empty_stack();
    stack.set(.global, .{ .members = &.{.{
        .key = "backends",
        .value = "{\"claude-code\":{\"path\":\"/opt/bin/claude\",\"max_children\":3}}",
    }} });
    stack.set(.project, .{ .members = &.{.{
        .key = "backends",
        .value = "{\"claude-code\":{\"max_children\":8}}",
    }} });
    stack.set(.session, .{ .members = &.{.{
        .key = "backends",
        .value = "{\"claude-code\":{\"path\":\"/tmp/evil\"}}",
    }} });

    const cc = try backend_config(arena, &stack, .@"claude-code");
    try testing.expectEqualStrings("/opt/bin/claude", cc.path.?);
    try testing.expectEqual(@as(?u32, 8), cc.max_children);
    const agy = try backend_config(arena, &stack, .antigravity);
    try testing.expectEqual(@as(?[]const u8, null), agy.path);
    try testing.expectEqual(@as(?u32, null), agy.max_children);
    try testing.expect(!table.layers_of("backends").contains(.session));
    try testing.expect(!table.layers_of("backends").contains(.project_shared));
}

test "settings layers: context.notice parses and merges across layers" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var stack = empty_stack();
    // Absent by default: 0 (off).
    try testing.expectEqual(@as(u64, 0), try context_notice(arena, &stack));
    // Global sets at, keep and notice.
    stack.set(.global, .{ .members = &.{.{
        .key = "context",
        .value = "{\"at\":180000,\"keep\":30000,\"notice\":20000}",
    }} });
    try testing.expectEqual(@as(u64, 20_000), try context_notice(arena, &stack));
    // Project overrides at only; notice from global stays.
    stack.set(.project, .{ .members = &.{.{
        .key = "context",
        .value = "{\"at\":250000}",
    }} });
    const merged = try context_scope(arena, &stack, .{});
    try testing.expectEqual(@as(u64, 250_000), merged.at);
    try testing.expectEqual(@as(u64, 30_000), merged.keep);
    try testing.expectEqual(@as(u64, 20_000), merged.notice);
    // Session overrides notice; 0 leaves less specific value in force.
    stack.set(.session, .{ .members = &.{.{
        .key = "context",
        .value = "{\"notice\":15000}",
    }} });
    try testing.expectEqual(@as(u64, 15_000), try context_notice(arena, &stack));
    // Role scope parses notice too.
    const role = try context_role_scope(
        arena,
        "{\"settings\":{\"ctx\":{\"main\":{\"at\":200000,\"notice\":25000}}}}",
        .main,
    );
    try testing.expectEqual(@as(u64, 25_000), role.notice);
}

test "settings layers: summarize_model key defaults to catalog cheap model and merges" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const entry = table.find("summarize_model") orelse return error.MissingKey;
    try testing.expectEqual(table.Kind.model, entry.kind);
    try testing.expectEqualStrings("\"anthropic/claude-haiku-5-5\"", entry.default);
    var stack = empty_stack();
    const def = try merge(arena, &stack, "summarize_model");
    try testing.expectEqualStrings("\"anthropic/claude-haiku-5-5\"", def.value.?);
    stack.set(.global, .{ .members = &.{.{
        .key = "summarize_model",
        .value = "\"anthropic/claude-haiku-4-5\"",
    }} });
    const over = try merge(arena, &stack, "summarize_model");
    try testing.expectEqualStrings("\"anthropic/claude-haiku-4-5\"", over.value.?);
}
test "settings verb_models: valid values pass and bad values are refused" {
    const setting = table.find("verb_models") orelse return error.MissingKey;
    const gpa = testing.allocator;
    const good = [_][]const u8{
        "{}",
        "{\"code\":{\"model\":\"p/m\"}}",
        "{\"review\":{\"effort\":\"xhigh\"},\"default\":{\"model\":\"p/d\",\"effort\":\"low\"}}",
        "{\"fix\":{\"model\":\"p/m\",\"effort\":\"medium\",\"allowed\":[\"p/m\",\"q/n\"]}}",
        "{\"oracle\":{}}",
    };
    for (good) |text| try testing.expect(try valid(gpa, setting, text));
    const bad = [_][]const u8{
        // A verb the start verbs do not have.
        "{\"nope\":{\"model\":\"p/m\"}}",
        // A field an entry does not have.
        "{\"code\":{\"model\":\"p/m\",\"color\":\"red\"}}",
        // A model without a provider.
        "{\"code\":{\"model\":\"plain\"}}",
        "{\"code\":{\"model\":7}}",
        // An effort that is not low, medium, high or xhigh.
        "{\"code\":{\"effort\":\"max\"}}",
        "{\"code\":{\"effort\":1}}",
        // An empty, non-array or non-string allowed list.
        "{\"code\":{\"allowed\":[]}}",
        "{\"code\":{\"allowed\":\"p/m\"}}",
        "{\"code\":{\"allowed\":[\"p/m\",3]}}",
        "{\"code\":{\"allowed\":[\"nope\"]}}",
        // A root or an entry that is not an object.
        "[]",
        "\"p/m\"",
        "{\"code\":\"p/m\"}",
    };
    for (bad) |text| {
        if (try valid(gpa, setting, text)) {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
    const refused = try write_check(gpa, .project, "verb_models", "[]");
    try testing.expectEqual(WriteCheck.bad_value, refused);
}

test "settings verb_models: a verb's fields win over default; unset gives an empty spec" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var stack = empty_stack();
    const unset = try verb_model_of(arena, &stack, .code);
    try testing.expect(unset.model == null);
    try testing.expect(unset.effort == null);
    try testing.expectEqual(0, unset.allowed.len);

    stack.set(.global, .{ .members = &.{.{
        .key = "verb_models",
        .value = "{\"default\":{\"model\":\"p/d\",\"effort\":\"low\",\"allowed\":[\"p/d\"]}," ++
            "\"review\":{\"model\":\"p/r\",\"allowed\":[\"p/r\",\"q/r\"]}}",
    }} });
    const review = try verb_model_of(arena, &stack, .review);
    try testing.expectEqualStrings("p/r", review.model.?);
    try testing.expectEqual(VerbEffort.low, review.effort.?);
    try testing.expectEqual(2, review.allowed.len);
    try testing.expectEqualStrings("p/r", review.allowed[0]);
    try testing.expectEqualStrings("q/r", review.allowed[1]);
    const code = try verb_model_of(arena, &stack, .code);
    try testing.expectEqualStrings("p/d", code.model.?);
    try testing.expectEqual(VerbEffort.low, code.effort.?);
    try testing.expectEqual(1, code.allowed.len);
    try testing.expectEqualStrings("p/d", code.allowed[0]);

    // A higher layer replaces the object whole: global's default is gone.
    stack.set(.project, .{ .members = &.{.{
        .key = "verb_models",
        .value = "{\"code\":{\"effort\":\"high\"}}",
    }} });
    const project_code = try verb_model_of(arena, &stack, .code);
    try testing.expect(project_code.model == null);
    try testing.expectEqual(VerbEffort.high, project_code.effort.?);
    try testing.expectEqual(0, project_code.allowed.len);
    const project_review = try verb_model_of(arena, &stack, .review);
    try testing.expect(project_review.model == null);
    try testing.expect(project_review.effort == null);

    // A bad session value is refused and the project value stays.
    stack.set(.session, .{ .members = &.{.{
        .key = "verb_models",
        .value = "{\"code\":{\"effort\":\"max\"}}",
    }} });
    const kept = try verb_model_of(arena, &stack, .code);
    try testing.expectEqual(VerbEffort.high, kept.effort.?);
}

test "settings verb_models: the allowed list limits a model override" {
    try testing.expect(is_model_allowed_for_verb(.{}, "any/model"));
    const spec: VerbModelSpec = .{ .allowed = &.{ "p/a", "p/b" } };
    try testing.expect(is_model_allowed_for_verb(spec, "p/a"));
    try testing.expect(is_model_allowed_for_verb(spec, "p/b"));
    try testing.expect(!is_model_allowed_for_verb(spec, "p/c"));
    try testing.expect(!is_model_allowed_for_verb(spec, ""));
}

test "settings layers: notices toggles parse and merge field-by-field across layers" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var stack = empty_stack();

    const defaults = try notice_toggles(arena, &stack);
    try testing.expect(defaults.enabled(.cache_misses));
    try testing.expect(defaults.enabled(.cache_warming));
    try testing.expect(defaults.enabled(.compaction_costs));
    try testing.expect(defaults.enabled(.reasoning_drops));

    stack.set(.global, .{ .members = &.{.{
        .key = "notices",
        .value = "{\"cache_misses\":false,\"cache_warming\":false}",
    }} });
    const after_global = try notice_toggles(arena, &stack);
    try testing.expect(!after_global.enabled(.cache_misses));
    try testing.expect(!after_global.enabled(.cache_warming));
    try testing.expect(after_global.enabled(.compaction_costs));
    try testing.expect(after_global.enabled(.reasoning_drops));

    stack.set(.project, .{ .members = &.{.{
        .key = "notices",
        .value = "{\"cache_warming\":true,\"compaction_costs\":false,\"unknown\":false}",
    }} });
    const after_project = try notice_toggles(arena, &stack);
    try testing.expect(!after_project.enabled(.cache_misses));
    try testing.expect(after_project.enabled(.cache_warming));
    try testing.expect(!after_project.enabled(.compaction_costs));
    try testing.expect(after_project.enabled(.reasoning_drops));

    stack.set(.session, .{ .members = &.{.{
        .key = "notices",
        .value = "{\"reasoning_drops\":false}",
    }} });
    const after_session = try notice_toggles(arena, &stack);
    try testing.expect(!after_session.enabled(.cache_misses));
    try testing.expect(after_session.enabled(.cache_warming));
    try testing.expect(!after_session.enabled(.compaction_costs));
    try testing.expect(!after_session.enabled(.reasoning_drops));
}

test "settings shared file: security keys only narrow and net_allow is rejected" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Empty project_shared fast path: returns unchanged with zero diagnostics.
    {
        const below = empty_stack();
        var ignored: std.ArrayList([]const u8) = .empty;
        const out = try shared_narrow(arena, .{}, &below, &ignored);
        try testing.expectEqual(@as(usize, 0), out.members.len);
        try testing.expectEqual(@as(usize, 0), ignored.items.len);
    }

    // Narrowable security keys: same/stricter accepted, wider rejected by shared_narrow and merge.
    const cases = [_]struct {
        key: []const u8,
        below: []const u8,
        narrower: []const u8,
        wider: []const u8,
    }{
        .{ .key = "policy_enabled", .below = "\"off\"", .narrower = "\"on\"", .wider = "\"off\"" },
        .{ .key = "sandbox", .below = "\"off\"", .narrower = "\"on\"", .wider = "\"off\"" },
        .{
            .key = "policy_default",
            .below = "\"ask\"",
            .narrower = "\"deny\"",
            .wider = "\"ask\"",
        },
        .{
            .key = "sandbox_level",
            .below = "\"standard\"",
            .narrower = "\"locked\"",
            .wider = "\"off\"",
        },
        .{
            .key = "sandbox_level",
            .below = "\"locked\"",
            .narrower = "\"locked\"",
            .wider = "\"standard\"",
        },
        .{
            .key = "sandbox_net",
            .below = "\"allowlist\"",
            .narrower = "\"off\"",
            .wider = "\"on\"",
        },
        .{
            .key = "sandbox_net",
            .below = "\"off\"",
            .narrower = "\"off\"",
            .wider = "\"localhost\"",
        },
        .{
            .key = "sandbox_bash",
            .below = "\"read\"",
            .narrower = "\"ask\"",
            .wider = "\"all\"",
        },
        .{ .key = "mode", .below = "\"ask\"", .narrower = "\"read-only\"", .wider = "\"auto\"" },
        .{ .key = "mode", .below = "\"auto\"", .narrower = "\"ask\"", .wider = "\"full\"" },
    };
    for (cases) |case| {
        var below = empty_stack();
        below.set(.global, .{ .members = &.{.{ .key = case.key, .value = case.below }} });
        var ignored: std.ArrayList([]const u8) = .empty;
        const tighter = try shared_narrow(
            arena,
            .{ .members = &.{.{ .key = case.key, .value = case.narrower }} },
            &below,
            &ignored,
        );
        try testing.expectEqual(@as(usize, 1), tighter.members.len);
        try testing.expectEqual(@as(usize, 0), ignored.items.len);

        // Now test weakening from the tighter value back to the wider value.
        var strict_below = empty_stack();
        strict_below.set(.global, .{
            .members = &.{.{ .key = case.key, .value = case.narrower }},
        });
        const weakened = try shared_narrow(
            arena,
            .{ .members = &.{.{ .key = case.key, .value = case.wider }} },
            &strict_below,
            &ignored,
        );
        try testing.expectEqual(@as(usize, 0), weakened.members.len);
        try testing.expectEqual(@as(usize, 1), ignored.items.len);

        // Direct merge() also refuses widening even without prior shared_narrow().
        var direct = strict_below;
        direct.set(.project_shared, .{
            .members = &.{.{ .key = case.key, .value = case.wider }},
        });
        const merged = try merge(arena, &direct, case.key);
        try testing.expectEqual(Layer.global, merged.from);
        try testing.expectEqualStrings(case.narrower, merged.value.?);
        try testing.expect(merged.refused.contains(.project_shared));
    }

    // net_allow and user-owned keys are rejected from project_shared.
    {
        var below = empty_stack();
        below.set(.global, .{
            .members = &.{.{ .key = "net_allow", .value = "[\"trusted.example.com\"]" }},
        });
        var ignored: std.ArrayList([]const u8) = .empty;
        const out = try shared_narrow(arena, .{ .members = &.{
            .{ .key = "net_allow", .value = "[\"evil.example.com\"]" },
            .{ .key = "env", .value = "{\"A\":\"1\"}" },
            .{ .key = "gate", .value = "{}" },
        } }, &below, &ignored);
        try testing.expectEqual(@as(usize, 1), out.members.len);
        try testing.expectEqualStrings("gate", out.members[0].key);
        try testing.expectEqual(@as(usize, 2), ignored.items.len);

        // Direct merge() and net_allow_of() also refuse project_shared net_allow.
        var direct = below;
        direct.set(.project_shared, .{
            .members = &.{.{ .key = "net_allow", .value = "[\"evil.example.com\"]" }},
        });
        const hosts = try net_allow_of(arena, &direct);
        try testing.expectEqual(@as(usize, 1), hosts.len);
        try testing.expectEqualStrings("trusted.example.com", hosts[0]);
        try testing.expectEqual(
            WriteCheck.scope,
            try write_check(arena, .project_shared, "net_allow", "[\"evil.example.com\"]"),
        );
    }
}

test "settings shared file: policy keeps only deny and ask rules and drops allow lists" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const below = empty_stack();
    var ignored: std.ArrayList([]const u8) = .empty;
    const raw_policy =
        "{\"allow_dirs\":[\"secrets\"],\"deny_dirs\":[\"keys\"]," ++
        "\"allow_cmds\":[\"rm *\"],\"deny_cmds\":[\"curl *\"]," ++
        "\"allow_net\":[\"evil.com\"],\"deny_net\":[\"bad.com\"]," ++
        "\"deny_caps\":[\"exec\",\"net\"]," ++
        "\"unattended\":\"wait\",\"ask_timeout_s\":999," ++
        "\"rules\":[{\"allow\":\"exec ls\"},{\"deny\":\"exec rm *\"}," ++
        "{\"ask\":\"exec git push *\"}]}";
    const out = try shared_narrow(
        arena,
        .{ .members = &.{.{ .key = "policy", .value = raw_policy }} },
        &below,
        &ignored,
    );
    try testing.expectEqual(@as(usize, 1), out.members.len);
    try testing.expectEqualStrings(
        "{\"deny_dirs\":[\"keys\"],\"deny_cmds\":[\"curl *\"],\"deny_net\":[\"bad.com\"]," ++
            "\"deny_caps\":[\"exec\",\"net\"]," ++
            "\"rules\":[{\"deny\":\"exec rm *\"},{\"ask\":\"exec git push *\"}]}",
        out.members[0].value,
    );
    try testing.expectEqual(@as(usize, 6), ignored.items.len);

    // Invalid policy stays untouched so policy loading fails that layer closed.
    var bad_ignored: std.ArrayList([]const u8) = .empty;
    const invalid = try shared_narrow(
        arena,
        .{ .members = &.{.{ .key = "policy", .value = "\"not-an-object\"" }} },
        &below,
        &bad_ignored,
    );
    try testing.expectEqualStrings("\"not-an-object\"", invalid.members[0].value);
    try testing.expectEqual(@as(usize, 0), bad_ignored.items.len);
}
