//! The harness: the file tools, the bash tool and the process thread behind one tool catalog.
//! A catalog call runs as an Io task (`io.async`); `wait` awaits it and frees its slot.

const Harness = @This();

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const code_outline = @import("code_outline.zig");
const path_guess = @import("path_guess.zig");
const confine = @import("../search/confine.zig");
const LibraryRoots = @import("library_roots.zig");
const bash = @import("bash.zig");
const cap = @import("cap.zig");
const outcome = @import("outcome.zig");
const Procs = @import("procs.zig");
const Admission = @import("../sandbox/admission.zig");
const ChangedFiles = @import("changed_files.zig");
const spill_module = @import("spill.zig");
const shell_hints = @import("shell_hints.zig");
const root_bash_hint = @import("root_bash_hint.zig");
const checks_config = @import("../codemode/checks_config.zig");
const Searcher = @import("../search/backends.zig");

const Result = catalog.Result;
pub const TestReuse = @import("TestReuse.zig");
const tree_print = @import("../agent/tree_print.zig");
const bash_known = @import("bash_known.zig");

gpa: std.mem.Allocator,
context: files.Context,
library_roots: LibraryRoots,
admission: Admission = .{},
/// Started only when the machine has bash (`has_bash`); else the bash tool says so.
procs: Procs = undefined,
has_bash: bool = false,
/// Where a cut text that the process thread did not spill goes.
spill: spill_module.Spill,
/// The deleted files of each repository at the last bash command, for the changed files.
changed: ChangedFiles,
mutex: Io.Mutex = .init,
calls: [CALLS_MAX]Call = @splat(.{}),
/// The bash calls' habit lines shown and the log files they wrote.
shell: shell_hints.Shell = .{},
/// The project's test runners (checks.json), for the runner line of a bash call; the
/// strings outlive the harness. Set after `init`.
checks: checks_config.Config = .{},
test_reuse: TestReuse = .{},
/// The backends of grep and find: the walk alone until `search.configure`.
search: Searcher,
/// The hidden-path grant and the ask_user{} state for a refused bash command's lines. Set
/// after `init`.
sandbox_lines: bash.SandboxLines = .{},
/// Experimental prompt variant (`prompt_variant` setting); `.reference` keeps default text.
prompt_variant: @import("../settings/table.zig").PromptVariant = .reference,

/// The most catalog calls open at once.
pub const CALLS_MAX: u32 = 32;

const OUT_OF_MEMORY = "the tool ran out of memory";

const CallTool = union(enum) { file_tool: catalog.Kind, code_outline };

const Call = struct {
    used: bool = false,
    /// The running call; its result is the tool result. Null while the slot is free.
    future: ?Io.Future(Result) = null,
    arena: std.heap.ArenaAllocator = undefined,
    tool: CallTool = .{ .file_tool = .read },
    args_json: []const u8 = "",
    options: catalog.StartOptions = .{},
    stop: *const std.atomic.Value(bool) = undefined,
};

/// Starts the process thread (when `options.bash` is not empty). `harness` must not move
/// until `deinit`.
pub fn init(harness: *Harness, options: Procs.Options) error{ SystemResources, OutOfMemory }!void {
    return harness.init_with_setting(options, null);
}

pub fn init_with_setting(
    harness: *Harness,
    options: Procs.Options,
    setting: ?Admission.Setting,
) error{ SystemResources, OutOfMemory }!void {
    // The file tools show paths relative to the root in its clean form, also when it was
    // given with a doubled or a final '/'. The shells get the root as given.
    const root = try std.fs.path.resolve(options.gpa, &.{options.root});
    errdefer options.gpa.free(root);
    const home = try options.gpa.dupe(u8, options.home);
    errdefer options.gpa.free(home);
    harness.* = .{
        .gpa = options.gpa,
        .admission = .{
            .base = if (options.profiles.len == 0) null else options.profiles[0],
            .setting = setting,
        },
        .context = .{ .io = options.io, .root = root, .home = home },
        .spill = .{
            .io = options.io,
            .dir = options.spill_dir,
            .secrets = options.secrets,
            .redactor = options.redactor,
        },
        .search = .init(options.gpa, options.io, root),
        .changed = .init(options.gpa, options.io),
        .library_roots = .init(options.gpa, .{
            .io = options.io,
            .cwd = root,
            .home = home,
            .env = options.env,
        }),
    };
    errdefer harness.search.deinit();
    errdefer harness.library_roots.deinit();
    errdefer harness.changed.deinit();
    if (options.bash.len > 0) {
        var shells_options = options;
        if (harness.admission.setting) |*live| shells_options.sandbox = live.procs_switch();
        try harness.procs.start(shells_options);
        harness.has_bash = true;
    }
}

