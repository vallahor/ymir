//! The host transport: one HTTP client, one request builder with modes, the native SSE path,
//! cancellation, the series of retries of a failed request (`recover.zig`: the one owner of the
//! attempt count) and the renewal of a host-managed login.
//!
//! Threads: each call is one blocking `std.http.Client` request, run by the request task on
//! its own thread. There is no poll loop: the task blocks in the socket read. A watch task per
//! attempt (`Watch`) shuts the socket down when the first-byte or the total limit passes.
//!
//! DNS: a host name is looked up once per host at a time (`Lookups`). The first call for a host
//! starts one lookup task in the caller's `detached` group; a call for a host whose lookup is
//! pending waits for that lookup and starts no task, so a stalled resolver never adds threads.
//! A lookup cannot be cancelled (the system resolver ends at its own timeout); a cancel ends
//! the caller's wait at once and leaves the task. The result goes to the calls that wait and
//! is then dropped: there is no DNS cache. A free pooled connection needs no lookup.
//!
//! The connect (the TCP connect to the addresses and the TLS handshake) runs in a connect task
//! in the caller's `detached` group, because a blocked connect cannot be interrupted from
//! another thread. The caller waits for the task or for its abort flag. On a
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
//! connection needs no new TCP connect and no new TLS handshake. A server can close an idle
//! connection at any time: a request that fails on a reused connection before the first byte
//! of the answer goes again at once on a new connection, and is not an attempt of the series.
//! An agent that made no call for IDLE_MS_MAX drops the idle connections to the host first,
//! because a server or a middlebox can drop them with no FIN.
//!
//! Cancellation: `Abort.set` may be called from any thread. It sets the flag and shuts the
//! socket of the call's connection down in both directions, or ends the wait for a connect, from
//! the cancelling thread, so a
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
const anthropic = @import("anthropic.zig");
const recover = @import("recover.zig");
const telemetry = @import("../telemetry.zig");
const Clock = @import("../clock.zig").Clock;

const Descriptor = descriptor_mod.Descriptor;
const Request = types.Request;
const Event = types.Event;
const idle_connections_max = 16;
/// The longest time an agent can make no call and still reuse its idle connections. The value
/// is the reference's libcurl CURLOPT_MAXAGE_CONN (src/llm/http_lib.odin:81 at a0301b53d).
pub const IDLE_MS_MAX: u32 = 240_000;

/// The most requests of one call: the first, one resend per refused feature
/// (`recover.refused_feature`) and the retries of its series.
pub const ATTEMPTS_MAX: u32 = recover.RETRY_MAX + 1 + std.enums.values(recover.Feature).len;
comptime {
    assert(recover.AUTH_RETRIES <= recover.RETRY_MAX);
}
/// The bytes read from the connection at a time.
pub const CHUNK_BYTES: u32 = 16 * 1024;
/// The longest connect (with the DNS lookup and the TLS handshake). It also bounds the life of
/// a connect task that a cancel left.
pub const CONNECT_TIMEOUT_MS: u32 = 10_000;
/// No response head this long after the body went out: the request went into a dead
/// connection. Providers send the head before the model starts, so this does not cut slow
/// thinking. The reference's FIRST_BYTE_MS.
pub const FIRST_BYTE_MS: u32 = 90_000;
/// The longest attempt, from its start to the end of the answer: the reference's libcurl
/// TIMEOUT.
pub const TOTAL_MS: u32 = 900_000;
/// The most hosts with a DNS lookup in flight at once.
pub const FLIGHTS_MAX: u32 = 16;
/// The most calls that wait for a DNS lookup at once.
pub const WAITERS_MAX: u32 = 64;
/// The addresses of one lookup that a connect tries, in order.
pub const ADDRESSES_MAX: u32 = 8;
/// The results the system resolver may queue before they are read.
const LOOKUP_QUEUE: u32 = 32;
/// "xxxx:" eight times: the longest IPv6 text without a zone.
const ADDRESS_TEXT_MAX: u32 = 40;

const HostName = std.Io.net.HostName;
const IpAddress = std.Io.net.IpAddress;
pub const LookupError = HostName.LookupError;

pub const Addresses = struct {
    items: [ADDRESSES_MAX]IpAddress = undefined,
    len: u32 = 0,

    pub fn slice(addresses: *const Addresses) []const IpAddress {
        return addresses.items[0..addresses.len];
    }

    pub fn add(addresses: *Addresses, address: IpAddress) void {
        if (addresses.len >= ADDRESSES_MAX) return;
        addresses.items[addresses.len] = address;
        addresses.len += 1;
    }
};

/// The DNS lookup of a host name. `system` asks the system resolver; a test passes its own.
pub const Resolver = struct {
    context: ?*anyopaque,
    function: *const fn (
        context: ?*anyopaque,
        io: std.Io,
        host: []const u8,
        port: u16,
        out: *Addresses,
    ) LookupError!void,

    pub const system: Resolver = .{ .context = null, .function = system_lookup };
};

fn system_lookup(
    context: ?*anyopaque,
    io: std.Io,
    host: []const u8,
    port: u16,
    out: *Addresses,
) LookupError!void {
    _ = context;
    var buffer: [LOOKUP_QUEUE]HostName.LookupResult = undefined;
    var queue: std.Io.Queue(HostName.LookupResult) = .init(&buffer);
    const name: HostName = .{ .bytes = host };
    // The lookup closes the queue when it returns; it runs next to this reader, so a host with
    // more results than the queue holds never blocks it.
    var lookup = io.async(HostName.lookup, .{ name, io, &queue, .{ .port = port } });
    defer lookup.cancel(io) catch |err| std.log.debug("transport: lookup: {t}", .{err});
    out.len = 0;
    // Each pass takes one result; the lookup ends and closes the queue.
    while (queue.getOne(io)) |result| switch (result) {
        .address => |address| out.add(address),
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    }
    try lookup.await(io);
    if (out.len == 0) return error.NoAddressReturned;
}

/// The DNS lookups in flight, one per host (single flight). The host owns one next to the
/// client and awaits the `detached` group before it goes, because a lookup task reads it.
/// Slots are indices: a flight holds the host, a waiter holds one call's wait and result.
/// It also keeps the features that the client's models refused (`refusals`): an agent's calls
/// all go through its one `Lookups`, so a refusal lives as long as the agent.
pub const Lookups = struct {
    resolver: Resolver = .system,
    mutex: std.Io.Mutex = .init,
    waiters_changed: std.Io.Condition = .init,
    flights: [FLIGHTS_MAX]Flight = @splat(.{}),
    waiters: [WAITERS_MAX]Waiter = @splat(.{}),
    /// Guarded by `mutex`: a ping and a request of one agent can run at once.
    refusals: Refusals = .{},
    /// When the last attempt of this agent ended (the awake clock); null before the first.
    /// Guarded by `mutex`.
    last_used: ?std.Io.Timestamp = null,

    /// An attempt ended: its connection was given back or closed.
    fn mark_used(lookups: *Lookups, io: std.Io) void {
        const now = std.Io.Timestamp.now(io, .awake);
        lookups.mutex.lockUncancelable(io);
        defer lookups.mutex.unlock(io);
        lookups.last_used = now;
    }

    /// The agent made no call for longer than IDLE_MS_MAX.
    fn idle_expired(lookups: *Lookups, io: std.Io) bool {
        const now = std.Io.Timestamp.now(io, .awake);
        lookups.mutex.lockUncancelable(io);
        defer lookups.mutex.unlock(io);
        const last = lookups.last_used orelse return false;
        const idle_ns = last.durationTo(now).toNanoseconds();
        return idle_ns > @as(i96, IDLE_MS_MAX) * std.time.ns_per_ms;
    }

    /// The features that `provider/model` refused.
    pub fn refused(
        lookups: *Lookups,
        io: std.Io,
        provider: []const u8,
        model: []const u8,
    ) recover.Features {
        lookups.mutex.lockUncancelable(io);
        defer lookups.mutex.unlock(io);
        return lookups.refusals.of(provider, model);
    }

    /// Remembers that `provider/model` refused `feature` (`Refusals.remember`).
    fn refuse(
        lookups: *Lookups,
        io: std.Io,
        provider: []const u8,
        model: []const u8,
        feature: recover.Feature,
    ) bool {
        lookups.mutex.lockUncancelable(io);
        defer lookups.mutex.unlock(io);
        return lookups.refusals.remember(provider, model, feature);
    }

    const Flight = struct {
        active: bool = false,
        port: u16 = 0,
        host_len: u8 = 0,
        host_buffer: [HostName.max_len]u8 = undefined,

        fn host(flight: *const Flight) []const u8 {
            return flight.host_buffer[0..flight.host_len];
        }
    };

    const Waiter = struct {
        active: bool = false,
        /// The lookup returned and wrote `result`.
        done: bool = false,
        flight: u32 = 0,
        /// Set by the lookup task when it is done, or by the caller's abort flag.
        wake: std.Io.Event = .unset,
        result: ResolveFailure!Addresses = error.Canceled,
    };

    const Resolved = union(enum) {
        addresses: Addresses,
        cancelled,
        failed: ResolveFailure,
    };

    /// The addresses of `host`. Joins the host's lookup in flight, or starts one. A cancel ends
    /// the wait at once; the lookup task ends alone.
    fn resolve(
        lookups: *Lookups,
        io: std.Io,
        detached: *std.Io.Group,
        host: []const u8,
        port: u16,
        abort: *Abort,
        mode: ConnectMode,
    ) error{Canceled}!Resolved {
        assert(host.len <= HostName.max_len);
        lookups.mutex.lockUncancelable(io);
        var joined: ?u32 = null;
        var free_flight: ?u32 = null;
        for (&lookups.flights, 0..) |*flight, index| {
            if (!flight.active) {
                if (free_flight == null) free_flight = @intCast(index);
            } else if (flight.port == port and std.ascii.eqlIgnoreCase(flight.host(), host)) {
                joined = @intCast(index);
                break;
            }
        }
        var free_waiter: ?u32 = null;
        for (&lookups.waiters, 0..) |*waiter, index| {
            if (!waiter.active) {
                free_waiter = @intCast(index);
                break;
            }
        }
        const flight_index = joined orelse free_flight;
        if (flight_index == null or free_waiter == null) {
            lookups.mutex.unlock(io);
            return .{ .failed = error.TooManyLookups };
        }
        const start = joined == null;
        if (start) {
            const flight = &lookups.flights[flight_index.?];
            flight.* = .{ .active = true, .port = port, .host_len = @intCast(host.len) };
            @memcpy(flight.host_buffer[0..host.len], host);
        }
        const waiter = &lookups.waiters[free_waiter.?];
        waiter.* = .{ .active = true, .flight = flight_index.? };
        lookups.waiters_changed.broadcast(io);
        lookups.mutex.unlock(io);

        if (start) {
            detached.concurrent(io, lookup_task, .{ lookups, io, flight_index.? }) catch
                switch (mode) {
                    .allow_inline => lookup_task(lookups, io, flight_index.?),
                    .require_task => lookups.finish_lookup(
                        io,
                        flight_index.?,
                        error.ConcurrencyUnavailable,
                    ),
                };
        }
        abort.attach_wake(io, &waiter.wake);
        const waited = waiter.wake.wait(io);
        abort.detach_wake(io);
        lookups.mutex.lockUncancelable(io);
        const done = waiter.done;
        const result = waiter.result;
        waiter.* = .{};
        lookups.mutex.unlock(io);
        try waited;
        if (abort.is_set()) return .cancelled;
        // Without a cancel only the lookup task sets `wake`, after it wrote the result.
        assert(done);
        const addresses = result catch |err| return .{ .failed = err };
        return .{ .addresses = addresses };
    }

    /// One lookup, then its result to every call that still waits, then the flight goes.
    fn lookup_task(lookups: *Lookups, io: std.Io, index: u32) void {
        const flight = &lookups.flights[index];
        // Only this task ends the flight, so its host stays as it is without the lock.
        var addresses: Addresses = .{};
        const result: LookupError!Addresses = if (lookups.resolver.function(
            lookups.resolver.context,
            io,
            flight.host(),
            flight.port,
            &addresses,
        )) addresses else |err| err;
        lookups.finish_lookup(io, index, result);
    }

    fn finish_lookup(
        lookups: *Lookups,
        io: std.Io,
        index: u32,
        result: ResolveFailure!Addresses,
    ) void {
        lookups.mutex.lockUncancelable(io);
        defer lookups.mutex.unlock(io);
        for (&lookups.waiters) |*waiter| {
            if (!waiter.active or waiter.done or waiter.flight != index) continue;
            waiter.result = result;
            waiter.done = true;
            waiter.wake.set(io);
        }
        lookups.flights[index] = .{};
    }
};

