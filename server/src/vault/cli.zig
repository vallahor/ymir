//! `ymir-server vault <subcommand>`: manage the encrypted credentials in `<state>/vault` and
//! their root session or project grants. A secret enters only on stdin; no output carries
//! plaintext secret bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const paths = @import("../platform/paths.zig");
const sqlite = @import("../store/sqlite.zig");
const types = @import("types.zig");
const store = @import("store.zig");
const grants = @import("grants.zig");

/// The vault folder below the state root.
pub const VAULT_FOLDER = "vault";
/// The grant database in the vault folder.
pub const GRANTS_DB_FILE = "grants.db";
/// The longest grant lifetime that `--ttl` accepts: 365 days.
pub const TTL_SECONDS_MAX: u32 = 365 * 24 * 60 * 60;
/// The owner identifier of a global secret.
const GLOBAL_OWNER_ID = "user";
/// The principal prefix of a project grant; a hash of the project folder follows it.
const PROJECT_PRINCIPAL_PREFIX = grants.ROOT_PREFIX ++ "project:";
const STDIN_BUFFER_BYTES = 256;
/// Room for the largest secret, a trailing CR LF and one byte that shows an oversize input.
const SECRET_READ_BYTES = types.SECRET_MAX_BYTES + 3;

pub const USAGE =
    \\usage: ymir-server vault set NAME [--scope global|project] [--project DIR] [--hosts H1,H2]
    \\           [--stdin] [--state DIR] [--json]   (the secret comes from stdin)
    \\       ymir-server vault list [--scope global|project] [--project DIR] [--state DIR] [--json]
    \\       ymir-server vault delete NAME [--scope global|project] [--project DIR] [--state DIR]
    \\       ymir-server vault grant NAME (--session ID | --project DIR) [--hosts H1,H2]
    \\           [--ttl SECONDS] [--state DIR] [--json]
    \\       ymir-server vault revoke NAME (--session ID | --project DIR | --all) [--state DIR]
    \\       ymir-server vault status [--state DIR] [--json]
    \\       ymir-server vault help
    \\example: printf '%s' "$TOKEN" | ymir-server vault set api_token --hosts api.example.com
    \\
;

const VALUE_REFUSED = "--value is refused: a secret in the arguments shows in the process " ++
    "list and in shell history; pipe the secret on stdin, for example " ++
    "printf '%s' \"$TOKEN\" | ymir-server vault set NAME";

pub const Subcommand = enum { set, list, delete, grant, revoke, status, help };

/// Where a secret lives; it selects the `OwnerKind` of the vault record.
pub const Scope = enum {
    global,
    project,

    fn owner_kind(scope: Scope) types.OwnerKind {
        return switch (scope) {
            .global => .global_user,
            .project => .project,
        };
    }
};

/// Flags that take a value.
const Flag = enum {
    @"--state",
    @"--scope",
    @"--project",
    @"--hosts",
    @"--session",
    @"--ttl",
    @"--value",
};

/// Flags without a value.
const Switch = enum {
    @"--json",
    @"--stdin",
    @"--all",
    @"--help",
    @"-h",
};

pub const Options = struct {
    subcommand: Subcommand,
    name: ?[]const u8 = null,
    state: ?[]const u8 = null,
    scope: ?Scope = null,
    project: ?[]const u8 = null,
    hosts: ?[]const u8 = null,
    session: ?[]const u8 = null,
    ttl_seconds: ?u32 = null,
    all: bool = false,
    json: bool = false,
};

/// What `execute` needs from the process: an arena, the state root, the working folder
/// and the stdin stream that carries a secret.
pub const Context = struct {
    /// Owns every allocation of one command; nothing is freed before the arena.
    arena: Allocator,
    io: Io,
    state_root: []const u8,
    cwd: []const u8,
    stdin: *Io.Reader,
};

pub const RunError = Allocator.Error || Writer.Error || paths.Error;
const ExecError = Allocator.Error || Writer.Error;

fn usage_err(err: *Writer, msg: []const u8) Writer.Error!?Options {
    try err.print("vault: {s}\n", .{msg});
    try err.writeAll(USAGE);
    return null;
}

fn takes_name(subcommand: Subcommand) bool {
    return switch (subcommand) {
        .set, .delete, .grant, .revoke => true,
        .list, .status, .help => false,
    };
}

