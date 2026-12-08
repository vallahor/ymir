//! Atomic encrypted credential vault persistence with metadata queries and revocation.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const crypto = @import("crypto.zig");
const FileLock = @import("../platform/file_lock.zig");

pub const SCHEMA_VERSION: u32 = 1;
pub const VAULT_FILE = "vault.json";
pub const LOCK_FILE = "vault.lock";
pub const LOCK_TIMEOUT_MS: u32 = 5000;
pub const DEFAULT_KEY_VERSION: u32 = 1;

const IS_WINDOWS = builtin.os.tag == .windows;
const PLACEMENT_COUNT_MAX: usize = @typeInfo(types.FillPlacement).@"enum".field_names.len;

/// Owned copy of a `HostRule` returned inside `CredentialMeta`.
pub const OwnedHostRule = struct {
    host: []u8,
    port: u16 = 443,
    allow_http: bool = false,

    pub fn as_rule(rule: OwnedHostRule) types.HostRule {
        return .{
            .host = rule.host,
            .port = rule.port,
            .allow_http = rule.allow_http,
        };
    }

    pub fn deinit(rule: *OwnedHostRule, gpa: Allocator) void {
        if (rule.host.len > 0) gpa.free(rule.host);
        rule.* = undefined;
    }
};

/// Metadata-only view of a vaulted credential; never carries secret or ciphertext bytes.
pub const CredentialMeta = struct {
    credential_id: []u8,
    purpose: types.VaultPurpose,
    owner_kind: types.OwnerKind,
    owner_id: []u8,
    version: u32,
    key_version: u32,
    allowed_hosts: []OwnedHostRule,
    allowed_placements: types.PlacementSet,
    strength: types.SecretStrength,
    revoked_at_ms: i64,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(meta: *CredentialMeta, gpa: Allocator) void {
        if (meta.credential_id.len > 0) gpa.free(meta.credential_id);
        if (meta.owner_id.len > 0) gpa.free(meta.owner_id);
        for (meta.allowed_hosts) |*rule| rule.deinit(gpa);
        if (meta.allowed_hosts.len > 0) gpa.free(meta.allowed_hosts);
        meta.* = undefined;
    }
};

/// Frees a slice of `CredentialMeta` returned by `VaultStore.list_meta`.
pub fn free_meta_list(gpa: Allocator, items: []CredentialMeta) void {
    for (items) |*item| item.deinit(gpa);
    if (items.len > 0) gpa.free(items);
}

/// Input to `VaultStore.put` for creating or rotating a credential.
pub const PutInput = struct {
    credential_id: []const u8,
    purpose: types.VaultPurpose,
    owner_kind: types.OwnerKind,
    owner_id: []const u8,
    secret: []const u8,
    /// Human-approved exact host allowlist. Empty by default (fail closed).
    allowed_hosts: []const types.HostRule = &.{},
    /// Human-approved placements. Defaults to headers_only only.
    allowed_placements: types.PlacementSet = types.PlacementSet.initOne(.headers_only),
    /// Explicit timestamp in milliseconds; 0 uses wall clock from `Io`.
    now_ms: i64 = 0,
};

/// Receipt returned after `VaultStore.put` commits atomically.
pub const PutReceipt = struct {
    version: u32,
    key_version: u32,
    strength: types.SecretStrength,
};

pub const StoreOpenError = Allocator.Error || crypto.DirError || crypto.KeyError ||
    FileLock.Error;

pub const LoadError = Allocator.Error || crypto.PermissionError || types.ParseEnumError ||
    types.ValidationError || types.SecretError || error{
    VaultCorrupt,
    UnsupportedSchemaVersion,
    IoFailed,
};

pub const PutError = LoadError || crypto.SealError || crypto.FileWriteError || FileLock.Error ||
    error{
        VaultFull,
        IdentityMismatch,
        VersionOverflow,
    };

pub const GetError = LoadError || crypto.OpenError || FileLock.Error || error{
    CredentialNotFound,
    CredentialRevoked,
};

pub const ListError = LoadError || FileLock.Error;

pub const MutateError = LoadError || crypto.FileWriteError || FileLock.Error || error{
    CredentialNotFound,
};