/// No call may be open.
pub fn deinit(harness: *Harness) void {
    for (harness.calls) |call| assert(!call.used);
    if (harness.has_bash) harness.procs.deinit();
    harness.search.deinit();
    harness.library_roots.deinit();
    harness.changed.deinit();
    harness.test_reuse.deinit();
    harness.gpa.free(harness.context.root);
    harness.gpa.free(harness.context.home);
    harness.* = undefined;
}

pub fn powershell_version(harness: *const Harness) ?Procs.PowerShellVersion {
    if (!harness.has_bash or harness.procs.shell_kind != .powershell) return null;
    return harness.procs.powershell_version;
}

pub fn shells(harness: *Harness) ?*Procs {
    if (harness.has_bash) return &harness.procs;
    return null;
}

pub fn has_tool(harness: *const Harness, kind: catalog.Kind) bool {
    return switch (kind) {
        .bash => harness.powershell_version() == null,
        .powershell => harness.powershell_version() != null,
        else => true,
    };
}

/// Reads the exact path with the byte limits of an eager mention.
pub fn run_mention(
    harness: *Harness,
    arena: std.mem.Allocator,
    args_json: []const u8,
    source_left: *u32,
    stop: *const std.atomic.Value(bool),
) Result {
    if (stop.load(.acquire)) return .{ .text = catalog.INTERRUPTED, .failed = true };
    const read_defs = @import("read_defs.zig");
    const args = files.Args.parse(arena, args_json);
    const result = read_defs.read_mention(arena, &harness.context, args, source_left) catch
        return .{ .text = OUT_OF_MEMORY, .failed = true };
    if (stop.load(.acquire)) return .{ .text = catalog.INTERRUPTED, .failed = true };
    return result;
}

/// Runs one call here. A call that a cancel reached ends failed with "interrupted".
pub fn run(
    harness: *Harness,
    arena: std.mem.Allocator,
    kind: catalog.Kind,
    args_json: []const u8,
    structured: bool,
    stop: *const std.atomic.Value(bool),
    presentation: bash.Presentation,
) Result {
    return run_with(harness, arena, kind, args_json, .{ .structured = structured }, stop, presentation);
}

pub fn run_with(
    harness: *Harness,
    arena: std.mem.Allocator,
    kind: catalog.Kind,
    args_json: []const u8,
    options: catalog.StartOptions,
    stop: *const std.atomic.Value(bool),
    presentation: bash.Presentation,
) Result {
    if (stop.load(.acquire)) return interrupted(kind, presentation);
    return harness.run_prepared(arena, kind, args_json, options, stop, presentation) catch
        .{ .text = OUT_OF_MEMORY, .failed = true };
}

fn interrupted(kind: catalog.Kind, presentation: bash.Presentation) Result {
    // Direct grep keeps its search error. Script calls use the runner's interrupt result.
    if (kind == .grep and presentation == .direct) return files.GREP_CANCELED;
    return .{ .text = catalog.INTERRUPTED, .failed = true };
}

/// The path tool that reads under a library root: write, edit and bash never do.
fn reader_of(kind: catalog.Kind) LibraryRoots.ReadScope.Reader {
    return switch (kind) {
        .read => .read,
        .grep => .grep,
        .find => .find,
        .ls => .ls,
        .write, .edit, .bash, .powershell => unreachable,
    };
}

