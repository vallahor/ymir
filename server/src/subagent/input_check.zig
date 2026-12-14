//! Input check for `subagent.<verb>` starts: one strict schema per verb and one refusal
//! text per refusal kind. A refusal names the verb, the field or value, and the call form.
//!
//! The validator reads a decoded JSON object and returns the first refusal, or null when
//! the input is valid. The caller turns a refusal into text with `refusal_text`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;
const Value = std.json.Value;

/// Closed set of input refusals for a start verb.
pub const InputRefusal = enum {
    unknown_field,
    missing_field,
    wrong_type,
    bad_enum,
    empty_task,
    no_accept,
    no_query,
    inline_unsupported,
    model_not_allowed,
};

/// Closed set of `subagent.<verb>` helpers that start a run.
pub const StartVerb = enum {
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

    pub fn parse(name: []const u8) ?StartVerb {
        return std.meta.stringToEnum(StartVerb, name);
    }

    /// The call form that each refusal text ends with.
    pub fn form_hint(verb: StartVerb) []const u8 {
        return switch (verb) {
            inline .code, .fix, .docs, .repro, .bench, .cleanup => |tag| "subagent." ++
                @tagName(tag) ++ "{task, accept, query|query_skip}",
            inline .investigate, .design => |tag| "subagent." ++ @tagName(tag) ++
                "{task, query|query_skip}",
            inline .review, .eval => |tag| "subagent." ++ @tagName(tag) ++
                "{task, of, query|query_skip}",
            inline .integrate, .rework => |tag| "subagent." ++ @tagName(tag) ++
                "{task, of, accept, query|query_skip}",
            .summarize => "subagent.summarize{task|of, audience?, scope?}",
            .specialist => "subagent.specialist{name, task, query|query_skip}",
        };
    }

    /// A verb with a stage contract may run inline; a specialist has no known profile kind.
    pub fn allows_inline(verb: StartVerb) bool {
        return switch (verb) {
            .code, .fix, .investigate, .design, .docs, .review, .eval, .summarize => true,
            .integrate, .rework, .repro, .bench, .cleanup => true,
            .specialist => false,
        };
    }

    fn requires_accept(verb: StartVerb) bool {
        return switch (verb) {
            .code, .fix, .docs, .integrate, .rework, .repro, .bench, .cleanup => true,
            .investigate, .design, .review, .eval, .summarize, .specialist => false,
        };
    }

    fn takes_of(verb: StartVerb) bool {
        return switch (verb) {
            .review, .eval, .summarize, .integrate, .rework => true,
            .code, .fix, .investigate, .design, .docs, .specialist => false,
            .repro, .bench, .cleanup => false,
        };
    }

    fn requires_of(verb: StartVerb) bool {
        return switch (verb) {
            .review, .eval, .integrate, .rework => true,
            .summarize, .code, .fix, .investigate, .design, .docs, .specialist => false,
            .repro, .bench, .cleanup => false,
        };
    }

    /// A verb that reads checkout source takes query, query_skip and worktree.
    fn takes_scope(verb: StartVerb) bool {
        return switch (verb) {
            .summarize => false,
            .code, .fix, .investigate, .design, .docs, .review, .eval, .specialist => true,
            .integrate, .rework, .repro, .bench, .cleanup => true,
        };
    }

    pub fn fields(verb: StartVerb) FieldSet {
        var set: FieldSet = .initMany(&.{
            .task,     .name,     .label,   .model,   .effort,      .@"inline",
            .lessons,  .step,     .plan,    .brief,   .group,       .policy,
            .metadata, .strategy, .request, .handoff, .base_branch, .from,
        });
        if (verb.takes_scope()) {
            set.setUnion(.initMany(&.{ .query_skip, .query, .worktree }));
        }
        if (verb.requires_accept()) set.insert(.accept);
        if (verb.takes_of()) set.insert(.of);
        if (verb == .eval) set.setUnion(.initMany(&.{ .goal, .accept, .checks }));
        if (verb == .summarize) set.setUnion(.initMany(&.{ .audience, .scope, .since }));
        if (verb == .specialist) set.insert(.specialist);
        return set;
    }
};

/// One refusal with the data its text names. The slices borrow the checked object or the
/// arena of `validate_json`.
pub const RefusalDetail = struct {
    refusal: InputRefusal,
    verb: StartVerb,
    field: []const u8 = "",
    value: []const u8 = "",
    allowed: []const u8 = "",
};