const StoredRecord = struct {
    credential_id: []u8,
    purpose: types.VaultPurpose,
    owner_kind: types.OwnerKind,
    owner_id: []u8,
    version: u32,
    key_version: u32,
    allowed_hosts: []OwnedHostRule,
    allowed_placements: types.PlacementSet,
    strength: types.SecretStrength,
    nonce: [crypto.NONCE_LEN]u8,
    tag: [crypto.TAG_LEN]u8,
    ciphertext: []u8,
    revoked_at_ms: i64,
    created_at_ms: i64,
    updated_at_ms: i64,

    fn deinit(rec: *StoredRecord, gpa: Allocator) void {
        if (rec.credential_id.len > 0) gpa.free(rec.credential_id);
        if (rec.owner_id.len > 0) gpa.free(rec.owner_id);
        for (rec.allowed_hosts) |*rule| rule.deinit(gpa);
        if (rec.allowed_hosts.len > 0) gpa.free(rec.allowed_hosts);
        if (rec.ciphertext.len > 0) gpa.free(rec.ciphertext);
        rec.* = undefined;
    }

    fn aad_fields(rec: StoredRecord) crypto.AadFields {
        return .{
            .purpose = rec.purpose,
            .owner_kind = rec.owner_kind,
            .owner_id = rec.owner_id,
            .credential_id = rec.credential_id,
            .version = rec.version,
        };
    }
};

const WireHostRule = struct {
    host: []const u8,
    port: u16,
    allow_http: bool,
};

const WireRecord = struct {
    credential_id: []const u8,
    purpose: []const u8,
    owner_kind: []const u8,
    owner_id: []const u8,
    version: u32,
    key_version: u32,
    allowed_hosts: []const WireHostRule,
    allowed_placements: []const []const u8,
    strength: []const u8,
    nonce_hex: []const u8,
    tag_hex: []const u8,
    ciphertext_hex: []const u8,
    revoked_at_ms: i64,
    created_at_ms: i64,
    updated_at_ms: i64,
};

const WireVault = struct {
    schema_version: u32,
    records: []const WireRecord,
};

