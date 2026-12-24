//! One connection to the host socket: JSON-RPC requests with ids and their replies, the event
//! stream, and the reconnect after a link loss. It speaks the wire only and imports no server
//! code.
//!
//! One caller (the frame thread) calls `call`, `begin_async` and `poll_message`. The link's
//! own tasks (`Link.zig`) read and write the socket, so a send never waits on the host and a
//! poll only takes lines that came. A line that comes while a call waits for its reply (an
//! event, a server request) waits in a bounded queue for `next_message`. Results and messages
//! live in the arena the caller passes.

const std = @import("std");
const wire = @import("wire.zig");
const usage = @import("provider_usage.zig");
const host_pipe = @import("host_pipe.zig");
const Link = @import("Link.zig");
const builtin = @import("builtin");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// The lines that may wait for `next_message`: a full replay (16,384 lines) and a margin.
pub const PENDING_LINES_MAX: u32 = Link.LINES_MAX;
/// The bytes that may wait for `next_message`: twice the server's output limit per client.
pub const PENDING_BYTES_MAX: u32 = Link.BYTES_MAX;
/// Stale replies (of calls that timed out) a wait skips before it gives up.
pub const STALE_REPLIES_MAX: u32 = 1024;
/// The server's limit of subscriptions per client.
pub const SUBSCRIPTIONS_MAX: u32 = 64;
pub const SESSION_ID_BYTES_MAX: u32 = 64;
/// Maximum concurrent non-blocking RPCs tracked in `Client.async_slots`.
pub const ASYNC_SLOTS_MAX: usize = 32;
const ASYNC_TAG_BYTES_MAX: usize = 128;
/// One more wait for a late reply when the config sets no timeout.
const EXTENSION_MS_DEFAULT: u32 = 30_000;

/// Closed set of non-blocking async RPC categories multiplexed by `Client`.
pub const AsyncKind = enum(u8) {
    subagent_diff,
    session_read,
    settings_read,
    subagents_list,
    queue_list,
    plan_read,
    /// `inbox/list` for the dialog of held mail.
    inbox_list,
    commands_list,
    host_summary,
    project_sessions,
    more_sessions,
    /// `x-ymir/sessions/find` with the pinned ids that no page has.
    pinned_sessions,
    /// `x-ymir/sessions/find` with the text of a session search.
    find_sessions,
    session_items,
    vcs_diff,
    project_draft_read,
    session_stats,
    usage_summary,
    session_profile,
    backlog_list,
    untitled_session_read,
    untitled_project_sessions,
    /// `begin_subscribe`: the client keeps the session when its reply comes.
    session_subscribe,
    /// Silent background `session/subscribe` delta sync after a warm session cache hit.
    warm_delta_sync,
    files_find,
    symbols_find,
    request_respond,
    turn_interrupt,
    subagents_cancel,
    worktree_list,
    worktree_branches,
    worktree_remove,
    worktree_merge,
    git_panel,
    git_action,
    fs_exists,
    grammars_status,
    grammar_offer_read,
    turn_start,
    /// `x-ymir/session/trash` of an unused `/btw` copy, after its tab closed.
    side_trash,
    /// `session/close` of a `/btw` copy, after its tab closed.
    side_close,
};
pub const AsyncMeta = struct {
    tag: []const u8 = "",
    aux: []const u8 = "",
    aux_i64: i64 = 0,
    aux_u8: u8 = 0,
};

pub const AsyncSlotView = struct {
    id: i64,
    kind: AsyncKind,
    method: wire.Method,
    timed_out: bool,
    tag: []const u8,
    aux: []const u8,
    aux_i64: i64,
    aux_u8: u8,
    extensions: u8,
};

const AsyncSlot = struct {
    active: bool = false,
    kind: AsyncKind = .subagent_diff,
    method: wire.Method = .@"vcs/diff",
    id: i64 = 0,
    deadline: Io.Timeout = .none,
    received: bool = false,
    line: std.ArrayList(u8) = .empty,
    tag_buf: [ASYNC_TAG_BYTES_MAX]u8 = undefined,
    tag_len: u8 = 0,
    aux_buf: [ASYNC_TAG_BYTES_MAX]u8 = undefined,
    aux_len: u8 = 0,
    aux_i64: i64 = 0,
    aux_u8: u8 = 0,
    /// How many times `extend_async` moved the deadline.
    extensions: u8 = 0,

    fn tag(slot: *const AsyncSlot) []const u8 {
        return slot.tag_buf[0..slot.tag_len];
    }

    fn aux(slot: *const AsyncSlot) []const u8 {
        return slot.aux_buf[0..slot.aux_len];
    }

    fn reset(slot: *AsyncSlot) void {
        slot.active = false;
        slot.received = false;
        slot.id = 0;
        slot.deadline = .none;
        slot.tag_len = 0;
        slot.aux_len = 0;
        slot.aux_i64 = 0;
        slot.aux_u8 = 0;
        slot.extensions = 0;
        slot.line.clearRetainingCapacity();
    }
};
/// The size of `sun_path` on this system: 104 bytes on macOS and the BSDs, 108 on Linux and on
/// Windows (`afunix.h`), where `std.posix` is not available.
pub const SOCKET_PATH_BYTES_MAX: u32 = if (builtin.os.tag == .windows)
    108
else
    @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len;
pub const ERROR_MESSAGE_BYTES_MAX: u32 = 256;
/// The `server_info.build` of the host built with this client.
pub const BUILD_ID: []const u8 = @import("build_options").build_id;
pub const WIRE_ID: []const u8 = @import("build_options").wire_id;
/// The product version of this build (`-Dversion`, shared/Version.zig), or `dev`.
pub const VERSION: []const u8 = @import("build_options").version;
/// The message of the error that a call of a method the host does not list gets.
pub const NOT_SERVED_MESSAGE = "the host does not serve this method";
/// The JSON-RPC code of method_not_found.
const METHOD_NOT_FOUND_CODE: i64 = -32601;

pub const Config = struct {
    /// `client_info` of `initialize`; the slices outlive the client.
    name: []const u8 = "ymir-client",
    version: []const u8 = "0",
    /// The longest wait for one reply or one message.
    timeout_ms: u32 = 30_000,
};

pub const Error = error{
    /// The link is gone: `reconnect`.
    Closed,
    NotConnected,
    Timeout,
    /// No concurrent wait is possible on this `Io`: a timeout needs one.
    ConcurrencyUnavailable,
    Canceled,
    /// The server sent a line longer than its own message limit.
    LineTooLong,
    /// Too many lines wait for `next_message`.
    Backlog,
    /// The reply is an error: `last_error` has its kind.
    Remote,
    /// A line that is not a JSON-RPC message, or a reply this client cannot decode.
    BadMessage,
    TooManySubscriptions,
    SessionIdTooLong,
    OutOfMemory,
};