/// Parses the vault arguments. Returns null after a usage message on `err`.
pub fn parse(args: []const []const u8, err: *Writer) Writer.Error!?Options {
    var options: Options = .{ .subcommand = .help };
    var subcommand: ?Subcommand = null;
    var help = false;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.mem.startsWith(u8, arg, "--value")) return usage_err(err, VALUE_REFUSED);
        if (std.meta.stringToEnum(Switch, arg)) |flag| {
            switch (flag) {
                .@"--json" => options.json = true,
                .@"--stdin" => {},
                .@"--all" => options.all = true,
                .@"--help", .@"-h" => help = true,
            }
            continue;
        }
        if (std.meta.stringToEnum(Flag, arg)) |flag| {
            if (at + 1 == args.len) {
                try err.print("vault: {s} requires a value\n", .{arg});
                try err.writeAll(USAGE);
                return null;
            }
            at += 1;
            const value = args[at];
            switch (flag) {
                .@"--value" => unreachable,
                .@"--state" => options.state = value,
                .@"--scope" => options.scope = std.meta.stringToEnum(Scope, value) orelse
                    return usage_err(err, "unknown --scope (use global|project)"),
                .@"--project" => {
                    if (value.len == 0) return usage_err(err, "--project needs a folder");
                    options.project = value;
                },
                .@"--hosts" => options.hosts = value,
                .@"--session" => {
                    if (value.len == 0) return usage_err(err, "--session needs an ID");
                    options.session = value;
                },
                .@"--ttl" => {
                    const ttl = std.fmt.parseInt(u32, value, 10) catch 0;
                    if (ttl == 0 or ttl > TTL_SECONDS_MAX) {
                        return usage_err(err, "invalid --ttl (use 1 to 31536000 seconds)");
                    }
                    options.ttl_seconds = ttl;
                },
            }
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            try err.print("vault: unknown flag {s}\n", .{arg});
            try err.writeAll(USAGE);
            return null;
        }
        if (subcommand == null) {
            subcommand = std.meta.stringToEnum(Subcommand, arg) orelse {
                try err.print("vault: unknown subcommand {s}\n", .{arg});
                try err.writeAll(USAGE);
                return null;
            };
            continue;
        }
        if (options.name == null and takes_name(subcommand.?)) {
            options.name = arg;
            continue;
        }
        return usage_err(err, "unexpected argument");
    }
    if (help) return .{ .subcommand = .help };
    const sub = subcommand orelse return .{ .subcommand = .help };
    options.subcommand = sub;
    return check(options, err);
}

fn check(options: Options, err: *Writer) Writer.Error!?Options {
    const sub = options.subcommand;
    if (takes_name(sub)) {
        const name = options.name orelse return usage_err(err, "missing secret NAME");
        types.validate_credential_id(name) catch
            return usage_err(err, "invalid secret NAME (1 to 64 visible ASCII bytes)");
    }
    if (options.scope == .global and options.project != null) {
        return usage_err(err, "--project does not apply to --scope global");
    }
    if (options.ttl_seconds != null and sub != .grant) {
        return usage_err(err, "--ttl applies to grant only");
    }
    if (options.all and sub != .revoke) return usage_err(err, "--all applies to revoke only");
    switch (sub) {
        .set, .grant => {},
        else => if (options.hosts != null) {
            return usage_err(err, "--hosts applies to set and grant only");
        },
    }
    switch (sub) {
        .grant, .revoke => {
            if (options.scope != null) return usage_err(err, "--scope does not apply here");
            const targets = @as(u8, @intFromBool(options.session != null)) +
                @intFromBool(options.project != null) + @intFromBool(options.all);
            if (targets != 1) {
                return usage_err(err, switch (sub) {
                    .grant => "grant requires one of --session ID or --project DIR",
                    else => "revoke requires one of --session ID, --project DIR or --all",
                });
            }
        },
        .status => if (options.scope != null or options.project != null or
            options.session != null)
        {
            return usage_err(err, "status takes no scope, project or session");
        },
        .set, .list, .delete, .help => if (options.session != null) {
            return usage_err(err, "--session applies to grant and revoke only");
        },
    }
    return options;
}

/// Exit 0 on success, 1 on a vault or storage error, 2 on a usage error.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    out: *Writer,
    err: *Writer,
) RunError!u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const options = (try parse(args, err)) orelse return 2;
    if (options.subcommand == .help) {
        try out.writeAll(USAGE);
        return 0;
    }
    const current = paths.real_path(arena, io, ".") catch {
        try err.writeAll("vault: cannot resolve the current folder\n");
        return 1;
    };
    const folders = try paths.native_folders(arena, init.environ_map);
    const layout = try paths.state_layout(
        arena,
        .native,
        folders,
        paths.state_override(options.state, init.environ_map),
        current,
    );
    // The stdin buffer can hold secret bytes: zero it on exit.
    var stdin_buffer: [STDIN_BUFFER_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, &stdin_buffer);
    var stdin_file = Io.File.stdin().reader(io, &stdin_buffer);
    return execute(.{
        .arena = arena,
        .io = io,
        .state_root = layout.root,
        .cwd = current,
        .stdin = &stdin_file.interface,
    }, options, out, err);
}