/// File-backed encrypted credential store with atomic locked writes.
pub const VaultStore = struct {
    io: Io,
    vault_dir: Io.Dir,
    lock_path: []u8,
    master_key: crypto.MasterKey,

    /// Opens or initializes a vault directory enforcing `0o700` dir and `0o600` file modes.
    pub fn open(gpa: Allocator, io: Io, dir_path: []const u8) StoreOpenError!VaultStore {
        var vault_dir = try crypto.ensure_private_dir(io, Io.Dir.cwd(), dir_path);
        errdefer vault_dir.close(io);

        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real_len = vault_dir.realPath(io, &real_buf) catch return error.IoFailed;
        const lock_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{
            real_buf[0..real_len],
            LOCK_FILE,
        });
        errdefer gpa.free(lock_path);

        var lock = try FileLock.acquire(io, lock_path, LOCK_TIMEOUT_MS);
        defer lock.release(io);

        if (vault_dir.statFile(io, VAULT_FILE, .{ .follow_symlinks = false })) |stat| {
            try crypto.check_private_file_stat(stat);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return error.IoFailed,
        }

        var master_key = try crypto.load_or_create_master_key(io, vault_dir);
        errdefer master_key.deinit();

        return .{
            .io = io,
            .vault_dir = vault_dir,
            .lock_path = lock_path,
            .master_key = master_key,
        };
    }

    pub fn deinit(store: *VaultStore, gpa: Allocator) void {
        store.master_key.deinit();
        store.vault_dir.close(store.io);
        if (store.lock_path.len > 0) gpa.free(store.lock_path);
        store.* = undefined;
    }

    /// Creates a new credential (version 1) or rotates an existing one (monotonic version + 1).
    pub fn put(store: *VaultStore, gpa: Allocator, input: PutInput) PutError!PutReceipt {
        try types.validate_credential_id(input.credential_id);
        try types.validate_owner_id(input.owner_id);
        try types.validate_host_rules(input.allowed_hosts);
        const strength = try types.classify_strength(input.secret);

        var lock = try FileLock.acquire(store.io, store.lock_path, LOCK_TIMEOUT_MS);
        defer lock.release(store.io);

        var records = try load_records(store, gpa);
        defer free_records(gpa, &records);

        const ts = resolve_timestamp(store.io, input.now_ms);
        const existing_idx = find_record_index(records.items, input.credential_id);

        var next_version: u32 = 1;
        var created_at_ms: i64 = ts;
        if (existing_idx) |idx| {
            const current = records.items[idx];
            if (current.purpose != input.purpose or
                current.owner_kind != input.owner_kind or
                !std.mem.eql(u8, current.owner_id, input.owner_id))
            {
                return error.IdentityMismatch;
            }
            if (current.version == std.math.maxInt(u32)) return error.VersionOverflow;
            next_version = current.version + 1;
            created_at_ms = current.created_at_ms;
        } else {
            if (records.items.len >= types.CREDENTIALS_MAX) return error.VaultFull;
        }

        const aad: crypto.AadFields = .{
            .purpose = input.purpose,
            .owner_kind = input.owner_kind,
            .owner_id = input.owner_id,
            .credential_id = input.credential_id,
            .version = next_version,
        };
        var box = try crypto.seal(gpa, store.io, &store.master_key, aad, input.secret);
        errdefer box.deinit(gpa);

        const cred_id_copy = try gpa.dupe(u8, input.credential_id);
        errdefer gpa.free(cred_id_copy);
        const owner_id_copy = try gpa.dupe(u8, input.owner_id);
        errdefer gpa.free(owner_id_copy);
        const hosts_copy = try clone_host_rules(gpa, input.allowed_hosts);
        errdefer free_owned_hosts(gpa, hosts_copy);

        const new_rec: StoredRecord = .{
            .credential_id = cred_id_copy,
            .purpose = input.purpose,
            .owner_kind = input.owner_kind,
            .owner_id = owner_id_copy,
            .version = next_version,
            .key_version = DEFAULT_KEY_VERSION,
            .allowed_hosts = hosts_copy,
            .allowed_placements = input.allowed_placements,
            .strength = strength,
            .nonce = box.nonce,
            .tag = box.tag,
            .ciphertext = box.ciphertext,
            .revoked_at_ms = 0,
            .created_at_ms = created_at_ms,
            .updated_at_ms = ts,
        };

        if (existing_idx) |idx| {
            var old = records.items[idx];
            records.items[idx] = new_rec;
            old.deinit(gpa);
        } else {
            try records.append(gpa, new_rec);
        }

        try save_records(store, gpa, records.items);
        return .{
            .version = next_version,
            .key_version = DEFAULT_KEY_VERSION,
            .strength = strength,
        };
    }

    /// Unseals `credential_id` into a zeroizing `SecretBuf`; refuses revoked records and
    /// verifies canonical AAD binding.
    pub fn get_secret(
        store: *VaultStore,
        gpa: Allocator,
        credential_id: []const u8,
    ) GetError!types.SecretBuf {
        try types.validate_credential_id(credential_id);

        var lock = try FileLock.acquire(store.io, store.lock_path, LOCK_TIMEOUT_MS);
        defer lock.release(store.io);

        var records = try load_records(store, gpa);
        defer free_records(gpa, &records);

        const idx = find_record_index(records.items, credential_id) orelse {
            return error.CredentialNotFound;
        };
        const rec = records.items[idx];
        if (rec.revoked_at_ms != 0) return error.CredentialRevoked;

        return try crypto.open(
            gpa,
            &store.master_key,
            rec.aad_fields(),
            rec.nonce,
            rec.tag,
            rec.ciphertext,
        );
    }

    /// Returns metadata for every vaulted credential without ever unsealing secret bytes.
    pub fn list_meta(store: *VaultStore, gpa: Allocator) ListError![]CredentialMeta {
        var lock = try store.acquire_lock();
        defer lock.release(store.io);
        return store.list_meta_locked(gpa, &lock);
    }

    /// Takes `vault.lock` so that one caller can check and change the vault and the stores
    /// that depend on it in one sequence. The caller releases the lock.
    pub fn acquire_lock(store: *VaultStore) FileLock.Error!FileLock {
        return FileLock.acquire(store.io, store.lock_path, LOCK_TIMEOUT_MS);
    }

    /// `list_meta` for a caller that holds `held` from `acquire_lock`.
    pub fn list_meta_locked(
        store: *VaultStore,
        gpa: Allocator,
        held: *const FileLock,
    ) LoadError![]CredentialMeta {
        _ = held;
        var records = try load_records(store, gpa);
        defer free_records(gpa, &records);
        return meta_of_records(gpa, records.items);
    }

    /// Marks `credential_id` revoked so subsequent `get_secret` calls fail closed.
    pub fn revoke(
        store: *VaultStore,
        gpa: Allocator,
        credential_id: []const u8,
        now_ms: i64,
    ) MutateError!void {
        try types.validate_credential_id(credential_id);

        var lock = try FileLock.acquire(store.io, store.lock_path, LOCK_TIMEOUT_MS);
        defer lock.release(store.io);

        var records = try load_records(store, gpa);
        defer free_records(gpa, &records);

        const idx = find_record_index(records.items, credential_id) orelse {
            return error.CredentialNotFound;
        };
        const ts = resolve_timestamp(store.io, now_ms);
        records.items[idx].revoked_at_ms = if (ts > 0) ts else 1;
        records.items[idx].updated_at_ms = records.items[idx].revoked_at_ms;
        try save_records(store, gpa, records.items);
    }

    /// Permanently removes `credential_id` from the encrypted vault file.
    pub fn delete(store: *VaultStore, gpa: Allocator, credential_id: []const u8) MutateError!void {
        try types.validate_credential_id(credential_id);

        var lock = try store.acquire_lock();
        defer lock.release(store.io);
        return store.delete_locked(gpa, credential_id, &lock);
    }

    /// `delete` for a caller that holds `held` from `acquire_lock`.
    pub fn delete_locked(
        store: *VaultStore,
        gpa: Allocator,
        credential_id: []const u8,
        held: *const FileLock,
    ) MutateError!void {
        _ = held;
        try types.validate_credential_id(credential_id);

        var records = try load_records(store, gpa);
        defer free_records(gpa, &records);

        const idx = find_record_index(records.items, credential_id) orelse {
            return error.CredentialNotFound;
        };
        var removed = records.orderedRemove(idx);
        removed.deinit(gpa);
        try save_records(store, gpa, records.items);
    }
};