pub const ConnectError = std.Io.net.UnixAddress.ConnectError || host_pipe.ConnectError ||
    Link.OpenError;

/// The error reply of the last call that failed with `error.Remote`.
pub const RemoteError = struct {
    /// The method of the call that got the error reply.
    method: ?wire.Method = null,
    /// Null: a kind this client does not know.
    kind: ?wire.ErrorKind = null,
    missing_git_worktree: bool = false,
    code: i64 = 0,
    message_buffer: [ERROR_MESSAGE_BYTES_MAX]u8 = undefined,
    message_len: u32 = 0,

    pub fn message(remote: *const RemoteError) []const u8 {
        return remote.message_buffer[0..remote.message_len];
    }
};

/// A server request (`request/approval`, `request/dialog`): its id, to answer it, and the
/// request.
pub const ServerRequest = struct {
    id: wire.Value,
    method: wire.ServerMethod,
    request: wire.Request,
};

/// A line from the server that is not a reply.
pub const Message = union(enum) {
    event: wire.Event,
    request: ServerRequest,
    host_closing: wire.XHostClosingParams,
    /// A notification, a server request or an event type this client does not know: its
    /// method or its event type. A client ignores it.
    unknown: []const u8,
};

const Subscription = struct {
    session_buffer: [SESSION_ID_BYTES_MAX]u8 = undefined,
    session_len: u8 = 0,
    /// The seq of the last durable event given to the caller: a reconnect replays after it.
    delivered_seq: i64 = 0,

    fn session(subscription: *const Subscription) []const u8 {
        return subscription.session_buffer[0..subscription.session_len];
    }
};

/// The members that tell a reply from a message; the rest of the line is skipped.
const Head = struct {
    id: ?wire.Value = null,
    method: ?[]const u8 = null,
};

const ErrorObject = struct {
    code: i64 = 0,
    message: []const u8 = "",
    data: ?struct {
        kind: []const u8 = "",
        capability: []const u8 = "",
    } = null,
};

const Reply = struct {
    id: i64,
    result: ?wire.Value = null,
    @"error": ?ErrorObject = null,
};

fn integer_id(head: Head) ?i64 {
    const value = head.id orelse return null;
    return if (value == .integer) value.integer else null;
}

const Notification = struct {
    id: ?wire.Value = null,
    method: []const u8,
    params: wire.Value = .null,
};

/// The methods of `capabilities.methods` this client knows; `initialize` always. An empty
/// list serves the legacy methods only. Experimental account views require explicit opt-in.
fn served_of(names: []const []const u8) std.EnumSet(wire.Method) {
    if (names.len == 0) {
        var legacy: std.EnumSet(wire.Method) = .full;
        legacy.remove(usage.METHOD);
        legacy.remove(.@"queue/update");
        legacy.remove(.@"x-ymir/session/trash");
        legacy.remove(.@"x-ymir/session/untrash");
        legacy.remove(.@"x-ymir/session/reload");
        legacy.remove(.@"x-ymir/usage.summary");
        legacy.remove(.@"x-ymir/usage.price_override");
        legacy.remove(.@"x-ymir/usage.price_refresh");
        return legacy;
    }
    var served: std.EnumSet(wire.Method) = .initOne(.initialize);
    for (names) |name| {
        if (std.meta.stringToEnum(wire.Method, name)) |method| served.insert(method);
    }
    return served;
}