/// Runs parsed options against the vault below `ctx.state_root`.
pub fn execute(ctx: Context, options: Options, out: *Writer, err: *Writer) ExecError!u8 {
    if (options.subcommand == .help) {
        try out.writeAll(USAGE);
        return 0;
    }
    const vault_path = try std.fs.path.join(ctx.arena, &.{ ctx.state_root, VAULT_FOLDER });
    Io.Dir.cwd().createDirPath(ctx.io, ctx.state_root) catch {
        try err.print("vault: cannot create the state folder {s}\n", .{ctx.state_root});
        return 1;
    };
    var vault = store.VaultStore.open(ctx.arena, ctx.io, vault_path) catch |e| {
        try err.print("vault: cannot open {s}: {t}\n", .{ vault_path, e });
        return 1;
    };
    defer vault.deinit(ctx.arena);
    if (options.subcommand == .set) return run_set(ctx, &vault, options, out, err);

    const db_path = try std.fs.path.joinZ(ctx.arena, &.{ vault_path, GRANTS_DB_FILE });
    var db = sqlite.Db.open(db_path, .read_write_create_no_follow) catch |e| {
        try err.print("vault: cannot open {s}: {t}\n", .{ db_path, e });
        return 1;
    };
    defer db.close();
    grants.init_schema(db) catch |e| {
        try err.print("vault: cannot prepare {s}: {t}\n", .{ db_path, e });
        return 1;
    };
    const session: Session = .{
        .ctx = ctx,
        .vault = &vault,
        .vault_path = vault_path,
        .db = db,
        .now_ms = now_ms(ctx.io),
        .out = out,
        .err = err,
    };
    return switch (options.subcommand) {
        .set, .help => unreachable,
        .list => session.list(options),
        .delete => session.delete(options),
        .grant => session.grant(options),
        .revoke => session.revoke(options),
        .status => session.status(options),
    };
}

const Owner = struct {
    kind: types.OwnerKind,
    id: []const u8,
};

/// The owner of a secret: global, or the real path of the project folder (default: cwd).
fn resolve_owner(ctx: Context, options: Options, err: *Writer) ExecError!?Owner {
    const scope: Scope = options.scope orelse if (options.project != null) .project else .global;
    return switch (scope) {
        .global => .{ .kind = scope.owner_kind(), .id = GLOBAL_OWNER_ID },
        .project => .{
            .kind = scope.owner_kind(),
            .id = (try resolve_project(ctx, options.project orelse ctx.cwd, err)) orelse
                return null,
        },
    };
}

fn resolve_project(ctx: Context, dir: []const u8, err: *Writer) ExecError!?[]const u8 {
    return paths.real_path(ctx.arena, ctx.io, dir) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try err.print("vault: cannot resolve the project folder {s}\n", .{dir});
            return null;
        },
    };
}

fn run_set(
    ctx: Context,
    vault: *store.VaultStore,
    options: Options,
    out: *Writer,
    err: *Writer,
) ExecError!u8 {
    const name = options.name.?;
    const owner = (try resolve_owner(ctx, options, err)) orelse return 1;
    var hosts_buf: [types.ALLOWED_HOSTS_MAX]types.HostRule = undefined;
    const hosts = (try parse_hosts(options.hosts orelse "", &hosts_buf, err)) orelse return 2;

    var secret_buf: [SECRET_READ_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret_buf);
    const read_len = ctx.stdin.readSliceShort(&secret_buf) catch {
        try err.writeAll("vault: cannot read the secret from stdin\n");
        return 1;
    };
    if (read_len == secret_buf.len) {
        try err.print("vault: the secret is longer than {d} bytes\n", .{types.SECRET_MAX_BYTES});
        return 1;
    }
    const secret = std.mem.trimEnd(u8, secret_buf[0..read_len], "\r\n");
    if (secret.len == 0) {
        try err.writeAll("vault: the secret on stdin is empty; pipe the secret on stdin\n");
        return 1;
    }
    const receipt = vault.put(ctx.arena, .{
        .credential_id = name,
        .purpose = .egress_secret,
        .owner_kind = owner.kind,
        .owner_id = owner.id,
        .secret = secret,
        .allowed_hosts = hosts,
    }) catch |e| {
        switch (e) {
            error.SecretTooShort => try err.print(
                "vault: the secret is shorter than {d} bytes\n",
                .{types.SECRET_MIN_BYTES},
            ),
            error.SecretTooLong => try err.print(
                "vault: the secret is longer than {d} bytes\n",
                .{types.SECRET_MAX_BYTES},
            ),
            error.IdentityMismatch => try err.print(
                "vault: {s} exists with another scope or project; delete it first\n",
                .{name},
            ),
            error.InvalidOwnerId => try err.print(
                "vault: the project path is longer than {d} bytes\n",
                .{types.OWNER_ID_BYTES_MAX},
            ),
            else => try err.print("vault: cannot store {s}: {t}\n", .{ name, e }),
        }
        return 1;
    };
    const host_names = try host_list(ctx.arena, hosts);
    if (options.json) {
        try out.print("{f}\n", .{std.json.fmt(.{
            .name = name,
            .version = receipt.version,
            .scope = scope_label(owner.kind),
            .owner = owner.id,
            .hosts = host_names,
            .strength = receipt.strength,
        }, .{})});
    } else {
        try out.print("stored {s} version={d} scope={s} owner={s} hosts=", .{
            name,
            receipt.version,
            scope_label(owner.kind),
            owner.id,
        });
        try write_hosts(out, host_names);
        try out.print(" strength={t}\n", .{receipt.strength});
    }
    return 0;
}

