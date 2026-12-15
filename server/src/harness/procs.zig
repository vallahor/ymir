//! The process thread of the harness: it starts every shell, background job and check command,
//! reads their output, enforces their time limits and ends them on a cancel. The loop and the
//! children belong to this one thread; callers hand it requests through slots and wait on each
//! slot's event.
//!
//! Every shell starts through the sandbox layer (`guard.prepare`) with a profile of the harness,
//! so the policy's deny paths and the network proxy apply. On POSIX a `Streams.split` command
//! runs in a pooled shell: a bash started under its profile that reads command after command on
//! stdin. A call takes the idle pooled shell of its profile that came back last; the shell goes
//! back to the pool after the command unless the command left processes behind. Other commands
//! get a bash that waits on a socket for its one command. Each shell, job and pooled command runs
//! in its own process group, so a cancel ends the whole group. Windows starts Git Bash per call,
//! with captured pipes.
//!
//! A command keeps stderr apart from stdout (`Streams.split`) or in the same output, in write
//! order (`Streams.merged`). On POSIX the shell also reports the folder the command ended in.

const Procs = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;
const Token = Loop.Token;
const TimerId = Loop.TimerId;
const Clock = @import("../clock.zig").Clock;
const process = @import("../process/root.zig");
const Child = process.Child;
const End = process.Child.End;
const guard_module = @import("../sandbox/guard.zig");
const Guard = guard_module.Guard;
const Capabilities = guard_module.Capabilities;
const Profile = @import("../sandbox/profile.zig");
const proxy_module = @import("../sandbox/proxy.zig");
const Proxy = proxy_module;
const fd_module = @import("../loop/fd.zig");
const outcome = @import("outcome.zig");
const cap = @import("cap.zig");
const CleanScanner = @import("model_text.zig").CleanScanner;
const secret_mask = @import("../agent/secret_mask.zig");
const vault_redact = @import("../vault/redact.zig");
const status = @import("status.zig");
const build_gate_module = @import("build_gate.zig");
pub const group_records = @import("../process/group_records.zig");
const proc_stacks = @import("../platform/proc_stacks.zig");
const proc_tree = @import("../process/proc_tree.zig");
const spill_file = @import("spill.zig");

gpa: std.mem.Allocator,
io: Io,
clock: Clock,
guard: Guard,
profiles: []const ?Profile,
/// Points into the harness that owns both; the harness does not move (it is allocated
/// once) and outlives this thread.
proxy: ?*Proxy,
root: []const u8,
status_owner: status.Owner,
records_dir: []const u8,
/// Read by the process thread only; `set_env` hands a new one through `env_next`.
env: []const []const u8,
/// The environment of the next shells, set under `mutex`; null: no change waits.
env_next: ?[]const []const u8 = null,
/// The environments `set_env` made; they live until `deinit` (changes are rare).
env_memory: std.heap.ArenaAllocator,
spill_dir: []const u8,
/// See `Options.scratch`.
scratch: []const u8 = "",
/// See `Options.build_gate`.
build_gate: build_gate_module.Config = .{},
spill_run: u64,
spill_number: u64 = 0,
secrets: ?*secret_mask.Known,
redactor: ?*const vault_redact.Redactor = null,
subagent_output: bool,
bash: []const u8,
shell_kind: ShellKind,
powershell_version: PowerShellVersion,
accepted: Capabilities,
self_exe: []const u8,
warm: bool,
sandbox: ?SandboxSwitch,
allow_inherited_sandbox: bool,
/// The sandbox state of the last model command (`Request.track_sandbox`), under `mutex`;
/// null: none yet.
sandbox_last: ?bool = null,
warm_failures: u32 = 0,
/// The order of the pooled shells that came back; under `mutex`.
pool_order: u64 = 0,
/// Changes when a new environment is in force: a pooled shell with another one stops.
env_generation: u32 = 0,
/// The profiles of the next shells, set under `mutex`; null: no change waits.
profiles_next: ?ProfileSet = null,
/// Changes when new profiles are in force: a pooled shell of older ones stops.
profile_generation: u32 = 0,
warm_profile: u8 = 0,
warm_plain: bool = false,
job_counter: u32 = 0,
/// The ended jobs a call read, so a later read of the same job still answers; a ring.
records: [RECORDS_MAX]JobRecord = @splat(.{}),
records_next: u32 = 0,

loop: Loop = undefined,
// Only the loop thread transfers or releases group handles. Readers hold `mutex`.
groups: [GROUPS_MAX]?RetainedGroup = @splat(null),
group_files: [GROUPS_MAX]?group_records.Record = @splat(null),
retired: [READER_SETS_MAX]std.EnumArray(Channel, Fd) = @splat(.initFill(-1)),
thread: ?std.Thread = null,
ready: Io.Event = .unset,
start_failed: bool = false,
quit: std.atomic.Value(bool) = .init(false),
mutex: Io.Mutex = .init,
external_epoch: u64 = 0,
slots: [TOTAL_SLOTS]Slot = @splat(.{}),

const IS_WINDOWS = builtin.os.tag == .windows;
const Fd = if (IS_WINDOWS) i32 else std.c.fd_t;

const RetainedGroup = struct {
    handle: Child.Group,
    /// A Linux pidfd does not carry the group number in the handle value.
    number: i32,
    /// Non-null for a pooled shell. Its numeric cleanup handle grants no access.
    pool_members: ?proc_stacks.GroupMembers = null,
};

/// The most shells, jobs and warm shells at once.
pub const SLOTS_MAX: u32 = 16;
const MODEL_POOL_MAX: usize = 6;
const TOTAL_SLOTS = SLOTS_MAX + @import("harness.zig").CALLS_MAX;
/// The most background jobs at once; the rest of the slots stay for calls.
pub const JOBS_MAX: u32 = 8;
const GROUPS_MAX: u32 = 64;
/// At most three retired descriptors per set, independent of retained process groups.
const READER_SETS_MAX: u32 = 64;
/// The most profiles one harness keeps warm shells for.
pub const PROFILES_MAX: u32 = 4;
/// The ended jobs whose records stay readable; the oldest goes first.
pub const RECORDS_MAX: u32 = 32;
/// The most job numbers a session can read at once: its slots and its records.
pub const JOB_NUMBERS_MAX: u32 = SLOTS_MAX + RECORDS_MAX;
/// The longest output file path a job record keeps.
const RECORD_PATH_MAX: u32 = 1024;
/// The polls of `job_start` (POLL_START_MS each) before it reads the job as it is.
const JOB_START_POLLS: u32 = 2000;
const POLL_START_MS = 5;
/// The longest command.
pub const COMMAND_MAX: u32 = 64 * 1024;
/// Output bytes kept in memory; past them the output goes to a spill file. A text up to the
/// tool cap stays whole in memory.
pub const HEAD_MAX: u32 = cap.CAP;
/// The last output bytes kept in memory, for the end of a cut output.
pub const TAIL_MAX: u32 = cap.CAP;
/// The most bytes one spill file gets; the rest is counted, not kept. A bound on the disk one
/// runaway command can fill.
pub const SPILL_MAX: u64 = 256 << 20;

comptime {
    // A cut keeps CAP_HEAD bytes of the head and the rest of CAP, plus one byte, of the tail.
    assert(HEAD_MAX >= cap.CAP_HEAD);
    assert(TAIL_MAX > cap.CAP - cap.CAP_HEAD);
}
/// The longest a wait with no limit of its own lasts: the longest command time limit (the bash
/// tool's 3,600 s) and a minute for the kill and the drain. A command still running then has a
/// stuck watcher; the wait asks a kill and gives up.
pub const WAIT_NS_MAX: u64 = (3600 + 60) * std.time.ns_per_s;
/// A cancel asks the group to stop, then kills it after this.
const GRACE_NS: u64 = 500 * std.time.ns_per_ms;
/// After the shell's exit, its output is read for at most this long.
const DRAIN_NS: u64 = 200 * std.time.ns_per_ms;
/// After a fresh shell leader exits with an open `eof_group`, wait at most this long
/// with no new bytes before closing leaked descriptors and ending the orphaned group.
const EOF_DRAIN_IDLE_NS: u64 = 2 * std.time.ns_per_s;
/// Hard upper bound on post-exit `eof_group` draining even if a descendant keeps writing.
const EOF_DRAIN_MAX_NS: u64 = 5 * std.time.ns_per_s;
/// A command write to a warm shell gives up after this.
const SEND_TIMEOUT_S = 5;
const SEND_ATTEMPTS_MAX: u32 = 2;
/// Consecutive failed warm starts after which no more warm shells start.
const WARM_FAILURES_MAX: u32 = 3;
/// A caller's wait checks its stop flag this often.
const POLL_MS = 20;
const READ_CHUNK = 64 * 1024;
/// The longest folder a command reports it ended in; a longer one counts as unknown.
const CWD_MAX: u32 = 4096;

const PARTS: Token = 8;
const PART_TIMER: Token = 4;
/// The first token part of the shell's channels, one part per `Channel`.
const PART_CHANNEL: Token = 5;
const TOKEN_WAKE: Token = TOTAL_SLOTS * PARTS;

comptime {
    assert(process.Child.TOKEN_SPAN <= PART_TIMER);
    assert(PART_CHANNEL + std.enums.values(Channel).len <= PARTS);
    assert(HEAD_MAX <= TAIL_MAX);
}

/// The script of a warm shell. It enters the root by its name (`$1`), so `$PWD` keeps the
/// root's own form, not the one with links resolved. Then it reads two fields from the socket,
/// each up to a NUL: the `Streams` word and the command. `merged` sends stderr to the socket
/// too, in write order. The command runs with no stdin and without fd 3; at the shell's exit a
/// trap writes `$PWD` to fd 3: the folder the command ended in. The shell's exit code is the
/// command's. A `split` command (the model's) runs after 6 newlines and one per line of its
/// own: bash then names an error's line as a new pool shell of the reference does, which
/// feeds 5 lines before the command and evaluates it on the line after the command's last.
const WARM_SCRIPT = "cd -- \"$1\" || exit 125; set --; " ++
    "IFS= read -r -d '' __ymir_streams || exit 125; IFS= read -r -d '' __ymir_command || exit " ++
    "125; " ++
    "exec </dev/null; [ \"$__ymir_streams\" = split ] || exec 2>&1; " ++
    "trap 'printf %s \"$PWD\" 2>/dev/null >&3' EXIT; __ymir_pad=; " ++
    "if [ \"$__ymir_streams\" = split ]; then __ymir_pad=\"${__ymir_command//[!$'\\n']/}\"; " ++
    "__ymir_pad=$'\\n\\n\\n\\n\\n\\n'$__ymir_pad; fi; " ++
    "eval \"$__ymir_pad$__ymir_command\" 3>&-";

/// What a pooled shell gets at its start: job control (each command a process group of its own)
/// and the editor and pager settings, so that no command waits on an editor or a pager.
const POOL_START = "set -m\n" ++ SHELL_ENV;
const SHELL_ENV = "export GIT_EDITOR=true EDITOR=true VISUAL=true PAGER=cat GIT_PAGER=cat " ++
    "GIT_TERMINAL_PROMPT=0\n";
/// The start of a marker that a pooled shell writes after a command: then the kind, the call's
/// token, a space, the value and `\x1e`. Kinds: `E` (the exit code, on stdout and on stderr),
/// `P` (the folder, stderr), `B` (the job's pid, stderr) and `J` (the job's group outlived the
/// command, stderr). The bytes from the first marker on are not the command's.
const MARK = "\x1eYMIR";
const POOL_TOKEN_LEN = 16;
/// The idle pooled shells of one profile that stay; a shell that comes back past them stops.
const POOL_WARM: u32 = 2;
/// After a kill, a pooled shell writes its markers within this time, or it is replaced.
const SHELL_GRACE_NS: u64 = 2 * std.time.ns_per_s;
/// The unparsed marker bytes of one stream: the longest marker is `P` with a folder.
const MARKS_MAX: u32 = CWD_MAX + 64;
/// The most markers one read can carry.
const MARKS_PER_READ_MAX: u32 = 64;

// The socket holds the command until the process thread records the group identity.
const FRESH_SCRIPT = "IFS= read -r -d '' streams && IFS= read -r -d '' cmd || exit 125; " ++
    "exec 2>&1 3>&- </dev/null; exec \"$0\" -c '" ++ SHELL_ENV ++ "'\"$cmd\"";

pub const SlotId = enum(u32) { _ };
pub const Stop = outcome.Stop;

/// Where a command's stderr goes: into the one output with stdout, in write order (checks and
/// background jobs), or into an output of its own (the bash tool's command, whose text shows a
/// `[stderr]` part).
pub const Streams = enum { merged, split };

/// The channels of a POSIX shell to the thread: the socket (the command in, stdout out), the
/// stderr pipe and the pipe that carries the folder the command ended in.
const Channel = enum(u8) { socket, err, cwd };

pub const Request = struct {
    command: []const u8,
    /// A test whose caller compares the project file state before and after the run.
    tracked_test: bool = false,
    /// A shell-quoted export before the command; not part of its size limit.
    status_export: []const u8 = "",
    add_stderr: bool = false,
    direct: bool = false,
    /// Index into the harness profiles.
    profile: u8 = 0,
    /// 0: no limit.
    timeout_ns: u64 = 0,
    /// A job's output is always merged: its file gets every byte in write order.
    job: bool = false,
    streams: Streams = .merged,
    /// Keep the foreground shell group until this owner ends. POSIX only.
    keep_group: bool = false,
    /// A plain child of the server: no sandbox profile, no proxy token, no warm shell.
    plain: bool = false,
    /// A model's bash command: it records the sandbox state, and its result gets the change
    /// since the last such command (`Finished.change`).
    track_sandbox: bool = false,
    /// The id of the tool call: the first part of its spill file name. "": `call`.
    call_id: []const u8 = "",
};

/// A spill file's name part from a call id (`spill.Name`); `open_spill` adds the time and a
/// counter.
const SpillName = @import("spill.zig").Name;

/// The sandbox state changed since the last model command: the new state and the commands and
/// jobs still running under the old one.
pub const SandboxChange = struct {
    on: bool,
    net: Profile.NetMode,
    old: u32,
};

pub const RequestError = error{ Busy, TooManyJobs, CommandTooLong, BadCommand };

/// One change of the shells' environment: `value` null unsets `name`.
pub const EnvChange = struct { name: []const u8, value: ?[]const u8 };

const Phase = enum(u8) {
    free,
    /// The thread is starting a warm shell here.
    warming,
    /// A warm shell waits for a command.
    warm,
    /// A caller put a command here: start a shell for it.
    start_pending,
    /// A caller put a command in a warm shell: send it.
    command_pending,
    running,
    /// The program ended; a caller takes the result.
    ended,
    /// The caller took the result: the thread frees the slot.
    releasing,
};

/// What a script would see if a stream fit in memory. The prefix has at most OUT_MAX bytes
/// plus one character of lookahead for the cut at a UTF-8 boundary.
pub const CleanText = struct {
    head: []const u8,
    tail: []const u8,
    diagnostics: []const u8,
    bytes: u64,
    newlines: u64,
    ends_line: bool,
    binary: bool,
    display: ?cap.Parts = null,
};

