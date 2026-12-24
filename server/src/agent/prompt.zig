//! The system text and the prefix pin.
//!
//! The system text goes out in two parts. The head is fixed text, the same in every session of a
//! role: the cache breakpoint goes after it. The tail holds the per-session parts (the working
//! folder, the date, the instruction files); dynamic text never goes into the head.
//!
//! The prefix pin keeps the bytes of the first request's head, tail and tool schemas, so later
//! requests send the same prefix and the provider's cache keeps it. The pin adopts a fresh
//! prefix only when the tools, a user part, the codemode preference or the model change, after a
//! fold or a rewind, when the cache went cold, or when there is no pin. A change of code text
//! alone (a tool description, the head text, the date line) keeps the pin. Text after the pin (the
//! policy
//! block, context plugin text, notices) never enters the cached head.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const codec = @import("../wire/codec.zig");
const description = @import("../codemode/description.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const cache_watch = @import("cache_watch.zig");
const prompts = @import("../prompts/system.zig");
const prompt_texts = @import("../prompts/texts.zig");

const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const PROMPT_HEAD = prompts.PROMPT_HEAD;
pub const PROMPT_HEAD_READ = prompts.PROMPT_HEAD_READ;
pub const PROMPT_MAIN = prompts.PROMPT_MAIN;
pub const PROMPT_ORCHESTRATOR = prompts.PROMPT_ORCHESTRATOR;
pub const PROMPT_ORACLE = prompts.PROMPT_ORACLE;
pub const PROMPT_SUBAGENT = prompts.PROMPT_SUBAGENT;
pub const PROMPT_REVIEWER = prompts.PROMPT_REVIEWER;
pub const PROMPT_EVAL = prompts.PROMPT_EVAL;
pub const PROMPT_SUMMARIZE = prompts.PROMPT_SUMMARIZE;
pub const PROMPT_GUIDE = prompts.PROMPT_GUIDE;
pub const OUTCOME_TPL = prompts.OUTCOME_TPL;

/// The agent a head is written for.
pub const Role = enum {
    main,
    orchestrator,
    subagent,
    reviewer,
    eval,
    summarize,
    oracle,

    /// The codemode description's form: a reviewer's tools are a subagent's.
    pub fn form(role: Role) description.Form {
        return switch (role) {
            .main => .main,
            .orchestrator => .orchestrator,
            .subagent, .reviewer, .eval, .summarize => .subagent,
            .oracle => .oracle,
        };
    }
    /// Whether this role can edit or write files.
    pub fn can_edit(role: Role) bool {
        return switch (role) {
            .main, .orchestrator, .subagent => true,
            .reviewer, .eval, .summarize, .oracle => false,
        };
    }
    /// Whether this role starts subagents and workflows.
    pub fn can_delegate(role: Role) bool {
        return switch (role) {
            .main, .orchestrator => true,
            .subagent, .reviewer, .eval, .summarize, .oracle => false,
        };
    }
};

/// The outcome line of a head: the guide's, the template's when the guide is off, or none.
const OutcomeLine = enum { none, tpl, guide };

fn role_text(role: Role) []const u8 {
    return prompt_texts.get(.system, switch (role) {
        .main => .role_main,
        .orchestrator => .role_orchestrator,
        .subagent => .role_subagent,
        .reviewer => .role_reviewer,
        .eval => .role_eval,
        .summarize => .role_summarize,
        .oracle => .role_oracle,
    });
}

/// The fixed head of `role` with the outcome pieces in force: the common head for the role's
/// capabilities, the outcome line, the role text and the guide line. Read-only roles get no edit
/// text.
pub fn head_of(
    arena: std.mem.Allocator,
    role: Role,
    pieces: outcome_pieces.Pieces,
) std.mem.Allocator.Error![]const u8 {
    const line: OutcomeLine = if (pieces.contains(.guide))
        .guide
    else if (pieces.contains(.tpl))
        .tpl
    else
        .none;
    return std.mem.concat(arena, u8, &.{
        prompt_texts.get(.system, if (role.can_edit()) .head_edit else .head_read),
        if (line == .tpl) "\n" else "",
        if (line == .tpl) prompt_texts.get(.system, .outcome) else "",
        role_text(role),
        if (line == .guide and role.can_edit()) prompt_texts.get(.system, .guide) else "",
    });
}

/// Whether `head` is the head of a role that cannot edit.
pub fn reads_only(head: []const u8) bool {
    const read = prompt_texts.get(.system, .head_read);
    const edit = prompt_texts.get(.system, .head_edit);
    if (!std.mem.startsWith(u8, head, read)) return false;
    // One text can start with the other after an override: the longer match is the head.
    return read.len > edit.len or !std.mem.startsWith(u8, head, edit);
}

/// Only a PowerShell session adds a shell note to the system prompt.
pub fn shell_head(
    arena: std.mem.Allocator,
    role: Role,
    pieces: outcome_pieces.Pieces,
    version: ?@import("../harness/procs.zig").PowerShellVersion,
) std.mem.Allocator.Error![]const u8 {
    const base = try head_of(arena, role, pieces);
    const powershell = version orelse return base;
    // pi 1.6.0 dist/core/tools/powershell.js:12-14 supplies the prompt snippet.
    const note = try prompt_texts.render_alloc(arena, prompt_texts.get(.system, .powershell), &.{
        .{ .name = "version", .text = powershell.label() },
    });
    return std.mem.concat(arena, u8, &.{ base, note });
}

/// The embedded head of the main role with the default outcome pieces: fixed text only.
pub const HEAD_MAIN = PROMPT_HEAD ++ PROMPT_MAIN ++ PROMPT_GUIDE;

/// The most instruction files in the tail.
pub const INSTRUCTIONS_MAX: u32 = 32;
/// The most bytes of one instruction file's text.
pub const INSTRUCTION_BYTES_MAX: u32 = 256 * 1024;

pub const Instruction = struct {
    path: []const u8,
    text: []const u8,
};

/// The per-session parts of the system text.
pub const Parts = struct {
    cwd: []const u8,
    project_root: []const u8 = "",
    /// Subagent's own writable run output folder (`<project>/.ymir/local/runs/<id>/out`); "": none.
    run_dir: []const u8 = "",
    /// YYYY-MM-DD.
    date: []const u8,
    /// Optional active provider/model identifier; empty omits the Model line.
    model: []const u8 = "",
    instructions: []const Instruction = &.{},
    skills: []const u8 = "",
    /// The project's syntax capabilities (`census.format_capabilities`); "": no Syntax line.
    /// Not a user part: the line changes with the pin only (a new session, a fold, a rewind).
    syntax_capabilities: []const u8 = "",
};

/// The tail text: the working folder, the date and each instruction file once.
pub fn write_tail(w: *Writer, parts: Parts) Writer.Error!void {
    assert(parts.instructions.len <= INSTRUCTIONS_MAX);
    try w.print("\n\nWorking directory: {s}", .{parts.cwd});
    if (parts.project_root.len > 0 and !std.mem.eql(u8, parts.cwd, parts.project_root)) {
        try w.print("\nProject root: {s} (relative paths start at the working directory)", .{
            parts.project_root,
        });
    }
    if (parts.run_dir.len > 0) {
        try w.print("\nRun output folder: {s}", .{parts.run_dir});
    }
    try w.print("\nDate: {s}", .{parts.date});
    try prompts.write_active_model(w, parts.model);
    try w.writeByte('\n');
    for (parts.instructions, 0..) |instruction, index| {
        var seen = false;
        for (parts.instructions[0..index]) |earlier|
            seen = seen or std.mem.eql(u8, earlier.text, instruction.text);
        if (seen) continue;
        try w.print(
            "\n<project_instructions path=\"{s}\">\n{s}\n</project_instructions>\n",
            .{ instruction.path, instruction.text },
        );
    }
    try w.writeAll(parts.skills);
    // Last: a census that ends late or a new grammar changes no byte before it, so the
    // instructions and the skills stay in the cache that sessions share.
    if (parts.syntax_capabilities.len > 0) {
        try w.print("\nSyntax: {s}\n", .{parts.syntax_capabilities});
    }
}

/// SHA-256 over the user parts (the working folder and the instruction files), each framed by
/// its length so parts cannot run together. The date is code text, not a user part.
pub fn user_digest(parts: Parts) [Sha256.digest_length]u8 {
    var hash: Sha256 = .init(.{});
    frame(&hash, parts.cwd);
    if (parts.project_root.len > 0 and !std.mem.eql(u8, parts.cwd, parts.project_root))
        frame(&hash, parts.project_root);
    for (parts.instructions) |instruction| {
        frame(&hash, instruction.path);
        frame(&hash, instruction.text);
    }
    if (parts.skills.len > 0) frame(&hash, parts.skills);
    var out: [Sha256.digest_length]u8 = undefined;
    hash.final(&out);
    return out;
}

fn frame(hash: *Sha256, text: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, text.len, .little);
    hash.update(&length);
    hash.update(text);
}