/// One open vault and grant database for the subcommands after `set`.
const Session = struct {
    ctx: Context,
    vault: *store.VaultStore,
    vault_path: []const u8,
    db: sqlite.Db,
    now_ms: i64,
    out: *Writer,
    err: *Writer,

    fn list_meta(session: Session) ExecError!?[]store.CredentialMeta {
        return session.vault.list_meta(session.ctx.arena) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try session.err.print("vault: cannot read {s}: {t}\n", .{
                    session.vault_path,
                    e,
                });
                return null;
            },
        };
    }

    fn active_grants(session: Session, name: ?[]const u8) ExecError!?u32 {
        return grants.count_active_grants(session.db, name, session.now_ms) catch |e|
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try session.err.print("vault: cannot count grants: {t}\n", .{e});
                    return null;
                },
            };
    }

    fn list(session: Session, options: Options) ExecError!u8 {
        const gpa = session.ctx.arena;
        var project_id: ?[]const u8 = null;
        if (options.project) |dir| {
            project_id = (try resolve_project(session.ctx, dir, session.err)) orelse return 1;
        }
        const kind: ?types.OwnerKind = if (options.scope) |scope|
            scope.owner_kind()
        else if (project_id != null) .project else null;

        const metas = (try session.list_meta()) orelse return 1;
        defer store.free_meta_list(gpa, metas);
        var items: std.ArrayList(SecretItem) = .empty;
        defer items.deinit(gpa);
        for (metas) |meta| {
            if (kind) |want| if (meta.owner_kind != want) continue;
            if (project_id) |want| if (!std.mem.eql(u8, meta.owner_id, want)) continue;
            try items.append(gpa, .{
                .name = meta.credential_id,
                .scope = scope_label(meta.owner_kind),
                .owner = meta.owner_id,
                .hosts = try owned_host_list(gpa, meta.allowed_hosts),
                .version = meta.version,
                .created_at_ms = meta.created_at_ms,
                .updated_at_ms = meta.updated_at_ms,
                .revoked = meta.revoked_at_ms != 0,
                .active_grants = (try session.active_grants(meta.credential_id)) orelse
                    return 1,
            });
        }
        const out = session.out;
        if (options.json) {
            try out.print("{f}\n", .{std.json.fmt(items.items, .{})});
            return 0;
        }
        if (items.items.len == 0) {
            try out.writeAll("(no secrets)\n");
            return 0;
        }
        for (items.items) |item| {
            try out.print("{s} scope={s} owner={s} hosts=", .{ item.name, item.scope, item.owner });
            try write_hosts(out, item.hosts);
            try out.print(
                " version={d} created_at_ms={d} updated_at_ms={d} active_grants={d}{s}\n",
                .{
                    item.version,
                    item.created_at_ms,
                    item.updated_at_ms,
                    item.active_grants,
                    if (item.revoked) " revoked" else "",
                },
            );
        }
        return 0;
    }

    /// The metadata of `name`, or null after a message on `err`.
    fn find(
        session: Session,
        metas: []const store.CredentialMeta,
        name: []const u8,
    ) Writer.Error!?store.CredentialMeta {
        for (metas) |meta| {
            if (std.mem.eql(u8, meta.credential_id, name)) return meta;
        }
        try session.err.print("vault: no secret named {s}\n", .{name});
        return null;
    }

    fn delete(session: Session, options: Options) ExecError!u8 {
        const gpa = session.ctx.arena;
        const name = options.name.?;
        const metas = (try session.list_meta()) orelse return 1;
        defer store.free_meta_list(gpa, metas);
        const meta = (try session.find(metas, name)) orelse return 1;
        if (options.scope != null or options.project != null) {
            const owner = (try resolve_owner(session.ctx, options, session.err)) orelse
                return 1;
            if (meta.owner_kind != owner.kind or !std.mem.eql(u8, meta.owner_id, owner.id)) {
                try session.err.print("vault: no secret named {s} in this scope\n", .{name});
                return 1;
            }
        }
        session.vault.delete(gpa, name) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try session.err.print("vault: cannot delete {s}: {t}\n", .{ name, e });
                return 1;
            },
        };
        const removed = grants.delete_credential_grants(session.db, name) catch |e| {
            try session.err.print("vault: deleted {s}, but cannot remove its grants: {t}\n", .{
                name,
                e,
            });
            return 1;
        };
        try session.out.print("deleted {s}; removed {d} grant(s)\n", .{ name, removed });
        return 0;
    }

    /// The root principal of a session or project grant target.
    fn principal(session: Session, options: Options) ExecError!?[]const u8 {
        const gpa = session.ctx.arena;
        if (options.session) |id| {
            return try std.fmt.allocPrint(gpa, "{s}{s}", .{ grants.ROOT_PREFIX, id });
        }
        const dir = options.project orelse return null;
        const real = (try resolve_project(session.ctx, dir, session.err)) orelse return null;
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(real, &digest, .{});
        const hex = std.fmt.bytesToHex(digest[0..8], .lower);
        return try std.fmt.allocPrint(gpa, "{s}{s}", .{ PROJECT_PRINCIPAL_PREFIX, &hex });
    }

    fn grant(session: Session, options: Options) ExecError!u8 {
        const gpa = session.ctx.arena;
        const err = session.err;
        const name = options.name.?;
        const metas = (try session.list_meta()) orelse return 1;
        defer store.free_meta_list(gpa, metas);
        const meta = (try session.find(metas, name)) orelse return 1;
        if (meta.revoked_at_ms != 0) {
            try err.print("vault: secret {s} is revoked\n", .{name});
            return 1;
        }
        var hosts_buf: [types.ALLOWED_HOSTS_MAX]types.HostRule = undefined;
        const hosts: []const types.HostRule = if (options.hosts) |raw|
            (try parse_hosts(raw, &hosts_buf, err)) orelse return 2
        else blk: {
            for (meta.allowed_hosts, 0..) |rule, idx| hosts_buf[idx] = rule.as_rule();
            break :blk hosts_buf[0..meta.allowed_hosts.len];
        };
        if (hosts.len == 0) {
            try err.print("vault: a grant needs hosts: pass --hosts or set {s} with --hosts\n", .{
                name,
            });
            return 2;
        }
        if (meta.allowed_hosts.len > 0) {
            for (hosts) |rule| {
                if (!allowed_host(meta.allowed_hosts, rule)) {
                    try err.print("vault: host {s} is not in the hosts of {s}\n", .{
                        rule.host,
                        name,
                    });
                    return 1;
                }
            }
        }
        const principal_id = (try session.principal(options)) orelse return 1;
        const expires_at_ms: i64 = if (options.ttl_seconds) |ttl|
            session.now_ms + @as(i64, ttl) * std.time.ms_per_s
        else
            0;
        const grant_id = grants.insert_root_grant(session.db, gpa, .{
            .principal_id = principal_id,
            .credential_id = name,
            .allowed_hosts = hosts,
            .allowed_placements = meta.allowed_placements,
            .expires_at_ms = expires_at_ms,
            .now_ms = session.now_ms,
        }) catch |e| {
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.GrantAlreadyExists => try err.print(
                    "vault: a grant of {s} to {s} exists (a revoked grant stays recorded)\n",
                    .{ name, principal_id },
                ),
                error.InvalidPrincipalId => try err.writeAll(
                    "vault: invalid --session ID (visible ASCII, at most 124 bytes)\n",
                ),
                error.DuplicateHostRule => try err.writeAll("vault: --hosts repeats a host\n"),
                else => try err.print("vault: cannot grant {s}: {t}\n", .{ name, e }),
            }
            return 1;
        };
        const host_names = try host_list(gpa, hosts);
        if (options.json) {
            try session.out.print("{f}\n", .{std.json.fmt(.{
                .grant_id = grant_id,
                .name = name,
                .principal = principal_id,
                .hosts = host_names,
                .expires_at_ms = expires_at_ms,
            }, .{})});
        } else {
            try session.out.print("granted {s} to {s} grant_id={d} hosts=", .{
                name,
                principal_id,
                grant_id,
            });
            try write_hosts(session.out, host_names);
            try session.out.print(" expires_at_ms={d}\n", .{expires_at_ms});
        }
        return 0;
    }

    fn revoke(session: Session, options: Options) ExecError!u8 {
        const name = options.name.?;
        const revoked: u32 = if (options.all)
            grants.revoke_credential_grants(session.db, name, session.now_ms) catch |e|
                return session.revoke_failed(name, e)
        else blk: {
            const principal_id = (try session.principal(options)) orelse return 1;
            const changed = grants.revoke_grant(
                session.db,
                principal_id,
                name,
                session.now_ms,
            ) catch |e| return session.revoke_failed(name, e);
            break :blk @intFromBool(changed);
        };
        try session.out.print("revoked {d} grant(s) of {s}\n", .{ revoked, name });
        return 0;
    }

    fn revoke_failed(session: Session, name: []const u8, e: grants.GrantError) ExecError!u8 {
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try session.err.print("vault: cannot revoke grants of {s}: {t}\n", .{
                name,
                e,
            }),
        }
        return 1;
    }

    fn status(session: Session, options: Options) ExecError!u8 {
        const gpa = session.ctx.arena;
        const metas = (try session.list_meta()) orelse return 1;
        defer store.free_meta_list(gpa, metas);
        var revoked: u32 = 0;
        for (metas) |meta| revoked += @intFromBool(meta.revoked_at_ms != 0);
        const active = (try session.active_grants(null)) orelse return 1;
        const report = .{
            .vault = session.vault_path,
            .lock_file = session.vault.lock_path,
            .lock = "free",
            .encryption = "aes-256-gcm",
            .master_key = "local file, mode 0600",
            .secrets = metas.len,
            .revoked_secrets = revoked,
            .active_grants = active,
        };
        if (options.json) {
            try session.out.print("{f}\n", .{std.json.fmt(report, .{})});
            return 0;
        }
        try session.out.print(
            "vault: {s}\nlock: {s} ({s})\nencryption: {s}, master key: {s}\n" ++
                "secrets: {d} (revoked: {d})\nactive grants: {d}\n",
            .{
                report.vault,
                report.lock,
                report.lock_file,
                report.encryption,
                report.master_key,
                report.secrets,
                report.revoked_secrets,
                report.active_grants,
            },
        );
        return 0;
    }
};

