//! Pure-Zig AES-256-GCM sealing, canonical AAD encoding, and private key file handling.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("types.zig");
const platform_secrets = @import("../platform/secrets.zig");

pub const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
pub const KEY_LEN: usize = Aes256Gcm.key_length;
pub const NONCE_LEN: usize = Aes256Gcm.nonce_length;
pub const TAG_LEN: usize = Aes256Gcm.tag_length;
pub const AAD_DOMAIN = "ymir.vault.v1";
pub const AAD_BYTES_MAX: usize = AAD_DOMAIN.len + 1 + 1 + 4 +
    types.OWNER_ID_BYTES_MAX + 4 + types.CREDENTIAL_ID_BYTES_MAX + 4;
pub const MASTER_KEY_FILE = "master.key";
pub const TEMP_ATTEMPTS_MAX: u32 = 16;

const IS_WINDOWS = builtin.os.tag == .windows;
pub const DIR_PERMISSIONS: Io.File.Permissions = if (IS_WINDOWS)
    .default_dir
else
    .fromMode(0o700);
pub const FILE_PERMISSIONS: Io.File.Permissions = if (IS_WINDOWS)
    .default_file
else
    .fromMode(0o600);

/// 256-bit master key held in memory and zeroized via `std.crypto.secureZero` on `deinit`.
pub const MasterKey = struct {
    bytes: [KEY_LEN]u8,

    pub fn deinit(key: *MasterKey) void {
        std.crypto.secureZero(u8, &key.bytes);
    }
};

/// Authenticated metadata bound into AES-256-GCM AAD.
pub const AadFields = struct {
    purpose: types.VaultPurpose,
    owner_kind: types.OwnerKind,
    owner_id: []const u8,
    credential_id: []const u8,
    version: u32,
};

/// Sealed AES-256-GCM payload with its 96-bit nonce and 128-bit authentication tag.
pub const SealedBox = struct {
    nonce: [NONCE_LEN]u8,
    tag: [TAG_LEN]u8,
    ciphertext: []u8,

    pub fn deinit(box: *SealedBox, gpa: Allocator) void {
        if (box.ciphertext.len > 0) gpa.free(box.ciphertext);
        box.* = undefined;
    }
};

pub const AadError = types.ValidationError;

pub const SealError = Allocator.Error || types.SecretError || AadError || Io.RandomSecureError;

pub const OpenError = Allocator.Error || types.SecretError || AadError || error{
    AuthenticationFailed,
};

pub const PermissionError = error{
    InsecurePermissions,
    InvalidFileKind,
    NotDir,
};

pub const DirError = PermissionError || error{
    AccessDenied,
    BadPathName,
    FileNotFound,
    IoFailed,
};

pub const FileWriteError = PermissionError || Io.RandomSecureError || error{
    BadPathName,
    TempFileFailed,
    IoFailed,
};

pub const KeyError = PermissionError || FileWriteError || error{
    InvalidKeyFile,
};

/// Canonical length-prefixed AAD binding domain, purpose, owner, credential id, and version.
pub fn encode_aad(fields: AadFields, out: *[AAD_BYTES_MAX]u8) AadError![]const u8 {
    try types.validate_owner_id(fields.owner_id);
    try types.validate_credential_id(fields.credential_id);

    var pos: usize = 0;
    @memcpy(out[pos .. pos + AAD_DOMAIN.len], AAD_DOMAIN);
    pos += AAD_DOMAIN.len;

    out[pos] = @backingInt(fields.purpose);
    pos += 1;
    out[pos] = @backingInt(fields.owner_kind);
    pos += 1;

    const owner_len: u32 = @intCast(fields.owner_id.len);
    std.mem.writeInt(u32, out[pos..][0..4], owner_len, .big);
    pos += 4;
    @memcpy(out[pos .. pos + fields.owner_id.len], fields.owner_id);
    pos += fields.owner_id.len;

    const cred_len: u32 = @intCast(fields.credential_id.len);
    std.mem.writeInt(u32, out[pos..][0..4], cred_len, .big);
    pos += 4;
    @memcpy(out[pos .. pos + fields.credential_id.len], fields.credential_id);
    pos += fields.credential_id.len;

    std.mem.writeInt(u32, out[pos..][0..4], fields.version, .big);
    pos += 4;

    assert(pos <= AAD_BYTES_MAX);
    return out[0..pos];
}