/// The bytes of an instruction block without its path and text (`write_tail`).
const INSTRUCTION_FRAME_BYTES =
    "\n<project_instructions path=\"\">\n\n</project_instructions>\n".len;

/// The user parts of the tail, each with its own digest: the pin names the part that changed.
pub const UserPart = enum { cwd, instructions, skills };
pub const PartDigests = std.enums.EnumArray(UserPart, u64);

/// A digest and a size in bytes per user part, over the text the tail writes for it.
pub const UserParts = struct {
    digest: PartDigests = .initFill(0),
    size: std.enums.EnumArray(UserPart, u64) = .initFill(0),

    fn add(user_parts: *UserParts, part: UserPart, text: []const u8) void {
        const digest = user_parts.digest.getPtr(part);
        digest.* = cache_watch.field(digest.*, text);
        user_parts.size.getPtr(part).* += text.len;
    }
};

/// The digests of `parts` as the tail writes them: the working folder with its project root,
/// each instruction file once with the notice of an untrusted tree, and the skills list.
pub fn user_parts_of(parts: Parts) UserParts {
    assert(parts.instructions.len <= INSTRUCTIONS_MAX);
    var out: UserParts = .{};
    var cwd_buffer: [2 * std.Io.Dir.max_path_bytes + 96]u8 = undefined;
    const cwd = if (parts.project_root.len > 0 and !std.mem.eql(u8, parts.cwd, parts.project_root))
        std.mem.print(
            &cwd_buffer,
            "{s}\nProject root: {s} (relative paths start at the working directory)",
            .{ parts.cwd, parts.project_root },
        ) catch parts.cwd
    else
        parts.cwd;
    out.add(.cwd, cwd);
    for (parts.instructions, 0..) |instruction, index| {
        var seen = false;
        for (parts.instructions[0..index]) |earlier|
            seen = seen or std.mem.eql(u8, earlier.text, instruction.text);
        if (seen) continue;
        out.add(.instructions, instruction.path);
        out.add(.instructions, instruction.text);
        out.size.getPtr(.instructions).* += INSTRUCTION_FRAME_BYTES;
    }
    out.add(.skills, parts.skills);
    return out;
}

