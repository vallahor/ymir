//! The network allowlist of sandboxed processes. An entry is `host` or `host:port`: a name or
//! an IP literal (IPv6 in brackets). A leading `*.` matches every subdomain at any depth, not
//! the bare domain. No port: ports 80 and 443; `:*`: every port. No other glob, no ranges.
//!
//! The decision for one connection: a `net` policy rule decides first (deny removes a host,
//! also a default one; allow adds one; ask holds it for the card); with no rule, a host on the
//! list is allowed; a host off the list asks in `ask` mode and is denied in the other modes.

const std = @import("std");
const assert = std.debug.assert;
const NetMode = @import("profile.zig").NetMode;

pub const Port = union(enum) {
    /// 80 and 443.
    web,
    any,
    one: u16,
};

pub const Entry = struct {
    /// Lower case, without brackets or a trailing dot.
    host_buffer: [HOST_MAX]u8 = undefined,
    host_len: u8 = 0,
    subdomains: bool = false,
    port: Port = .web,

    pub fn host(entry: *const Entry) []const u8 {
        assert(entry.host_len <= entry.host_buffer.len);
        return entry.host_buffer[0..entry.host_len];
    }
};

pub const HOST_MAX = 253;

comptime {
    assert(HOST_MAX <= std.math.maxInt(u8));
}
/// The most entries of one effective list (the defaults and every layer's `net_allow`).
pub const ENTRIES_MAX = 512;

/// The hosts that projects need to fetch packages and talk to git hosts. They are in the
/// defaults, so a user sees them in Settings and in the settings read API. Provider APIs are not
/// here (the server calls them, outside the sandbox), nor container registries (the daemon
/// pulls, not the sandboxed shell).
pub const DEFAULT_HOSTS = [_][]const u8{
    // Git hosts.
    "github.com",         "*.github.com",       "*.githubusercontent.com", "github.com:22",
    "gitlab.com",         "gitlab.com:22",      "bitbucket.org",           "bitbucket.org:22",
    "codeberg.org",
    // JavaScript.
          "registry.npmjs.org", "registry.yarnpkg.com",    "nodejs.org",
    "jsr.io",
    // Python.
                "pypi.org",           "files.pythonhosted.org",
    // Rust.
     "crates.io",
    "index.crates.io",    "static.crates.io",   "static.rust-lang.org",
    // Go.
       "proxy.golang.org",
    "sum.golang.org",
    // Ruby.
        "rubygems.org",       "index.rubygems.org",
    // Java and Kotlin.
         "repo.maven.apache.org",
    "repo1.maven.org",    "plugins.gradle.org", "services.gradle.org",
    // .NET.
        "api.nuget.org",
    // PHP.
    "repo.packagist.org", "packagist.org",
    // Others: Dart, Elixir, Zig.
         "pub.dev",                 "repo.hex.pm",
    "ziglang.org",
};

/// Parses one entry; null when it is not one.
pub fn parse_entry(text: []const u8) ?Entry {
    if (text.len == 0 or text.len > HOST_MAX + 8) return null;
    var entry: Entry = .{};
    var host = text;
    var port_text: []const u8 = "";
    if (host[0] == '[') {
        const close = std.mem.findScalar(u8, host, ']') orelse return null;
        const rest = host[close + 1 ..];
        if (rest.len > 0) {
            if (rest[0] != ':' or rest.len == 1) return null;
            port_text = rest[1..];
        }
        host = host[1..close];
        _ = std.Io.net.IpAddress.parseIp6(host, 0) catch return null;
    } else {
        if (std.mem.findScalarLast(u8, host, ':')) |colon| {
            port_text = host[colon + 1 ..];
            host = host[0..colon];
            if (port_text.len == 0) return null;
        }
        if (std.mem.startsWith(u8, host, "*.")) {
            entry.subdomains = true;
            host = host[2..];
        }
        if (host.len > 0 and host[host.len - 1] == '.') host = host[0 .. host.len - 1];
        if (host.len == 0) return null;
        for (host) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_') return null;
        }
    }
    if (host.len == 0 or host.len > HOST_MAX) return null;
    if (port_text.len == 0) {
        entry.port = .web;
    } else if (std.mem.eql(u8, port_text, "*")) {
        entry.port = .any;
    } else {
        const number = std.fmt.parseInt(u16, port_text, 10) catch return null;
        if (number == 0) return null;
        entry.port = .{ .one = number };
    }
    for (host, 0..) |c, i| entry.host_buffer[i] = std.ascii.toLower(c);
    entry.host_len = @intCast(host.len);
    assert(entry.host().len == host.len);
    return entry;
}