/// Reads the metadata of an existing vault folder and creates no folder, lock or key file.
/// Returns null when `dir_path` does not exist. A save replaces `vault.json` by a rename, so
/// the read sees one whole version without the lock.
pub fn list_meta_existing(
    gpa: Allocator,
    io: Io,
    dir_path: []const u8,
) LoadError!?[]CredentialMeta {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.NotDir, error.SymLinkLoop => return error.NotDir,
        else => return error.IoFailed,
    };
    defer dir.close(io);
    var records = try load_records_in(io, dir, gpa);
    defer free_records(gpa, &records);
    return try meta_of_records(gpa, records.items);
}

fn meta_of_records(
    gpa: Allocator,
    records: []const StoredRecord,
) Allocator.Error![]CredentialMeta {
    const out = try gpa.alloc(CredentialMeta, records.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*item| item.deinit(gpa);
        gpa.free(out);
    }

    for (records) |rec| {
        const cred_id_copy = try gpa.dupe(u8, rec.credential_id);
        errdefer gpa.free(cred_id_copy);
        const owner_id_copy = try gpa.dupe(u8, rec.owner_id);
        errdefer gpa.free(owner_id_copy);
        const hosts_copy = try clone_owned_hosts(gpa, rec.allowed_hosts);

        out[built] = .{
            .credential_id = cred_id_copy,
            .purpose = rec.purpose,
            .owner_kind = rec.owner_kind,
            .owner_id = owner_id_copy,
            .version = rec.version,
            .key_version = rec.key_version,
            .allowed_hosts = hosts_copy,
            .allowed_placements = rec.allowed_placements,
            .strength = rec.strength,
            .revoked_at_ms = rec.revoked_at_ms,
            .created_at_ms = rec.created_at_ms,
            .updated_at_ms = rec.updated_at_ms,
        };
        built += 1;
    }
    return out;
}

fn load_records(store: *const VaultStore, gpa: Allocator) LoadError!std.ArrayList(StoredRecord) {
    return load_records_in(store.io, store.vault_dir, gpa);
}