/// Keep the shortened stream separately; structured results still use the absolute paths.
const Relative = struct {
    pending: std.ArrayList(u8) = .empty,
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    total: u64 = 0,
    newlines: u64 = 0,
    in_token: bool = false,

    fn keep(r: *Relative, gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!void {
        const n = @min(cap.OUT_MAX + 4 - r.head.items.len, bytes.len);
        try r.head.appendSlice(gpa, bytes[0..n]);
        keep_tail(&r.tail, gpa, bytes);
        r.total += bytes.len;
        r.newlines += std.mem.count(u8, bytes, "\n");
    }

    fn feed(
        r: *Relative,
        gpa: std.mem.Allocator,
        root: []const u8,
        part: []const u8,
        final: bool,
    ) std.mem.Allocator.Error!void {
        // One capture read plus the root and two lookahead bytes, not the whole stream.
        try r.pending.appendSlice(gpa, part);
        const bytes = r.pending.items;
        var at: usize = 0;
        var from: usize = 0;
        while (at < bytes.len) {
            if (!r.in_token and bytes[at] == '/') {
                const rest = bytes[at..];
                const n = @min(root.len, rest.len);
                if (std.mem.eql(u8, rest[0..n], root[0..n])) {
                    if (!final and rest.len < root.len + 2) break;
                    if (rest.len >= root.len + 2 and rest[root.len] == '/' and
                        rest[root.len + 1] != '/' and in_path(rest[root.len + 1]))
                    {
                        try r.keep(gpa, bytes[from..at]);
                        at += root.len + 1;
                        from = at;
                        r.in_token = true;
                        continue;
                    }
                }
            }
            r.in_token = in_path(bytes[at]);
            at += 1;
        }
        try r.keep(gpa, bytes[from..at]);
        const left = bytes.len - at;
        @memmove(bytes[0..left], bytes[at..]);
        r.pending.shrinkRetainingCapacity(left);
    }
};

pub fn in_path(byte: u8) bool {
    return switch (byte) {
        '/', '.', '_', '-', '~', '+', '@', '0'...'9', 'a'...'z', 'A'...'Z', 0x80...0xFF => true,
        else => false,
    };
}

const CleanCapture = struct {
    scanner: CleanScanner = .{},
    tail: std.ArrayList(u8) = .empty,
    diagnostics: @import("bash_known.zig").DiagnosticLines = .{},
    head: std.ArrayList(u8) = .empty,
    bytes: u64 = 0,
    newlines: u64 = 0,
    ends_line: bool = false,
    failed: bool = false,

    relative: ?Relative = null,

    fn feed(capture: *CleanCapture, procs: *Procs, raw: []const u8, final: bool) void {
        const gpa = procs.gpa;
        const root = std.mem.trimEnd(u8, procs.root, "/");
        var rest = raw;
        while (capture.scanner.next(&rest, final)) |part| {
            if (capture.relative) |*r| r.feed(gpa, root, part, false) catch {
                capture.failed = true;
            };
            keep_tail(&capture.tail, gpa, part);
            capture.diagnostics.feed(gpa, part, false) catch {
                capture.failed = true;
            };
            const room = cap.OUT_MAX + 4 - capture.head.items.len;
            capture.head.appendSlice(gpa, part[0..@min(room, part.len)]) catch {
                capture.failed = true;
            };
            capture.bytes += part.len;
            capture.newlines += std.mem.count(u8, part, "\n");
            capture.ends_line = part[part.len - 1] == '\n';
        }
        if (final) if (capture.relative) |*r| r.feed(gpa, root, "", true) catch {
            capture.failed = true;
        };
        if (final) capture.diagnostics.feed(gpa, "", true) catch {
            capture.failed = true;
        };
    }
};

/// One command's output: the first bytes in memory, then a spill file; always the last bytes.
const Output = struct {
    head: std.ArrayList(u8) = .empty,
    tail: std.ArrayList(u8) = .empty,
    total: u64 = 0,
    /// The '\n' bytes of the whole output.
    newlines: u64 = 0,
    spill_file: ?Io.File = null,
    spill_path: std.ArrayList(u8) = .empty,
    spill_written: u64 = 0,
    spill_incomplete: bool = false,
    clean: ?CleanCapture = null,
    direct: bool = false,
    /// The call id part of the spill file name.
    spill_name: SpillName = .of(""),
    /// The spill file gets the output with its secrets masked, also one split between reads.
    mask: secret_mask.FileMask = .{},
    /// Optional Vault Layer 2 streaming redactor applied to pipe chunks before storing/spilling.
    vault_stream: ?vault_redact.StreamRedactor = null,
    /// Fail-closed latch when Vault Layer 2 redaction encounters OOM: never emit unredacted bytes.
    vault_failed: bool = false,
    machine: outcome.Machine = .none,

    const AppendSink = struct {
        output: *Output,
        procs: *Procs,
        writer: Io.Writer,

        const VTABLE: Io.Writer.VTable = .{
            .drain = drain,
        };

        fn init(output: *Output, procs: *Procs) AppendSink {
            return .{
                .output = output,
                .procs = procs,
                .writer = .{
                    .vtable = &VTABLE,
                    .buffer = &.{},
                    .end = 0,
                },
            };
        }

        fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const self: *AppendSink = @fieldParentPtr("writer", w);
            assert(data.len > 0);
            if (w.end > 0) {
                self.output.append_raw(self.procs, w.buffer[0..w.end]);
                w.end = 0;
            }
            var consumed: usize = 0;
            for (data[0 .. data.len - 1]) |slice| {
                self.output.append_raw(self.procs, slice);
                consumed += slice.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                self.output.append_raw(self.procs, last);
                consumed += last.len;
            }
            return consumed;
        }
    };

    fn append(output: *Output, procs: *Procs, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (procs.redactor) |redactor| {
            if (!redactor.is_empty()) {
                if (output.vault_failed) return;
                if (output.vault_stream == null) {
                    output.vault_stream = vault_redact.StreamRedactor.init(
                        procs.gpa,
                        redactor,
                    ) catch {
                        output.vault_failed = true;
                        output.spill_incomplete = true;
                        output.close(procs.io);
                        return;
                    };
                }
                var sink: AppendSink = .init(output, procs);
                output.vault_stream.?.feed(redactor, bytes, &sink.writer) catch {
                    output.vault_failed = true;
                    output.spill_incomplete = true;
                    output.close(procs.io);
                    return;
                };
                return;
            }
        }
        output.append_raw(procs, bytes);
    }

    fn finish_redactor(output: *Output, procs: *Procs) void {
        if (output.vault_stream) |*sr| {
            defer sr.zeroize();
            if (output.vault_failed) return;
            const redactor = procs.redactor orelse return;
            var sink: AppendSink = .init(output, procs);
            sr.finish(redactor, &sink.writer) catch {
                output.vault_failed = true;
                output.spill_incomplete = true;
                output.close(procs.io);
            };
        }
    }

    fn append_raw(output: *Output, procs: *Procs, bytes: []const u8) void {
        if (bytes.len == 0) return;
        // While raw output fits it can be cleaned whole. At the first overflow feed the
        // saved prefix once, then every read, before either the mask or the disk cap.
        if (output.clean == null and output.total + bytes.len > HEAD_MAX) {
            const root = std.mem.trimEnd(u8, procs.root, "/");
            output.clean = .{ .relative = if (output.direct and root.len >= 2 and
                root[0] == '/') .{} else null };
            output.clean.?.feed(procs, output.head.items, false);
        }
        if (output.clean) |*capture| capture.feed(procs, bytes, false);
        output.total += bytes.len;
        output.newlines += std.mem.count(u8, bytes, "\n");
        keep_tail(&output.tail, procs.gpa, bytes);
        const opened = output.spill_file != null or output.spill_path.items.len > 0;
        // The head fills up to HEAD_MAX first; a command's spill file opens only then. A job's
        // file is open from its start and gets every byte.
        const room = HEAD_MAX -| output.head.items.len;
        const first = bytes[0..@min(room, bytes.len)];
        // With no memory the head keeps what it has; the tail and the spill still get the bytes.
        output.head.appendSlice(procs.gpa, first) catch |err| switch (err) {
            error.OutOfMemory => {
                output.spill_incomplete = true;
                if (output.clean == null) output.clean = .{ .failed = true };
            },
        };
        if (opened) return output.spill(procs, bytes);
        if (first.len == bytes.len) return;
        output.open_spill(procs);
        output.spill(procs, bytes[first.len..]);
    }

    fn open_spill(output: *Output, procs: *Procs) void {
        procs.spill_number += 1;
        const now = Io.Timestamp.now(procs.io, .real).nanoseconds;
        const stamp: u64 = @intCast(@max(0, now));
        output.spill_path.print(
            procs.gpa,
            "{s}{c}{s}-{x}.txt",
            .{
                procs.spill_dir,
                std.fs.path.sep,
                output.spill_name.text(),
                stamp +% procs.spill_number,
            },
        ) catch {
            output.spill_incomplete = true;
            return;
        };
        // A missing folder makes the createFile below fail, which marks the spill as lost.
        Io.Dir.cwd().createDirPath(
            procs.io,
            procs.spill_dir,
        ) catch |err| std.log.debug("procs: spill folder: {t}", .{err});
        output.spill_file = Io.Dir.cwd().createFile(
            procs.io,
            output.spill_path.items,
            .{ .permissions = spill_file.FILE_PERMISSIONS },
        ) catch |err| {
            if (err == error.NoSpaceLeft) output.machine = .disk_full;
            output.spill_incomplete = true;
            // A leading '-' marks the spill as lost and keeps the path for the job's report.
            output.spill_path.insert(procs.gpa, 0, '-') catch |insert_err| switch (insert_err) {
                error.OutOfMemory => output.spill_path.clearRetainingCapacity(),
            };
            return;
        };
        output.spill(procs, output.head.items);
    }

    fn spill(output: *Output, procs: *Procs, bytes: []const u8) void {
        output.spill_masked(procs, bytes, false);
    }

    /// Writes `bytes` masked; `final`: the held tail too, at the end of the output.
    fn spill_masked(output: *Output, procs: *Procs, bytes: []const u8, final: bool) void {
        const file = output.spill_file orelse return;
        const room = SPILL_MAX -| output.spill_written;
        if (room == 0) {
            if (bytes.len > 0 or output.mask.kept.items.len > output.mask.from)
                output.spill_incomplete = true;
            return;
        }
        var scratch: std.heap.ArenaAllocator = .init(procs.gpa);
        defer scratch.deinit();
        const masked = output.mask.feed(
            procs.gpa,
            scratch.allocator(),
            bytes,
            procs.secrets,
            final,
        ) catch |err| switch (err) {
            // Unmasked bytes must not reach the file: it ends here, like a failed write.
            error.OutOfMemory => {
                output.spill_incomplete = true;
                file.close(procs.io);
                output.spill_file = null;
                return;
            },
        };
        const keep = masked[0..@intCast(@min(room, masked.len))];
        if (keep.len < masked.len) output.spill_incomplete = true;
        if (keep.len == 0) return;
        file.writeStreamingAll(procs.io, keep) catch |err| {
            if (err == error.NoSpaceLeft) output.machine = .disk_full;
            output.spill_incomplete = true;
            file.close(procs.io);
            output.spill_file = null;
            return;
        };
        output.spill_written += keep.len;
    }

    /// The end of the output: the held tail goes to the spill file, then the file closes.
    fn finish(output: *Output, procs: *Procs) void {
        output.finish_redactor(procs);
        if (output.clean) |*capture| capture.feed(procs, "", true);
        output.spill_masked(procs, "", true);
        output.close(procs.io);
    }

    fn close(output: *Output, io: Io) void {
        if (output.spill_file) |file| file.close(io);
        output.spill_file = null;
    }

    fn deinit(output: *Output, gpa: std.mem.Allocator, io: Io) void {
        output.close(io);
        if (output.clean) |*capture| {
            if (capture.relative) |*r| {
                r.head.deinit(gpa);
                r.tail.deinit(gpa);
                r.pending.deinit(gpa);
            }
            capture.head.deinit(gpa);
            capture.tail.deinit(gpa);
            capture.diagnostics.deinit(gpa);
        }
        if (output.vault_stream) |*sr| sr.deinit(gpa);
        if (output.mask.kept.items.len > 0) std.crypto.secureZero(u8, output.mask.kept.items);
        output.mask.deinit(gpa);
        output.head.deinit(gpa);
        output.tail.deinit(gpa);
        output.spill_path.deinit(gpa);
        output.* = .{};
    }

    fn has_spill(output: *const Output) bool {
        return output.spill_path.items.len > 1 and output.spill_path.items[0] != '-';
    }

    /// The path of a spill file that did not open; "" when none failed.
    fn lost_spill(output: *const Output) []const u8 {
        const path = output.spill_path.items;
        if (path.len > 1 and path[0] == '-') return path[1..];
        return "";
    }

    /// Closes and removes the spill file.
    fn drop_spill(output: *Output, io: Io) void {
        output.close(io);
        if (output.has_spill()) {
            Io.Dir.cwd().deleteFile(
                io,
                output.spill_path.items,
            ) catch |err| std.log.debug("procs: spill remove: {t}", .{err});
        }
        output.spill_path.clearRetainingCapacity();
    }

    /// The spill file of a split command holds both streams as its text shows them: stdout, a
    /// line end when stdout has none, `[stderr]`, then stderr. It is made at the end, when
    /// either stream went past HEAD_MAX; stderr's own spill file is copied in and removed. A
    /// copy that fails leaves no spill file.
    fn join(output: *Output, err: *Output, procs: *Procs) void {
        if (!output.has_spill() and !err.has_spill()) return;
        defer err.drop_spill(procs.io);
        if (err.total == 0) return;
        if (output.spill_path.items.len == 0) output.open_spill(procs);
        if (output.spill_file == null) return;
        if (output.total > 0 and output.tail.items.len > 0 and
            output.tail.items[output.tail.items.len - 1] != '\n') output.spill(procs, "\n");
        output.spill(procs, "[stderr]\n");
        if (!err.has_spill()) {
            if (err.total != err.head.items.len) output.spill_incomplete = true;
            return output.spill(procs, err.head.items);
        }
        // The held tail of stderr's mask goes to its file before the copy.
        err.finish(procs);
        if (err.spill_incomplete) output.spill_incomplete = true;
        const file = Io.Dir.cwd().openFile(procs.io, err.spill_path.items, .{}) catch |open_err| {
            std.log.debug("procs: stderr spill: {t}", .{open_err});
            return output.drop_spill(procs.io);
        };
        defer file.close(procs.io);
        var buffer: [READ_CHUNK]u8 = undefined;
        var offset: u64 = 0;
        // At most SPILL_MAX / READ_CHUNK reads: the file holds at most SPILL_MAX bytes.
        while (offset < err.spill_written) {
            const n = file.readPositionalAll(procs.io, &buffer, offset) catch |read_err| {
                std.log.debug("procs: stderr spill: {t}", .{read_err});
                return output.drop_spill(procs.io);
            };
            if (n == 0) {
                output.spill_incomplete = true;
                break;
            }
            output.spill(procs, buffer[0..n]);
            offset += n;
        }
    }

    /// Moves accumulated stderr bytes into `output` when a running split command becomes a
    /// merged background job: updates `total`, `newlines`, `tail`, and the spill file, then
    /// releases `err`.
    fn merge_err(output: *Output, err: *Output, procs: *Procs) void {
        defer {
            err.drop_spill(procs.io);
            err.deinit(procs.gpa, procs.io);
            err.* = .{};
        }
        err.finish_redactor(procs);
        if (err.total == 0) return;
        output.finish_redactor(procs);
        if (output.vault_stream) |*sr| sr.reset();
        if (output.total > 0 and output.tail.items.len > 0 and
            output.tail.items[output.tail.items.len - 1] != '\n')
        {
            output.append(procs, "\n");
        }
        if (!err.has_spill()) {
            if (err.total != err.head.items.len) output.spill_incomplete = true;
            output.append(procs, err.head.items);
            return;
        }
        err.finish(procs);
        if (err.spill_incomplete) output.spill_incomplete = true;
        const file = Io.Dir.cwd().openFile(procs.io, err.spill_path.items, .{}) catch |open_err| {
            std.log.debug("procs: stderr merge: {t}", .{open_err});
            output.spill_incomplete = true;
            return;
        };
        defer file.close(procs.io);
        var buffer: [READ_CHUNK]u8 = undefined;
        var offset: u64 = 0;
        while (offset < err.spill_written) {
            const n = file.readPositionalAll(procs.io, &buffer, offset) catch |read_err| {
                std.log.debug("procs: stderr merge: {t}", .{read_err});
                output.spill_incomplete = true;
                return;
            };
            if (n == 0) {
                output.spill_incomplete = true;
                break;
            }
            output.append(procs, buffer[0..n]);
            offset += n;
        }
    }

    fn notice_bytes(output: *const Output) []const u8 {
        if (output.total == output.head.items.len) return output.head.items;
        return output.tail.items[output.tail.items.len -| TAIL_MAX..];
    }

    /// The output as `take` gives it, in `arena`.
    fn stream(output: *const Output, arena: std.mem.Allocator) error{OutOfMemory}!Stream {
        const cut = output.total > output.head.items.len;
        const bytes = if (cut)
            output.tail.items[output.tail.items.len -| TAIL_MAX..]
        else
            output.head.items;
        return .{
            .output = try arena.dupe(u8, bytes),
            .head = if (cut) try arena.dupe(u8, output.head.items) else "",
            .total = output.total,
            .newlines = output.newlines,
            .cut = cut,
            .clean = if (output.clean) |*capture| blk: {
                if (capture.failed) return error.OutOfMemory;
                break :blk .{
                    .head = try arena.dupe(u8, capture.head.items),
                    .tail = try arena.dupe(u8, capture.tail.items[capture.tail.items.len -|
                        TAIL_MAX..]),
                    .diagnostics = try arena.dupe(u8, capture.diagnostics.kept.items),
                    .bytes = capture.bytes,
                    .newlines = capture.newlines,
                    .ends_line = capture.ends_line,
                    .binary = capture.scanner.binary(output.total),
                    .display = if (capture.relative) |r| .{
                        .head = try arena.dupe(u8, r.head.items),
                        .tail = try arena.dupe(u8, r.tail.items[r.tail.items.len -| TAIL_MAX..]),
                        .total = r.total,
                        .newlines = r.newlines,
                    } else null,
                };
            } else null,
        };
    }
};

/// A timer that did not start is no timer: the caller then acts at once.
fn timer_or_null(timer: error{ WrongThread, OutOfMemory, TooManyTimers }!TimerId) ?TimerId {
    return timer catch |err| {
        std.log.debug("procs: timer: {t}", .{err});
        return null;
    };
}

/// Keeps the last TAIL_MAX bytes (at most twice that is stored before a shift).
fn keep_tail(tail: *std.ArrayList(u8), gpa: std.mem.Allocator, bytes: []const u8) void {
    const suffix = bytes[bytes.len -| TAIL_MAX..];
    if (tail.items.len + suffix.len > 2 * TAIL_MAX) {
        const drop = tail.items.len + suffix.len - TAIL_MAX;
        if (drop >= tail.items.len) {
            tail.clearRetainingCapacity();
        } else {
            const rest = tail.items.len - drop;
            @memmove(tail.items[0..rest], tail.items[drop..]);
            tail.shrinkRetainingCapacity(rest);
        }
    }
    // With no memory the tail keeps the bytes it has.
    tail.appendSlice(gpa, suffix) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
}

/// One stream of a pooled shell after a command was sent.
const PoolStream = struct {
    /// Before a marker: the last bytes, held back, that can start one. After: the bytes of the
    /// markers not parsed yet.
    marks: [MARKS_MAX]u8 = undefined,
    len: u32 = 0,
    /// A marker came: the later bytes are not the command's.
    marked: bool = false,
    /// The `E` marker came on this stream.
    ended: bool = false,
};

const SETPGID_PREFIX = "/bin/bash: child setpgid (";
const SETPGID_SUFFIX = "): Operation not permitted";

/// Whether `line` is bash's whole note "child setpgid (N to N): Operation not permitted".
fn setpgid_line(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, SETPGID_PREFIX)) return false;
    if (!std.mem.endsWith(u8, line, SETPGID_SUFFIX)) return false;
    if (line.len < SETPGID_PREFIX.len + SETPGID_SUFFIX.len) return false;
    const middle = line[SETPGID_PREFIX.len .. line.len - SETPGID_SUFFIX.len];
    const a, const c = std.mem.cut(u8, middle, " to ") orelse return false;
    if (a.len == 0 or c.len == 0) return false;
    for (a) |byte| if (!std.ascii.isDigit(byte)) return false;
    for (c) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// Whether `line` can be the start of bash's note (`setpgid_line`).
fn setpgid_start(line: []const u8) bool {
    if (line.len <= SETPGID_PREFIX.len) return std.mem.startsWith(u8, SETPGID_PREFIX, line);
    return std.mem.startsWith(u8, line, SETPGID_PREFIX);
}

/// The longest line start that `SetpgidFilter` holds back.
const SETPGID_LINE_MAX = 128;

