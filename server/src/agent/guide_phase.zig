//! The phase line of the guide: after each batch, one line on its last result that names the
//! step the session is in and the one call for the next decision. It reads structural signals
//! only: the edits and writes, the outcome of each verification (a shell command or a check),
//! the model's "Done when: <call>" line and the project's declared checks
//! (.ymir/checks.json). It never blocks a call, and it says done only for the done call or a
//! declared check whose scope covers the changed files.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const helpers = @import("../codemode/helpers.zig");
const shell_words = @import("../platform/shell_words.zig");
const prompts = @import("../prompts/guides.zig");
const prompt_texts = @import("../prompts/texts.zig");

pub const Phase = prompts.Phase;
pub const TEXT = prompts.PHASE_TEXT;
pub const WHY = prompts.WHY;
pub const WHY_EXPECT = prompts.WHY_EXPECT;
pub const DONE_MARK = prompts.DONE_MARK;
/// The changed files a line names; past it, a count.
pub const FILES_SHOWN = 3;
/// The changed files remembered.
pub const CHANGED_MAX = 256;
pub const CONTEXT_HEAD = prompts.CONTEXT_HEAD;
pub const DOCS_ONLY = prompts.DOCS_ONLY;

pub const OpKind = enum { other, mutation, verify };

/// One call's effect on the phase. The strings live in the batch's arena.
pub const Op = struct {
    kind: OpKind = .other,
    failed: bool = false,
    /// A runner the project declares: its pass can cover the changed files.
    declared: bool = false,
    /// A finished gate verifies the whole change.
    gate: bool = false,
    /// A compile or type check: its pass is not the done check unless it is the done call.
    compile: bool = false,
    /// The verification's identity: its name and arguments.
    key: []const u8 = "",
    /// What the done key is matched in: the command, the script or the arguments.
    text: []const u8 = "",
    /// The command or the arguments without the working folder: the paths it runs.
    scope: []const u8 = "",
    /// A failure's first location (path:line); empty when it names none.
    loc: []const u8 = "",
    /// A change's file, relative to the working folder; empty when unknown.
    path: []const u8 = "",
    /// It may change files without an edit (a shell command, a script): the place of a change
    /// the tree print finds.
    shell: bool = false,
    /// A failed edit or write: it changed nothing, and it counts as a structured failure.
    edit_failed: bool = false,
    /// The verification as Lua (check{...}, tests{...}); empty when it is not one.
    call: []const u8 = "",
    /// A tests{} run's report (JSON).
    report: []const u8 = "",
    /// A failure's locations in the file of `loc`, one path:line per line.
    locs: []const u8 = "",
};

/// The last operation's signal: it picks the composite.
pub const Signal = enum {
    none,
    /// The last operation changed a file.
    edit,
    /// A verification failed.
    fail,
    /// The same verification failed again after a fix, in the same file at another line.
    fail_again,
    /// A compile check passed.
    compile_pass,
};

/// The composites' signal keys remembered: past it no composite shows.
pub const SHOWN_MAX = 256;

/// The tools whose calls change the phase. tests, headless and gate are a script's helper calls
/// in the codemode's record.
const Tool = enum { edit, write, bash, check, tests, headless, gate };