/// Seals `plaintext` under `key` with a fresh 96-bit CSPRNG nonce and strict canonical AAD.
pub fn seal(
    gpa: Allocator,
    io: Io,
    key: *const MasterKey,
    aad_fields: AadFields,
    plaintext: []const u8,
) SealError!SealedBox {
    if (plaintext.len < types.SECRET_MIN_BYTES) return error.SecretTooShort;
    if (plaintext.len > types.SECRET_MAX_BYTES) return error.SecretTooLong;

    var aad_buf: [AAD_BYTES_MAX]u8 = undefined;
    defer std.crypto.secureZero(u8, &aad_buf);
    const aad = try encode_aad(aad_fields, &aad_buf);

    var nonce: [NONCE_LEN]u8 = undefined;
    try io.randomSecure(&nonce);

    const ciphertext = try gpa.alloc(u8, plaintext.len);
    errdefer gpa.free(ciphertext);

    var tag: [TAG_LEN]u8 = undefined;
    Aes256Gcm.encrypt(ciphertext, &tag, plaintext, aad, nonce, key.bytes);
    return .{
        .nonce = nonce,
        .tag = tag,
        .ciphertext = ciphertext,
    };
}

/// Opens `ciphertext` into a zeroizing `SecretBuf`, enforcing exact canonical AAD and tag.
pub fn open(
    gpa: Allocator,
    key: *const MasterKey,
    aad_fields: AadFields,
    nonce: [NONCE_LEN]u8,
    tag: [TAG_LEN]u8,
    ciphertext: []const u8,
) OpenError!types.SecretBuf {
    if (ciphertext.len < types.SECRET_MIN_BYTES) return error.SecretTooShort;
    if (ciphertext.len > types.SECRET_MAX_BYTES) return error.SecretTooLong;

    var aad_buf: [AAD_BYTES_MAX]u8 = undefined;
    defer std.crypto.secureZero(u8, &aad_buf);
    const aad = try encode_aad(aad_fields, &aad_buf);

    var secret = try types.SecretBuf.alloc(gpa, ciphertext.len);
    errdefer secret.deinit(gpa);

    try Aes256Gcm.decrypt(secret.bytes, ciphertext, tag, aad, nonce, key.bytes);
    return secret;
}

/// Verifies that a directory stat is owner-only (`mode & 0o077 == 0`) on POSIX, matching
/// `server/src/platform/secrets.zig:private`.
pub fn check_private_dir_stat(stat: Io.File.Stat) PermissionError!void {
    if (stat.kind != .directory) return error.NotDir;
    if (IS_WINDOWS) return;
    const mode: u32 = @intCast(@backingInt(stat.permissions));
    if ((mode & 0o077) != 0) return error.InsecurePermissions;
    assert(platform_secrets.private(stat));
}

/// Verifies that a regular file stat has no group or other bits (`mode & 0o077 == 0`) on POSIX;
/// strictly implies `server/src/platform/secrets.zig:private`.
pub fn check_private_file_stat(stat: Io.File.Stat) PermissionError!void {
    if (stat.kind != .file) return error.InvalidFileKind;
    if (IS_WINDOWS) return;
    const mode: u32 = @intCast(@backingInt(stat.permissions));
    if ((mode & 0o077) != 0) return error.InsecurePermissions;
    assert(platform_secrets.private(stat));
}

