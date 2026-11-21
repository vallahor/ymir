//! The host transport: one HTTP client, one request builder with modes, the native SSE path,
//! cancellation, retries with backoff and the renewal of a host-managed login.
//!
//! Threads: each call is one blocking `std.http.Client` request, run by the request task on
//! its own thread. There is no poll loop and no timer: the task blocks in the socket read.
//!
//! The connect (the DNS lookup, the TCP connect and the TLS handshake) runs in a connect task
//! in the caller's `detached` group, because a blocked connect or lookup cannot be
//! interrupted from another thread. The caller waits for the task or for its abort flag. On a
//! cancel the caller sends `stop cancelled` at once and leaves the task: the task ends when
//! the connect returns or at the connect timeout (CONNECT_TIMEOUT_MS), closes the connection
//! without giving it back to the pool and sends no event. `ConnectJob` says who frees what.
//! The host owns the group next to the client and awaits (or cancels) it before the client's
//! `deinit`.
//!
//! The connection pool: the host owns one `std.http.Client` for the whole process. It creates
//! the client at startup with a thread-safe allocator, every request task passes the same
//! pointer to `call`, and the host calls `deinit` after the last task ended. All calls share
//! the client's one `ConnectionPool`: its lists are guarded by `ConnectionPool.mutex` (a
//! `std.Io.Mutex`), which `findConnection`, `addUsed` and `release` take, so calls on
//! different threads can find, use and give back connections at the same time. A reused
//! connection needs no new TCP connect and no new TLS handshake.
//!
//! Cancellation: `Abort.set` may be called from any thread. It sets the flag and shuts the
//! socket of the call's connection down in both directions, or ends the wait for a connect, from the cancelling thread, so a
//! blocked read or write returns at once. The call then sends one `stop cancelled` and no
//! event after it, and marks the connection as closing: a connection that was shut down
//! never goes back to the pool. The flag is also read after every chunk and every event, and
//! it ends a retry backoff at once. A task that runs the call with `io.concurrent` can also
//! be canceled through its future: the next read returns `error.Canceled` and the call
//! returns it with no event.

const std = @import("std");
const assert = std.debug.assert;
const types = @import("types.zig");
const descriptor_mod = @import("descriptor.zig");
const adapter = @import("adapter.zig");

const Descriptor = descriptor_mod.Descriptor;
const Request = types.Request;
const Event = types.Event;

/// The most attempts after the first for a retryable failure in one turn.
pub const RETRY_MAX: u32 = 4;
pub const BACKOFF_MS_FIRST: u32 = 500;
pub const BACKOFF_MS_MAX: u32 = 8_000;
/// The bytes read from the connection at a time.
pub const CHUNK_BYTES: u32 = 16 * 1024;
/// The longest connect (with the DNS lookup and the TLS handshake). It also bounds the life of
/// a connect task that a cancel left.
pub const CONNECT_TIMEOUT_MS: u32 = 10_000;

/// The turn's abort flag and the socket that `set` shuts down. Not copied after the first call.
pub const Abort = struct {
    event: std.Io.Event = .unset,
    /// Guards `stream`: `set` never shuts down a socket that the call already gave back.
    mutex: std.Io.Mutex = .init,
    /// The socket of the call's connection while a request is in flight.
    stream: ?std.Io.net.Stream = null,
    /// The caller's wait for a connect task while it runs. Guarded by `mutex` as `stream`.
    wake: ?*std.Io.Event = null,

    /// Cancels the call. Any thread; more than one call has no further effect.
    pub fn set(abort: *Abort, io: std.Io) void {
        abort.event.set(io);
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        if (abort.stream) |*stream| shutdown(io, stream);
        if (abort.wake) |wake| wake.set(io);
    }

    pub fn is_set(abort: *const Abort) bool {
        return abort.event.isSet();
    }

    /// The flag is set before the lock in `set` and read under it here: either `set` finds
    /// the stream or this finds the flag, so a cancel is never lost.
    fn attach(abort: *Abort, io: std.Io, stream: std.Io.net.Stream) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        assert(abort.stream == null);
        abort.stream = stream;
        if (abort.is_set()) shutdown(io, &abort.stream.?);
    }

    fn detach(abort: *Abort, io: std.Io) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        abort.stream = null;
    }

    /// As `attach`, for the wait on a connect task.
    fn attach_wake(abort: *Abort, io: std.Io, wake: *std.Io.Event) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        assert(abort.wake == null);
        abort.wake = wake;
        if (abort.is_set()) wake.set(io);
    }

    /// After this, `set` no longer touches the event: the caller may give the job away.
    fn detach_wake(abort: *Abort, io: std.Io) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        abort.wake = null;
    }

    /// Waits `ms` or until the flag is set, whichever comes first.
    fn wait_ms(abort: *Abort, io: std.Io, ms: u32) error{Canceled}!void {
        abort.event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
    }
};

