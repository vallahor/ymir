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
const codemode_prompts = @import("../prompts/codemode.zig");

const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const PROMPT_HEAD = prompts.PROMPT_HEAD;
pub const PROMPT_HEAD_EDIT = prompts.PROMPT_HEAD_EDIT;
pub const PROMPT_HEAD_READ = prompts.PROMPT_HEAD_READ;
pub const PROMPT_HEAD_LEAN = prompts.PROMPT_HEAD_LEAN;
pub const PROMPT_HEAD_EDIT_LEAN = prompts.PROMPT_HEAD_EDIT_LEAN;
pub const PROMPT_HEAD_READ_LEAN = prompts.PROMPT_HEAD_READ_LEAN;
pub const PROMPT_HEAD_DIRECT = prompts.PROMPT_HEAD_DIRECT;
pub const PROMPT_HEAD_EDIT_DIRECT = prompts.PROMPT_HEAD_EDIT_DIRECT;
pub const PROMPT_HEAD_READ_DIRECT = prompts.PROMPT_HEAD_READ_DIRECT;
pub const PROMPT_MAIN = prompts.PROMPT_MAIN;
pub const PROMPT_START_SCOUT = prompts.PROMPT_START_SCOUT;
pub const PROMPT_STYLE = prompts.PROMPT_STYLE;
pub const PROMPT_ORCHESTRATOR = prompts.PROMPT_ORCHESTRATOR;
pub const PROMPT_ORACLE = prompts.PROMPT_ORACLE;
pub const PROMPT_SUBAGENT = prompts.PROMPT_SUBAGENT;
pub const PROMPT_REVIEWER = prompts.PROMPT_REVIEWER;
pub const PROMPT_EVAL = prompts.PROMPT_EVAL;
pub const PROMPT_SUMMARIZE = prompts.PROMPT_SUMMARIZE;
pub const PROMPT_SCRATCH = prompts.PROMPT_SCRATCH;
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

fn role_text(comptime role: Role) []const u8 {
    return switch (role) {
        .main => PROMPT_MAIN,
        .orchestrator => PROMPT_ORCHESTRATOR,
        .subagent => PROMPT_SUBAGENT,
        .reviewer => PROMPT_REVIEWER,
        .eval => PROMPT_EVAL,
        .summarize => PROMPT_SUMMARIZE,
        .oracle => PROMPT_ORACLE,
    };
}

fn role_text_direct(comptime role: Role) []const u8 {
    return switch (role) {
        .main => prompts.PROMPT_MAIN_DIRECT,
        .orchestrator => prompts.PROMPT_ORCHESTRATOR_DIRECT,
        .subagent => prompts.PROMPT_SUBAGENT_DIRECT,
        .reviewer => prompts.PROMPT_REVIEWER_DIRECT,
        .eval => prompts.PROMPT_EVAL_DIRECT,
        .summarize => prompts.PROMPT_SUMMARIZE_DIRECT,
        .oracle => prompts.PROMPT_ORACLE_DIRECT,
    };
}
const CHECK_EDIT_OLD = "Check edited code before builds/tests.";
const CHECK_EDIT_NEW = "Check edited code in the call that edits it, before builds/tests.";

fn with_check_in_edit(comptime head: []const u8) []const u8 {
    @setEvalBranchQuota(50_000);
    comptime assert(std.mem.count(u8, head, CHECK_EDIT_OLD) == 1);
    const first = comptime std.mem.find(u8, head, CHECK_EDIT_OLD).?;
    return head[0..first] ++ CHECK_EDIT_NEW ++ head[first + CHECK_EDIT_OLD.len ..];
}
const PROMPT_HEAD_CHECK_IN_EDIT = with_check_in_edit(PROMPT_HEAD);
const PROMPT_HEAD_EDIT_CHECK_IN_EDIT = with_check_in_edit(PROMPT_HEAD_EDIT);

const HeadStyle = enum { standard, check_in_edit, lean, direct };