/// Why the request adopts a fresh prefix.
pub const Why = cache_watch.Adoption;

/// What rewrote the history since the last request: a fold goes before a rewind.
pub const Rewrite = enum { none, fold, rewind };

/// The share of the cache life after which the cache counts as cold, in tenths.
pub const COLD_TENTHS: i64 = 9;
/// The cache life that the pin assumes when the provider does not say (Anthropic's 5 minutes).
pub const CACHE_LIFE_MS: i64 = 5 * 60 * 1000;
/// The most tools a pin holds.
pub const PIN_TOOLS_MAX: u32 = 256;
/// The most bytes of a pin record.
pub const PIN_BYTES_MAX: u32 = 4 * 1024 * 1024;
pub const PIN_VERSION: i64 = 2;

pub const PinTool = struct {
    name: []const u8,
    description: []const u8,
    schema: []const u8,
};

/// The stored record of a pin: kv `prefix_pin:<session id>`.
pub const Record = struct {
    v: i64,
    model: []const u8,
    /// The thinking level sent; "": adaptive.
    thinking: []const u8 = "",
    /// The user digest in hex.
    user: []const u8,
    /// The codemode preference the descriptions were built with.
    preferred: bool = false,
    /// The system text after the head (the tail).
    system: []const u8,
    head: []const u8,
    /// The digest of each user part in hex, in `UserPart` order; empty: not known.
    parts: []const []const u8 = &.{},
    policy: []const u8 = "",
    tooling: []const u8 = "",
    tools: []const PinTool,

    pub const omit_empty = .{ "thinking", "parts", "policy", "tooling" };
};

/// The prefix of one request as assembly builds it.
pub const Prefix = struct {
    model: []const u8,
    /// The thinking level sent; "": adaptive.
    thinking: []const u8 = "",
    user: [Sha256.digest_length]u8,
    parts: UserParts = .{},
    head: []const u8,
    tail: []const u8,
    tools: []const types.ToolSchema,
    /// The codemode preference the descriptions were built with (`preferred_of`).
    preferred: bool = false,
    /// Policy and tooling tail blocks pinned at adoption time so resume keeps `system.tail` stable.
    policy: []const u8 = "",
    tooling: []const u8 = "",
};

/// The codemode preference the tool descriptions were built with: the codemode description starts
/// with its intro. False without a codemode tool.
pub fn preferred_of(tools: []const types.ToolSchema) bool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, "codemode"))
            return std.mem.startsWith(u8, tool.description, prompt_texts.get(.codemode, .intro));
    }
    return false;
}