fn shutdown(io: std.Io, stream: *const std.Io.net.Stream) void {
    // A socket that the peer already closed may refuse the shutdown: the read ends anyway.
    stream.shutdown(io, .both) catch |err| std.log.debug("transport: shutdown: {t}", .{err});
}

pub const Mode = enum {
    /// A turn.
    normal,
    /// A keepwarm ping: the same prefix, one output token, no thinking. Only where the
    /// descriptor sets the keepwarm flag.
    ping,
    /// A measured call (latency runs): as normal, with the timing points kept.
    probe,
};

/// The receiver of the call's events. An event's strings are valid during the call only.
pub const Sink = struct {
    context: *anyopaque,
    function: *const fn (context: *anyopaque, event: Event) void,

    fn send(sink: Sink, event: Event) void {
        sink.function(sink.context, event);
    }
};

/// The host's renewal of a host-managed login: a new credential, or null when it failed.
pub const Renew = struct {
    context: *anyopaque,
    function: *const fn (context: *anyopaque) ?adapter.Credential,
};

pub const Options = struct {
    mode: Mode = .normal,
    retry_max: u32 = RETRY_MAX,
    backoff_ms_first: u32 = BACKOFF_MS_FIRST,
    backoff_ms_max: u32 = BACKOFF_MS_MAX,
    connect_timeout_ms: u32 = CONNECT_TIMEOUT_MS,
    /// Null: no renewal (a plugin provider without a credential strategy also gets no retry).
    renew: ?Renew = null,
    /// Overrides the descriptor's base URL (the fake provider, a proxy).
    base_url: ?[]const u8 = null,
};

/// What happened, for the caller's stats. The events went to the sink.
pub const Outcome = struct {
    attempts: u32 = 0,
    renewed: bool = false,
    cancelled: bool = false,
    /// The last event was an error.
    failed: bool = false,
    /// Nanoseconds from the send to the response head, the first content event and the end.
    head_ns: u64 = 0,
    first_delta_ns: u64 = 0,
    total_ns: u64 = 0,
    body_bytes: u32 = 0,
};

pub const Error = adapter.BuildError || adapter.Parser.Error || std.mem.Allocator.Error ||
    std.Uri.ParseError || error{ KeepwarmNotOffered, Canceled };

/// The request as the mode sends it.
pub fn request_for(request: *const Request, descriptor: *const Descriptor, mode: Mode) error{KeepwarmNotOffered}!Request {
    var out = request.*;
    if (mode == .ping) {
        if (!descriptor.flags.keepwarm) return error.KeepwarmNotOffered;
        out.max_output = 1;
        out.thinking = .off;
        out.effort = null;
    }
    return out;
}

fn backoff_ms(options: Options, retry: u32) u32 {
    assert(retry > 0);
    const shift: u5 = @intCast(@min(retry - 1, 16));
    const value: u64 = @as(u64, options.backoff_ms_first) << shift;
    return @intCast(@min(value, options.backoff_ms_max));
}