/// Verifies that an opened handle matches its pre-open `lstat` kind and POSIX inode so a
/// symlink or path swap between `lstat` and `open` is rejected deterministically.
pub fn check_same_entry(expected: Io.File.Stat, actual: Io.File.Stat) PermissionError!void {
    if (expected.kind != actual.kind) return error.InvalidFileKind;
    if (!IS_WINDOWS) {
        if (expected.inode != actual.inode) return error.InvalidFileKind;
    }
}

/// Opens or creates `sub_path` under `parent` enforcing POSIX `0o700` permissions and failing
/// closed if an existing directory has group/other bits or is not a real directory.
pub fn ensure_private_dir(io: Io, parent: Io.Dir, sub_path: []const u8) DirError!Io.Dir {
    if (sub_path.len == 0 or std.mem.findScalar(u8, sub_path, 0) != null) {
        return error.BadPathName;
    }

    // [review:policy] Never treat PathAlreadyExists as newly created so pre-existing loose dirs
    // are never silently chmodded; fail closed on permissions and symlink/inode mismatches.
    const created = if (parent.createDir(io, sub_path, DIR_PERMISSIONS)) |_|
        true
    else |create_err| switch (create_err) {
        error.PathAlreadyExists => false,
        error.AccessDenied, error.PermissionDenied => blk: {
            _ = parent.statFile(io, sub_path, .{ .follow_symlinks = false }) catch {
                return error.AccessDenied;
            };
            break :blk false;
        },
        error.FileNotFound => return error.FileNotFound,
        error.NotDir => return error.NotDir,
        error.BadPathName, error.NameTooLong => return error.BadPathName,
        else => return error.IoFailed,
    };

    const expected_stat = parent.statFile(
        io,
        sub_path,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.AccessDenied,
        error.FileNotFound => return error.FileNotFound,
        error.NotDir => return error.NotDir,
        error.BadPathName, error.NameTooLong => return error.BadPathName,
        else => return error.IoFailed,
    };
    if (created) {
        if (expected_stat.kind != .directory) return error.NotDir;
    } else {
        try check_private_dir_stat(expected_stat);
    }

    var dir = parent.openDir(io, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.AccessDenied,
        error.FileNotFound => return error.FileNotFound,
        error.NotDir, error.SymLinkLoop => return error.NotDir,
        error.BadPathName, error.NameTooLong => return error.BadPathName,
        else => return error.IoFailed,
    };
    errdefer dir.close(io);

    const pre_chmod_stat = dir.stat(io) catch return error.IoFailed;
    try check_same_entry(expected_stat, pre_chmod_stat);

    if (created and !IS_WINDOWS) {
        dir.setPermissions(io, DIR_PERMISSIONS) catch return error.IoFailed;
    }
    const fd_stat = if (created and !IS_WINDOWS)
        dir.stat(io) catch return error.IoFailed
    else
        pre_chmod_stat;
    try check_same_entry(expected_stat, fd_stat);
    try check_private_dir_stat(fd_stat);
    return dir;
}