fn run_prepared(
    harness: *Harness,
    arena: std.mem.Allocator,
    kind: catalog.Kind,
    args_json: []const u8,
    options: catalog.StartOptions,
    stop: *const std.atomic.Value(bool),
    presentation: bash.Presentation,
) std.mem.Allocator.Error!Result {
    const structured = options.structured;
    if (!harness.has_tool(kind)) return files.fail(arena, "no tool {s}", .{@tagName(kind)});
    var args = files.Args.parse(arena, args_json);
    var dispatch: LibraryRoots.Dispatch = .{ .request = .null };
    if (catalog.lane_of(kind) != .bash) if (args.object) |object| {
        dispatch = try harness.library_roots.prepare(arena, .{ .object = object }, switch (kind) {
            .ls => .list,
            .write, .edit => .write,
            .read, .grep, .find => .read,
            .bash, .powershell => unreachable,
        });
        if (dispatch.result) |result| {
            if (dispatch.escaped.len > 0) if (dispatch.scope) |scope| {
                const reason = try scope.tool_refusal(arena, reader_of(kind), dispatch.escaped);
                if (reason.len > 0) return .{
                    .text = try arena.print("Blocked by a hard lock: {s}", .{reason}),
                    .failed = true,
                };
            };
            return result;
        }
        args.object = dispatch.request.object;
    };
    var scoped = harness.context;
    defer if (scoped.library_handle) |handle| handle.close(scoped.io);
    scoped.stop = stop;
    scoped.file_lease = options.file_lease;
    scoped.write_target = options.write_target;
    scoped.bound_mode = options.bound_mode;
    defer switch (kind) {
        .write, .edit, .bash, .powershell => scoped.file_lease.clear(scoped.io),
        .read, .grep, .find, .ls => {},
    };
    scoped.guess_kind = kind;
    if (dispatch.used.items.len > 0) {
        const root = dispatch.used.items[0];
        scoped.library_root = root.path;
        scoped.library_name = root.name;
        scoped.library_scope = dispatch.scope;
        scoped.library_reader = reader_of(kind);
        scoped.library_handle = confine.open_absolute_dir(scoped.io, root.path) catch |err| {
            const path = try arena.print("{s}:", .{root.name});
            return dispatch.with_problems(arena, try files.file_error(arena, path, switch (err) {
                error.Missing => error.FileNotFound,
                error.Canceled => error.Canceled,
                else => error.AccessDenied,
            }));
        };
        const full = args.string("path") orelse unreachable;
        if (dispatch.scope) |scope| {
            const reason = try scope.tool_refusal(arena, reader_of(kind), full);
            if (reason.len > 0) return dispatch.with_problems(arena, .{
                .text = try arena.print("Blocked by a hard lock: {s}", .{reason}),
                .failed = true,
            });
        }
    }
    scoped.spill = &harness.spill;
    // A grep, find or ls call's spill file: the cut below writes the whole text there and a
    // wide grep's hit list goes next to it. Bash names its own (`Procs.Request.call_id`).
    scoped.spill_file = switch (kind) {
        .grep, .find, .ls => (try harness.spill.path(arena, options.call_id)) orelse "",
        .read, .write, .edit, .bash, .powershell => "",
    };
    scoped.searcher = if (scoped.library_root == null) &harness.search else null;
    const context = &scoped;
    // A path that is not there: the project file it most likely names. A read-only tool takes
    // the one match and says so; edit fails with it; several matches are listed.
    var guessed: []const u8 = "";
    if (scoped.library_root == null and guesses(kind, args)) if (args.string("path")) |path| {
        switch (try guess_missing(arena, context, kind, path)) {
            .keep => {},
            .failed => |result| return result,
            .moved => |found| {
                try args.object.?.put(arena, "path", .{ .string = found });
                guessed = try path_guess.note(arena, context.root, path, found);
            },
        }
    };
    const search: files.Search = .{
        .searcher = if (scoped.library_root == null) &harness.search else null,
        .stop = .after_ms(context.io, stop, files.SEARCH_MS_MAX),
        .refs_scan = options.bash_purpose == .refs_scan,
        .script = presentation == .script,
    };
    // A tool that can change files: fff's index rescans before its next search.
    switch (kind) {
        .write, .edit, .bash, .powershell => harness.search.note_change(),
        .read, .grep, .find, .ls => {},
    }
    const patch = kind == .write or kind == .edit;
    if (patch) harness.test_reuse.begin_effect(context.io);
    defer if (patch) harness.test_reuse.end_effect(context.io);
    var result = try switch (kind) {
        .read => read: {
            // Only the script's structured read decodes a page without an explicit offset.
            // Direct consumers and helper reads keep their exact content.
            if (options.script and structured and !options.helper and args.boolean("raw")) {
                if (args.int("offset") == null) {
                    try args.object.?.put(arena, "offset", .{ .integer = 1 });
                }
            }
            break :read try files.read(arena, context, args, structured);
        },
        .write => files.write(arena, context, args, structured),
        .edit => if (options.script and structured)
            files.edit_script(arena, context, args)
        else
            files.edit(arena, context, args, structured),
        .grep => files.grep(arena, context, args, structured, search),
        .find => files.find(arena, context, args, structured, search),
        .ls => files.ls(arena, context, args, structured),
        .bash, .powershell => harness.run_bash(arena, args, options, stop, presentation),
    };
    // The call was open at the interrupt (01 section 6.9).
    if (stop.load(.acquire)) return interrupted(kind, presentation);
    if (kind == .bash) {
        // Every bash run teaches the roots, as the reference shell does; only a model's
        // own command gets the hint lines.
        if (!result.failed) if (args.string("command")) |command|
            try harness.library_roots.learn_command(arena, command, result.text);
        if (options.bash_purpose == .tool) result.nav = try harness.bash_hint(arena, args, result.failed);
    }
    // A grep, find or ls past the cap keeps its head; the spill file has the whole text. A
    // script's call ends with the cut marker; any other call gets the cut line, which names
    // that file. With no spill file the line names none. A read keeps its own limits.
    switch (kind) {
        .grep, .find, .ls => {
            const size: cap.Size = .of_text(result.text);
            if (size.over()) {
                const file = scoped.spill_file;
                const kept = file.len > 0 and try harness.spill.write_at(arena, file, result.text);
                const path = if (kept) file else "";
                result.text = switch (presentation) {
                    .script => script: {
                        const cut = (try cap.script_cut(arena, result.text, size, path)).?;
                        break :script try std.mem.concat(arena, u8, &.{ cut.kept, cut.mark });
                    },
                    .direct, .user => try head_cut(arena, result.text, path),
                };
            }
        },
        .read, .write, .edit, .bash, .powershell => {},
    }
    if (guessed.len > 0) result.text = try std.mem.concat(arena, u8, &.{ guessed, result.text });
    return dispatch.with_problems(arena, result);
}