/// The turn's abort flag and the socket that `set` shuts down. Not copied after the first call.
pub const Abort = struct {
    event: std.Io.Event = .unset,
    /// Set when `wait_ms` enters a backoff wait; tests wait on it before canceling.
    waiting_started: std.Io.Event = .unset,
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

    /// Clears a cut that the caller made itself (a stream rule) before its next call. No
    /// request is in flight.
    pub fn rearm(abort: *Abort, io: std.Io) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        assert(abort.stream == null);
        assert(abort.wake == null);
        abort.event.reset();
        abort.waiting_started.reset();
    }

    pub fn is_set(abort: *const Abort) bool {
        return abort.event.isSet();
    }

    /// The flag is set before the lock in `set` and read under it here: either `set` finds
    /// the stream or this finds the flag, so a cancel is never lost.
    pub fn attach(abort: *Abort, io: std.Io, stream: std.Io.net.Stream) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        assert(abort.stream == null);
        abort.stream = stream;
        if (abort.is_set()) shutdown(io, &abort.stream.?);
    }

    pub fn detach(abort: *Abort, io: std.Io) void {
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

    /// Shuts the call's socket down without the cancel flag: a timeout ends a blocked read.
    fn cut(abort: *Abort, io: std.Io) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        if (abort.stream) |*stream| shutdown(io, stream);
    }

    /// After this, `set` no longer touches the event: the caller may give the job away.
    fn detach_wake(abort: *Abort, io: std.Io) void {
        abort.mutex.lockUncancelable(io);
        defer abort.mutex.unlock(io);
        abort.wake = null;
    }

    /// Waits `ms` or until the flag is set, whichever comes first.
    fn wait_ms(abort: *Abort, io: std.Io, ms: u32) error{Canceled}!void {
        abort.waiting_started.set(io);
        abort.event.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } },
        ) catch |err| switch (err) {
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
    /// A keepwarm ping: the same request with one output token (a thinking budget keeps its
    /// own limit). Only where the descriptor sets the keepwarm flag.
    ping,
    /// A measured call (latency runs): as normal, with the timing points kept.
    probe,
};

/// The receiver of the call's events. An event's strings are valid during the call only.
pub const Sink = struct {
    context: *anyopaque,
    function: *const fn (context: *anyopaque, event: Event) void,
    /// False after the recipient has started work from this answer.
    can_retry: ?*const fn (context: *anyopaque, before_reply_loss: bool) bool = null,
    /// A failed attempt that is sent again: called before its `retry_start` and its wait, with
    /// the attempt's spans in `outcome`.
    attempt_failed: ?*const fn (
        context: *anyopaque,
        outcome: *const Outcome,
        failure: types.Failure,
    ) void = null,
    /// The next attempt starts, after the wait.
    attempt_again: ?*const fn (context: *anyopaque) void = null,

    pub fn send(sink: Sink, event: Event) void {
        sink.function(sink.context, event);
    }
};

/// The most bytes of the `provider/model` name that a refusal keeps.
pub const REFUSAL_MODEL_BYTES_MAX: u32 = 256;

/// The last model that refused each optional feature (`recover.Feature`): that model's requests
/// go without the feature from then on. One model per feature: a refusal by another model takes
/// its place.
pub const Refusals = struct {
    models: std.EnumArray(recover.Feature, Model) = .initFill(.{}),

    const Model = struct {
        len: u16 = 0,
        bytes: [REFUSAL_MODEL_BYTES_MAX]u8 = undefined,

        fn is(model: *const Model, provider: []const u8, name: []const u8) bool {
            if (model.len != provider.len + 1 + name.len) return false;
            const text = model.bytes[0..model.len];
            if (!std.mem.startsWith(u8, text, provider)) return false;
            if (text[provider.len] != '/') return false;
            return std.mem.endsWith(u8, text, name);
        }
    };

    /// The features that `provider/model` refused.
    pub fn of(refusals: *const Refusals, provider: []const u8, name: []const u8) recover.Features {
        var out: recover.Features = .empty;
        for (std.enums.values(recover.Feature)) |feature| {
            if (refusals.models.getPtrConst(feature).is(provider, name)) out.insert(feature);
        }
        return out;
    }

    /// Remembers that `provider/model` refused `feature`, in place of the model before. False
    /// when it is remembered already (a model is sent again once a feature) or when the name is
    /// over REFUSAL_MODEL_BYTES_MAX: the failure then stands.
    pub fn remember(
        refusals: *Refusals,
        provider: []const u8,
        name: []const u8,
        feature: recover.Feature,
    ) bool {
        const model = refusals.models.getPtr(feature);
        if (model.is(provider, name)) return false;
        const len = provider.len + 1 + name.len;
        if (len > REFUSAL_MODEL_BYTES_MAX) return false;
        @memcpy(model.bytes[0..provider.len], provider);
        model.bytes[provider.len] = '/';
        @memcpy(model.bytes[provider.len + 1 ..][0..name.len], name);
        model.len = @intCast(len);
        assert(model.is(provider, name));
        return true;
    }
};

/// The HTTP client and its connect state, for a host exchange inside a call (a token renewal).
pub const Link = struct {
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
};

/// The call's host-managed login. The caller (the agent's request loop) renews a refused login
/// and calls again; the transport only decides which failures it sends again.
pub const Renewal = enum {
    /// No host-managed login: a user's own key, or a plugin provider without a credential
    /// strategy (which does not retry transient HTTP refusals).
    none,
    /// A login that the caller renews: a refusal ends the call at once.
    ready,
    /// The caller renewed the login for this request: a refusal is sent again AUTH_RETRIES
    /// times (a subscription refuses for a moment at times).
    spent,
};

/// The wait before a retry, in place of the timed wait on the abort flag.
pub const Wait = struct {
    context: ?*anyopaque = null,
    /// Waits `ms`; returns at once when the call is cancelled.
    wait_fn: *const fn (context: ?*anyopaque, ms: u32) void,
};

const provider_hook = @import("../plugin/provider_hook.zig");

const responses_ws = @import("responses_ws.zig");
/// One retained hook result for a request and its login resend.
pub const HookRequest = struct {
    arena: std.mem.Allocator,
    mapped: ?@import("../plugin/custom_wire.zig").Request = null,
    secret: []const u8 = "",
};

pub const Options = struct {
    provider: ?provider_hook.Link = null,
    hook_request: ?*HookRequest = null,
    mode: Mode = .normal,
    connect_timeout_ms: u32 = CONNECT_TIMEOUT_MS,
    /// The first-byte, idle and total limits of each attempt.
    timeouts: Timeouts = .{},
    /// The clock for request history, retries and usage limit resets; null: the system clock.
    clock: ?Clock = null,
    /// Null: a timed wait that a cancel ends.
    wait: ?Wait = null,
    /// The jitter of each backoff in [0, 1); null: random.
    jitter: ?f64 = null,
    renewal: Renewal = .none,
    /// Overrides the descriptor's base URL (the fake provider, a proxy).
    base_url: ?[]const u8 = null,
    /// `YMIR_CALL_BODY`: each request body, not a ping's, replaces this file. Empty: off.
    call_body: []const u8 = "",
    /// `YMIR_HTTP_LOG`: one line per attempt goes to this file. Empty: off.
    http_log: []const u8 = "",
    /// Persistent OpenAI Responses WebSocket v2 session; null disables WebSocket mode.
    responses_ws: ?*responses_ws.Session = null,
};

/// What happened, for the caller's stats. The events went to the sink.
pub const Outcome = struct {
    attempts: u32 = 0,
    cancelled: bool = false,
    /// The last event was an error.
    failed: bool = false,
    /// Nanoseconds from the last attempt's send to the response head, the first content event
    /// and the end.
    head_ns: u64 = 0,
    first_delta_ns: u64 = 0,
    total_ns: u64 = 0,
    body_bytes: u32 = 0,
    /// The last attempt's HTTP status; 0: no response head.
    status: u16 = 0,
    /// Nanoseconds to build the body, before the send.
    body_ns: u64 = 0,
    /// How a failed call ended; null: it was answered or cancelled.
    end: ?Ended = null,
    /// Nanoseconds from the last attempt's send to the first body bytes, and to the first
    /// delta of text, thinking, a signature or tool arguments.
    first_frame_ns: u64 = 0,
    first_data_ns: u64 = 0,
    /// The features that the last HTTP failure's whole body names (`recover.Scan`): a
    /// refusal of one of them goes again without it.
    refusals: recover.Features = .empty,
};

/// The end of a failed call: its class and what its series of retries spent.
pub const Ended = struct {
    class: types.FailClass,
    /// The HTTP status of the failure; 0: no HTTP failure status.
    status: u16 = 0,
    /// The retries the series spent.
    tried: u32 = 0,
    /// A retryable series (transient or auth) stopped on its budget: its count, its span or a
    /// retry-after over the cap. False for a usage limit or a wrong request (one request) and
    /// for a login with no renewal strategy.
    exhausted: bool = false,
    /// The last failure's retry-after in milliseconds; 0: none.
    wait_ms: u32 = 0,
    /// A usage limit's reset in Unix milliseconds; 0: unknown.
    reset_ms: i64 = 0,
};

