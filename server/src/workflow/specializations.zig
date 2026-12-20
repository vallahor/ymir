//! Per-specialization instructions, commands, skills, and 3-tier `.zon` overrides.
//!
//! Resolution precedence (first match wins; fail-closed on malformed `.zon`):
//! 1. Project: `<workspace>/.ymir/specializations/<name>.zon`
//! 2. User:    `<home>/.ymir/specializations/<name>.zon`
//! 3. Built-in default instructions for each `TaskKind`.
//!
//! A specialization override may either `.append` (default) to built-in instructions or
//! `.replace` them completely, and may inject verification commands, skills, and default
//! `model`/`effort` for that specialization. Workflow stages and branches can further inject
//! or replace instructions, commands, and skills on top.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const provider_types = @import("../providers/types.zig");
const run_module = @import("../subagent/run.zig");
const TaskKind = run_module.TaskKind;

pub const SPECIALIZATIONS_REL_DIR = ".ymir/specializations";
pub const NAME_LEN_MAX: usize = 64;
pub const FILE_BYTES_MAX: usize = 32 * 1024;
pub const COMMANDS_MAX: usize = 16;
pub const SKILLS_MAX: usize = 16;
pub const PROMPT_BYTES_MAX: usize = 16 * 1024;

/// How custom specialization or stage instructions combine with lower-tier defaults.
pub const PromptMode = enum {
    append,
    replace,

    pub fn parse(text: []const u8) error{UnknownPromptMode}!PromptMode {
        if (text.len == 0) return .append;
        return std.meta.stringToEnum(PromptMode, text) orelse error.UnknownPromptMode;
    }
};

/// Closed-world `.zon` schema for `<root>/.ymir/specializations/<name>.zon`.
pub const SpecFile = struct {
    extends: ?TaskKind = null,
    mode: PromptMode = .append,
    prompt: []const u8 = "",
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
    model: ?[]const u8 = null,
    effort: ?provider_types.Effort = null,
};

/// Stage-level or workflow-level overrides passed to `resolve`.
pub const StageOverride = struct {
    specialization: []const u8 = "",
    instructions: []const u8 = "",
    prompt_mode: PromptMode = .append,
    commands: []const []const u8 = &.{},
    skills: []const []const u8 = &.{},
};

pub const ResolveResult = union(enum) {
    ok: Resolved,
    refused: []const u8,
};

pub const Resolved = struct {
    name: []const u8,
    base_kind: TaskKind,
    prompt_block: []const u8,
    model: []const u8 = "",
    effort: ?provider_types.Effort = null,
};

/// Built-in default specialization instructions per `TaskKind`.
pub fn default_prompt(kind: TaskKind) []const u8 {
    return switch (kind) {
        .code => "Implement the scoped change with minimal, surgical edits. " ++
            "Read callers, invariants, and existing tests before modifying code. " ++
            "Run the project check and affected tests before finishing; leave no stubs, " ++
            "dead code, or unverified claims. Report concrete file paths and check results in done{}.",
        .fix => "Follow strict red-green debugging: reproduce the failure with a failing test " ++
            "or targeted check first, isolate the root cause rather than masking symptoms, " ++
            "apply the smallest safe fix, guard edge cases, and prove the fix passes at HEAD.",
        .review => "Perform an independent, adversarial diff review. Do not rubber-stamp. " ++
            "Audit correctness, invariants, fail-closed error handling, security/confinement " ++
            "boundaries, resource leaks, concurrency/sync races, and test adequacy. " ++
            "Cite exact path:line evidence for every blocker and emit verdict=\"approve\" or \"changes\".",
        .eval => "Act as an independent judge and scorer. Derive verification checks directly " ++
            "from the acceptance criteria and re-run commands yourself instead of trusting claims. " ++
            "Catch happy-path stubs, silent fallbacks, weakened assertions, and zero-match test " ++
            "filters. Emit one verdict per criterion with command or path:line evidence, concrete " ++
            "rework hints for every failure, and verdict=\"pass\" or \"fail\".",
        .investigate => "Perform read-only root-cause investigation without modifying files. " ++
            "Trace execution paths end to end, actively test and falsify hypotheses against " ++
            "code and runtime logs, cite exact path:line evidence, and list open questions.",
        .design => "Produce a concrete, implementation-ready design. Define data layout, " ++
            "ownership, invariants, failure modes, concurrency boundaries, rejected alternatives, " ++
            "and verifiable vertical slices with explicit acceptance criteria.",
        .docs => "Verify every file path, command, flag, symbol name, and behavior against the " ++
            "actual codebase before writing. Keep documentation crisp, accurate, and synchronized " ++
            "with generated indexes or doc checks.",
        .integrate => "Integrate branches carefully while preserving every slice's invariants and " ++
            "tests. Resolve conflicts intentionally without dropping assertions or error checks, " ++
            "and run full verification, formatting, and lint checks before delivering.",
        .summarize => "Condense the provided facts strictly and accurately without editing files " ++
            "or speculating. Cite exact item IDs or run IDs for every claim.",
    };
}