/// One row of `vault list`: metadata only, never secret bytes.
const SecretItem = struct {
    name: []const u8,
    scope: []const u8,
    owner: []const u8,
    hosts: []const []const u8,
    version: u32,
    created_at_ms: i64,
    updated_at_ms: i64,
    revoked: bool,
    active_grants: u32,
};

fn scope_label(kind: types.OwnerKind) []const u8 {
    return switch (kind) {
        .global_user => "global",
        .project => "project",
        .session => "session",
        .run => "run",
    };
}

fn now_ms(io: Io) i64 {
    const now = Io.Clock.real.now(io);
    return @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms));
}

/// Parses `H1,H2` into `buf`; null after a message on `err`.
fn parse_hosts(
    raw: []const u8,
    buf: *[types.ALLOWED_HOSTS_MAX]types.HostRule,
    err: *Writer,
) Writer.Error!?[]const types.HostRule {
    if (raw.len == 0) return buf[0..0];
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |part| {
        if (count == buf.len) {
            try err.print("vault: --hosts has more than {d} hosts\n", .{buf.len});
            return null;
        }
        const rule: types.HostRule = .{ .host = std.mem.trim(u8, part, " ") };
        types.validate_host_rule(rule) catch {
            try err.print(
                "vault: invalid host \"{s}\" in --hosts (use lowercase host names)\n",
                .{rule.host},
            );
            return null;
        };
        buf[count] = rule;
        count += 1;
    }
    return buf[0..count];
}