/// The common head for the role's capabilities: read-only roles get no edit, claim or
/// delegation text; subagents get no delegation text.
fn prompt_head_for(comptime role: Role, comptime style: HeadStyle) []const u8 {
    if (!role.can_edit()) {
        return switch (style) {
            .direct => PROMPT_HEAD_READ_DIRECT,
            .lean => PROMPT_HEAD_READ_LEAN,
            .standard, .check_in_edit => PROMPT_HEAD_READ,
        };
    }
    if (!role.can_delegate()) {
        return switch (style) {
            .direct => PROMPT_HEAD_EDIT_DIRECT,
            .lean => PROMPT_HEAD_EDIT_LEAN,
            .check_in_edit => PROMPT_HEAD_EDIT_CHECK_IN_EDIT,
            .standard => PROMPT_HEAD_EDIT,
        };
    }
    return switch (style) {
        .direct => PROMPT_HEAD_DIRECT,
        .lean => PROMPT_HEAD_LEAN,
        .check_in_edit => PROMPT_HEAD_CHECK_IN_EDIT,
        .standard => PROMPT_HEAD,
    };
}

fn head_text(
    comptime role: Role,
    comptime line: OutcomeLine,
    comptime style: HeadStyle,
) []const u8 {
    const tpl = if (line == .tpl) "\n" ++ OUTCOME_TPL else "";
    const guide = if (line == .guide and role.can_edit()) PROMPT_GUIDE else "";
    if (style == .direct) {
        return prompt_head_for(role, style) ++
            tpl ++
            role_text_direct(role) ++
            guide;
    }
    return prompt_head_for(role, style) ++
        tpl ++
        role_text(role) ++
        guide ++
        "\n\n" ++
        PROMPT_STYLE;
}

/// The fixed head of `role` with the outcome pieces in force.
pub fn head_of(role: Role, pieces: outcome_pieces.Pieces) []const u8 {
    return head_of_variant(role, pieces, .reference);
}

/// The fixed head of `role` with the outcome pieces and prompt variant in force.
pub fn head_of_variant(
    role: Role,
    pieces: outcome_pieces.Pieces,
    variant: description.PromptVariant,
) []const u8 {
    const line: OutcomeLine = if (pieces.contains(.guide))
        .guide
    else if (pieces.contains(.tpl))
        .tpl
    else
        .none;
    const style: HeadStyle = switch (variant) {
        .check_in_edit_call => .check_in_edit,
        .lean => .lean,
        .direct => .direct,
        .reference,
        .batch_reads,
        .ready_edit,
        .exact_anchor,
        .scout_at_search,
        .shell_pairs,
        .guide_single_read,
        .shell_result,
        => .standard,
    };
    return switch (role) {
        inline else => |known_role| switch (line) {
            inline else => |known_line| switch (style) {
                inline else => |known_style| comptime head_text(
                    known_role,
                    known_line,
                    known_style,
                ),
            },
        },
    };
}

/// Only a PowerShell session adds a shell note to the system prompt.
pub fn shell_head(
    arena: std.mem.Allocator,
    role: Role,
    pieces: outcome_pieces.Pieces,
    version: ?@import("../harness/procs.zig").PowerShellVersion,
) std.mem.Allocator.Error![]const u8 {
    return shell_head_variant(arena, role, pieces, .reference, version);
}

/// Only a PowerShell session adds a shell note to the system prompt, with a prompt variant.
pub fn shell_head_variant(
    arena: std.mem.Allocator,
    role: Role,
    pieces: outcome_pieces.Pieces,
    variant: description.PromptVariant,
    version: ?@import("../harness/procs.zig").PowerShellVersion,
) std.mem.Allocator.Error![]const u8 {
    const base = head_of_variant(role, pieces, variant);
    const powershell = version orelse return base;
    // pi 1.6.0 dist/core/tools/powershell.js:12-14 supplies the prompt snippet.
    return arena.print("{s}\n\nExecute PowerShell commands with run{{}} in codemode " ++
        "(powershell when direct). Commands run in {s}.", .{ base, powershell.label() });
}

/// The head of the main role with the default outcome pieces: fixed text only.
pub const HEAD_MAIN = head_text(.main, .guide, .standard);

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
    tools: []const PinTool,

    pub const omit_empty = .{ "thinking", "parts" };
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
};

/// The codemode preference the tool descriptions were built with: the codemode description starts
/// with the preference head. The head, not the whole text: the tools mode `codemode` drops the
/// direct clause from its middle. False without a codemode tool.
pub fn preferred_of(tools: []const types.ToolSchema) bool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, "codemode"))
            return std.mem.startsWith(u8, tool.description, description.PREFERENCE_HEAD) or
                std.mem.startsWith(u8, tool.description, description.PREFERENCE_BATCH) or
                std.mem.startsWith(u8, tool.description, description.PREFERENCE_POWERSHELL) or
                std.mem.startsWith(u8, tool.description, description.PREFERENCE_BATCH_POWERSHELL) or
                std.mem.startsWith(u8, tool.description, codemode_prompts.DIRECT_INTRO);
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
};