/// Atomically writes `data` to `leaf` inside `dir` with POSIX `0o600` temp file, fsync, and
/// rename, failing closed if `dir` or an existing `leaf` has insecure permissions or is a link.
pub fn write_private_atomic(
    io: Io,
    dir: Io.Dir,
    leaf: []const u8,
    data: []const u8,
) FileWriteError!void {
    if (!valid_leaf(leaf)) return error.BadPathName;

    const dir_stat = dir.stat(io) catch return error.IoFailed;
    try check_private_dir_stat(dir_stat);

    try check_existing_leaf(io, dir, leaf);

    var name_buf: [32]u8 = undefined;
    var tmp_name: []const u8 = "";
    var tmp_file: ?Io.File = null;
    for (0..TEMP_ATTEMPTS_MAX) |_| {
        var rand_bytes: [8]u8 = undefined;
        try io.randomSecure(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const candidate = std.fmt.bufPrint(&name_buf, ".ymir-v-{s}", .{hex}) catch unreachable;
        const created = dir.createFile(io, candidate, .{
            .exclusive = true,
            .truncate = true,
            .permissions = FILE_PERMISSIONS,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.IoFailed,
        };
        tmp_name = candidate;
        tmp_file = created;
        break;
    }
    const opened = tmp_file orelse return error.TempFileFailed;

    var tmp_live = true;
    defer if (tmp_live) {
        dir.deleteFile(io, tmp_name) catch |err| {
            std.log.warn("vault: temp file cleanup failed: {t}", .{err});
        };
    };

    {
        var open_now = true;
        defer if (open_now) opened.close(io);
        if (!IS_WINDOWS) {
            opened.setPermissions(io, FILE_PERMISSIONS) catch return error.IoFailed;
        }
        opened.writeStreamingAll(io, data) catch return error.IoFailed;
        opened.sync(io) catch return error.IoFailed;
        opened.close(io);
        open_now = false;
    }

    try check_existing_leaf(io, dir, leaf);
    dir.rename(tmp_name, dir, leaf, io) catch return error.IoFailed;
    tmp_live = false;
}

/// Loads the 256-bit local master key from `vault_dir/master.key` or creates one with `0o600`
/// permissions; fails closed on group/other permissions, symlinks, or invalid length.
pub fn load_or_create_master_key(io: Io, vault_dir: Io.Dir) KeyError!MasterKey {
    const dir_stat = vault_dir.stat(io) catch return error.IoFailed;
    try check_private_dir_stat(dir_stat);

    if (vault_dir.statFile(io, MASTER_KEY_FILE, .{ .follow_symlinks = false })) |stat| {
        try check_private_file_stat(stat);
        const file = vault_dir.openFile(io, MASTER_KEY_FILE, .{
            .mode = .read_only,
            .follow_symlinks = false,
        }) catch |open_err| switch (open_err) {
            error.SymLinkLoop => return error.InvalidFileKind,
            else => return error.IoFailed,
        };
        defer file.close(io);

        const fd_stat = file.stat(io) catch return error.IoFailed;
        try check_same_entry(stat, fd_stat);
        try check_private_file_stat(fd_stat);
        if (fd_stat.size != KEY_LEN) return error.InvalidKeyFile;

        var raw: [KEY_LEN + 1]u8 = undefined;
        defer std.crypto.secureZero(u8, &raw);
        const n = file.readPositionalAll(io, &raw, 0) catch return error.IoFailed;
        if (n != KEY_LEN) return error.InvalidKeyFile;

        var key: MasterKey = .{ .bytes = undefined };
        @memcpy(&key.bytes, raw[0..KEY_LEN]);
        return key;
    } else |err| switch (err) {
        error.FileNotFound => {
            var key: MasterKey = .{ .bytes = undefined };
            errdefer key.deinit();
            try io.randomSecure(&key.bytes);
            try write_private_atomic(io, vault_dir, MASTER_KEY_FILE, &key.bytes);
            return key;
        },
        else => return error.IoFailed,
    }
}

fn check_existing_leaf(io: Io, dir: Io.Dir, leaf: []const u8) FileWriteError!void {
    if (dir.statFile(io, leaf, .{ .follow_symlinks = false })) |stat| {
        try check_private_file_stat(stat);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.IoFailed,
    }
}

fn valid_leaf(leaf: []const u8) bool {
    if (leaf.len == 0) return false;
    if (leaf.len == 1 and leaf[0] == '.') return false;
    if (leaf.len == 2 and leaf[0] == '.' and leaf[1] == '.') return false;
    for (leaf) |byte| {
        if (byte == 0 or byte == '/' or byte == '\\') return false;
    }
    return true;
}

const testing = std.testing;

test "vault crypto: seal/open round-trip and AAD/ciphertext/tag tamper rejection" {
    const gpa = testing.allocator;
    const io = testing.io;
    var key: MasterKey = .{ .bytes = @splat(0x42) };
    defer key.deinit();

    const base_aad: AadFields = .{
        .purpose = .egress_secret,
        .owner_kind = .project,
        .owner_id = "proj-123",
        .credential_id = "github_token",
        .version = 1,
    };
    const secret = "ghp_0123456789abcdef0123456789abcdef";

    var box = try seal(gpa, io, &key, base_aad, secret);
    defer box.deinit(gpa);

    var opened = try open(gpa, &key, base_aad, box.nonce, box.tag, box.ciphertext);
    defer opened.deinit(gpa);
    try testing.expectEqualStrings(secret, opened.slice());

    // Mutate each AAD field one at a time -> AuthenticationFailed.
    var bad_purpose = base_aad;
    bad_purpose.purpose = .mcp_secret;
    try testing.expectError(
        error.AuthenticationFailed,
        open(gpa, &key, bad_purpose, box.nonce, box.tag, box.ciphertext),
    );

    var bad_owner_kind = base_aad;
    bad_owner_kind.owner_kind = .session;
    try testing.expectError(
        error.AuthenticationFailed,
        open(gpa, &key, bad_owner_kind, box.nonce, box.tag, box.ciphertext),
    );

    var bad_owner_id = base_aad;
    bad_owner_id.owner_id = "proj-999";
    try testing.expectError(
        error.AuthenticationFailed,
        open(gpa, &key, bad_owner_id, box.nonce, box.tag, box.ciphertext),
    );

    var bad_cred_id = base_aad;
    bad_cred_id.credential_id = "other_token";
    try testing.expectError(
        error.AuthenticationFailed,
        open(gpa, &key, bad_cred_id, box.nonce, box.tag, box.ciphertext),
    );

    var bad_version = base_aad;
    bad_version.version = 2;
    try testing.expectError(
        error.AuthenticationFailed,
        open(gpa, &key, bad_version, box.nonce, box.tag, box.ciphertext),
    );

    // Mutate one ciphertext byte -> AuthenticationFailed.
    var bad_ct = try gpa.dupe(u8, box.ciphertext);
    defer gpa.free(bad_ct);
    bad_ct[0] ^= 0x01;
    try testing.expectError(
        error.AuthenticationFailed,
        open(gpa, &key, base_aad, box.nonce, box.tag, bad_ct),
    );

    // Mutate one tag byte -> AuthenticationFailed.
    var bad_tag = box.tag;
    bad_tag[TAG_LEN - 1] ^= 0x80;
    try testing.expectError(
        error.AuthenticationFailed,
        open(gpa, &key, base_aad, box.nonce, bad_tag, box.ciphertext),
    );
}

test "vault crypto: repeated seals produce distinct nonces" {
    const gpa = testing.allocator;
    const io = testing.io;
    var key: MasterKey = .{ .bytes = @splat(0x24) };
    defer key.deinit();

    const aad: AadFields = .{
        .purpose = .provider_secret,
        .owner_kind = .global_user,
        .owner_id = "user",
        .credential_id = "provider_key",
        .version = 1,
    };
    const secret = "sk-ant-secret-value-123456";

    var first = try seal(gpa, io, &key, aad, secret);
    defer first.deinit(gpa);
    var second = try seal(gpa, io, &key, aad, secret);
    defer second.deinit(gpa);

    try testing.expect(!std.mem.eql(u8, &first.nonce, &second.nonce));
}

test "vault crypto: MasterKey.deinit zeroes key bytes" {
    var key: MasterKey = .{ .bytes = @splat(0x7a) };
    key.deinit();
    for (key.bytes) |byte| {
        try testing.expectEqual(@as(u8, 0), byte);
    }
}

test "vault crypto: dir and key file enforce 0700/0600 and reject group/other bits" {
    if (IS_WINDOWS) return;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = try ensure_private_dir(io, tmp.dir, "vault");
    defer dir.close(io);
    const dir_stat = try dir.stat(io);
    const dir_mode: u32 = @intCast(@backingInt(dir_stat.permissions));
    try testing.expectEqual(@as(u32, 0o700), dir_mode & 0o777);

    var key = try load_or_create_master_key(io, dir);
    defer key.deinit();
    const key_stat = try dir.statFile(io, MASTER_KEY_FILE, .{ .follow_symlinks = false });
    const key_mode: u32 = @intCast(@backingInt(key_stat.permissions));
    try testing.expectEqual(@as(u32, 0o600), key_mode & 0o777);

    // Reloading the same key succeeds and matches.
    var reloaded = try load_or_create_master_key(io, dir);
    defer reloaded.deinit();
    try testing.expectEqualSlices(u8, &key.bytes, &reloaded.bytes);

    // Loosen key file permissions -> fail closed.
    try dir.setFilePermissions(io, MASTER_KEY_FILE, .fromMode(0o640), .{});
    try testing.expectError(error.InsecurePermissions, load_or_create_master_key(io, dir));

    // Loosen directory permissions -> fail closed.
    try dir.setFilePermissions(io, MASTER_KEY_FILE, .fromMode(0o600), .{});
    try dir.setPermissions(io, .fromMode(0o755));
    try testing.expectError(error.InsecurePermissions, load_or_create_master_key(io, dir));
    try testing.expectError(error.InsecurePermissions, ensure_private_dir(io, tmp.dir, "vault"));
}

test "vault crypto: PathAlreadyExists loose dir fails closed without chmod" {
    if (IS_WINDOWS) return;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "loose_vault", .fromMode(0o755));
    var loose_dir = try tmp.dir.openDir(io, "loose_vault", .{ .follow_symlinks = false });
    defer loose_dir.close(io);
    try loose_dir.setPermissions(io, .fromMode(0o755));

    try testing.expectError(
        error.InsecurePermissions,
        ensure_private_dir(io, tmp.dir, "loose_vault"),
    );

    // Permissions on disk must remain untouched (0o755), proving no silent chmod occurred.
    const after_stat = try tmp.dir.statFile(io, "loose_vault", .{ .follow_symlinks = false });
    const after_mode: u32 = @intCast(@backingInt(after_stat.permissions));
    try testing.expectEqual(@as(u32, 0o755), after_mode & 0o777);
}

test "vault crypto: symlink and inode mismatch fail closed" {
    if (IS_WINDOWS) return;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Symlink vault directory fails closed.
    var real_dir = try ensure_private_dir(io, tmp.dir, "real_vault");
    defer real_dir.close(io);
    try tmp.dir.symLink(io, "real_vault", "link_vault", .{ .is_directory = true });
    try testing.expectError(error.NotDir, ensure_private_dir(io, tmp.dir, "link_vault"));

    // Symlink master.key fails closed.
    var key = try load_or_create_master_key(io, real_dir);
    defer key.deinit();
    var link_key_dir = try ensure_private_dir(io, tmp.dir, "link_key_vault");
    defer link_key_dir.close(io);
    try link_key_dir.symLink(io, "../real_vault/master.key", MASTER_KEY_FILE, .{});
    try testing.expectError(error.InvalidFileKind, load_or_create_master_key(io, link_key_dir));

    // Inode mismatch between lstat and fstat fails closed deterministically.
    const stat_a = try real_dir.statFile(io, MASTER_KEY_FILE, .{ .follow_symlinks = false });
    var stat_b = stat_a;
    stat_b.inode +%= 1;
    try check_same_entry(stat_a, stat_a);
    try testing.expectError(error.InvalidFileKind, check_same_entry(stat_a, stat_b));

    var stat_wrong_kind = stat_a;
    stat_wrong_kind.kind = .sym_link;
    try testing.expectError(error.InvalidFileKind, check_same_entry(stat_a, stat_wrong_kind));
}