/// Drops bash's whole note lines (`setpgid_line`) from a stream that comes in reads of any
/// size; every other line passes as it is.
const SetpgidFilter = struct {
    /// The start of the current line, held back while it can still be a note.
    held: [SETPGID_LINE_MAX]u8 = undefined,
    len: u8 = 0,
    /// The current line is not a note: its other bytes pass.
    passing: bool = false,

    /// The next bytes to keep, from `rest` or from the held line; it advances `rest`. The
    /// result is valid until the next call.
    fn next(filter: *SetpgidFilter, rest: *[]const u8) []const u8 {
        if (rest.len == 0) return "";
        if (filter.passing or (filter.len == 0 and rest.*[0] != SETPGID_PREFIX[0])) {
            // Pass ordinary lines together. Splitting each line into text and newline makes
            // the spill path mask and write twice per line while the producer waits to write.
            const end = if (std.mem.find(u8, rest.*, "\n/")) |n| n + 1 else rest.len;
            filter.passing = rest.*[end - 1] != '\n';
            const piece = rest.*[0..end];
            rest.* = rest.*[end..];
            return piece;
        }
        const newline = std.mem.findScalar(u8, rest.*, '\n');
        const part = rest.*[0 .. newline orelse rest.len];
        const held: usize = filter.len;
        filter.len = 0;
        if (held + part.len > SETPGID_LINE_MAX) {
            filter.passing = true;
            return filter.held[0..held];
        }
        @memcpy(filter.held[held..][0..part.len], part);
        const line = filter.held[0 .. held + part.len];
        rest.* = rest.*[part.len..];
        if (newline != null) {
            // The newline goes with a dropped line and passes after a kept one.
            if (setpgid_line(line)) {
                rest.* = rest.*[1..];
                return "";
            }
        } else if (setpgid_start(line)) {
            filter.len = @intCast(line.len);
            return "";
        }
        filter.passing = true;
        return line;
    }

    /// The end of the stream: the held line, unless it is a whole note.
    fn finish(filter: *SetpgidFilter) []const u8 {
        const line = filter.held[0..filter.len];
        filter.len = 0;
        filter.passing = false;
        return if (setpgid_line(line)) "" else line;
    }
};

/// The length of the longest end of `bytes` that is the start of a marker, shorter than one.
fn mark_start_len(bytes: []const u8) usize {
    var n: usize = @min(MARK.len - 1, bytes.len);
    while (n > 0) : (n -= 1) {
        if (std.mem.startsWith(u8, MARK, bytes[bytes.len - n ..])) return n;
    }
    return 0;
}

const Slot = struct {
    group_file: ?group_records.Record = null,
    eof_group: ?Child.Group = null,
    group_full: bool = false,
    add_stderr: bool = false,
    direct: bool = false,
    fresh: bool = false,
    phase: Phase = .free,
    launch_key: u64 = 0,
    profile: u8 = 0,
    job: bool = false,
    /// The build slot of a heavy job (`hold_build_slot`); freed when the program ends.
    build_slot: ?build_gate_module.Slot = null,
    keep_group: bool = false,
    /// See `Request.plain`.
    plain: bool = false,
    job_number: u32 = 0,
    /// A job's command was sent (its output file is open) or the job ended: `job_start`.
    job_sent: std.atomic.Value(bool) = .init(false),
    /// Set by a caller; the thread acts on it.
    cancel: outcome.Stop = .none,
    completion: enum { open, sampling, committed } = .open,
    command: std.ArrayList(u8) = .empty,
    /// Byte offset in `command` where the caller's command starts, after `status_export`.
    command_start: usize = 0,
    timeout_ns: u64 = 0,
    // The thread's side.
    child: Child = undefined,
    child_live: bool = false,
    /// The pid of the live child for a caller (`shell_pid`); 0: none.
    pid: std.atomic.Value(i32) = .init(0),
    streams: Streams = .merged,
    /// The harness's ends of the shell's channels (POSIX); -1: closed.
    fds: std.EnumArray(Channel, Fd) = .initFill(-1),
    timer: ?TimerId = null,
    draining: bool = false,
    eof_drain_deadline_ns: u64 = 0,
    /// stdout; with `Streams.merged` also stderr.
    output: Output = .{},
    /// stderr of a `Streams.split` command.
    err_output: Output = .{},
    /// A subagent's masked stdout and stderr in the order they arrived.
    recovery_tail: std.ArrayList(u8) = .empty,
    /// The bytes of a subagent's stdout and stderr so far, before the mask.
    recovery_bytes: u64 = 0,
    recovery_mask: secret_mask.FileMask = .{},
    recovery_vault: ?vault_redact.StreamRedactor = null,
    recovery_failed: bool = false,
    /// The folder the command ended in, as the shell wrote it; at most CWD_MAX bytes.
    cwd: std.ArrayList(u8) = .empty,
    /// The folder came longer than CWD_MAX: unknown.
    cwd_over: bool = false,
    stop: outcome.Stop = .none,
    missing: Capabilities = .empty,
    inherited_sandbox: bool = false,
    report_inherited_sandbox: bool = false,
    /// The shell runs inside its own profile (not plain, not the outer sandbox, a backend
    /// that wraps it).
    sandboxed: bool = false,
    /// See `Finished.change`.
    sandbox_change: ?SandboxChange = null,
    started_ns: u64 = 0,
    ended_ns: u64 = 0,
    proxy_shell: ?u32 = null,
    proxy_token: [proxy_module.TOKEN_LEN]u8 = undefined,
    /// The end of a start that failed before a child existed.
    failed: ?End = null,
    done: Io.Event = .unset,

    spill_name: SpillName = .of(""),

    /// A shell of the pool (POSIX, `Streams.split`): it runs command after command.
    pooled: bool = false,
    /// When the pooled shell came back idle (`Procs.pool_order`); the last one is lent first.
    idle_order: u64 = 0,
    /// The environment generation the shell started with.
    env_generation: u32 = 0,
    /// The profile generation the shell started with.
    profile_generation: u32 = 0,
    /// The command went to the pooled shell: its output and markers are read.
    pool_sent: bool = false,
    pool_token: [POOL_TOKEN_LEN]u8 = @splat('0'),
    /// stdout, then stderr.
    pool_streams: [2]PoolStream = .{ .{}, .{} },
    /// The exit code in the `E` marker on stdout; null: not yet.
    pool_code: ?u32 = null,
    /// The job's pid (`B` or `J` marker); 0: none.
    pool_job: i32 = 0,
    /// The `J` marker came: the job's group outlived the command.
    pool_job_left: bool = false,
    /// The command was killed: the shell has SHELL_GRACE_NS to write its markers.
    pool_killed: bool = false,
    /// The shell takes another command of its profile.
    pool_keep: bool = false,
    /// The script sent to the pooled shell; it keeps its memory between commands.
    pool_script: std.ArrayList(u8) = .empty,
    /// The identity of the shell's end of its stdout socket (`proc_tree.socket_id`); 0: none.
    pool_socket: u64 = 0,
    /// Takes bash's setpgid notes out of the command's stderr.
    pool_setpgid: SetpgidFilter = .{},

    fn pool_reset(slot: *Slot) void {
        slot.pool_sent = false;
        slot.pool_setpgid = .{};
        slot.pool_streams = .{ .{}, .{} };
        slot.pool_code = null;
        slot.pool_job = 0;
        slot.pool_job_left = false;
        slot.pool_killed = false;
    }

    fn pool_done(slot: *const Slot) bool {
        return slot.pooled and slot.pool_code != null and slot.pool_streams[1].ended;
    }

    /// Keeps the bytes of a pooled shell up to its first marker; parses the markers. The
    /// caller holds the mutex.
    fn pool_feed(slot: *Slot, procs: *Procs, channel: Channel, bytes: []const u8) void {
        // An idle shell's late output is no command's.
        if (slot.phase != .running or !slot.pool_sent) return;
        const k: usize = switch (channel) {
            .socket => 0,
            .err => 1,
            .cwd => return,
        };
        const stream = &slot.pool_streams[k];
        var rest = bytes;
        if (!stream.marked) {
            // The held bytes can start a marker with the first new ones.
            var joint: [2 * MARK.len]u8 = undefined;
            const held = stream.len;
            const first = @min(rest.len, MARK.len);
            @memcpy(joint[0..held], stream.marks[0..held]);
            @memcpy(joint[held..][0..first], rest[0..first]);
            const at_joint = std.mem.find(u8, joint[0 .. held + first], MARK);
            if (at_joint != null and at_joint.? < held) {
                const at = at_joint.?;
                slot.pool_keep_bytes(procs, channel, stream.marks[0..at]);
                std.mem.copyForwards(u8, stream.marks[0..], stream.marks[at..held]);
                stream.len = @intCast(held - at);
                slot.pool_marked(procs, channel);
            } else {
                slot.pool_keep_bytes(procs, channel, stream.marks[0..held]);
                stream.len = 0;
                if (std.mem.find(u8, rest, MARK)) |at| {
                    slot.pool_keep_bytes(procs, channel, rest[0..at]);
                    rest = rest[at..];
                    slot.pool_marked(procs, channel);
                } else {
                    const part = mark_start_len(rest);
                    slot.pool_keep_bytes(procs, channel, rest[0 .. rest.len - part]);
                    @memcpy(stream.marks[0..part], rest[rest.len - part ..]);
                    stream.len = @intCast(part);
                    return;
                }
            }
        }
        for (0..MARKS_PER_READ_MAX) |_| {
            if (rest.len == 0) break;
            const room = MARKS_MAX - stream.len;
            const n = @min(room, rest.len);
            @memcpy(stream.marks[stream.len..][0..n], rest[0..n]);
            stream.len += @intCast(n);
            rest = rest[n..];
            slot.pool_parse(procs, k);
            // A full buffer with no whole marker: bytes between markers, dropped.
            if (stream.len == MARKS_MAX) stream.len = 0;
        }
    }

    /// Keeps a pooled command's bytes; bash's setpgid notes leave its stderr.
    fn pool_keep_bytes(slot: *Slot, procs: *Procs, channel: Channel, bytes: []const u8) void {
        if (channel != .err) return slot.keep(procs, channel, bytes);
        var rest = bytes;
        // Each step takes a byte or ends a held line.
        for (0..2 * bytes.len + 1) |_| {
            if (rest.len == 0) break;
            const piece = slot.pool_setpgid.next(&rest);
            if (piece.len > 0) slot.keep(procs, channel, piece);
        }
    }

    /// The first marker came on `channel`: the command's bytes end there.
    fn pool_marked(slot: *Slot, procs: *Procs, channel: Channel) void {
        const k: usize = if (channel == .err) 1 else 0;
        slot.pool_streams[k].marked = true;
        if (channel != .err) return;
        const last = slot.pool_setpgid.finish();
        if (last.len > 0) slot.keep(procs, channel, last);
    }

    /// The command ended with no marker on a stream (the shell died or was replaced): the
    /// bytes held back on it are the command's; bash's whole note still goes.
    fn pool_flush(slot: *Slot, procs: *Procs) void {
        if (!slot.pooled or !slot.pool_sent) return;
        for ([_]Channel{ .socket, .err }, 0..) |channel, k| {
            const stream = &slot.pool_streams[k];
            if (stream.marked) continue;
            const held = stream.len;
            stream.len = 0;
            slot.pool_keep_bytes(procs, channel, stream.marks[0..held]);
            slot.pool_marked(procs, channel);
        }
    }

    fn pool_parse(slot: *Slot, procs: *Procs, k: usize) void {
        const stream = &slot.pool_streams[k];
        for (0..MARKS_PER_READ_MAX) |_| {
            const buffer = stream.marks[0..stream.len];
            const at = std.mem.find(u8, buffer, MARK) orelse {
                const part = mark_start_len(buffer);
                std.mem.copyForwards(u8, stream.marks[0..], buffer[buffer.len - part ..]);
                stream.len = @intCast(part);
                return;
            };
            const head = at + MARK.len + 1 + POOL_TOKEN_LEN + 1;
            const end = if (buffer.len < head)
                null
            else
                std.mem.findScalar(u8, buffer[head..], 0x1e);
            if (end == null) {
                std.mem.copyForwards(u8, stream.marks[0..], buffer[at..]);
                stream.len = @intCast(buffer.len - at);
                return;
            }
            const kind = buffer[at + MARK.len];
            const token_text = buffer[at + MARK.len + 1 ..][0..POOL_TOKEN_LEN];
            if (std.mem.eql(u8, token_text, &slot.pool_token) and buffer[head - 1] == ' ')
                slot.pool_mark(procs, k, kind, buffer[head..][0..end.?]);
            const next = head + end.? + 1;
            std.mem.copyForwards(u8, stream.marks[0..], buffer[next..]);
            stream.len = @intCast(buffer.len - next);
        }
    }

    fn pool_mark(slot: *Slot, procs: *Procs, k: usize, kind: u8, value: []const u8) void {
        switch (kind) {
            'E' => {
                slot.pool_streams[k].ended = true;
                if (k == 0) slot.pool_code = std.fmt.parseInt(u32, value, 10) catch 255;
            },
            'P' => if (k == 1) {
                slot.cwd.clearRetainingCapacity();
                slot.cwd_over = value.len > CWD_MAX;
                if (!slot.cwd_over) slot.cwd.appendSlice(procs.gpa, value) catch |err| switch (err) {
                    error.OutOfMemory => slot.cwd_over = true,
                };
            },
            'B', 'J' => if (k == 1) {
                slot.pool_job = std.fmt.parseInt(i32, value, 10) catch 0;
                if (kind == 'J') slot.pool_job_left = true;
            },
            else => {},
        }
    }

    fn fail_start(slot: *Slot, reason: process.Child.StartFailure.Reason) void {
        slot.failed = .{ .failed_start = .{ .reason = reason, .code = 0 } };
    }

    fn end_of(slot: *const Slot) End {
        if (slot.failed) |end| return end;
        if (slot.pool_done()) return .{ .exited = slot.pool_code.? };
        return slot.child.end.?;
    }

    fn has_channels(slot: *const Slot) bool {
        for (std.enums.values(Channel)) |channel| {
            if (slot.fds.get(channel) >= 0) return true;
        }
        return false;
    }

    /// Keeps bytes that came on `channel`. The caller holds the mutex.
    fn keep(slot: *Slot, procs: *Procs, channel: Channel, bytes: []const u8) void {
        if (procs.subagent_output and channel != .cwd and !slot.job) {
            slot.recovery_bytes += bytes.len;
        }
        if (procs.subagent_output and channel != .cwd and !slot.job and !slot.recovery_failed) {
            slot.keep_recovery(procs, bytes);
        }
        switch (channel) {
            .socket => slot.output.append(procs, bytes),
            .err => switch (slot.streams) {
                .merged => slot.output.append(procs, bytes),
                .split => slot.err_output.append(procs, bytes),
            },
            .cwd => {
                if (slot.cwd_over) return;
                if (slot.cwd.items.len + bytes.len > CWD_MAX) {
                    slot.cwd_over = true;
                    return;
                }
                slot.cwd.appendSlice(procs.gpa, bytes) catch |err| switch (err) {
                    error.OutOfMemory => slot.cwd_over = true,
                };
            },
        }
    }

    const RecoverySink = struct {
        slot: *Slot,
        procs: *Procs,
        writer: Io.Writer,

        const VTABLE: Io.Writer.VTable = .{
            .drain = drain,
        };

        fn init(slot: *Slot, procs: *Procs) RecoverySink {
            return .{
                .slot = slot,
                .procs = procs,
                .writer = .{
                    .vtable = &VTABLE,
                    .buffer = &.{},
                    .end = 0,
                },
            };
        }

        fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const self: *RecoverySink = @fieldParentPtr("writer", w);
            assert(data.len > 0);
            if (w.end > 0) {
                self.slot.keep_recovery_masked(self.procs, w.buffer[0..w.end]);
                w.end = 0;
            }
            var consumed: usize = 0;
            for (data[0 .. data.len - 1]) |slice| {
                self.slot.keep_recovery_masked(self.procs, slice);
                consumed += slice.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| {
                self.slot.keep_recovery_masked(self.procs, last);
                consumed += last.len;
            }
            return consumed;
        }
    };

    fn keep_recovery(slot: *Slot, procs: *Procs, bytes: []const u8) void {
        if (slot.recovery_failed) return;
        if (procs.redactor) |redactor| {
            if (!redactor.is_empty()) {
                if (slot.recovery_vault == null) {
                    slot.recovery_vault = vault_redact.StreamRedactor.init(
                        procs.gpa,
                        redactor,
                    ) catch {
                        slot.recovery_failed = true;
                        return;
                    };
                }
                var sink: RecoverySink = .init(slot, procs);
                slot.recovery_vault.?.feed(redactor, bytes, &sink.writer) catch {
                    slot.recovery_failed = true;
                };
                return;
            }
        }
        slot.keep_recovery_masked(procs, bytes);
    }

    fn finish_recovery_vault(slot: *Slot, procs: *Procs) void {
        if (slot.recovery_vault) |*rv| {
            defer rv.zeroize();
            if (slot.recovery_failed) return;
            const redactor = procs.redactor orelse return;
            var sink: RecoverySink = .init(slot, procs);
            rv.finish(redactor, &sink.writer) catch {
                slot.recovery_failed = true;
            };
        }
    }

    fn keep_recovery_masked(slot: *Slot, procs: *Procs, bytes: []const u8) void {
        if (slot.recovery_failed) return;
        var scratch: std.heap.ArenaAllocator = .init(procs.gpa);
        defer scratch.deinit();
        const masked = slot.recovery_mask.feed(
            procs.gpa,
            scratch.allocator(),
            bytes,
            procs.secrets,
            false,
        ) catch |err| switch (err) {
            error.OutOfMemory => skipped: {
                slot.recovery_failed = true;
                break :skipped "";
            },
        };
        if (masked.len > 0) keep_tail(&slot.recovery_tail, procs.gpa, masked);
    }
};

/// One output stream of a finished command. Texts are in the arena of `take`.
pub const Stream = struct {
    /// The whole stream when it fit in memory; else its last bytes.
    output: []const u8 = "",
    /// When `cut`: the first bytes; else empty.
    head: []const u8 = "",
    /// Every byte of the stream.
    total: u64 = 0,
    /// The '\n' bytes of the whole stream.
    newlines: u64 = 0,
    /// `output` is not the whole stream.
    cut: bool = false,
    clean: ?CleanText = null,
};

/// What a finished command left. Texts are in the arena of `take`.
pub const Finished = struct {
    group_full: bool = false,
    fresh: bool = false,
    /// The command ran in a pooled shell (a model slot below `MODEL_POOL_MAX`).
    pooled: bool = false,
    end: End,
    stop: outcome.Stop,
    machine: outcome.Machine,
    /// The capabilities the sandbox lacked when it refused the start; empty otherwise.
    missing: Capabilities,
    /// This foreground command gives the process-wide notice about the outer sandbox.
    inherited_sandbox: bool = false,
    /// The index of the profile the command ran inside; null: it ran outside a sandbox.
    sandbox: ?u8 = null,
    /// The sandbox state changed since the last model command; null: no change.
    change: ?SandboxChange = null,
    /// stdout (with `Streams.merged` also stderr): the whole of it when it fit in memory; else
    /// its last bytes.
    output: []const u8,
    /// When `cut`: the first output bytes; else empty.
    head: []const u8,
    /// Every byte the command wrote.
    total: u64,
    /// The '\n' bytes of the whole output.
    newlines: u64,
    /// `output` is not the whole output.
    cut: bool,
    clean: ?CleanText = null,
    /// stderr of a `Streams.split` command; empty otherwise.
    err: Stream,
    /// The file with the whole output; "" none. For a split command: stdout, a line end when
    /// stdout has none, `[stderr]`, then stderr.
    spill: []const u8,
    /// The folder the command ended in, as the shell's `$PWD` names it; "": unknown (Windows, a
    /// shell that ended before its exit trap, a command that replaced the trap).
    cwd: []const u8,
    ms: u64,
};