fn load_records_in(
    io: Io,
    vault_dir: Io.Dir,
    gpa: Allocator,
) LoadError!std.ArrayList(StoredRecord) {
    const dir_stat = vault_dir.stat(io) catch return error.IoFailed;
    try crypto.check_private_dir_stat(dir_stat);

    var out: std.ArrayList(StoredRecord) = .empty;
    errdefer free_records(gpa, &out);

    const file_stat = vault_dir.statFile(
        io,
        VAULT_FILE,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return out,
        else => return error.IoFailed,
    };
    try crypto.check_private_file_stat(file_stat);

    const file = vault_dir.openFile(io, VAULT_FILE, .{
        .mode = .read_only,
        .follow_symlinks = false,
    }) catch |open_err| switch (open_err) {
        error.SymLinkLoop => return error.InvalidFileKind,
        else => return error.IoFailed,
    };
    defer file.close(io);

    const fd_stat = file.stat(io) catch return error.IoFailed;
    try crypto.check_same_entry(file_stat, fd_stat);
    try crypto.check_private_file_stat(fd_stat);
    if (fd_stat.size > types.VAULT_FILE_BYTES_MAX) return error.VaultCorrupt;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    const file_len: usize = @intCast(fd_stat.size);
    const raw = try scratch.alloc(u8, file_len);
    const n = file.readPositionalAll(io, raw, 0) catch return error.IoFailed;
    if (n != file_len) return error.IoFailed;

    const wire = std.json.parseFromSliceLeaky(WireVault, scratch, raw, .{
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.VaultCorrupt,
    };

    if (wire.schema_version != SCHEMA_VERSION) return error.UnsupportedSchemaVersion;
    if (wire.records.len > types.CREDENTIALS_MAX) return error.VaultCorrupt;

    try out.ensureTotalCapacity(gpa, wire.records.len);
    for (wire.records) |rec| {
        const parsed = try decode_wire_record(gpa, rec);
        errdefer {
            var copy = parsed;
            copy.deinit(gpa);
        }
        if (find_record_index(out.items, parsed.credential_id) != null) {
            return error.VaultCorrupt;
        }
        out.appendAssumeCapacity(parsed);
    }
    return out;
}

fn decode_wire_record(gpa: Allocator, wire: WireRecord) LoadError!StoredRecord {
    try types.validate_credential_id(wire.credential_id);
    try types.validate_owner_id(wire.owner_id);
    if (wire.version == 0 or wire.key_version == 0) return error.VaultCorrupt;

    const purpose = try types.parse_vault_purpose(wire.purpose);
    const owner_kind = try types.parse_owner_kind(wire.owner_kind);
    const strength = try types.parse_secret_strength(wire.strength);

    if (wire.allowed_hosts.len > types.ALLOWED_HOSTS_MAX) return error.TooManyAllowedHosts;
    if (wire.allowed_placements.len > PLACEMENT_COUNT_MAX) return error.VaultCorrupt;

    var placements: types.PlacementSet = .empty;
    for (wire.allowed_placements) |raw_place| {
        const place = try types.parse_fill_placement(raw_place);
        placements.insert(place);
    }

    var nonce: [crypto.NONCE_LEN]u8 = undefined;
    try decode_hex(&nonce, wire.nonce_hex);

    var tag: [crypto.TAG_LEN]u8 = undefined;
    try decode_hex(&tag, wire.tag_hex);

    if ((wire.ciphertext_hex.len & 1) != 0) return error.VaultCorrupt;
    const ct_len = @divExact(wire.ciphertext_hex.len, 2);
    if (ct_len < types.SECRET_MIN_BYTES) return error.SecretTooShort;
    if (ct_len > types.SECRET_MAX_BYTES) return error.SecretTooLong;

    const ciphertext = try gpa.alloc(u8, ct_len);
    errdefer gpa.free(ciphertext);
    try decode_hex(ciphertext, wire.ciphertext_hex);

    const cred_id = try gpa.dupe(u8, wire.credential_id);
    errdefer gpa.free(cred_id);
    const owner_id = try gpa.dupe(u8, wire.owner_id);
    errdefer gpa.free(owner_id);

    const hosts = try gpa.alloc(OwnedHostRule, wire.allowed_hosts.len);
    var built_hosts: usize = 0;
    errdefer {
        for (hosts[0..built_hosts]) |*rule| rule.deinit(gpa);
        gpa.free(hosts);
    }
    for (wire.allowed_hosts) |rule| {
        try types.validate_host_rule(.{
            .host = rule.host,
            .port = rule.port,
            .allow_http = rule.allow_http,
        });
        hosts[built_hosts] = .{
            .host = try gpa.dupe(u8, rule.host),
            .port = rule.port,
            .allow_http = rule.allow_http,
        };
        built_hosts += 1;
    }

    return .{
        .credential_id = cred_id,
        .purpose = purpose,
        .owner_kind = owner_kind,
        .owner_id = owner_id,
        .version = wire.version,
        .key_version = wire.key_version,
        .allowed_hosts = hosts,
        .allowed_placements = placements,
        .strength = strength,
        .nonce = nonce,
        .tag = tag,
        .ciphertext = ciphertext,
        .revoked_at_ms = wire.revoked_at_ms,
        .created_at_ms = wire.created_at_ms,
        .updated_at_ms = wire.updated_at_ms,
    };
}

fn save_records(
    store: *const VaultStore,
    gpa: Allocator,
    records: []const StoredRecord,
) (Allocator.Error || crypto.FileWriteError)!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();

    const wire_records = try scratch.alloc(WireRecord, records.len);
    for (records, 0..) |rec, idx| {
        const wire_hosts = try scratch.alloc(WireHostRule, rec.allowed_hosts.len);
        for (rec.allowed_hosts, 0..) |rule, h_idx| {
            wire_hosts[h_idx] = .{
                .host = rule.host,
                .port = rule.port,
                .allow_http = rule.allow_http,
            };
        }

        const place_count = rec.allowed_placements.count();
        const wire_places = try scratch.alloc([]const u8, place_count);
        var p_idx: usize = 0;
        for (std.enums.values(types.FillPlacement)) |tag| {
            if (rec.allowed_placements.contains(tag)) {
                wire_places[p_idx] = @tagName(tag);
                p_idx += 1;
            }
        }

        const nonce_hex = try encode_hex_alloc(scratch, &rec.nonce);
        const tag_hex = try encode_hex_alloc(scratch, &rec.tag);
        const ct_hex = try encode_hex_alloc(scratch, rec.ciphertext);

        wire_records[idx] = .{
            .credential_id = rec.credential_id,
            .purpose = @tagName(rec.purpose),
            .owner_kind = @tagName(rec.owner_kind),
            .owner_id = rec.owner_id,
            .version = rec.version,
            .key_version = rec.key_version,
            .allowed_hosts = wire_hosts,
            .allowed_placements = wire_places,
            .strength = @tagName(rec.strength),
            .nonce_hex = nonce_hex,
            .tag_hex = tag_hex,
            .ciphertext_hex = ct_hex,
            .revoked_at_ms = rec.revoked_at_ms,
            .created_at_ms = rec.created_at_ms,
            .updated_at_ms = rec.updated_at_ms,
        };
    }

    const wire_vault: WireVault = .{
        .schema_version = SCHEMA_VERSION,
        .records = wire_records,
    };
    const json_bytes = try std.json.Stringify.valueAlloc(scratch, wire_vault, .{});
    try crypto.write_private_atomic(store.io, store.vault_dir, VAULT_FILE, json_bytes);
}