pub const ValidationOptions = struct {
    require_accept: bool = true,
    require_scout: bool = true,
    /// Models from settings `verb_models`; null allows any model.
    allowed_models: ?[]const []const u8 = null,
};

/// Closed set of start fields. A key outside it, or outside the verb's set, is refused.
pub const Field = enum {
    task,
    name,
    label,
    accept,
    query_skip,
    query,
    of,
    audience,
    scope,
    since,
    goal,
    checks,
    specialist,
    model,
    effort,
    @"inline",
    worktree,
    lessons,
    step,
    plan,
    brief,
    group,
    policy,
    metadata,
    strategy,
    request,
    handoff,
    base_branch,
    from,

    fn shape(field: Field) Shape {
        return switch (field) {
            .task, .name, .label, .query_skip, .of, .audience, .scope => .string,
            .model, .effort, .lessons, .brief, .group, .goal, .specialist, .strategy => .string,
            .handoff, .base_branch, .from => .string,
            .accept, .checks => .check_list,
            .query => .clone_list,
            .@"inline", .worktree => .boolean,
            .step, .request => .integer,
            .plan, .since => .plan_id,
            .policy => .policy,
            .metadata => .object,
        };
    }

    /// The allowed values of an enum field, as the refusal names them; null for other fields.
    fn enum_names(field: Field) ?[]const u8 {
        return switch (field) {
            .effort => comptime names_of(Effort),
            .lessons => comptime names_of(Lessons),
            .audience => comptime names_of(Audience),
            .scope => comptime names_of(Scope),
            .task, .name, .label, .accept, .query_skip, .query, .of, .model => null,
            .@"inline", .worktree, .step, .plan, .brief => null,
            .since, .goal, .checks, .specialist, .group, .policy, .metadata, .strategy => null,
            .request, .handoff, .base_branch, .from => null,
        };
    }

    fn enum_accepts(field: Field, text: []const u8) bool {
        return switch (field) {
            .effort => std.meta.stringToEnum(Effort, text) != null,
            .lessons => std.meta.stringToEnum(Lessons, text) != null,
            .audience => std.meta.stringToEnum(Audience, text) != null,
            .scope => std.meta.stringToEnum(Scope, text) != null,
            .task, .name, .label, .accept, .query_skip, .query, .of, .model => true,
            .@"inline", .worktree, .step, .plan, .brief => true,
            .since, .goal, .checks, .specialist, .group, .policy, .metadata, .strategy => true,
            .request, .handoff, .base_branch, .from => true,
        };
    }
};

const FieldSet = std.enums.EnumSet(Field);

const Effort = enum { low, medium, high, xhigh };
const Lessons = enum { on, off };
const Audience = enum { user, agent };
const Scope = enum { session, project };

/// The JSON value shape of a field.
const Shape = enum {
    string,
    boolean,
    integer,
    check_list,
    clone_list,
    plan_id,
    policy,
    object,

    fn text(shape: Shape) []const u8 {
        return switch (shape) {
            .string => "a string",
            .boolean => "a boolean",
            .integer => "an integer",
            .check_list => "a list of nonempty strings",
            .clone_list => "a list of clone objects",
            .plan_id => "a string or an integer",
            .policy => "an object or a string",
            .object => "an object",
        };
    }

    fn accepts(shape: Shape, value: Value) bool {
        return switch (shape) {
            .string => value == .string,
            .boolean => value == .bool,
            .integer => value == .integer,
            .plan_id => value == .string or value == .integer,
            .policy => value == .object or value == .string,
            .object => value == .object,
            .check_list => switch (value) {
                .array => |list| for (list.items) |item| {
                    if (item != .string) break false;
                    if (is_blank(item.string)) break false;
                } else true,
                else => false,
            },
            .clone_list => switch (value) {
                .array => |list| for (list.items) |item| {
                    if (item != .object) break false;
                } else true,
                else => false,
            },
        };
    }
};

fn names_of(comptime E: type) []const u8 {
    var text: []const u8 = "";
    for (std.enums.values(E), 0..) |tag, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ @tagName(tag);
    }
    return text;
}

pub fn is_blank(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var iter = view.iterator();
    while (iter.nextCodepoint()) |rune| switch (rune) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a => {},
        0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => {},
        else => return false,
    };
    return true;
}