const DECODE: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
const ENCODE: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    config: Config,
    /// The open link and its tasks; one owner: `adopt` makes it, `close_link` ends it.
    link: ?*Link = null,
    /// Why the link closed, when a read or a write failed.
    link_error: ?anyerror = null,
    socket_path_buffer: [SOCKET_PATH_BYTES_MAX]u8 = undefined,
    socket_path_len: u8 = 0,
    next_id: i64 = 1,
    /// The last line taken from the link, valid until the next take.
    line: std.ArrayList(u8) = .empty,
    /// The request line being written.
    out: std.Io.Writer.Allocating,
    /// Head decodes; reset per line.
    scratch: std.heap.ArenaAllocator,
    pending_bytes: std.ArrayList(u8) = .empty,
    /// The end of each waiting line in `pending_bytes`.
    pending_ends: std.ArrayList(u32) = .empty,
    pending_head: u32 = 0,
    subscriptions: [SUBSCRIPTIONS_MAX]Subscription = undefined,
    subscription_count: u32 = 0,
    /// Only the latest Git request can complete. Both socket readers route its line here.
    diff_id: ?i64 = null,
    diff_deadline: Io.Timeout = .none,
    diff_line: std.ArrayList(u8) = .empty,
    catalog_id: ?i64 = null,
    catalog_deadline: Io.Timeout = .none,
    catalog_line: std.ArrayList(u8) = .empty,
    async_slots: [ASYNC_SLOTS_MAX]AsyncSlot = @splat(.{}),
    snapshot_hydrated_buf: [SESSION_ID_BYTES_MAX]u8 = undefined,
    snapshot_hydrated_len: u8 = 0,
    provider_usage: usage.Request = .{},
    last_error: RemoteError = .{},
    /// Before the handshake assume legacy support. Experimental methods require opt-in.
    served: std.EnumSet(wire.Method) = served_of(&.{}),
    /// `capabilities.queue_cancel_images` of the host.
    cancel_returns_images: bool = false,
    /// One deadline for every wait from now on; null: each wait gets `config.timeout_ms`.
    deadline: ?Io.Timeout = null,

    pub fn init(gpa: Allocator, io: Io, config: Config) error{OutOfMemory}!Client {
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .out = .init(gpa),
            .scratch = .init(gpa),
        };
    }

    pub fn deinit(client: *Client) void {
        client.close_link();
        client.line.deinit(client.gpa);
        client.out.deinit();
        client.diff_line.deinit(client.gpa);
        client.catalog_line.deinit(client.gpa);
        for (&client.async_slots) |*slot| slot.line.deinit(client.gpa);
        client.scratch.deinit();
        client.pending_bytes.deinit(client.gpa);
        client.pending_ends.deinit(client.gpa);
        client.* = undefined;
    }

    /// Connects to the host socket at `socket_path`; `handshake` follows.
    pub fn connect(client: *Client, path: []const u8) ConnectError!void {
        if (path.len > SOCKET_PATH_BYTES_MAX) return error.SocketPathTooLong;
        if (builtin.os.tag == .windows) {
            var name_buffer: [host_pipe.NAME_BYTES_MAX]u8 = undefined;
            const name = try host_pipe.name_for(client.io, &name_buffer, path);
            client.close_link();
            const pipe = try host_pipe.connect(name);
            errdefer pipe.close(client.io);
            try client.adopt(.{ .pipe = pipe });
        } else {
            const address = std.Io.net.UnixAddress.init(path) catch |err| switch (err) {
                error.NameTooLong => return error.SocketPathTooLong,
            };
            client.close_link();
            const stream = try address.connect(client.io);
            errdefer stream.close(client.io);
            try client.adopt(.{ .socket = stream });
        }
        @memcpy(client.socket_path_buffer[0..path.len], path);
        client.socket_path_len = @intCast(path.len);
    }

    /// Starts the link on a connected `transport`; `connect` calls it, and a caller that
    /// connects in its own way (a loopback host) too. On an error the caller keeps
    /// `transport`.
    pub fn adopt(client: *Client, transport: Link.Transport) Link.OpenError!void {
        client.close_link();
        client.link = try Link.open(client.gpa, client.io, transport);
        client.link_error = null;
        client.pending_bytes.clearRetainingCapacity();
        client.pending_ends.clearRetainingCapacity();
        client.pending_head = 0;
    }
    /// Attaches `client` to separate read and write pipes (such as a child runner's stdout and
    /// stdin). On an error the caller keeps both handles; on success `close` / `close_link`
    /// closes them.
    pub fn open_stdio(
        client: *Client,
        read_file: Io.File,
        write_file: Io.File,
    ) Link.OpenError!void {
        client.socket_path_len = 0;
        try client.adopt(.{ .stdio = .{ .read_file = read_file, .write_file = write_file } });
    }
    /// Takes ownership of an already-opened `link` (e.g. a `.stdio` link). Any previous link
    /// is closed first.
    pub fn attach_link(client: *Client, link: *Link) void {
        client.close_link();
        client.socket_path_len = 0;
        client.link = link;
        client.link_error = null;
        client.pending_bytes.clearRetainingCapacity();
        client.pending_ends.clearRetainingCapacity();
        client.pending_head = 0;
    }

    pub fn socket_path(client: *const Client) []const u8 {
        return client.socket_path_buffer[0..client.socket_path_len];
    }

    /// The socket of the link, for its peer's process id; null when not connected or on a
    /// pipe.
    pub fn socket_handle(client: *const Client) ?std.Io.net.Socket.Handle {
        const link = client.link orelse return null;
        const stream = link.socket() orelse return null;
        return stream.socket.handle;
    }

    /// Windows: the host's named pipe, for its server's process id; null when not connected.
    pub fn pipe_file(client: *const Client) ?Io.File {
        const link = client.link orelse return null;
        return link.pipe();
    }

    /// The handle as 32 bits for a wait on more than one handle (a renderer's wait): ready
    /// while lines wait for `poll_message` or the link has ended (`Wake.wait_ready`); null
    /// when not connected. A 64-bit Windows kernel handle keeps its value in the low 32
    /// bits, so that 32-bit and 64-bit processes can share it ("Interprocess Communication
    /// Between 32-bit and 64-bit Applications", Microsoft Learn).
    pub fn wait_handle(client: *const Client) ?u32 {
        const link = client.link orelse return null;
        return link.wait_handle();
    }

    /// Ends the link; the subscriptions stay for `reconnect`.
    pub fn close_link(client: *Client) void {
        client.cancel_diff();
        client.cancel_catalog();
        client.cancel_all_async();
        client.set_snapshot_hydrated(null);
        client.provider_usage = .{};
        const link = client.link orelse return;
        link.close();
        client.link = null;
    }
    /// Alias of `close_link` for closing the active transport link.
    pub fn close(client: *Client) void {
        client.close_link();
    }

    /// `initialize`, then `initialized`.
    pub fn handshake(client: *Client, arena: Allocator) Error!wire.InitializeResult {
        const result = try client.call(arena, .initialize, .{
            .client_info = .{ .name = client.config.name, .version = client.config.version },
            .capabilities = .{ .requests = &.{ "approval", "dialog" } },
        });
        try client.send_line("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}\n");
        client.served = served_of(result.capabilities.methods);
        client.cancel_returns_images = result.capabilities.queue_cancel_images;
        return result;
    }

    /// Send one account view request. The regular readers collect its result without waiting.
    pub fn begin_provider_usage(client: *Client, session: []const u8) Error!void {
        assert(client.serves(usage.METHOD));
        assert(session.len > 0 and session.len <= SESSION_ID_BYTES_MAX);
        const id = client.next_id;
        client.next_id += 1;
        const params: wire.Params(usage.METHOD) = .{ .session = session };
        try client.send_request(@tagName(usage.METHOD), id, params);
        client.provider_usage.begin(id);
    }

    /// The host lists `method` in its capabilities.
    pub fn serves(client: *const Client, method: wire.Method) bool {
        return client.served.contains(method);
    }

    /// After a link loss: connects again to the same socket, initializes, and subscribes each
    /// session again after the last seq given to the caller, with no snapshot. The lines that
    /// waited are dropped: the replay sends their durable events again.
    pub fn reconnect(client: *Client, arena: Allocator) (Error || ConnectError)!wire.InitializeResult {
        var path_buffer: [SOCKET_PATH_BYTES_MAX]u8 = undefined;
        const path = path_buffer[0..client.socket_path_len];
        @memcpy(path, client.socket_path());
        try client.connect(path);
        const result = try client.handshake(arena);
        try client.replay(arena);
        return result;
    }

    /// Restore subscriptions only after the caller has accepted the new host.
    pub fn replay(client: *Client, arena: Allocator) Error!void {
        for (client.subscriptions[0..client.subscription_count]) |*subscription| {
            _ = try client.call(arena, .@"session/subscribe", .{
                .session = subscription.session(),
                .after_seq = subscription.delivered_seq,
                .snapshot = .none,
            });
        }
    }

    /// `session/subscribe`. The client keeps the session and its seq for `reconnect`.
    pub fn subscribe(client: *Client, arena: Allocator, params: wire.SubscribeParams) Error!wire.SubscribeResult {
        if (params.session.len > SESSION_ID_BYTES_MAX) return error.SessionIdTooLong;
        const known = client.find_subscription(params.session);
        if (known == null and client.subscription_count == SUBSCRIPTIONS_MAX)
            return error.TooManySubscriptions;
        const result = try client.call(arena, .@"session/subscribe", params);
        const snapshot_seq = if (result.snapshot) |snapshot| snapshot.snapshot_seq else null;
        const seq = snapshot_seq orelse params.after_seq orelse result.last_seq;
        client.keep_subscription(params.session, seq);
        return result;
    }

    /// The session joins the reconnect list with `seq` as its last delivered event.
    fn keep_subscription(client: *Client, session: []const u8, seq: i64) void {
        const subscription = client.find_subscription(session) orelse add: {
            // `subscribe` and `begin_subscribe` checked the length and the free entry.
            assert(client.subscription_count < SUBSCRIPTIONS_MAX);
            const added = &client.subscriptions[client.subscription_count];
            added.* = .{ .session_len = @intCast(session.len) };
            @memcpy(added.session_buffer[0..session.len], session);
            client.subscription_count += 1;
            break :add added;
        };
        subscription.delivered_seq = seq;
    }

    /// The seqs of a `session/subscribe` reply, read when the reply comes so that the events
    /// after it pass the delivered-seq filter.
    const SubscribeSeqs = struct {
        result: ?struct {
            last_seq: i64 = 0,
            snapshot: ?struct { snapshot_seq: i64 } = null,
        } = null,
    };

    fn receive_subscribe(client: *Client, slot: *const AsyncSlot, line: []const u8) Error!void {
        _ = client.scratch.reset(.retain_capacity);
        const scratch = client.scratch.allocator();
        const reply = std.json.parseFromSliceLeaky(SubscribeSeqs, scratch, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadMessage,
        };
        // An error reply keeps no session; `take_async` gives the error.
        const result = reply.result orelse return;
        const after_seq: ?i64 = if (slot.aux_u8 == 1) slot.aux_i64 else null;
        const snapshot_seq = if (result.snapshot) |snapshot| snapshot.snapshot_seq else null;
        client.keep_subscription(slot.tag(), snapshot_seq orelse after_seq orelse result.last_seq);
    }

    /// `session/subscribe` as an async request: `take_async` gives its result.
    pub fn begin_subscribe(client: *Client, params: wire.SubscribeParams) Error!i64 {
        return client.begin_subscribe_kind(.session_subscribe, params);
    }

    /// Silent background `session/subscribe` delta sync for a warm-restored session.
    pub fn begin_warm_subscribe(client: *Client, params: wire.SubscribeParams) Error!i64 {
        return client.begin_subscribe_kind(.warm_delta_sync, params);
    }

    fn begin_subscribe_kind(
        client: *Client,
        kind: AsyncKind,
        params: wire.SubscribeParams,
    ) Error!i64 {
        if (params.session.len > SESSION_ID_BYTES_MAX) return error.SessionIdTooLong;
        const known = client.find_subscription(params.session);
        if (known == null and client.subscription_count == SUBSCRIPTIONS_MAX)
            return error.TooManySubscriptions;
        return client.begin_async(kind, .@"session/subscribe", params, .{
            .tag = params.session,
            .aux_i64 = params.after_seq orelse 0,
            .aux_u8 = @intFromBool(params.after_seq != null),
        });
    }
    /// Sends `session/unsubscribe` and does not wait for its reply; the session leaves the
    /// reconnect list. Returns the request id: `wait_reply` takes the reply, or a reader
    /// drops it as a stale reply.
    pub fn unsubscribe(client: *Client, session: []const u8) Error!i64 {
        const id = try client.start_request(.@"session/unsubscribe", .{ .session = session });
        const subscription = client.find_subscription(session) orelse return id;
        const index = subscription - &client.subscriptions[0];
        client.subscription_count -= 1;
        client.subscriptions[index] = client.subscriptions[client.subscription_count];
        return id;
    }

    /// The seq of the last durable event of `session` given to the caller.
    pub fn delivered_seq(client: *Client, session: []const u8) ?i64 {
        const subscription = client.find_subscription(session) orelse return null;
        return subscription.delivered_seq;
    }

    /// Sends a request and waits for its reply. The lines that come before the reply wait for
    /// `next_message`. An error reply is `error.Remote`, with `last_error` set.
    pub fn call(
        client: *Client,
        arena: Allocator,
        comptime method: wire.Method,
        params: wire.Params(method),
    ) Error!wire.Result(method) {
        const id = try client.start_request(method, params);
        return client.wait_reply(arena, method, id);
    }

    /// Waits for the reply to the request `id`; it keeps the events and the replies of other
    /// requests that come first.
    pub fn wait_reply(
        client: *Client,
        arena: Allocator,
        comptime method: wire.Method,
        id: i64,
    ) Error!wire.Result(method) {
        const deadline = client.deadline_from_now();
        var stale: u32 = 0;
        while (stale <= STALE_REPLIES_MAX) {
            const line = try client.read_line(deadline);
            const head = client.decode_head(line) catch return error.BadMessage;
            if (head.method != null) {
                try client.push_pending(line);
                continue;
            }
            const reply_id = integer_id(head);
            if (client.provider_usage.receive(reply_id, client.scratch.allocator(), line)) {
                continue;
            }
            if (try client.receive_catalog(reply_id, line)) continue;
            if (try client.receive_diff(reply_id, line)) continue;
            if (try client.receive_async(reply_id, line)) continue;
            if (reply_id != id) {
                stale += 1;
                continue;
            }
            return client.decode_reply(arena, method, line);
        }
        return error.Backlog;
    }

    /// Token and cost totals, daily points, breakdown rows and provider limits.
    pub fn usage_summary(
        client: *Client,
        arena: Allocator,
        params: wire.XUsageSummaryParams,
    ) Error!wire.XUsageSummaryResult {
        return client.call(arena, .@"x-ymir/usage.summary", params);
    }

    /// Lists, sets or deletes a manual model price.
    pub fn usage_price_override(
        client: *Client,
        arena: Allocator,
        params: wire.XUsagePriceOverrideParams,
    ) Error!wire.XUsagePriceOverrideResult {
        return client.call(arena, .@"x-ymir/usage.price_override", params);
    }

    /// Fetches the model price lists again.
    pub fn usage_price_refresh(
        client: *Client,
        arena: Allocator,
        params: wire.XUsagePriceRefreshParams,
    ) Error!wire.XUsagePriceRefreshResult {
        return client.call(arena, .@"x-ymir/usage.price_refresh", params);
    }

    /// The next event or server request: a line that waited, else the next line read. A
    /// durable event at or under the session's delivered seq (sent twice across a reconnect)
    /// is skipped. Waits at most `config.timeout_ms`.
    pub fn next_message(client: *Client, arena: Allocator) Error!Message {
        const deadline = client.deadline_from_now();
        for (0..STALE_REPLIES_MAX + 1) |_| {
            const line = if (client.pop_pending()) |waiting| waiting else try client.read_line(deadline);
            if (try client.take_message(arena, line)) |message| return message;
        }
        return error.Backlog;
    }

    /// Only events and requests queued before the last synchronous reply. No socket read.
    pub fn queued_message(client: *Client, arena: Allocator) Error!?Message {
        for (0..PENDING_LINES_MAX) |_| {
            const line = client.pop_pending() orelse return null;
            if (try client.take_message(arena, line)) |message| return message;
        }
        return null;
    }

    /// The next event or server request when one is ready, else null: it never waits. It
    /// takes only whole lines that the link's reader queued. A frame loop calls it after its
    /// wait on `wait_handle`, and again until null.
    pub fn poll_message(client: *Client, arena: Allocator) Error!?Message {
        for (0..STALE_REPLIES_MAX + 1) |_| {
            const line = client.pop_pending() orelse (try client.ready_line()) orelse return null;
            if (try client.take_message(arena, line)) |message| return message;
        }
        return error.Backlog;
    }

    /// The message of `line`, or null for a line a reader skips: a reply (no method), or a
    /// durable event at or under its session's delivered seq (sent twice across a reconnect).
    fn take_message(client: *Client, arena: Allocator, line: []const u8) Error!?Message {
        if (client.provider_usage.id != null or client.diff_id != null or
            client.catalog_id != null or client.async_active_count() > 0)
        {
            const head = client.decode_head(line) catch return error.BadMessage;
            if (head.method == null) {
                if (try client.receive_catalog(integer_id(head), line)) return null;
                if (try client.receive_diff(integer_id(head), line)) return null;
                if (try client.receive_async(integer_id(head), line)) return null;
                const scratch = client.scratch.allocator();
                if (client.provider_usage.receive(integer_id(head), scratch, line)) return null;
            }
        }
        const message = (try decode_message(arena, line)) orelse return null;
        switch (message) {
            .event => |event| if (event.seq) |seq| {
                if (client.find_subscription(event.session)) |subscription| {
                    if (seq <= subscription.delivered_seq) return null;
                    subscription.delivered_seq = seq;
                }
            },
            .request, .host_closing, .unknown => {},
        }
        return message;
    }

    fn start_request(
        client: *Client,
        comptime method: wire.Method,
        params: wire.Params(method),
    ) Error!i64 {
        // The host would answer method_not_found: the same error, with no round trip.
        if (!client.served.contains(method)) {
            client.set_last_error(method, .{
                .code = METHOD_NOT_FOUND_CODE,
                .message = NOT_SERVED_MESSAGE,
                .data = .{ .kind = @tagName(wire.ErrorKind.method_not_found) },
            });
            return error.Remote;
        }
        const id = client.next_id;
        client.next_id += 1;
        try client.send_request(@tagName(method), id, params);
        return id;
    }

    fn decode_reply(
        client: *Client,
        arena: Allocator,
        comptime method: wire.Method,
        line: []const u8,
    ) Error!wire.Result(method) {
        const reply = std.json.parseFromSliceLeaky(Reply, arena, line, DECODE) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadMessage,
        };
        if (reply.@"error") |failure| {
            client.set_last_error(method, failure);
            return error.Remote;
        }
        const result = reply.result orelse return error.BadMessage;
        return std.json.parseFromValueLeaky(wire.Result(method), arena, result, DECODE) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => error.BadMessage,
        };
    }

    /// Start the model connection without making the frame thread wait for it.
    pub fn begin_catalog(client: *Client, session: []const u8) Error!void {
        return client.begin_catalog_params(.{ .session = session });
    }

    /// Start any `model/list` request asynchronously with the client's full reply timeout.
    pub fn begin_catalog_params(client: *Client, params: wire.ModelListParams) Error!void {
        client.cancel_catalog();
        client.catalog_id = try client.start_request(.@"model/list", params);
        client.catalog_deadline = client.async_deadline_from_now();
    }

    pub fn cancel_catalog(client: *Client) void {
        client.catalog_id = null;
        client.catalog_line.clearRetainingCapacity();
    }

    fn receive_catalog(client: *Client, id: ?i64, line: []const u8) Error!bool {
        if (id == null or id != client.catalog_id) return false;
        if (client.catalog_line.items.len == 0)
            try client.catalog_line.appendSlice(client.gpa, line);
        return true;
    }

    pub fn catalog_wait_ms(client: *const Client) ?u32 {
        if (client.catalog_id == null) return null;
        if (client.catalog_line.items.len != 0) return 0;
        const left = client.catalog_deadline.toDurationFromNow(client.io) orelse return null;
        return std.math.lossyCast(u32, left.raw.toMilliseconds());
    }

    pub fn take_catalog(client: *Client, arena: Allocator) Error!wire.ModelListResult {
        assert(client.catalog_wait_ms() == 0);
        defer client.cancel_catalog();
        if (client.catalog_line.items.len == 0) return error.Timeout;
        return client.decode_reply(arena, .@"model/list", client.catalog_line.items);
    }

    /// Wait for the in-flight `begin_catalog*` reply using its own deadline.
    pub fn wait_catalog(client: *Client, arena: Allocator) Error!wire.ModelListResult {
        const id = client.catalog_id orelse return error.NotConnected;
        const deadline = client.catalog_deadline;
        defer client.cancel_catalog();
        if (client.catalog_line.items.len != 0) {
            return client.decode_reply(arena, .@"model/list", client.catalog_line.items);
        }
        var stale: u32 = 0;
        while (stale <= STALE_REPLIES_MAX) {
            const line = try client.read_line(deadline);
            const head = client.decode_head(line) catch return error.BadMessage;
            if (head.method != null) {
                try client.push_pending(line);
                continue;
            }
            const reply_id = integer_id(head);
            if (client.provider_usage.receive(reply_id, client.scratch.allocator(), line)) {
                continue;
            }
            if (try client.receive_diff(reply_id, line)) continue;
            if (try client.receive_async(reply_id, line)) continue;
            if (reply_id != id) {
                stale += 1;
                continue;
            }
            return client.decode_reply(arena, .@"model/list", line);
        }
        return error.Backlog;
    }

    pub fn begin_diff(client: *Client, params: wire.Params(.@"vcs/diff")) Error!i64 {
        client.cancel_diff();
        const id = try client.start_request(.@"vcs/diff", params);
        client.diff_id = id;
        client.diff_deadline = client.async_deadline_from_now();
        return id;
    }

    pub fn cancel_diff(client: *Client) void {
        client.diff_id = null;
        client.diff_line.clearRetainingCapacity();
        client.cancel_async(.vcs_diff);
    }

    fn receive_diff(client: *Client, id: ?i64, line: []const u8) Error!bool {
        if (id == null or id != client.diff_id) return false;
        if (client.diff_line.items.len == 0) try client.diff_line.appendSlice(client.gpa, line);
        return true;
    }

    /// Wake even if the host never writes the reply.
    pub fn diff_wait_ms(client: *const Client) ?u32 {
        var soonest: ?u32 = null;
        if (client.diff_id != null) {
            if (client.diff_line.items.len != 0) return 0;
            if (client.diff_deadline.toDurationFromNow(client.io)) |left| {
                soonest = std.math.lossyCast(u32, left.raw.toMilliseconds());
            }
        }
        for (&client.async_slots) |*slot| {
            if (!slot.active or slot.kind != .vcs_diff) continue;
            if (slot.received) return 0;
            const left = slot.deadline.toDurationFromNow(client.io) orelse continue;
            const ms = std.math.lossyCast(u32, left.raw.toMilliseconds());
            soonest = if (soonest) |best| @min(best, ms) else ms;
        }
        return soonest;
    }
    pub fn take_diff(client: *Client, arena: Allocator) Error!?wire.Result(.@"vcs/diff") {
        assert(client.diff_id != null);
        const line = client.diff_line.items;
        if (line.len == 0 and client.diff_wait_ms() != 0) return null;
        defer client.cancel_diff();
        if (line.len == 0) return error.Timeout;
        return try client.decode_reply(arena, .@"vcs/diff", line);
    }

    /// Remembers whether the latest `session/subscribe` snapshot already hydrated `session`.
    pub fn set_snapshot_hydrated(client: *Client, session: ?[]const u8) void {
        const id = session orelse {
            client.snapshot_hydrated_len = 0;
            return;
        };
        const len = @min(id.len, client.snapshot_hydrated_buf.len);
        @memcpy(client.snapshot_hydrated_buf[0..len], id[0..len]);
        client.snapshot_hydrated_len = @intCast(len);
    }

    pub fn is_snapshot_hydrated(client: *const Client, session: []const u8) bool {
        return client.snapshot_hydrated_len > 0 and
            std.mem.eql(u8, client.snapshot_hydrated_buf[0..client.snapshot_hydrated_len], session);
    }

    /// Starts a non-blocking RPC tracked in `client.async_slots`. Replies are routed by id during
    /// `poll_message`, `next_message`, `call`, `wait_catalog`, and `poll_async_ready`.
    pub fn begin_async(
        client: *Client,
        kind: AsyncKind,
        comptime method: wire.Method,
        params: wire.Params(method),
        meta: AsyncMeta,
    ) Error!i64 {
        const slot = for (&client.async_slots) |*entry| {
            if (!entry.active) break entry;
        } else return error.Backlog;
        const id = try client.start_request(method, params);
        slot.reset();
        slot.active = true;
        slot.kind = kind;
        slot.method = method;
        slot.id = id;
        slot.deadline = client.async_deadline_from_now();
        const tag_len = @min(meta.tag.len, slot.tag_buf.len);
        @memcpy(slot.tag_buf[0..tag_len], meta.tag[0..tag_len]);
        slot.tag_len = @intCast(tag_len);
        const aux_len = @min(meta.aux.len, slot.aux_buf.len);
        @memcpy(slot.aux_buf[0..aux_len], meta.aux[0..aux_len]);
        slot.aux_len = @intCast(aux_len);
        slot.aux_i64 = meta.aux_i64;
        slot.aux_u8 = meta.aux_u8;
        return id;
    }

    pub fn cancel_async_id(client: *Client, id: i64) void {
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.id == id) {
                slot.reset();
                return;
            }
        }
    }

    /// Gives a request without a reply one more `config.timeout_ms`: its late reply still
    /// counts. `client.deadline` can be in the past here, and then the slot would never wait.
    pub fn extend_async(client: *Client, id: i64) void {
        const timeout: Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(if (client.config.timeout_ms == 0)
                EXTENSION_MS_DEFAULT
            else
                client.config.timeout_ms),
            .clock = .awake,
        } };
        for (&client.async_slots) |*slot| {
            if (!slot.active or slot.id != id) continue;
            slot.deadline = timeout.toDeadline(client.io);
            slot.extensions +|= 1;
        }
    }

    /// True while a request is past its first deadline and has no reply.
    pub fn has_late_async(client: *const Client) bool {
        for (&client.async_slots) |*slot| {
            if (slot.active and !slot.received and slot.extensions > 0) return true;
        }
        return false;
    }

    pub fn cancel_async_tag(client: *Client, kind: AsyncKind, tag: []const u8) void {
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.kind == kind and std.mem.eql(u8, slot.tag(), tag))
                slot.reset();
        }
    }

    pub fn cancel_async(client: *Client, kind: AsyncKind) void {
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.kind == kind) slot.reset();
        }
    }

    pub fn cancel_all_async(client: *Client) void {
        for (&client.async_slots) |*slot| slot.reset();
    }

    pub fn has_async(client: *const Client, kind: AsyncKind) bool {
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.kind == kind) return true;
        }
        return false;
    }

    pub fn has_async_tag(client: *const Client, kind: AsyncKind, tag: []const u8) bool {
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.kind == kind and std.mem.eql(u8, slot.tag(), tag)) return true;
        }
        return false;
    }

    pub fn has_async_tag_u8(
        client: *const Client,
        kind: AsyncKind,
        tag: []const u8,
        aux_u8: u8,
    ) bool {
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.kind == kind and slot.aux_u8 == aux_u8 and
                std.mem.eql(u8, slot.tag(), tag))
            {
                return true;
            }
        }
        return false;
    }

    pub fn has_async_id(client: *const Client, kind: AsyncKind, id: i64) bool {
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.kind == kind and slot.id == id) return true;
        }
        return false;
    }

    fn async_active_count(client: *const Client) u32 {
        var count: u32 = 0;
        for (&client.async_slots) |*slot| {
            if (slot.active) count += 1;
        }
        return count;
    }

    fn receive_async(client: *Client, id: ?i64, line: []const u8) Error!bool {
        const reply_id = id orelse return false;
        for (&client.async_slots) |*slot| {
            if (slot.active and slot.id == reply_id) {
                if (!slot.received) {
                    try slot.line.appendSlice(client.gpa, line);
                    slot.received = true;
                    switch (slot.kind) {
                        .session_subscribe, .warm_delta_sync => {
                            try client.receive_subscribe(slot, line);
                        },
                        else => {},
                    }
                }
                return true;
            }
        }
        return false;
    }

    fn slot_timed_out(client: *const Client, slot: *const AsyncSlot) bool {
        if (slot.received) return false;
        const left = slot.deadline.toDurationFromNow(client.io) orelse return false;
        return left.raw.toMilliseconds() <= 0;
    }

    /// Wake delay for the nearest async reply or deadline; 0 when any completed slot is ready.
    pub fn async_wait_ms(client: *const Client) ?u32 {
        var soonest: ?u32 = null;
        for (&client.async_slots) |*slot| {
            if (!slot.active) continue;
            if (slot.received) return 0;
            const left = slot.deadline.toDurationFromNow(client.io) orelse continue;
            const ms = std.math.lossyCast(u32, left.raw.toMilliseconds());
            soonest = if (soonest) |best| @min(best, ms) else ms;
        }
        return soonest;
    }

    fn async_awaiting_count(client: *const Client) u32 {
        var count: u32 = 0;
        for (&client.async_slots) |*slot| {
            if (slot.active and !slot.received) count += 1;
        }
        return count;
    }

    /// Takes the lines that came without waiting, routing replies into async slots and
    /// queuing any interleaved events/requests into `pending_bytes` for `poll_message`.
    pub fn poll_async_ready(client: *Client) Error!void {
        for (0..STALE_REPLIES_MAX + 1) |_| {
            if (client.async_awaiting_count() == 0) return;
            const line = (try client.ready_line()) orelse return;
            const head = client.decode_head(line) catch return error.BadMessage;
            if (head.method != null) {
                try client.push_pending(line);
                continue;
            }
            const reply_id = integer_id(head);
            if (try client.receive_catalog(reply_id, line)) continue;
            if (try client.receive_diff(reply_id, line)) continue;
            if (try client.receive_async(reply_id, line)) continue;
            if (client.provider_usage.receive(reply_id, client.scratch.allocator(), line)) continue;
        }
    }

    fn view_of(client: *const Client, slot: *const AsyncSlot) AsyncSlotView {
        return .{
            .id = slot.id,
            .kind = slot.kind,
            .method = slot.method,
            .timed_out = client.slot_timed_out(slot),
            .tag = slot.tag(),
            .aux = slot.aux(),
            .aux_i64 = slot.aux_i64,
            .aux_u8 = slot.aux_u8,
            .extensions = slot.extensions,
        };
    }

    /// Returns the first active async slot that has a reply or timed out, without consuming it.
    pub fn peek_async(client: *const Client) ?AsyncSlotView {
        for (&client.async_slots) |*slot| {
            if (!slot.active) continue;
            if (slot.received or client.slot_timed_out(slot)) return client.view_of(slot);
        }
        return null;
    }

    /// Returns the first completed or timed-out async slot matching `kind`, without consuming it.
    pub fn peek_async_kind(client: *const Client, kind: AsyncKind) ?AsyncSlotView {
        for (&client.async_slots) |*slot| {
            if (!slot.active or slot.kind != kind) continue;
            if (slot.received or client.slot_timed_out(slot)) return client.view_of(slot);
        }
        return null;
    }

    /// Consumes and decodes a completed async slot by `id`. Returns `error.Timeout` on expiry.
    pub fn take_async(
        client: *Client,
        arena: Allocator,
        id: i64,
        comptime method: wire.Method,
    ) Error!wire.Result(method) {
        const slot = for (&client.async_slots) |*entry| {
            if (entry.active and entry.id == id) break entry;
        } else return error.NotConnected;
        assert(slot.method == method);
        defer slot.reset();
        if (!slot.received) return error.Timeout;
        return client.decode_reply(arena, method, slot.line.items);
    }

    /// Non-blocking poll for one async request `id`: drains ready socket bytes, then decodes its
    /// reply if received (or returns `error.Timeout` if its deadline passed), else `null`.
    pub fn poll_async(
        client: *Client,
        arena: Allocator,
        comptime method: wire.Method,
        id: i64,
    ) Error!?wire.Result(method) {
        try client.poll_async_ready();
        const slot = for (&client.async_slots) |*entry| {
            if (entry.active and entry.id == id) break entry;
        } else return null;
        if (!slot.received and !client.slot_timed_out(slot)) return null;
        return try client.take_async(arena, id, method);
    }

    fn find_subscription(client: *Client, session: []const u8) ?*Subscription {
        for (client.subscriptions[0..client.subscription_count]) |*subscription| {
            if (std.mem.eql(u8, subscription.session(), session)) return subscription;
        }
        return null;
    }

    fn deadline_from_now(client: *const Client) Io.Timeout {
        if (client.deadline) |deadline| return deadline;
        const timeout: Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(client.config.timeout_ms),
            .clock = .awake,
        } };
        return timeout.toDeadline(client.io);
    }

    /// A background request outlives the short attach deadline and uses `config.timeout_ms`.
    fn async_deadline_from_now(client: *const Client) Io.Timeout {
        if (client.config.timeout_ms == 0) return client.deadline_from_now();
        const timeout: Io.Timeout = .{ .duration = .{
            .raw = .fromMilliseconds(client.config.timeout_ms),
            .clock = .awake,
        } };
        return timeout.toDeadline(client.io);
    }

    fn set_last_error(client: *Client, method: wire.Method, failure: ErrorObject) void {
        const kind_text = if (failure.data) |data| data.kind else "";
        const capability = if (failure.data) |data| data.capability else "";
        const length = @min(failure.message.len, ERROR_MESSAGE_BYTES_MAX);
        client.last_error = .{
            .method = method,
            .kind = std.meta.stringToEnum(wire.ErrorKind, kind_text),
            .missing_git_worktree = std.mem.eql(u8, capability, "git-worktree"),
            .code = failure.code,
            .message_len = @intCast(length),
        };
        @memcpy(client.last_error.message_buffer[0..length], failure.message[0..length]);
    }

    fn send_request(client: *Client, method: []const u8, id: i64, params: anytype) Error!void {
        client.out.clearRetainingCapacity();
        const w = &client.out.writer;
        w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":", .{ id, method }) catch
            return error.OutOfMemory;
        std.json.Stringify.value(params, ENCODE, w) catch return error.OutOfMemory;
        w.writeAll("}\n") catch return error.OutOfMemory;
        const line = client.out.written();
        if (line.len > wire.MESSAGE_BYTES_MAX + 1) return error.LineTooLong;
        try client.send_line(line);
    }

    /// Queues `line` for the link's writer: it never waits on the host.
    fn send_line(client: *Client, line: []const u8) Error!void {
        assert(line.len > 0 and line[line.len - 1] == '\n');
        const link = client.link orelse return error.NotConnected;
        link.send(line) catch |err| switch (err) {
            error.Closed => {
                client.link_error = link.failure orelse error.WriteFailed;
                client.close_link();
                return error.Closed;
            },
            error.Backlog => return error.Backlog,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// The next line without its CR LF, valid until the next read. It waits for the link's
    /// reader until `deadline_at`.
    fn read_line(client: *Client, deadline_at: Io.Timeout) Error![]const u8 {
        const link = client.link orelse return error.NotConnected;
        switch (try link.take(&client.line, deadline_at)) {
            .line => return client.line.items,
            .empty => return error.Timeout,
            .ended => {
                client.link_error = link.failure;
                const failure = link.failure;
                client.close_link();
                if (failure) |err| if (err == error.LineTooLong) return error.LineTooLong;
                return error.Closed;
            },
        }
    }

    /// The next line that came, with no wait; null when none waits.
    fn ready_line(client: *Client) Error!?[]const u8 {
        const now: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
        return client.read_line(now.toDeadline(client.io)) catch |err| switch (err) {
            error.Timeout => return null,
            else => |other| return other,
        };
    }

    fn decode_head(client: *Client, line: []const u8) !Head {
        _ = client.scratch.reset(.retain_capacity);
        return std.json.parseFromSliceLeaky(Head, client.scratch.allocator(), line, .{ .ignore_unknown_fields = true });
    }

    fn push_pending(client: *Client, line: []const u8) Error!void {
        if (client.pending_ends.items.len >= PENDING_LINES_MAX) return error.Backlog;
        if (client.pending_bytes.items.len + line.len > PENDING_BYTES_MAX) return error.Backlog;
        try client.pending_ends.ensureUnusedCapacity(client.gpa, 1);
        try client.pending_bytes.appendSlice(client.gpa, line);
        client.pending_ends.appendAssumeCapacity(@intCast(client.pending_bytes.items.len));
    }

    /// The oldest waiting line, valid until the next push.
    fn pop_pending(client: *Client) ?[]const u8 {
        if (client.pending_head == client.pending_ends.items.len) {
            client.pending_bytes.clearRetainingCapacity();
            client.pending_ends.clearRetainingCapacity();
            client.pending_head = 0;
            return null;
        }
        const head = client.pending_head;
        const start = if (head == 0) 0 else client.pending_ends.items[head - 1];
        client.pending_head += 1;
        return client.pending_bytes.items[start..client.pending_ends.items[head]];
    }
};

/// Decodes a line that is not a reply. Null: a reply (no method), which a wait skips.
pub fn decode_message(arena: Allocator, line: []const u8) error{ OutOfMemory, BadMessage }!?Message {
    const head = std.json.parseFromSliceLeaky(Head, arena, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadMessage,
    };
    if (head.method == null) return null;
    const notification = std.json.parseFromSliceLeaky(Notification, arena, line, DECODE) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadMessage,
    };
    const method = std.meta.stringToEnum(wire.ServerMethod, notification.method) orelse
        return .{ .unknown = notification.method };
    switch (method) {
        .event => {
            const type_value = switch (notification.params) {
                .object => |object| object.get("type") orelse return error.BadMessage,
                else => return error.BadMessage,
            };
            const type_text = switch (type_value) {
                .string => |text| text,
                else => return error.BadMessage,
            };
            if (std.meta.stringToEnum(wire.EventType, type_text) == null) return .{ .unknown = type_text };
            const event = std.json.parseFromValueLeaky(wire.Event, arena, notification.params, DECODE) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadMessage,
            };
            return .{ .event = event };
        },
        .@"request/approval", .@"request/dialog" => {
            const id = notification.id orelse return error.BadMessage;
            const request = std.json.parseFromValueLeaky(wire.Request, arena, notification.params, DECODE) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadMessage,
            };
            return .{ .request = .{ .id = id, .method = method, .request = request } };
        },
        .@"x-ymir/host/closing" => {
            const closing = std.json.parseFromValueLeaky(
                wire.XHostClosingParams,
                arena,
                notification.params,
                DECODE,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadMessage,
            };
            return .{ .host_closing = closing };
        },
    }
}