/// The host of a request in the form entries keep: lower case, no brackets, no trailing dot.
/// Null when it does not fit.
pub fn normal_host(buffer: *[HOST_MAX]u8, host: []const u8) ?[]const u8 {
    var text = host;
    if (text.len >= 2 and text[0] == '[' and text[text.len - 1] == ']')
        text = text[1 .. text.len - 1];
    if (text.len > 0 and text[text.len - 1] == '.') text = text[0 .. text.len - 1];
    if (text.len == 0 or text.len > HOST_MAX) return null;
    for (text, 0..) |c, i| buffer[i] = std.ascii.toLower(c);
    assert(text.len <= buffer.len);
    return buffer[0..text.len];
}

/// True when the entry allows `host:port`; `host` is in the normal form.
pub fn entry_matches(entry: *const Entry, host: []const u8, port: u16) bool {
    const port_ok = switch (entry.port) {
        .web => port == 80 or port == 443,
        .any => true,
        .one => |one| port == one,
    };
    if (!port_ok) return false;
    const name = entry.host();
    if (!entry.subdomains) return std.mem.eql(u8, host, name);
    // `*.example.com`: `a.example.com` and `a.b.example.com`, not `example.com`.
    if (host.len <= name.len + 1) return false;
    if (!std.mem.endsWith(u8, host, name)) return false;
    return host[host.len - name.len - 1] == '.';
}

/// The effective list: the defaults plus each layer's `net_allow` (the list only grows).
pub const Allowlist = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Error = error{ OutOfMemory, TooManyEntries };

    /// The default list.
    pub fn init_default(gpa: std.mem.Allocator) Error!Allowlist {
        var list: Allowlist = .{};
        errdefer list.deinit(gpa);
        for (DEFAULT_HOSTS) |text| {
            const entry = parse_entry(text) orelse unreachable;
            try list.add(gpa, entry);
        }
        return list;
    }

    pub fn deinit(list: *Allowlist, gpa: std.mem.Allocator) void {
        list.entries.deinit(gpa);
        list.* = undefined;
    }

    pub fn add(list: *Allowlist, gpa: std.mem.Allocator, entry: Entry) Error!void {
        if (list.entries.items.len >= ENTRIES_MAX) return error.TooManyEntries;
        try list.entries.append(gpa, entry);
    }

    /// Adds the entries of one layer's `net_allow` texts; a text that is not an entry is
    /// skipped (the settings write check refuses it before it is stored).
    pub fn add_texts(
        list: *Allowlist,
        gpa: std.mem.Allocator,
        texts: []const []const u8,
    ) Error!void {
        for (texts) |text| {
            const entry = parse_entry(text) orelse continue;
            try list.add(gpa, entry);
        }
    }

    pub fn allows(list: *const Allowlist, host: []const u8, port: u16) bool {
        var buffer: [HOST_MAX]u8 = undefined;
        const normal = normal_host(&buffer, host) orelse return false;
        for (list.entries.items) |*entry| {
            if (entry_matches(entry, normal, port)) return true;
        }
        return false;
    }
};

pub const Decision = enum { allow, ask, deny };

/// Why a connection was decided so: the audit row and the refusal line name it.
pub const Reason = enum {
    /// A `net` policy rule decided.
    rule,
    on_list,
    off_list,
    /// The network is not the allowlist (`off` or `localhost`): the proxy allows nothing.
    closed,
    /// The name resolved to an internal address (see `is_internal`).
    internal,
};