pub const Error = adapter.BuildError || adapter.Parser.Error || std.mem.Allocator.Error ||
    std.Uri.ParseError || provider_hook.Error || error{ KeepwarmNotOffered, Canceled };

/// The request as the mode sends it.
pub fn request_for(
    request: *const Request,
    descriptor: *const Descriptor,
    mode: Mode,
) error{KeepwarmNotOffered}!Request {
    var out = request.*;
    if (mode == .ping) {
        if (!descriptor.flags.keepwarm) return error.KeepwarmNotOffered;
        // The thinking settings stay: a change of them is a new cached prefix of the messages.
        out.max_output = 1;
    }
    return out;
}

fn monotonic_ns(io: std.Io, options: Options) u64 {
    if (options.clock) |clock| return clock.monotonic_ns();
    return @intCast(@max(0, std.Io.Clock.awake.now(io).nanoseconds));
}

fn wall_ms(io: std.Io, options: Options) i64 {
    if (options.clock) |clock| return clock.wall_ms();
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

/// A number in [0, 1): the options' jitter, else random.
fn jitter_of(io: std.Io, options: Options) f64 {
    if (options.jitter) |jitter| return jitter;
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    const bits = std.mem.readInt(u64, &bytes, .little) >> 11;
    return @as(f64, @floatFromInt(bits)) / @as(f64, 1 << 53);
}

/// One call: build once, send, stream the events to the sink, retry as section 7 of the
/// provider design says. The same URL, body and non-credential headers go on every attempt.
/// A failure is classified before a resend: a usage limit or a wrong request sends one request;
/// a passing failure, or a refused login that the caller renewed, is sent again after its wait
/// (`recover.Series`), each retry announced with a `retry_start` and the series closed with a
/// `retry_end`.
pub fn call(
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
    gpa: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    abort: *Abort,
    sink: Sink,
    options: Options,
) Error!Outcome {
    return call_measured(
        client,
        detached,
        lookups,
        gpa,
        request,
        descriptor,
        credential,
        abort,
        sink,
        options,
        null,
    );
}

const responses = @import("responses.zig");
pub const CompactCallError = std.mem.Allocator.Error || error{
    UrlTooLong,
    TooManyParts,
    HttpFailed,
    Non200,
    InvalidJson,
};

/// Executes a standalone `POST /responses/compact` request and parses the compacted output items.
pub fn call_responses_compact(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    base_url_override: ?[]const u8,
) CompactCallError!responses.CompactResponse {
    var target = descriptor.*;
    if (base_url_override) |base| target.base_url = base;
    var url_buf: [adapter.URL_BYTES_MAX]u8 = undefined;
    const compact_endpoint = try adapter.compact_url(&url_buf, &target);

    var body_out: std.Io.Writer.Allocating = .init(gpa);
    defer body_out.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    responses.build_compact_body(
        &body_out.writer,
        scratch.allocator(),
        request,
        &target,
    ) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    var hdr_buf: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const raw_hdrs = try adapter.headers(
        scratch.allocator(),
        &hdr_buf,
        request,
        &target,
        credential,
    );
    var extra_hdrs_buf: [adapter.HEADERS_MAX + 1]std.http.Header = undefined;
    var extra_count: usize = 0;
    for (raw_hdrs) |h| {
        extra_hdrs_buf[extra_count] = .{ .name = h.name, .value = h.value };
        extra_count += 1;
    }
    var resp_out: std.Io.Writer.Allocating = .init(arena);
    const result = client.fetch(.{
        .location = .{ .url = compact_endpoint },
        .method = .POST,
        .payload = body_out.written(),
        .headers = .{
            .content_type = .{ .override = "application/json" },
        },
        .extra_headers = extra_hdrs_buf[0..extra_count],
        .response_writer = &resp_out.writer,
    }) catch return error.HttpFailed;
    if (result.status != .ok) return error.Non200;
    return responses.parse_compact_response(arena, resp_out.written());
}

/// History uses monotonic offsets from one wall timestamp, independent of HTTP profiling.
const HistoryTimer = struct {
    clock: Clock,
    wall: i64,
    start_ns: u64,
    first_ns: ?u64 = null,

    fn start(clock: Clock) HistoryTimer {
        return .{ .clock = clock, .wall = clock.wall_ms(), .start_ns = clock.monotonic_ns() };
    }

    fn offset_ns(timer: HistoryTimer) u64 {
        return timer.clock.monotonic_ns() - timer.start_ns;
    }
};

/// At most one entry per logical attempt. A stale pooled connection is not a second call.
pub const RequestTimes = struct {
    items: [ATTEMPTS_MAX]types.RequestTime = undefined,
    len: u32 = 0,

    fn add(times: *RequestTimes, timer: HistoryTimer) void {
        assert(times.len < ATTEMPTS_MAX);
        const duration_ns = timer.offset_ns();
        if (timer.first_ns) |ns| assert(ns <= duration_ns);
        times.items[times.len] = .{
            .request_start_ms = timer.wall,
            .request_end_ms = timer.wall +| @as(i64, @intCast(duration_ns / std.time.ns_per_ms)),
            .first_token_ms = if (timer.first_ns) |ns|
                timer.wall +| @as(i64, @intCast(ns / std.time.ns_per_ms))
            else
                null,
        };
        times.len += 1;
    }
};

pub fn call_measured(
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
    gpa: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    abort: *Abort,
    sink: Sink,
    options: Options,
    times: ?*RequestTimes,
) Error!Outcome {
    const io = client.io;
    const entered = std.Io.Timestamp.now(io, .awake);
    const sent = try request_for(request, descriptor, options.mode);
    var refused = lookups.refused(io, descriptor.id, sent.model);
    // Attempt OpenAI Responses WebSocket v2 when enabled on descriptor & session; falls back
    // seamlessly to HTTP SSE on upgrade refusal (e.g. HTTP 426) or connect error before events.
    if (descriptor.wire == .responses and
        descriptor.flags.responses_websocket and
        options.mode == .normal and
        options.provider == null and
        options.hook_request == null)
    {
        if (options.responses_ws) |ws| {
            if (!ws.fallback_http) {
                if (responses_ws.call_turn(
                    ws,
                    client,
                    detached,
                    lookups,
                    gpa,
                    &sent,
                    descriptor,
                    credential,
                    refused,
                    abort,
                    options.timeouts,
                    sink,
                    options.base_url,
                )) |ws_outcome| {
                    return ws_outcome;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Cancelled => {
                        var outcome: Outcome = .{};
                        _ = cancel_early(sink, &outcome);
                        return outcome;
                    },
                    error.UpgradeFallback => {
                        ws.fallback_http = true;
                    },
                    else => {
                        // Pre-content error or transient connect failure falls back cleanly
                        // to HTTP SSE on this turn without permanently disabling WS.
                        ws.close(client, io);
                    },
                }
            }
        }
    }
    var body = try adapter.body_alloc_refused(gpa, &sent, descriptor, refused);
    defer gpa.free(body);
    var target = descriptor.*;
    if (options.base_url) |base| target.base_url = base;
    var url_buffer: [adapter.URL_BYTES_MAX]u8 = undefined;
    var url = try adapter.url(&url_buffer, &target);
    var hook_memory: std.heap.ArenaAllocator = .init(gpa);
    defer hook_memory.deinit();
    var mapped_body = body;
    var mapped_headers: ?[]const adapter.Header = null;
    if (options.provider) |link| {
        if (abort.is_set()) {
            var outcome: Outcome = .{};
            _ = cancel_early(sink, &outcome);
            return outcome;
        }
        var local: HookRequest = .{ .arena = hook_memory.allocator() };
        const retained = options.hook_request orelse &local;
        const arena = retained.arena;
        const mapped = retained.mapped orelse first: {
            var buffer: [adapter.HEADERS_MAX]adapter.Header = undefined;
            const headers = try adapter.headers_refused(
                arena,
                &buffer,
                &sent,
                &target,
                credential,
                refused,
            );
            const first = provider_hook.request(link, arena, .{
                .url = url,
                .headers = headers,
                .body = body,
                .model = sent.model,
                .credential = credential.secret,
            }) catch |err| switch (err) {
                // The provider API refuses it: fail at once, with no send and no retry.
                error.RequestTooLarge => {
                    var outcome: Outcome = .{};
                    try fail(arena, sink, &outcome, .{
                        .class = .permanent,
                        .message = provider_hook.REQUEST_TOO_LARGE,
                    }, .{ .class = .permanent }, wall_ms(io, options));
                    return outcome;
                },
                else => |other| return other,
            };
            retained.secret = credential.secret;
            retained.mapped = first;
            break :first first;
        };
        url = mapped.url;
        mapped_body = try hook_memory.allocator().dupe(u8, mapped.body);
        var hdrs = mapped.headers;
        if (!std.mem.eql(u8, retained.secret, credential.secret)) {
            hdrs = try renew_headers(arena, hdrs, credential.secret);
        }
        if (descriptor.wire == .anthropic) {
            hdrs = try merge_anthropic_betas(arena, hdrs, &sent, refused);
        }
        mapped_headers = hdrs;
    }
    if (options.mode != .ping) telemetry.replace(io, .call_body, options.call_body, mapped_body);
    const uri = try std.Uri.parse(url);

    var outcome: Outcome = .{ .body_bytes = @intCast(@min(mapped_body.len, std.math.maxInt(u32))) };
    var series: recover.Series = .{};
    const start = std.Io.Timestamp.now(io, .awake);
    outcome.body_ns = @intCast(@max(0, entered.durationTo(start).toNanoseconds()));
    // Each pass is one attempt, or the resend of an attempt that a reused connection lost (at
    // most one per attempt: the resend connects anew); the series ends before ATTEMPTS_MAX.
    // The spans of the outcome are the attempt's own, from its send.
    var attempt_start = start;
    var system_clock = @import("../clock.zig").SystemClock.init(io);
    const clock = options.clock orelse system_clock.clock();
    var history_timer = HistoryTimer.start(clock);
    var reuse: Reuse = .pooled;
    while (outcome.attempts < ATTEMPTS_MAX) {
        if (abort.is_set()) {
            _ = cancel_early(sink, &outcome);
            break;
        }
        const pass_reuse = reuse;
        reuse = .pooled;
        outcome.attempts += 1;
        if (outcome.attempts > 1 and pass_reuse == .pooled) {
            attempt_start = std.Io.Timestamp.now(io, .awake);
            history_timer = .start(clock);
            if (sink.attempt_again) |again| again(sink.context);
        }
        outcome.status = 0;
        outcome.head_ns = 0;
        outcome.first_frame_ns = 0;
        outcome.first_delta_ns = 0;
        outcome.first_data_ns = 0;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const pending = attempt(
            client,
            detached,
            lookups,
            arena.allocator(),
            gpa,
            &sent,
            &target,
            credential,
            url,
            uri,
            options.connect_timeout_ms,
            pass_reuse,
            options.timeouts,
            options.http_log,
            mapped_body,
            mapped_headers,
            refused,
            abort,
            sink,
            attempt_start,
            if (times != null) &history_timer else null,
            wall_ms(io, options),
            &outcome,
        );
        // End the clock before backoff, feature recovery or a tool settled after the stream.
        if (times) |log| {
            const stale = if (pending) |result| result == .stale else |_| false;
            if (!stale) log.add(history_timer);
        }
        const result = try pending;
        lookups.mark_used(io);
        switch (result) {
            .stale => {
                // The request never reached a live server: send it again at once on a new
                // connection, as the same attempt.
                assert(pass_reuse == .pooled);
                outcome.attempts -= 1;
                reuse = .fresh;
                continue;
            },
            .done => {
                const answered = !outcome.failed and !outcome.cancelled;
                if (answered and series.attempt > 0) sink.send(.{ .retry_end = .{
                    .success = true,
                    .attempt = series.attempt,
                    .class = series.class,
                } });
                break;
            },
            .failure => |failure| {
                // A refused feature: this model's requests go without it from now on, and this
                // one goes again at once without it, once a model and feature.
                refusal: {
                    const feature = refusal_of(options, sink, failure, &outcome, refused) orelse
                        break :refusal;
                    if (!lookups.refuse(io, descriptor.id, sent.model, feature)) break :refusal;
                    outcome.total_ns = elapsed(io, attempt_start);
                    if (sink.attempt_failed) |failed| failed(sink.context, &outcome, failure);
                    refused.insert(feature);
                    const without =
                        try adapter.body_alloc_refused(gpa, &sent, descriptor, refused);
                    gpa.free(body);
                    body = without;
                    if (options.provider) |link| {
                        const hook_arena = if (options.hook_request) |r|
                            r.arena
                        else
                            hook_memory.allocator();
                        var raw_url_buf: [adapter.URL_BYTES_MAX]u8 = undefined;
                        const base_url = try adapter.url(&raw_url_buf, &target);
                        var hbuf: [adapter.HEADERS_MAX]adapter.Header = undefined;
                        const raw_hdrs = try adapter.headers_refused(
                            hook_arena,
                            &hbuf,
                            &sent,
                            &target,
                            credential,
                            refused,
                        );
                        const remapped = provider_hook.request(link, hook_arena, .{
                            .url = base_url,
                            .headers = raw_hdrs,
                            .body = body,
                            .model = sent.model,
                            .credential = credential.secret,
                        }) catch break :refusal;
                        if (options.hook_request) |r| {
                            r.secret = credential.secret;
                            r.mapped = remapped;
                        }
                        url = remapped.url;
                        mapped_body = try hook_memory.allocator().dupe(u8, remapped.body);
                        mapped_headers = if (descriptor.wire == .anthropic)
                            try merge_anthropic_betas(hook_arena, remapped.headers, &sent, refused)
                        else
                            remapped.headers;
                    } else {
                        mapped_body = body;
                    }
                    outcome.body_bytes = @intCast(@min(mapped_body.len, std.math.maxInt(u32)));
                    if (options.mode != .ping) {
                        telemetry.replace(io, .call_body, options.call_body, mapped_body);
                    }
                    continue;
                }
                // The caller renews a refused login once a request; this call sends it again
                // only after that renewal. A user's own key has no login.
                const before_reply_loss = failure.status == 0 and outcome.first_frame_ns == 0;
                const may_retry = switch (failure.class) {
                    .auth => options.renewal == .spent,
                    // Losing the connection before a reply needs no credential change.
                    .transient => before_reply_loss or options.renewal != .none or
                        descriptor.auth != .subscription,
                    .quota, .permanent => false,
                };
                // A mapped request must not replay a response that has already started.
                const clean = options.provider == null or outcome.first_frame_ns == 0;
                const replay_allowed = may_retry and clean and
                    (if (sink.can_retry) |allow| allow(sink.context, before_reply_loss) else true);
                const step = series.next(
                    failure.class,
                    failure.wait_ms,
                    replay_allowed,
                    monotonic_ns(io, options),
                    jitter_of(io, options),
                );
                switch (step) {
                    .retry => |retry| {
                        outcome.total_ns = elapsed(io, attempt_start);
                        if (sink.attempt_failed) |failed| failed(sink.context, &outcome, failure);
                        sink.send(.{ .retry_start = .{
                            .attempt = retry.attempt,
                            .max = retry.max,
                            .delay_ms = retry.delay_ms,
                            .class = failure.class,
                            .message = failure.message,
                        } });
                        // A cancel ends the wait at once; the next pass sends the stop.
                        if (options.wait) |wait| {
                            wait.wait_fn(wait.context, retry.delay_ms);
                        } else {
                            try abort.wait_ms(io, retry.delay_ms);
                        }
                        continue;
                    },
                    .end => |end| {
                        try fail(arena.allocator(), sink, &outcome, failure, .{
                            .class = failure.class,
                            .status = failure.status,
                            .tried = series.attempt,
                            .exhausted = end.exhausted,
                            .wait_ms = failure.wait_ms,
                            .reset_ms = failure.reset_ms,
                        }, wall_ms(io, options));
                        break;
                    },
                }
            },
        }
    }
    outcome.total_ns = elapsed(io, attempt_start);
    return outcome;
}

/// The feature that `failure` refuses (`recover.first_refusal` on the features its whole body
/// names), when the call can send its request again without it and the recipient has not started
/// work from the answer.
fn refusal_of(
    options: Options,
    sink: Sink,
    failure: types.Failure,
    outcome: *const Outcome,
    refused: recover.Features,
) ?recover.Feature {
    if (options.provider != null and outcome.first_frame_ns != 0) return null;
    const feature = recover.first_refusal(failure.status, outcome.refusals, refused) orelse
        return null;
    if (sink.can_retry) |can_retry| {
        if (!can_retry(sink.context, false)) return null;
    }
    return feature;
}

/// Ensures host-requested dynamic Anthropic betas (such as `context-management-2025-06-27`,
/// `fast-mode-2026-02-01`, `inline-tools-2026-09-15`, `compact-2026-09-04`, or
/// `thinking-display-updates-2026-08-18`) remain present in `anthropic-beta` after a provider
/// plugin rewrites request headers.
fn merge_anthropic_betas(
    arena: std.mem.Allocator,
    headers: []const adapter.Header,
    request: *const Request,
    refused: recover.Features,
) std.mem.Allocator.Error![]const adapter.Header {
    var dyn_buf: [6][]const u8 = undefined;
    const required = adapter.dynamic_anthropic_betas(&dyn_buf, request, refused);
    if (required.len == 0) return headers;

    var beta_idx: ?usize = null;
    for (headers, 0..) |h, i| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
            beta_idx = i;
            break;
        }
    }
    const existing = if (beta_idx) |idx| headers[idx].value else "";
    var missing_buf: [6][]const u8 = undefined;
    var missing: std.ArrayList([]const u8) = .initBuffer(&missing_buf);
    for (required) |token| {
        if (!csv_has_token(existing, token)) missing.appendAssumeCapacity(token);
    }
    if (missing.items.len == 0) return headers;

    var combined: std.Io.Writer.Allocating = .init(arena);
    if (existing.len > 0) combined.writer.writeAll(existing) catch return error.OutOfMemory;
    for (missing.items, 0..) |token, i| {
        if (existing.len > 0 or i > 0) {
            combined.writer.writeByte(',') catch return error.OutOfMemory;
        }
        combined.writer.writeAll(token) catch return error.OutOfMemory;
    }
    const merged_value = combined.written();

    if (beta_idx) |idx| {
        const out = try arena.dupe(adapter.Header, headers);
        out[idx] = .{ .name = headers[idx].name, .value = merged_value };
        return out;
    }
    const out = try arena.alloc(adapter.Header, headers.len + 1);
    @memcpy(out[0..headers.len], headers);
    out[headers.len] = .{ .name = "anthropic-beta", .value = merged_value };
    return out;
}