/// The phase state of one session.
pub const State = struct {
    gpa: Allocator,
    phase: Phase = .none,
    /// A change since the session start.
    mutated: bool = false,
    /// The project declares its checks (.ymir/checks.json).
    declared: bool = false,
    /// The `expect` outcome piece is on: the why line names its rule.
    expect: bool = true,
    /// The done call as the model wrote it, and its key without white space.
    done_call: []u8 = &.{},
    done_key: []u8 = &.{},
    /// The last failed verification and its first error location.
    fail_key: []u8 = &.{},
    fail_loc: []u8 = &.{},
    /// A change since that failure.
    fixed: bool = false,
    /// The files edit and write changed, relative to the working folder.
    changed: std.ArrayList([]u8) = .empty,
    /// A change without a known file: no scope covers it.
    unknown: bool = false,
    /// The file of the last change; empty when a command changed files without an edit.
    last_path: []u8 = &.{},
    /// A pass covered every change: the next change starts a new list.
    all_verified: bool = false,
    /// The line the last batch got (without the why paragraph): the same line is not sent again.
    last_line: []u8 = &.{},
    /// The `.changed` phase line was already emitted for the current tree state.
    changed_notified: bool = false,
    /// A line of this request already held the why paragraph: later lines leave it out.
    why_sent: bool = false,
    /// The composites' inputs: the last operation's signal, the last verification as Lua, the
    /// last failed tests{} report, the last tests{} call, a tests{} run since the first change,
    /// a change in the last batch, the signal keys already shown and the last failure's
    /// locations in its file.
    signal: Signal = .none,
    verify_call: []u8 = &.{},
    report: []u8 = &.{},
    tests_call: []u8 = &.{},
    tested: bool = false,
    batch_edit: bool = false,
    shown: std.ArrayList([]u8) = .empty,
    fail_locs: []u8 = &.{},

    pub fn init(gpa: Allocator) State {
        return .{ .gpa = gpa };
    }

    pub fn deinit(state: *State) void {
        const gpa = state.gpa;
        for ([_][]u8{
            state.done_call,
            state.done_key,
            state.fail_key,
            state.fail_loc,
            state.last_line,
            state.verify_call,
            state.report,
            state.tests_call,
            state.fail_locs,
            state.last_path,
        }) |text| gpa.free(text);
        for (state.changed.items) |path| gpa.free(path);
        state.changed.deinit(gpa);
        for (state.shown.items) |key| gpa.free(key);
        state.shown.deinit(gpa);
        state.* = undefined;
    }

    pub fn set(state: *State, slot: *[]u8, text: []const u8) error{OutOfMemory}!void {
        if (eql(slot.*, text)) return;
        const copy = try state.gpa.dupe(u8, text);
        state.gpa.free(slot.*);
        slot.* = copy;
    }

    /// Resets the verification baseline after a git operation moves HEAD.
    pub fn reset_baseline(state: *State) void {
        const gpa = state.gpa;
        for (state.changed.items) |path| gpa.free(path);
        state.changed.clearRetainingCapacity();
        for ([_]*[]u8{
            &state.fail_key,
            &state.fail_loc,
            &state.fail_locs,
            &state.report,
            &state.last_path,
        }) |slot| {
            gpa.free(slot.*);
            slot.* = &.{};
        }
        state.unknown = false;
        state.all_verified = false;
        state.mutated = false;
        state.fixed = false;
        state.changed_notified = false;
        state.phase = .explore;
        state.signal = .none;
    }

    /// Clears the stored "Done when:" call at the start of a new user request.
    pub fn clear_done(state: *State) void {
        const gpa = state.gpa;
        for ([_]*[]u8{ &state.done_call, &state.done_key }) |slot| {
            gpa.free(slot.*);
            slot.* = &.{};
        }
    }

    /// Keeps the last "Done when: <call>" of the answer's texts.
    pub fn read_done(
        state: *State,
        arena: Allocator,
        texts: []const []const u8,
    ) error{OutOfMemory}!void {
        for (texts) |text| {
            const call = done_call(text);
            const key = try squash(arena, call);
            if (key.len == 0) continue;
            try state.set(&state.done_key, key);
            try state.set(&state.done_call, call);
        }
    }

    /// One operation's effect on the phase.
    pub fn step(state: *State, arena: Allocator, op: Op) error{OutOfMemory}!void {
        switch (op.kind) {
            .other => {},
            .mutation => {
                if (state.all_verified) {
                    for (state.changed.items) |path| state.gpa.free(path);
                    state.changed.clearRetainingCapacity();
                    state.unknown = false;
                    state.all_verified = false;
                }
                state.mutated = true;
                state.changed_notified = false;
                state.phase = .changed;
                if (state.fail_key.len > 0) state.fixed = true;
                try state.set(&state.last_path, op.path);
                if (op.path.len == 0) {
                    state.unknown = true;
                } else if (!contains(state.changed.items, op.path) and
                    state.changed.items.len < CHANGED_MAX)
                {
                    const copy = try state.gpa.dupe(u8, op.path);
                    errdefer state.gpa.free(copy);
                    try state.changed.append(state.gpa, copy);
                }
                state.signal = .edit;
            },
            .verify => {
                // Before the first change a failing baseline is data, not a fix loop.
                if (!state.mutated) return;
                if (op.declared) state.tested = true;
                try state.set(&state.verify_call, op.call);
                try state.set(&state.report, if (op.failed) op.report else "");
                if (op.declared and std.mem.startsWith(u8, op.call, "tests{"))
                    try state.set(&state.tests_call, op.call);
                const same = eql(state.fail_key, op.key);
                if (op.failed) {
                    const hard = same and state.fixed and eql(state.fail_loc, op.loc);
                    // The same failure after a fix in the same file at another line: the
                    // first fix did not hold.
                    const again = !hard and same and state.fixed and op.loc.len > 0 and
                        state.fail_loc.len > 0 and eql(loc_file(op.loc), loc_file(state.fail_loc));
                    state.signal = if (again) .fail_again else .fail;
                    try state.set(&state.fail_key, op.key);
                    try state.set(&state.fail_loc, op.loc);
                    try state.set(&state.fail_locs, op.locs);
                    state.fixed = false;
                    state.phase = if (hard) .hard else .failed;
                    return;
                }
                state.signal = if (op.compile) .compile_pass else .none;
                const cleared = same;
                if (cleared) try state.set(&state.fail_key, "");
                const covered = op.gate or (state.declared and op.declared and
                    state.covers(op.scope));
                if (covered) state.all_verified = true;
                // A wider pass after done stays done.
                if (state.phase == .done) return;
                const key_hit = state.done_key.len > 0 and std.mem.find(
                    u8,
                    try squash(arena, op.text),
                    state.done_key,
                ) != null;
                if (key_hit or covered) {
                    state.phase = .done;
                } else if (!op.compile) {
                    state.phase = .checked;
                } else if (cleared) {
                    // A compile check passes again: back to the edits.
                    state.changed_notified = false;
                    state.phase = .changed;
                }
            },
        }
    }

    /// Each changed file's folder (or the file) is a word of the verification's scope: "src/a"
    /// or "./src/a/" covers src/a/x.c, "." the files at the top, a package covers its
    /// testdata. A change without a known file is never covered.
    pub fn covers(state: *const State, scope: []const u8) bool {
        if (state.unknown or state.changed.items.len == 0) return false;
        for (state.changed.items) |path| {
            const slash = std.mem.findScalarLast(u8, path, '/') orelse 0;
            const folder = if (slash == 0) "." else path[0..slash];
            var hit = false;
            var words = std.mem.splitAny(u8, scope, " \t\n\"'`,;={}[]()");
            while (words.next()) |raw| {
                const word = scope_word(raw);
                if (word.len == 0) continue;
                if (eql(word, folder) or eql(word, path)) hit = true;
                if (std.mem.startsWith(
                    u8,
                    path,
                    word,
                ) and std.mem.startsWith(u8, path[word.len..], "/testdata/")) hit = true;
            }
            if (!hit) return false;
        }
        return true;
    }

    /// The line of the current phase with this session's values, without the guide prefix.
    /// `composite`: a filled snippet in place of the line's "Next ..." part (empty: none).
    pub fn line(
        state: *const State,
        arena: Allocator,
        composite: []const u8,
    ) error{OutOfMemory}![]const u8 {
        var out: Writer.Allocating = .init(arena);
        state.write_line(&out.writer, composite) catch return error.OutOfMemory;
        return out.written();
    }

    /// The why paragraph on its own line, once per request: the cost of a round trip and the
    /// order of effects in a script do not change between the lines of one request.
    fn write_why(state: *const State, w: *Writer) Writer.Error!void {
        if (state.why_sent) return;
        const why_expect = if (state.expect) prompt_texts.get(.guides, .why_expect) else "";
        try w.print("\n{s}{s}.", .{ prompt_texts.get(.guides, .why), why_expect });
    }

    /// The verification without a done call: tests{} with a declared runner, else a steps{}
    /// run of the project's own test command (tests{} has no runner without .ymir/checks.json).
    pub fn tests_default(state: *const State) []const u8 {
        return if (state.declared)
            "tests{<the tests that cover the changed files>}"
        else
            "steps{{\"tests\", \"<the project's test command>\"}}";
    }

    /// The Failed line's head: "The verification failed[ at LOC] after the edits of FILES".
    pub fn write_failed_head(state: *const State, w: *Writer) Writer.Error!void {
        try w.writeAll(prompts.phase_text(.failed));
        if (state.fail_loc.len > 0) try w.print(" at {s}", .{state.fail_loc});
        try w.writeAll(" after the edits of ");
        try state.write_files(w);
    }

    /// Writes the verification call as a valid Lua call expression for `local r = ...`.
    /// A Lua call `name{...}` / `name(...)` is emitted verbatim; a shell command (such as
    /// `zig build check -Dui=none` from a backticked `Done when:` line) is wrapped in
    /// `run{cmd="..."}` so the emitted guide snippet is always valid Lua.
    fn write_verify_call(state: *const State, w: *Writer) Writer.Error!void {
        if (state.done_call.len == 0) {
            try w.writeAll(state.tests_default());
            return;
        }
        if (is_lua_call(state.done_call)) {
            try w.writeAll(state.done_call);
            return;
        }
        try w.writeAll("run{cmd=");
        try quote(w, state.done_call);
        try w.writeByte('}');
    }

    /// The call the Failed line reruns: the failed verification itself when the state holds
    /// it as Lua (check{...}, tests{...}), so "the same verification" is that call and not
    /// a placeholder; else the done call or the default.
    fn write_failed_call(state: *const State, w: *Writer) Writer.Error!void {
        if (is_lua_call(state.verify_call)) return w.writeAll(state.verify_call);
        return state.write_verify_call(w);
    }

    fn write_line(state: *const State, w: *Writer, composite: []const u8) Writer.Error!void {
        const read = if (state.changed.items.len > 0)
            state.changed.items[0]
        else
            "<the failing file>";
        switch (state.phase) {
            .none, .explore, .hard => try w.writeAll(prompts.phase_text(state.phase)),
            .changed => {
                try w.writeAll(prompts.phase_text(.changed));
                try state.write_files(w);
                if (composite.len > 0) {
                    try w.print(". {s}", .{composite});
                    return state.write_why(w);
                }
                if (state.done_call.len == 0 and state.docs_only())
                    return w.print(". {s}", .{prompt_texts.get(.guides, .docs_only)});
                try w.writeAll(". Next, one call that verifies and reads a failure in the same " ++
                    "script:\nlocal r = ");
                try state.write_verify_call(w);
                try w.writeAll("\nif not r.ok then text(r); text(read{path=");
                try quote(w, read);
                try w.writeAll(
                    ", lines={<first failing line - 5>, <first failing line + 5>}}) end",
                );
                try state.write_why(w);
            },
            .failed => {
                try state.write_failed_head(w);
                if (composite.len > 0) {
                    try w.print(". {s}", .{composite});
                    return state.write_why(w);
                }
                try w.writeAll(". Next, one call: fix from this output, then rerun the same " ++
                    "verification and the wider one only if it passes:\n<the fix>\nlocal r = ");
                try state.write_failed_call(w);
                try w.writeAll("\nif not r.ok then text(r) return end");
                try state.write_why(w);
            },
            .checked => {
                try w.print("{s} of ", .{prompts.phase_text(.checked)});
                try state.write_recent(w);
                try w.writeAll(
                    ". If it covers the request, answer; else run the one that does, once.",
                );
            },
            .done => {
                const what = if (state.done_call.len > 0)
                    state.done_call
                else
                    "a declared check that covers the changed files";
                try w.print("{s}{s} passed after the last edit of ", .{
                    prompts.phase_text(.done), what,
                });
                try state.write_recent(w);
                try w.writeAll(". Next: the steps the request still asks for, then answer; a " ++
                    "wider run repeats a passed check and costs a round trip.");
                if (composite.len > 0) try w.print("\n{s}", .{composite});
            },
        }
    }

    /// Every changed file is a doc (.md); a change without a known file may be code.
    pub fn docs_only(state: *const State) bool {
        if (state.unknown or state.changed.items.len == 0) return false;
        for (state.changed.items) |path| if (!std.mem.endsWith(u8, path, ".md")) return false;
        return true;
    }

    /// The file of the last change, then a count of the other changed files: a line on a pass
    /// after the last edit names that edit's file, not the first ones of the list.
    fn write_recent(state: *const State, w: *Writer) Writer.Error!void {
        if (state.last_path.len == 0) return state.write_files(w);
        const files = state.changed.items;
        try w.writeAll(state.last_path);
        const listed: usize = @intFromBool(contains(files, state.last_path));
        if (files.len > listed) try w.print(" and {d} more", .{files.len - listed});
        if (state.unknown) try w.writeAll(", and files a command changed");
    }

    /// The changed files: up to FILES_SHOWN, then a count.
    fn write_files(state: *const State, w: *Writer) Writer.Error!void {
        const files = state.changed.items;
        for (files, 0..) |path, index| {
            if (index == FILES_SHOWN) {
                try w.print(" and {d} more", .{files.len - FILES_SHOWN});
                break;
            }
            if (index > 0) try w.writeAll(", ");
            try w.writeAll(path);
        }
        if (state.unknown) try w.writeAll(if (files.len > 0)
            ", and files a command changed"
        else
            "files a command changed");
        if (files.len == 0 and !state.unknown) try w.writeAll("the changed files");
    }
};