/// One call: build once, send, stream the events to the sink, retry and renew as section 7 of
/// the provider design says. The same URL, body and non-credential headers go on every attempt.
pub fn call(
    client: *std.http.Client,
    detached: *std.Io.Group,
    gpa: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential_first: adapter.Credential,
    abort: *Abort,
    sink: Sink,
    options: Options,
) Error!Outcome {
    const io = client.io;
    const sent = try request_for(request, descriptor, options.mode);
    const body = try adapter.body_alloc(gpa, &sent, descriptor);
    defer gpa.free(body);
    var target = descriptor.*;
    if (options.base_url) |base| target.base_url = base;
    var url_buffer: [adapter.URL_BYTES_MAX]u8 = undefined;
    const url = try adapter.url(&url_buffer, &target);
    const uri = try std.Uri.parse(url);

    var outcome: Outcome = .{ .body_bytes = @intCast(@min(body.len, std.math.maxInt(u32))) };
    var credential = credential_first;
    const start = std.Io.Timestamp.now(io, .awake);
    // Each pass is one attempt; the retry limit and one renewal bound the loop.
    while (outcome.attempts <= options.retry_max + 1) {
        if (abort.is_set()) {
            _ = cancel_early(sink, &outcome);
            break;
        }
        outcome.attempts += 1;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const result = try attempt(client, detached, arena.allocator(), gpa, &sent, &target, credential, url, uri, options.connect_timeout_ms, body, abort, sink, start, &outcome);
        switch (result) {
            .done => break,
            .failure => |failure| {
                const retries_used = outcome.attempts - 1 - @intFromBool(outcome.renewed);
                if (failure.class == .auth_renew and !outcome.renewed) {
                    if (options.renew) |renew| {
                        if (renew.function(renew.context)) |fresh| {
                            credential = fresh;
                            outcome.renewed = true;
                            continue;
                        }
                    }
                }
                // A login without a renewal strategy (a plugin provider) gets no retry.
                const may_retry = options.renew != null or descriptor.auth != .subscription;
                if (failure.class == .retryable and may_retry) {
                    if (retries_used < options.retry_max) {
                        // A cancel ends the wait at once; the next pass sends the stop.
                        try abort.wait_ms(io, backoff_ms(options, retries_used + 1));
                        continue;
                    }
                }
                outcome.failed = true;
                sink.send(.{ .@"error" = .{ .class = if (failure.class == .auth_renew) .fatal else failure.class, .message = failure.message } });
                break;
            },
        }
    }
    outcome.total_ns = elapsed(io, start);
    return outcome;
}

fn elapsed(io: std.Io, start: std.Io.Timestamp) u64 {
    const duration = start.untilNow(io, .awake);
    return @intCast(@max(0, duration.toNanoseconds()));
}

const Attempt = union(enum) {
    /// The stream ended (with a stop, an error or a cancel): events went to the sink.
    done,
    /// A failure before any event: the caller may retry or renew.
    failure: types.Failure,
};

fn attempt(
    client: *std.http.Client,
    detached: *std.Io.Group,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    url: []const u8,
    uri: std.Uri,
    connect_timeout_ms: u32,
    body: []u8,
    abort: *Abort,
    sink: Sink,
    start: std.Io.Timestamp,
    outcome: *Outcome,
) Error!Attempt {
    const io = client.io;
    var header_buffer: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const all = try adapter.headers(arena, &header_buffer, request, descriptor, credential);
    // content-type is a standard header of the client; the rest go as they are.
    var extra_buffer: [adapter.HEADERS_MAX]std.http.Header = undefined;
    var extra_count: u32 = 0;
    for (all) |header| {
        if (std.mem.eql(u8, header.name, "content-type")) continue;
        extra_buffer[extra_count] = header;
        extra_count += 1;
    }
    const connection = switch (try connect(client, detached, url, abort, connect_timeout_ms)) {
        .connection => |connection| connection,
        .cancelled => return cancel_early(sink, outcome),
        .failed => |err| return transport_failure(arena, "connect", err),
    };
    var http_request = client.request(.POST, uri, .{
        .redirect_behavior = .not_allowed,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = extra_buffer[0..extra_count],
        .connection = connection,
    }) catch |err| {
        // No request holds the connection yet: give it back as it is.
        client.connection_pool.release(connection, io);
        return switch (err) {
            error.Canceled => error.Canceled,
            else => transport_failure(arena, "connect", err),
        };
    };
    // Redirects are not allowed: the request keeps this connection to the end.
    abort.attach(io, connection.stream_reader.stream);
    defer {
        abort.detach(io);
        // A connection that was shut down never goes back to the pool.
        if (abort.is_set()) connection.closing = true;
        http_request.deinit();
    }
    // Streams are read as they come: no compression.
    http_request.accept_encoding = @splat(false);
    http_request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
    http_request.sendBodyComplete(body) catch |err| {
        if (abort.is_set()) return cancel_early(sink, outcome);
        return transport_failure(arena, "send", err);
    };
    var redirect_buffer: [0]u8 = undefined;
    var response = http_request.receiveHead(&redirect_buffer) catch |err| {
        if (abort.is_set()) return cancel_early(sink, outcome);
        return switch (err) {
            error.ReadFailed => transport_failure(arena, "receive", connection.getReadError() orelse error.ReadFailed),
            else => transport_failure(arena, "receive", err),
        };
    };
    if (outcome.head_ns == 0) outcome.head_ns = elapsed(io, start);
    const status: u16 = @backingInt(response.head.status);
    var transfer_buffer: [CHUNK_BYTES]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    if (status != 200) {
        const text = reader.allocRemaining(arena, .limited(adapter.ERROR_BODY_BYTES_MAX)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed, error.StreamTooLong => "",
        };
        if (abort.is_set()) return cancel_early(sink, outcome);
        return .{ .failure = try adapter.failure_of(arena, status, text, descriptor.auth) };
    }
    var parser: adapter.Parser = .init(gpa, descriptor.wire);
    defer parser.deinit();
    var forwarded: u32 = 0;
    // Each pass reads at least one byte or ends; the stream limit of the framer bounds it.
    while (true) {
        if (abort.is_set()) return cancel(&parser, sink, outcome);
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                // A socket that was shut down reads as the end of the stream.
                if (abort.is_set()) return cancel(&parser, sink, outcome);
                break;
            },
            error.ReadFailed => {
                if (abort.is_set()) return cancel(&parser, sink, outcome);
                const cause = response.bodyErr() orelse error.ReadFailed;
                if (forwarded == 0) return transport_failure(arena, "read", cause);
                sink.send(.{ .@"error" = .{ .class = .fatal, .message = "the connection failed during the stream" } });
                outcome.failed = true;
                return .done;
            },
        };
        try parser.push(chunk);
        reader.toss(chunk.len);
        while (try parser.next()) |events| {
            for (events) |event| {
                if (abort.is_set()) return cancel(&parser, sink, outcome);
                if (event.is_content() and outcome.first_delta_ns == 0) outcome.first_delta_ns = elapsed(io, start);
                if (event == .@"error") outcome.failed = true;
                sink.send(event);
                forwarded += 1;
            }
        }
    }
    parser.end_input();
    while (try parser.next()) |events| {
        for (events) |event| {
            if (event == .@"error") outcome.failed = true;
            sink.send(event);
            forwarded += 1;
        }
    }
    for (try parser.finish()) |event| {
        if (event == .@"error") outcome.failed = true;
        sink.send(event);
    }
    return .done;
}