pub const Verdict = struct {
    decision: Decision,
    reason: Reason,
};

/// What the policy's rules say about `net host:port`; null when no rule decided (the policy
/// gives its mode preset's verdict with the layer `mode`: that is no rule here).
pub const RuleDecision = ?Decision;

pub const Inputs = struct {
    mode: @import("profile.zig").NetMode,
    rule: RuleDecision,
    /// The session runs in `ask` mode: a host off the list asks instead of being denied.
    ask_mode: bool,
};

/// Decides one connection that came to the proxy.
pub fn decide(list: *const Allowlist, inputs: Inputs, host: []const u8, port: u16) Verdict {
    switch (inputs.mode) {
        .off, .localhost => return .{ .decision = .deny, .reason = .closed },
        // The open network does not use the proxy; a connection that comes anyway goes on.
        .on => return .{ .decision = inputs.rule orelse .allow, .reason = if (inputs.rule != null)
            .rule
        else
            .on_list },
        .allowlist => {},
    }
    if (inputs.rule) |decision| return .{ .decision = decision, .reason = .rule };
    if (list.allows(host, port)) return .{ .decision = .allow, .reason = .on_list };
    return .{ .decision = if (inputs.ask_mode) .ask else .deny, .reason = .off_list };
}

/// The session's list and network modes. A live settings reload replaces them as one while the
/// proxy and the server's own downloads decide on other threads.
pub const Shared = struct {
    mutex: std.Io.Mutex = .init,
    list: Allowlist = .{},
    /// The `sandbox_net` mode under the level's cap: the server's own downloads.
    mode: NetMode = .allowlist,
    /// The proxy's mode: the allowlist only while the sandbox is on with that network, else a
    /// closed one.
    proxy_mode: NetMode = .allowlist,

    pub const User = enum { proxy, download };

    /// Decides one connection of `user` with the list and the mode in force.
    pub fn verdict(
        shared: *Shared,
        io: std.Io,
        user: User,
        rule: RuleDecision,
        ask_mode: bool,
        host: []const u8,
        port: u16,
    ) Verdict {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        const mode = switch (user) {
            .proxy => shared.proxy_mode,
            .download => shared.mode,
        };
        const inputs: Inputs = .{ .mode = mode, .rule = rule, .ask_mode = ask_mode };
        return decide(&shared.list, inputs, host, port);
    }

    /// Puts `next` and the modes in force from the next decision on. `next` gets the old list,
    /// which the caller frees; a decision in progress ends with the old one.
    pub fn replace(
        shared: *Shared,
        io: std.Io,
        next: *Allowlist,
        mode: NetMode,
        proxy_mode: NetMode,
    ) void {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        std.mem.swap(Allowlist, &shared.list, next);
        shared.mode = mode;
        shared.proxy_mode = proxy_mode;
    }

    /// Refuses each host from the next decision on: a failed reload.
    pub fn close(shared: *Shared, io: std.Io) void {
        shared.mutex.lockUncancelable(io);
        defer shared.mutex.unlock(io);
        shared.mode = .off;
        shared.proxy_mode = .off;
    }
};

/// The line a refused connection gets (the HTTP 403 body and the hint): it names the host and
/// the way to add it.
pub fn write_refusal(
    w: *std.Io.Writer,
    host: []const u8,
    port: u16,
    reason: Reason,
) std.Io.Writer.Error!void {
    switch (reason) {
        .rule => try w.print(
            "ymir sandbox: {s}:{d} is refused by a net policy rule.\n",
            .{ host, port },
        ),
        .closed => try w.print(
            "ymir sandbox: {s}:{d} is refused: the sandbox network is closed (sandbox_net).\n",
            .{ host, port },
        ),
        .internal => try w.print("ymir sandbox: {s}:{d} is refused: the name resolves to an " ++
            "internal address; only an entry that names the address reaches it.\n", .{
            host,
            port,
        }),
        .on_list, .off_list => try w.print(
            "ymir sandbox: {s}:{d} is not on the network allowlist; add it to net_allow in " ++
                "Settings, or add an \"allow net {s}:{d}\" policy rule.\n",
            .{ host, port, host, port },
        ),
    }
}