fn csv_has_token(csv: []const u8, needle: []const u8) bool {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        if (std.mem.eql(u8, std.mem.trim(u8, raw, " \t"), needle)) return true;
    }
    return false;
}

/// The end of a failed call: the series' `retry_end` when it retried or hit a usage limit,
/// then the error with the provider's text and the class in words.
fn fail(
    arena: std.mem.Allocator,
    sink: Sink,
    outcome: *Outcome,
    failure: types.Failure,
    end: Ended,
    now_ms: i64,
) std.mem.Allocator.Error!void {
    outcome.failed = true;
    outcome.end = end;
    if (end.tried > 0 or end.class == .quota) sink.send(.{ .retry_end = .{
        .success = false,
        .attempt = end.tried,
        .class = end.class,
        .reset_ms = end.reset_ms,
        .message = failure.message,
    } });
    const message = try recover.explain(
        arena,
        failure.message,
        end.class,
        end.tried,
        end.reset_ms,
        now_ms,
    );
    sink.send(.{ .@"error" = .{
        .class = end.class,
        .message = message,
        .status = failure.status,
        .wait_ms = failure.wait_ms,
        .reset_ms = failure.reset_ms,
    } });
}

fn elapsed(io: std.Io, start: std.Io.Timestamp) u64 {
    const duration = start.untilNow(io, .awake);
    return @intCast(@max(0, duration.toNanoseconds()));
}

/// The lines the transport writes around the provider headers: Host, the URL's Authorization,
/// Content-Type, Accept, Content-Length and Expect.
const OWN_HEADERS: u32 = 6;
/// A body over this size goes with `Expect: 100-continue`: libcurl's EXPECT_100_THRESHOLD
/// (lib/http.c, 1 MiB), which the reference's requests carry.
pub const EXPECT_100_BODY_BYTES: u64 = 1024 * 1024;

/// The request headers as libcurl writes them for the reference (`llm/http_loop.odin`
/// `http_loop_post`): Host, the fixed Content-Type and Accept, the provider headers in their
/// order, then Content-Length (the body goes whole, never chunked) and, for a body over
/// EXPECT_100_BODY_BYTES, `Expect: 100-continue`.
pub fn wire_headers_of(
    arena: std.mem.Allocator,
    uri: std.Uri,
    provider: []const adapter.Header,
    body_bytes: u64,
) std.mem.Allocator.Error![]const adapter.Header {
    var list: std.ArrayList(adapter.Header) = try .initCapacity(arena, provider.len + OWN_HEADERS);
    list.appendAssumeCapacity(.{ .name = "Host", .value = try host_of(arena, uri) });
    if (try basic_of(arena, uri, provider)) |value| {
        list.appendAssumeCapacity(.{ .name = "Authorization", .value = value });
    }
    list.appendAssumeCapacity(.{ .name = "Content-Type", .value = "application/json" });
    list.appendAssumeCapacity(.{ .name = "Accept", .value = "text/event-stream" });
    list.appendSliceAssumeCapacity(provider);
    const length = try arena.print("{d}", .{body_bytes});
    list.appendAssumeCapacity(.{ .name = "Content-Length", .value = length });
    if (body_bytes > EXPECT_100_BODY_BYTES) {
        list.appendAssumeCapacity(.{ .name = "Expect", .value = "100-continue" });
    }
    return list.items;
}