fn allowed_host(allowed: []const store.OwnedHostRule, rule: types.HostRule) bool {
    for (allowed) |entry| {
        if (entry.port == rule.port and std.mem.eql(u8, entry.host, rule.host)) return true;
    }
    return false;
}

/// The host names of `rules`, for output.
fn host_list(gpa: Allocator, rules: []const types.HostRule) Allocator.Error![]const []const u8 {
    const names = try gpa.alloc([]const u8, rules.len);
    for (rules, names) |rule, *name| name.* = rule.host;
    return names;
}

/// The host names of stored `rules`, for output.
fn owned_host_list(
    gpa: Allocator,
    rules: []const store.OwnedHostRule,
) Allocator.Error![]const []const u8 {
    const names = try gpa.alloc([]const u8, rules.len);
    for (rules, names) |rule, *name| name.* = rule.host;
    return names;
}

fn write_hosts(out: *Writer, hosts: []const []const u8) Writer.Error!void {
    if (hosts.len == 0) return out.writeAll("-");
    for (hosts, 0..) |host, idx| {
        if (idx > 0) try out.writeAll(",");
        try out.writeAll(host);
    }
}

const testing = std.testing;

const Result = struct {
    code: u8,
    out: []const u8,
    err: []const u8,
};

fn invoke(
    arena: Allocator,
    root: []const u8,
    args: []const []const u8,
    stdin_text: []const u8,
) !Result {
    var out: Writer.Allocating = .init(arena);
    var err: Writer.Allocating = .init(arena);
    var stdin: Io.Reader = .fixed(stdin_text);
    const code: u8 = if (try parse(args, &err.writer)) |options| try execute(.{
        .arena = arena,
        .io = testing.io,
        .state_root = root,
        .cwd = root,
        .stdin = &stdin,
    }, options, &out.writer, &err.writer) else 2;
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

fn expect_absent(text: []const u8, secret: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, text, secret) == null);
}

fn expect_has(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) == null) {
        std.debug.print("missing \"{s}\" in:\n{s}\n", .{ part, text });
        return error.TestExpectedSubstring;
    }
}