/// The cache requires both a complete file print and a quiet shell runtime.
pub fn test_stamp(
    harness: *Harness,
    arena: std.mem.Allocator,
) std.mem.Allocator.Error!?TestReuse.Stamp {
    const io = harness.context.io;
    const shells_running = harness.shells() orelse return null;
    const generation = harness.test_reuse.generation_if_idle(io) orelse return null;
    const epoch = shells_running.quiet_epoch() orelse return null;
    const tree: tree_print.Tree = .{ .io = io, .cwd = harness.context.root };
    const files_proof = (try tree.proof(arena)) orelse return null;
    if (shells_running.quiet_epoch() != epoch) return null;
    if (harness.test_reuse.generation_if_idle(io) != generation) return null;
    return .{ .files = files_proof, .generation = generation, .shells = epoch };
}

/// The speculative shell writes its exit file just before it leaves. Wait for that shell
/// to settle before taking the after stamp. This wait does not run or cancel the job.
pub fn settle_test_job(harness: *Harness, number: u32, stop: *const std.atomic.Value(bool)) void {
    const settle_ns_max = std.time.ns_per_s;
    const shells_running = harness.shells() orelse return;
    const job = shells_running.find_job(number) orelse return;
    switch (job) {
        .slot => |id| _ = shells_running.wait(id, stop, settle_ns_max, false),
        .record => {},
    }
}

fn run_bash(
    harness: *Harness,
    arena: std.mem.Allocator,
    args: files.Args,
    options: catalog.StartOptions,
    stop: *const std.atomic.Value(bool),
    presentation: bash.Presentation,
) std.mem.Allocator.Error!Result {
    return bash.run(
        arena,
        harness.shells(),
        &harness.spill,
        args,
        options.call_id,
        .{
            .structured = options.structured,
            .output = options.helper,
            .status = options.status,
            .merged = options.bash_purpose == .test_runner,
        },
        stop,
        presentation,
        if (options.bash_purpose == .tool and harness.powershell_version() == null)
            harness.sandbox_lines
        else
            null,
        &harness.changed,
        .{ .io = harness.context.io, .config = harness.checks },
        .{ .harness = harness, .options = options },
    );
}

/// An ordered list past the cap: the head only, as its first rows rank first, then the cut
/// line that names `spill` (none when empty).
fn head_cut(arena: std.mem.Allocator, text: []const u8, spill: []const u8) error{
    OutOfMemory,
}![]const u8 {
    const kept = (try cap.cut(arena, .of_text(text), cap.CAP, cap.CAP, cap.OUT_LINES, spill, 0)).?;
    assert(kept.tail.len == 0);
    return std.mem.concat(arena, u8, &.{ kept.head, kept.note });
}