/// A pin: its own copy of the prefix bytes.
pub const Pin = struct {
    arena: std.heap.ArenaAllocator,
    model: []const u8 = "",
    thinking: []const u8 = "",
    user: [Sha256.digest_length]u8 = undefined,
    /// The digest of each user part; null: a record without them.
    parts: ?PartDigests = null,
    head: []const u8 = "",
    tail: []const u8 = "",
    tools: []types.ToolSchema = &.{},
    preferred: bool = false,
    policy: []const u8 = "",
    tooling: []const u8 = "",

    pub fn deinit(pin: *Pin) void {
        pin.arena.deinit();
        pin.* = undefined;
    }

    /// A pin with a copy of `prefix`.
    pub fn of(gpa: std.mem.Allocator, prefix: Prefix) error{OutOfMemory}!Pin {
        assert(prefix.tools.len <= PIN_TOOLS_MAX);
        var pin: Pin = .{ .arena = .init(gpa) };
        errdefer pin.arena.deinit();
        const arena = pin.arena.allocator();
        pin.model = try arena.dupe(u8, prefix.model);
        pin.thinking = try arena.dupe(u8, prefix.thinking);
        pin.user = prefix.user;
        pin.parts = prefix.parts.digest;
        pin.preferred = prefix.preferred;
        pin.head = try arena.dupe(u8, prefix.head);
        pin.tail = try arena.dupe(u8, prefix.tail);
        pin.policy = try arena.dupe(u8, prefix.policy);
        pin.tooling = try arena.dupe(u8, prefix.tooling);
        pin.tools = try arena.alloc(types.ToolSchema, prefix.tools.len);
        for (prefix.tools, pin.tools) |tool, *out| out.* = .{
            .name = try arena.dupe(u8, tool.name),
            .description = try arena.dupe(u8, tool.description),
            .schema = try arena.dupe(u8, tool.schema),
            .strict = tool.strict,
            .route_name = try arena.dupe(u8, tool.route_name),
        };
        return pin;
    }

    pub fn write_record(pin: *const Pin, w: *Writer) codec.EncodeError!void {
        var tools_buffer: [PIN_TOOLS_MAX]PinTool = undefined;
        for (pin.tools, 0..) |tool, index| tools_buffer[index] = .{
            .name = tool.name,
            .description = tool.description,
            .schema = tool.schema,
        };
        var hex = std.fmt.bytesToHex(pin.user, .lower);
        var part_hex: [PARTS][16]u8 = undefined;
        var part_texts: [PARTS][]const u8 = undefined;
        if (pin.parts) |digests| {
            for (std.enums.values(UserPart), 0..) |part, index| {
                _ = std.mem.print(&part_hex[index], "{x:0>16}", .{digests.get(part)}) catch
                    unreachable;
                part_texts[index] = &part_hex[index];
            }
        }
        try codec.encode(w, Record{
            .v = PIN_VERSION,
            .model = pin.model,
            .thinking = pin.thinking,
            .user = &hex,
            .preferred = pin.preferred,
            .system = pin.tail,
            .head = pin.head,
            .parts = if (pin.parts != null) &part_texts else &.{},
            .policy = pin.policy,
            .tooling = pin.tooling,
            .tools = tools_buffer[0..pin.tools.len],
        });
    }

    /// The pin of a stored record; null: a missing, old or bad record (no pin).
    pub fn of_record(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?Pin {
        if (text.len > PIN_BYTES_MAX) return null;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const record = codec.decode(
            Record,
            scratch.allocator(),
            text,
            null,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError,
            error.TooDeep,
            error.MissingMember,
            error.WrongKind,
            error.UnknownName,
            error.OutOfRange,
            error.TrailingData,
            => return null,
        };
        if (record.v != PIN_VERSION or record.user.len != 2 * Sha256.digest_length) return null;
        if (record.tools.len > PIN_TOOLS_MAX) return null;
        var user: [Sha256.digest_length]u8 = undefined;
        _ = std.fmt.hexToBytes(&user, record.user) catch |err| switch (err) {
            error.InvalidCharacter, error.InvalidLength, error.NoSpaceLeft => return null,
        };
        var tools_buffer: [PIN_TOOLS_MAX]types.ToolSchema = undefined;
        for (record.tools, 0..) |tool, index| tools_buffer[index] = .{
            .name = tool.name,
            .description = tool.description,
            .schema = tool.schema,
        };
        var pin = try Pin.of(gpa, .{
            .model = record.model,
            .thinking = record.thinking,
            .user = user,
            .head = record.head,
            .tail = record.system,
            .tools = tools_buffer[0..record.tools.len],
            .preferred = record.preferred,
            .policy = record.policy,
            .tooling = record.tooling,
        });
        pin.parts = parts_of_record(record.parts);
        return pin;
    }
};

const PARTS = std.enums.values(UserPart).len;

/// The part digests of a record; null: none, or one that does not read.
fn parts_of_record(texts: []const []const u8) ?PartDigests {
    if (texts.len != PARTS) return null;
    var digests: PartDigests = .initFill(0);
    for (std.enums.values(UserPart), texts) |part, text| {
        const digest = std.fmt.parseUnsigned(u64, text, 16) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return null,
        };
        digests.set(part, digest);
    }
    return digests;
}

pub const Facts = struct {
    /// What changed the history since the last request.
    rewrite: Rewrite = .none,
    /// The summary of the last fold in bytes: the size a fold cause names.
    fold_bytes: u64 = 0,
    /// The last use of the cache is older than 9/10 of its life (`cache_watch.pin_cold`).
    cold: bool = false,
    /// Mid-conversation inline tool deltas are active; keep top-level `tools` frozen.
    inline_tools: bool = false,
};

/// Null: keep sending the pin. Else why the fresh prefix is adopted.
pub fn decide(pin: ?*const Pin, fresh: Prefix, facts: Facts) ?Why {
    const held = pin orelse return .new;
    if (!facts.inline_tools and !same_tools(held.tools, fresh.tools)) return .tools;
    if (!std.mem.eql(u8, &held.user, &fresh.user) or held.preferred != fresh.preferred)
        return .user;
    if (!std.mem.eql(u8, held.model, fresh.model)) return .model;
    if (!std.mem.eql(u8, held.thinking, fresh.thinking)) return .model;
    if (facts.rewrite != .none) return .rewrite;
    if (facts.cold) return .cold;
    return null;
}

/// What an adoption for `why` changed: the catalog's size, the fold's summary size, or for a
/// user part the preference, else the first part whose digest differs, with its size.
pub fn adoption_cause(pin: ?*const Pin, why: Why, fresh: Prefix, facts: Facts) cache_watch.Why {
    return switch (why) {
        .new => .{ .cause = .new },
        .tools => .{ .cause = .tools, .bytes = cache_watch.catalog_bytes(fresh.tools) },
        .model => .{ .cause = .model },
        .cold => .{ .cause = .cold },
        .rewrite => switch (facts.rewrite) {
            .fold => .{ .cause = .fold, .bytes = facts.fold_bytes },
            .rewind, .none => .{ .cause = .rewind },
        },
        .user => user: {
            const held = pin orelse break :user .{ .cause = .user };
            if (held.preferred != fresh.preferred) break :user .{ .cause = .preference };
            const digests = held.parts orelse break :user .{ .cause = .user };
            for (std.enums.values(UserPart)) |part| {
                if (digests.get(part) == fresh.parts.digest.get(part)) continue;
                const cause: cache_watch.Cause = switch (part) {
                    .cwd => .cwd,
                    .instructions => .instructions,
                    .skills => .skills,
                };
                break :user .{ .cause = cause, .bytes = fresh.parts.size.get(part) };
            }
            break :user .{ .cause = .user };
        },
    };
}