/// Validates a specialization identifier (safe relative filename stem).
pub fn is_valid_name(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_LEN_MAX) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

const LoadedTier = union(enum) {
    not_found,
    ok: SpecFile,
    refused: []const u8,
};

/// Parses and validates a `.zon` specialization file strictly (fail-closed on unknown fields).
pub fn parse_spec_zon(
    arena: Allocator,
    src: []const u8,
    label: []const u8,
) Allocator.Error!LoadedTier {
    if (src.len > FILE_BYTES_MAX) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\" exceeds {d} byte limit",
            .{ label, FILE_BYTES_MAX },
        ) };
    }
    if (std.mem.findScalar(u8, src, 0) != null) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\" contains NUL byte",
            .{label},
        ) };
    }
    const zsrc = try arena.dupeSentinel(u8, src, 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(SpecFile, .{
        .gpa = arena,
        .arena = arena,
        .source = zsrc,
        .diagnostics = &diag,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            const detail = try std.fmt.allocPrint(arena, "{f}", .{diag.fmt(label)});
            return .{ .refused = try std.fmt.allocPrint(
                arena,
                "specialization \"{s}\" invalid .zon: {s}",
                .{ label, std.mem.trim(u8, detail, " \t\r\n") },
            ) };
        },
    };
    if (parsed.prompt.len > PROMPT_BYTES_MAX) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\": prompt exceeds {d} bytes",
            .{ label, PROMPT_BYTES_MAX },
        ) };
    }
    if (parsed.commands.len > COMMANDS_MAX) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\": at most {d} commands allowed",
            .{ label, COMMANDS_MAX },
        ) };
    }
    if (parsed.skills.len > SKILLS_MAX) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\": at most {d} skills allowed",
            .{ label, SKILLS_MAX },
        ) };
    }
    for (parsed.commands) |cmd| {
        if (std.mem.trim(u8, cmd, " \t\r\n").len == 0) {
            return .{ .refused = try std.fmt.allocPrint(
                arena,
                "specialization \"{s}\": command entries must be non-empty",
                .{label},
            ) };
        }
    }
    for (parsed.skills) |sk| {
        if (std.mem.trim(u8, sk, " \t\r\n").len == 0) {
            return .{ .refused = try std.fmt.allocPrint(
                arena,
                "specialization \"{s}\": skill entries must be non-empty",
                .{label},
            ) };
        }
    }
    return .{ .ok = parsed };
}

fn load_from_root(
    arena: Allocator,
    io: Io,
    root: []const u8,
    name: []const u8,
) Allocator.Error!LoadedTier {
    if (root.len == 0) return .not_found;
    const base_dir_path = try std.fs.path.join(arena, &.{ root, SPECIALIZATIONS_REL_DIR });
    var base_dir = std.Io.Dir.cwd().openDir(io, base_dir_path, .{}) catch return .not_found;
    defer base_dir.close(io);

    const file_name = try std.fmt.allocPrint(arena, "{s}.zon", .{name});
    var base_real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_real_len = base_dir.realPath(io, &base_real_buf) catch return .not_found;
    const base_real = base_real_buf[0..base_real_len];

    var target_real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target_real_len = base_dir.realPathFile(io, file_name, &target_real_buf) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\": cannot resolve path ({t})",
            .{ name, err },
        ) },
    };
    const target_real = target_real_buf[0..target_real_len];
    if (!is_confined_under(target_real, base_real)) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\": symlink escapes {s}",
            .{ name, SPECIALIZATIONS_REL_DIR },
        ) };
    }

    const bytes = base_dir.readFileAlloc(
        io,
        file_name,
        arena,
        .limited(FILE_BYTES_MAX + 1),
    ) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        error.StreamTooLong => return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\" exceeds {d} byte limit",
            .{ name, FILE_BYTES_MAX },
        ) },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\": read failed ({t})",
            .{ name, err },
        ) },
    };
    return parse_spec_zon(arena, bytes, name);
}

fn is_confined_under(candidate: []const u8, root: []const u8) bool {
    if (candidate.len <= root.len) return false;
    if (!std.mem.startsWith(u8, candidate, root)) return false;
    return candidate[root.len] == '/' or candidate[root.len] == '\\';
}