/// Read-only single-verb git subcommands.
const ReadOnlyGit = enum {
    status,
    diff,
    log,
    show,
    blame,
    @"rev-parse",
    @"ls-files",
    grep,
    describe,
    shortlog,
    @"for-each-ref",
    @"merge-base",
    @"rev-list",
    @"cat-file",
    @"check-ignore",
};

/// Two-word or list-only git subcommands that can be read-only depending on their verb/flags.
const CompoundGit = enum { branch, tag, stash, worktree, remote };
const StashReadVerb = enum { list, show };
const WorktreeReadVerb = enum { list };
const RemoteReadVerb = enum { show };

/// Programs that only read.
const ReadOnlyProgram = enum {
    ls,
    cat,
    head,
    tail,
    grep,
    rg,
    find,
    wc,
    stat,
    file,
    pwd,
    echo,
    which,
    diff,
    tree,
    du,
    df,
    sort,
    uniq,
    cut,
    tr,
    realpath,
    @"test",
    true,
    date,
    basename,
    dirname,
    env,
    less,
    more,
    jq,
    uname,
    whoami,
};

fn is_read_only_program(name: []const u8) bool {
    return std.meta.stringToEnum(ReadOnlyProgram, name) != null;
}

const GitValueFlag = enum { @"-C", @"-c", @"--git-dir", @"--work-tree" };

/// True when the git invocation `args` (after `git`) is read-only.
fn git_is_read_only(args: []const []const u8) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-') break;
        if (std.meta.stringToEnum(GitValueFlag, arg) != null and i + 1 < args.len) {
            i += 1;
        }
    }
    if (i >= args.len) return true;
    const sub = args[i];
    if (std.meta.stringToEnum(ReadOnlyGit, sub) != null) return true;
    const rest = args[i + 1 ..];
    const compound = std.meta.stringToEnum(CompoundGit, sub) orelse return false;
    return switch (compound) {
        .stash => rest.len > 0 and std.meta.stringToEnum(StashReadVerb, rest[0]) != null,
        .worktree => rest.len > 0 and std.meta.stringToEnum(WorktreeReadVerb, rest[0]) != null,
        .remote => rest.len == 0 or
            std.meta.stringToEnum(RemoteReadVerb, rest[0]) != null or
            (rest[0].len > 0 and rest[0][0] == '-'),
        .branch, .tag => blk: {
            const RefMutFlag = enum {
                @"-d",
                @"-D",
                @"-m",
                @"-M",
                @"-f",
                @"--delete",
                @"--move",
                @"-a",
                @"-s",
            };
            for (rest) |arg| {
                if (arg.len == 0) continue;
                if (arg[0] != '-') break :blk false;
                if (std.meta.stringToEnum(RefMutFlag, arg)) |flag| {
                    if (compound == .tag or flag != .@"-a") break :blk false;
                }
            }
            break :blk true;
        },
    };
}

/// Target of `git -C <dir>` if present before the sub-command.
fn git_chdir(args: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-') return null;
        const flag = std.meta.stringToEnum(GitValueFlag, arg) orelse continue;
        if (i + 1 >= args.len) return null;
        if (flag == .@"-C") return args[i + 1];
        i += 1;
    }
    return null;
}

/// True when an absolute `dir` is outside `cwd`.
fn is_abs_outside(dir: []const u8, cwd: []const u8) bool {
    if (cwd.len == 0 or !std.mem.startsWith(u8, dir, "/")) return false;
    const clean_cwd = std.mem.trimEnd(u8, cwd, "/");
    const clean_dir = std.mem.trimEnd(u8, dir, "/");
    if (eql(clean_dir, clean_cwd)) return false;
    if (std.mem.startsWith(u8, clean_dir, clean_cwd) and
        clean_dir.len > clean_cwd.len and clean_dir[clean_cwd.len] == '/')
    {
        return false;
    }
    return true;
}

const Wrapper = enum {
    time,
    env,
    command,
    exec,
    nice,
    npx,
    timeout,
    gtimeout,
    uv,
    poetry,
    pnpm,
    yarn,
};

const RunnerVerb = enum { run, exec };

fn strip_wrappers(words: []const []const u8) []const []const u8 {
    var w = words;
    while (w.len > 0) {
        if (shell_words.is_assignment(w[0])) {
            w = w[1..];
            continue;
        }
        const kind = std.meta.stringToEnum(Wrapper, shell_words.basename(w[0])) orelse break;
        switch (kind) {
            .time, .env, .command, .exec, .nice, .npx => w = w[1..],
            .timeout, .gtimeout => {
                if (w.len <= 1) break;
                w = w[@min(2, w.len)..];
            },
            .uv, .poetry, .pnpm, .yarn => {
                if (w.len <= 1 or std.meta.stringToEnum(RunnerVerb, w[1]) == null) break;
                w = w[2..];
            },
        }
    }
    return w;
}

/// False when `command` is classified read-only or only targets directories outside `cwd`.
fn shell_may_mutate_cwd(
    arena: Allocator,
    command: []const u8,
    cwd: []const u8,
) error{OutOfMemory}!bool {
    if (command.len == 0) return true;
    const tokens = try shell_words.lex(arena, command);
    var in_other_dir = false;
    var i: usize = 0;
    while (i < tokens.len) {
        var words: std.ArrayList([]const u8) = .empty;
        while (i < tokens.len and tokens[i].op != .separator) : (i += 1) {
            const tok = tokens[i];
            if (tok.has_substitution) return true;
            if (tok.op == .write_redirect) {
                if (i + 1 < tokens.len and tokens[i + 1].op == .word) {
                    const target = tokens[i + 1].word;
                    if (!is_abs_outside(target, cwd) and (!in_other_dir or
                        std.mem.startsWith(u8, target, "/")))
                    {
                        return true;
                    }
                    i += 1;
                } else return true;
                continue;
            }
            if (tok.op == .other_redirect) {
                if (i + 1 < tokens.len and tokens[i + 1].op == .word) i += 1;
                continue;
            }
            if (tok.op == .word) try words.append(arena, tok.word);
        }
        if (i < tokens.len) i += 1;
        const w = strip_wrappers(words.items);
        if (w.len == 0) continue;
        const SpecialProg = enum { cd, git };
        const prog = shell_words.basename(w[0]);
        if (std.meta.stringToEnum(SpecialProg, prog)) |special| switch (special) {
            .cd => {
                in_other_dir = w.len > 1 and is_abs_outside(w[1], cwd);
                continue;
            },
            .git => {
                if (git_chdir(w[1..])) |dir| {
                    if (is_abs_outside(dir, cwd)) continue;
                } else if (in_other_dir) {
                    continue;
                }
                if (!git_is_read_only(w[1..])) return true;
                continue;
            },
        };
        if (in_other_dir) continue;
        if (!is_read_only_program(prog)) return true;
    }
    return false;
}