/// The tools whose missing path is guessed. A read with symbols searches for them instead.
fn guesses(kind: catalog.Kind, args: files.Args) bool {
    return switch (kind) {
        .grep, .find, .edit => true,
        .read => recovers: {
            if (args.boolean("whole") and args.get("byte") != null) break :recovers false;
            if (args.string("symbol")) |symbol| {
                if (std.mem.trim(u8, symbol, " \t\r\n").len > 0) break :recovers false;
            }
            if (args.get("symbols")) |symbols| switch (symbols) {
                .array => |items| if (items.items.len > 0) break :recovers false,
                else => {},
            };
            break :recovers true;
        },
        .write, .ls, .bash, .powershell => false,
    };
}

const Guessed = union(enum) {
    keep,
    failed: Result,
    /// The absolute path the call uses in place of the missing one.
    moved: []const u8,
};

fn guess_missing(
    arena: std.mem.Allocator,
    context: *const files.Context,
    kind: catalog.Kind,
    path: []const u8,
) std.mem.Allocator.Error!Guessed {
    if (path.len == 0) return .keep;
    const full = try files.resolve(arena, context, path);
    if (context.write_target) |target| {
        if (target.missing_dirs.len == 0) {
            const write_target = @import("../platform/write_target.zig");
            const existing = write_target.stat_leaf_nofollow(
                context.io,
                target.base_dir,
                target.leaf,
            ) catch return .keep;
            if (existing != null) return .keep;
        }
    } else if (Io.Dir.cwd().statFile(context.io, full, .{})) |_| return .keep else |_| {}
    const shown = files.display(context, full);
    return switch (try path_guess.guess(arena, context, path)) {
        .none => .keep,
        .several => |several| .{ .failed = try files.fail(
            arena,
            "cannot read {s}: no such file{s}",
            .{ shown, try path_guess.list(arena, path, several) },
        ) },
        .found => |found| if (kind == .edit) .{ .failed = try files.fail(
            arena,
            "cannot read {s}: no such file; did you mean path={f}? " ++
                "Resend the edit with that path.",
            .{ shown, std.json.fmt(files.display(context, found), .{}) },
        ) } else .{ .moved = found },
    };
}

/// The hint lines of a bash command's result. A command that writes to the spill folder is
/// a helper's runner (tests{}, gate{}): it gets none. The root form of a command under a
/// library root is the guide's hint (`root_hint`), not a line of the result.
fn bash_hint(harness: *Harness, arena: std.mem.Allocator, args: files.Args, failed: bool) error{
    OutOfMemory,
}![]const u8 {
    if (args.get("job") != null) return "";
    const command = args.string("command") orelse return "";
    if (harness.spill.dir.len > 0 and std.mem.find(
        u8,
        command,
        harness.spill.dir,
    ) != null) return "";
    return harness.shell.hint(harness.context.io, arena, command, failed, harness.checks);
}

/// The path tool's call for a shell command that greps, lists or reads under a library
/// root, without the hint's text: the guide's Root hint. Empty: none.
pub fn root_hint(
    harness: *Harness,
    arena: std.mem.Allocator,
    command: []const u8,
) error{OutOfMemory}![]const u8 {
    var scope: BashScope = .{ .roots = &harness.library_roots };
    const hint = try root_bash_hint.hint(arena, command, .{
        .context = &scope,
        .resolve = BashScope.resolve,
    });
    // The hint is its text, a newline, then the call.
    const newline = std.mem.findScalar(u8, hint, '\n') orelse return "";
    return hint[newline + 1 ..];
}

const BashScope = struct {
    roots: *LibraryRoots,
    state: ?LibraryRoots.Snapshot = null,

    fn resolve(
        context: *const anyopaque,
        arena: std.mem.Allocator,
        word: []const u8,
    ) std.mem.Allocator.Error![]const u8 {
        // The parser invokes this callback in the same call and never retains the pointer.
        const scope: *BashScope = @ptrCast(@alignCast(@constCast(context)));
        if (scope.state == null) scope.state = try scope.roots.snapshot(arena);
        return scope.state.?.bash_path(arena, word);
    }
};