/// The connect of one attempt, run by a connect task in the caller's `detached` group.
///
/// Ownership: the caller allocates the job with the client's allocator (thread-safe, see the
/// module comment) and waits on `wake`. The task writes `result`, then sets `wake`; the
/// caller's abort flag also sets `wake`. A caller that leaves (a cancel) swaps `state` from
/// `running` to `abandoned`; a task that is done swaps it from `running` to `done`. The swap
/// that wins decides who owns the connection: the caller after `done`, the task after
/// `abandoned`. The task closes an abandoned connection without giving it back to the pool.
/// `refs` decides who frees the job: each side drops its reference when it no longer reads
/// the job, and the last one frees it. The job keeps its own URL, I/O and allocator, so the
/// task reads no memory of the caller; it reads the client only during the connect and to
/// close an abandoned connection, which is why the host awaits the group before the client's
/// `deinit`. No handle to the job is stored anywhere else.
const ConnectJob = struct {
    const State = enum(u8) { running, done, abandoned };
    const Result = std.http.Client.RequestError!*std.http.Client.Connection;

    client: *std.http.Client,
    io: std.Io,
    allocator: std.mem.Allocator,
    url_buffer: [adapter.URL_BYTES_MAX]u8,
    url_len: u32,
    timeout_ms: u32,
    state: std.atomic.Value(State) = .init(.running),
    refs: std.atomic.Value(u8) = .init(2),
    /// Set when the connect returned: ends the task's timeout wait.
    returned: std.Io.Event = .unset,
    /// Set by the task when it is done, or by the caller's abort flag: ends the caller's wait.
    wake: std.Io.Event = .unset,
    /// Written by the task before it sets `wake`.
    result: Result = error.Canceled,
    timed_out: bool = false,

    fn url(job: *const ConnectJob) []const u8 {
        return job.url_buffer[0..job.url_len];
    }

    fn release(job: *ConnectJob) void {
        if (job.refs.fetchSub(1, .acq_rel) == 1) job.allocator.destroy(job);
    }
};

const Connected = union(enum) {
    connection: *std.http.Client.Connection,
    cancelled,
    failed: anyerror,
};