/// Resolves specialization instructions, commands, skills, and model/effort defaults across:
/// project `.ymir/specializations/<name>.zon` > user `~/.ymir/specializations/<name>.zon` >
/// built-in `TaskKind` default, then applies any stage-level overrides.
pub fn resolve(
    arena: Allocator,
    io: Io,
    workspace: []const u8,
    home: []const u8,
    kind: TaskKind,
    override: StageOverride,
) Allocator.Error!ResolveResult {
    const spec_name = if (override.specialization.len > 0)
        override.specialization
    else
        @tagName(kind);
    if (!is_valid_name(spec_name)) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization: invalid name \"{s}\"",
            .{spec_name},
        ) };
    }

    var file_spec: ?SpecFile = null;
    if (workspace.len > 0) {
        switch (try load_from_root(arena, io, workspace, spec_name)) {
            .ok => |s| file_spec = s,
            .refused => |why| return .{ .refused = why },
            .not_found => {},
        }
    }
    if (file_spec == null and home.len > 0) {
        switch (try load_from_root(arena, io, home, spec_name)) {
            .ok => |s| file_spec = s,
            .refused => |why| return .{ .refused = why },
            .not_found => {},
        }
    }

    // Custom specialization names (not matching a TaskKind) must exist in project or user tier.
    const is_builtin_kind = (TaskKind.parse(spec_name) catch null) != null;
    if (override.specialization.len > 0 and file_spec == null and !is_builtin_kind) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "specialization \"{s}\" not found in .ymir/specializations/ or ~/.ymir/specializations/",
            .{spec_name},
        ) };
    }

    const base_kind: TaskKind = if (file_spec) |fs|
        fs.extends orelse kind
    else
        kind;

    var prompt_parts: std.ArrayList([]const u8) = .empty;
    const base_prompt = default_prompt(base_kind);

    const stage_replaces_all = override.prompt_mode == .replace and
        std.mem.trim(u8, override.instructions, " \t\r\n").len > 0;
    const file_replaces_base = if (file_spec) |fs| fs.mode == .replace else false;

    if (!stage_replaces_all) {
        if (!file_replaces_base) {
            try prompt_parts.append(arena, base_prompt);
        }
        if (file_spec) |fs| {
            const fp = std.mem.trim(u8, fs.prompt, " \t\r\n");
            if (fp.len > 0) try prompt_parts.append(arena, fp);
        }
    }
    const stage_inst = std.mem.trim(u8, override.instructions, " \t\r\n");
    if (stage_inst.len > 0) {
        try prompt_parts.append(arena, stage_inst);
    }

    var commands: std.ArrayList([]const u8) = .empty;
    var skills: std.ArrayList([]const u8) = .empty;
    if (file_spec) |fs| {
        if (!stage_replaces_all) {
            for (fs.commands) |c| try append_unique(arena, &commands, c);
            for (fs.skills) |s| try append_unique(arena, &skills, s);
        }
    }
    for (override.commands) |c| {
        const trimmed = std.mem.trim(u8, c, " \t\r\n");
        if (trimmed.len > 0) try append_unique(arena, &commands, trimmed);
    }
    for (override.skills) |s| {
        const trimmed = std.mem.trim(u8, s, " \t\r\n");
        if (trimmed.len > 0) try append_unique(arena, &skills, trimmed);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("<specialization name=\"{s}\" role=\"{s}\" mode=\"{s}\">\n", .{
        spec_name,
        @tagName(base_kind),
        @tagName(if (stage_replaces_all)
            PromptMode.replace
        else if (file_replaces_base)
            PromptMode.replace
        else
            PromptMode.append),
    }) catch return error.OutOfMemory;
    for (prompt_parts.items, 0..) |part, i| {
        if (i > 0) w.writeAll("\n\n") catch return error.OutOfMemory;
        w.writeAll(part) catch return error.OutOfMemory;
    }
    if (skills.items.len > 0) {
        w.writeAll("\n\nRequired skills (load via skill{load=\"...\"} first):") catch
            return error.OutOfMemory;
        for (skills.items) |sk| {
            w.print("\n- {s}", .{sk}) catch return error.OutOfMemory;
        }
    }
    if (commands.items.len > 0) {
        w.writeAll("\n\nInjected commands for this specialization:") catch
            return error.OutOfMemory;
        for (commands.items) |cmd| {
            w.print("\n- `{s}`", .{cmd}) catch return error.OutOfMemory;
        }
    }
    w.writeAll("\n</specialization>") catch return error.OutOfMemory;

    return .{ .ok = .{
        .name = spec_name,
        .base_kind = base_kind,
        .prompt_block = out.written(),
        .model = if (file_spec) |fs| (fs.model orelse "") else "",
        .effort = if (file_spec) |fs| fs.effort else null,
    } };
}

fn append_unique(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    item: []const u8,
) Allocator.Error!void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    try list.append(arena, item);
}

/// True when `task` already contains a resolved `<specialization ...>` block.
pub fn has_block(task: []const u8) bool {
    return std.mem.find(u8, task, "<specialization ") != null;
}

const testing = std.testing;