/// libcurl's credential from the URL's user info (lib/http.c `output_auth_headers`):
/// `Basic base64(user:password)`, both percent-decoded. libcurl writes none when a provider
/// header is named Authorization, in any case (`Curl_checkheaders`).
fn basic_of(
    arena: std.mem.Allocator,
    uri: std.Uri,
    provider: []const adapter.Header,
) std.mem.Allocator.Error!?[]const u8 {
    if (uri.user == null and uri.password == null) return null;
    assert(provider.len <= adapter.HEADERS_MAX);
    for (provider) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) return null;
    }
    const empty: std.Uri.Component = .empty;
    const user = try (uri.user orelse empty).toRawMaybeAlloc(arena);
    const password = try (uri.password orelse empty).toRawMaybeAlloc(arena);
    const plain = try std.mem.concat(arena, u8, &.{ user, ":", password });
    return try arena.print("Basic {b64}", .{plain});
}

/// The origin of the http log line without the URL's user info: the credential stays out
/// of the log.
fn log_origin(arena: std.mem.Allocator, url: []const u8) std.mem.Allocator.Error![]const u8 {
    const origin = telemetry.origin_of(url);
    const host_at = if (std.mem.find(u8, origin, "://")) |at| at + 3 else 0;
    const user_end = std.mem.findScalarLast(u8, origin[host_at..], '@') orelse return origin;
    return std.mem.concat(arena, u8, &.{ origin[0..host_at], origin[host_at + user_end + 1 ..] });
}

/// The Host value: the URL's host, and its port when the URL names one.
fn host_of(arena: std.mem.Allocator, uri: std.Uri) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    uri.writeToStream(&out.writer, .{ .authority = true }) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.written();
}

/// The head (its Content-Length and Expect lines come from `wire_headers_of`) and the body,
/// in one flush. After `Expect: 100-continue` the body goes at once, with no wait for the
/// interim answer; `receiveHead` skips a `100 Continue` (the request's `handle_continue`).
fn send_body(
    http_request: *std.http.Client.Request,
    body: []const u8,
) std.Io.Writer.Error!void {
    assert(http_request.transfer_encoding == .none);
    const connection = http_request.connection.?;
    // A request cut in the middle never goes back to the pool.
    errdefer connection.closing = true;
    try http_request.sendBodilessUnflushed();
    try connection.writer().writeAll(body);
    try connection.flush();
}

const Attempt = union(enum) {
    /// The stream ended (with a stop, an error or a cancel): events went to the sink.
    done,
    /// A request or read failure: the caller may retry or renew.
    failure: types.Failure,
    /// The request failed on a reused connection before the first byte of the answer: the
    /// server had closed the idle connection. No event went to the sink.
    stale,
};

/// Whether a connect may take a free pooled connection.
pub const Reuse = enum { pooled, fresh };

/// A failed `receiveHead` read no byte of the answer.
fn nothing_received(
    err: std.http.Client.Request.ReceiveHeadError,
    connection: *std.http.Client.Connection,
) bool {
    return switch (err) {
        error.HttpConnectionClosing => true,
        error.ReadFailed => connection.reader().bufferedLen() == 0,
        else => false,
    };
}

fn renew_headers(
    arena: std.mem.Allocator,
    headers: []const adapter.Header,
    secret: []const u8,
) std.mem.Allocator.Error![]const adapter.Header {
    const value = try arena.print("Bearer {s}", .{secret});
    const out = try arena.alloc(adapter.Header, headers.len + 1);
    var len: usize = 0;
    var changed = false;
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            if (changed) continue;
            out[len] = .{ .name = header.name, .value = value };
            changed = true;
        } else out[len] = header;
        len += 1;
    }
    if (!changed) {
        out[len] = .{ .name = "authorization", .value = value };
        len += 1;
    }
    return out[0..len];
}

fn attempt(
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    url: []const u8,
    uri: std.Uri,
    connect_timeout_ms: u32,
    reuse: Reuse,
    timeouts: Timeouts,
    http_log: []const u8,
    body: []u8,
    mapped_headers: ?[]const adapter.Header,
    refused: recover.Features,
    abort: *Abort,
    sink: Sink,
    start: std.Io.Timestamp,
    history_timer: ?*HistoryTimer,
    now_ms: i64,
    outcome: *Outcome,
) Error!Attempt {
    const io = client.io;
    var header_buffer: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const headers = mapped_headers orelse
        try adapter.headers_refused(
            arena,
            &header_buffer,
            request,
            descriptor,
            credential,
            refused,
        );
    const attempt_start = std.Io.Timestamp.now(io, .awake);
    var http: telemetry.Http = .{ .origin = try log_origin(arena, url) };
    defer if (http_log.len > 0) log_http(io, http_log, &http, attempt_start, abort);
    var times: ConnectTimes = .{};
    const connection = switch (try connect_timed(
        client,
        detached,
        lookups,
        url,
        abort,
        connect_timeout_ms,
        reuse,
        &times,
    )) {
        .connection => |connection| connection,
        .cancelled => return cancel_early(sink, outcome),
        .failed => |err| {
            http.rc = switch (err) {
                error.Timeout => .timeout,
                else => if (times.lookup_failed) .resolve else .connect,
            };
            const target: Target = .of(client, uri);
            return transport_failure(arena, .connect, err, .{
                .host = target.host(),
                .port = target.port,
                .ms = elapsed(io, attempt_start) / std.time.ns_per_ms,
                .lookup_failed = times.lookup_failed,
            });
        },
    };
    if (!times.reused) {
        const connected_ns = elapsed(io, attempt_start);
        http.new_conns = 1;
        http.dns_ns = times.lookup_ns;
        switch (times.protocol) {
            .plain => http.connect_ns = connected_ns,
            .tls => http.tls_ns = connected_ns,
        }
    }
    const wire_headers = try wire_headers_of(arena, uri, headers, body.len);
    var http_request = client.request(.POST, uri, .{
        .redirect_behavior = .not_allowed,
        // Every line comes from `wire_headers_of`, in libcurl's order and case: the std
        // client writes none of its own (no Connection, User-Agent or Accept-Encoding).
        .headers = .{
            .host = .omit,
            .authorization = .omit,
            .user_agent = .omit,
            .connection = .omit,
            .accept_encoding = .omit,
            .content_type = .omit,
        },
        .extra_headers = wire_headers,
        .connection = connection,
    }) catch |err| {
        http.rc = .connect;
        // No request holds the connection yet: give it back as it is.
        client.connection_pool.release(connection, io);
        return switch (err) {
            error.Canceled => error.Canceled,
            else => {
                const target: Target = .of(client, uri);
                return transport_failure(arena, .connect, err, .{
                    .host = target.host(),
                    .port = target.port,
                    .ms = elapsed(io, attempt_start) / std.time.ns_per_ms,
                });
            },
        };
    };
    // Redirects are not allowed: the request keeps this connection to the end.
    abort.attach(io, connection.stream_reader.stream);
    var watch: Watch = .{ .abort = abort, .timeouts = timeouts, .start = attempt_start };
    defer {
        abort.detach(io);
        // A connection that was shut down never goes back to the pool.
        if (abort.is_set() or watch.fired() != .none) connection.closing = true;
        http_request.deinit();
    }
    // Before the defer above: the watch no longer cuts once the attempt detaches the socket.
    var watching: ?std.Io.Future(void) = io.concurrent(Watch.run, .{ &watch, io }) catch |err| no: {
        std.log.warn("transport: no watch for the time limits: {t}", .{err});
        break :no null;
    };
    defer if (watching) |*future| watch.stop(io, future);
    // Streams are read as they come: no compression.
    http_request.accept_encoding = @splat(false);
    http_request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
    send_body(&http_request, body) catch |err| {
        if (abort.is_set()) return cancel_early(sink, outcome);
        http.rc = .send;
        if (watch.fired() != .none) return watch.failure(arena, &http, 0);
        if (times.reused) return .stale;
        return transport_failure(arena, .send, err, .{});
    };
    watch.sent.set(io);
    var redirect_buffer: [0]u8 = undefined;
    var response = http_request.receiveHead(&redirect_buffer) catch |err| {
        if (abort.is_set()) return cancel_early(sink, outcome);
        http.rc = .receive;
        if (watch.fired() != .none) return watch.failure(arena, &http, 0);
        if (times.reused and nothing_received(err, connection)) return .stale;
        return switch (err) {
            error.ReadFailed => transport_failure(
                arena,
                .receive,
                connection.getReadError() orelse error.ReadFailed,
                .{},
            ),
            else => transport_failure(arena, .receive, err, .{}),
        };
    };
    watch.progress(io);
    watch.answered.set(io);
    if (outcome.head_ns == 0) outcome.head_ns = elapsed(io, start);
    const status: u16 = @backingInt(response.head.status);
    http.ttfb_ns = elapsed(io, attempt_start);
    http.status = status;
    outcome.status = status;
    // The head's strings are not valid after `reader`: the limits are read first.
    var head_headers = response.head.iterateHeaders();
    const limits = recover.limits_of(status, &head_headers, now_ms);
    var transfer_buffer: [CHUNK_BYTES]u8 = undefined;
    // POST only; only HEAD gets std's const Reader.ending, which a read would write.
    const reader = response.reader(&transfer_buffer);
    if (status != 200) {
        // The refused features are found on the whole body, as it comes; its text is kept to
        // ERROR_BODY_BYTES_MAX. A longer body has no text; a read failure has neither.
        var kept: std.ArrayList(u8) = .empty;
        var fits = true;
        var scan: recover.Scan = .{};
        var scanned: u64 = 0;
        // Each pass reads at least one byte or ends; ERROR_SCAN_BYTES_MAX bounds it.
        while (true) {
            const chunk = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => {
                    fits = false;
                    scan = .{};
                    break;
                },
            };
            watch.progress(io);
            scanned += chunk.len;
            if (scanned > recover.ERROR_SCAN_BYTES_MAX) {
                fits = false;
                scan = .{};
                break;
            }
            scan.push(chunk);
            if (kept.items.len + chunk.len > adapter.ERROR_BODY_BYTES_MAX) fits = false;
            if (fits) try kept.appendSlice(arena, chunk);
            reader.toss(chunk.len);
        }
        const text: []const u8 = if (fits) kept.items else "";
        outcome.refusals = scan.named;
        if (abort.is_set()) return cancel_early(sink, outcome);
        if (watch.fired() != .none) return watch.failure(arena, &http, text.len);
        var failure = try adapter.failure_of(arena, status, text, limits, now_ms);
        const refusal = failure.class != .quota and descriptor.quirks.login_refusal_text;
        if (refusal and try adapter.refuses_login(arena, text)) {
            failure.class = .auth;
        }
        return .{ .failure = failure };
    }
    var parser: adapter.Parser = .init(gpa, descriptor.wire);
    defer parser.deinit();
    // The answer's bytes so far, for the text of a total timeout.
    var received: u64 = 0;
    // Each pass reads at least one byte or ends; the stream limit of the framer bounds it.
    while (true) {
        if (abort.is_set()) return cancel(&parser, sink, outcome);
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                // A socket that was shut down reads as the end of the stream.
                if (abort.is_set()) return cancel(&parser, sink, outcome);
                if (watch.fired() != .none) return watch.failure(arena, &http, received);
                break;
            },
            error.ReadFailed => {
                if (abort.is_set()) return cancel(&parser, sink, outcome);
                if (watch.fired() != .none) return watch.failure(arena, &http, received);
                http.rc = .receive;
                // Without a body error, the connection's read failed and keeps its error.
                const cause: TransportError = if (response.bodyErr()) |body_error|
                    body_error
                else
                    connection.getReadError() orelse error.ReadFailed;
                return transport_failure(arena, .read, cause, .{});
            },
        };
        watch.progress(io);
        if (outcome.first_frame_ns == 0) outcome.first_frame_ns = @max(1, elapsed(io, start));
        received += chunk.len;
        try parser.push(chunk);
        reader.toss(chunk.len);
        while (try parser.next()) |events| {
            for (events) |event| {
                if (abort.is_set()) return cancel(&parser, sink, outcome);
                if (event.is_content() and outcome.first_delta_ns == 0)
                    outcome.first_delta_ns = elapsed(io, start);
                if (is_delta(event) and outcome.first_data_ns == 0) {
                    outcome.first_data_ns = @max(1, elapsed(io, start));
                    if (history_timer) |timer| timer.first_ns = timer.offset_ns();
                }
                if (event == .@"error") {
                    if (event.@"error".class == .transient) {
                        return .{ .failure = .{
                            .class = .transient,
                            .message = try arena.dupe(u8, event.@"error".message),
                            .status = status,
                        } };
                    }
                    outcome.failed = true;
                }
                sink.send(named(event, request, descriptor));
            }
        }
    }
    parser.end_input();
    while (try parser.next()) |events| {
        for (events) |event| {
            if (event == .@"error") {
                if (event.@"error".class == .transient) {
                    return .{ .failure = .{
                        .class = .transient,
                        .message = try arena.dupe(u8, event.@"error".message),
                        .status = status,
                    } };
                }
                outcome.failed = true;
            }
            sink.send(named(event, request, descriptor));
        }
    }
    for (try parser.finish()) |event| {
        if (event == .@"error") outcome.failed = true;
        sink.send(named(event, request, descriptor));
    }
    return .done;
}