/// A job's state while it may run.
pub const Peek = struct {
    running: bool,
    /// The last output bytes.
    tail: []const u8,
    /// The first output bytes.
    head: []const u8,
    total: u64,
    newlines: u64,
    spill: []const u8,
    ms: u64,
    /// How it ended; null while it runs. The job stays in its slot: `take` still reads it.
    end: ?End,
    stop: outcome.Stop,
    machine: outcome.Machine,
    /// The job's time limit; 0: none.
    limit_ns: u64,
};

/// An ended job a call read: what a later read of it gives.
pub const JobRecord = struct {
    /// 0: an empty place in the ring.
    number: u32 = 0,
    end: End = .{ .exited = 0 },
    stop: outcome.Stop = .none,
    ms: u64 = 0,
    limit_ns: u64 = 0,
    spill_buffer: [RECORD_PATH_MAX]u8 = undefined,
    spill_len: u32 = 0,
};

/// A job a call names: one in its slot, or the record of one that ended and was read.
pub const Job = union(enum) { slot: SlotId, record: u32 };

/// A started job: its shell's pid and its output file, or why it did not start.
pub const JobStart = struct {
    pid: i32,
    /// The file with the job's output; "" when it did not open.
    spill: []const u8,
    /// The path of an output file that did not open; "" none.
    lost_spill: []const u8,
    /// The start failed before a shell existed.
    failed: ?process.Child.StartFailure,
};

pub const Options = struct {
    records_dir: []const u8 = "",
    gpa: std.mem.Allocator,
    io: Io,
    clock: Clock,
    guard: Guard,
    /// The sandbox profiles by index; null: the sandbox is off for that index. They must
    /// outlive the process thread.
    profiles: []const ?Profile,
    /// The network proxy whose tokens name each shell; null: none. Must outlive the thread.
    proxy: ?*Proxy = null,
    /// The working folder of every shell.
    root: []const u8,
    /// The user's home: a file tool's `~`. "": `~` is a folder name.
    home: []const u8 = "",
    /// The environment every shell gets (the sandbox keeps the keys its profile allows).
    env: []const []const u8,
    /// Where cut outputs go.
    spill_dir: []const u8,
    /// A number in the spill file names that keeps runs apart.
    spill_run: u64 = 0,
    /// The session's scratch folder, exported to each bash call as `YMIR_SCRATCH`; "": none.
    scratch: []const u8 = "",
    /// The disk floor and the host's build slots of heavy build commands; the slots folder
    /// must outlive the thread.
    build_gate: build_gate_module.Config = .{},
    /// The secret values masked in each spill file besides the shapes; null: the shapes only.
    /// Must outlive the thread.
    secrets: ?*secret_mask.Known = null,
    /// Optional compiled Vault Layer 2 redactor applied to child stdout/stderr streams and spill
    /// files. Must outlive the thread.
    redactor: ?*const vault_redact.Redactor = null,
    /// Keep the masked output of a subagent command for recovery after an exit.
    subagent_output: bool = false,
    /// The shell executable. Empty keeps the unavailable bash tool.
    bash: []const u8,
    shell_kind: ShellKind = .bash,
    /// The missing sandbox capabilities the user accepted.
    accepted: Capabilities = .empty,
    self_exe: []const u8 = "",
    /// Keep a warm shell per profile ready (POSIX).
    warm: bool = true,
    /// The user's sandbox switch, asked at each command; null: always on.
    sandbox: ?SandboxSwitch = null,
    /// Allow the default shell profile to run under a detected outer Seatbelt profile.
    allow_inherited_sandbox: bool = false,
};

/// The user's sandbox switch. Off: a command starts as a plain child, with no profile.
pub const SandboxSwitch = struct {
    context: *anyopaque,
    on_fn: *const fn (context: *anyopaque) bool,

    pub fn on(switch_: SandboxSwitch) bool {
        return switch_.on_fn(switch_.context);
    }
};

/// Starts the process thread. `procs` must not move until `deinit`.
pub fn start(procs: *Procs, options: Options) error{ SystemResources, OutOfMemory }!void {
    assert(options.profiles.len > 0 and options.profiles.len <= PROFILES_MAX);
    procs.* = .{
        .gpa = options.gpa,
        .io = options.io,
        .clock = options.clock,
        .guard = options.guard,
        .profiles = options.profiles,
        .proxy = options.proxy,
        .root = options.root,
        .env = options.env,
        .status_owner = status.init(options.io, if (IS_WINDOWS)
            env_value(options.env, "TEMP") orelse ""
        else
            env_value(options.env, "TMPDIR") orelse "/tmp"),
        .env_memory = .init(options.gpa),
        .spill_dir = options.spill_dir,
        .scratch = options.scratch,
        .build_gate = options.build_gate,
        .records_dir = options.records_dir,
        .spill_run = options.spill_run,
        .secrets = options.secrets,
        .redactor = options.redactor,
        .subagent_output = options.subagent_output,
        .bash = options.bash,
        .shell_kind = options.shell_kind,
        .powershell_version = version_for_executable(options.bash),
        .accepted = options.accepted,
        .self_exe = options.self_exe,
        .warm = options.warm and !IS_WINDOWS,
        .sandbox = options.sandbox,
        .allow_inherited_sandbox = options.allow_inherited_sandbox,
    };
    procs.thread = std.Thread.spawn(.{}, thread_main, .{procs}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.SystemResources,
    };
    procs.ready.waitUncancelable(procs.io);
    if (procs.start_failed) {
        procs.thread.?.join();
        procs.thread = null;
        return error.SystemResources;
    }
}

/// Ends every shell and job and stops the thread. No call may be open.
pub fn deinit(procs: *Procs) void {
    if (procs.thread) |thread| {
        procs.quit.store(true, .release);
        procs.wake();
        thread.join();
    }
    for (&procs.slots) |*slot| {
        slot.command.deinit(procs.gpa);
        slot.pool_script.deinit(procs.gpa);
    }
    procs.env_memory.deinit();
    procs.* = undefined;
}

fn wake(procs: *Procs) void {
    // A full queue already holds a wake: the thread scans every slot on each wake.
    procs.loop.post(TOKEN_WAKE) catch |err| switch (err) {
        error.QueueFull => {},
    };
}

// Callers ---------------------------------------------------------------------------------

/// The value of `name` that the next shells get; null: not set.
pub fn env_get(procs: *Procs, name: []const u8) ?[]const u8 {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    return env_value(procs.env_next orelse procs.env, name);
}

/// Changes the environment of the shells that start next (a running command keeps its own).
pub fn set_env(procs: *Procs, changes: []const EnvChange) error{OutOfMemory}!void {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    const memory = procs.env_memory.allocator();
    var list: std.ArrayList([]const u8) = .empty;
    entries: for (procs.env_next orelse procs.env) |entry| {
        const name = entry[0 .. std.mem.findScalar(u8, entry, '=') orelse entry.len];
        for (changes) |change| {
            if (std.mem.eql(u8, change.name, name)) continue :entries;
        }
        try list.append(memory, entry);
    }
    for (changes) |change| {
        const value = change.value orelse continue;
        try list.append(memory, try memory.print("{s}={s}", .{ change.name, value }));
    }
    procs.env_next = list.items;
    procs.external_epoch += 1;
    procs.wake();
}

/// What a live sandbox reload hands the shells: the profiles (as many as at the start), the
/// proxy (once set, the same one) and the outer sandbox grant. The profiles live until
/// `deinit`.
pub const ProfileSet = struct {
    profiles: []const ?Profile,
    proxy: ?*Proxy,
    allow_inherited_sandbox: bool,
};

/// Puts new profiles in force for the shells that start next: the idle pooled shells of the
/// old ones stop, and a running command keeps its own.
pub fn set_profiles(procs: *Procs, next: ProfileSet) void {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    assert(next.profiles.len == procs.profiles.len);
    procs.profiles_next = next;
    procs.wake();
}

/// Hands a command to the thread. A warm shell of the request's profile takes it when one
/// waits.
pub fn submit(procs: *Procs, request: Request) (RequestError || error{OutOfMemory})!SlotId {
    if (request.command.len > COMMAND_MAX) return error.CommandTooLong;
    if (std.mem.findScalar(u8, request.command, 0) != null) return error.BadCommand;
    // The switch is read before the lock: it can read the settings files.
    const plain = request.plain or (if (procs.sandbox) |switch_| !switch_.on() else false);
    var retired_any = false;
    defer if (retired_any) procs.wake();
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    assert(request.profile < procs.profiles.len);
    if (request.job) {
        if (!procs.ensure_job_slot_locked(&retired_any)) return error.TooManyJobs;
    }
    const pooled = !IS_WINDOWS and request.streams == .split and !request.job;
    const model = pooled and request.keep_group;
    var chosen: ?usize = null;
    // The pooled shell that came back last. One has the old environment while a new one waits.
    var order: u64 = 0;
    if (pooled and procs.env_next == null and procs.profiles_next == null) {
        for (procs.slots[0..MODEL_POOL_MAX], 0..) |slot, index| {
            if (slot.plain != plain or !slot.pooled or slot.phase != .warm) continue;
            if (slot.profile != request.profile) continue;
            if (!procs.slot_current(&slot)) continue;
            if (chosen == null or slot.idle_order > order) {
                chosen = index;
                order = slot.idle_order;
            }
        }
    }
    const warm = chosen != null;
    if (chosen == null) {
        // A full pool: a shell for this command only.
        for (procs.slots[0..SLOTS_MAX], 0..) |slot, index| {
            if (slot.phase == .free) {
                chosen = index;
                break;
            }
        }
    }
    if (chosen == null) {
        // No free slot: an idle pooled shell stops for this command (the thread ends it).
        for (procs.slots[0..MODEL_POOL_MAX], 0..) |slot, index| {
            if (slot.phase == .warm) {
                chosen = index;
                break;
            }
        }
    }
    if (chosen == null and model) {
        for (procs.slots[SLOTS_MAX..], SLOTS_MAX..) |slot, index| {
            if (slot.phase == .free) {
                chosen = index;
                break;
            }
        }
    }
    const index = chosen orelse return error.Busy;
    const slot = &procs.slots[index];
    slot.command.clearRetainingCapacity();
    slot.command_start = 0;
    try slot.command.appendSlice(procs.gpa, request.status_export);
    try slot.command.appendSlice(procs.gpa, request.command);
    slot.command_start = request.status_export.len;
    if (!request.tracked_test) procs.external_epoch += 1;
    procs.warm_profile = request.profile;
    procs.warm_plain = plain;
    for (&procs.slots) |*idle| {
        if (idle.phase == .warm and (idle.profile != request.profile or idle.plain != plain))
            idle.phase = .releasing;
    }
    slot.group_full = false;
    slot.add_stderr = request.add_stderr;
    slot.direct = request.direct and !request.job;
    slot.profile = request.profile;
    slot.timeout_ns = request.timeout_ns;
    slot.spill_name = .of(request.call_id);
    slot.job = request.job;
    slot.keep_group = request.keep_group and !request.job;
    if (request.job) assert(request.streams == .merged);
    slot.fresh = index >= SLOTS_MAX;
    slot.pooled = pooled and index < MODEL_POOL_MAX;
    slot.streams = if (slot.fresh) .merged else request.streams;
    slot.plain = plain;
    slot.sandbox_change = if (request.track_sandbox) procs.sandbox_changed(index) else null;
    slot.cancel = .none;
    slot.completion = .open;
    slot.done.reset();
    slot.job_sent.store(false, .release);
    if (request.job) {
        procs.job_counter += 1;
        slot.job_number = procs.job_counter;
    } else slot.job_number = 0;
    slot.phase = if (warm) .command_pending else .start_pending;
    procs.wake();
    return @fromBackingInt(@intCast(index));
}

/// Records the sandbox state of the model command in `slots[index]`; the change since the last
/// one, if any. The caller holds the mutex.
fn sandbox_changed(procs: *Procs, index: usize) ?SandboxChange {
    const slot = &procs.slots[index];
    const on = procs.slot_profiled(slot);
    const last = procs.sandbox_last;
    procs.sandbox_last = on;
    if (last == null or last.? == on) return null;
    var old: u32 = 0;
    for (procs.slots, 0..) |other, other_index| {
        if (other_index == index) continue;
        switch (other.phase) {
            .start_pending, .command_pending, .running => {
                if (procs.slot_profiled(&other) != on) old += 1;
            },
            .free, .warming, .warm, .ended, .releasing => {},
        }
    }
    const net: Profile.NetMode = if (on) procs.profiles[slot.profile].?.net.effective() else .on;
    return .{ .on = on, .net = net, .old = old };
}

fn slot_profiled(procs: *const Procs, slot: *const Slot) bool {
    return !slot.plain and procs.profiles[slot.profile] != null;
}

/// Waits until the command ended. A `stop` that turns true cancels it (interrupted) when
/// `cancel_on_stop`, else ends the wait; `timeout_ns` ends the wait, not the command. With
/// no `timeout_ns` the wait lasts at most WAIT_NS_MAX, then asks a kill and gives up.
/// True: it ended.
pub fn wait(
    procs: *Procs,
    id: SlotId,
    stop: *const std.atomic.Value(bool),
    timeout_ns: ?u64,
    cancel_on_stop: bool,
) bool {
    return procs.wait_status(id, stop, timeout_ns, cancel_on_stop, null, null);
}

pub fn wait_status(
    procs: *Procs,
    id: SlotId,
    stop: *const std.atomic.Value(bool),
    timeout_ns: ?u64,
    cancel_on_stop: bool,
    call: ?*status.Call,
    observer: ?status.Observer,
) bool {
    const slot = &procs.slots[@backingInt(id)];
    const deadline = procs.clock.monotonic_ns() +| @min(timeout_ns orelse WAIT_NS_MAX, WAIT_NS_MAX);
    var asked = false;
    while (true) {
        // Each poll ends with the checks below: the end, a stop, the deadline.
        slot.done.waitTimeout(
            procs.io,
            .{ .duration = .{ .raw = .fromMilliseconds(POLL_MS), .clock = .awake } },
        ) catch |err| switch (err) {
            error.Timeout, error.Canceled => {},
        };
        if (observer) |sink| if (call) |file| file.poll(procs.io, procs.clock.monotonic_ns(), sink);
        if (slot.done.isSet()) return true;
        if (!asked and stop.load(.acquire)) {
            if (!cancel_on_stop) return false;
            asked = true;
            procs.cancel(id, .interrupt);
        }
        if (procs.clock.monotonic_ns() >= deadline) {
            if (timeout_ns == null) procs.cancel(id, .kill);
            return false;
        }
    }
}

/// The pid of the shell that runs the command; 0 when it has none.
pub fn shell_pid(procs: *Procs, id: SlotId) i32 {
    return procs.slots[@backingInt(id)].pid.load(.acquire);
}

/// Claim the timeout before reading the stack. A leader exit now cannot transfer its group.
/// The caller releases the signal with `cancel` as soon as the bounded stack read returns.
pub fn timeout_stack_pid(procs: *Procs, id: SlotId) i32 {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    const slot = &procs.slots[@backingInt(id)];
    if (slot.completion != .open or slot.cancel != .none) return 0;
    slot.cancel = .timeout;
    slot.completion = .sampling;
    return slot.pid.load(.acquire);
}

/// Asks the thread to end the command (`.interrupt`, `.kill` or `.timeout`).
pub fn cancel(procs: *Procs, id: SlotId, why: outcome.Stop) void {
    assert(why != .none);
    const slot = &procs.slots[@backingInt(id)];
    procs.mutex.lockUncancelable(procs.io);
    if (slot.completion != .committed) {
        slot.completion = .open;
        if (slot.cancel == .none) slot.cancel = why;
    }
    procs.mutex.unlock(procs.io);
    procs.wake();
}

/// The result of an ended command; the slot goes back to the thread. Call once, after
/// `wait` returned true.
pub fn take(procs: *Procs, id: SlotId, arena: std.mem.Allocator) error{OutOfMemory}!Finished {
    defer procs.release_ended(id);
    return procs.result_with_notice(id, arena, "");
}

/// The caller owns the ended slot until release_ended. Borrow only the notice inputs.
pub const NoticeInput = struct {
    end: End,
    output: []const u8,
    err: []const u8,
    cwd: []const u8,
    sandbox: ?u8,
    change: ?SandboxChange,
    inherited: bool,
};

pub fn notice_input(procs: *Procs, id: SlotId) NoticeInput {
    const slot = &procs.slots[@backingInt(id)];
    assert(slot.done.isSet());
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    assert(slot.phase == .ended);
    return .{
        .end = slot.end_of(),
        .output = slot.output.notice_bytes(),
        .err = slot.err_output.notice_bytes(),
        .cwd = if (slot.cwd_over) "" else slot.cwd.items,
        .sandbox = if (slot.sandboxed) slot.profile else null,
        .change = slot.sandbox_change,
        .inherited = slot.report_inherited_sandbox,
    };
}

pub fn release_ended(procs: *Procs, id: SlotId) void {
    // A pooled shell is back before the caller's next command, as the caller's own release.
    const index: usize = @backingInt(id);
    if (procs.pool_idle(index)) procs.pool_rest(index) else procs.set_phase(index, .releasing);
    procs.wake();
}

pub fn result_with_notice(
    procs: *Procs,
    id: SlotId,
    arena: std.mem.Allocator,
    notice: []const u8,
) error{OutOfMemory}!Finished {
    const slot = &procs.slots[@backingInt(id)];
    assert(slot.done.isSet());
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    assert(slot.phase == .ended);
    if (slot.add_stderr) {
        if (notice.len != 0) slot.err_output.append(procs, notice);
        finish_streams(procs, slot);
    } else assert(notice.len == 0);
    const output = &slot.output;
    const out = try output.stream(arena);
    return .{
        .end = slot.end_of(),
        .group_full = slot.group_full,
        .fresh = slot.fresh,
        .pooled = slot.pooled,
        .stop = slot.stop,
        .machine = if (output.machine != .none) output.machine else slot.err_output.machine,
        .missing = slot.missing,
        .inherited_sandbox = slot.report_inherited_sandbox,
        .sandbox = if (slot.sandboxed) slot.profile else null,
        .change = slot.sandbox_change,
        .output = out.output,
        .head = out.head,
        .total = out.total,
        .newlines = out.newlines,
        .cut = out.cut,
        .clean = out.clean,
        .err = try slot.err_output.stream(arena),
        .spill = if (output.has_spill() and !output.spill_incomplete)
            try arena.dupe(u8, output.spill_path.items)
        else
            "",
        .cwd = if (slot.cwd_over) "" else try arena.dupe(u8, slot.cwd.items),
        .ms = (slot.ended_ns -| slot.started_ns) / std.time.ns_per_ms,
    };
}