/// Connects for one attempt. A cancel ends the wait at once and leaves the connect task to
/// end alone (see `ConnectJob`).
fn connect(client: *std.http.Client, detached: *std.Io.Group, url: []const u8, abort: *Abort, timeout_ms: u32) Error!Connected {
    const io = client.io;
    assert(url.len <= adapter.URL_BYTES_MAX);
    const job = try client.allocator.create(ConnectJob);
    job.* = .{
        .client = client,
        .io = io,
        .allocator = client.allocator,
        .url_buffer = undefined,
        .url_len = @intCast(url.len),
        .timeout_ms = timeout_ms,
    };
    @memcpy(job.url_buffer[0..url.len], url);
    detached.concurrent(io, connect_task, .{job}) catch {
        // No task can start: connect on this thread, where a cancel waits for the connect.
        defer client.allocator.destroy(job);
        return connected(client, abort, connect_attempt(job), false);
    };
    abort.attach_wake(io, &job.wake);
    const waited = job.wake.wait(io);
    abort.detach_wake(io);
    defer job.release();
    // Without a cancel only the task sets `wake`, after it wrote `result`.
    const leave = abort.is_set() or if (waited) |_| false else |_| true;
    if (leave and job.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) == null) {
        // The task owns the connection from here.
        try waited;
        return .cancelled;
    }
    waited catch |err| {
        if (job.result) |connection| discard(client, connection) else |_| {}
        return err;
    };
    return connected(client, abort, job.result, job.timed_out);
}

fn connected(client: *std.http.Client, abort: *Abort, result: ConnectJob.Result, timed_out: bool) Error!Connected {
    const connection = result catch |err| switch (err) {
        error.Canceled => return if (timed_out) .{ .failed = error.Timeout } else error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = err },
    };
    if (abort.is_set()) {
        discard(client, connection);
        return .cancelled;
    }
    return .{ .connection = connection };
}

/// The connect task. The connect runs in a future of its own, so that the timeout can cancel
/// it: a cancel interrupts a blocked TCP connect; a DNS lookup in libc ends at its own timeout.
fn connect_task(job: *ConnectJob) void {
    const io = job.io;
    var result: ConnectJob.Result = undefined;
    if (io.concurrent(connect_attempt, .{job})) |started| {
        var future = started;
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(job.timeout_ms), .clock = .awake } };
        job.returned.waitTimeout(io, timeout) catch |err| switch (err) {
            error.Timeout => job.timed_out = true,
            // The host cancels the group at shutdown: the connect stops too.
            error.Canceled => {},
        };
        result = future.cancel(io);
    } else |_| {
        // No thread for the future: the connect runs here, without the timeout.
        result = connect_attempt(job);
    }
    job.result = result;
    job.wake.set(io);
    if (job.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) != null) {
        // The caller left: no event, and the connection never goes back to the pool.
        if (result) |connection| discard(job.client, connection) else |_| {}
    }
    job.release();
}

/// `std.http.Client.request` loads the CA bundle for TLS once, then takes a pooled
/// connection or opens a new one. Only its connection is kept: the attempt's request takes it
/// over through `RequestOptions.connection`, so this request needs no `deinit`.
fn connect_attempt(job: *ConnectJob) ConnectJob.Result {
    defer job.returned.set(job.io);
    // The caller parsed the same URL before it started the task.
    const uri = std.Uri.parse(job.url()) catch unreachable;
    const request = try job.client.request(.POST, uri, .{ .redirect_behavior = .not_allowed });
    return request.connection.?;
}

/// Closes a connection after a cancel: shut down, never given back to the pool.
fn discard(client: *std.http.Client, connection: *std.http.Client.Connection) void {
    shutdown(client.io, &connection.stream_reader.stream);
    connection.closing = true;
    client.connection_pool.release(connection, client.io);
}

fn cancel(parser: *adapter.Parser, sink: Sink, outcome: *Outcome) Error!Attempt {
    outcome.cancelled = true;
    for (try parser.cancel()) |event| sink.send(event);
    return .done;
}

/// A cancel before the stream's first frame: one `stop cancelled`.
fn cancel_early(sink: Sink, outcome: *Outcome) Attempt {
    outcome.cancelled = true;
    sink.send(.{ .stop = .cancelled });
    return .done;
}

fn transport_failure(arena: std.mem.Allocator, step: []const u8, err: anyerror) std.mem.Allocator.Error!Attempt {
    return .{ .failure = .{
        .class = .retryable,
        .message = try std.fmt.allocPrint(arena, "transport failure ({s}): {t}", .{ step, err }),
    } };
}