/// The time limits of one attempt after its connect.
pub const Timeouts = struct {
    /// From the end of the body to the response head.
    first_byte_ms: u32 = FIRST_BYTE_MS,
    /// From the attempt's start to the end of the answer.
    total_ms: u32 = TOTAL_MS,
    /// From the head or the last body chunk to the next body chunk.
    idle_ms: u32 = 120_000,
};

/// The time limits of one attempt, kept by a watch task. The attempt sets `sent` when the
/// body went out and `answered` when the head came; `stop` sets all three events, so each
/// wait of the task ends. When a limit passes first, the task notes which one and cuts the
/// socket (`Abort.cut`); the attempt reads the cut as that timeout. The attempt owns the
/// watch on its stack and awaits the task before it returns.
pub const Watch = struct {
    abort: *Abort,
    timeouts: Timeouts,
    start: std.Io.Timestamp,
    sent: std.Io.Event = .unset,
    answered: std.Io.Event = .unset,
    ended: std.Io.Event = .unset,
    /// Nanoseconds from `start` to the head or the last body chunk.
    last_progress_ns: std.atomic.Value(u64) = .init(0),
    limit: std.atomic.Value(Limit) = .init(.none),
    /// Milliseconds from the attempt's start to the cut.
    fired_ms: u64 = 0,

    pub const Limit = enum(u8) { none, first_byte, idle, total };

    pub fn progress(watch: *Watch, io: std.Io) void {
        watch.last_progress_ns.store(elapsed(io, watch.start), .monotonic);
    }

    pub fn fired(watch: *const Watch) Limit {
        return watch.limit.load(.acquire);
    }

    pub fn run(watch: *Watch, io: std.Io) void {
        const total_at = watch.start.addDuration(.fromMilliseconds(watch.timeouts.total_ms));
        if (!watch.wait_until(io, &watch.sent, total_at)) return watch.fire(io, .total);
        if (watch.ended.isSet()) return;
        const first_at = std.Io.Timestamp.now(io, .awake)
            .addDuration(.fromMilliseconds(watch.timeouts.first_byte_ms));
        const first_first = first_at.nanoseconds < total_at.nanoseconds;
        const head_at = if (first_first) first_at else total_at;
        if (!watch.wait_until(io, &watch.answered, head_at))
            return watch.fire(io, if (first_first) .first_byte else .total);
        // The total deadline bounds every wait. A chunk only stores a timestamp; the
        // watch checks it again when the old idle deadline passes.
        const idle_duration: std.Io.Duration = .fromMilliseconds(watch.timeouts.idle_ms);
        while (!watch.ended.isSet()) {
            const last = watch.last_progress_ns.load(.monotonic);
            const last_at = watch.start.addDuration(.fromNanoseconds(last));
            const idle_at = last_at.addDuration(idle_duration);
            const idle_first = idle_at.nanoseconds < total_at.nanoseconds;
            const body_at = if (idle_first) idle_at else total_at;
            if (watch.wait_until(io, &watch.ended, body_at)) return;
            if (!idle_first) return watch.fire(io, .total);
            if (last == watch.last_progress_ns.load(.monotonic)) return watch.fire(io, .idle);
        }
    }

    /// False: `at` passed before the event. A canceled task counts as set: it cuts nothing.
    fn wait_until(_: *Watch, io: std.Io, event: *std.Io.Event, at: std.Io.Timestamp) bool {
        event.waitTimeout(io, .{ .deadline = .{ .raw = at, .clock = .awake } }) catch |err|
            return switch (err) {
                error.Timeout => false,
                error.Canceled => true,
            };
        return true;
    }

    fn fire(watch: *Watch, io: std.Io, limit: Limit) void {
        assert(limit != .none);
        watch.fired_ms = elapsed(io, watch.start) / std.time.ns_per_ms;
        watch.limit.store(limit, .release);
        watch.abort.cut(io);
    }

    pub fn stop(watch: *Watch, io: std.Io, future: *std.Io.Future(void)) void {
        watch.ended.set(io);
        watch.answered.set(io);
        watch.sent.set(io);
        future.await(io);
    }

    /// libcurl's words for the limit that passed: the reference's own text for the first
    /// byte, CURLE_OPERATION_TIMEDOUT's for the idle and total limits.
    fn failure(
        watch: *const Watch,
        arena: std.mem.Allocator,
        http: *telemetry.Http,
        received: u64,
    ) std.mem.Allocator.Error!Attempt {
        http.rc = .timeout;
        const message = switch (watch.fired()) {
            .none => unreachable,
            .first_byte => try arena.print(
                "curl: (28) no answer in {d} ms",
                .{watch.timeouts.first_byte_ms},
            ),
            .idle => try arena.print(
                "curl: (28) Operation too slow. Less than 1 bytes/sec transferred " ++
                    "the last {d} seconds",
                .{@divTrunc(watch.timeouts.idle_ms, std.time.ms_per_s)},
            ),
            .total => try arena.print(
                "curl: (28) Operation timed out after {d} milliseconds with {d} bytes received",
                .{ watch.fired_ms, received },
            ),
        };
        return .{ .failure = .{
            .class = try recover.classify(arena, 0, message, .{}),
            .message = message,
        } };
    }
};

/// The event with the tool's own name where the wire renamed the request's tools.
fn named(event: Event, request: *const Request, descriptor: *const Descriptor) Event {
    if (!descriptor.quirks.claude_code) return event;
    switch (event) {
        .tool_start => |start| {
            var out = start;
            out.name = anthropic.tool_name_of_request(.claude_code, request, start.name);
            return .{ .tool_start = out };
        },
        else => return event,
    }
}

/// A piece of the answer's text, thinking, signature or tool arguments.
fn is_delta(event: Event) bool {
    return switch (event) {
        .text_delta, .thinking_delta, .signature, .compaction_delta, .tool_args_delta => true,
        .thinking_start,
        .redacted_thinking,
        .compaction_start,
        .compaction_item,
        .tool_start,
        .tool_end,
        .usage,
        .stop,
        .@"error",
        .retry_start,
        .retry_end,
        => false,
    };
}

/// The attempt's `YMIR_HTTP_LOG` line; a cancel is libcurl's "aborted".
fn log_http(
    io: std.Io,
    path: []const u8,
    http: *telemetry.Http,
    attempt_start: std.Io.Timestamp,
    abort: *const Abort,
) void {
    http.total_ns = elapsed(io, attempt_start);
    if (abort.is_set() and http.rc == .ok) http.rc = .aborted;
    telemetry.append_http(io, path, http);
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
    target: Target,
    /// The lookup's addresses when `target.by_name`.
    addresses: Addresses,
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

/// Where a URL connects to.
const Target = struct {
    host_buffer: [HostName.max_len]u8 = undefined,
    host_len: u8 = 0,
    port: u16 = 0,
    protocol: std.http.Client.Protocol = .plain,
    /// A host name without a proxy: the transport looks it up and connects to its addresses.
    /// Else (an IP address, a proxy, a URL that std rejects) the client connects as it is.
    by_name: bool = false,

    fn of(client: *const std.http.Client, uri: std.Uri) Target {
        var target: Target = .{};
        const protocol = std.http.Client.Protocol.fromUri(uri) orelse return target;
        target.protocol = protocol;
        const proxy = switch (protocol) {
            .plain => client.http_proxy,
            .tls => client.https_proxy,
        };
        if (proxy != null) return target;
        const name = HostName.fromUri(uri, &target.host_buffer) catch return target;
        if (name.bytes.ptr != &target.host_buffer)
            @memcpy(target.host_buffer[0..name.bytes.len], name.bytes);
        target.host_len = @intCast(name.bytes.len);
        target.port = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        };
        // An IP address needs no lookup: the client connects to it as it is.
        if (IpAddress.parse(name.bytes, 0)) |_| return target else |_| {}
        target.by_name = true;
        return target;
    }

    fn host(target: *const Target) []const u8 {
        return target.host_buffer[0..target.host_len];
    }
};

/// Why a lookup failed: the resolver, or no free slot for the lookup.
const ResolveFailure = LookupError || error{ TooManyLookups, ConcurrencyUnavailable };
const ConnectMode = enum { allow_inline, require_task };

/// Why a connect failed: the lookup, the connect or the connect timeout.
pub const ConnectFailure = ResolveFailure || std.http.Client.RequestError || error{Timeout};