test "vault cli: set from stdin, list and status print metadata only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "proj");
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const project = try std.fs.path.join(arena, &.{ root, "proj" });
    const secret = "sk_live_cli_secret_value_123";
    const project_secret = "proj_secret_value_456789";

    const set = try invoke(arena, root, &.{
        "set",
        "api_token",
        "--hosts",
        "api.example.com,upload.example.com",
        "--stdin",
    }, secret ++ "\r\n");
    try testing.expectEqual(0, set.code);
    try expect_has(set.out, "stored api_token version=1 scope=global owner=user " ++
        "hosts=api.example.com,upload.example.com strength=strong\n");
    try expect_absent(set.out, secret);

    // The stored value has no trailing CR LF.
    const vault_path = try std.fs.path.join(arena, &.{ root, VAULT_FOLDER });
    var vault = try store.VaultStore.open(testing.allocator, testing.io, vault_path);
    var opened = try vault.get_secret(testing.allocator, "api_token");
    try testing.expectEqualStrings(secret, opened.slice());
    opened.deinit(testing.allocator);
    vault.deinit(testing.allocator);

    const set_json = try invoke(arena, root, &.{
        "set", "proj_token", "--project", project, "--json",
    }, project_secret ++ "\n");
    try testing.expectEqual(0, set_json.code);
    try expect_has(set_json.out, "\"name\":\"proj_token\"");
    try expect_has(set_json.out, "\"scope\":\"project\"");
    try expect_absent(set_json.out, project_secret);

    const list = try invoke(arena, root, &.{"list"}, "");
    try testing.expectEqual(0, list.code);
    try expect_has(list.out, "api_token scope=global owner=user " ++
        "hosts=api.example.com,upload.example.com version=1 created_at_ms=");
    try expect_has(list.out, "proj_token scope=project");
    try expect_has(list.out, "active_grants=0");

    const list_json = try invoke(arena, root, &.{ "list", "--json" }, "");
    try testing.expectEqual(0, list_json.code);
    try expect_has(list_json.out, "\"name\":\"api_token\"");
    try expect_has(list_json.out, "\"hosts\":[\"api.example.com\",\"upload.example.com\"]");
    try expect_has(list_json.out, "\"active_grants\":0");

    const list_project = try invoke(arena, root, &.{ "list", "--scope", "project" }, "");
    try testing.expectEqual(0, list_project.code);
    try expect_has(list_project.out, "proj_token");
    try expect_absent(list_project.out, "api_token");

    const status = try invoke(arena, root, &.{"status"}, "");
    try testing.expectEqual(0, status.code);
    try expect_has(status.out, "encryption: aes-256-gcm");
    try expect_has(status.out, "secrets: 2 (revoked: 0)\nactive grants: 0\n");

    const status_json = try invoke(arena, root, &.{ "status", "--json" }, "");
    try testing.expectEqual(0, status_json.code);
    try expect_has(status_json.out, "\"secrets\":2");
    try expect_has(status_json.out, "\"active_grants\":0");

    for ([_]Result{ set, set_json, list, list_json, list_project, status, status_json }) |r| {
        try expect_absent(r.out, secret);
        try expect_absent(r.out, project_secret);
        try expect_absent(r.err, secret);
        try expect_absent(r.err, project_secret);
    }
}

test "vault cli: grant, revoke and delete, which removes the grants" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "proj");
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const project = try std.fs.path.join(arena, &.{ root, "proj" });
    const secret = "ghp_grant_test_secret_0987";

    const set = try invoke(arena, root, &.{ "set", "key", "--hosts", "api.example.com" }, secret);
    try testing.expectEqual(0, set.code);

    const by_session = try invoke(arena, root, &.{
        "grant", "key", "--session", "s1", "--ttl", "60",
    }, "");
    try testing.expectEqual(0, by_session.code);
    try expect_has(by_session.out, "granted key to sup:s1 grant_id=");
    try expect_has(by_session.out, "hosts=api.example.com");

    const by_project = try invoke(arena, root, &.{
        "grant", "key", "--project", project, "--json",
    }, "");
    try testing.expectEqual(0, by_project.code);
    try expect_has(by_project.out, "\"principal\":\"sup:project:");
    try expect_has(by_project.out, "\"expires_at_ms\":0");

    const again = try invoke(arena, root, &.{ "grant", "key", "--session", "s1" }, "");
    try testing.expectEqual(1, again.code);
    try expect_has(again.err, "exists");

    const wide = try invoke(arena, root, &.{
        "grant", "key", "--session", "s9", "--hosts", "other.example.com",
    }, "");
    try testing.expectEqual(1, wide.code);
    try expect_has(wide.err, "host other.example.com is not in the hosts of key");

    const listed = try invoke(arena, root, &.{"list"}, "");
    try expect_has(listed.out, "active_grants=2");
    const status = try invoke(arena, root, &.{"status"}, "");
    try expect_has(status.out, "active grants: 2\n");

    const revoke_one = try invoke(arena, root, &.{ "revoke", "key", "--session", "s1" }, "");
    try testing.expectEqual(0, revoke_one.code);
    try testing.expectEqualStrings("revoked 1 grant(s) of key\n", revoke_one.out);
    const revoke_all = try invoke(arena, root, &.{ "revoke", "key", "--all" }, "");
    try testing.expectEqualStrings("revoked 1 grant(s) of key\n", revoke_all.out);
    const revoke_none = try invoke(arena, root, &.{ "revoke", "key", "--all" }, "");
    try testing.expectEqual(0, revoke_none.code);
    try testing.expectEqualStrings("revoked 0 grant(s) of key\n", revoke_none.out);

    // Two revoked rows and one active row: delete removes all three.
    try testing.expectEqual(0, (try invoke(arena, root, &.{
        "grant", "key", "--session", "s2",
    }, "")).code);
    const deleted = try invoke(arena, root, &.{ "delete", "key" }, "");
    try testing.expectEqual(0, deleted.code);
    try testing.expectEqualStrings("deleted key; removed 3 grant(s)\n", deleted.out);
    const missing = try invoke(arena, root, &.{ "delete", "key" }, "");
    try testing.expectEqual(1, missing.code);
    try testing.expectEqualStrings("vault: no secret named key\n", missing.err);

    // No grant row remains: a new secret of the same name takes a new grant for s1.
    try testing.expectEqual(0, (try invoke(arena, root, &.{
        "set", "key", "--hosts", "api.example.com",
    }, secret)).code);
    try testing.expectEqual(0, (try invoke(arena, root, &.{
        "grant", "key", "--session", "s1",
    }, "")).code);
    const after = try invoke(arena, root, &.{"status"}, "");
    try expect_has(after.out, "secrets: 1 (revoked: 0)\nactive grants: 1\n");

    const scoped = try invoke(arena, root, &.{ "delete", "key", "--scope", "project" }, "");
    try testing.expectEqual(1, scoped.code);
    try expect_has(scoped.err, "no secret named key in this scope");
}