const KNOWN_PATH_PREFIXES = [_][]const u8{
    "src/",      "ui/",      "server/",   "docs/",    "tools/",    "tests/",
    "test/",     "cmd/",     "pkg/",      "lib/",     "internal/", "app/",
    "packages/", "scripts/", "examples/", ".agents/", ".ymir/",
};

const KNOWN_FILE_EXTS = [_][]const u8{
    ".zig", ".md",   ".txt",  ".json", ".zon",  ".c",     ".h",    ".cc",
    ".cpp", ".hpp",  ".go",   ".rs",   ".ts",   ".tsx",   ".js",   ".jsx",
    ".py",  ".lua",  ".sh",   ".toml", ".yaml", ".yml",   ".html", ".css",
    ".sql", ".odin", ".java", ".kt",   ".rb",   ".swift",
};

/// True when `task` names at least one explicit relative repo file path
/// (such as `src/...`, `ui/...`, `server/...`, `build.zig`, or `README.md`).
pub fn task_names_repo_path(task: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, task, " \t\r\n`\"'()[]{}<>,;=");
    while (words.next()) |word| {
        if (std.mem.find(u8, word, "://") != null) continue;
        const head = if (std.mem.cutScalar(u8, word, ':')) |pair| pair[0] else word;
        const raw = std.mem.trimEnd(u8, head, ".");
        if (raw.len < 3) continue;
        if (raw[0] == '/' or raw[0] == '~' or raw[0] == '-') continue;
        if (std.mem.find(u8, raw, "..") != null) continue;
        var valid_chars = true;
        for (raw) |c| {
            if (c <= ' ' or c == 127) {
                valid_chars = false;
                break;
            }
        }
        if (!valid_chars) continue;
        const slash_count = std.mem.count(u8, raw, "/");
        if (slash_count > 0) {
            if (raw[0] == '/') continue;
            for (KNOWN_PATH_PREFIXES) |prefix| {
                if (std.mem.startsWith(u8, raw, prefix) and raw.len > prefix.len) return true;
            }
            if (slash_count >= 2) return true;
            const ext = std.fs.path.extension(raw);
            if (ext.len >= 2 and ext.len <= 8) return true;
        } else {
            const ext = std.fs.path.extension(raw);
            if (ext.len >= 2 and raw.len > ext.len) {
                for (KNOWN_FILE_EXTS) |known| {
                    if (std.mem.eql(u8, ext, known)) return true;
                }
            }
        }
    }
    return false;
}
fn string_of(object: ObjectMap, comptime field: Field) ?[]const u8 {
    comptime assert(field.shape() == .string);
    const value = object.get(@tagName(field)) orelse return null;
    return value.string;
}

fn list_length(object: ObjectMap, comptime field: Field) usize {
    comptime assert(field.shape() == .check_list or field.shape() == .clone_list);
    const value = object.get(@tagName(field)) orelse return 0;
    return value.array.items.len;
}