pub const Connected = union(enum) {
    connection: *std.http.Client.Connection,
    cancelled,
    failed: ConnectFailure,
};

/// What one connect did, for the HTTP log.
pub const ConnectTimes = struct {
    /// A free pooled connection: no lookup, no connect.
    reused: bool = false,
    lookup_ns: u64 = 0,
    lookup_failed: bool = false,
    protocol: std.http.Client.Protocol = .plain,
};

/// Connects for one attempt. A cancel ends the wait at once and leaves the connect task to
/// end alone (see `ConnectJob`).
pub fn connect(
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
    url: []const u8,
    abort: *Abort,
    timeout_ms: u32,
) Error!Connected {
    var times: ConnectTimes = .{};
    return connect_timed(client, detached, lookups, url, abort, timeout_ms, .pooled, &times);
}

/// Never fall back to inline DNS or TLS if a subagent cannot start. The caller must arm
/// an abort deadline before this call; the task can complete after the caller leaves.
pub fn connect_bounded(
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
    url: []const u8,
    abort: *Abort,
    timeout_ms: u32,
) Error!Connected {
    var times: ConnectTimes = .{};
    return connect_with(
        client,
        detached,
        lookups,
        url,
        abort,
        timeout_ms,
        .pooled,
        &times,
        .require_task,
    );
}

/// `connect`, and what it did in `times`.
pub fn connect_timed(
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
    url: []const u8,
    abort: *Abort,
    timeout_ms: u32,
    reuse: Reuse,
    times: *ConnectTimes,
) Error!Connected {
    return connect_with(
        client,
        detached,
        lookups,
        url,
        abort,
        timeout_ms,
        reuse,
        times,
        .allow_inline,
    );
}

fn connect_with(
    client: *std.http.Client,
    detached: *std.Io.Group,
    lookups: *Lookups,
    url: []const u8,
    abort: *Abort,
    timeout_ms: u32,
    reuse: Reuse,
    times: *ConnectTimes,
    mode: ConnectMode,
) Error!Connected {
    const io = client.io;
    assert(url.len <= adapter.URL_BYTES_MAX);
    const target: Target = .of(client, try std.Uri.parse(url));
    times.protocol = target.protocol;
    var addresses: Addresses = .{};
    if (target.host_len > 0 and reuse == .pooled) {
        const criteria: std.http.Client.ConnectionPool.Criteria = .{
            .host = .{ .bytes = target.host() },
            .port = target.port,
            .protocol = target.protocol,
        };
        if (lookups.idle_expired(io)) {
            // Each pass takes one free connection out of the pool, which holds at most
            // idle_connections_max of them.
            for (0..idle_connections_max) |_| {
                const idle = (try client.connection_pool.findConnection(io, criteria)) orelse
                    break;
                idle.closing = true;
                client.connection_pool.release(idle, io);
            }
        }
        if (try client.connection_pool.findConnection(io, criteria)) |connection| {
            times.reused = true;
            return connected(client, abort, connection, false);
        }
    }
    // Set the bound before opening a socket. Reuse needs only the lookup lock.
    try client.connection_pool.resize(io, idle_connections_max);
    if (target.by_name) {
        const lookup_start = std.Io.Timestamp.now(io, .awake);
        const resolved = try lookups.resolve(io, detached, target.host(), target.port, abort, mode);
        times.lookup_ns = elapsed(io, lookup_start);
        switch (resolved) {
            .addresses => |found| addresses = found,
            .cancelled => return .cancelled,
            .failed => |err| {
                times.lookup_failed = true;
                return .{ .failed = err };
            },
        }
    }
    const job = try client.allocator.create(ConnectJob);
    job.* = .{
        .client = client,
        .io = io,
        .allocator = client.allocator,
        .url_buffer = undefined,
        .url_len = @intCast(url.len),
        .timeout_ms = timeout_ms,
        .target = target,
        .addresses = addresses,
    };
    @memcpy(job.url_buffer[0..url.len], url);
    detached.concurrent(io, connect_task, .{job}) catch {
        defer client.allocator.destroy(job);
        switch (mode) {
            .require_task => return .{ .failed = error.ConcurrencyUnavailable },
            .allow_inline => {},
        }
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

fn connected(
    client: *std.http.Client,
    abort: *Abort,
    result: ConnectJob.Result,
    timed_out: bool,
) Error!Connected {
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
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(
            job.timeout_ms,
        ), .clock = .awake } };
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
    if (job.target.by_name) return connect_addresses(job);
    // The caller parsed the same URL before it started the task.
    const uri = std.Uri.parse(job.url()) catch unreachable;
    const request = try job.client.request(.POST, uri, .{ .redirect_behavior = .not_allowed });
    return request.connection.?;
}

/// Connects to the lookup's addresses in order. The connection keeps the host name: TLS checks
/// the certificate for it and the pool finds the connection by it.
fn connect_addresses(job: *ConnectJob) ConnectJob.Result {
    const client = job.client;
    const target = &job.target;
    if (target.protocol == .tls) try load_ca_bundle(client);
    const host: HostName = .{ .bytes = target.host() };
    var last: std.http.Client.RequestError = error.UnknownHostName;
    for (job.addresses.slice()) |address| {
        var text_buffer: [ADDRESS_TEXT_MAX]u8 = undefined;
        return client.connectTcpOptions(.{
            .host = .{ .bytes = address_text(&text_buffer, address) },
            .port = target.port,
            .protocol = target.protocol,
            .proxied_host = host,
            .proxied_port = target.port,
        }) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => {
                last = err;
                continue;
            },
        };
    }
    return last;
}

/// The address without its port, as text that connects without a lookup.
fn address_text(buffer: *[ADDRESS_TEXT_MAX]u8, address: IpAddress) []const u8 {
    return switch (address) {
        .ip4 => |ip4| std.mem.print(
            buffer,
            "{d}.{d}.{d}.{d}",
            .{ ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3] },
        ) catch unreachable,
        .ip6 => |ip6| text: {
            var length: usize = 0;
            for (0..8) |group| {
                const value = std.mem.readInt(u16, ip6.bytes[group * 2 ..][0..2], .big);
                const part = std.mem.print(buffer[length..], "{s}{x}", .{ if (group == 0)
                    ""
                else
                    ":", value }) catch unreachable;
                length += part.len;
            }
            break :text buffer[0..length];
        },
    };
}

/// Loads the CA bundle once, as `std.http.Client.request` does before a TLS connect: the TLS
/// handshake of `connectTcpOptions` needs it.
fn load_ca_bundle(client: *std.http.Client) std.http.Client.RequestError!void {
    if (std.http.Client.disable_tls) return;
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return;
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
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

/// `err` is the error of the step: each step has its own std error set.
/// The errors of one attempt's connect, send, head and body.
const TransportError = ConnectFailure || std.Io.Writer.Error ||
    std.http.Client.Request.ReceiveHeadError ||
    std.http.Client.Connection.ReadError || std.http.Reader.BodyError;

/// The step of an attempt that failed.
const Step = enum { connect, send, receive, read };

/// Where a connect failed, for its text.
const Place = struct {
    host: []const u8 = "",
    port: u16 = 0,
    /// Milliseconds from the attempt's start to the failure.
    ms: u64 = 0,
    lookup_failed: bool = false,
};

/// The failure's class follows from its text, as an HTTP failure's does from its body.
fn transport_failure(
    arena: std.mem.Allocator,
    step: Step,
    err: TransportError,
    place: Place,
) std.mem.Allocator.Error!Attempt {
    const message = try transfer_text(arena, step, err, place);
    return .{ .failure = .{
        .class = try recover.classify(arena, 0, message, .{}),
        .message = message,
    } };
}

/// The text of a transfer failure: libcurl's code and error-buffer words for the same failure
/// (libcurl 8.23, the `curl: (N) why` form). The parent of a subagent reads this text, and the
/// subagent's end cause and the retry class come from its words. A failure that libcurl words
/// from its TLS library or its own parser details gets the code and the std error's name.
fn transfer_text(
    arena: std.mem.Allocator,
    step: Step,
    err: TransportError,
    place: Place,
) std.mem.Allocator.Error![]const u8 {
    switch (step) {
        .connect => {
            if (place.lookup_failed)
                return arena.print("curl: (6) Could not resolve host: {s}", .{place.host});
            return switch (err) {
                error.Timeout => arena.print(
                    "curl: (28) Connection timed out after {d} milliseconds",
                    .{place.ms},
                ),
                error.TlsInitializationFailed, error.CertificateBundleLoadFailure => arena.print(
                    "curl: (35) TLS connect error: {t}",
                    .{err},
                ),
                else => arena.print(
                    "curl: (7) Failed to connect to {s}:{d} after {d} ms: " ++
                        "Could not connect to server",
                    .{ place.host, place.port, place.ms },
                ),
            };
        },
        .send, .receive, .read => return switch (err) {
            error.HttpConnectionClosing,
            error.HttpRequestTruncated,
            => "curl: (52) Empty reply from server",
            error.HttpChunkTruncated,
            => "curl: (18) transfer closed with outstanding read data remaining",
            error.HttpHeadersInvalid => "curl: (1) Received HTTP/0.9 when not allowed",
            error.ConnectionResetByPeer => "curl: (56) Recv failure: Connection reset by peer",
            // A TLS record that the peer cut, without its close_notify.
            error.TlsConnectionTruncated => SSL_READ ++
                "error:0A000126:SSL routines::unexpected eof while reading, errno 0",
            error.TlsBadRecordMac => SSL_READ ++
                "error:0A000119:SSL routines::decryption failed or bad record mac, errno 0",
            else => arena.print("curl: (56) Recv failure: {t}", .{err}),
        },
    }
}

/// libcurl's start of a TLS read failure, with the reference's OpenSSL. Measured with the
/// libcurl that the reference links (8.23.0, OpenSSL 4.1.0) and a TLS server killed in a
/// record. The bad record mac reason is OpenSSL's text for its code (`openssl errstr`).
const SSL_READ = "curl: (56) OpenSSL SSL_read: OpenSSL/4.1.0: ";

const testing = std.testing;

test "providers transport: a transfer failure reads as libcurl's; the code gives the class" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct {
        step: Step,
        err: TransportError,
        place: Place = .{},
        text: []const u8,
        class: types.FailClass = .transient,
    };
    const refused: Place = .{ .host = "127.0.0.1", .port = 9 };
    const cases = [_]Case{
        .{
            .step = .connect,
            .err = error.ConnectionRefused,
            .place = refused,
            .text = "curl: (7) Failed to connect to 127.0.0.1:9 after 0 ms: " ++
                "Could not connect to server",
        },
        .{
            .step = .connect,
            .err = error.NetworkUnreachable,
            .place = .{ .host = "api.example", .port = 443, .ms = 12 },
            .text = "curl: (7) Failed to connect to api.example:443 after 12 ms: " ++
                "Could not connect to server",
        },
        .{
            .step = .connect,
            .err = error.UnknownHostName,
            .place = .{ .host = "nonexistent-host.invalid", .lookup_failed = true },
            .text = "curl: (6) Could not resolve host: nonexistent-host.invalid",
        },
        .{
            .step = .connect,
            .err = error.Timeout,
            .place = .{ .host = "10.255.255.1", .port = 80, .ms = 20001 },
            .text = "curl: (28) Connection timed out after 20001 milliseconds",
        },
        .{
            .step = .connect,
            .err = error.TlsInitializationFailed,
            .text = "curl: (35) TLS connect error: TlsInitializationFailed",
        },
        .{
            .step = .receive,
            .err = error.HttpConnectionClosing,
            .text = "curl: (52) Empty reply from server",
        },
        .{
            .step = .receive,
            .err = error.ConnectionResetByPeer,
            .text = "curl: (56) Recv failure: Connection reset by peer",
        },
        .{
            .step = .read,
            .err = error.TlsConnectionTruncated,
            .text = "curl: (56) OpenSSL SSL_read: OpenSSL/4.1.0: " ++
                "error:0A000126:SSL routines::unexpected eof while reading, errno 0",
        },
        .{
            .step = .receive,
            .err = error.TlsBadRecordMac,
            .text = "curl: (56) OpenSSL SSL_read: OpenSSL/4.1.0: " ++
                "error:0A000119:SSL routines::decryption failed or bad record mac, errno 0",
        },
        .{
            .step = .read,
            .err = error.HttpChunkTruncated,
            .text = "curl: (18) transfer closed with outstanding read data remaining",
        },
        .{
            .step = .receive,
            .err = error.HttpHeadersInvalid,
            .text = "curl: (1) Received HTTP/0.9 when not allowed",
            .class = .permanent,
        },
    };
    for (cases) |case| {
        const failed = try transport_failure(arena, case.step, case.err, case.place);
        try testing.expectEqualStrings(case.text, failed.failure.message);
        try testing.expectEqual(case.class, failed.failure.class);
        try testing.expectEqual(0, failed.failure.status);
    }
}