/// True for an address the proxy refuses to reach by name: loopback, private, link-local,
/// unique local, carrier-grade NAT, unspecified and multicast. A name that resolves to one
/// could reach a metadata service or a local server (DNS rebinding); only an entry that names
/// the address itself reaches it.
pub fn is_internal(address: std.Io.net.IpAddress) bool {
    switch (address) {
        .ip4 => |ip4| return is_internal4(ip4.bytes),
        .ip6 => |ip6| {
            const b = ip6.bytes;
            // IPv4-mapped ::ffff:a.b.c.d.
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) {
                return is_internal4(b[12..16].*);
            }
            if (std.mem.allEqual(u8, b[0..15], 0) and (b[15] == 0 or b[15] == 1)) return true;
            if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return true; // fe80::/10
            if ((b[0] & 0xfe) == 0xfc) return true; // fc00::/7
            if (b[0] == 0xff) return true; // multicast
            return false;
        },
    }
}

fn is_internal4(b: [4]u8) bool {
    if (b[0] == 0 or b[0] == 10 or b[0] == 127) return true;
    if (b[0] == 169 and b[1] == 254) return true;
    if (b[0] == 172 and (b[1] & 0xf0) == 16) return true;
    if (b[0] == 192 and b[1] == 168) return true;
    if (b[0] == 100 and (b[1] & 0xc0) == 64) return true;
    if (b[0] >= 224) return true;
    return false;
}

const testing = std.testing;

test "sandbox net: entries parse and match" {
    const plain = parse_entry("registry.npmjs.org").?;
    try testing.expect(entry_matches(&plain, "registry.npmjs.org", 443));
    try testing.expect(entry_matches(&plain, "registry.npmjs.org", 80));
    try testing.expect(!entry_matches(&plain, "registry.npmjs.org", 22));
    try testing.expect(!entry_matches(&plain, "x.registry.npmjs.org", 443));

    const wild = parse_entry("*.githubusercontent.com").?;
    try testing.expect(entry_matches(&wild, "raw.githubusercontent.com", 443));
    try testing.expect(entry_matches(&wild, "a.b.githubusercontent.com", 443));
    try testing.expect(!entry_matches(&wild, "githubusercontent.com", 443));
    try testing.expect(!entry_matches(&wild, "evilgithubusercontent.com", 443));

    const ssh = parse_entry("github.com:22").?;
    try testing.expect(entry_matches(&ssh, "github.com", 22));
    try testing.expect(!entry_matches(&ssh, "github.com", 443));

    const any = parse_entry("h.example:*").?;
    try testing.expect(entry_matches(&any, "h.example", 8443));

    const upper = parse_entry("Nexus.Corp.Example:8443").?;
    try testing.expectEqualStrings("nexus.corp.example", upper.host());

    const ip6 = parse_entry("[::1]:8080").?;
    try testing.expectEqualStrings("::1", ip6.host());
    try testing.expect(entry_matches(&ip6, "::1", 8080));

    const ip4 = parse_entry("10.0.0.1").?;
    try testing.expect(entry_matches(&ip4, "10.0.0.1", 443));

    for ([_][]const u8{
        "",
        "h:",
        "h:0",
        "h:70000",
        "*.",
        "a b",
        "[::1",
        "[zz]:1",
        "h:x",
        "a/b",
    }) |bad| {
        try testing.expectEqual(@as(?Entry, null), parse_entry(bad));
    }
}