/// Null: keep sending the pin. Else why the fresh prefix is adopted.
pub fn decide(pin: ?*const Pin, fresh: Prefix, facts: Facts) ?Why {
    const held = pin orelse return .new;
    if (!same_tools(held.tools, fresh.tools)) return .tools;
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
fn same_tools(pinned: []const types.ToolSchema, fresh: []const types.ToolSchema) bool {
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
    try testing.expect(std.mem.endsWith(u8, HEAD_MAIN, "</language_style>\n"));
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
    try testing.expect(std.mem.find(u8, plain, "Call globals directly; independent " ++
        "calls already run in parallel, and a value is awaited only when the code uses it.") != null);
    try testing.expect(std.mem.find(
        u8,
        PROMPT_HEAD,
        "independent calls in one script already run in parallel",
    ) != null);
}

test "agent prompt: outcome pieces toggle template and guide lines" {
    try testing.expectEqualStrings(HEAD_MAIN, head_of(.main, outcome_pieces.DEFAULT));

    const none = head_of(.subagent, .empty);
    try testing.expect(std.mem.find(u8, none, OUTCOME_TPL) == null);
    try testing.expect(std.mem.find(u8, none, PROMPT_GUIDE) == null);

    const tpl_only = head_of(.subagent, .initOne(.tpl));
    const tpl_pos = std.mem.find(u8, tpl_only, OUTCOME_TPL) orelse
        return error.TestExpectedSubstring;
    const subagent_pos = std.mem.find(u8, tpl_only, PROMPT_SUBAGENT) orelse
        return error.TestExpectedSubstring;
    try testing.expect(tpl_pos < subagent_pos);
    try testing.expect(std.mem.find(u8, tpl_only, PROMPT_GUIDE) == null);

    const oracle_guide = head_of(.oracle, .initOne(.guide));
    try testing.expect(std.mem.find(u8, oracle_guide, PROMPT_ORACLE) != null);
    try testing.expect(std.mem.find(u8, oracle_guide, PROMPT_GUIDE) == null);
    try testing.expect(std.mem.find(u8, oracle_guide, OUTCOME_TPL) == null);

    const guide_only = head_of(.subagent, .initOne(.guide));
    const sub_pos = std.mem.find(u8, guide_only, PROMPT_SUBAGENT) orelse
        return error.TestExpectedSubstring;
    const guide_pos = std.mem.find(u8, guide_only, PROMPT_GUIDE) orelse
        return error.TestExpectedSubstring;
    try testing.expect(sub_pos < guide_pos);
    try testing.expect(std.mem.find(u8, guide_only, OUTCOME_TPL) == null);

    const both = head_of(.subagent, .init(.{ .tpl = true, .guide = true }));
    try testing.expectEqualStrings(guide_only, both);
    try testing.expect(std.mem.find(u8, both, OUTCOME_TPL) == null);
    try testing.expect(std.mem.find(u8, both, PROMPT_GUIDE) != null);
}

test "agent prompt: read-only heads carry no edit, claim or delegation text" {
    const ro_roles = [_]Role{ .reviewer, .eval, .oracle, .summarize };
    const forbidden = [_][]const u8{
        "claim{}",
        "When editing or creating files",
        "Read before editing",
        "Delegate independent work",
        "Done when:",
        "edit{paths=r.qid}",
    };
    for (ro_roles) |role| {
        const head = head_of(role, .initOne(.guide));
        for (forbidden) |needle| {
            try testing.expect(std.mem.find(u8, head, needle) == null);
        }
    }
    const sub = head_of(.subagent, .initOne(.guide));
    try testing.expect(std.mem.find(u8, sub, "claim{}") != null);
    try testing.expect(std.mem.find(u8, sub, "Done when:") != null);
    try testing.expect(std.mem.find(u8, sub, "Delegate independent work") == null);
    try testing.expect(std.mem.find(u8, sub, "lane (subagent.*)") == null);
    try testing.expect(
        std.mem.find(u8, PROMPT_HEAD, "blockers. Delegate independent work") != null,
    );
}

test "agent prompt: scratch rule is present only for spawned roles" {
    for (std.meta.tags(Role)) |role| {
        const head = head_of(role, outcome_pieces.DEFAULT);
        const spawned = switch (role) {
            .main, .oracle => false,
            .orchestrator, .subagent, .reviewer, .eval, .summarize => true,
        };
        try testing.expectEqual(
            @as(usize, @intFromBool(spawned)),
            std.mem.count(u8, head, PROMPT_SCRATCH),
        );
        try testing.expectEqual(
            spawned,
            std.mem.find(u8, head, "$YMIR_SCRATCH") != null,
        );
    }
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
        .{ .name = "bash", .description = description.PREFERENCE_HEAD, .schema = "{}" },
        .{ .name = "codemode", .description = description.PREFERENCE_HEAD ++
            "Harness", .schema = "{}" },
    };
    const off = [_]types.ToolSchema{.{ .name = "codemode", .description = "Harness: " ++
        description.PREFERENCE_HEAD, .schema = "{}" }};
    try testing.expect(preferred_of(&on));
    try testing.expect(!preferred_of(&off));
    try testing.expect(!preferred_of(on[0..1]));
}