fn free_records(gpa: Allocator, list: *std.ArrayList(StoredRecord)) void {
    for (list.items) |*rec| rec.deinit(gpa);
    list.deinit(gpa);
}

fn free_owned_hosts(gpa: Allocator, hosts: []OwnedHostRule) void {
    for (hosts) |*rule| rule.deinit(gpa);
    if (hosts.len > 0) gpa.free(hosts);
}

fn clone_host_rules(
    gpa: Allocator,
    rules: []const types.HostRule,
) Allocator.Error![]OwnedHostRule {
    if (rules.len == 0) return &.{};
    const out = try gpa.alloc(OwnedHostRule, rules.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*rule| rule.deinit(gpa);
        gpa.free(out);
    }
    for (rules) |rule| {
        out[built] = .{
            .host = try gpa.dupe(u8, rule.host),
            .port = rule.port,
            .allow_http = rule.allow_http,
        };
        built += 1;
    }
    return out;
}

fn clone_owned_hosts(
    gpa: Allocator,
    rules: []const OwnedHostRule,
) Allocator.Error![]OwnedHostRule {
    if (rules.len == 0) return &.{};
    const out = try gpa.alloc(OwnedHostRule, rules.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |*rule| rule.deinit(gpa);
        gpa.free(out);
    }
    for (rules) |rule| {
        out[built] = .{
            .host = try gpa.dupe(u8, rule.host),
            .port = rule.port,
            .allow_http = rule.allow_http,
        };
        built += 1;
    }
    return out;
}

fn find_record_index(records: []const StoredRecord, credential_id: []const u8) ?usize {
    for (records, 0..) |rec, idx| {
        if (std.mem.eql(u8, rec.credential_id, credential_id)) return idx;
    }
    return null;
}

fn resolve_timestamp(io: Io, explicit_ms: i64) i64 {
    if (explicit_ms > 0) return explicit_ms;
    const now = Io.Clock.real.now(io);
    return @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms));
}

fn encode_hex_alloc(arena: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const alphabet = "0123456789abcdef";
    const out = try arena.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, idx| {
        out[idx * 2] = alphabet[byte >> 4];
        out[idx * 2 + 1] = alphabet[byte & 0x0f];
    }
    return out;
}

fn decode_hex(out: []u8, hex: []const u8) error{VaultCorrupt}!void {
    if (hex.len != out.len * 2) return error.VaultCorrupt;
    for (out, 0..) |*slot, idx| {
        const hi = hex_nibble(hex[idx * 2]) orelse return error.VaultCorrupt;
        const lo = hex_nibble(hex[idx * 2 + 1]) orelse return error.VaultCorrupt;
        slot.* = (@as(u8, hi) << 4) | lo;
    }
}

fn hex_nibble(ch: u8) ?u4 {
    if (ch >= '0' and ch <= '9') return @intCast(ch - '0');
    if (ch >= 'a' and ch <= 'f') return @intCast(ch - 'a' + 10);
    if (ch >= 'A' and ch <= 'F') return @intCast(ch - 'A' + 10);
    return null;
}

const testing = std.testing;

fn tmp_vault_path(io: Io, tmp: *testing.TmpDir, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const base_len = try tmp.dir.realPath(io, buf);
    const tail = try std.fmt.bufPrint(buf[base_len..], "/vault", .{});
    return buf[0 .. base_len + tail.len];
}