/// Checks one start input against the verb's schema and returns the first refusal.
/// `arena` holds the joined model list of `model_not_allowed`.
pub fn validate_json(
    arena: Allocator,
    verb: StartVerb,
    object: ObjectMap,
    options: ValidationOptions,
) Allocator.Error!?RefusalDetail {
    const allowed_fields = verb.fields();
    // The keys are unique, so the loop ends at an unknown key after at most one key per field.
    for (object.keys(), object.values()) |key, value| {
        const field = std.meta.stringToEnum(Field, key) orelse
            return .{ .refusal = .unknown_field, .verb = verb, .field = key };
        if (!allowed_fields.contains(field)) {
            return .{ .refusal = .unknown_field, .verb = verb, .field = key };
        }
        if (!field.shape().accepts(value)) return .{
            .refusal = .wrong_type,
            .verb = verb,
            .field = key,
            .allowed = field.shape().text(),
        };
        if (!field.enum_accepts(if (value == .string) value.string else "")) return .{
            .refusal = .bad_enum,
            .verb = verb,
            .field = key,
            .value = value.string,
            .allowed = field.enum_names().?,
        };
    }

    const inline_on = if (object.get("inline")) |value| value.bool else false;
    if (inline_on and !verb.allows_inline()) {
        return .{ .refusal = .inline_unsupported, .verb = verb, .field = "inline" };
    }

    const of = string_of(object, .of);
    const of_given = if (of) |text| !is_blank(text) else false;
    const scope_given = if (string_of(object, .scope)) |text| !is_blank(text) else false;
    const task_optional = inline_on or verb == .eval or
        (verb == .summarize and (of_given or scope_given));
    if (string_of(object, .task)) |task| {
        if (is_blank(task)) return .{ .refusal = .empty_task, .verb = verb, .field = "task" };
    } else if (!task_optional) {
        return .{ .refusal = .empty_task, .verb = verb, .field = "task" };
    }
    if (verb == .specialist) {
        const name_given = (if (string_of(object, .name)) |text| !is_blank(text) else false) or
            (if (string_of(object, .specialist)) |text| !is_blank(text) else false);
        if (!name_given) return .{
            .refusal = .missing_field,
            .verb = verb,
            .field = "name",
            .allowed = "\"<profile name>\"",
        };
    }
    if (verb.requires_of() and !of_given) return .{
        .refusal = .missing_field,
        .verb = verb,
        .field = "of",
        .allowed = "\"<run id>\"",
    };
    if (options.allowed_models) |models| if (string_of(object, .model)) |model| {
        for (models) |allowed| {
            if (std.mem.eql(u8, allowed, model)) break;
        } else return .{
            .refusal = .model_not_allowed,
            .verb = verb,
            .field = "model",
            .value = model,
            .allowed = try std.mem.join(arena, ", ", models),
        };
    };
    if (options.require_accept and verb.requires_accept() and !inline_on) {
        if (list_length(object, .accept) == 0) {
            return .{ .refusal = .no_accept, .verb = verb, .field = "accept" };
        }
    }
    if (options.require_scout and verb.takes_scope() and !inline_on) {
        const skip_given = if (string_of(object, .query_skip)) |text| !is_blank(text) else false;
        const query_given = list_length(object, .query) > 0;
        const handoff_given = if (string_of(object, .handoff)) |text| !is_blank(text) else false;
        const from_given = if (string_of(object, .from)) |text| !is_blank(text) else false;
        const task_has_path = if (string_of(object, .task)) |text|
            task_names_repo_path(text)
        else
            false;
        if (!query_given and !skip_given and !handoff_given and !from_given and !task_has_path) {
            return .{ .refusal = .no_query, .verb = verb, .field = "query" };
        }
    }
    return null;
}

/// The model-visible text of a refusal. The caller frees the result.
pub fn refusal_text(gpa: Allocator, detail: RefusalDetail) Allocator.Error![]u8 {
    const body = switch (detail.refusal) {
        .unknown_field => try gpa.print("unknown field {s}.", .{detail.field}),
        .missing_field => switch (detail.verb) {
            .review => try gpa.dupe(
                u8,
                "of is required: of=\"<child_id>\" reviews a finished child run. " ++
                    "To review main-checkout changes without a child, use " ++
                    "subagent.investigate{task=...}.",
            ),
            else => try gpa.print(
                "{s} is required: {s}={s}.",
                .{ detail.field, detail.field, detail.allowed },
            ),
        },
        .wrong_type => try gpa.print("{s} must be {s}.", .{ detail.field, detail.allowed }),
        .bad_enum => try gpa.print(
            "{s}={s} is not valid; allowed: {s}.",
            .{ detail.field, detail.value, detail.allowed },
        ),
        .empty_task => try gpa.dupe(
            u8,
            "task is required and must not be blank: task=\"<complete brief>\".",
        ),
        .no_accept => try gpa.dupe(u8, "accept is required: accept={\"<check that proves it>\"}."),
        .no_query => try gpa.dupe(
            u8,
            "start requires a query handoff or a nonempty query_skip reason: " ++
                "query={{clone=\"<qid>\"}} or query_skip=\"<why>\".",
        ),
        .inline_unsupported => body: {
            assert(!detail.verb.allows_inline());
            break :body try gpa.dupe(u8, "inline=true needs a profile kind; none is known.");
        },
        .model_not_allowed => try gpa.print(
            "model {s} is not allowed; allowed: {s} (settings verb_models).",
            .{ detail.value, detail.allowed },
        ),
    };
    defer gpa.free(body);
    return gpa.print(
        "subagent.{t}: {s} Form: {s}.",
        .{ detail.verb, body, detail.verb.form_hint() },
    );
}

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,

    fn init() Fixture {
        return .{ .arena_state = .init(testing.allocator) };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.arena_state.deinit();
        fixture.* = undefined;
    }

    fn check(
        fixture: *Fixture,
        verb: StartVerb,
        source: []const u8,
        options: ValidationOptions,
    ) !?RefusalDetail {
        const arena = fixture.arena_state.allocator();
        const value = try std.json.parseFromSliceLeaky(Value, arena, source, .{});
        if (value != .object) return error.NotAnObject;
        return validate_json(arena, verb, value.object, options);
    }

    fn expect_ok(fixture: *Fixture, verb: StartVerb, source: []const u8) !void {
        try testing.expectEqual(null, try fixture.check(verb, source, .{}));
    }

    fn expect_refusal(
        fixture: *Fixture,
        verb: StartVerb,
        source: []const u8,
        refusal: InputRefusal,
        field: []const u8,
    ) !void {
        const detail = (try fixture.check(verb, source, .{})) orelse return error.NoRefusal;
        try testing.expectEqual(refusal, detail.refusal);
        try testing.expectEqual(verb, detail.verb);
        try testing.expectEqualStrings(field, detail.field);
    }
};