// no reference test: git grep -in powershell a0301b53d -- src
test "PowerShell preference: the rendered codemode head keeps the preference" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    for ([_]description.PromptVariant{ .reference, .batch_reads }) |variant| {
        const rendered = try description.build(arena, .{
            .form = .main,
            .variant = variant,
            .powershell = true,
        });
        try testing.expect(preferred_of(&.{.{
            .name = "codemode",
            .description = rendered,
            .schema = "{}",
        }}));
    }
}

// reference: src/agent_core/guide_test.odin:450
test "agent prompt: the guide line only under its piece; without it the same prompt" {
    const off = head_of(.main, .empty);
    try testing.expect(std.mem.find(u8, off, PROMPT_GUIDE) == null);
    const on = head_of(.main, .initOne(.guide));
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

test "orch-verbs eval: eval role prompt text is pinned" {
    const role = std.meta.stringToEnum(Role, "eval") orelse return error.TestExpectedEqual;
    try testing.expectEqual(description.Form.subagent, role.form());
    const want_role =
        "\n\nRole: evaluator. Verify the delivered run's outcome against its goal and " ++
        "acceptance criteria; do not edit files.\n" ++
        "Re-run the checks yourself via steps{} or tests{} and do not trust reported exits.\n" ++
        "Anti-shortcut checks (derive at least 1 independent check from the user request before " ++
        "reading production code):\n" ++
        "- Catch happy-path stubs, hardcoded returns, or silent fallbacks masking failures.\n" ++
        "- Catch skipped, weakened, or tautological tests and relaxed assertions.\n" ++
        "- Catch model hacking (fixture overfitting or guard bypasses).\n" ++
        "- Catch zero-match test filters; verify nonzero pass counts for every filter run.\n" ++
        "Record one verdict per criterion (pass, fail, or unverified when it cannot be proven) " ++
        "with evidence (command run or path and line), and a rework hint for every failed " ++
        "criterion.\n" ++
        "Use pushed mail; wait only when the user explicitly asks you to wait or when blocked " ++
        "with no useful work, not in polling or wait loops. Every answer re-reads your whole " ++
        "context, so put all the independent reads you need next in one answer.\n" ++
        "End work with done{status=\"pass\"|\"issues\"|\"blocked\", verdict=\"pass\"|\"fail\", " ++
        "summary=\"...\", criteria={{text=\"...\", verdict=\"pass\"|\"fail\"|\"unverified\", " ++
        "evidence={cmd=\"...\"}|{path=\"...\", line=1}}}, rework={{criterion=\"1\", hint=\"...\"}}}." ++
        PROMPT_SCRATCH;
    try testing.expectEqualStrings(want_role, PROMPT_EVAL);
    const head = head_of(role, .empty);
    try testing.expect(std.mem.find(u8, head, want_role) != null);
}

test "orch-verbs summarize: summarizer role prompt text is pinned" {
    const role: Role = .summarize;
    try testing.expectEqual(description.Form.subagent, role.form());
    const want_role =
        "\n\nRole: summarizer. Condense the provided facts read-only; " ++
        "do not edit files or invent claims.\n" ++
        "Report via done{status=\"pass\", summary=\"...\", doing=\"...\", " ++
        "done_since={{item=\"...\", evidence=\"<item id>\"}}, blockers={...}, " ++
        "decisions_needed={...}, next={...}, cursor=\"<cursor>\"}.\n" ++
        "Every done_since item must cite an exact item id from the provided facts; " ++
        "omit claims that are not in the facts.\n" ++
        PROMPT_SCRATCH;
    try testing.expectEqualStrings(want_role, PROMPT_SUMMARIZE);
    const head = head_of(role, .empty);
    try testing.expect(std.mem.find(u8, head, want_role) != null);
}

test "agent prompt: subagent role head has canonical role line and role-aware done guidance" {
    try testing.expect(std.mem.find(u8, PROMPT_SUBAGENT, "Role: subagent.") != null);
    try testing.expect(std.mem.find(u8, PROMPT_SUBAGENT, "checks=\"from_run\"") == null);
    try testing.expect(std.mem.find(
        u8,
        PROMPT_SUBAGENT,
        "using the exact fields required by your role/brief",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        PROMPT_SUBAGENT,
        "for code/fix roles, host auto-fills checks, red_green, git, and not_checked",
    ) != null);
}

test "agent prompt: lean omits glossary and routing while keeping guardrails and role text" {
    const ref_main = head_of_variant(.main, outcome_pieces.DEFAULT, .reference);
    const lean_main = head_of_variant(.main, outcome_pieces.DEFAULT, .lean);
    try testing.expectEqualStrings(head_of(.main, outcome_pieces.DEFAULT), ref_main);
    try testing.expect(std.mem.find(u8, ref_main, "Ymir Glossary:") != null);
    try testing.expect(std.mem.find(u8, ref_main, "\nRouting:\n") != null);
    try testing.expect(std.mem.find(u8, lean_main, "Ymir Glossary:") == null);
    try testing.expect(std.mem.find(u8, lean_main, "\nRouting:\n") == null);
    try testing.expect(std.mem.startsWith(u8, lean_main, "Guardrails:\n"));
    try testing.expect(std.mem.find(u8, lean_main, "MUST: use codemode built-ins") != null);
    try testing.expect(std.mem.find(u8, lean_main, PROMPT_MAIN) != null);
    try testing.expect(std.mem.find(u8, lean_main, PROMPT_GUIDE) != null);
    try testing.expect(std.mem.find(u8, lean_main, PROMPT_STYLE) != null);
    const saved = ref_main.len - lean_main.len;
    try testing.expect(saved >= 1100 and saved <= 1500);
    // Subagent and read-only roles also omit glossary/routing under lean.
    for ([_]Role{ .subagent, .reviewer, .oracle }) |role| {
        const lean = head_of_variant(role, outcome_pieces.DEFAULT, .lean);
        try testing.expect(std.mem.find(u8, lean, "Ymir Glossary:") == null);
        try testing.expect(std.mem.find(u8, lean, "\nRouting:\n") == null);
        try testing.expect(std.mem.startsWith(u8, lean, "Guardrails:\n"));
        try testing.expect(std.mem.find(u8, lean, "MUST: use codemode built-ins") != null);
    }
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

test "agent prompt: direct cuts >60% vs lean, omits language_style, and avoids MUST/CRITICAL spam" {
    const lean_main = head_of_variant(.main, outcome_pieces.DEFAULT, .lean);
    const direct_main = head_of_variant(.main, outcome_pieces.DEFAULT, .direct);
    const direct_sub = head_of_variant(.subagent, outcome_pieces.DEFAULT, .direct);
    const direct_orch = head_of_variant(.orchestrator, outcome_pieces.DEFAULT, .direct);

    try testing.expect(direct_main.len <= 2000);
    try testing.expect(direct_sub.len <= 2000);
    try testing.expect(direct_orch.len <= 2000);
    try testing.expect(((lean_main.len - direct_main.len) * 100) / lean_main.len >= 60);

    for ([_]Role{ .main, .subagent, .orchestrator, .reviewer, .eval, .summarize, .oracle }) |role| {
        const direct = head_of_variant(role, outcome_pieces.DEFAULT, .direct);
        try testing.expect(direct.len <= 2000);
        try testing.expect(std.mem.find(u8, direct, "<language_style>") == null);
        try testing.expect(std.mem.find(u8, direct, "MUST") == null);
        try testing.expect(std.mem.find(u8, direct, "CRITICAL") == null);
    }
}