/// A resolver that waits until `release`, then fails: a stalled system resolver.
const StallResolver = struct {
    calls: std.atomic.Value(u32) = .init(0),
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn resolver(stall: *StallResolver) Resolver {
        return .{ .context = stall, .function = lookup };
    }

    fn lookup(
        context: ?*anyopaque,
        io: std.Io,
        host: []const u8,
        port: u16,
        out: *Addresses,
    ) LookupError!void {
        _ = host;
        _ = port;
        _ = out;
        const stall: *StallResolver = @ptrCast(@alignCast(context.?));
        _ = stall.calls.fetchAdd(1, .acq_rel);
        stall.entered.set(io);
        try stall.release.wait(io);
        return error.UnknownHostName;
    }
};

const STALL_CALLS: u32 = 8;
const STALL_URL = "https://stalled.example/v1/messages";
/// The longest wait for the calls to reach the lookup, so a failing test ends.
const STALL_READY_MS_MAX: u32 = 5_000;
const STALL_CANCEL_NS_MAX: u64 = 100 * std.time.ns_per_ms;

test "transport: calls to a host whose lookup stalls share one lookup and start no task" {
    const io = testing.io;
    var client: std.http.Client = .{ .allocator = testing.allocator, .io = io };
    defer client.deinit();
    var detached: std.Io.Group = .init;
    defer detached.cancel(io);
    var stall: StallResolver = .{};
    defer stall.release.set(io);
    var lookups: Lookups = .{ .resolver = stall.resolver() };
    var aborts: [STALL_CALLS]Abort = @splat(.{});
    var futures: [STALL_CALLS]std.Io.Future(Error!Connected) = undefined;
    var started: u32 = 0;
    defer for (futures[0..started]) |*future| {
        if (future.cancel(io)) |_| {} else |err| std.log.debug(
            "transport test: connect: {t}",
            .{err},
        );
    };
    for (&futures, &aborts) |*future, *abort| {
        future.* = try io.concurrent(
            connect,
            .{ &client, &detached, &lookups, STALL_URL, abort, CONNECT_TIMEOUT_MS },
        );
        started += 1;
    }

    // Every call waits on the one flight of the host.
    var waiting: u32 = 0;
    var flights: u32 = 0;
    const deadline: std.Io.Timeout = .{
        .duration = .{ .clock = .awake, .raw = .fromMilliseconds(STALL_READY_MS_MAX) },
    };
    const waits_max = 64;
    {
        lookups.mutex.lockUncancelable(io);
        defer lookups.mutex.unlock(io);
        for (0..waits_max) |_| {
            waiting = 0;
            flights = 0;
            for (lookups.waiters) |waiter| waiting += @intFromBool(waiter.active);
            for (lookups.flights) |flight| flights += @intFromBool(flight.active);
            if (waiting == STALL_CALLS) break;
            lookups.waiters_changed.waitTimeout(io, &lookups.mutex, deadline) catch break;
        }
    }
    try stall.entered.waitTimeout(io, deadline);
    try testing.expectEqual(STALL_CALLS, waiting);
    try testing.expectEqual(@as(u32, 1), flights);
    try testing.expectEqual(@as(u32, 1), stall.calls.load(.acquire));

    // A cancel ends one wait at once; the lookup goes on for the others.
    const cancel_start = std.Io.Timestamp.now(io, .awake);
    aborts[0].set(io);
    try testing.expectEqual(Connected.cancelled, try futures[0].await(io));
    const cancel_ns: u64 = @intCast(@max(0, cancel_start.untilNow(io, .awake).toNanoseconds()));
    try testing.expect(cancel_ns <= STALL_CANCEL_NS_MAX);

    // The lookup fails: every other call gets its error, and no second lookup started.
    stall.release.set(io);
    for (futures[1..]) |*future| {
        const result = try future.await(io);
        try testing.expectEqual(@as(ConnectFailure, error.UnknownHostName), result.failed);
    }
    try detached.await(io);
    try testing.expectEqual(16, client.connection_pool.free_size);
    try testing.expectEqual(@as(u32, 1), stall.calls.load(.acquire));
    lookups.mutex.lockUncancelable(io);
    defer lookups.mutex.unlock(io);
    for (lookups.flights) |flight| try testing.expect(!flight.active);
    for (lookups.waiters) |waiter| try testing.expect(!waiter.active);
}

test "transport: the http log origin drops the URL's user info" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("http://h:1", try log_origin(a, "http://u:p@h:1/v1"));
    try std.testing.expectEqualStrings("https://h", try log_origin(a, "https://u@h/v1/x"));
    try std.testing.expectEqualStrings("http://h:1", try log_origin(a, "http://h:1/v1"));
}

test "transport: an address connects as text without a lookup" {
    var buffer: [ADDRESS_TEXT_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "10.0.0.7",
        address_text(&buffer, try IpAddress.parse("10.0.0.7", 443)),
    );
    try testing.expectEqualStrings(
        "2001:db8:0:0:0:0:0:1",
        address_text(&buffer, try IpAddress.parse("2001:db8::1", 443)),
    );
}

test "transport: a Claude Code call gets the tool's own name; other providers keep the name" {
    const tools = [_]types.ToolSchema{.{ .name = "bash", .description = "", .schema = "{}" }};
    const request: Request = .{ .model = "claude-opus-4-7", .tools = &tools };
    const start: Event = .{ .tool_start = .{ .index = 0, .id = "c1", .name = "mcp__ymir__bash" } };
    const subscription = &descriptor_mod.test_claude_subscription;
    const own = named(start, &request, subscription);
    try testing.expectEqualStrings("bash", own.tool_start.name);
    try testing.expectEqualStrings("c1", own.tool_start.id);
    const api = named(start, &request, descriptor_mod.find("anthropic").?);
    try testing.expectEqualStrings("mcp__ymir__bash", api.tool_start.name);
    const text: Event = .{ .text_delta = "mcp__ymir__bash" };
    const kept = named(text, &request, subscription);
    try testing.expectEqualStrings("mcp__ymir__bash", kept.text_delta);
}

test "transport: plugin beta merge preserves dynamic Anthropic betas and allows pre-frame 400" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const req: Request = .{
        .model = "claude-opus-5",
        .speed = .fast,
        .context_management = .{
            .clear_tool_uses_trigger = 80_000,
            .clear_tool_uses_keep = 3,
            .clear_tool_uses_at_least = 5_000,
        },
    };
    const plugin_hdrs = [_]adapter.Header{
        .{ .name = "authorization", .value = "Bearer tok" },
        .{ .name = "anthropic-beta", .value = "claude-code-20250219,oauth-2025-04-20" },
    };
    const merged = try merge_anthropic_betas(arena, &plugin_hdrs, &req, .empty);
    try testing.expectEqual(@as(usize, 2), merged.len);
    try testing.expect(std.mem.find(u8, merged[1].value, "claude-code-20250219") != null);
    try testing.expect(std.mem.find(u8, merged[1].value, "fast-mode-2026-02-01") != null);
    try testing.expect(std.mem.find(u8, merged[1].value, "context-management-2025-06-27") != null);

    // Refused features are omitted when re-merging.
    var refused: recover.Features = .empty;
    refused.insert(.context_management);
    const merged2 = try merge_anthropic_betas(arena, &plugin_hdrs, &req, refused);
    try testing.expect(std.mem.find(u8, merged2[1].value, "fast-mode-2026-02-01") != null);
    try testing.expect(std.mem.find(u8, merged2[1].value, "context-management-2025-06-27") == null);

    // Pre-frame 400 refusal recovery is enabled for plugin-backed providers, blocked mid-stream.
    var dummy: u8 = 0;
    const dummy_link: provider_hook.Link = .{
        .context = &dummy,
        .owner = .{ .entry = @fromBackingInt(@intCast(0)), .generation = 0 },
        .invoke_fn = struct {
            fn f(
                _: *anyopaque,
                _: std.mem.Allocator,
                _: provider_hook.Owner,
                _: provider_hook.Phase,
                _: []const u8,
            ) provider_hook.Error![]const u8 {
                return "";
            }
        }.f,
    };
    const opts: Options = .{ .provider = dummy_link };
    const sink: Sink = .{ .context = &dummy, .function = struct {
        fn e(_: *anyopaque, _: Event) void {}
    }.e };
    var refusals: recover.Features = .empty;
    refusals.insert(.context_management);
    const failure: types.Failure = .{ .class = .permanent, .message = "400", .status = 400 };
    const pre_frame: Outcome = .{ .refusals = refusals, .first_frame_ns = 0 };
    try testing.expectEqual(
        @as(?recover.Feature, .context_management),
        refusal_of(opts, sink, failure, &pre_frame, .empty),
    );
    const mid_stream: Outcome = .{ .refusals = refusals, .first_frame_ns = 42 };
    try testing.expectEqual(
        @as(?recover.Feature, null),
        refusal_of(opts, sink, failure, &mid_stream, .empty),
    );
}