const SingleVerify = enum {
    make,
    gmake,
    cmake,
    ninja,
    pytest,
    @"py.test",
    unittest,
    mypy,
    tsc,
    eslint,
    vitest,
    jest,
    mocha,
    ctest,
    phpunit,
    rspec,
    ruff,
    flake8,
    pylint,
    shellcheck,
    gradle,
    gradlew,
    mvn,
    bazel,
    buck2,
    meson,
};

const TwoWordVerify = enum {
    zig,
    go,
    cargo,
    odin,
    npm,
    pnpm,
    yarn,
    bun,
    swift,
    dotnet,
    mix,
    stack,
    cabal,
    python,
    python3,
    bundle,
};

const ShellBin = enum { sh, bash };
const VerifySub = enum {
    build,
    @"test",
    fmt,
    vet,
    check,
    clippy,
    run,
    lint,
    typecheck,
    compile,
    format,
    @"-m",
    exec,
};

fn segment_is_verify(raw_words: []const []const u8) bool {
    var w = strip_wrappers(raw_words);
    if (w.len > 1 and std.meta.stringToEnum(ShellBin, shell_words.basename(w[0])) != null and
        w[1].len > 0 and w[1][0] != '-')
    {
        w = w[1..];
    }
    if (w.len == 0) return false;
    const base = shell_words.basename(w[0]);
    if (std.meta.stringToEnum(SingleVerify, base) != null) return true;
    if (std.mem.endsWith(u8, base, "test.sh") or std.mem.endsWith(u8, base, "build.sh") or
        std.mem.endsWith(u8, base, "check.sh") or std.mem.endsWith(u8, base, "lint.sh") or
        std.mem.startsWith(u8, base, "test_") or std.mem.startsWith(u8, base, "check_"))
    {
        return true;
    }
    const head = std.meta.stringToEnum(TwoWordVerify, base) orelse return false;
    if (w.len < 2) return false;
    const sub = std.meta.stringToEnum(VerifySub, w[1]) orelse return false;
    return switch (head) {
        .zig => switch (sub) {
            .build, .@"test", .fmt => true,
            else => false,
        },
        .go => switch (sub) {
            .@"test", .vet, .build => true,
            else => false,
        },
        .cargo => switch (sub) {
            .@"test", .check, .build, .clippy, .fmt => true,
            else => false,
        },
        .odin => switch (sub) {
            .@"test", .check, .build => true,
            else => false,
        },
        .npm, .pnpm, .yarn, .bun => switch (sub) {
            .@"test", .run, .build, .check, .lint, .typecheck => true,
            else => false,
        },
        .swift, .dotnet, .stack, .cabal => switch (sub) {
            .build, .@"test" => true,
            else => false,
        },
        .mix => switch (sub) {
            .@"test", .compile, .format => true,
            else => false,
        },
        .python, .python3 => sub == .@"-m" and w.len > 2 and
            std.meta.stringToEnum(SingleVerify, w[2]) != null,
        .bundle => sub == .exec and w.len > 2 and
            std.meta.stringToEnum(SingleVerify, w[2]) != null,
    };
}

/// True when `command` runs a known check, build, or test command.
fn is_verify_command(arena: Allocator, command: []const u8) error{OutOfMemory}!bool {
    const tokens = try shell_words.lex(arena, command);
    var i: usize = 0;
    while (i < tokens.len) {
        var words: std.ArrayList([]const u8) = .empty;
        while (i < tokens.len and tokens[i].op != .separator) : (i += 1) {
            if (tokens[i].op == .word) try words.append(arena, tokens[i].word);
        }
        if (i < tokens.len) i += 1;
        if (segment_is_verify(words.items)) return true;
    }
    return false;
}

/// A scope word without "./" in front and "/..." or "/" at the end; a word of only those is ".".
fn scope_word(raw: []const u8) []const u8 {
    var word = raw;
    while (std.mem.startsWith(u8, word, "./")) word = word[2..];
    if (std.mem.endsWith(u8, word, "/...")) word = word[0 .. word.len - 4];
    if (std.mem.endsWith(u8, word, "/")) word = word[0 .. word.len - 1];
    if (word.len == 0 and raw.len > 0) return ".";
    return word;
}

/// The phase role of one call: a change, a verification or other (reads, plans, mail).
pub fn op_of(
    arena: Allocator,
    cwd: []const u8,
    name: []const u8,
    args_json: []const u8,
    failed: bool,
) error{OutOfMemory}!Op {
    const tool = std.meta.stringToEnum(Tool, name) orelse return .{};
    switch (tool) {
        .edit, .write => {
            if (failed) return .{ .edit_failed = true };
            const full = text_field(arena, args_json, "path");
            var path = try without_cwd(arena, cwd, full);
            // A file outside the checkout: no check of this checkout covers it.
            if (std.mem.startsWith(u8, path, "/")) return .{};
            while (std.mem.startsWith(u8, path, "./")) path = path[2..];
            if (std.mem.startsWith(u8, path, "..") and
                (path.len == 2 or path[2] == '/')) return .{};
            return .{ .kind = .mutation, .path = path };
        },
        .bash => {
            const command = text_field(arena, args_json, "command");
            const shell = try shell_may_mutate_cwd(arena, command, cwd);
            // gate{}'s background start verifies nothing; the gate call in the record does.
            if (std.mem.find(u8, command, helpers.GATE_MARK) != null) return .{ .shell = shell };
            // A pipeline's exit is its last stage's: a pass there says nothing of the stage
            // that verifies.
            if (!failed and pipe_hides(command)) return .{ .shell = shell };
            // A plain bash nonzero exit that is not a known check or test command is not a
            // failed verification.
            if (failed and command.len > 0 and !try is_verify_command(arena, command)) {
                return .{ .shell = shell };
            }
            return .{ .kind = .verify, .failed = failed, .key = try arena.print(
                "bash {s}",
                .{command},
            ), .text = command, .scope = try without_cwd(arena, cwd, command), .shell = shell };
        },
        .check => return .{
            .kind = .verify,
            .failed = failed,
            .compile = true,
            .key = try arena.print("check {s}", .{args_json}),
            .text = args_json,
            .scope = try without_cwd(arena, cwd, args_json),
            .call = try check_call(arena, args_json),
        },
        // A declared runner: its pass can cover the packages it names.
        .tests, .headless => return .{
            .kind = .verify,
            .failed = failed,
            .declared = true,
            .key = try arena.print("{s} {s}", .{ name, args_json }),
            .text = args_json,
            .scope = try without_cwd(arena, cwd, args_json),
            .call = try runner_call(arena, name, args_json),
        },
        .gate => {
            // A job still running verifies nothing yet.
            if (std.mem.find(u8, args_json, "\"running\"") != null) return .{ .shell = true };
            return .{
                .kind = .verify,
                .failed = failed,
                .declared = true,
                .gate = true,
                .key = "gate",
                .text = args_json,
                .shell = true,
                .call = "gate{}",
            };
        },
    }
}

/// A check call as Lua, check{paths={"src/a"}}; empty when the arguments are not JSON.
pub fn check_call(arena: Allocator, args_json: []const u8) error{OutOfMemory}![]const u8 {
    return lua_call(arena, "check", args_json);
}

/// A tests{} or headless{} call as Lua: its packages or scripts, then its names, each only
/// when not empty; empty when the arguments are not JSON.
fn runner_call(
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
) error{OutOfMemory}![]const u8 {
    const value = std.json.parseFromSliceLeaky(Value, arena, args_json, .{}) catch return "";
    if (value != .object) return "";
    const items = if (std.mem.eql(u8, name, "headless")) "scripts" else "packages";
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    var written: u32 = 0;
    w.print("{s}{{", .{name}) catch return error.OutOfMemory;
    for ([_][]const u8{ items, "names" }) |key| {
        const list = value.object.get(key) orelse continue;
        if (list != .array or list.array.items.len == 0) continue;
        if (written > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.print("{s}=", .{key}) catch return error.OutOfMemory;
        write_lua(arena, w, list, 0) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => return "",
        };
        written += 1;
    }
    w.writeByte('}') catch return error.OutOfMemory;
    return out.written();
}

/// The runners of test_run's `kind` argument.
const RunnerKind = enum { tests, headless };