test "sandbox net: the default list" {
    var list: Allowlist = try .init_default(testing.allocator);
    defer list.deinit(testing.allocator);
    try testing.expectEqual(DEFAULT_HOSTS.len, list.entries.items.len);
    try testing.expect(list.allows("github.com", 443));
    try testing.expect(list.allows("github.com", 22));
    try testing.expect(list.allows("objects.githubusercontent.com", 443));
    try testing.expect(list.allows("GitHub.com.", 443));
    try testing.expect(list.allows("[::1]", 443) == false);
    try testing.expect(list.allows("pypi.org", 443));
    try testing.expect(list.allows("ziglang.org", 443));
    try testing.expect(!list.allows("example.com", 443));
    try testing.expect(!list.allows("api.anthropic.com", 443));
    try testing.expect(!list.allows("pypi.org", 22));
    try list.add_texts(testing.allocator, &.{ "example.com", "not an entry" });
    try testing.expect(list.allows("example.com", 443));
}

test "sandbox net: rules first, then the list, then the mode" {
    var list: Allowlist = try .init_default(testing.allocator);
    defer list.deinit(testing.allocator);
    const allowlist: Inputs = .{ .mode = .allowlist, .rule = null, .ask_mode = false };
    try testing.expectEqual(
        Verdict{ .decision = .allow, .reason = .on_list },
        decide(&list, allowlist, "pypi.org", 443),
    );
    try testing.expectEqual(
        Verdict{ .decision = .deny, .reason = .off_list },
        decide(&list, allowlist, "example.com", 443),
    );
    // A deny rule removes a default host; an allow rule adds one; an ask rule asks.
    var with_rule = allowlist;
    with_rule.rule = .deny;
    try testing.expectEqual(
        Verdict{ .decision = .deny, .reason = .rule },
        decide(&list, with_rule, "pypi.org", 443),
    );
    with_rule.rule = .allow;
    try testing.expectEqual(
        Verdict{ .decision = .allow, .reason = .rule },
        decide(&list, with_rule, "example.com", 443),
    );
    with_rule.rule = .ask;
    try testing.expectEqual(
        Verdict{ .decision = .ask, .reason = .rule },
        decide(&list, with_rule, "pypi.org", 443),
    );
    // Ask mode asks for a host off the list.
    var ask_mode = allowlist;
    ask_mode.ask_mode = true;
    try testing.expectEqual(
        Verdict{ .decision = .ask, .reason = .off_list },
        decide(&list, ask_mode, "example.com", 443),
    );
    // A closed network allows nothing, also a listed host.
    try testing.expectEqual(
        Verdict{ .decision = .deny, .reason = .closed },
        decide(&list, .{ .mode = .localhost, .rule = null, .ask_mode = false }, "pypi.org", 443),
    );
    try testing.expectEqual(
        Verdict{ .decision = .deny, .reason = .closed },
        decide(&list, .{ .mode = .off, .rule = .allow, .ask_mode = false }, "pypi.org", 443),
    );

    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write_refusal(&w, "example.com", 443, .off_list);
    try testing.expect(
        std.mem.find(u8, w.buffered(), "example.com:443 is not on the network allowlist") != null,
    );
    try testing.expect(std.mem.find(u8, w.buffered(), "net_allow") != null);
}

test "sandbox net: internal addresses" {
    const net = std.Io.net;
    for ([_][]const u8{
        "127.0.0.1",
        "10.1.2.3",
        "172.16.0.1",
        "172.31.255.255",
        "192.168.1.1",
        "169.254.169.254",
        "0.0.0.0",
        "100.64.0.1",
        "224.0.0.1",
    }) |text| {
        try testing.expect(is_internal(try net.IpAddress.parse(text, 0)));
    }
    for ([_][]const u8{ "::1", "::", "fe80::1", "fd00::1", "::ffff:127.0.0.1", "ff02::1" }) |text| {
        try testing.expect(is_internal(try net.IpAddress.parse(text, 0)));
    }
    for ([_][]const u8{ "93.184.216.34", "172.32.0.1", "100.128.0.1", "2606:4700::1111" }) |text| {
        try testing.expect(!is_internal(try net.IpAddress.parse(text, 0)));
    }
}