test "vault store: put, rotate monotonic version, replay fails AAD, revoke, list_meta, delete" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const vault_path = try tmp_vault_path(io, &tmp, &path_buf);

    var store = try VaultStore.open(gpa, io, vault_path);
    defer store.deinit(gpa);

    // Reject secrets shorter than SECRET_MIN_BYTES.
    try testing.expectError(error.SecretTooShort, store.put(gpa, .{
        .credential_id = "short_cred",
        .purpose = .egress_secret,
        .owner_kind = .global_user,
        .owner_id = "user",
        .secret = "abc",
        .now_ms = 1000,
    }));

    // Create version 1 with defaults (empty allowed_hosts, headers_only placement).
    const secret_v1 = "sk_live_version_one_9876543210";
    const r1 = try store.put(gpa, .{
        .credential_id = "api_key",
        .purpose = .egress_secret,
        .owner_kind = .project,
        .owner_id = "proj-alpha",
        .secret = secret_v1,
        .now_ms = 1000,
    });
    try testing.expectEqual(@as(u32, 1), r1.version);
    try testing.expectEqual(types.SecretStrength.strong, r1.strength);

    // Save raw v1 vault.json so we can verify nonce uniqueness and test rollback replay.
    const raw_v1 = try store.vault_dir.readFileAlloc(
        io,
        VAULT_FILE,
        gpa,
        .limited(types.VAULT_FILE_BYTES_MAX),
    );
    defer gpa.free(raw_v1);
    try testing.expect(std.mem.indexOf(u8, raw_v1, secret_v1) == null);

    var opened_v1 = try store.get_secret(gpa, "api_key");
    defer opened_v1.deinit(gpa);
    try testing.expectEqualStrings(secret_v1, opened_v1.slice());

    // Verify metadata defaults and absence of plaintext.
    const meta1 = try store.list_meta(gpa);
    defer free_meta_list(gpa, meta1);
    try testing.expectEqual(@as(usize, 1), meta1.len);
    try testing.expectEqualStrings("api_key", meta1[0].credential_id);
    try testing.expectEqual(types.VaultPurpose.egress_secret, meta1[0].purpose);
    try testing.expectEqual(types.OwnerKind.project, meta1[0].owner_kind);
    try testing.expectEqualStrings("proj-alpha", meta1[0].owner_id);
    try testing.expectEqual(@as(u32, 1), meta1[0].version);
    try testing.expectEqual(@as(usize, 0), meta1[0].allowed_hosts.len);
    try testing.expect(meta1[0].allowed_placements.contains(.headers_only));
    try testing.expectEqual(@as(usize, 1), meta1[0].allowed_placements.count());
    try testing.expectEqual(@as(i64, 0), meta1[0].revoked_at_ms);
    try testing.expectEqual(@as(i64, 1000), meta1[0].created_at_ms);
    try testing.expectEqual(@as(i64, 1000), meta1[0].updated_at_ms);

    // Rotate to version 2 -> version increments monotonically, fresh nonce.
    const secret_v2 = "sk_live_version_two_abcdef1234";
    const r2 = try store.put(gpa, .{
        .credential_id = "api_key",
        .purpose = .egress_secret,
        .owner_kind = .project,
        .owner_id = "proj-alpha",
        .secret = secret_v2,
        .now_ms = 2000,
    });
    try testing.expectEqual(@as(u32, 2), r2.version);

    const raw_v2 = try store.vault_dir.readFileAlloc(
        io,
        VAULT_FILE,
        gpa,
        .limited(types.VAULT_FILE_BYTES_MAX),
    );
    defer gpa.free(raw_v2);

    // Confirm distinct nonce_hex between v1 and v2.
    var rec_v1 = try load_records(&store, gpa);
    defer free_records(gpa, &rec_v1);
    const nonce_v2 = rec_v1.items[0].nonce;

    // Replay attack: bump version in v1 JSON to 2 while keeping v1 ciphertext/nonce/tag ->
    // AAD version mismatch must fail with error.AuthenticationFailed.
    const replayed = try std.mem.replaceOwned(u8, gpa, raw_v1, "\"version\":1", "\"version\":2");
    defer gpa.free(replayed);
    try testing.expect(!std.mem.eql(u8, raw_v1, replayed));
    try crypto.write_private_atomic(io, store.vault_dir, VAULT_FILE, replayed);
    var rec_rep = try load_records(&store, gpa);
    defer free_records(gpa, &rec_rep);
    try testing.expect(!std.mem.eql(u8, &rec_rep.items[0].nonce, &nonce_v2));
    try testing.expectError(error.AuthenticationFailed, store.get_secret(gpa, "api_key"));

    // Restore valid v2 file, verify unseal, then test revoke refuses get_secret.
    try crypto.write_private_atomic(io, store.vault_dir, VAULT_FILE, raw_v2);
    var opened_v2 = try store.get_secret(gpa, "api_key");
    defer opened_v2.deinit(gpa);
    try testing.expectEqualStrings(secret_v2, opened_v2.slice());

    try store.revoke(gpa, "api_key", 3000);
    try testing.expectError(error.CredentialRevoked, store.get_secret(gpa, "api_key"));

    const meta_rev = try store.list_meta(gpa);
    defer free_meta_list(gpa, meta_rev);
    try testing.expectEqual(@as(i64, 3000), meta_rev[0].revoked_at_ms);

    // Delete removes the credential cleanly.
    try store.delete(gpa, "api_key");
    try testing.expectError(error.CredentialNotFound, store.get_secret(gpa, "api_key"));
    const meta_empty = try store.list_meta(gpa);
    defer free_meta_list(gpa, meta_empty);
    try testing.expectEqual(@as(usize, 0), meta_empty.len);
}