/// The generation of untracked shell work; null while a shell can still change files.
pub fn quiet_epoch(procs: *Procs) ?u64 {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    for (procs.slots) |slot| switch (slot.phase) {
        .start_pending, .command_pending, .running => return null,
        .free, .warming, .warm, .ended, .releasing => {},
    };
    if (!IS_WINDOWS) {
        for (procs.groups) |entry| if (entry) |group| {
            if (!group.handle.empty()) return null;
        };
    }
    return procs.external_epoch;
}

/// A background job runs now.
pub fn jobs_running(procs: *Procs) bool {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    for (procs.slots) |slot| {
        if (!slot.job) continue;
        switch (slot.phase) {
            .start_pending, .command_pending, .running => return true,
            .free, .warming, .warm, .ended, .releasing => {},
        }
    }
    return false;
}

/// The first process and the number of each background job that runs now. Only a running
/// job gives its pid: the pid of an ended job may name a new process (rule C5).
pub fn job_roots(procs: *Procs, out: *[SLOTS_MAX]proc_tree.JobRoot) []const proc_tree.JobRoot {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    var count: usize = 0;
    for (&procs.slots) |*slot| {
        if (!slot.job) continue;
        switch (slot.phase) {
            .running => {
                const pid = slot.pid.load(.acquire);
                if (pid <= 1) continue;
                out[count] = .{ .pid = pid, .job = slot.job_number };
                count += 1;
            },
            .free, .warming, .warm, .start_pending, .command_pending, .ended, .releasing => {},
        }
    }
    return out[0..count];
}

/// The numbers of the background jobs that run now, in start order: a turn's end stops them.
pub fn running_job_numbers(procs: *Procs, out: *[SLOTS_MAX]u32) []const u32 {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    var count: usize = 0;
    for (procs.slots) |slot| {
        if (!slot.job) continue;
        switch (slot.phase) {
            .start_pending, .command_pending, .running => {
                out[count] = slot.job_number;
                count += 1;
            },
            .free, .warming, .warm, .ended, .releasing => {},
        }
    }
    std.mem.sort(u32, out[0..count], {}, std.sort.asc(u32));
    return out[0..count];
}

/// Whether `pid` is in a live job or a group the run retained after its shell ended.
pub fn owns(procs: *Procs, pid: i32) bool {
    return procs.owns_process(proc_stacks.identify(procs.io, pid) orelse return false);
}

/// Check a live process observation against this run's job and retained group records.
pub fn owns_process(procs: *Procs, process_identity: proc_stacks.Identity) bool {
    if (IS_WINDOWS) return false;
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    const group = process_identity.group;
    for (&procs.slots) |*slot| {
        if (!slot.job) continue;
        if (slot.pid.load(.acquire) == group or
            (slot.pooled and slot.pool_job > 1 and slot.pool_job == group))
        {
            return true;
        }
    }
    const session = process_identity.session;
    for (&procs.groups) |*entry| {
        const retained = if (entry.*) |*value| value else continue;
        if (retained.pool_members) |*members| {
            if (members.contains(process_identity)) return true;
            continue;
        }
        switch (retained.handle) {
            .leader => |leader| if (group == leader) return true,
            .session => |leader| if (session == leader) return true,
            .descriptor => if (group == retained.number) {
                if (!retained.handle.empty()) return true;
            },
        }
    }
    return false;
}

/// A job by its number: in its slot, or its record; null when the session has none.
pub fn find_job(procs: *Procs, number: u32) ?Job {
    assert(number > 0);
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    for (procs.slots, 0..) |slot, index| {
        if (slot.job and slot.job_number == number and
            slot.phase != .free and slot.phase != .releasing)
        {
            return .{ .slot = @fromBackingInt(@intCast(index)) };
        }
    }
    for (procs.records, 0..) |record, index| {
        if (record.number == number) return .{ .record = @intCast(index) };
    }
    return null;
}

/// The numbers of the jobs that a call can still read, in start order.
pub fn job_numbers(procs: *Procs, out: *[JOB_NUMBERS_MAX]u32) []const u32 {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    var count: usize = 0;
    for (procs.slots) |slot| {
        if (slot.job and slot.phase != .free and slot.phase != .releasing) {
            out[count] = slot.job_number;
            count += 1;
        }
    }
    for (procs.records) |record| {
        if (record.number == 0) continue;
        out[count] = record.number;
        count += 1;
    }
    std.mem.sort(u32, out[0..count], {}, std.sort.asc(u32));
    return out[0..count];
}

/// Waits until the thread sent a job's command (its output file open) or the job ended, at
/// most JOB_START_POLLS polls; then reads its pid and its output file.
pub fn job_start(procs: *Procs, id: SlotId, arena: std.mem.Allocator) error{OutOfMemory}!JobStart {
    const slot = &procs.slots[@backingInt(id)];
    assert(slot.job);
    var polls: u32 = 0;
    while (!slot.job_sent.load(.acquire) and polls < JOB_START_POLLS) : (polls += 1) {
        procs.io.sleep(.fromMilliseconds(POLL_START_MS), .awake) catch |err| switch (err) {
            error.Canceled => break,
        };
    }
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    const output = &slot.output;
    const failed: ?process.Child.StartFailure = if (slot.phase == .ended) switch (slot.end_of()) {
        .failed_start => |failure| failure,
        .exited, .signaled, .crashed => null,
    } else null;
    return .{
        .pid = slot.pid.load(.acquire),
        .spill = if (output.has_spill()) try arena.dupe(u8, output.spill_path.items) else "",
        .lost_spill = try arena.dupe(u8, output.lost_spill()),
        .failed = failed,
    };
}

/// Archives an ended job slot into `procs.records` and marks it `.releasing`.
/// Caller holds `procs.mutex`.
fn archive_job_locked(procs: *Procs, slot: *Slot) void {
    assert(slot.job);
    assert(slot.phase == .ended);
    const record = &procs.records[procs.records_next];
    procs.records_next = (procs.records_next + 1) % RECORDS_MAX;
    record.* = .{
        .number = slot.job_number,
        .end = slot.end_of(),
        .stop = slot.stop,
        .ms = (slot.ended_ns -| slot.started_ns) / std.time.ns_per_ms,
        .limit_ns = slot.timeout_ns,
    };
    const path = if (slot.output.has_spill()) slot.output.spill_path.items else "";
    if (path.len <= RECORD_PATH_MAX) {
        @memcpy(record.spill_buffer[0..path.len], path);
        record.spill_len = @intCast(path.len);
    }
    slot.phase = .releasing;
}

/// Ensures fewer than `JOBS_MAX` active background jobs occupy slots. When at capacity,
/// automatically retires the oldest finished (`.ended`) job(s) into `procs.records` so their
/// exit code and output remain readable. Returns false only when all `JOBS_MAX` slots are still
/// actively running or starting. Caller holds `procs.mutex`.
fn ensure_job_slot_locked(procs: *Procs, retired_any: *bool) bool {
    var jobs: u32 = 0;
    for (procs.slots) |slot| {
        if (slot.job and slot.phase != .free and slot.phase != .releasing) jobs += 1;
    }
    while (jobs >= JOBS_MAX) {
        var oldest_index: ?usize = null;
        for (procs.slots, 0..) |slot, index| {
            if (!slot.job or slot.phase != .ended) continue;
            if (oldest_index) |best| {
                const prev = procs.slots[best];
                if (slot.ended_ns < prev.ended_ns or
                    (slot.ended_ns == prev.ended_ns and slot.job_number < prev.job_number))
                {
                    oldest_index = index;
                }
            } else {
                oldest_index = index;
            }
        }
        const index = oldest_index orelse return false;
        procs.archive_job_locked(&procs.slots[index]);
        retired_any.* = true;
        jobs -= 1;
    }
    return true;
}

/// Keeps the record of an ended job a call read and gives its slot back to the thread. A full
/// ring drops its oldest record.
pub fn retire(procs: *Procs, id: SlotId) void {
    const slot = &procs.slots[@backingInt(id)];
    assert(slot.done.isSet());
    assert(slot.job);
    var archived = false;
    defer if (archived) procs.wake();
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    if (slot.phase != .ended) return;
    procs.archive_job_locked(slot);
    archived = true;
}

pub const PromoteResult = union(enum) {
    promoted: u32,
    already_ended,
    too_many_jobs,
};

/// Turns a running foreground command into a background job of this session without
/// stopping it. Counts against `JOBS_MAX`. Returns `.already_ended` if the command
/// finished before the lock was taken.
pub fn promote_to_job(procs: *Procs, id: SlotId) PromoteResult {
    const slot = &procs.slots[@backingInt(id)];
    var retired_any = false;
    defer if (retired_any) procs.wake();
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    if (slot.phase == .ended or slot.done.isSet()) return .already_ended;
    assert(!slot.job);
    if (!procs.ensure_job_slot_locked(&retired_any)) return .too_many_jobs;
    procs.job_counter += 1;
    slot.job_number = procs.job_counter;
    slot.job = true;
    slot.add_stderr = false;
    slot.keep_group = false;
    slot.direct = false;
    if (slot.job_sent.load(.acquire)) {
        if (!slot.output.has_spill() and slot.output.spill_path.items.len == 0) {
            slot.output.open_spill(procs);
        }
        slot.output.merge_err(&slot.err_output, procs);
        slot.streams = .merged;
    }
    return .{ .promoted = slot.job_number };
}

/// Gives the build slot of a heavy command that runs as a job to its process slot: the slot is
/// freed when the program ends. A program that already ended frees it now.
pub fn hold_build_slot(procs: *Procs, id: SlotId, build_slot: build_gate_module.Slot) void {
    const slot = &procs.slots[@backingInt(id)];
    var held = build_slot;
    procs.mutex.lockUncancelable(procs.io);
    const live = switch (slot.phase) {
        .start_pending, .command_pending, .running => true,
        .free, .warming, .warm, .ended, .releasing => false,
    };
    if (live) {
        assert(slot.build_slot == null);
        slot.build_slot = held;
    }
    procs.mutex.unlock(procs.io);
    if (!live) held.release(procs.io);
}

pub fn job_number(procs: *Procs, id: SlotId) u32 {
    return procs.slots[@backingInt(id)].job_number;
}

/// A live foreground command as a subagent's tool snapshot shows it: the end of its output, the
/// start of its command and the bytes of its output so far.
pub const CommandTail = struct { output: []const u8, command: []const u8, bytes: u64 };

/// Copies the end of the output of a live foreground command to `buffer` and the start of
/// its caller command (without `status_export`) to `command_buffer`. Null means no foreground
/// command is running.
pub fn command_tail(procs: *Procs, buffer: []u8, command_buffer: []u8) ?CommandTail {
    assert(procs.subagent_output);
    assert(buffer.len <= TAIL_MAX);
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    for (&procs.slots) |*slot| {
        if (slot.phase != .running or slot.job) continue;
        const tail = slot.recovery_tail.items;
        var first = tail.len -| buffer.len;
        // The byte limit can fall in the middle of a UTF-8 character.
        while (first < tail.len and tail[first] & 0xc0 == 0x80) first += 1;
        const kept = tail[first..];
        @memcpy(buffer[0..kept.len], kept);
        assert(slot.command_start <= slot.command.items.len);
        const model_command = slot.command.items[slot.command_start..];
        // A cut character is dropped by the snapshot's short form (`wire.short_call`).
        const command = model_command[0..@min(model_command.len, command_buffer.len)];
        @memcpy(command_buffer[0..command.len], command);
        return .{
            .output = buffer[0..kept.len],
            .command = command_buffer[0..command.len],
            .bytes = slot.recovery_bytes,
        };
    }
    return null;
}

/// A job's state: its slot's (`peek`) or its record's.
pub fn peek_job(procs: *Procs, job: Job, arena: std.mem.Allocator) error{OutOfMemory}!Peek {
    const index = switch (job) {
        .slot => |id| return procs.peek(id, arena),
        .record => |index| index,
    };
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    const record = &procs.records[index];
    return .{
        .running = false,
        .tail = "",
        .head = "",
        .total = 0,
        .newlines = 0,
        .spill = try arena.dupe(u8, record.spill_buffer[0..record.spill_len]),
        .ms = record.ms,
        .end = record.end,
        .stop = record.stop,
        .machine = .none,
        .limit_ns = record.limit_ns,
    };
}

/// A job's output so far.
pub fn peek(procs: *Procs, id: SlotId, arena: std.mem.Allocator) error{OutOfMemory}!Peek {
    const slot = &procs.slots[@backingInt(id)];
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    const output = &slot.output;
    const now = procs.clock.monotonic_ns();
    const until = if (slot.phase == .ended) slot.ended_ns else now;
    return .{
        .running = slot.phase != .ended,
        .tail = try arena.dupe(u8, output.tail.items[output.tail.items.len -| TAIL_MAX..]),
        .head = try arena.dupe(u8, output.head.items),
        .total = output.total,
        .newlines = output.newlines,
        .spill = if (output.has_spill()) try arena.dupe(u8, output.spill_path.items) else "",
        .ms = (until -| slot.started_ns) / std.time.ns_per_ms,
        .end = if (slot.phase == .ended) slot.end_of() else null,
        .stop = slot.stop,
        .machine = output.machine,
        .limit_ns = slot.timeout_ns,
    };
}

/// The number of warm shells waiting, for tests and the status.
pub fn warm_count(procs: *Procs) u32 {
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    var count: u32 = 0;
    for (procs.slots) |slot| {
        if (slot.phase == .warm) count += 1;
    }
    return count;
}

// The thread -----------------------------------------------------------------------------

fn thread_main(procs: *Procs) void {
    procs.loop = Loop.init(procs.gpa, procs.io, procs.clock, .{ .post_max = 64 }) catch {
        procs.start_failed = true;
        procs.ready.set(procs.io);
        return;
    };
    procs.ready.set(procs.io);
    var events: [32]Event = undefined;
    while (!procs.quit.load(.acquire)) {
        // Sample before service so completion cannot strand a pending slot in an infinite wait.
        const timeout: ?u64 = if (procs.guard.ps_ready()) null else POLL_MS * std.time.ns_per_ms;
        procs.service();
        const ready = procs.loop.wait(&events, timeout) catch |err| switch (err) {
            error.WrongThread => unreachable,
            error.SystemResources => {
                procs.fail_all();
                break;
            },
        };
        for (ready) |ev| procs.dispatch(ev);
    }
    for (0..TOTAL_SLOTS) |index| procs.release(index);
    if (!IS_WINDOWS) {
        for (&procs.groups, 0..) |*entry, i| {
            procs.mutex.lockUncancelable(procs.io);
            const retained = entry.*;
            entry.* = null;
            procs.mutex.unlock(procs.io);
            if (retained) |group| procs.end_recorded(group.handle, procs.group_files[i]);
        }
        for (0..READER_SETS_MAX) |i| procs.close_retired(i);
    }
    // A caller still waiting would never wake: release its wait (the contract says none).
    for (&procs.slots) |*slot| slot.done.set(procs.io);
    procs.loop.deinit();
}

/// The loop failed: every open command ends as not started or killed.
fn fail_all(procs: *Procs) void {
    for (&procs.slots, 0..) |*slot, index| {
        if (slot.phase == .running or slot.phase == .start_pending or
            slot.phase == .command_pending)
        {
            if (slot.child_live) slot.child.kill();
            slot.stop = .kill;
            procs.finish(index);
        }
    }
}

fn token(index: usize, part: Token) Token {
    return @as(Token, @intCast(index)) * PARTS + part;
}

fn dispatch(procs: *Procs, ev: Event) void {
    if (ev.token == TOKEN_WAKE) return;
    if (!IS_WINDOWS and ev.token > TOKEN_WAKE) {
        const n = ev.token - TOKEN_WAKE - 1;
        const channel_count = std.enums.values(Channel).len;
        procs.discard(@intCast(n / channel_count), @fromBackingInt(@intCast(n % channel_count)));
        return;
    }
    const index: usize = @intCast(ev.token / PARTS);
    const part = ev.token % PARTS;
    if (index >= TOTAL_SLOTS) return;
    const slot = &procs.slots[index];
    if (part < process.Child.TOKEN_SPAN) {
        if (slot.child_live and slot.child.owns(ev.token)) {
            if (!IS_WINDOWS and part == Child.PART_EXIT and slot.child.os.keep_group) {
                // Order the exit against a cancel posted before this event was serviced.
                procs.mutex.lockUncancelable(procs.io);
                if (!slot.fresh) slot.completion = .committed;
                if (slot.stop == .none) slot.stop = slot.cancel;
                procs.mutex.unlock(procs.io);
                if (slot.stop != .none) slot.child.kill();
                if (slot.child.take_group()) |group| {
                    if (slot.fresh) {
                        // The waiter owns this group until every writer closes the pipe.
                        slot.eof_group = group;
                        if (slot.stop != .none) procs.end_eof_group(slot);
                    } else {
                        for (std.enums.values(Channel)) |ch| procs.read_channel(index, ch);
                        slot.group_full = !procs.keep_group(
                            .{ .handle = group, .number = slot.pid.load(.acquire) },
                            slot.group_file,
                        );
                        procs.retire_channels(slot);
                        slot.group_file = null;
                        procs.close_channels(index);
                    }
                }
            }
            slot.child.handle(ev);
            // Each Windows pipe event holds one bounded read. Consume it before the next
            // event so even a stream larger than the child's buffer is counted in full.
            if (IS_WINDOWS) {
                procs.mutex.lockUncancelable(procs.io);
                defer procs.mutex.unlock(procs.io);
                const pipes = [_]*Child.Capture{ &slot.child.stdout, &slot.child.stderr };
                for ([_]Channel{ .socket, .err }, pipes) |channel, capture| {
                    if (capture.data.items.len == 0) continue;
                    slot.keep(procs, channel, capture.data.items);
                    capture.data.clearRetainingCapacity();
                }
            }
        }
        if (slot.child_live and slot.child.end != null and slot.has_channels() and !slot.draining) {
            procs.cancel_timer(index);
            slot.draining = true;
            const drain_ns = if (!IS_WINDOWS and slot.eof_group != null) blk: {
                slot.eof_drain_deadline_ns = procs.clock.monotonic_ns() + EOF_DRAIN_MAX_NS;
                break :blk EOF_DRAIN_IDLE_NS;
            } else DRAIN_NS;
            slot.timer = timer_or_null(procs.loop.timer_after(drain_ns, token(index, PART_TIMER)));
            if (slot.timer == null) {
                if (!IS_WINDOWS and slot.eof_group != null) procs.end_eof_group(slot);
                procs.close_channels(index);
            }
        }
    } else if (part >= PART_CHANNEL and part < PART_CHANNEL + std.enums.values(Channel).len) {
        procs.read_channel(index, @fromBackingInt(@as(u8, @intCast(part - PART_CHANNEL))));
    } else if (part == PART_TIMER) {
        slot.timer = null;
        if (slot.draining) {
            if (!IS_WINDOWS and slot.eof_group != null) procs.end_eof_group(slot);
            procs.close_channels(index);
        } else if (!IS_WINDOWS and slot.eof_group != null) {
            slot.stop = .timeout;
            procs.end_eof_group(slot);
            procs.close_channels(index);
        } else if (slot.pooled and slot.phase == .running and slot.child_live and
            slot.child.end == null)
        {
            // No markers within the grace: the shell is replaced.
            if (slot.pool_killed) slot.child.kill() else {
                slot.stop = .timeout;
                procs.pool_kill(index);
            }
        } else if (slot.phase == .running and slot.child_live and slot.child.end == null) {
            slot.stop = .timeout;
            slot.child.cancel(GRACE_NS);
        }
    }
    procs.check_end(index);
}