/// The same tool names and schemas, in any order; descriptions are code text.
pub fn same_tools(pinned: []const types.ToolSchema, fresh: []const types.ToolSchema) bool {
    assert(pinned.len <= PIN_TOOLS_MAX);
    if (pinned.len != fresh.len) return false;
    for (fresh) |tool| {
        const held = for (pinned) |candidate| {
            if (std.mem.eql(u8, candidate.name, tool.name)) break candidate;
        } else return false;
        if (!std.mem.eql(u8, held.schema, tool.schema)) return false;
        // Restored pins lack local routes. Adopt only after reading the live catalog.
        if (!std.mem.eql(u8, held.route_name, tool.route_name)) return false;
    }
    return true;
}

const testing = std.testing;

test "agent prompt: tail parts, user digest and the head holds no session text" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const instructions = [_]Instruction{
        .{ .path = "/h/AGENTS.md", .text = "rule" },
        .{ .path = "/p/CLAUDE.md", .text = "rule" },
    };
    const parts: Parts = .{ .cwd = "/p", .date = "2026-11-21", .instructions = &instructions };
    try write_tail(&out.writer, parts);
    try testing.expectEqualStrings(
        "\n\nWorking directory: /p\nDate: 2026-11-21\n\n<project_instructions " ++
            "path=\"/h/AGENTS.md\">" ++
            "\nrule\n</project_instructions>\n",
        out.written(),
    );
    try testing.expect(std.mem.find(u8, HEAD_MAIN, "Working directory") == null);
    try testing.expect(std.mem.find(u8, HEAD_MAIN, "<language_style>") == null);
    var next = parts;
    next.date = "2026-11-22";
    try testing.expectEqual(user_digest(parts), user_digest(next));
    next.cwd = "/q";
    try testing.expect(!std.mem.eql(u8, &user_digest(parts), &user_digest(next)));
}

test "codemode_api_descriptions: the description and the head teach plain calls" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // The form without the outcome pieces holds the whole call-order clause.
    const plain = try description.build(arena, .{ .form = .main, .outcome = .empty });
    try testing.expect(std.mem.find(
        u8,
        plain,
        "Lua 5.4 over bare Ymir globals (no require/os.execute/io.popen)",
    ) != null);
    try testing.expect(std.mem.find(u8, PROMPT_HEAD, "MUST: use codemode built-ins") != null);
}

test "agent prompt: outcome pieces toggle template and guide lines" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectEqualStrings(HEAD_MAIN, try head_of(arena, .main, outcome_pieces.DEFAULT));

    const none = try head_of(arena, .subagent, .empty);
    try testing.expect(std.mem.find(u8, none, OUTCOME_TPL) == null);
    try testing.expect(std.mem.find(u8, none, PROMPT_GUIDE) == null);

    const tpl_only = try head_of(arena, .subagent, .initOne(.tpl));
    const tpl_pos = std.mem.find(u8, tpl_only, OUTCOME_TPL) orelse
        return error.TestExpectedSubstring;
    const subagent_pos = std.mem.find(u8, tpl_only, PROMPT_SUBAGENT) orelse
        return error.TestExpectedSubstring;
    try testing.expect(tpl_pos < subagent_pos);
    try testing.expect(std.mem.find(u8, tpl_only, PROMPT_GUIDE) == null);

    const oracle_guide = try head_of(arena, .oracle, .initOne(.guide));
    try testing.expect(std.mem.find(u8, oracle_guide, PROMPT_ORACLE) != null);
    try testing.expect(std.mem.find(u8, oracle_guide, PROMPT_GUIDE) == null);
    try testing.expect(std.mem.find(u8, oracle_guide, OUTCOME_TPL) == null);

    const guide_only = try head_of(arena, .subagent, .initOne(.guide));
    const sub_pos = std.mem.find(u8, guide_only, PROMPT_SUBAGENT) orelse
        return error.TestExpectedSubstring;
    const guide_pos = std.mem.find(u8, guide_only, PROMPT_GUIDE) orelse
        return error.TestExpectedSubstring;
    try testing.expect(sub_pos < guide_pos);
    try testing.expect(std.mem.find(u8, guide_only, OUTCOME_TPL) == null);

    const both = try head_of(arena, .subagent, .init(.{ .tpl = true, .guide = true }));
    try testing.expectEqualStrings(guide_only, both);
    try testing.expect(std.mem.find(u8, both, OUTCOME_TPL) == null);
    try testing.expect(std.mem.find(u8, both, PROMPT_GUIDE) != null);
}