test "vault store: vault file enforces 0600 on POSIX and fails closed on loose mode" {
    if (IS_WINDOWS) return;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const vault_path = try tmp_vault_path(io, &tmp, &path_buf);

    var store = try VaultStore.open(gpa, io, vault_path);
    defer store.deinit(gpa);

    _ = try store.put(gpa, .{
        .credential_id = "perm_cred",
        .purpose = .mcp_secret,
        .owner_kind = .global_user,
        .owner_id = "user",
        .secret = "StrongSecret#9988",
        .now_ms = 500,
    });

    const stat = try store.vault_dir.statFile(io, VAULT_FILE, .{ .follow_symlinks = false });
    const mode: u32 = @intCast(@backingInt(stat.permissions));
    try testing.expectEqual(@as(u32, 0o600), mode & 0o777);

    // Group-readable vault file must fail closed on read, list, and open.
    try store.vault_dir.setFilePermissions(io, VAULT_FILE, .fromMode(0o640), .{});
    try testing.expectError(error.InsecurePermissions, store.get_secret(gpa, "perm_cred"));
    try testing.expectError(error.InsecurePermissions, store.list_meta(gpa));
    try testing.expectError(error.InsecurePermissions, VaultStore.open(gpa, io, vault_path));

    // Symlink vault.json fails closed on read, list, and open.
    try store.vault_dir.rename(VAULT_FILE, store.vault_dir, "vault.real.json", io);
    try store.vault_dir.setFilePermissions(io, "vault.real.json", .fromMode(0o600), .{});
    try store.vault_dir.symLink(io, "vault.real.json", VAULT_FILE, .{});
    try testing.expectError(error.InvalidFileKind, store.get_secret(gpa, "perm_cred"));
    try testing.expectError(error.InvalidFileKind, store.list_meta(gpa));
    try testing.expectError(error.InvalidFileKind, VaultStore.open(gpa, io, vault_path));
}

test "vault store: unknown enum string in vault storage returns parse error" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const vault_path = try tmp_vault_path(io, &tmp, &path_buf);

    var store = try VaultStore.open(gpa, io, vault_path);
    defer store.deinit(gpa);

    _ = try store.put(gpa, .{
        .credential_id = "enum_cred",
        .purpose = .egress_secret,
        .owner_kind = .session,
        .owner_id = "sess-1",
        .secret = "StrongSecret#1122",
        .now_ms = 500,
    });

    const raw = try store.vault_dir.readFileAlloc(
        io,
        VAULT_FILE,
        gpa,
        .limited(types.VAULT_FILE_BYTES_MAX),
    );
    defer gpa.free(raw);

    const bad_purpose = try std.mem.replaceOwned(
        u8,
        gpa,
        raw,
        "\"egress_secret\"",
        "\"bogus_purpose\"",
    );
    defer gpa.free(bad_purpose);
    try crypto.write_private_atomic(io, store.vault_dir, VAULT_FILE, bad_purpose);
    try testing.expectError(error.UnknownEnumValue, store.list_meta(gpa));

    const bad_placement = try std.mem.replaceOwned(
        u8,
        gpa,
        raw,
        "\"headers_only\"",
        "\"bogus_place\"",
    );
    defer gpa.free(bad_placement);
    try crypto.write_private_atomic(io, store.vault_dir, VAULT_FILE, bad_placement);
    try testing.expectError(error.UnknownEnumValue, store.get_secret(gpa, "enum_cred"));
}