/// Runs one check, test or gate command (07: in the sandbox, like every shell).
pub fn check(
    harness: *Harness,
    arena: std.mem.Allocator,
    command: []const u8,
    timeout_s: u32,
    parser: outcome.Parser,
    stop: *const std.atomic.Value(bool),
) (Procs.RequestError || error{OutOfMemory})!outcome.Outcome {
    const procs = if (harness.has_tool(.bash)) harness.shells() else null;
    const bash_procs = procs orelse return .{
        .state = .not_started,
        .report = "not started: " ++ bash.NO_BASH,
    };
    harness.test_reuse.begin_effect(harness.context.io);
    defer harness.test_reuse.end_effect(harness.context.io);
    return bash.check(arena, bash_procs, command, timeout_s, parser, stop);
}

pub fn tool_catalog(harness: *Harness) catalog.Catalog {
    return .{ .context = harness, .vtable = &VTABLE };
}

const VTABLE: catalog.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

const OUTLINE_TOOL = [_]catalog.Tool{.{
    .name = code_outline.NAME,
    .description = code_outline.DESCRIPTION,
    .schema_json = code_outline.SCHEMA,
    .effect = .read,
}};

const SCRIPT_TOOLS = catalog.TOOLS ++ OUTLINE_TOOL;
const SCRIPT_PS5_TOOLS = catalog.tools_for(.v5_1).* ++ OUTLINE_TOOL;
const SCRIPT_PS7_TOOLS = catalog.tools_for(.v7).* ++ OUTLINE_TOOL;

const SCRIPT_VTABLE: catalog.Catalog.VTable = .{
    .list = list_script,
    .start = start,
    .wait = wait,
};

pub fn script_catalog(harness: *Harness) catalog.Catalog {
    return .{ .context = harness, .vtable = &SCRIPT_VTABLE };
}

fn list_script(context: *anyopaque) []const catalog.Tool {
    const harness: *Harness = @ptrCast(@alignCast(context));
    return switch (harness.powershell_version() orelse return &SCRIPT_TOOLS) {
        .v5_1 => &SCRIPT_PS5_TOOLS,
        .v7 => &SCRIPT_PS7_TOOLS,
    };
}

fn list(context: *anyopaque) []const catalog.Tool {
    const harness: *Harness = @ptrCast(@alignCast(context));
    return catalog.tools_for(harness.powershell_version());
}

fn start(
    context: *anyopaque,
    name: []const u8,
    args_json: []const u8,
    options: catalog.StartOptions,
    stop: *const std.atomic.Value(bool),
) catalog.StartError!catalog.CallId {
    const harness: *Harness = @ptrCast(@alignCast(context));
    const tool: CallTool = if (catalog.kind_of(name)) |kind| tool: {
        if (!harness.has_tool(kind)) return error.UnknownTool;
        break :tool .{ .file_tool = kind };
    } else if (options.script and std.meta.stringToEnum(enum { code_outline }, name) != null)
        .code_outline
    else
        return error.UnknownTool;
    const index = blk: {
        harness.mutex.lockUncancelable(harness.context.io);
        defer harness.mutex.unlock(harness.context.io);
        for (&harness.calls, 0..) |*call, index| {
            if (call.used) continue;
            call.used = true;
            break :blk index;
        }
        return error.TooManyCalls;
    };
    const call = &harness.calls[index];
    call.arena = .init(harness.gpa);
    call.tool = tool;
    call.options = options;
    call.stop = stop;
    call.future = null;
    call.args_json = call.arena.allocator().dupe(u8, args_json) catch {
        call.arena.deinit();
        harness.free_call(index);
        return error.OutOfMemory;
    };
    if (call.options.write_target) |wt| {
        call.options.write_target = wt.dupe_paths(call.arena.allocator()) catch {
            call.arena.deinit();
            harness.free_call(index);
            return error.OutOfMemory;
        };
    }
    // With no free thread the Io runs the call here.
    call.future = harness.context.io.async(run_call, .{ harness, index });
    return @fromBackingInt(@intCast(index));
}

fn run_call(harness: *Harness, index: usize) Result {
    const call = &harness.calls[index];
    const arena = call.arena.allocator();
    return switch (call.tool) {
        .file_tool => |kind| harness.run_with(
            arena,
            kind,
            call.args_json,
            call.options,
            call.stop,
            .script,
        ),
        .code_outline => outline: {
            var scoped = harness.context;
            scoped.stop = call.stop;
            const answer = code_outline.run(arena, &scoped, call.args_json) catch
                break :outline .{ .text = OUT_OF_MEMORY, .failed = true };
            if (call.stop.load(.acquire))
                break :outline .{ .text = catalog.INTERRUPTED, .failed = true };
            break :outline answer;
        },
    };
}