test "agent prompt: read-only heads carry no edit, claim or delegation text" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const ro_roles = [_]Role{ .reviewer, .eval, .oracle, .summarize };
    const forbidden = [_][]const u8{
        "claim{}",
        "seen=true",
        "Delegate work",
        "Done when:",
        "edit{paths=r.qid}",
    };
    for (ro_roles) |role| {
        const head = try head_of(arena, role, .initOne(.guide));
        for (forbidden) |needle| {
            try testing.expect(std.mem.find(u8, head, needle) == null);
        }
    }
    const sub = try head_of(arena, .subagent, .initOne(.guide));
    try testing.expect(std.mem.find(u8, sub, "seen=true") != null);
    try testing.expect(std.mem.find(u8, sub, "Done when:") != null);
    try testing.expect(std.mem.find(u8, sub, "Delegate work") == null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_MAIN,
        "Delegate via declarative workflows",
    ) != null);
    try testing.expect(std.mem.find(u8, HEAD_MAIN, "do not duplicate child work") != null);
    try testing.expect(std.mem.find(
        u8,
        HEAD_MAIN,
        "review delegated code diffs before merging",
    ) != null);
}

test "agent prompt: the pin keeps code text changes and adopts the six causes" {
    const tools = [_]types.ToolSchema{.{ .name = "bash", .description = "Run.", .schema = "{}" }};
    const parts: Parts = .{ .cwd = "/p", .date = "2026-11-21" };
    const fresh: Prefix = .{
        .model = "m",
        .user = user_digest(parts),
        .parts = user_parts_of(parts),
        .head = "H",
        .tail = "T",
        .tools = &tools,
    };
    try testing.expectEqual(Why.new, decide(null, fresh, .{}).?);
    var pin = try Pin.of(testing.allocator, fresh);
    defer pin.deinit();
    var changed = fresh;
    changed.head = "H2";
    changed.tail = "T2";
    const described = [_]types.ToolSchema{
        .{ .name = "bash", .description = "Run a command.", .schema = "{}" },
    };
    changed.tools = &described;
    try testing.expect(decide(&pin, changed, .{}) == null);
    // The same tools in another order keep the pin.
    const two = [_]types.ToolSchema{
        .{ .name = "bash", .description = "Run.", .schema = "{}" },
        .{ .name = "read", .description = "Read.", .schema = "{}" },
    };
    const swapped = [_]types.ToolSchema{ two[1], two[0] };
    var both = fresh;
    both.tools = &two;
    var pin_two = try Pin.of(testing.allocator, both);
    defer pin_two.deinit();
    both.tools = &swapped;
    try testing.expect(decide(&pin_two, both, .{}) == null);
    const schema = [_]types.ToolSchema{
        .{ .name = "bash", .description = "Run.", .schema = "{\"a\":1}" },
    };
    changed.tools = &schema;
    try testing.expectEqual(Why.tools, decide(&pin, changed, .{}).?);
    try testing.expectEqual(
        cache_watch.Why{ .cause = .tools, .bytes = 4 + 4 + 7 },
        adoption_cause(&pin, .tools, changed, .{}),
    );
    changed = fresh;
    changed.user = user_digest(.{ .cwd = "/q", .date = "" });
    changed.parts = user_parts_of(.{ .cwd = "/q", .date = "" });
    try testing.expectEqual(Why.user, decide(&pin, changed, .{}).?);
    // The changed part is named with the size of its text.
    try testing.expectEqual(
        cache_watch.Why{ .cause = .cwd, .bytes = 2 },
        adoption_cause(&pin, .user, changed, .{}),
    );
    // A pin without part digests names no part.
    var no_parts = try Pin.of(testing.allocator, fresh);
    defer no_parts.deinit();
    no_parts.parts = null;
    try testing.expectEqual(
        cache_watch.Why{ .cause = .user },
        adoption_cause(&no_parts, .user, changed, .{}),
    );
    // A preference change adopts as a user part does.
    changed = fresh;
    changed.preferred = true;
    try testing.expectEqual(Why.user, decide(&pin, changed, .{}).?);
    try testing.expectEqual(
        cache_watch.Why{ .cause = .preference },
        adoption_cause(&pin, .user, changed, .{}),
    );
    changed = fresh;
    changed.model = "n";
    try testing.expectEqual(Why.model, decide(&pin, changed, .{}).?);
    // A thinking change adopts as a model change does.
    changed = fresh;
    changed.thinking = "high";
    try testing.expectEqual(Why.model, decide(&pin, changed, .{}).?);
    try testing.expectEqual(Why.rewrite, decide(&pin, fresh, .{ .rewrite = .rewind }).?);
    const folded: Facts = .{ .rewrite = .fold, .fold_bytes = 321 };
    try testing.expectEqual(
        cache_watch.Why{ .cause = .fold, .bytes = 321 },
        adoption_cause(&pin, .rewrite, fresh, folded),
    );
    try testing.expectEqual(
        cache_watch.Why{ .cause = .rewind },
        adoption_cause(&pin, .rewrite, fresh, .{ .rewrite = .rewind }),
    );
    try testing.expectEqual(Why.cold, decide(&pin, fresh, .{ .cold = true }).?);
    const new_cause = adoption_cause(null, .new, fresh, .{});
    try testing.expectEqual(cache_watch.Why{ .cause = .new }, new_cause);

    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try pin.write_record(&out.writer);
    try testing.expect(
        std.mem.startsWith(u8, out.written(), "{\"v\":2,\"model\":\"m\",\"user\":\""),
    );
    var loaded = (try Pin.of_record(testing.allocator, out.written())).?;
    defer loaded.deinit();
    try testing.expectEqualStrings("H", loaded.head);
    try testing.expectEqualStrings("T", loaded.tail);
    try testing.expectEqualStrings("bash", loaded.tools[0].name);
    try testing.expect(decide(&loaded, fresh, .{}) == null);
    // The part digests come back: a changed part is named with the size of its text.
    try testing.expectEqual(pin.parts.?, loaded.parts.?);
    changed = fresh;
    const instruction = [_]Instruction{.{ .path = "/p/AGENTS.md", .text = "Be brief." }};
    const with_rules: Parts = .{ .cwd = "/p", .date = "", .instructions = &instruction };
    changed.parts = user_parts_of(with_rules);
    var tail: Writer.Allocating = .init(testing.allocator);
    defer tail.deinit();
    try write_tail(&tail.writer, with_rules);
    var bare: Writer.Allocating = .init(testing.allocator);
    defer bare.deinit();
    try write_tail(&bare.writer, .{ .cwd = "/p", .date = "" });
    try testing.expectEqual(
        cache_watch.Why{ .cause = .instructions, .bytes = tail.written().len - bare.written().len },
        adoption_cause(&loaded, .user, changed, .{}),
    );
    changed.parts = user_parts_of(.{ .cwd = "/p", .date = "", .skills = "S" });
    try testing.expectEqual(
        cache_watch.Why{ .cause = .skills, .bytes = 1 },
        adoption_cause(&loaded, .user, changed, .{}),
    );
    var preferred_pin = try Pin.of(testing.allocator, changed_preferred: {
        var p = fresh;
        p.preferred = true;
        break :changed_preferred p;
    });
    defer preferred_pin.deinit();
    out.clearRetainingCapacity();
    try preferred_pin.write_record(&out.writer);
    var preferred_loaded = (try Pin.of_record(testing.allocator, out.written())).?;
    defer preferred_loaded.deinit();
    try testing.expect(preferred_loaded.preferred);
    try testing.expect(try Pin.of_record(testing.allocator, "{\"v\":1}") == null);
    try testing.expect(try Pin.of_record(testing.allocator, "not json") == null);
}