/// The tests{} or headless{} call of test_run's command action: tests{packages={...},
/// names={...}}, each list only when not empty; empty for another kind or arguments that are
/// not JSON.
pub fn test_run_call(arena: Allocator, args_json: []const u8) error{OutOfMemory}![]const u8 {
    const value = std.json.parseFromSliceLeaky(Value, arena, args_json, .{}) catch return "";
    if (value != .object) return "";
    const kind_value = value.object.get("kind") orelse return "";
    if (kind_value != .string) return "";
    const kind = std.meta.stringToEnum(RunnerKind, kind_value.string) orelse return "";
    const items = switch (kind) {
        .tests => "packages",
        .headless => "scripts",
    };
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    var written: u32 = 0;
    w.print("{t}{{", .{kind}) catch return error.OutOfMemory;
    for ([_][2][]const u8{ .{ "args", items }, .{ "names", "names" } }) |pair| {
        const list = value.object.get(pair[0]) orelse continue;
        if (list != .array or list.array.items.len == 0) continue;
        if (written > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.print("{s}=", .{pair[1]}) catch return error.OutOfMemory;
        write_lua(arena, w, list, 0) catch |err| switch (err) {
            error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => return "",
        };
        written += 1;
    }
    w.writeByte('}') catch return error.OutOfMemory;
    return out.written();
}

/// A helper call as Lua, NAME{...}; empty when the arguments are not JSON.
fn lua_call(
    arena: Allocator,
    name: []const u8,
    args_json: []const u8,
) error{OutOfMemory}![]const u8 {
    const value = std.json.parseFromSliceLeaky(Value, arena, args_json, .{}) catch return "";
    var out: Writer.Allocating = .init(arena);
    out.writer.writeAll(name) catch return error.OutOfMemory;
    write_lua(arena, &out.writer, value, 0) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return "",
    };
    return out.written();
}

/// The nesting of a JSON value written as Lua at most.
const LUA_DEPTH_MAX = 32;