/// If no entry is free, end the new group before its identity can be lost.
fn keep_group(procs: *Procs, retained: RetainedGroup, file: ?group_records.Record) bool {
    const group = retained.handle;
    if (!group.empty()) {
        procs.mutex.lockUncancelable(procs.io);
        var count: u32 = 0;
        for (procs.groups) |entry| count += @intFromBool(entry != null);
        if (count >= 32) {
            for (&procs.groups, 0..) |*entry, i| {
                const old = entry.* orelse continue;
                if (!old.handle.empty()) continue;
                procs.end_recorded(old.handle, procs.group_files[i]);
                procs.group_files[i] = null;
                entry.* = null;
            }
        }
        for (&procs.groups, 0..) |*entry, i| {
            if (entry.* != null) continue;
            entry.* = retained;
            procs.group_files[i] = file;
            procs.mutex.unlock(procs.io);
            if (file) |record| group_records.remember(procs.io, procs.records_dir, record);
            return true;
        }
        procs.mutex.unlock(procs.io);
        procs.end_recorded(group, file);
        return false;
    }
    procs.end_recorded(group, file);
    return true;
}

fn end_recorded(procs: *Procs, group: Child.Group, file: ?group_records.Record) void {
    if (group.end(procs.io)) {
        if (file) |record| record.remove(procs.io, procs.records_dir);
    }
}

/// A surviving child can still write. Give its read ends to the run, not the next call.
fn retire_channels(procs: *Procs, slot: *Slot) void {
    // A writer can change its process group. Only EOF frees its read end.
    const i = free: for (procs.retired, 0..) |set, index| {
        for (set.values) |fd| if (fd >= 0) break else {} else break :free index;
    } else return; // No descriptor budget: close_channels closes this command's read ends.
    for (std.enums.values(Channel)) |channel| {
        const fd = slot.fds.get(channel);
        if (fd < 0) continue;
        procs.loop.unwatch_fd(fd) catch unreachable;
        slot.fds.set(channel, -1);
        const n: Token = @intCast(i * std.enums.values(Channel).len + @backingInt(channel));
        procs.loop.watch_fd(fd, .{ .read = true }, TOKEN_WAKE + 1 + n) catch {
            fd_module.close(fd);
            continue;
        };
        procs.retired[i].set(channel, fd);
    }
}

fn discard(procs: *Procs, i: usize, channel: Channel) void {
    const fd = procs.retired[i].get(channel);
    if (fd < 0) return;
    var buf: [READ_CHUNK]u8 = undefined;
    for (0..4) |_| {
        const n = std.c.read(fd, &buf, buf.len);
        if (n > 0) continue;
        if (n < 0) switch (std.c.errno(n)) {
            .INTR => continue,
            .AGAIN => return,
            else => {},
        };
        procs.close_retired_fd(i, channel);
        break;
    }
}

fn close_retired_fd(procs: *Procs, i: usize, channel: Channel) void {
    const fd = procs.retired[i].get(channel);
    if (fd < 0) return;
    procs.loop.unwatch_fd(fd) catch unreachable;
    fd_module.close(fd);
    procs.retired[i].set(channel, -1);
}

fn close_retired(procs: *Procs, i: usize) void {
    for (std.enums.values(Channel)) |channel| procs.close_retired_fd(i, channel);
}

/// Acts on what callers asked: starts, sends, cancels, releases, and keeps warm shells.
fn service(procs: *Procs) void {
    var stopped: [TOTAL_SLOTS]bool = @splat(false);
    var starts: [TOTAL_SLOTS]bool = @splat(false);
    var sends: [TOTAL_SLOTS]bool = @splat(false);
    var cancels: [TOTAL_SLOTS]outcome.Stop = @splat(.none);
    var releases: [TOTAL_SLOTS]bool = @splat(false);
    procs.mutex.lockUncancelable(procs.io);
    if (procs.env_next) |next| {
        procs.env = next;
        procs.env_next = null;
        procs.env_generation +%= 1;
        // The warm shells have the old environment: they go, and refill starts new ones.
        for (&procs.slots) |*slot| {
            if (slot.phase == .warm) slot.phase = .releasing;
        }
    }
    if (procs.profiles_next) |next| {
        // A shell keeps its proxy token until release: the proxy does not change once set.
        if (procs.proxy) |proxy| assert(next.proxy == proxy);
        procs.profiles = next.profiles;
        procs.proxy = next.proxy;
        procs.allow_inherited_sandbox = next.allow_inherited_sandbox;
        procs.profiles_next = null;
        procs.profile_generation +%= 1;
        // The warm shells have the old profile: they go, and refill starts new ones.
        for (&procs.slots) |*slot| {
            if (slot.phase == .warm) slot.phase = .releasing;
        }
    }
    for (&procs.slots, 0..) |*slot, index| {
        switch (slot.phase) {
            .start_pending => {
                if (slot.cancel != .none) {
                    slot.stop = slot.cancel;
                    slot.fail_start(.system_resources);
                    stopped[index] = true;
                    continue;
                }
                if (procs.slot_profiled(slot) and !procs.guard.ps_ready()) continue;
                slot.phase = .running;
                starts[index] = true;
            },
            .command_pending => {
                slot.phase = .running;
                sends[index] = true;
            },
            .running => {
                if (slot.cancel != .none and slot.stop == .none and slot.completion == .open)
                    cancels[index] = slot.cancel;
            },
            .releasing => releases[index] = true,
            else => {},
        }
    }
    procs.mutex.unlock(procs.io);
    for (0..TOTAL_SLOTS) |index| {
        if (releases[index]) {
            procs.release(index);
            procs.set_phase(index, .free);
        }
        if (stopped[index]) {
            procs.finish(index);
            continue;
        }
        if (starts[index]) {
            // An idle pooled shell that a command took for a shell of its own.
            if (procs.slots[index].child_live) procs.release(index);
            procs.start_shell(index);
            procs.send_command(index);
        }
        if (sends[index]) {
            if (!procs.warm_key_current(index)) {
                procs.release(index);
                procs.start_shell(index);
            }
            procs.send_command(index);
        }
        if (cancels[index] != .none) {
            const slot = &procs.slots[index];
            slot.stop = cancels[index];
            if (slot.pooled and slot.child_live and slot.child.end == null) {
                if (!slot.pool_killed) procs.pool_kill(index);
            } else if (!IS_WINDOWS and slot.eof_group != null) {
                procs.end_eof_group(slot);
                procs.close_channels(index);
            } else if (slot.child_live and slot.child.end == null) slot.child.cancel(GRACE_NS);
        }
        procs.check_end(index);
    }
    procs.refill();
}

fn set_phase(procs: *Procs, index: usize, phase: Phase) void {
    procs.mutex.lockUncancelable(procs.io);
    procs.slots[index].phase = phase;
    procs.mutex.unlock(procs.io);
}

/// Keep a spare for the active profile only. Leave half the slots free.
fn refill(procs: *Procs) void {
    if (!procs.warm or procs.warm_failures >= WARM_FAILURES_MAX or procs.quit.load(
        .acquire,
    )) return;
    for (0..procs.profiles.len) |profile| {
        if (procs.profiles[profile] != null and !procs.guard.ps_ready()) continue;
        const chosen = blk: {
            procs.mutex.lockUncancelable(procs.io);
            defer procs.mutex.unlock(procs.io);
            if (profile != procs.warm_profile) break :blk null;
            var free: u32 = 0;
            var first_free: ?usize = null;
            for (procs.slots[0..MODEL_POOL_MAX], 0..) |slot, index| {
                if ((slot.phase == .warm or slot.phase == .warming) and slot.profile == profile)
                    break :blk null;
                if (slot.phase == .free) {
                    free += 1;
                    if (first_free == null) first_free = index;
                }
            }
            if (free <= MODEL_POOL_MAX / 2) break :blk null;
            const index = first_free.?;
            procs.slots[index].phase = .warming;
            procs.slots[index].profile = @intCast(profile);
            procs.slots[index].job = false;
            procs.slots[index].plain = procs.warm_plain;
            procs.slots[index].cancel = .none;
            procs.slots[index].pooled = true;
            procs.pool_order += 1;
            procs.slots[index].idle_order = procs.pool_order;
            break :blk index;
        };
        const index = chosen orelse continue;
        procs.start_shell(index);
        const slot = &procs.slots[index];
        if (slot.child_live and slot.child.end == null) {
            procs.warm_failures = 0;
            procs.mutex.lockUncancelable(procs.io);
            const current = slot.profile == procs.warm_profile and slot.plain == procs.warm_plain;
            slot.phase = if (current) .warm else .releasing;
            procs.mutex.unlock(procs.io);
            if (!current) procs.wake();
        } else {
            procs.warm_failures += 1;
            procs.release(index);
            procs.set_phase(index, .free);
        }
    }
}

/// Called by the process thread just before it sends a command to a warm shell.
fn warm_key_current(procs: *Procs, index: usize) bool {
    const slot = &procs.slots[index];
    const base = procs.profiles[slot.profile] orelse return true;
    if (base.source == null) return true;
    var state: std.heap.ArenaAllocator = .init(procs.gpa);
    defer state.deinit();
    const snapshot = base.for_launch(state.allocator()) catch return false;
    return snapshot.key() == slot.launch_key;
}

/// Starts the shell of a slot. On POSIX it waits on its socket for the command; on Windows
/// the command is in its argv. A start that fails leaves `child.end` set (or `missing`).
fn start_shell(procs: *Procs, index: usize) void {
    const slot = &procs.slots[index];
    assert(!slot.child_live);
    slot.output = .{};
    slot.err_output = .{};
    slot.cwd.clearRetainingCapacity();
    slot.cwd_over = false;
    slot.stop = .none;
    slot.missing = .empty;
    slot.inherited_sandbox = false;
    slot.report_inherited_sandbox = false;
    slot.sandboxed = false;
    slot.draining = false;
    slot.eof_drain_deadline_ns = 0;
    slot.failed = null;
    slot.started_ns = procs.clock.monotonic_ns();
    slot.pool_keep = false;
    slot.env_generation = procs.env_generation;
    slot.profile_generation = procs.profile_generation;
    var arena_state: std.heap.ArenaAllocator = .init(procs.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var profile_copy: Profile = undefined;
    var profile: ?*const Profile = null;
    const base_profile = if (slot.plain) null else procs.profiles[slot.profile];
    if (base_profile) |base| {
        profile_copy = base.for_launch(arena) catch |err| {
            slot.fail_start(switch (err) {
                error.PathUnresolved => .access_denied,
                error.OutOfMemory => .system_resources,
            });
            return;
        };
        if (base.source != null) slot.launch_key = profile_copy.key();
        if (procs.proxy) |proxy| {
            if (base.net.mode == .allowlist and base.net.http_port != 0) {
                if (proxy.add_token(procs.io)) |added| {
                    slot.proxy_shell = added.shell;
                    slot.proxy_token = added.token;
                    profile_copy.net.token = &slot.proxy_token;
                } else |_| {
                    // No token: the proxy refuses this shell, so its network stays closed.
                    profile_copy.net.token = "";
                }
            }
        }
        profile = &profile_copy;
    }

    if (IS_WINDOWS) {
        procs.start_windows(index, arena, profile);
    } else {
        procs.start_posix(index, arena, profile);
    }
}

fn start_windows(
    procs: *Procs,
    index: usize,
    arena: std.mem.Allocator,
    profile: ?*const Profile,
) void {
    const slot = &procs.slots[index];
    const env = switch (procs.shell_kind) {
        .bash => windows_env(arena, procs.env) catch {
            slot.fail_start(.system_resources);
            return;
        },
        .powershell => procs.env,
    };
    const command = switch (procs.shell_kind) {
        .bash => slot.command.items,
        .powershell => powershell_command(
            arena,
            procs.powershell_version,
            slot.command.items,
        ) catch {
            slot.fail_start(.system_resources);
            return;
        },
    };
    const bash_argv = [_][]const u8{ procs.bash, "--noprofile", "--norc", "-c", command };
    // pi 1.6.0 dist/utils/shell.js:121-146: use the executable directly, not cmd.exe.
    const ps_argv = [_][]const u8{
        procs.bash, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
        "-Command", command,
    };
    const options: process.Child.Options = .{
        .argv = switch (procs.shell_kind) {
            .bash => &bash_argv,
            .powershell => &ps_argv,
        },
        .env = env,
        .cwd = procs.root,
        .capture_max = Child.STDOUT_BURST_MAX,
    };
    procs.spawn(index, arena, profile, options);
}

fn start_posix(
    procs: *Procs,
    index: usize,
    arena: std.mem.Allocator,
    profile: ?*const Profile,
) void {
    const slot = &procs.slots[index];
    const pair = socket_pair() orelse {
        slot.fail_start(.system_resources);
        return;
    };
    const err_pipe = fd_module.pipe_cloexec() catch {
        fd_module.close_pair(pair);
        slot.fail_start(.system_resources);
        return;
    };
    const cwd_pipe = fd_module.pipe_cloexec() catch {
        fd_module.close_pair(pair);
        fd_module.close_pair(err_pipe);
        slot.fail_start(.system_resources);
        return;
    };
    const pooled_argv = [_][]const u8{ procs.bash, "--noprofile", "--norc", "-s" };
    const options: process.Child.Options = .{
        // $0 stays the bash path (bash's own messages start with it); $1 is the root.
        .argv = if (slot.pooled) &pooled_argv else &.{
            procs.bash,
            "--noprofile",
            "--norc",
            "-c",
            if (slot.fresh) FRESH_SCRIPT else WARM_SCRIPT,
            procs.bash,
            procs.root,
        },
        .env = procs.env,
        .cwd = procs.root,
        .stdio = .{
            .in_out = pair[1],
            .err = err_pipe[1],
            .fd3 = if (slot.pooled) null else cwd_pipe[1],
        },
    };
    procs.spawn(index, arena, profile, options);
    slot.pool_socket = if (slot.pooled) proc_tree.socket_id(pair[1]) else 0;
    fd_module.close(pair[1]);
    fd_module.close(err_pipe[1]);
    fd_module.close(cwd_pipe[1]);
    if (slot.pooled) fd_module.close(cwd_pipe[0]);
    const ends = std.EnumArray(Channel, Fd).init(.{
        .socket = pair[0],
        .err = err_pipe[0],
        .cwd = if (slot.pooled) -1 else cwd_pipe[0],
    });
    const started = slot.child_live and slot.child.end == null;
    for (std.enums.values(Channel)) |channel| {
        const fd = ends.get(channel);
        if (fd < 0) continue;
        if (started and slot.child.end == null) {
            if (fd_module.set_nonblock(fd)) |_| {
                if (procs.loop.watch_fd(
                    fd,
                    .{ .read = true },
                    token(index, PART_CHANNEL + @backingInt(channel)),
                )) |_| {
                    slot.fds.set(channel, fd);
                    continue;
                } else |_| {}
            } else |_| {}
            // A channel the loop cannot watch: the shell cannot run a command.
            slot.child.kill();
        }
        fd_module.close(fd);
    }
    if (slot.pooled and slot.child_live and slot.child.end == null) {
        if (!send_all(slot.fds.get(.socket), &.{POOL_START})) slot.child.kill();
    }
}

fn spawn(
    procs: *Procs,
    index: usize,
    arena: std.mem.Allocator,
    profile: ?*const Profile,
    options: process.Child.Options,
) void {
    const slot = &procs.slots[index];
    var missing: Capabilities = .empty;
    const inherit = profile != null and procs.guard.nested and procs.allow_inherited_sandbox;
    const accepted: Capabilities = if (inherit) .full else procs.accepted;
    const prepared = guard_module.prepare(arena, &procs.guard, .{
        .profile = profile,
        .options = options,
        .accepted = accepted,
        .self_exe = procs.self_exe,
    }, &missing) catch |err| switch (err) {
        error.PathUnresolved => {
            slot.fail_start(.access_denied);
            return;
        },
        error.CapabilityMissing => {
            slot.missing = missing;
            slot.fail_start(.access_denied);
            return;
        },
        error.OutOfMemory => {
            slot.fail_start(.system_resources);
            return;
        },
    };
    slot.child.start(procs.gpa, &procs.loop, prepared, token(index, 0));
    slot.child_live = true;
    slot.pid.store(@intCast(slot.child.os.pid), .release);
    slot.inherited_sandbox = inherit;
    slot.sandboxed = profile != null and !inherit and procs.guard.available and
        procs.guard.kind != .passthrough;
}

// A shell that waits in the pool has not run a command. Claim the notice only at dispatch.
var inherited_sandbox_seen: std.atomic.Value(bool) = .init(false);

/// Sends the slot's command to its warm shell and arms the time limit. A warm shell that
/// died while it waited is replaced by a fresh one first.
fn send_command(procs: *Procs, index: usize) void {
    const slot = &procs.slots[index];
    if (!IS_WINDOWS) {
        for (0..SEND_ATTEMPTS_MAX) |attempt| {
            if (slot.failed != null) return;
            const socket = slot.fds.get(.socket);
            if (slot.child_live and slot.child.end == null and socket >= 0) {
                if (slot.keep_group and !slot.pooled and procs.records_dir.len != 0 and
                    builtin.os.tag == .macos)
                {
                    const Register = *const @TypeOf(group_records.session);
                    const register: Register = if (slot.fresh)
                        group_records.session
                    else
                        group_records.register;
                    slot.group_file = register(
                        procs.io,
                        procs.records_dir,
                        slot.child.os.pid,
                    ) catch {
                        // Do not launch an unowned command if its record cannot be saved.
                        slot.child.kill();
                        return;
                    };
                }
                slot.started_ns = procs.clock.monotonic_ns();
                const sent = if (slot.pooled) procs.pool_send(index) else send_all(
                    socket,
                    &.{ @tagName(slot.streams), "\x00", slot.command.items, "\x00" },
                );
                if (sent) {
                    slot.child.os.keep_group = slot.keep_group and !slot.pooled;
                    slot.child.os.keep_session = slot.fresh;
                    break;
                }
            }
            if (attempt + 1 == SEND_ATTEMPTS_MAX) {
                // A fresh shell refused the command too: it ends with its own end.
                if (slot.child_live) slot.child.kill();
                return;
            }
            // The warm shell is gone: start a fresh one for the command.
            procs.release(index);
            procs.start_shell(index);
        }
    }
    procs.mutex.lockUncancelable(procs.io);
    slot.output.direct = slot.direct;
    slot.err_output.direct = slot.direct;
    slot.output.spill_name = slot.spill_name;
    slot.err_output.spill_name = slot.spill_name;
    if (slot.inherited_sandbox) {
        const first = !inherited_sandbox_seen.swap(true, .monotonic);
        // A background job uses the outer profile but does not put the notice in its log.
        const foreground = slot.fresh or slot.streams == .split;
        slot.report_inherited_sandbox = first and !slot.job and foreground;
    }
    // A job's whole output goes to a file from its start: its status read names that file.
    // This thread reads the output only after this call, so the file gets every byte.
    if (slot.job and slot.failed == null) {
        if (!slot.output.has_spill() and slot.output.spill_path.items.len == 0)
            slot.output.open_spill(procs);
        slot.streams = .merged;
    }
    slot.job_sent.store(true, .release);
    procs.mutex.unlock(procs.io);
    if (slot.timeout_ns > 0 and slot.child_live and slot.child.end == null) {
        slot.timer = timer_or_null(
            procs.loop.timer_after(slot.timeout_ns, token(index, PART_TIMER)),
        );
    }
}

fn read_channel(procs: *Procs, index: usize, channel: Channel) void {
    if (IS_WINDOWS) return;
    const slot = &procs.slots[index];
    const fd = slot.fds.get(channel);
    if (fd < 0) return;
    var buffer: [READ_CHUNK]u8 = undefined;
    var read_any = false;
    defer if (read_any and !IS_WINDOWS and slot.draining and slot.eof_group != null and
        slot.has_channels())
    {
        const now = procs.clock.monotonic_ns();
        if (now < slot.eof_drain_deadline_ns) {
            const next_ns = @min(EOF_DRAIN_IDLE_NS, slot.eof_drain_deadline_ns - now);
            procs.cancel_timer(index);
            slot.timer = timer_or_null(procs.loop.timer_after(next_ns, token(index, PART_TIMER)));
            if (slot.timer == null) {
                procs.end_eof_group(slot);
                procs.close_channels(index);
            }
        } else {
            procs.cancel_timer(index);
            procs.end_eof_group(slot);
            procs.close_channels(index);
        }
    };
    var reads: u32 = 0;
    while (reads < 64) : (reads += 1) {
        const n = std.c.read(fd, &buffer, buffer.len);
        if (n > 0) {
            read_any = true;
            procs.mutex.lockUncancelable(procs.io);
            if (slot.pooled) {
                slot.pool_feed(procs, channel, buffer[0..@intCast(n)]);
            } else slot.keep(procs, channel, buffer[0..@intCast(n)]);
            procs.mutex.unlock(procs.io);
            continue;
        }
        if (n < 0) {
            switch (std.c.errno(n)) {
                .AGAIN => return,
                .INTR => continue,
                else => {},
            }
        }
        procs.close_channel(index, channel);
        return;
    }
}

fn close_channel(procs: *Procs, index: usize, channel: Channel) void {
    if (IS_WINDOWS) return;
    const slot = &procs.slots[index];
    const fd = slot.fds.get(channel);
    if (fd < 0) return;
    procs.loop.unwatch_fd(fd) catch unreachable;
    fd_module.close(fd);
    slot.fds.set(channel, -1);
}

fn close_channels(procs: *Procs, index: usize) void {
    for (std.enums.values(Channel)) |channel| procs.close_channel(index, channel);
}

fn cancel_timer(procs: *Procs, index: usize) void {
    const slot = &procs.slots[index];
    if (slot.timer) |timer| _ = procs.loop.timer_cancel(timer) catch unreachable;
    slot.timer = null;
}

/// Ends a running slot when its program and its output are both done; frees a warm shell
/// that died.
fn check_end(procs: *Procs, index: usize) void {
    const slot = &procs.slots[index];
    const phase = blk: {
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);
        break :blk slot.phase;
    };
    switch (phase) {
        .warm => {
            if (slot.child_live and slot.child.end != null) {
                procs.release(index);
                procs.set_phase(index, .free);
            }
        },
        .running => {
            if (slot.failed == null and slot.pool_done()) {
                procs.pool_end(index);
                return;
            }
            if (slot.failed == null) {
                if (!slot.child_live) return;
                if (slot.child.end == null) return;
                if (IS_WINDOWS) {
                    if (!slot.child.done()) return;
                } else if (slot.has_channels()) return;
            }
            // Fresh shells commit at EOF, not at leader exit. A prior timeout wins.
            procs.mutex.lockUncancelable(procs.io);
            slot.completion = .committed;
            if (slot.stop == .none) slot.stop = slot.cancel;
            procs.mutex.unlock(procs.io);
            if (!IS_WINDOWS) if (slot.eof_group) |group| {
                if (slot.stop == .none) {
                    slot.group_full = !procs.keep_group(
                        .{ .handle = group, .number = slot.pid.load(.acquire) },
                        slot.group_file,
                    );
                } else procs.end_recorded(group, slot.group_file);
                slot.eof_group = null;
                slot.group_file = null;
            };
            procs.finish(index);
        },
        else => {},
    }
}