test "agent prompt: the preference is read from the head of the codemode description" {
    const on = [_]types.ToolSchema{
        .{ .name = "bash", .description = description.INTRO, .schema = "{}" },
        .{ .name = "codemode", .description = description.INTRO ++ "\nHarness", .schema = "{}" },
    };
    const off = [_]types.ToolSchema{.{ .name = "codemode", .description = "Harness: " ++
        description.INTRO, .schema = "{}" }};
    try testing.expect(preferred_of(&on));
    try testing.expect(!preferred_of(&off));
    try testing.expect(!preferred_of(on[0..1]));
}

// no reference test: git grep -in powershell a0301b53d -- src
test "PowerShell preference: the rendered codemode head keeps the preference" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const rendered = try description.build(arena, .{ .form = .main, .powershell = true });
    try testing.expect(preferred_of(&.{.{
        .name = "codemode",
        .description = rendered,
        .schema = "{}",
    }}));
}

// reference: src/agent_core/guide_test.odin:450
test "agent prompt: the guide line only under its piece; without it the same prompt" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const off = try head_of(arena, .main, .empty);
    try testing.expect(std.mem.find(u8, off, PROMPT_GUIDE) == null);
    const on = try head_of(arena, .main, .initOne(.guide));
    try testing.expectEqual(1, std.mem.count(u8, on, PROMPT_GUIDE));
    const rest = try std.mem.replaceOwned(u8, testing.allocator, on, PROMPT_GUIDE, "");
    defer testing.allocator.free(rest);
    // The piece off: the same prompt without its line.
    try testing.expectEqualStrings(off, rest);
}

test "agent prompt: tail includes Run output folder only when set" {
    var out_with: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out_with.deinit();
    try write_tail(&out_with.writer, .{
        .cwd = "/p/.ymir/local/worktrees/yw_1",
        .project_root = "/p",
        .run_dir = "/p/.ymir/local/runs/yw_1/out",
        .date = "2026-12-06",
    });
    try testing.expectEqualStrings(
        "\n\nWorking directory: /p/.ymir/local/worktrees/yw_1" ++
            "\nProject root: /p (relative paths start at the working directory)" ++
            "\nRun output folder: /p/.ymir/local/runs/yw_1/out" ++
            "\nDate: 2026-12-06\n",
        out_with.written(),
    );
    var out_without: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out_without.deinit();
    try write_tail(&out_without.writer, .{
        .cwd = "/p",
        .date = "2026-12-06",
    });
    try testing.expect(std.mem.find(u8, out_without.written(), "Run output folder:") == null);
}

test "orch-verbs eval: the eval head holds the eval role text" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const role = std.meta.stringToEnum(Role, "eval") orelse return error.TestExpectedEqual;
    try testing.expectEqual(description.Form.subagent, role.form());
    try testing.expect(std.mem.startsWith(u8, PROMPT_EVAL, "\n\nRole: eval."));
    const head = try head_of(arena, role, .empty);
    try testing.expect(std.mem.endsWith(u8, head, PROMPT_EVAL));
    try testing.expect(std.mem.startsWith(u8, head, PROMPT_HEAD_READ));
}

test "orch-verbs summarize: the summarizer head holds the summarizer role text" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const role: Role = .summarize;
    try testing.expectEqual(description.Form.subagent, role.form());
    try testing.expect(std.mem.startsWith(u8, PROMPT_SUMMARIZE, "\n\nRole: summarizer."));
    const head = try head_of(arena, role, .empty);
    try testing.expect(std.mem.endsWith(u8, head, PROMPT_SUMMARIZE));
}