/// A JSON value as a Lua literal; object keys sorted.
fn write_lua(
    arena: Allocator,
    w: *Writer,
    value: Value,
    depth: u32,
) (Writer.Error || error{ OutOfMemory, TooDeep })!void {
    if (depth == LUA_DEPTH_MAX) return error.TooDeep;
    switch (value) {
        .string => |text| try quote(w, text),
        .integer => |number| try w.print("{d}", .{number}),
        .float => |number| try w.print("{d}", .{number}),
        .number_string => |text| try w.writeAll(text),
        .bool => |flag| try w.writeAll(if (flag) "true" else "false"),
        .array => |items| {
            try w.writeByte('{');
            for (items.items, 0..) |item, index| {
                if (index > 0) try w.writeAll(", ");
                try write_lua(arena, w, item, depth + 1);
            }
            try w.writeByte('}');
        },
        .object => |object| {
            const keys = try arena.dupe([]const u8, object.keys());
            std.mem.sort([]const u8, keys, {}, struct {
                fn less(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.less);
            try w.writeByte('{');
            for (keys, 0..) |key, index| {
                if (index > 0) try w.writeAll(", ");
                try w.print("{s}=", .{key});
                try write_lua(arena, w, object.get(key).?, depth + 1);
            }
            try w.writeByte('}');
        },
        .null => try w.writeAll("nil"),
    }
}

/// The path of a location "path:line".
pub fn loc_file(loc: []const u8) []const u8 {
    return loc[0 .. std.mem.findScalarLast(u8, loc, ':') orelse 0];
}

/// `text` with each "CWD/" removed.
pub fn without_cwd(
    arena: Allocator,
    cwd: []const u8,
    text: []const u8,
) error{OutOfMemory}![]const u8 {
    if (cwd.len == 0) return text;
    const prefix = try arena.print("{s}/", .{cwd});
    return std.mem.replaceOwned(u8, arena, text, prefix, "");
}

/// A string field of a JSON object; empty when it is missing or the text is not an object.
fn text_field(arena: Allocator, json: []const u8, name: []const u8) []const u8 {
    const value = std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch return "";
    if (value != .object) return "";
    const member = value.object.get(name) orelse return "";
    return if (member == .string) member.string else "";
}

/// The call of `text`'s "Done when:" line, or empty when the line names no call: it becomes the
/// line's verify snippet, so prose must not. A span in backticks wins; else the line must start
/// with a call, name{...} or name(...), balanced (the words after it are dropped).
pub fn done_call(text: []const u8) []const u8 {
    const at = std.mem.find(u8, text, DONE_MARK) orelse return "";
    var rest = text[at + DONE_MARK.len ..];
    if (std.mem.findScalar(u8, rest, '\n')) |end| rest = rest[0..end];
    if (std.mem.findScalar(u8, rest, '`')) |open| {
        if (std.mem.findScalar(u8, rest[open + 1 ..], '`')) |close| {
            return std.mem.trim(
                u8,
                std.mem.trim(u8, std.mem.trim(u8, rest[open + 1 ..][0..close], " \t\r\n"), "."),
                " \t\r\n",
            );
        }
    }
    const call = std.mem.trim(u8, rest, " \t\r\n");
    var name_end: usize = 0;
    while (name_end < call.len) : (name_end += 1) {
        const c = call[name_end];
        if (!(c == '_' or c == '.' or std.ascii.isAlphanumeric(c))) break;
    }
    if (name_end == 0 or name_end >= call.len or (call[name_end] != '{' and call[name_end] != '('))
        return "";
    var depth: u32 = 0;
    var quoted = false;
    var index = name_end;
    while (index < call.len) : (index += 1) {
        const c = call[index];
        if (quoted) {
            if (c == '\\') {
                index += 1;
            } else if (c == '"') {
                quoted = false;
            }
            continue;
        }
        switch (c) {
            '"' => quoted = true,
            '{', '(' => depth += 1,
            '}', ')' => {
                // A close before any open cannot come: the name ends at the first open.
                assert(depth > 0);
                depth -= 1;
                if (depth == 0) return call[0 .. index + 1];
            },
            else => {},
        }
    }
    return "";
}

/// True when `text` is a single balanced Lua call expression `name{...}` or `name(...)`
/// (with optional dotted segments like `subagent.status{}`) and no trailing tokens or newlines.
pub fn is_lua_call(text: []const u8) bool {
    if (text.len == 0) return false;
    var name_end: usize = 0;
    var seg_start = true;
    while (name_end < text.len) : (name_end += 1) {
        const c = text[name_end];
        if (c == '.') {
            if (seg_start) return false;
            seg_start = true;
            continue;
        }
        if (seg_start) {
            if (!(c == '_' or std.ascii.isAlphabetic(c))) break;
            seg_start = false;
        } else {
            if (!(c == '_' or std.ascii.isAlphanumeric(c))) break;
        }
    }
    if (name_end == 0 or seg_start or name_end >= text.len) return false;
    if (text[name_end] != '{' and text[name_end] != '(') return false;
    var stack: [32]u8 = undefined;
    var depth: usize = 0;
    var quote_ch: u8 = 0;
    var index = name_end;
    while (index < text.len) : (index += 1) {
        const c = text[index];
        if (c == '\n' or c == '\r') return false;
        if (quote_ch != 0) {
            if (c == '\\') {
                index += 1;
                if (index >= text.len) return false;
            } else if (c == quote_ch) {
                quote_ch = 0;
            }
            continue;
        }
        switch (c) {
            '"', '\'' => quote_ch = c,
            '{' => {
                if (depth >= stack.len) return false;
                stack[depth] = '}';
                depth += 1;
            },
            '(' => {
                if (depth >= stack.len) return false;
                stack[depth] = ')';
                depth += 1;
            },
            '}', ')' => {
                if (depth == 0 or stack[depth - 1] != c) return false;
                depth -= 1;
                if (depth == 0) return index + 1 == text.len;
            },
            else => {},
        }
    }
    return false;
}
/// `text` without white space or backticks: the form a done key is matched in.
pub fn squash(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    for (text) |c| switch (c) {
        ' ', '\t', '\n', '\r', '`' => {},
        else => out.appendAssumeCapacity(c),
    };
    return out.items;
}

/// A pipeline (a `|` outside quotes, not `||`) without pipefail or PIPESTATUS: its exit is the
/// last stage's.
pub fn pipe_hides(command: []const u8) bool {
    if (std.mem.find(
        u8,
        command,
        "pipefail",
    ) != null or std.mem.find(u8, command, "PIPESTATUS") != null)
        return false;
    var quote_byte: u8 = 0;
    var index: usize = 0;
    while (index < command.len) : (index += 1) {
        const c = command[index];
        if (quote_byte != 0) {
            if (c == quote_byte) quote_byte = 0;
            continue;
        }
        switch (c) {
            '\'', '"' => quote_byte = c,
            '|' => {
                if (index + 1 < command.len and command[index + 1] == '|') {
                    index += 1;
                    continue;
                }
                return true;
            },
            else => {},
        }
    }
    return false;
}

/// The first location of a failure text, "path:line", whose path is a file under `cwd` (the
/// path relative to it); empty when it names none. A token is PATH:LINE[:COL] or PATH(LINE...
pub fn first_location(
    arena: Allocator,
    io: std.Io,
    text: []const u8,
    cwd: []const u8,
) error{OutOfMemory}![]const u8 {
    return (try locations(arena, io, text, cwd)).loc;
}

/// The locations of a failure output a composite reads: the first one, and the distinct ones
/// in its file, one path:line per line.
pub const Locations = struct { loc: []const u8 = "", locs: []const u8 = "" };
/// The locations of a failure output looked at, and the lines of the first file kept.
pub const LOCS_SCAN = 16;
pub const LOCS_LINES_MAX = 4;

/// The first location of a failure text and the other lines it names in that file, at most
/// `LOCS_LINES_MAX` of the first `LOCS_SCAN` locations.
pub fn locations(
    arena: Allocator,
    io: std.Io,
    text: []const u8,
    cwd: []const u8,
) error{OutOfMemory}!Locations {
    if (cwd.len == 0) return .{};
    const out = text[0 .. std.mem.find(u8, text, CONTEXT_HEAD) orelse text.len];
    const root = try std.fs.path.resolveAlloc(arena, &.{cwd});
    var first: []const u8 = "";
    var lines: [LOCS_LINES_MAX]u64 = undefined;
    var line_count: usize = 0;
    var scanned: u32 = 0;
    var locs: Writer.Allocating = .init(arena);
    var words = std.mem.tokenizeAny(u8, out, " \t\n\r\"'`<>[]{},;|=");
    while (words.next()) |raw| {
        if (scanned == LOCS_SCAN) break;
        const word = std.mem.trimStart(u8, raw, "(");
        const found = location_of(word) orelse continue;
        const full = try std.fs.path.resolveAlloc(arena, &.{ root, found.path });
        if (!(std.mem.startsWith(u8, full, root) and full.len > root.len + 1 and
            std.fs.path.isSep(full[root.len]))) continue;
        const stat = std.Io.Dir.cwd().statFile(io, full, .{}) catch continue;
        if (stat.kind != .file) continue;
        scanned += 1;
        const path = full[root.len + 1 ..];
        if (first.len == 0) first = path;
        if (!eql(path, first) or line_count == LOCS_LINES_MAX) continue;
        if (std.mem.findScalar(u64, lines[0..line_count], found.line) != null) continue;
        lines[line_count] = found.line;
        line_count += 1;
        if (line_count > 1) locs.writer.writeByte('\n') catch return error.OutOfMemory;
        locs.writer.print("{s}:{d}", .{ path, found.line }) catch return error.OutOfMemory;
    }
    if (line_count == 0) return .{};
    return .{ .loc = try arena.print("{s}:{d}", .{ first, lines[0] }), .locs = locs.written() };
}

const Location = struct { path: []const u8, line: u64 };

/// The first split at ':' or '(' whose path is not empty and whose line is a number above 0.
fn location_of(word: []const u8) ?Location {
    var at: usize = 1;
    while (at < word.len) : (at += 1) {
        if (word[at] != ':' and word[at] != '(') continue;
        var end = at + 1;
        while (end < word.len and std.ascii.isDigit(word[end])) end += 1;
        if (end == at + 1) continue;
        const number = std.fmt.parseInt(u64, word[at + 1 .. end], 10) catch continue;
        if (number > 0) return .{ .path = word[0..at], .line = number };
    }
    return null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn contains(list: []const []u8, text: []const u8) bool {
    for (list) |item| if (eql(item, text)) return true;
    return false;
}

/// A Lua string literal in double quotes.
pub fn quote(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

// Tests

const testing = std.testing;

fn run_steps(state: *State, arena: Allocator, ops: []const Op) !void {
    for (ops) |op| try state.step(arena, op);
}

test "guide phase: each phase comes from the changes and the verifications" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .init(testing.allocator);
    defer state.deinit();
    const fail: Op = .{
        .kind = .verify,
        .failed = true,
        .key = "bash ./test.sh pkg",
        .text = "./test.sh pkg",
    };
    const pass: Op = .{ .kind = .verify, .key = "bash ./test.sh pkg", .text = "./test.sh pkg" };
    const edit: Op = .{ .kind = .mutation };
    // A failing baseline before a change is data, not a fix loop.
    try state.step(arena, fail);
    try testing.expect(!state.mutated and state.phase == .none and state.fail_key.len == 0);
    try state.step(arena, edit);
    try testing.expectEqual(Phase.changed, state.phase);
    try state.step(arena, fail);
    try testing.expectEqual(Phase.failed, state.phase);
    // The same failure without a fix between: still a plain failure.
    try state.step(arena, fail);
    try testing.expectEqual(Phase.failed, state.phase);
    // The same key fails again after a fix, with no location both times: the hard step.
    try run_steps(&state, arena, &.{ edit, fail });
    try testing.expectEqual(Phase.hard, state.phase);
    var at3 = fail;
    at3.loc = "src/a.zig:3";
    var at9 = fail;
    at9.loc = "src/a.zig:9";
    // After a fix the same key fails at the next error: iterative fixing.
    try run_steps(&state, arena, &.{ edit, at3, edit, at9 });
    try testing.expectEqual(Phase.failed, state.phase);
    // After a fix the same key fails at the same first location: the hard step.
    try run_steps(&state, arena, &.{ edit, at9 });
    try testing.expectEqual(Phase.hard, state.phase);
    var other = fail;
    other.key = "bash ./test.sh other";
    try run_steps(&state, arena, &.{ edit, other });
    try testing.expectEqual(Phase.failed, state.phase);
    // No done key and no declared check: never done.
    try run_steps(&state, arena, &.{ edit, pass });
    try testing.expectEqual(Phase.checked, state.phase);
    try state.set(&state.done_key, "./test.sh");
    try run_steps(&state, arena, &.{ edit, pass });
    try testing.expectEqual(Phase.done, state.phase);
    // A wider pass after done stays done.
    var wide = pass;
    wide.text = "./build.sh";
    wide.key = "bash ./build.sh";
    try state.step(arena, wide);
    try testing.expectEqual(Phase.done, state.phase);
    // With a done key, a pass that is not it is only checked.
    try run_steps(&state, arena, &.{ edit, wide });
    try testing.expectEqual(Phase.checked, state.phase);
    try state.set(&state.done_key, "");
    var compile: Op = .{ .kind = .verify, .compile = true, .key = "check {}", .text = "{}" };
    // A passing compile check is not the done check: still changing.
    try run_steps(&state, arena, &.{ edit, compile });
    try testing.expectEqual(Phase.changed, state.phase);
    compile.failed = true;
    try state.step(arena, compile);
    try testing.expectEqual(Phase.failed, state.phase);
    // It passes again: back to the edits.
    compile.failed = false;
    try state.step(arena, compile);
    try testing.expectEqual(Phase.changed, state.phase);
}

test "guide phase: a declared run is done only when its scope names each changed folder" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .init(testing.allocator);
    defer state.deinit();
    const edit_a: Op = .{ .kind = .mutation, .path = "src/a/x.c" };
    const edit_top: Op = .{ .kind = .mutation, .path = "main.c" };
    const run = struct {
        fn of(scope: []const u8) Op {
            return .{
                .kind = .verify,
                .declared = true,
                .key = scope,
                .text = "tests{}",
                .scope = scope,
            };
        }
    }.of;
    // A runner's command, but the project declares none.
    try run_steps(&state, arena, &.{ edit_a, run("./test.sh src/a") });
    try testing.expectEqual(Phase.checked, state.phase);
    state.declared = true;
    try run_steps(&state, arena, &.{ edit_a, run("./test.sh src/b") });
    try testing.expectEqual(Phase.checked, state.phase);
    try run_steps(&state, arena, &.{ edit_a, run("zig build test ./src/a/") });
    try testing.expectEqual(Phase.done, state.phase);
    // main.c's folder is not in the scope; "." covers it.
    try run_steps(&state, arena, &.{ edit_top, run("./test.sh src/a") });
    try testing.expectEqual(Phase.checked, state.phase);
    try run_steps(&state, arena, &.{ edit_top, run("{\"args\":[\"src/a\",\".\"]}") });
    try testing.expectEqual(Phase.done, state.phase);
    // The done key passes whatever its scope.
    try state.set(&state.done_key, "./test.sh");
    try run_steps(
        &state,
        arena,
        &.{ edit_top, .{ .kind = .verify, .key = "k", .text = "./test.sh" } },
    );
    try testing.expectEqual(Phase.done, state.phase);
    // A change without a known file: no scope covers it.
    try run_steps(&state, arena, &.{ .{ .kind = .mutation }, run("./test.sh src/a .") });
    try testing.expect(state.unknown);
    try testing.expectEqual(Phase.checked, state.phase);
}

test "guide phase: each phase's line names the files, the verification and the failure" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .init(testing.allocator);
    defer state.deinit();
    state.phase = .explore;
    try testing.expectEqualStrings(TEXT.get(.explore), try state.line(arena, ""));
    try state.step(arena, .{ .kind = .mutation, .path = "src/b.zig" });
    try testing.expectEqualStrings("Changed since the last verification: src/b.zig. Next, one " ++
        "call that verifies and reads a failure in the same script:\nlocal r = " ++
        "steps{{\"tests\", \"<the project's test command>\"}}\nif not r.ok then text(r); " ++
        "text(read{path=\"src/b.zig\", lines={<first failing line - 5>, " ++
        "<first failing line + 5>}}) end\n" ++
        WHY ++ WHY_EXPECT ++ ".", try state.line(arena, ""));
    state.declared = true;
    try state.step(arena, .{ .kind = .verify, .failed = true, .key = "k", .loc = "src/b.zig:4" });
    try testing.expectEqualStrings("The verification failed at src/b.zig:4 after the edits of " ++
        "src/b.zig. Next, one call: fix from this output, then rerun the same verification " ++
        "and the wider one only if it passes:\n<the fix>\nlocal r = tests{<the tests that " ++
        "cover the changed files>}\nif not r.ok then text(r) return end\n" ++ WHY ++
        WHY_EXPECT ++ ".", try state.line(arena, ""));
    // A failed verification with a Lua form: the line reruns that call, not the default.
    try state.step(arena, .{
        .kind = .verify,
        .failed = true,
        .key = "t",
        .loc = "src/b.zig:9",
        .call = "tests{names={\"b\"}}",
    });
    try testing.expectEqualStrings("The verification failed at src/b.zig:9 after the edits of " ++
        "src/b.zig. Next, one call: fix from this output, then rerun the same verification " ++
        "and the wider one only if it passes:\n<the fix>\nlocal r = tests{names={\"b\"}}\n" ++
        "if not r.ok then text(r) return end\n" ++ WHY ++ WHY_EXPECT ++ ".", try state.line(
        arena,
        "",
    ));
    for ([_][]const u8{ "a.zig", "c.zig", "d.zig" }) |path|
        try state.step(arena, .{ .kind = .mutation, .path = path });
    try state.step(arena, .{ .kind = .verify, .key = "k" });
    try testing.expectEqualStrings("A verification passed after the last edit of d.zig and 3 " ++
        "more. If it covers the request, answer; else run the one that does, once.", try state.line(
        arena,
        "",
    ));
    try state.read_done(arena, &.{"Plan.\nDone when: `zig build test -Dfilter=b`."});
    try testing.expectEqualStrings("zig build test -Dfilter=b", state.done_call);
    try state.step(arena, .{ .kind = .mutation });
    try state.step(arena, .{ .kind = .verify, .key = "k", .text = "zig build test  -Dfilter=b" });
    try testing.expectEqualStrings("Done: zig build test -Dfilter=b passed after the last edit " ++
        "of src/b.zig, a.zig, c.zig and 1 more, and files a command changed. Next: the steps " ++
        "the request still asks for, then answer; a wider run repeats a passed check and " ++
        "costs a round trip.", try state.line(arena, ""));
}

test "guide phase: a done line names a call, never prose" {
    try testing.expectEqualStrings(
        "check{paths={\"src\"}}",
        done_call("Done when: check{paths={\"src\"}} passes and more"),
    );
    try testing.expectEqualStrings(
        "tests{names={\"a(\"}}",
        done_call("x\nDone when: tests{names={\"a(\"}}\ny"),
    );
    try testing.expectEqualStrings("make test", done_call("Done when: `make test.`"));
    try testing.expectEqualStrings("", done_call("Done when: the coord tests pass"));
    try testing.expectEqualStrings("", done_call("Done when: check{paths="));
    try testing.expectEqualStrings("", done_call("no line"));
}

test "guide phase: ops of edits, shell commands and checks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const edit = try op_of(arena, "/p", "edit", "{\"path\":\"/p/./src/a.zig\"}", false);
    try testing.expectEqual(OpKind.mutation, edit.kind);
    try testing.expectEqualStrings("src/a.zig", edit.path);
    try testing.expectEqual(
        OpKind.other,
        (try op_of(arena, "/p", "edit", "{\"path\":\"src/a.zig\"}", true)).kind,
    );
    try testing.expectEqual(
        OpKind.other,
        (try op_of(arena, "/p", "write", "{\"path\":\"/tmp/a.zig\"}", false)).kind,
    );
    const bash = try op_of(arena, "/p", "bash", "{\"command\":\"make -C /p/src\"}", true);
    try testing.expect(bash.kind == .verify and bash.failed);
    try testing.expectEqualStrings("bash make -C /p/src", bash.key);
    try testing.expectEqualStrings("make -C src", bash.scope);
    // A passing pipeline says nothing of the stage that verifies; a failing one still fails.
    try testing.expectEqual(
        OpKind.other,
        (try op_of(arena, "/p", "bash", "{\"command\":\"make | tail\"}", false)).kind,
    );
    try testing.expectEqual(
        OpKind.verify,
        (try op_of(arena, "/p", "bash", "{\"command\":\"make || true\"}", false)).kind,
    );
    try testing.expectEqual(
        OpKind.verify,
        (try op_of(
            arena,
            "/p",
            "bash",
            "{\"command\":\"set -o pipefail; make | tail\"}",
            false,
        )).kind,
    );
    try testing.expectEqual(
        OpKind.verify,
        (try op_of(arena, "/p", "bash", "{\"command\":\"grep 'a|b' x\"}", false)).kind,
    );
    try testing.expect((try op_of(arena, "/p", "check", "{}", false)).compile);
    try testing.expectEqual(OpKind.other, (try op_of(arena, "/p", "read", "{}", true)).kind);
    // reference: src/agent_core/guide.odin:472
    // test_run gives the empty op: the bash run after it is the declared verification.
    const empty = try op_of(arena, "/p", "test_run", "{\"action\":\"command\"}", false);
    try testing.expect(empty.kind == .other and !empty.shell and !empty.declared);
    // The gate start verifies nothing. A direct job lookup is still a shell verification.
    try testing.expectEqual(OpKind.other, (try op_of(arena, "/p", "bash", "{\"command\":\"echo '" ++
        helpers.GATE_MARK ++ " 1 command - build'\"}", false)).kind);
    try testing.expectEqual(
        OpKind.verify,
        (try op_of(arena, "/p", "bash", "{\"job\":\"g1\"}", false)).kind,
    );
    // A gate job that still runs verifies nothing yet; an ended one is the gate.
    try testing.expectEqual(
        OpKind.other,
        (try op_of(arena, "/p", "gate", "{\"running\":true}", false)).kind,
    );
    const gate = try op_of(arena, "/p", "gate", "{}", true);
    try testing.expect(gate.kind == .verify and gate.declared and gate.failed);
    try testing.expectEqualStrings("gate{}", gate.call);
    // Heredoc body lines are data, not commands: neither a failed verify nor a cwd mutation.
    const heredoc_fail = try op_of(
        arena,
        "/p",
        "bash",
        "{\"command\":\"cat <<EOF\\nmake test\\nEOF\"}",
        true,
    );
    try testing.expectEqual(OpKind.other, heredoc_fail.kind);
    try testing.expect(!heredoc_fail.shell);
    const heredoc_tabs = try op_of(
        arena,
        "/p",
        "bash",
        "{\"command\":\"cat <<-EOF\\n\\tplain text\\n\\tEOF\"}",
        false,
    );
    try testing.expect(!heredoc_tabs.shell);
}