fn expect_text(expected: []const u8, detail: RefusalDetail) !void {
    const text = try refusal_text(testing.allocator, detail);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "input_check: StartVerb parses the start verbs and nothing else" {
    try testing.expectEqual(StartVerb.code, StartVerb.parse("code").?);
    try testing.expectEqual(StartVerb.cleanup, StartVerb.parse("cleanup").?);
    try testing.expectEqual(StartVerb.specialist, StartVerb.parse("specialist").?);
    try testing.expectEqual(null, StartVerb.parse("list"));
    try testing.expectEqual(null, StartVerb.parse("start"));
    try testing.expectEqual(null, StartVerb.parse("Code"));
    try testing.expectEqual(null, StartVerb.parse(""));
}

test "input_check: form hints and inline support per verb" {
    try testing.expectEqualStrings(
        "subagent.code{task, accept, query|query_skip}",
        StartVerb.code.form_hint(),
    );
    try testing.expectEqualStrings(
        "subagent.cleanup{task, accept, query|query_skip}",
        StartVerb.cleanup.form_hint(),
    );
    try testing.expectEqualStrings(
        "subagent.design{task, query|query_skip}",
        StartVerb.design.form_hint(),
    );
    try testing.expectEqualStrings(
        "subagent.eval{task, of, query|query_skip}",
        StartVerb.eval.form_hint(),
    );
    try testing.expectEqualStrings(
        "subagent.rework{task, of, accept, query|query_skip}",
        StartVerb.rework.form_hint(),
    );
    try testing.expectEqualStrings(
        "subagent.summarize{task|of, audience?, scope?}",
        StartVerb.summarize.form_hint(),
    );
    try testing.expectEqualStrings(
        "subagent.specialist{name, task, query|query_skip}",
        StartVerb.specialist.form_hint(),
    );
    for (std.enums.values(StartVerb)) |verb| {
        try testing.expectEqual(verb != .specialist, verb.allows_inline());
    }
}

test "input_check: refusal_text gives one exact text per refusal" {
    try expect_text(
        "subagent.code: unknown field role. " ++
            "Form: subagent.code{task, accept, query|query_skip}.",
        .{ .refusal = .unknown_field, .verb = .code, .field = "role" },
    );
    try expect_text(
        "subagent.review: of is required: of=\"<child_id>\" reviews a finished child run. " ++
            "To review main-checkout changes without a child, use " ++
            "subagent.investigate{task=...}. " ++
            "Form: subagent.review{task, of, query|query_skip}.",
        .{ .refusal = .missing_field, .verb = .review, .field = "of", .allowed = "\"<run id>\"" },
    );
    try expect_text(
        "subagent.eval: of is required: of=\"<run id>\". " ++
            "Form: subagent.eval{task, of, query|query_skip}.",
        .{ .refusal = .missing_field, .verb = .eval, .field = "of", .allowed = "\"<run id>\"" },
    );
    try expect_text(
        "subagent.fix: inline must be a boolean. " ++
            "Form: subagent.fix{task, accept, query|query_skip}.",
        .{ .refusal = .wrong_type, .verb = .fix, .field = "inline", .allowed = "a boolean" },
    );
    try expect_text(
        "subagent.summarize: audience=team is not valid; allowed: user, agent. " ++
            "Form: subagent.summarize{task|of, audience?, scope?}.",
        .{
            .refusal = .bad_enum,
            .verb = .summarize,
            .field = "audience",
            .value = "team",
            .allowed = "user, agent",
        },
    );
    try expect_text(
        "subagent.design: task is required and must not be blank: task=\"<complete brief>\". " ++
            "Form: subagent.design{task, query|query_skip}.",
        .{ .refusal = .empty_task, .verb = .design, .field = "task" },
    );
    try expect_text(
        "subagent.code: accept is required: accept={\"<check that proves it>\"}. " ++
            "Form: subagent.code{task, accept, query|query_skip}.",
        .{ .refusal = .no_accept, .verb = .code, .field = "accept" },
    );
    try expect_text(
        "subagent.investigate: start requires a query handoff or a nonempty " ++
            "query_skip reason: query={{clone=\"<qid>\"}} or query_skip=\"<why>\". " ++
            "Form: subagent.investigate{task, query|query_skip}.",
        .{ .refusal = .no_query, .verb = .investigate, .field = "query" },
    );
    try expect_text(
        "subagent.specialist: inline=true needs a profile kind; none is known. " ++
            "Form: subagent.specialist{name, task, query|query_skip}.",
        .{ .refusal = .inline_unsupported, .verb = .specialist, .field = "inline" },
    );
    try expect_text(
        "subagent.code: model x is not allowed; allowed: a, b (settings verb_models). " ++
            "Form: subagent.code{task, accept, query|query_skip}.",
        .{
            .refusal = .model_not_allowed,
            .verb = .code,
            .field = "model",
            .value = "x",
            .allowed = "a, b",
        },
    );
}

test "input_check: valid inputs pass for each verb shape" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_ok(.code,
        \\{"task":"t","accept":["zig build check"],"query_skip":"no files","name":"n",
        \\ "model":"m","effort":"high","inline":false,"worktree":true,"lessons":"off",
        \\ "step":2,"plan":"p1","brief":"b"}
    );
    try fixture.expect_ok(.investigate, "{\"task\":\"t\",\"query\":[{\"clone\":\"q1-aa\"}]}");
    try fixture.expect_ok(.review, "{\"task\":\"t\",\"of\":\"yw_1\",\"query_skip\":\"diff\"}");
    try fixture.expect_ok(
        .summarize,
        "{\"of\":\"yw_1\",\"audience\":\"user\",\"scope\":\"project\"}",
    );
    try fixture.expect_ok(.specialist, "{\"name\":\"sec\",\"task\":\"t\",\"query_skip\":\"none\"}");
    try fixture.expect_ok(
        .rework,
        "{\"task\":\"t\",\"of\":\"yw_1\",\"accept\":[\"c\"],\"plan\":3,\"query_skip\":\"k\"}",
    );
}