test "agent prompt: subagent role head has canonical role line and done guidance" {
    try testing.expect(std.mem.startsWith(u8, PROMPT_SUBAGENT, "\n\nRole: subagent."));
    try testing.expect(std.mem.find(u8, PROMPT_SUBAGENT, "checks=\"from_run\"") == null);
    try testing.expect(std.mem.find(u8, PROMPT_SUBAGENT, "End with done{status=") != null);
    const fills = "host fills checks, git, not_checked";
    try testing.expect(std.mem.find(u8, PROMPT_SUBAGENT, fills) != null);
}

test "agent prompt: tail includes Model line only when Parts.model is provided" {
    var with_model: std.Io.Writer.Allocating = .init(testing.allocator);
    defer with_model.deinit();
    try write_tail(&with_model.writer, .{
        .cwd = "/p",
        .date = "2026-12-13",
        .model = "anthropic/claude-sonnet-4-5",
    });
    try testing.expectEqualStrings(
        "\n\nWorking directory: /p\nDate: 2026-12-13\nModel: anthropic/claude-sonnet-4-5\n",
        with_model.written(),
    );

    var without_model: std.Io.Writer.Allocating = .init(testing.allocator);
    defer without_model.deinit();
    try write_tail(&without_model.writer, .{
        .cwd = "/p",
        .date = "2026-12-13",
    });
    try testing.expectEqualStrings(
        "\n\nWorking directory: /p\nDate: 2026-12-13\n",
        without_model.written(),
    );
}

test "agent prompt: the head omits language_style and keeps the MUST and ONLY run{} rules" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for (std.meta.tags(Role)) |role| {
        const head = try head_of(arena, role, outcome_pieces.DEFAULT);
        try testing.expect(std.mem.find(u8, head, "<language_style>") == null);
        try testing.expect(std.mem.find(u8, head, "MUST: use codemode built-ins") != null);
        try testing.expect(std.mem.find(
            u8,
            head,
            "run{} is ONLY for builds, tests, and project scripts",
        ) != null);
        try testing.expect(std.mem.find(u8, head, "Lua 5.4 for data transforms") != null);
        try testing.expect(std.mem.find(u8, head, "Lua 5.4 for loops") == null);
        try testing.expect(std.mem.find(u8, head, "Discover unknown repo paths") != null);
        try testing.expect(
            std.mem.find(u8, head, "auditing local aliases already expanded") != null,
        );
        try testing.expect(
            std.mem.find(u8, head, "manually merging minor re-export splits") != null,
        );
        try testing.expect(std.mem.find(u8, head, "silent breaks") == null);
        try testing.expect(std.mem.find(u8, head, "Locate unknown paths") == null);
    }
}

test "agent prompt: the Syntax line only when set, and it keeps the pin until a fold" {
    var with_syntax: std.Io.Writer.Allocating = .init(testing.allocator);
    defer with_syntax.deinit();
    const parts: Parts = .{
        .cwd = "/p",
        .date = "2026-12-24",
        .model = "m/x",
        .instructions = &.{.{ .path = "/p/AGENTS.md", .text = "I" }},
        .skills = "<skills>S</skills>\n",
        .syntax_capabilities = "AST: zig; approximate (no grammar): hs",
    };
    try write_tail(&with_syntax.writer, parts);
    try testing.expectEqualStrings(
        "\n\nWorking directory: /p\nDate: 2026-12-24\nModel: m/x\n" ++
            "\n<project_instructions path=\"/p/AGENTS.md\">\nI\n</project_instructions>\n" ++
            "<skills>S</skills>\n\nSyntax: AST: zig; approximate (no grammar): hs\n",
        with_syntax.written(),
    );
    var without_syntax: std.Io.Writer.Allocating = .init(testing.allocator);
    defer without_syntax.deinit();
    var plain = parts;
    plain.syntax_capabilities = "";
    try write_tail(&without_syntax.writer, plain);
    try testing.expectEqualStrings(
        "\n\nWorking directory: /p\nDate: 2026-12-24\nModel: m/x\n" ++
            "\n<project_instructions path=\"/p/AGENTS.md\">\nI\n</project_instructions>\n" ++
            "<skills>S</skills>\n",
        without_syntax.written(),
    );
    // A changed census keeps the pin across turns; a fold adopts the fresh tail.
    try testing.expectEqual(user_digest(parts), user_digest(plain));
    const tools = [_]types.ToolSchema{.{ .name = "bash", .description = "Run.", .schema = "{}" }};
    const held: Prefix = .{
        .model = "m/x",
        .user = user_digest(plain),
        .parts = user_parts_of(plain),
        .head = "H",
        .tail = without_syntax.written(),
        .tools = &tools,
    };
    var pin = try Pin.of(testing.allocator, held);
    defer pin.deinit();
    var fresh = held;
    fresh.user = user_digest(parts);
    fresh.parts = user_parts_of(parts);
    fresh.tail = with_syntax.written();
    try testing.expect(decide(&pin, fresh, .{}) == null);
    try testing.expectEqualStrings(without_syntax.written(), pin.tail);
    try testing.expectEqual(Why.rewrite, decide(&pin, fresh, .{ .rewrite = .fold }).?);
}