fn wait(context: *anyopaque, id: catalog.CallId, arena: std.mem.Allocator) error{
    OutOfMemory,
}!Result {
    const harness: *Harness = @ptrCast(@alignCast(context));
    const index: usize = @backingInt(id);
    const call = &harness.calls[index];
    assert(call.used);
    const result = call.future.?.await(harness.context.io);
    call.future = null;
    defer {
        call.arena.deinit();
        harness.free_call(index);
    }
    return .{
        .text = try arena.dupe(u8, result.text),
        .details_json = try arena.dupe(u8, result.details_json),
        .wire_details = try arena.dupe(u8, result.wire_details),
        .failed = result.failed,
        .image = result.image,
        .outline_read = result.outline_read,
        .nav = try arena.dupe(u8, result.nav),
    };
}

fn free_call(harness: *Harness, index: usize) void {
    harness.mutex.lockUncancelable(harness.context.io);
    defer harness.mutex.unlock(harness.context.io);
    harness.calls[index] = .{};
}

test "harness script byte cache: dispatch reads once and respects effects and admission" {
    const t = std.testing;
    const Probe = struct {
        var reads: usize = 0;
        var denied = false;

        fn read(
            ctx: ?*anyopaque,
            file: Io.File,
            data: []const []u8,
            at: u64,
        ) Io.File.ReadPositionalError!usize {
            reads += 1;
            return t.io.vtable.fileReadPositional(ctx, file, data, at);
        }

        fn open(
            ctx: ?*anyopaque,
            dir: Io.Dir,
            path: []const u8,
            opts: Io.Dir.OpenFileOptions,
        ) Io.File.OpenError!Io.File {
            if (denied and std.mem.endsWith(u8, path, "a.txt")) return error.AccessDenied;
            return t.io.vtable.dirOpenFile(ctx, dir, path, opts);
        }
    };
    Probe.reads = 0;
    Probe.denied = false;
    var io = t.io;
    var vtable = io.vtable.*;
    vtable.fileReadPositional = Probe.read;
    vtable.dirOpenFile = Probe.open;
    io.vtable = &vtable;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var clock = @import("../clock.zig").SystemClock.init(io);
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = t.allocator,
        .io = io,
        .clock = clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .home = root,
        .env = &.{"PATH=/usr/bin:/bin"},
        .spill_dir = root,
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    const cat = harness.tool_catalog();
    const lease = @import("file_cache.zig").Lease.acquire(io);
    defer lease.release(io);
    const opts: catalog.StartOptions = .{ .file_lease = lease, .script = true };
    const stop: std.atomic.Value(bool) = .init(false);
    const args = "{\"path\":\"a.txt\",\"raw\":true}";
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    const cold = try cat.wait(try cat.start_with("read", args, .{}, &stop), arena);
    const first = try cat.wait(try cat.start_with("read", args, opts, &stop), arena);
    try t.expectEqualDeep(cold, first);
    Probe.reads = 0;
    const second = try cat.wait(try cat.start_with("read", args, opts, &stop), arena);
    try t.expectEqualDeep(cold, second);
    try t.expectEqual(0, Probe.reads);
    Probe.denied = true;
    const refusal = try cat.wait(try cat.start_with("read", args, .{}, &stop), arena);
    try t.expect(refusal.failed);
    for (0..2) |_| {
        const refused = try cat.wait(try cat.start_with("read", args, opts, &stop), arena);
        try t.expectEqualDeep(refusal, refused);
    }
    Probe.denied = false;
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "edit", "{\"path\":\"a.txt\",\"oldText\":\"one\",\"newText\":\"two\"}", "two" },
        .{ "write", "{\"path\":\"a.txt\",\"content\":\"three\"}", "three" },
        .{ "bash", "{\"command\":\"printf four > a.txt\"}", "four" },
    }) |row| {
        const result = try cat.wait(try cat.start_with(row[0], row[1], opts, &stop), arena);
        try t.expect(!result.failed);
        const changed = try cat.wait(try cat.start_with("read", args, opts, &stop), arena);
        try t.expectEqualStrings(row[2], changed.text);
    }
}