test "input_check: unknown_field names keys outside the verb's set" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    const tail = ",\"accept\":[\"c\"],\"query_skip\":\"k\"}";
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"t\",\"role\":\"subagent\"" ++ tail,
        .unknown_field,
        "role",
    );
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"t\",\"agent\":\"x\"" ++ tail,
        .unknown_field,
        "agent",
    );
    try fixture.expect_refusal(
        .fix,
        "{\"task\":\"t\",\"kind\":\"fix\"" ++ tail,
        .unknown_field,
        "kind",
    );
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"t\",\"of\":\"yw_1\"" ++ tail,
        .unknown_field,
        "of",
    );
    try fixture.expect_refusal(
        .investigate,
        "{\"task\":\"t\",\"accept\":[\"c\"]}",
        .unknown_field,
        "accept",
    );
    try fixture.expect_refusal(
        .summarize,
        "{\"of\":\"yw_1\",\"query_skip\":\"k\"}",
        .unknown_field,
        "query_skip",
    );
    try fixture.expect_refusal(
        .review,
        "{\"task\":\"t\",\"of\":\"y\",\"audience\":\"user\"}",
        .unknown_field,
        "audience",
    );
}

test "input_check: wrong_type refuses each field shape" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_refusal(.code, "{\"task\":1}", .wrong_type, "task");
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"inline\":\"yes\"}", .wrong_type, "inline");
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"worktree\":1}", .wrong_type, "worktree");
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"accept\":\"c\"}", .wrong_type, "accept");
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"t\",\"accept\":[\"c\",\" \"]}",
        .wrong_type,
        "accept",
    );
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"accept\":[1]}", .wrong_type, "accept");
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"model\":true}", .wrong_type, "model");
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"effort\":3}", .wrong_type, "effort");
    try fixture.expect_refusal(.review, "{\"task\":\"t\",\"of\":[]}", .wrong_type, "of");
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"t\",\"query_skip\":false}",
        .wrong_type,
        "query_skip",
    );
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"query\":[\"src\"]}", .wrong_type, "query");
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"step\":\"2\"}", .wrong_type, "step");
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"plan\":true}", .wrong_type, "plan");
    const detail = (try fixture.check(.code, "{\"task\":\"t\",\"inline\":1}", .{})).?;
    try testing.expectEqualStrings("a boolean", detail.allowed);
}