test "client: decode a reply, an event, an unknown event type and a server request" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(null, try decode_message(arena, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}"));

    const event = (try decode_message(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"seq":12,"session":"s_1","type":"turn.completed","at":"t","data":{"status":"completed"},"x-ymir/new":1}}
    )).?;
    try std.testing.expectEqual(wire.EventType.@"turn.completed", event.event.type);
    try std.testing.expectEqual(@as(?i64, 12), event.event.seq);
    const data = try std.json.parseFromValueLeaky(wire.TurnCompletedData, arena, event.event.data, DECODE);
    try std.testing.expectEqual(wire.TurnStatus.completed, data.status);

    const unknown = (try decode_message(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"x-ymir/later","at":"t","data":{}}}
    )).?;
    try std.testing.expectEqualStrings("x-ymir/later", unknown.unknown);

    const request = (try decode_message(arena,
        \\{"jsonrpc":"2.0","id":"h_7","method":"request/approval","params":{"request":"r1","session":"s_1","kind":"command","reason":"rm","available_decisions":["once","deny"]}}
    )).?;
    try std.testing.expectEqual(wire.ServerMethod.@"request/approval", request.request.method);
    try std.testing.expectEqual(wire.RequestKind.command, request.request.request.kind);
    try std.testing.expectEqual(2, request.request.request.available_decisions.len);

    try std.testing.expectError(error.BadMessage, decode_message(arena, "not json"));
    const closing = (try decode_message(arena,
        \\{"jsonrpc":"2.0","method":"x-ymir/host/closing","params":{"close_clients":true}}
    )).?;
    try std.testing.expect(closing.host_closing.close_clients);

    const closing_keep = (try decode_message(arena,
        \\{"jsonrpc":"2.0","method":"x-ymir/host/closing","params":{}}
    )).?;
    try std.testing.expect(!closing_keep.host_closing.close_clients);

    try std.testing.expectError(error.BadMessage, decode_message(arena,
        \\{"jsonrpc":"2.0","method":"event","params":{"session":"s_1","type":"turn.completed","at":"t","data":{},"seq":"x"}}
    ));
}

// no reference test: the Odin client has no length check of its own (sun_path holds the path);
// this guards a std panic in addressUnixToPosix on a path longer than sun_path.
test "client: a socket path longer than sun_path is an error, not a panic" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const path_max = @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len;
    var client: Client = try .init(std.testing.allocator, std.testing.io, .{});
    defer client.deinit();
    var buffer: [path_max + 1]u8 = undefined;
    @memset(&buffer, 'a');
    buffer[0] = '/';
    try std.testing.expectError(error.SocketPathTooLong, client.connect(&buffer));
    // A path that fills sun_path exactly gets to connect: no socket is there.
    try std.testing.expectError(error.FileNotFound, client.connect(buffer[0..path_max]));
}