test "guide phase: the first location is a file under the folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.zig", .data = "x\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const text = try arena.print(
        "error at none.zig:3\n{s}/src/a.zig:12:5: error: x\nsrc/a.zig:2",
        .{cwd},
    );
    try testing.expectEqualStrings(
        "src/a.zig:12",
        try first_location(arena, testing.io, text, cwd),
    );
    try testing.expectEqualStrings(
        "src/a.zig:7",
        try first_location(arena, testing.io, "panic (src/a.zig(7): no", cwd),
    );
    try testing.expectEqualStrings(
        "",
        try first_location(arena, testing.io, CONTEXT_HEAD ++ "\nsrc/a.zig:1", cwd),
    );
    try testing.expectEqualStrings(
        "",
        try first_location(arena, testing.io, "../a.zig:1 src/a.zig:0", cwd),
    );
}

// reference: src/agent_core/guide_test.odin:398
test "guide phase: the filled values: the done call as written, the failure's place, the files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .init(testing.allocator);
    defer state.deinit();
    state.expect = false;
    state.mutated = true;
    state.phase = .changed;
    for ([_][]const u8{ "src/a.odin", "src/b.odin", "src/c.odin", "src/d.odin", "src/e.odin" }) |f|
        try state.changed.append(testing.allocator, try testing.allocator.dupe(u8, f));
    try state.set(&state.done_call, "tests{packages={\"src/llm\"}, names={\"test_x\"}}");
    var line = try state.line(arena, "");
    try testing.expectStringStartsWith(line, "Changed since the last verification: src/a.odin, " ++
        "src/b.odin, src/c.odin and 2 more.");
    try testing.expect(std.mem.find(u8, line, "\nlocal r = tests{packages={\"src/llm\"}, " ++
        "names={\"test_x\"}}\n") != null);
    state.phase = .failed;
    try state.set(&state.fail_loc, "src/a.odin:12");
    line = try state.line(arena, "");
    try testing.expectStringStartsWith(line, "The verification failed at src/a.odin:12 after " ++
        "the edits of src/a.odin");
    try testing.expect(std.mem.find(u8, line, "if not r.ok then text(r) return end") != null);
    state.phase = .done;
    try testing.expectStringStartsWith(try state.line(arena, ""), "Done: tests{packages=" ++
        "{\"src/llm\"}, names={\"test_x\"}} passed after the last edit of");
    state.phase = .checked;
    try testing.expectStringStartsWith(
        try state.line(arena, ""),
        "A verification passed after the last edit of src/a.odin",
    );
    state.unknown = true;
    try state.set(&state.done_call, "");
    // The Explore line is the same at each firing.
    state.phase = .explore;
    try testing.expectEqualStrings(TEXT.get(.explore), try state.line(arena, ""));
    try testing.expectEqualStrings(TEXT.get(.explore), try state.line(arena, ""));
    state.phase = .done;
    try testing.expect(std.mem.find(u8, try state.line(arena, ""), "a declared check that " ++
        "covers the changed files passed after the last edit of src/a.odin, src/b.odin, " ++
        "src/c.odin and 2 more, and files a command changed.") != null);
}