fn finish(procs: *Procs, index: usize) void {
    const slot = &procs.slots[index];
    procs.cancel_timer(index);
    if (!slot.pool_keep) procs.close_channels(index);
    procs.mutex.lockUncancelable(procs.io);
    slot.pool_flush(procs);
    if (!slot.add_stderr) finish_streams(procs, slot);
    slot.ended_ns = procs.clock.monotonic_ns();
    slot.phase = .ended;
    var build_slot = slot.build_slot;
    slot.build_slot = null;
    procs.mutex.unlock(procs.io);
    // Free the build slot before a waiter sees the end, so that it can take it at once.
    if (build_slot) |*held| held.release(procs.io);
    slot.job_sent.store(true, .release);
    slot.done.set(procs.io);
}

fn finish_streams(procs: *Procs, slot: *Slot) void {
    if (procs.subagent_output and !slot.job and !slot.recovery_failed) {
        slot.finish_recovery_vault(procs);
    }
    slot.output.finish_redactor(procs);
    slot.err_output.finish_redactor(procs);
    if (slot.streams == .split or slot.err_output.total > 0) {
        slot.output.join(&slot.err_output, procs);
    }
    slot.output.finish(procs);
    slot.err_output.finish(procs);
}

fn end_eof_group(procs: *Procs, slot: *Slot) void {
    if (slot.eof_group) |group| procs.end_recorded(group, slot.group_file);
    slot.eof_group = null;
    slot.group_file = null;
}

/// Frees what the slot holds; its phase is the caller's.
fn release(procs: *Procs, index: usize) void {
    const slot = &procs.slots[index];
    procs.cancel_timer(index);
    procs.close_channels(index);
    if (!IS_WINDOWS and slot.eof_group != null) procs.end_eof_group(slot);
    if (slot.child_live) {
        slot.pid.store(0, .release);
        slot.child.deinit();
        slot.child_live = false;
    }
    // A failed or signalled command did not transfer a group. Leave its record
    // for the validated sweep; the old leader PID alone cannot prove it empty.
    slot.group_file = null;
    slot.output.deinit(procs.gpa, procs.io);
    slot.err_output.deinit(procs.gpa, procs.io);
    // `release` can replace a warm shell while its command is marked running.
    procs.mutex.lockUncancelable(procs.io);
    slot.recovery_tail.clearAndFree(procs.gpa);
    slot.recovery_bytes = 0;
    if (slot.recovery_vault) |*rv| rv.deinit(procs.gpa);
    slot.recovery_vault = null;
    if (slot.recovery_mask.kept.items.len > 0) {
        std.crypto.secureZero(u8, slot.recovery_mask.kept.items);
    }
    slot.recovery_mask.deinit(procs.gpa);
    slot.recovery_mask = .{};
    slot.recovery_failed = false;
    var build_slot = slot.build_slot;
    slot.build_slot = null;
    procs.mutex.unlock(procs.io);
    if (build_slot) |*held| held.release(procs.io);
    slot.cwd.deinit(procs.gpa);
    slot.cwd = .empty;
    if (slot.proxy_shell) |shell| {
        if (procs.proxy) |proxy| proxy.remove_token(procs.io, shell);
        slot.proxy_shell = null;
    }
    slot.failed = null;
    slot.draining = false;
    slot.eof_drain_deadline_ns = 0;
    slot.pool_keep = false;
    slot.pool_reset();
}

/// The pooled shell's command ended with its markers: its job's group goes to the run, and the
/// shell stays for the next command unless the command left processes behind.
fn pool_end(procs: *Procs, index: usize) void {
    // Windows does not lend pooled shells or track POSIX process groups.
    if (IS_WINDOWS) unreachable;
    const slot = &procs.slots[index];
    procs.cancel_timer(index);
    procs.mutex.lockUncancelable(procs.io);
    slot.completion = .committed;
    if (slot.stop == .none) slot.stop = slot.cancel;
    procs.mutex.unlock(procs.io);
    var keep = slot.child_live and slot.child.end == null;
    if (slot.pool_job_left and slot.pool_job > 1) {
        keep = false;
        if (!IS_WINDOWS) {
            const group: Child.Group = .{ .leader = slot.pool_job };
            if (slot.keep_group and slot.stop == .none) {
                const members: proc_stacks.GroupMembers = if (slot.child_live and
                    !slot.child.os.reaped) proc_stacks.group_members(
                    procs.io,
                    slot.pool_job,
                    slot.child.os.pid,
                ) else .{};
                slot.group_full = !procs.keep_group(.{
                    .handle = group,
                    .number = slot.pool_job,
                    .pool_members = members,
                }, null);
            } else procs.end_recorded(group, null);
        }
    } else if (keep and slot.pool_job > 1) {
        // A process made since the job began that holds the shell's output (one that left the
        // job's group or session too) can still write: the shell is not lent again.
        const output: proc_tree.Output = .{
            .pipe_read = slot.fds.get(.err),
            .socket = slot.pool_socket,
        };
        if (proc_tree.pipe_writer_since(procs.io, output, slot.pool_job, slot.child.os.pid))
            keep = false;
    }
    // A process left behind can still write: its pipes go to the run, not the next command.
    if (!keep) procs.retire_channels(slot);
    slot.pool_keep = keep;
    procs.finish(index);
}

/// Kills the pooled shell's descendants by their parent links (each child with its group),
/// then gives the shell SHELL_GRACE_NS to write its markers.
fn pool_kill(procs: *Procs, index: usize) void {
    if (IS_WINDOWS) unreachable;
    const slot = &procs.slots[index];
    slot.pool_killed = true;
    _ = proc_tree.kill_descendants(procs.io, slot.child.os.pid);
    procs.cancel_timer(index);
    slot.timer = timer_or_null(procs.loop.timer_after(SHELL_GRACE_NS, token(index, PART_TIMER)));
    if (slot.timer == null) slot.child.kill();
}

/// Whether the pooled shell of `slots[index]` goes back to the pool after its command.
fn pool_idle(procs: *Procs, index: usize) bool {
    const slot = &procs.slots[index];
    if (!slot.pooled or !slot.pool_keep or !slot.child_live or slot.child.end != null)
        return false;
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    if (!procs.slot_current(slot)) return false;
    var idle: u32 = 0;
    for (procs.slots[0..MODEL_POOL_MAX]) |other| {
        if (other.phase == .warm and other.pooled and other.profile == slot.profile and
            other.plain == slot.plain) idle += 1;
    }
    return idle < POOL_WARM;
}

/// Puts the pooled shell of `slots[index]` back in the pool, with no output of its command.
/// The caller owns the ended slot; its timer ended with the command.
fn pool_rest(procs: *Procs, index: usize) void {
    const slot = &procs.slots[index];
    assert(slot.timer == null);
    slot.output.deinit(procs.gpa, procs.io);
    slot.err_output.deinit(procs.gpa, procs.io);
    slot.cwd.clearRetainingCapacity();
    slot.cwd_over = false;
    slot.stop = .none;
    slot.failed = null;
    slot.group_full = false;
    procs.mutex.lockUncancelable(procs.io);
    defer procs.mutex.unlock(procs.io);
    slot.recovery_tail.clearRetainingCapacity();
    slot.recovery_bytes = 0;
    if (slot.recovery_vault) |*rv| rv.deinit(procs.gpa);
    slot.recovery_vault = null;
    if (slot.recovery_mask.kept.items.len > 0) {
        std.crypto.secureZero(u8, slot.recovery_mask.kept.items);
    }
    slot.recovery_mask.deinit(procs.gpa);
    slot.recovery_mask = .{};
    slot.recovery_failed = false;
    slot.pool_keep = false;
    slot.pool_reset();
    procs.pool_order += 1;
    slot.idle_order = procs.pool_order;
    // A change that came while `pool_idle` let go of the mutex: the shell goes.
    slot.phase = if (procs.slot_current(slot)) .warm else .releasing;
}

/// Whether the shell of `slot` has the environment and the profiles in force: no change waits
/// and none came since it started. The caller holds the mutex.
fn slot_current(procs: *const Procs, slot: *const Slot) bool {
    if (procs.env_next != null or slot.env_generation != procs.env_generation) return false;
    if (procs.profiles_next != null) return false;
    return slot.profile_generation == procs.profile_generation;
}

test "harness procs: live sandbox: a shell of an older environment or profile is not current" {
    const gpa = std.testing.allocator;
    const procs = try gpa.create(Procs);
    defer gpa.destroy(procs);
    const slot = try gpa.create(Slot);
    defer gpa.destroy(slot);
    procs.env_next = null;
    procs.profiles_next = null;
    procs.env_generation = 3;
    procs.profile_generation = 5;
    slot.env_generation = 3;
    slot.profile_generation = 5;
    try std.testing.expect(procs.slot_current(slot));
    // Profiles that the thread put in force after the shell came back.
    procs.profile_generation = 6;
    try std.testing.expect(!procs.slot_current(slot));
    procs.profile_generation = 5;
    // Profiles that wait for the thread.
    procs.profiles_next = .{ .profiles = &.{}, .proxy = null, .allow_inherited_sandbox = false };
    try std.testing.expect(!procs.slot_current(slot));
    procs.profiles_next = null;
    // A new environment.
    procs.env_generation = 4;
    try std.testing.expect(!procs.slot_current(slot));
}

/// Sends the slot's command to its pooled shell with a new token.
fn pool_send(procs: *Procs, index: usize) bool {
    const slot = &procs.slots[index];
    var raw: [POOL_TOKEN_LEN / 2]u8 = undefined;
    procs.io.random(&raw);
    const script = &slot.pool_script;
    script.clearRetainingCapacity();
    pool_script(procs.gpa, script, &std.fmt.bytesToHex(raw, .lower), slot.command.items, procs.root) catch
        return false;
    procs.mutex.lockUncancelable(procs.io);
    slot.pool_reset();
    slot.pool_token = std.fmt.bytesToHex(raw, .lower);
    slot.pool_sent = true;
    procs.mutex.unlock(procs.io);
    return send_all(slot.fds.get(.socket), &.{script.items});
}

/// The lines a pooled shell gets for one command: the command into a variable through a
/// here-document, a job that enters `cwd` and evaluates it with no stdin, then the markers.
fn pool_script(
    gpa: std.mem.Allocator,
    script: *std.ArrayList(u8),
    tok: []const u8,
    command: []const u8,
    cwd: []const u8,
) error{OutOfMemory}!void {
    const parts = [_][]const u8{
        "IFS= read -r -d '' __ymir_c <<'__YMIR_", tok,         "'\n",
        command,                                  "\n__YMIR_", tok,
        "\n( cd -- ",
    };
    for (parts) |part| try script.appendSlice(gpa, part);
    try script.append(gpa, '\'');
    for (cwd) |byte| {
        if (byte == '\'') try script.appendSlice(gpa, "'\\''") else try script.append(gpa, byte);
    }
    try script.append(gpa, '\'');
    const tail = [_][]const u8{
        " || exit 125; trap 'printf \"\\036YMIRP", tok,
        " %s\\036\" \"$PWD\" >&2' EXIT; eval \"$__ymir_c\" ) </dev/null &\n" ++
            "__ymir_j=$!\nwait $__ymir_j 2>/dev/null\n__ymir_r=$?\nprintf '\\036YMIRE",
        tok,                                       " %d\\036' $__ymir_r; printf '\\036YMIRB",
        tok,
        " %d\\036' $__ymir_j >&2; if kill -0 -- -$__ymir_j 2>/dev/null; then " ++
            "printf '\\036YMIRJ",
        tok,                                       " %d\\036' $__ymir_j >&2; fi; printf '\\036YMIRE",
        tok,                                       " %d\\036' $__ymir_r >&2\n",
    };
    for (tail) |part| try script.appendSlice(gpa, part);
}