test "vault cli: refusals and usage errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const leaked = "hunter2_cli_value_secret";

    for ([_][]const []const u8{
        &.{ "set", "key", "--value", leaked },
        &.{ "set", "key", "--value=" ++ leaked },
    }) |args| {
        const refused = try invoke(arena, root, args, "");
        try testing.expectEqual(2, refused.code);
        try expect_has(refused.err, "--value is refused");
        try expect_has(refused.err, "stdin");
        try expect_absent(refused.err, leaked);
        try expect_absent(refused.out, leaked);
    }

    const unknown = try invoke(arena, root, &.{"frobnicate"}, "");
    try testing.expectEqual(2, unknown.code);
    try expect_has(unknown.err, "vault: unknown subcommand frobnicate\n");

    const scope = try invoke(arena, root, &.{ "list", "--scope", "team" }, "");
    try testing.expectEqual(2, scope.code);
    try expect_has(scope.err, "unknown --scope (use global|project)");

    for ([_][]const u8{ "0", "abc", "-5", "31536001" }) |ttl| {
        const bad = try invoke(arena, root, &.{
            "grant", "key", "--session", "s1", "--ttl", ttl,
        }, "");
        try testing.expectEqual(2, bad.code);
        try expect_has(bad.err, "invalid --ttl");
    }

    for ([_][]const []const u8{
        &.{"set"},
        &.{ "grant", "--session", "s1" },
        &.{ "revoke", "--all" },
        &.{"delete"},
    }) |args| {
        const nameless = try invoke(arena, root, args, "");
        try testing.expectEqual(2, nameless.code);
        try expect_has(nameless.err, "missing secret NAME");
    }

    const no_target = try invoke(arena, root, &.{ "grant", "key" }, "");
    try testing.expectEqual(2, no_target.code);
    try expect_has(no_target.err, "grant requires one of --session ID or --project DIR");
    const two_targets = try invoke(arena, root, &.{
        "revoke", "key", "--all", "--session", "s1",
    }, "");
    try testing.expectEqual(2, two_targets.code);

    const extra = try invoke(arena, root, &.{ "set", "key", leaked }, "");
    try testing.expectEqual(2, extra.code);
    try expect_absent(extra.err, leaked);

    const empty = try invoke(arena, root, &.{ "set", "key" }, "\r\n");
    try testing.expectEqual(1, empty.code);
    try expect_has(empty.err, "the secret on stdin is empty");

    const upper = try invoke(arena, root, &.{ "set", "key", "--hosts", "API.example.com" }, "x");
    try testing.expectEqual(2, upper.code);
    try expect_has(upper.err, "invalid host \"API.example.com\"");

    const absent = try invoke(arena, root, &.{ "grant", "nope", "--session", "s1" }, "");
    try testing.expectEqual(1, absent.code);
    try expect_has(absent.err, "vault: no secret named nope\n");
}

test "vault cli: help prints the usage" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = "/nonexistent-vault-help-root";
    for ([_][]const []const u8{ &.{}, &.{"help"}, &.{"--help"}, &.{ "set", "-h" } }) |args| {
        const help = try invoke(arena, root, args, "");
        try testing.expectEqual(0, help.code);
        try testing.expectEqualStrings(USAGE, help.out);
        try testing.expectEqualStrings("", help.err);
    }
}