// reference: src/agent_core/guide_test.odin:430
test "guide phase: only a call-shaped done line becomes the verify snippet; prose the default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prose = "Done when: the coord tests (with new assertions for the 3 fixes) and payload " ++
        "tests pass";
    try testing.expectEqualStrings("", done_call(prose));
    try testing.expectEqualStrings(
        "tests{packages={\"src/llm\"}}",
        done_call("Done when: `tests{packages={\"src/llm\"}}` passes."),
    );
    try testing.expectEqualStrings(
        "tests{packages={\"src\"}, names={\"test_x\"}}",
        done_call("Plan.\nDone when: tests{packages={\"src\"}, names={\"test_x\"}}\nmore"),
    );
    try testing.expectEqualStrings(
        "check{paths={\"a}\"}}",
        done_call("Done when: check{paths={\"a}\"}} passes"),
    );
    try testing.expectEqualStrings("run(x)", done_call("Done when: run(x)."));
    try testing.expectEqualStrings("", done_call("Done when: tests{unclosed"));
    var state: State = .init(testing.allocator);
    defer state.deinit();
    state.expect = false;
    state.phase = .changed;
    try state.changed.append(testing.allocator, try testing.allocator.dupe(u8, "src/a.odin"));
    try state.set(&state.done_call, done_call(prose));
    // No checks.json: no tests{} runner.
    try testing.expect(std.mem.find(u8, try state.line(arena, ""), "\nlocal r = steps{{\"tests\", " ++
        "\"<the project's test command>\"}}\n") != null);
}

test "guide phase: shell command in Done when never emits bare invalid Lua" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Backticked shell command in Done when wraps in run{cmd=...} for both changed and failed.
    var state: State = .init(testing.allocator);
    defer state.deinit();
    state.expect = false;
    try state.read_done(arena, &.{"Done when: `zig build check -Dui=none`"});
    try state.step(arena, .{ .kind = .mutation, .path = "server/src/a.zig" });
    const changed_line = try state.line(arena, "");
    try testing.expect(std.mem.find(u8, changed_line, "local r = zig build") == null);
    try testing.expect(std.mem.find(
        u8,
        changed_line,
        "\nlocal r = run{cmd=\"zig build check -Dui=none\"}\n",
    ) != null);

    try state.step(arena, .{
        .kind = .verify,
        .failed = true,
        .key = "bash zig build check -Dui=none",
        .loc = "server/src/a.zig:10",
    });
    const failed_line = try state.line(arena, "");
    try testing.expect(std.mem.find(u8, failed_line, "local r = zig build") == null);
    try testing.expect(std.mem.find(
        u8,
        failed_line,
        "\nlocal r = run{cmd=\"zig build check -Dui=none\"}\n",
    ) != null);

    // 2. Shell command with flags and quotes escapes properly inside run{cmd="..."}.
    try state.read_done(
        arena,
        &.{"Done when: `zig build test_server -Dui=none -Dfilter=\"guide phase\"`"},
    );
    const quoted_line = try state.line(arena, "");
    try testing.expect(std.mem.find(u8, quoted_line, "local r = zig build") == null);
    try testing.expect(std.mem.find(
        u8,
        quoted_line,
        "\nlocal r = run{cmd=\"zig build test_server -Dui=none -Dfilter=\\\"guide phase\\\"\"}\n",
    ) != null);

    // 3. Unbackticked shell command in Done when falls back to the valid Lua default.
    var plain: State = .init(testing.allocator);
    defer plain.deinit();
    plain.expect = false;
    try plain.read_done(arena, &.{"Done when: zig build check -Dui=none"});
    try plain.step(arena, .{ .kind = .mutation, .path = "server/src/a.zig" });
    const plain_line = try plain.line(arena, "");
    try testing.expect(std.mem.find(u8, plain_line, "local r = zig build") == null);
    try testing.expect(std.mem.find(
        u8,
        plain_line,
        "\nlocal r = steps{{\"tests\", \"<the project's test command>\"}}\n",
    ) != null);

    // 4. Mismatched delimiter pairs are rejected as invalid Lua calls.
    try testing.expect(!is_lua_call("foo{)"));
    try testing.expect(!is_lua_call("foo(}"));
    try testing.expect(!is_lua_call("tests{(a}}"));
    try testing.expect(is_lua_call("tests({a})"));
}