test "input_check: bad_enum refuses values outside each closed set" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"t\",\"effort\":\"adaptive\"}",
        .bad_enum,
        "effort",
    );
    try fixture.expect_refusal(.code, "{\"task\":\"t\",\"lessons\":\"yes\"}", .bad_enum, "lessons");
    try fixture.expect_refusal(
        .summarize,
        "{\"of\":\"y\",\"audience\":\"team\"}",
        .bad_enum,
        "audience",
    );
    try fixture.expect_refusal(.summarize, "{\"of\":\"y\",\"scope\":\"repo\"}", .bad_enum, "scope");
    const detail = (try fixture.check(.code, "{\"task\":\"t\",\"effort\":\"max\"}", .{})).?;
    try testing.expectEqualStrings("max", detail.value);
    try testing.expectEqualStrings("low, medium, high, xhigh", detail.allowed);
    try fixture.expect_ok(.design, "{\"task\":\"t\",\"effort\":\"xhigh\",\"lessons\":\"on\"," ++
        "\"query_skip\":\"k\"}");
}

test "input_check: empty_task refuses a missing or blank task" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_refusal(
        .code,
        "{\"accept\":[\"c\"],\"query_skip\":\"k\"}",
        .empty_task,
        "task",
    );
    try fixture.expect_refusal(
        .design,
        "{\"task\":\" \\t\\n\\u000b\",\"query_skip\":\"k\"}",
        .empty_task,
        "task",
    );
    try fixture.expect_refusal(.summarize, "{\"audience\":\"user\"}", .empty_task, "task");
    try fixture.expect_refusal(.summarize, "{\"of\":\" \"}", .empty_task, "task");
    try fixture.expect_refusal(.summarize, "{\"of\":\"y\",\"task\":\"\"}", .empty_task, "task");
    try fixture.expect_ok(.summarize, "{\"task\":\"sum up the session\"}");
}

test "input_check: missing_field refuses a missing of and a missing specialist name" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_refusal(
        .review,
        "{\"task\":\"t\",\"query_skip\":\"k\"}",
        .missing_field,
        "of",
    );
    try fixture.expect_refusal(
        .eval,
        "{\"task\":\"t\",\"of\":\" \",\"query_skip\":\"k\"}",
        .missing_field,
        "of",
    );
    try fixture.expect_refusal(.integrate, "{\"task\":\"t\",\"accept\":[\"c\"]," ++
        "\"query_skip\":\"k\"}", .missing_field, "of");
    try fixture.expect_refusal(.rework, "{\"task\":\"t\",\"accept\":[\"c\"]," ++
        "\"query_skip\":\"k\"}", .missing_field, "of");
    try fixture.expect_refusal(
        .specialist,
        "{\"task\":\"t\",\"query_skip\":\"k\"}",
        .missing_field,
        "name",
    );
    const detail = (try fixture.check(.review, "{\"task\":\"t\"}", .{})).?;
    try testing.expectEqualStrings("\"<run id>\"", detail.allowed);
    try fixture.expect_ok(.integrate, "{\"task\":\"t\",\"of\":\"y\",\"accept\":[\"c\"]," ++
        "\"query_skip\":\"k\"}");
}