test "specialization: built-in defaults exist for every TaskKind" {
    for (std.enums.values(TaskKind)) |tk| {
        const text = default_prompt(tk);
        try testing.expect(text.len > 40);
    }
}

test "specialization: project append, replace, custom override, and stage injection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws/.ymir/specializations");
    try tmp.dir.createDirPath(io, "home/.ymir/specializations");

    try tmp.dir.writeFile(io, .{
        .sub_path = "ws/.ymir/specializations/review.zon",
        .data =
        \\.{
        \\    .mode = .append,
        \\    .prompt = "Check Zig allocator lifetimes and fail-closed switches.",
        \\    .commands = .{ "zig build diff_lint -Dbase=HEAD" },
        \\    .skills = .{ "zig-lang" },
        \\    .effort = .high,
        \\}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.ymir/specializations/security_redteam.zon",
        .data =
        \\.{
        \\    .extends = .review,
        \\    .mode = .replace,
        \\    .prompt = "Hunt injection, symlink escape, and privilege bypass vectors.",
        \\    .commands = .{ "zig build check -Dui=none" },
        \\    .model = "claude-subscription/claude-fable-5-2",
        \\}
        ,
    });

    var ws_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ws_len = try tmp.dir.realPathFile(io, "ws", &ws_buf);
    const ws = ws_buf[0..ws_len];
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_len = try tmp.dir.realPathFile(io, "home", &home_buf);
    const home = home_buf[0..home_len];

    // 1. Project append merges built-in default + project file + stage commands
    const r1 = try resolve(arena, io, ws, home, .review, .{
        .instructions = "Focus on workflow journal durability.",
        .commands = &.{"zig build test_server_unit -Dfilter=workflow"},
    });
    try testing.expect(r1 == .ok);
    try testing.expect(std.mem.find(u8, r1.ok.prompt_block, "adversarial diff review") != null);
    try testing.expect(std.mem.find(u8, r1.ok.prompt_block, "Zig allocator lifetimes") != null);
    try testing.expect(std.mem.find(u8, r1.ok.prompt_block, "workflow journal durability") != null);
    try testing.expect(std.mem.find(u8, r1.ok.prompt_block, "zig-lang") != null);
    try testing.expect(std.mem.find(u8, r1.ok.prompt_block, "diff_lint") != null);
    try testing.expect(std.mem.find(u8, r1.ok.prompt_block, "-Dfilter=workflow") != null);
    try testing.expectEqual(@as(?provider_types.Effort, .high), r1.ok.effort);

    // 2. User custom specialization with replace drops default prompt
    const r2 = try resolve(arena, io, ws, home, .review, .{
        .specialization = "security_redteam",
    });
    try testing.expect(r2 == .ok);
    try testing.expect(std.mem.find(u8, r2.ok.prompt_block, "adversarial diff review") == null);
    try testing.expect(std.mem.find(u8, r2.ok.prompt_block, "symlink escape") != null);
    try testing.expectEqualStrings("claude-subscription/claude-fable-5-2", r2.ok.model);

    // 3. Stage-level replace overrides both built-in and project file
    const r3 = try resolve(arena, io, ws, home, .review, .{
        .prompt_mode = .replace,
        .instructions = "Only check doc spelling.",
    });
    try testing.expect(r3 == .ok);
    try testing.expect(std.mem.find(u8, r3.ok.prompt_block, "adversarial diff review") == null);
    try testing.expect(std.mem.find(u8, r3.ok.prompt_block, "Zig allocator lifetimes") == null);
    try testing.expect(std.mem.find(u8, r3.ok.prompt_block, "Only check doc spelling.") != null);

    // 4. Unknown custom specialization fails closed
    const r4 = try resolve(arena, io, ws, home, .review, .{
        .specialization = "does_not_exist",
    });
    try testing.expect(r4 == .refused);
}

test "specialization: fuzz parse_spec_zon never crashes or leaks on arbitrary inputs" {
    var prng = std.Random.DefaultPrng.init(0x5A1E_CAFE_1234_5678);
    const rand = prng.random();
    const corpus = [_][]const u8{
        "",
        ".{}",
        ".{ .unknown = 1 }",
        ".{ .mode = .append, .prompt = \"ok\" }",
        ".{ .mode = .replace, .commands = .{ \"\" } }",
        ".{ .skills = .{ \"zig-lang\", \"titan\" } }",
        "\x00\xff\xfe.{ .prompt = \"",
    };
    for (corpus) |src| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        _ = try parse_spec_zon(arena_state.allocator(), src, "fuzz");
    }
    var buf: [256]u8 = undefined;
    for (0..200) |_| {
        const len = rand.uintLessThan(usize, buf.len);
        rand.bytes(buf[0..len]);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        _ = try parse_spec_zon(arena_state.allocator(), buf[0..len], "fuzz");
    }
}