fn send_all(socket: Fd, parts: []const []const u8) bool {
    if (IS_WINDOWS) return false;
    for (parts) |part| {
        var rest = part;
        var attempts: u32 = 0;
        while (rest.len > 0) : (attempts += 1) {
            if (attempts > 1_000_000) return false;
            const flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;
            const n = std.c.send(socket, rest.ptr, rest.len, flags);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                continue;
            }
            if (n < 0) {
                switch (std.c.errno(n)) {
                    .INTR => continue,
                    .AGAIN => {
                        var poll_fd = [1]std.c.pollfd{
                            .{ .fd = socket, .events = std.c.POLL.OUT, .revents = 0 },
                        };
                        if (std.c.poll(&poll_fd, 1, SEND_TIMEOUT_S * 1000) <= 0) return false;
                        continue;
                    },
                    else => return false,
                }
            }
            return false;
        }
    }
    return true;
}

/// A Unix socket pair: [0] the harness's end (non-blocking), [1] the shell's. Both close on
/// exec; macOS: no SIGPIPE on the harness's end.
pub fn socket_pair() ?[2]Fd {
    return socket_pair_checked() catch null;
}

pub const SocketPairError = error{ Unsupported, Create, CloseOnExec, Nonblocking };

/// Like `socket_pair`, with the failed setup step for callers that report it.
pub fn socket_pair_checked() SocketPairError![2]Fd {
    if (IS_WINDOWS) return error.Unsupported;
    const c = std.c;
    var pair: [2]Fd = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return error.Create;
    errdefer fd_module.close_pair(pair);
    fd_module.set_cloexec(pair[0]) catch return error.CloseOnExec;
    fd_module.set_cloexec(pair[1]) catch return error.CloseOnExec;
    fd_module.set_nonblock(pair[0]) catch return error.Nonblocking;
    if (builtin.os.tag.isDarwin()) {
        const SO_NOSIGPIPE: c_int = 0x1022;
        const on: c_int = 1;
        _ = c.setsockopt(pair[0], c.SOL.SOCKET, SO_NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
    }
    return pair;
}

/// The most PATH folders `find_bash` looks in.
const PATH_DIRS_MAX = 256;

fn env_value(env: []const []const u8, name: []const u8) ?[]const u8 {
    for (env) |entry| {
        if (entry.len <= name.len or entry[name.len] != '=') continue;
        const same = if (IS_WINDOWS) std.ascii.eqlIgnoreCase(
            entry[0..name.len],
            name,
        ) else std.mem.eql(u8, entry[0..name.len], name);
        if (same) return entry[name.len + 1 ..];
    }
    return null;
}

/// System32\bash.exe starts WSL, not a bash of this machine: never use it.
fn is_wsl_launcher(path: []const u8) bool {
    return std.ascii.findIgnoreCase(path, "system32") != null;
}

/// POSIX starts /bin/bash and reports the actual spawn error. Windows looks for Git Bash.
pub fn find_bash(
    arena: std.mem.Allocator,
    io: Io,
    env: []const []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (!IS_WINDOWS) return "/bin/bash";
    var candidates: std.ArrayList([]const u8) = .empty;
    const name = "bash.exe";
    {
        const roots = [_]struct { key: []const u8, sub: []const u8 }{
            .{ .key = "ProgramW6432", .sub = "Git\\bin\\bash.exe" },
            .{ .key = "ProgramFiles", .sub = "Git\\bin\\bash.exe" },
            .{ .key = "ProgramFiles(x86)", .sub = "Git\\bin\\bash.exe" },
            .{ .key = "LOCALAPPDATA", .sub = "Programs\\Git\\bin\\bash.exe" },
        };
        for (roots) |root| {
            const value = env_value(env, root.key) orelse continue;
            try candidates.append(arena, try std.fs.path.join(arena, &.{ value, root.sub }));
        }
    }
    if (env_value(env, "PATH")) |path| {
        var folders = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
        var count: u32 = 0;
        while (folders.next()) |folder| : (count += 1) {
            if (count >= PATH_DIRS_MAX) break;
            try candidates.append(arena, try std.fs.path.join(arena, &.{ folder, name }));
        }
    }
    for (candidates.items) |candidate| {
        if (IS_WINDOWS and is_wsl_launcher(candidate)) continue;
        const stat = Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (stat.kind == .file) return candidate;
    }
    return null;
}

/// Git Bash on Windows: it starts in the working folder (CHERE_INVOKING) and its home is the
/// user's profile folder.
fn windows_env(
    arena: std.mem.Allocator,
    env: []const []const u8,
) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var profile: []const u8 = "";
    for (env) |entry| {
        if (std.ascii.startsWithIgnoreCase(entry, "USERPROFILE="))
            profile = entry["USERPROFILE=".len..];
        if (std.ascii.startsWithIgnoreCase(
            entry,
            "HOME=",
        ) or std.ascii.startsWithIgnoreCase(entry, "CHERE_INVOKING=")) continue;
        try out.append(arena, entry);
    }
    try out.append(arena, "CHERE_INVOKING=1");
    if (profile.len > 0) try out.append(arena, try arena.print("HOME={s}", .{profile}));
    return out.items;
}

test {
    // The live tests skip on Windows; these references keep the Windows code analyzed by a
    // Windows test build.
    _ = &Procs.start;
    _ = &Procs.deinit;
    _ = &Procs.submit;
    _ = &Procs.wait;
    _ = &Procs.take;
    _ = &Procs.peek;
    _ = &Procs.cancel;
    _ = &Procs.find_job;
    _ = &Procs.warm_count;
    _ = &find_bash;
}

/// `input` through a `SetpgidFilter` in two reads split at `split`, into `out`.
fn filter_setpgid(input: []const u8, split: usize, out: []u8) []const u8 {
    var filter: SetpgidFilter = .{};
    var len: usize = 0;
    for ([_][]const u8{ input[0..split], input[split..] }) |read| {
        var rest = read;
        for (0..2 * read.len + 1) |_| {
            if (rest.len == 0) break;
            const piece = filter.next(&rest);
            @memcpy(out[len..][0..piece.len], piece);
            len += piece.len;
        }
    }
    const last = filter.finish();
    @memcpy(out[len..][0..last.len], last);
    return out[0 .. len + last.len];
}

// reference: src/harness/pool_env_test.odin:37
test "harness procs: drop setpgid line" {
    const note = "/bin/bash: child setpgid (4451 to 4451): Operation not permitted\nreal\n";
    const keep = "x /bin/bash: child setpgid (1 to 1): Operation not permitted\n" ++
        "/bin/bash: child setpgid (a to 1): Operation not permitted\n";
    const cases = [_][2][]const u8{
        .{ note, "real\n" },
        .{ "a\n/bin/bash: child setpgid (1 to 2): Operation not permitted", "a\n" },
        .{ keep, keep },
        .{ "plain\n", "plain\n" },
    };
    var buffer: [256]u8 = undefined;
    // Each split point: whole, split lines, reads that start mid-line.
    for (cases) |case| for (0..case[0].len + 1) |split| {
        try std.testing.expectEqualStrings(case[1], filter_setpgid(case[0], split, &buffer));
    };
}

test "harness procs: find_bash finds a bash and never the WSL launcher" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect(is_wsl_launcher("C:\\Windows\\System32\\bash.exe"));
    try std.testing.expect(!is_wsl_launcher("C:\\Program Files\\Git\\bin\\bash.exe"));
    try std.testing.expectEqualStrings("a=b", env_value(&.{ "PATHX=1", "PATH=a=b" }, "PATH").?);
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const found = (try find_bash(
        arena_state.allocator(),
        std.testing.io,
        &.{"PATH=/usr/bin:/bin"},
    )).?;
    try std.testing.expect(std.mem.endsWith(u8, found, "/bash"));
}

test "V3B procs recovery finish_streams: preserves recovery_mask when redactor is null and flushes split vault secret when active" {
    const gpa = std.testing.allocator;

    // (a) With redactor == null, finish_streams must not finalize recovery_mask.
    {
        var procs: Procs = undefined;
        procs.gpa = gpa;
        procs.io = std.testing.io;
        procs.root = "";
        procs.spill_dir = "";
        procs.spill_run = 0;
        procs.spill_number = 0;
        procs.secrets = null;
        procs.redactor = null;
        procs.subagent_output = true;

        var slot: Slot = .{};
        defer {
            slot.output.deinit(gpa, procs.io);
            slot.err_output.deinit(gpa, procs.io);
            slot.recovery_tail.deinit(gpa);
            if (slot.recovery_vault) |*rv| rv.deinit(gpa);
            slot.recovery_mask.deinit(gpa);
        }

        // Trailing partial secret-shaped token is held by FileMask when final == false.
        slot.keep(&procs, .socket, "prefix ghp_partial");
        try std.testing.expect(slot.recovery_mask.kept.items.len > slot.recovery_mask.from);
        const before_len = slot.recovery_tail.items.len;
        const held_before = slot.recovery_mask.kept.items.len - slot.recovery_mask.from;

        finish_streams(&procs, &slot);

        try std.testing.expectEqual(before_len, slot.recovery_tail.items.len);
        try std.testing.expectEqual(
            held_before,
            slot.recovery_mask.kept.items.len - slot.recovery_mask.from,
        );
        try std.testing.expect(slot.recovery_vault == null);
    }

    // (b) With an active redactor, a secret split at the end of recovery output is flushed
    // through recovery_vault and redacted without finalizing recovery_mask.
    {
        const secret = "sk_live_V3B_recovery_tail_987654";
        var redactor = try vault_redact.Redactor.init(
            gpa,
            &.{.{ .bytes = secret, .strength = .strong }},
        );
        defer redactor.deinit(gpa);

        var procs: Procs = undefined;
        procs.gpa = gpa;
        procs.io = std.testing.io;
        procs.root = "";
        procs.spill_dir = "";
        procs.spill_run = 0;
        procs.spill_number = 0;
        procs.secrets = null;
        procs.redactor = &redactor;
        procs.subagent_output = true;

        var slot: Slot = .{};
        defer {
            slot.output.deinit(gpa, procs.io);
            slot.err_output.deinit(gpa, procs.io);
            slot.recovery_tail.deinit(gpa);
            if (slot.recovery_vault) |*rv| rv.deinit(gpa);
            slot.recovery_mask.deinit(gpa);
        }

        slot.keep(&procs, .socket, "before " ++ secret[0..14]);
        slot.keep(&procs, .socket, secret[14..] ++ " after\n");
        finish_streams(&procs, &slot);

        try std.testing.expect(slot.recovery_vault != null);
        try std.testing.expect(slot.recovery_vault.?.finished);
        try std.testing.expectEqual(@as(usize, 0), slot.recovery_vault.?.tail_len);
        try std.testing.expect(
            std.mem.find(u8, slot.recovery_tail.items, vault_redact.REDACTED_MARKER) != null,
        );
        try std.testing.expect(std.mem.find(u8, slot.recovery_tail.items, "after\n") != null);
        try std.testing.expect(std.mem.find(u8, slot.recovery_tail.items, secret) == null);
        try std.testing.expect(std.mem.find(u8, slot.recovery_tail.items, secret[0..14]) == null);
    }
}

test "V3B procs merge_err: flushes output vault_stream before newline separator check" {
    const gpa = std.testing.allocator;
    const secret = "sk_live_V3B_merge_err_secret_1234";
    var redactor = try vault_redact.Redactor.init(
        gpa,
        &.{.{ .bytes = secret, .strength = .strong }},
    );
    defer redactor.deinit(gpa);

    var procs: Procs = undefined;
    procs.gpa = gpa;
    procs.io = std.testing.io;
    procs.root = "";
    procs.spill_dir = "";
    procs.spill_run = 0;
    procs.spill_number = 0;
    procs.secrets = null;
    procs.redactor = &redactor;
    procs.subagent_output = false;

    // Case 1: output ends with '\n' while still held inside vault_stream -> no duplicate '\n'.
    {
        var out: Output = .{};
        defer out.deinit(gpa, procs.io);
        var err_out: Output = .{};
        defer err_out.deinit(gpa, procs.io);

        out.append(&procs, "hello\n");
        try std.testing.expectEqual(@as(u64, 0), out.total);
        err_out.append(&procs, "err-line\n");

        out.merge_err(&err_out, &procs);
        // Promoted background job can still append more output after merge_err.
        out.append(&procs, "more " ++ secret ++ "\n");
        out.finish_redactor(&procs);

        try std.testing.expectEqualStrings(
            "hello\nerr-line\nmore " ++ vault_redact.REDACTED_MARKER ++ "\n",
            out.head.items,
        );
    }

    // Case 2: output does not end with '\n' while held inside vault_stream -> inserts '\n'.
    {
        var out: Output = .{};
        defer out.deinit(gpa, procs.io);
        var err_out: Output = .{};
        defer err_out.deinit(gpa, procs.io);

        out.append(&procs, "hello");
        try std.testing.expectEqual(@as(u64, 0), out.total);
        err_out.append(&procs, "err-line\n");

        out.merge_err(&err_out, &procs);
        out.finish_redactor(&procs);

        try std.testing.expectEqualStrings("hello\nerr-line\n", out.head.items);
    }
}

// no reference test: git grep -in powershell a0301b53d -- src
// pi 1.6.0 dist/utils/shell.js:121-146.
test "Windows shell: PowerShell resolver prefers version before location" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const env = &.{
        try arena.print("Path={s}", .{root}),
        try arena.print("ProgramFiles={s}", .{root}),
        try arena.print("SystemRoot={s}", .{root}),
    };
    const places: []const []const []const u8 = &.{
        &.{ "System32", "WindowsPowerShell", "v1.0", "powershell.exe" },
        &.{"powershell.exe"},
        &.{ "PowerShell", "7", "pwsh.exe" },
        &.{"pwsh.exe"},
    };
    try std.testing.expectEqual(null, try find_powershell(arena, io, env));
    for (places) |parts| {
        const path = try std.fs.path.join(arena, parts);
        if (std.fs.path.dirname(path)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
        const expected = try std.fs.path.join(arena, &.{ root, path });
        const found = (try find_powershell(arena, io, env)) orelse return error.ShellNotFound;
        try std.testing.expectEqualStrings(expected, found);
    }
}

// no reference test: git grep -in powershell a0301b53d -- src
// pi 1.6.0 dist/core/tools/powershell.js:5-24.
test "Windows shell: PowerShell 5.1 exit suffix excludes trailing backtick and PS7" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const utf8 = "try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } " ++
        "catch " ++ "{}\n";
    const command = "git push 2>&1 | Select-Object -Last 3";
    const suffix = "\n;\nif ($?) { exit 0 }\n" ++
        "if (($LASTEXITCODE -eq 0) -and " ++
        "(\"$($Error[0].FullyQualifiedErrorId)\" -like \"NativeCommandError*\")) " ++
        "{ exit 0 }\nexit 1";
    try std.testing.expectEqualStrings(
        utf8 ++ command ++ suffix,
        try powershell_command(arena, .v5_1, command),
    );
    try std.testing.expectEqualStrings(
        utf8 ++ command ++ "`",
        try powershell_command(arena, .v5_1, command ++ "`"),
    );
    try std.testing.expectEqualStrings(
        utf8 ++ command,
        try powershell_command(arena, .v7, command),
    );
}

pub const ShellKind = enum { bash, powershell };
pub const PowerShellVersion = enum {
    v5_1,
    v7,

    pub fn label(version: PowerShellVersion) []const u8 {
        return switch (version) {
            .v5_1 => "Windows PowerShell 5.1",
            .v7 => "PowerShell 7",
        };
    }
};

const ShellChoice = struct { kind: ShellKind, executable: []const u8 };

/// Select once at runner start. Without either executable, retain the bash tool and its error.
pub fn find_shell(
    arena: std.mem.Allocator,
    io: Io,
    env: []const []const u8,
) error{OutOfMemory}!ShellChoice {
    if (try find_bash(arena, io, env)) |path| return .{ .kind = .bash, .executable = path };
    if (IS_WINDOWS) {
        if (try find_powershell(arena, io, env)) |path|
            return .{ .kind = .powershell, .executable = path };
    }
    return .{ .kind = .bash, .executable = "" };
}

fn version_for_executable(executable: []const u8) PowerShellVersion {
    const basename = std.fs.path.basenameWindows(executable);
    return if (std.ascii.eqlIgnoreCase(basename, "powershell.exe")) .v5_1 else .v7;
}

// pi 1.6.0 dist/utils/shell.js:121-146: prefer PS7 before either Windows PowerShell path.
fn find_powershell(
    arena: std.mem.Allocator,
    io: Io,
    env: []const []const u8,
) error{OutOfMemory}!?[]const u8 {
    const path = windows_env_value(env, "PATH") orelse "";
    for ([_]PowerShellVersion{ .v7, .v5_1 }) |version| {
        const name = switch (version) {
            .v7 => "pwsh.exe",
            .v5_1 => "powershell.exe",
        };
        var folders = std.mem.tokenizeScalar(u8, path, ';');
        for (0..PATH_DIRS_MAX) |_| {
            const folder = folders.next() orelse break;
            const candidate = try std.fs.path.join(arena, &.{ folder, name });
            if (shell_file(io, candidate)) return candidate;
        }
        const key, const relative = switch (version) {
            .v7 => .{ "ProgramFiles", @as([]const []const u8, &.{ "PowerShell", "7", name }) },
            .v5_1 => .{ "SystemRoot", @as([]const []const u8, &.{
                "System32", "WindowsPowerShell", "v1.0", name,
            }) },
        };
        const root = windows_env_value(env, key) orelse continue;
        if (root.len == 0) continue;
        var parts: [5][]const u8 = undefined;
        parts[0] = root;
        @memcpy(parts[1..][0..relative.len], relative);
        const candidate = try std.fs.path.join(arena, parts[0 .. relative.len + 1]);
        if (shell_file(io, candidate)) return candidate;
    }
    return null;
}

fn windows_env_value(env: []const []const u8, key: []const u8) ?[]const u8 {
    for (env) |entry| {
        const name, const value = std.mem.cutScalar(u8, entry, '=') orelse continue;
        if (std.ascii.eqlIgnoreCase(name, key)) return value;
    }
    return null;
}

fn shell_file(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .file;
}

// pi 1.6.0 dist/core/tools/powershell.js:5-24: UTF-8 and the 5.1 native stderr rule.
fn powershell_command(
    arena: std.mem.Allocator,
    version: PowerShellVersion,
    command: []const u8,
) error{OutOfMemory}![]const u8 {
    const utf8 = "try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8 } " ++
        "catch " ++ "{}\n";
    const suffix = if (version == .v5_1 and !std.mem.endsWith(u8, command, "`"))
        "\n;\nif ($?) { exit 0 }\n" ++
            "if (($LASTEXITCODE -eq 0) -and " ++
            "(\"$($Error[0].FullyQualifiedErrorId)\" -like \"NativeCommandError*\")) " ++
            "{ exit 0 }\nexit 1"
    else
        "";
    return std.mem.concat(arena, u8, &.{ utf8, command, suffix });
}