test "input_check: inline_unsupported refuses inline only where no stage contract exists" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_refusal(
        .specialist,
        "{\"name\":\"sec\",\"task\":\"t\",\"inline\":true}",
        .inline_unsupported,
        "inline",
    );
    try fixture.expect_ok(.specialist, "{\"name\":\"sec\",\"task\":\"t\",\"inline\":false," ++
        "\"query_skip\":\"k\"}");
    // An inline stage needs no accept and no scout.
    try fixture.expect_ok(.code, "{\"task\":\"t\",\"inline\":true}");
    try fixture.expect_ok(.summarize, "{\"of\":\"y\",\"inline\":true}");
}

test "input_check: no_accept refuses a subagent verb without checks" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"t\",\"query_skip\":\"k\"}",
        .no_accept,
        "accept",
    );
    try fixture.expect_refusal(
        .cleanup,
        "{\"task\":\"t\",\"accept\":[],\"query_skip\":\"k\"}",
        .no_accept,
        "accept",
    );
    const source = "{\"task\":\"t\",\"query_skip\":\"k\"}";
    try testing.expectEqual(null, try fixture.check(.code, source, .{ .require_accept = false }));
    try fixture.expect_ok(.investigate, source);
}

test "input_check: no_query refuses a checkout verb without scope" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_refusal(.investigate, "{\"task\":\"t\"}", .no_query, "query");
    try fixture.expect_refusal(
        .investigate,
        "{\"task\":\"t\",\"query_skip\":\"  \"}",
        .no_query,
        "query",
    );
    try fixture.expect_refusal(.investigate, "{\"task\":\"t\",\"query\":[]}", .no_query, "query");
    try fixture.expect_refusal(.specialist, "{\"name\":\"n\",\"task\":\"t\"}", .no_query, "query");
    const source = "{\"task\":\"t\"}";
    try testing.expectEqual(null, try fixture.check(.design, source, .{ .require_scout = false }));
    try fixture.expect_ok(.summarize, source);
}

test "input_check: model_not_allowed names the allowed models" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    const models: []const []const u8 = &.{ "a", "b" };
    const source = "{\"task\":\"t\",\"model\":\"x\",\"query_skip\":\"k\"}";
    const detail = (try fixture.check(.design, source, .{ .allowed_models = models })).?;
    try testing.expectEqual(InputRefusal.model_not_allowed, detail.refusal);
    try testing.expectEqualStrings("x", detail.value);
    try testing.expectEqualStrings("a, b", detail.allowed);
    try expect_text(
        "subagent.design: model x is not allowed; allowed: a, b (settings verb_models). " ++
            "Form: subagent.design{task, query|query_skip}.",
        detail,
    );
    const allowed = "{\"task\":\"t\",\"model\":\"b\",\"query_skip\":\"k\"}";
    try testing.expectEqual(null, try fixture.check(
        .design,
        allowed,
        .{ .allowed_models = models },
    ));
    try testing.expectEqual(null, try fixture.check(.design, source, .{}));
    const no_model = "{\"task\":\"t\",\"query_skip\":\"k\"}";
    try testing.expectEqual(null, try fixture.check(
        .design,
        no_model,
        .{ .allowed_models = models },
    ));
}

test "subagent input_check: explicit repo paths skip query requirement and label is accepted" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_ok(
        .code,
        "{\"task\":\"Update server/src/prompts/system.zig\",\"accept\":[\"zig build check\"]}",
    );
    try fixture.expect_ok(
        .code,
        "{\"task\":\"Fix ui/app/view.zig\",\"accept\":[\"zig build check\"],\"label\":\"ui-fix\"}",
    );
    try fixture.expect_ok(
        .investigate,
        "{\"task\":\"Inspect build.zig and README.md\",\"label\":\"scout\"}",
    );
    try fixture.expect_refusal(
        .code,
        "{\"task\":\"Fix read/write handling\",\"accept\":[\"zig build check\"]}",
        .no_query,
        "query",
    );
}

test "subagent input_check: handoff, base_branch, and from are accepted without no_query" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.expect_ok(
        .code,
        "{\"task\":\"Continue stage\",\"accept\":[\"zig build check\"]," ++
            "\"handoff\":\"prior summary\",\"base_branch\":\"feat/x\",\"effort\":\"high\"}",
    );
    try fixture.expect_ok(
        .code,
        "{\"task\":\"Continue stage\",\"accept\":[\"zig build check\"]," ++
            "\"from\":\"yw_prev0000000001\"}",
    );
}
