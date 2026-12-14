//! Secret masking of tool results. Known key shapes and known values become `[secret: KIND]`
//! before a result reaches the provider, the session and the event log, and one line at the end
//! says how many. A shape needs its prefix (or a secret's name before `=` or `:`) at a word start
//! and a value with letters and digits, so git hashes, UUIDs, base64 blobs and long ids stay as
//! they are. Only the value is replaced: a name, `=`, a quote or `Bearer ` before it stays.
//!
//! Live output uses `stream`: the tail that may still grow into a secret is held back (its start
//! is `cut`), and the bytes before `from` are look-behind only.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// A known value shorter than this is not added: it would mask common words.
pub const KNOWN_MIN: usize = 8;
/// The most known values (with their base64 forms); more are not added.
pub const KNOWN_MAX: usize = 4096;
/// A live tail held past this many bytes goes as it is (a PEM block's size).
pub const STREAM_HOLD_MAX: usize = 16 << 10;
/// The bytes before a chunk that `FileMask` keeps as look-behind: a secret's name and its sign
/// before a value, or the byte before a prefix that makes it a word start.
pub const LOOK_BEHIND: usize = 96;
/// Bytes per 4 base64 characters: the offsets a value may have inside a longer encoded text.
const BASE64_GROUP: usize = 3;
/// The value characters after a secret's name, besides the key characters.
const ASSIGNED_EXTRA = "+/=.~!@#$%^&*";
/// The fewest value characters after a secret's name.
const ASSIGNED_MIN: usize = 12;
/// The token characters after `Bearer `, besides the key characters.
const BEARER_EXTRA = "._~+/=";
/// The fewest token characters after `Bearer `.
const BEARER_MIN: usize = 20;
/// The fewest key characters of each JWT part.
const JWT_PART_MIN: usize = 10;
/// The length of an AWS access key id with its prefix.
const AWS_LEN: usize = 20;
const DASHES = "-----";
const PEM_BEGIN = DASHES ++ "BEGIN ";
const PEM_END = DASHES ++ "END ";
const PEM_PRIVATE = "PRIVATE KEY" ++ DASHES;

/// The kinds of the shapes; a known value names its own kind.
pub const Kind = enum {
    anthropic_key,
    openai_key,
    xai_key,
    groq_key,
    google_key,
    github_token,
    gitlab_token,
    slack_token,
    aws_access_key,
    jwt,
    bearer_token,
    private_key,
    password,
    secret,
    token,
    api_key,
    access_key,
    secret_key,
    aws_secret,
};

const Prefix = struct {
    prefix: []const u8,
    kind: Kind,
    /// The fewest key characters after the prefix.
    min: u8,
};

/// The first prefix in this order that matches decides; when its run fails, there is no secret
/// at that byte (`sk-ant-` comes before `sk-`).
const PREFIXES = [_]Prefix{
    .{ .prefix = "sk-ant-", .kind = .anthropic_key, .min = 20 },
    .{ .prefix = "sk-", .kind = .openai_key, .min = 20 },
    .{ .prefix = "xai-", .kind = .xai_key, .min = 20 },
    .{ .prefix = "gsk_", .kind = .groq_key, .min = 20 },
    .{ .prefix = "AIza", .kind = .google_key, .min = 30 },
    .{ .prefix = "ghp_", .kind = .github_token, .min = 20 },
    .{ .prefix = "gho_", .kind = .github_token, .min = 20 },
    .{ .prefix = "ghu_", .kind = .github_token, .min = 20 },
    .{ .prefix = "ghs_", .kind = .github_token, .min = 20 },
    .{ .prefix = "ghr_", .kind = .github_token, .min = 20 },
    .{ .prefix = "github_pat_", .kind = .github_token, .min = 20 },
    .{ .prefix = "glpat-", .kind = .gitlab_token, .min = 20 },
    .{ .prefix = "xoxb-", .kind = .slack_token, .min = 10 },
    .{ .prefix = "xoxp-", .kind = .slack_token, .min = 10 },
    .{ .prefix = "xoxa-", .kind = .slack_token, .min = 10 },
    .{ .prefix = "xoxr-", .kind = .slack_token, .min = 10 },
    .{ .prefix = "xoxs-", .kind = .slack_token, .min = 10 },
    .{ .prefix = "xapp-", .kind = .slack_token, .min = 10 },
};

/// The bytes a prefix of `PREFIXES` starts with.
const PREFIX_FIRST: [256]bool = first: {
    var first: [256]bool = @splat(false);
    for (PREFIXES) |p| first[p.prefix[0]] = true;
    break :first first;
};

const Name = struct {
    /// The last word of a secret's name, in lower case with `_` for `-`.
    suffix: []const u8,
    kind: Kind,
};

/// The names of secrets: a name that ends in one of these words.
const NAMES = [_]Name{
    .{ .suffix = "password", .kind = .password },
    .{ .suffix = "passwd", .kind = .password },
    .{ .suffix = "secret", .kind = .secret },
    .{ .suffix = "token", .kind = .token },
    .{ .suffix = "api_key", .kind = .api_key },
    .{ .suffix = "apikey", .kind = .api_key },
    .{ .suffix = "access_key", .kind = .access_key },
    .{ .suffix = "secret_key", .kind = .secret_key },
    .{ .suffix = "private_key", .kind = .private_key },
};

/// How a live tail after a prefix may still grow.
const Rule = enum { run, jwt, aws };
const Open = struct { prefix: []const u8, rule: Rule };

/// The other shape starts a live tail may hold.
const OPEN_OTHERS = [_]Open{
    .{ .prefix = "eyJ", .rule = .jwt },
    .{ .prefix = "AKIA", .rule = .aws },
    .{ .prefix = "ASIA", .rule = .aws },
    .{ .prefix = "Bearer ", .rule = .run },
    .{ .prefix = "bearer ", .rule = .run },
    .{ .prefix = PEM_BEGIN, .rule = .run },
};

/// The variable names whose values are secret (any case).
const ENV_WORDS = [_][]const u8{ "TOKEN", "SECRET", "KEY", "PASSWORD" };
/// The most lines of an env file that are read; the lines after it give no values.
pub const ENV_LINES_MAX: usize = 4096;
/// Header line marking a DPAPI-protected env file written on Windows.
pub const ENV_FILE_PROTECTED_HEADER = "# ymir-env-dpapi-v1\n";
const ENV_FILE_PROTECTED_HEADER_CRLF = "# ymir-env-dpapi-v1\r\n";

/// Storage representation of a secret env file.
pub const EnvStorage = enum {
    plain,
    dpapi_v1,
};

pub const EnvFileError = error{
    OutOfMemory,
    FileSystem,
    AccessDenied,
    InvalidFormat,
    ProtectionFailed,
    UnsupportedProtection,
};
/// The most bytes of a granted secret file that gives tokens; a larger file gives none.
pub const GRANTED_FILE_MAX: usize = 64 << 10;
/// The fewest bytes of a granted secret file's token.
const GRANTED_TOKEN_MIN: usize = 16;
/// The bytes that split a granted secret file into tokens.
const GRANTED_SEPARATORS = " \t\r\n=:\"',;";
/// The token characters of a granted secret file, besides the key characters.
const GRANTED_EXTRA = "+/=.~";
/// The kind of a granted secret file's token.
const GRANTED_KIND = "granted_secret";

/// Builds the known values again from their sources. The native agent runs it before each batch
/// of tool calls and the Claude backend before each line of tool results, so a grant or a
/// changed env file counts from the next batch on.
pub const Refresh = struct {
    context: ?*anyopaque = null,
    refresh_fn: ?*const fn (context: ?*anyopaque) void = null,

    pub const none: Refresh = .{};

    pub fn run(refresh: Refresh) void {
        const refresh_fn = refresh.refresh_fn orelse return;
        refresh_fn(refresh.context);
    }
};

/// Values ymir knows to be secret (env keys and their base64 forms), masked wherever they are,
/// the longest first. The texts are owned by the gpa of `add`.
pub const Known = struct {
    items: std.ArrayList(Value) = .empty,
    /// The bytes a value starts with.
    first: [256]bool = @splat(false),
    /// Set: `swap` may change the values while other threads mask, so each mask holds `lock`
    /// shared. Null: the values do not change after the sort.
    io: ?std.Io = null,
    lock: std.Io.RwLock = .init,

    pub const Value = struct { value: []const u8, kind: []const u8 };

    pub fn deinit(known: *Known, gpa: Allocator) void {
        for (known.items.items) |item| {
            gpa.free(item.value);
            gpa.free(item.kind);
        }
        known.items.deinit(gpa);
        known.* = undefined;
    }

    /// Adds `value` under `kind`, and its base64 forms (standard and URL-safe) at the 3 byte
    /// offsets it may have inside a longer encoded text under `<kind>_base64`. A short or repeated
    /// value is skipped. Call `sort` after the last add.
    pub fn add(
        known: *Known,
        gpa: Allocator,
        value: []const u8,
        kind: []const u8,
    ) Allocator.Error!void {
        if (!try known.add_one(gpa, value, kind)) return;
        const kind_base64 = try std.mem.concat(gpa, u8, &.{ kind, "_base64" });
        defer gpa.free(kind_base64);
        const data = try gpa.alloc(u8, BASE64_GROUP - 1 + value.len);
        defer gpa.free(data);
        const encoder = std.base64.standard.Encoder;
        const encoded = try gpa.alloc(u8, encoder.calcSize(data.len));
        defer gpa.free(encoded);
        for (0..BASE64_GROUP) |shift| {
            const shifted = data[0 .. shift + value.len];
            @memset(shifted[0..shift], 0);
            @memcpy(shifted[shift..], value);
            _ = encoder.encode(encoded, shifted);
            // Only the characters the value alone decides, not the ones it shares with the
            // bytes around it.
            const form = encoded[@divFloor(
                shift * 8 + 5,
                6,
            )..@divFloor((shift + value.len) * 8, 6)];
            _ = try known.add_one(gpa, form, kind_base64);
            for (form) |*c| c.* = switch (c.*) {
                '+' => '-',
                '/' => '_',
                else => c.*,
            };
            _ = try known.add_one(gpa, form, kind_base64);
        }
    }

    /// Adds one value; false when it is short, repeated or past `KNOWN_MAX`.
    fn add_one(
        known: *Known,
        gpa: Allocator,
        value: []const u8,
        kind: []const u8,
    ) Allocator.Error!bool {
        if (value.len < KNOWN_MIN) return false;
        if (known.items.items.len >= KNOWN_MAX) return false;
        for (known.items.items) |item| if (std.mem.eql(u8, item.value, value)) return false;
        const owned_value = try gpa.dupe(u8, value);
        errdefer gpa.free(owned_value);
        const owned_kind = try gpa.dupe(u8, kind);
        errdefer gpa.free(owned_kind);
        try known.items.append(gpa, .{ .value = owned_value, .kind = owned_kind });
        known.first[value[0]] = true;
        return true;
    }

    /// The longest first, so a value inside a longer one does not cut it.
    pub fn sort(known: *Known) void {
        std.mem.sort(Value, known.items.items, {}, longer);
    }

    fn longer(_: void, a: Value, b: Value) bool {
        return a.value.len > b.value.len;
    }

    /// Puts the values of `fresh` (sorted) in place of the current ones and frees the old ones.
    /// A mask on another thread sees one set or the other, whole.
    pub fn swap(known: *Known, gpa: Allocator, fresh: Known) void {
        assert(fresh.io == null);
        var old = fresh;
        if (known.io) |io| known.lock.lockUncancelable(io);
        std.mem.swap(std.ArrayList(Value), &known.items, &old.items);
        std.mem.swap([256]bool, &known.first, &old.first);
        if (known.io) |io| known.lock.unlock(io);
        old.deinit(gpa);
    }

    fn hold(known: ?*Known) void {
        const set = known orelse return;
        const io = set.io orelse return;
        set.lock.lockSharedUncancelable(io);
    }

    fn release(known: ?*Known) void {
        const set = known orelse return;
        const io = set.io orelse return;
        set.lock.unlockShared(io);
    }

    /// The values of the variables whose name holds TOKEN, SECRET, KEY or PASSWORD (any case),
    /// when the value is worth masking; the kind is the name in lower case. Sorted.
    pub fn of_environ(gpa: Allocator, map: *const std.process.Environ.Map) Allocator.Error!Known {
        var known: Known = .{};
        errdefer known.deinit(gpa);
        try known.add_environ(gpa, map.keys(), map.values());
        known.sort();
        return known;
    }

    /// The variables of `names` and `values` (one pair per index) as `of_environ` picks them.
    pub fn add_environ(
        known: *Known,
        gpa: Allocator,
        names: []const []const u8,
        values: []const []const u8,
    ) Allocator.Error!void {
        assert(names.len == values.len);
        for (names, values) |name, value| {
            if (!env_name(name) or !known_value(value)) continue;
            try known.add_named(gpa, name, value);
        }
    }

    /// The variables of ymir's env file `text` as `of_environ` picks them. Transparently
    /// decodes DPAPI-protected env files on Windows. A plain line is `NAME=value`, with an
    /// optional `export ` before it and one pair of quotes around the value; a blank line, a `#`
    /// comment or a line with no `=` gives nothing.
    pub fn add_env_text(known: *Known, gpa: Allocator, text: []const u8) Allocator.Error!void {
        switch (detect_env_storage(text)) {
            .plain => try known.add_env_lines(gpa, text),
            .dpapi_v1 => {
                const plain = unprotect_env_bytes(gpa, text) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidFormat,
                    error.ProtectionFailed,
                    error.UnsupportedProtection,
                    => return,
                };
                defer {
                    std.crypto.secureZero(u8, plain);
                    gpa.free(plain);
                }
                try known.add_env_lines(gpa, plain);
            },
        }
    }

    /// Reads an env file from `path` (transparently decrypting protected Windows files), loads
    /// its secret entries, and wipes the decrypted buffer before returning.
    pub fn add_env_file(
        known: *Known,
        gpa: Allocator,
        io: std.Io,
        path: []const u8,
        max_bytes: usize,
    ) EnvFileError!void {
        const plain = try read_env_file(gpa, io, path, max_bytes);
        defer {
            std.crypto.secureZero(u8, plain);
            gpa.free(plain);
        }
        try known.add_env_lines(gpa, plain);
    }

    fn add_env_lines(known: *Known, gpa: Allocator, text: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var count: usize = 0;
        while (lines.next()) |line| : (count += 1) {
            if (count == ENV_LINES_MAX) break;
            const entry = env_entry(line) orelse continue;
            if (!env_name(entry.name) or !known_value(entry.value)) continue;
            try known.add_named(gpa, entry.name, entry.value);
        }
    }

    /// The `secrets` setting (an object of names and values): each string value under its name
    /// in lower case. The user named them secret, so only the length rule of `add` applies. A
    /// text that is not a JSON object gives nothing.
    pub fn add_setting(
        known: *Known,
        gpa: Allocator,
        scratch: Allocator,
        json: []const u8,
    ) Allocator.Error!void {
        const root = std.json.parseFromSliceLeaky(
            std.json.Value,
            scratch,
            json,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (root != .object) return;
        for (root.object.keys(), root.object.values()) |name, value| {
            if (value != .string) continue;
            try known.add_named(gpa, name, value.string);
        }
    }

    /// The tokens of a granted secret file's `bytes`, split at GRANTED_SEPARATORS: 16 or more
    /// bytes, not a path, only key characters and GRANTED_EXTRA, with a letter and a digit.
    pub fn add_file_tokens(known: *Known, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        var tokens = std.mem.tokenizeAny(u8, bytes, GRANTED_SEPARATORS);
        while (tokens.next()) |token| {
            if (granted_token(token)) try known.add(gpa, token, GRANTED_KIND);
        }
    }

    fn add_named(
        known: *Known,
        gpa: Allocator,
        name: []const u8,
        value: []const u8,
    ) Allocator.Error!void {
        const kind = try std.ascii.allocLowerString(gpa, name);
        defer gpa.free(kind);
        try known.add(gpa, value, kind);
    }
};

pub const EnvEntry = struct { name: []const u8, value: []const u8 };

/// One `NAME=value` line of an env file; null: a blank line, a comment or no `=`.
pub fn env_entry(line: []const u8) ?EnvEntry {
    var rest = std.mem.trim(u8, line, " \t\r");
    if (rest.len == 0 or rest[0] == '#') return null;
    if (std.mem.startsWith(u8, rest, "export "))
        rest = std.mem.trimStart(u8, rest["export ".len..], " \t");
    const name, const raw = std.mem.cutScalar(u8, rest, '=') orelse return null;
    const key = std.mem.trimEnd(u8, name, " \t");
    if (key.len == 0) return null;
    var value = std.mem.trimStart(u8, raw, " \t");
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and
        value[value.len - 1] == value[0])
        value = value[1 .. value.len - 1];
    return .{ .name = key, .value = value };
}

var env_tmp_seq: std.atomic.Value(u64) = .init(0);

/// Detects whether raw env-file bytes are plain text or DPAPI-protected.
pub fn detect_env_storage(bytes: []const u8) EnvStorage {
    if (std.mem.startsWith(u8, bytes, ENV_FILE_PROTECTED_HEADER) or
        std.mem.startsWith(u8, bytes, ENV_FILE_PROTECTED_HEADER_CRLF))
    {
        return .dpapi_v1;
    }
    return .plain;
}

/// Formats `ciphertext` into the versioned protected env-file envelope.
pub fn encode_protected_envelope(
    allocator: Allocator,
    ciphertext: []const u8,
) Allocator.Error![]u8 {
    const encoded_len = std.base64.standard.Encoder.calcSize(ciphertext.len);
    const out = try allocator.alloc(u8, ENV_FILE_PROTECTED_HEADER.len + encoded_len + 1);
    @memcpy(out[0..ENV_FILE_PROTECTED_HEADER.len], ENV_FILE_PROTECTED_HEADER);
    _ = std.base64.standard.Encoder.encode(
        out[ENV_FILE_PROTECTED_HEADER.len..][0..encoded_len],
        ciphertext,
    );
    out[out.len - 1] = '\n';
    return out;
}

/// Extracts raw ciphertext bytes from a versioned protected env-file envelope.
pub fn decode_protected_envelope(
    allocator: Allocator,
    raw: []const u8,
) (Allocator.Error || error{InvalidFormat})![]u8 {
    const body_raw = if (std.mem.startsWith(u8, raw, ENV_FILE_PROTECTED_HEADER))
        raw[ENV_FILE_PROTECTED_HEADER.len..]
    else if (std.mem.startsWith(u8, raw, ENV_FILE_PROTECTED_HEADER_CRLF))
        raw[ENV_FILE_PROTECTED_HEADER_CRLF.len..]
    else
        return error.InvalidFormat;
    const body = std.mem.trim(u8, body_raw, " \t\r\n");
    if (body.len == 0) return error.InvalidFormat;
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(body) catch
        return error.InvalidFormat;
    const out = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(out);
    std.base64.standard.Decoder.decode(out, body) catch return error.InvalidFormat;
    return out;
}

/// Encodes `plaintext` for on-disk env storage: DPAPI-encrypted envelope on Windows, plain copy
/// on POSIX (where file permissions enforce `0o600` owner-only access).
pub fn protect_env_bytes(
    allocator: Allocator,
    plaintext: []const u8,
) (Allocator.Error || error{ProtectionFailed})![]u8 {
    if (builtin.os.tag == .windows) {
        const cipher = try win_env.dpapi_protect(allocator, plaintext);
        defer {
            std.crypto.secureZero(u8, cipher);
            allocator.free(cipher);
        }
        return encode_protected_envelope(allocator, cipher);
    }
    return allocator.dupe(u8, plaintext);
}

/// Decodes raw env-file bytes back to plaintext, transparently handling plain and protected forms.
pub fn unprotect_env_bytes(
    allocator: Allocator,
    raw: []const u8,
) (Allocator.Error || error{ InvalidFormat, ProtectionFailed, UnsupportedProtection })![]u8 {
    switch (detect_env_storage(raw)) {
        .plain => return allocator.dupe(u8, raw),
        .dpapi_v1 => {
            const cipher = try decode_protected_envelope(allocator, raw);
            defer {
                std.crypto.secureZero(u8, cipher);
                allocator.free(cipher);
            }
            if (builtin.os.tag == .windows) {
                return win_env.dpapi_unprotect(allocator, cipher);
            }
            return error.UnsupportedProtection;
        },
    }
}

/// Writes a secret env file atomically with platform-hardened storage:
/// - Windows: DPAPI current-user encryption plus a protected user-only DACL
///   (`D:P(A;;FA;;;<user SID>)`) on the created file before atomic replacement.
/// - POSIX: exclusive temporary file created with mode `0o600` and renamed atomically.
pub fn write_env_file(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    plaintext: []const u8,
) EnvFileError!void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |folder| {
        if (folder.len > 0) cwd.createDirPath(io, folder) catch return error.FileSystem;
    }
    const payload = protect_env_bytes(allocator, plaintext) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ProtectionFailed => return error.ProtectionFailed,
    };
    defer {
        std.crypto.secureZero(u8, payload);
        allocator.free(payload);
    }
    const folder = std.fs.path.dirname(path) orelse ".";
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    const seq = env_tmp_seq.fetchAdd(1, .monotonic);
    const tmp_path = try std.fmt.allocPrint(
        allocator,
        "{s}/.ymir-secret-env-{d}-{d}-{d}.tmp",
        .{ folder, env_process_id(), now, seq },
    );
    defer allocator.free(tmp_path);

    if (builtin.os.tag == .windows) {
        try win_env.write_private_atomic(io, tmp_path, path, payload);
        return;
    }

    const file = cwd.createFile(io, tmp_path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch |err| return switch (err) {
        error.AccessDenied => error.AccessDenied,
        else => error.FileSystem,
    };
    errdefer cwd.deleteFile(io, tmp_path) catch |err| std.log.warn(
        "secret_mask: failed to remove temporary env file: {t}",
        .{err},
    );
    {
        defer file.close(io);
        file.writeStreamingAll(io, payload) catch return error.FileSystem;
    }
    cwd.rename(tmp_path, cwd, path, io) catch |err| return switch (err) {
        error.AccessDenied => error.AccessDenied,
        else => error.FileSystem,
    };
}

/// Reads an env file up to `max_bytes` and transparently returns its plaintext contents.
pub fn read_env_file(
    allocator: Allocator,
    io: std.Io,
    path: []const u8,
    max_bytes: usize,
) EnvFileError![]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(max_bytes),
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied => error.AccessDenied,
        else => error.FileSystem,
    };
    defer {
        std.crypto.secureZero(u8, raw);
        allocator.free(raw);
    }
    return unprotect_env_bytes(allocator, raw);
}

fn env_process_id() u32 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return @intCast(std.c.getpid());
}

const win_env = if (builtin.os.tag == .windows) struct {
    const win32 = @import("../loop/win32.zig");
    const named_pipe = @import("../loop/named_pipe.zig");

    const PATH_UNITS_MAX: usize = 32767;
    const CRYPTPROTECT_UI_FORBIDDEN: win32.DWORD = 0x1;
    const CREATE_NEW: win32.DWORD = 1;
    const FILE_ATTRIBUTE_NORMAL: win32.DWORD = 0x80;
    const MOVEFILE_REPLACE_EXISTING: win32.DWORD = 0x1;

    const DataBlob = extern struct {
        cbData: win32.DWORD,
        pbData: ?[*]u8,
    };

    extern "crypt32" fn CryptProtectData(
        pDataIn: *const DataBlob,
        szDataDescr: ?[*:0]const win32.WCHAR,
        pOptionalEntropy: ?*const DataBlob,
        pvReserved: ?*anyopaque,
        pPromptStruct: ?*anyopaque,
        dwFlags: win32.DWORD,
        pDataOut: *DataBlob,
    ) callconv(.winapi) win32.BOOL;

    extern "crypt32" fn CryptUnprotectData(
        pDataIn: *const DataBlob,
        ppszDataDescr: ?*?[*:0]win32.WCHAR,
        pOptionalEntropy: ?*const DataBlob,
        pvReserved: ?*anyopaque,
        pPromptStruct: ?*anyopaque,
        dwFlags: win32.DWORD,
        pDataOut: *DataBlob,
    ) callconv(.winapi) win32.BOOL;

    extern "kernel32" fn MoveFileExW(
        lpExistingFileName: [*:0]const win32.WCHAR,
        lpNewFileName: [*:0]const win32.WCHAR,
        dwFlags: win32.DWORD,
    ) callconv(.winapi) win32.BOOL;

    fn dpapi_protect(
        allocator: Allocator,
        plaintext: []const u8,
    ) (Allocator.Error || error{ProtectionFailed})![]u8 {
        if (plaintext.len > std.math.maxInt(win32.DWORD)) return error.ProtectionFailed;
        var empty: [1]u8 = .{0};
        const in_blob: DataBlob = .{
            .cbData = @intCast(plaintext.len),
            .pbData = if (plaintext.len == 0) &empty else @constCast(plaintext.ptr),
        };
        var out_blob: DataBlob = .{ .cbData = 0, .pbData = null };
        if (CryptProtectData(
            &in_blob,
            null,
            null,
            null,
            null,
            CRYPTPROTECT_UI_FORBIDDEN,
            &out_blob,
        ) == 0) {
            return error.ProtectionFailed;
        }
        const raw_ptr = out_blob.pbData orelse return error.ProtectionFailed;
        const raw = raw_ptr[0..out_blob.cbData];
        defer {
            std.crypto.secureZero(u8, raw);
            _ = win32.LocalFree(raw_ptr);
        }
        return allocator.dupe(u8, raw);
    }

    fn dpapi_unprotect(
        allocator: Allocator,
        ciphertext: []const u8,
    ) (Allocator.Error || error{ProtectionFailed})![]u8 {
        if (ciphertext.len == 0 or ciphertext.len > std.math.maxInt(win32.DWORD)) {
            return error.ProtectionFailed;
        }
        const in_blob: DataBlob = .{
            .cbData = @intCast(ciphertext.len),
            .pbData = @constCast(ciphertext.ptr),
        };
        var out_blob: DataBlob = .{ .cbData = 0, .pbData = null };
        if (CryptUnprotectData(
            &in_blob,
            null,
            null,
            null,
            null,
            CRYPTPROTECT_UI_FORBIDDEN,
            &out_blob,
        ) == 0) {
            return error.ProtectionFailed;
        }
        const raw_ptr = out_blob.pbData orelse return error.ProtectionFailed;
        const raw = raw_ptr[0..out_blob.cbData];
        defer {
            std.crypto.secureZero(u8, raw);
            _ = win32.LocalFree(raw_ptr);
        }
        return allocator.dupe(u8, raw);
    }

    fn to_wide(buf: *[PATH_UNITS_MAX + 1]u16, path: []const u8) error{FileSystem}![:0]const u16 {
        if (path.len > PATH_UNITS_MAX) return error.FileSystem;
        const units = std.unicode.wtf8ToWtf16Le(buf[0..PATH_UNITS_MAX], path) catch
            return error.FileSystem;
        buf[units] = 0;
        return buf[0..units :0];
    }

    fn write_private_atomic(
        io: std.Io,
        tmp_path: []const u8,
        dest_path: []const u8,
        payload: []const u8,
    ) EnvFileError!void {
        var user: named_pipe.TokenUser = .{};
        named_pipe.process_user(win32.GetCurrentProcess(), &user) catch
            return error.ProtectionFailed;
        var sid_text: ?[*:0]u16 = null;
        if (win32.ConvertSidToStringSidW(user.sid(), &sid_text) == 0) {
            return error.ProtectionFailed;
        }
        defer _ = win32.LocalFree(sid_text);
        const sid = std.mem.span(sid_text.?);
        if (sid.len > named_pipe.SID_TEXT_MAX) return error.ProtectionFailed;
        const prefix = std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;;FA;;;");
        var sddl: [prefix.len + named_pipe.SID_TEXT_MAX + 2]u16 = undefined;
        @memcpy(sddl[0..prefix.len], prefix);
        @memcpy(sddl[prefix.len..][0..sid.len], sid);
        sddl[prefix.len + sid.len] = ')';
        sddl[prefix.len + sid.len + 1] = 0;

        var descriptor: ?*anyopaque = null;
        if (win32.ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl[0 .. prefix.len + sid.len + 1 :0],
            win32.SDDL_REVISION_1,
            &descriptor,
            null,
        ) == 0) {
            return error.ProtectionFailed;
        }
        defer _ = win32.LocalFree(descriptor);

        var attributes: win32.SECURITY_ATTRIBUTES = .{
            .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = descriptor,
            .bInheritHandle = 0,
        };
        var tmp_wide_buf: [PATH_UNITS_MAX + 1]u16 = undefined;
        const tmp_wide = try to_wide(&tmp_wide_buf, tmp_path);
        var dest_wide_buf: [PATH_UNITS_MAX + 1]u16 = undefined;
        const dest_wide = try to_wide(&dest_wide_buf, dest_path);

        const handle = win32.CreateFileW(
            tmp_wide.ptr,
            win32.GENERIC_WRITE,
            0,
            &attributes,
            CREATE_NEW,
            FILE_ATTRIBUTE_NORMAL,
            null,
        );
        if (handle == win32.INVALID_HANDLE_VALUE) {
            return if (win32.GetLastError() == win32.ERROR_ACCESS_DENIED)
                error.AccessDenied
            else
                error.FileSystem;
        }
        errdefer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch |err| std.log.warn(
            "secret_mask: failed to remove temporary env file: {t}",
            .{err},
        );
        {
            defer _ = win32.CloseHandle(handle);
            var offset: usize = 0;
            while (offset < payload.len) {
                const chunk: win32.DWORD = @intCast(@min(
                    payload.len - offset,
                    std.math.maxInt(win32.DWORD),
                ));
                var written: win32.DWORD = 0;
                if (win32.WriteFile(
                    handle,
                    payload[offset..].ptr,
                    chunk,
                    &written,
                    null,
                ) == 0 or written == 0) {
                    return error.FileSystem;
                }
                offset += written;
            }
        }
        if (MoveFileExW(tmp_wide.ptr, dest_wide.ptr, MOVEFILE_REPLACE_EXISTING) == 0) {
            return if (win32.GetLastError() == win32.ERROR_ACCESS_DENIED)
                error.AccessDenied
            else
                error.FileSystem;
        }
    }
} else struct {};

/// A granted secret file's token worth masking (see `Known.add_file_tokens`).
fn granted_token(token: []const u8) bool {
    if (token.len < GRANTED_TOKEN_MIN) return false;
    if (token[0] == '/' or token[0] == '~' or token[0] == '.') return false;
    var letter = false;
    var digit = false;
    for (token) |c| {
        if (std.ascii.isDigit(c)) {
            digit = true;
        } else if (std.ascii.isAlphabetic(c)) {
            letter = true;
        } else if (!key_char(c) and std.mem.findScalar(u8, GRANTED_EXTRA, c) == null) {
            return false;
        }
    }
    return letter and digit;
}

/// TOKEN, SECRET, KEY or PASSWORD in a variable's name, in any case.
fn env_name(name: []const u8) bool {
    for (ENV_WORDS) |word| if (std.ascii.findIgnoreCase(name, word) != null) return true;
    return false;
}

/// A value worth masking: 8 or more bytes on one line, not a path and not only digits.
fn known_value(value: []const u8) bool {
    if (value.len < KNOWN_MIN) return false;
    if (std.mem.findAny(u8, value, " \t\r\n") != null) return false;
    if (value[0] == '/' or value[0] == '~' or value[0] == '.') return false;
    for (value) |c| if (!std.ascii.isDigit(c)) return true;
    return false;
}

pub const Masked = struct {
    /// The masked text with its count line, or the input itself (not a copy) when `count` is 0.
    text: []const u8,
    count: u32,
};

/// `text` with each secret masked and the count line, in `arena`.
pub fn mask(arena: Allocator, text: []const u8, known: ?*Known) Allocator.Error!Masked {
    return mask_text(arena, text, known, .ordinary);
}

const Boundary = enum { ordinary, path_component };

/// Watch frames can name a secret at the start of a path component.
pub fn mask_watch(arena: Allocator, text: []const u8, known: ?*Known) Allocator.Error!Masked {
    return mask_text(arena, text, known, .path_component);
}

fn mask_text(
    arena: Allocator,
    text: []const u8,
    known: ?*Known,
    boundary: Boundary,
) Allocator.Error!Masked {
    Known.hold(known);
    defer Known.release(known);
    var out: std.ArrayList(u8) = .empty;
    const scanned = try scan(arena, &out, text, 0, known, false, boundary);
    assert(scanned.cut == text.len);
    if (scanned.count == 0) return .{ .text = text, .count = 0 };
    try out.print(arena, "\n[ymir: {d} secret{s} masked]", .{ scanned.count, if (scanned.count == 1)
        ""
    else
        "s" });
    return .{ .text = out.items, .count = scanned.count };
}

/// `text` with each secret masked and no count line, in `arena`: for a text that a reader
/// parses (a script's nested call text, a spill file). The input itself when `count` is 0.
pub fn replace(arena: Allocator, text: []const u8, known: ?*Known) Allocator.Error!Masked {
    Known.hold(known);
    defer Known.release(known);
    return replace_held(arena, text, known);
}

/// `replace` with the lock of `known` held by the caller.
fn replace_held(arena: Allocator, text: []const u8, known: ?*const Known) Allocator.Error!Masked {
    var out: std.ArrayList(u8) = .empty;
    const scanned = try scan(arena, &out, text, 0, known, false, .ordinary);
    assert(scanned.cut == text.len);
    if (scanned.count == 0) return .{ .text = text, .count = 0 };
    return .{ .text = out.items, .count = scanned.count };
}

/// The JSON text `json` with each secret in its string values masked and no count line, so it
/// stays JSON; in `arena`. The input itself when `count` is 0. A string is masked decoded, so a
/// secret with escaped bytes (a private key block's `\n`) is found too. A text that is not JSON
/// is masked as plain text.
pub fn mask_json(arena: Allocator, json: []const u8, known: ?*Known) Allocator.Error!Masked {
    Known.hold(known);
    defer Known.release(known);
    var root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return replace_held(arena, json, known),
    };
    var count: u32 = 0;
    // Each value is pushed once, and the values are fewer than the bytes of the text.
    var stack: std.ArrayList(*std.json.Value) = .empty;
    try stack.append(arena, &root);
    var visited: usize = 0;
    while (stack.pop()) |value| {
        visited += 1;
        assert(visited <= json.len);
        switch (value.*) {
            .string => |text| {
                const masked = try replace_held(arena, text, known);
                count += masked.count;
                value.* = .{ .string = masked.text };
            },
            .array => |*array| for (array.items) |*item| try stack.append(arena, item),
            .object => |*object| for (object.values()) |*item| try stack.append(arena, item),
            .null, .bool, .integer, .float, .number_string => {},
        }
    }
    if (count == 0) return .{ .text = json, .count = 0 };
    const text = std.json.Stringify.valueAlloc(arena, root, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .text = text, .count = count };
}

/// Masks a file written in chunks: a secret that two chunks split is masked too. The tail that
/// may still grow into a secret waits for the next chunk; the `final` feed writes it.
pub const FileMask = struct {
    /// Up to LOOK_BEHIND bytes already written, then the held tail.
    kept: std.ArrayList(u8) = .empty,
    /// Where the held tail starts in `kept`.
    from: u8 = 0,

    pub fn deinit(file_mask: *FileMask, gpa: Allocator) void {
        file_mask.kept.deinit(gpa);
        file_mask.* = undefined;
    }

    /// The masked bytes to write for `bytes`, in `scratch`: `kept` grows by at most `bytes`, and
    /// keeps only the look-behind and the held tail after.
    pub fn feed(
        file_mask: *FileMask,
        gpa: Allocator,
        scratch: Allocator,
        bytes: []const u8,
        known: ?*Known,
        final: bool,
    ) Allocator.Error![]const u8 {
        try file_mask.kept.appendSlice(gpa, bytes);
        const kept = file_mask.kept.items;
        Known.hold(known);
        defer Known.release(known);
        const part = try stream_held(scratch, kept, file_mask.from, known, final);
        // An unmasked part points into `kept`, which moves below.
        const text = try scratch.dupe(u8, part.text);
        const start = part.cut -| LOOK_BEHIND;
        @memmove(kept[0 .. kept.len - start], kept[start..]);
        file_mask.kept.shrinkRetainingCapacity(kept.len - start);
        const from = part.cut - start;
        assert(from <= LOOK_BEHIND);
        comptime assert(LOOK_BEHIND <= std.math.maxInt(u8));
        file_mask.from = @intCast(from);
        return text;
    }
};

pub const Streamed = struct {
    /// `text[from..cut]` masked, without a count line.
    text: []const u8,
    /// Where the held tail starts (`text.len` when final or none).
    cut: usize,
};

/// A live chunk: `text[0..from]` was sent already and is look-behind only. Not `final`: a tail
/// that may still grow into a secret is held (it starts at `cut`).
pub fn stream(
    arena: Allocator,
    text: []const u8,
    from: usize,
    known: ?*Known,
    final: bool,
) Allocator.Error!Streamed {
    Known.hold(known);
    defer Known.release(known);
    return stream_held(arena, text, from, known, final);
}

/// `stream` with the lock of `known` held by the caller.
fn stream_held(
    arena: Allocator,
    text: []const u8,
    from: usize,
    known: ?*const Known,
    final: bool,
) Allocator.Error!Streamed {
    assert(from <= text.len);
    var out: std.ArrayList(u8) = .empty;
    const scanned = try scan(arena, &out, text, from, known, !final, .ordinary);
    if (final) assert(scanned.cut == text.len);
    if (scanned.count == 0) return .{ .text = text[from..scanned.cut], .cut = scanned.cut };
    return .{ .text = out.items, .cut = scanned.cut };
}

const MatchKind = union(enum) {
    shape: Kind,
    known_label: []const u8,

    fn label(kind: MatchKind) []const u8 {
        return switch (kind) {
            .shape => |shape| @tagName(shape),
            .known_label => |name| name,
        };
    }
};
comptime {
    assert(@sizeOf(MatchKind) == 3 * @sizeOf(usize));
}

const Match = struct { start: usize, end: usize, kind: MatchKind };
const Scanned = struct { count: u32, cut: usize };

/// Masks `s[from..]` into `out` (written only from the first secret on). `hold`: a secret that
/// reaches the end, or a tail that may start one, is not written; `cut` is where it starts.
fn scan(
    arena: Allocator,
    out: *std.ArrayList(u8),
    s: []const u8,
    from: usize,
    known: ?*const Known,
    hold: bool,
    boundary: Boundary,
) Allocator.Error!Scanned {
    var cut = if (hold) open_from(s, from, known) else s.len;
    const t = s[0..cut];
    var last = from;
    var count: u32 = 0;
    var i: usize = 0;
    while (i < t.len) {
        const offset = if (boundary == .path_component and i > 0 and
            (t[i - 1] == '/' or t[i - 1] == '\\')) i else 0;
        var found = find(t[offset..], i - offset, known) orelse {
            i += 1;
            continue;
        };
        found.start += offset;
        found.end += offset;
        assert(found.end > i);
        i = found.end;
        if (found.end <= from) continue;
        if (hold and found.end == t.len and s.len - found.start <= STREAM_HOLD_MAX) {
            // It may go on in the next chunk.
            cut = @max(found.start, from);
            break;
        }
        const start = @max(found.start, last);
        count += 1;
        try out.appendSlice(arena, t[last..start]);
        try out.print(arena, "[secret: {s}]", .{found.kind.label()});
        last = found.end;
    }
    if (count > 0) try out.appendSlice(arena, s[last..cut]);
    return .{ .count = count, .cut = cut };
}

/// The known values first (the longest first), then the shapes.
fn find(s: []const u8, i: usize, known: ?*const Known) ?Match {
    if (known) |k| if (k.first[s[i]]) for (k.items.items) |item| {
        if (std.mem.startsWith(u8, s[i..], item.value))
            return .{
                .start = i,
                .end = i + item.value.len,
                .kind = .{ .known_label = item.kind },
            };
    };
    if (s[i] == '=' or s[i] == ':') return assigned(s, i);
    return shape_at(s, i);
}

/// The span of a shape that starts at `s[i]` (`Bearer ` before it stays); null when none.
fn shape_at(s: []const u8, i: usize) ?Match {
    const rest = s[i..];
    switch (s[i]) {
        '-' => {
            if (!std.mem.startsWith(u8, rest, PEM_BEGIN)) return null;
            const line = if (std.mem.findScalar(u8, rest, '\n')) |eol| rest[0..eol] else rest;
            if (std.mem.find(u8, line, PEM_PRIVATE) == null) return null;
            const whole: Match = .{ .start = i, .end = s.len, .kind = .{ .shape = .private_key } };
            const end_at = std.mem.find(u8, rest, PEM_END) orelse return whole;
            const close = std.mem.find(
                u8,
                rest[end_at + PEM_END.len ..],
                DASHES,
            ) orelse return whole;
            return .{
                .start = i,
                .end = i + end_at + PEM_END.len + close + DASHES.len,
                .kind = .{ .shape = .private_key },
            };
        },
        'b', 'B' => {
            if (rest.len <= "Bearer ".len or !word_start(s, i)) return null;
            if (!std.mem.eql(u8, rest[0..7], "Bearer ") and !std.mem.eql(u8, rest[0..7], "bearer "))
                return null;
            const run = key_run(s, i + 7, BEARER_EXTRA);
            if (run.mixed and run.end - i - 7 >= BEARER_MIN)
                return .{ .start = i + 7, .end = run.end, .kind = .{ .shape = .bearer_token } };
            return null;
        },
        'e' => {
            if (!std.mem.startsWith(u8, rest, "eyJ") or !word_start(s, i)) return null;
            const end = jwt_end(s, i) orelse return null;
            return .{ .start = i, .end = end, .kind = .{ .shape = .jwt } };
        },
        'A' => if ((std.mem.startsWith(
            u8,
            rest,
            "AKIA",
        ) or std.mem.startsWith(u8, rest, "ASIA")) and
            word_start(s, i))
        {
            var e = i + 4;
            while (e < s.len and aws_char(s[e])) e += 1;
            if (e - i == AWS_LEN and (e == s.len or !key_char(s[e])))
                return .{ .start = i, .end = e, .kind = .{ .shape = .aws_access_key } };
        },
        else => {},
    }
    if (!PREFIX_FIRST[s[i]] or !word_start(s, i)) return null;
    for (PREFIXES) |p| {
        if (!std.mem.startsWith(u8, rest, p.prefix)) continue;
        const run = key_run(s, i + p.prefix.len, "");
        if (run.mixed and run.end - i - p.prefix.len >= p.min)
            return .{ .start = i, .end = run.end, .kind = .{ .shape = p.kind } };
        return null;
    }
    return null;
}

/// `password=...`, `"api_key": "..."`, `accessToken := ...`: the value after a secret's name and
/// the sign at `i`, when it is a literal of 12 or more characters with letters and digits (not a
/// call or an index). A known shape in the value is named by its own rule.
fn assigned(s: []const u8, i: usize) ?Match {
    const at = assigned_value(s, i) orelse return null;
    const run = key_run(s, at.value, ASSIGNED_EXTRA);
    if (!run.mixed or run.end - at.value < ASSIGNED_MIN) return null;
    if (at.quote != 0 and (run.end >= s.len or s[run.end] != at.quote)) return null;
    if (at.quote == 0 and run.end < s.len and (s[run.end] == '(' or s[run.end] == '[' or
        s[run.end] == '{')) return null;
    if (key_char(s[at.value]) and shape_at(s, at.value) != null) return null;
    return .{ .start = at.value, .end = run.end, .kind = .{ .shape = at.kind } };
}

const Assigned = struct { value: usize, quote: u8, kind: Kind };

/// The value's start after the `=` or `:` at `i` and its quote, when a secret's name is before
/// the sign. Null after `==`, `=>` or `:=>`, and at the `=` of `:=` (its `:` decides).
fn assigned_value(s: []const u8, i: usize) ?Assigned {
    assert(s[i] == '=' or s[i] == ':');
    var v = i + 1;
    if (s[i] == ':' and v < s.len and s[v] == '=') v += 1;
    if (v < s.len and (s[v] == '=' or s[v] == '>')) return null;
    if (s[i] == '=' and i > 0 and s[i - 1] == ':') return null;
    var k = i;
    while (k > 0 and s[k - 1] == ' ') k -= 1;
    if (k > 0 and (s[k - 1] == '"' or s[k - 1] == '\'')) k -= 1;
    const name_end = k;
    while (k > 0 and key_char(s[k - 1])) k -= 1;
    const kind = name_kind(s[k..name_end]) orelse return null;
    while (v < s.len and s[v] == ' ') v += 1;
    var quote: u8 = 0;
    if (v < s.len and (s[v] == '"' or s[v] == '\'')) {
        quote = s[v];
        v += 1;
    }
    return .{ .value = v, .quote = quote, .kind = kind };
}

/// The kind for a secret's name (case and `-`/`_` ignored): its last word, as a word of its own,
/// or `aws_secret` when the name holds `aws`.
fn name_kind(name: []const u8) ?Kind {
    for (NAMES) |n| {
        if (name.len < n.suffix.len) continue;
        const at = name.len - n.suffix.len;
        const same = for (n.suffix, name[at..]) |want, c| {
            if (fold(c) != want) break false;
        } else true;
        if (!same) continue;
        // A word of its own: "db_password", "x-api-key", "accessToken"; not "nexttoken".
        if (at > 0 and name[at - 1] != '_' and name[at - 1] != '-' and !std.ascii.isUpper(name[at]))
            continue;
        if (name.len >= 3) for (0..name.len - 2) |j| {
            if (fold(name[j]) == 'a' and fold(name[j + 1]) == 'w' and fold(name[j + 2]) == 's')
                return .aws_secret;
        };
        return n.kind;
    }
    return null;
}

fn fold(c: u8) u8 {
    return if (c == '-') '_' else std.ascii.toLower(c);
}

/// header.payload.signature, each 10 or more key characters; the end, or null.
fn jwt_end(s: []const u8, i: usize) ?usize {
    var e = i;
    for (0..3) |part| {
        if (part > 0) {
            if (e >= s.len or s[e] != '.') return null;
            e += 1;
        }
        const from = e;
        while (e < s.len and key_char(s[e])) e += 1;
        if (e - from < JWT_PART_MIN) return null;
    }
    return e;
}

fn key_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn aws_char(c: u8) bool {
    return std.ascii.isUpper(c) or std.ascii.isDigit(c);
}

fn space_byte(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r';
}

/// Not inside a word, a path or a base64 run.
fn word_start(s: []const u8, i: usize) bool {
    if (i == 0) return true;
    const c = s[i - 1];
    return !key_char(c) and c != '+' and c != '/' and c != '.';
}

const Run = struct { end: usize, mixed: bool };

/// The end of the key characters (and `extra`) from `j`; mixed: letters and digits both.
fn key_run(s: []const u8, j: usize, extra: []const u8) Run {
    var digit = false;
    var letter = false;
    var end = j;
    while (end < s.len and
        (key_char(s[end]) or std.mem.findScalar(u8, extra, s[end]) != null)) : (end += 1)
    {
        digit = digit or std.ascii.isDigit(s[end]);
        letter = letter or std.ascii.isAlphabetic(s[end]);
    }
    return .{ .end = end, .mixed = digit and letter };
}

/// Where the tail of a live chunk that may still become a secret starts (`s.len`: none). Only
/// the last token can grow (the shapes hold no white space but `Bearer ` and PEM), so the scan
/// is short.
fn open_from(s: []const u8, from: usize, known: ?*const Known) usize {
    const n = s.len;
    const lo = @max(from, n -| STREAM_HOLD_MAX);
    var cut = n;
    // A PEM header whose line has not ended.
    var line_start = lo;
    if (std.mem.findScalarLast(u8, s[lo..], '\n')) |nl| line_start = lo + nl + 1;
    if (std.mem.find(u8, s[line_start..], PEM_BEGIN)) |k| cut = line_start + k;
    var t = n;
    while (t > lo and !space_byte(s[t - 1])) t -= 1;
    if (t < n and t < cut) {
        // A value after "Bearer " or after a secret's name, its sign and any spaces; the sign
        // may be in the part sent already.
        if (t >= 7) {
            const b = t - 7;
            const bearer = std.mem.eql(
                u8,
                s[b..t],
                "Bearer ",
            ) or std.mem.eql(u8, s[b..t], "bearer ");
            if (bearer and word_start(s, b) and key_run(s, t, BEARER_EXTRA).end == n) return t;
        }
        if (t > 0) {
            var k = t - 1;
            while (k > 0 and s[k] == ' ') k -= 1;
            if ((s[k] == '=' or s[k] == ':') and assigned_open(s, k)) return t;
        }
        for (t..@min(n, cut)) |i| if (open_at(s, i, known)) return i;
    }
    return cut;
}

/// `s[i..]` (one token to the end) may be the start of a secret.
fn open_at(s: []const u8, i: usize, known: ?*const Known) bool {
    const rest = s[i..];
    if (known) |k| if (k.first[rest[0]]) for (k.items.items) |item| {
        if (item.value.len > rest.len and std.mem.startsWith(u8, item.value, rest)) return true;
    };
    if ((s[i] == '=' or s[i] == ':') and assigned_open(s, i)) return true;
    if (!word_start(s, i)) return false;
    for (PREFIXES) |p| if (prefix_open(s, i, p.prefix, .run)) return true;
    for (OPEN_OTHERS) |p| if (prefix_open(s, i, p.prefix, p.rule)) return true;
    return false;
}

/// `s[i..]` is a start of `prefix`, or `prefix` and the characters its rule takes, to the end.
fn prefix_open(s: []const u8, i: usize, prefix: []const u8, rule: Rule) bool {
    const rest = s[i..];
    if (rest.len <= prefix.len) return std.mem.startsWith(u8, prefix, rest);
    if (!std.mem.startsWith(u8, rest, prefix)) return false;
    var j = i + prefix.len;
    switch (rule) {
        .jwt => {
            while (j < s.len and (key_char(s[j]) or s[j] == '.')) j += 1;
        },
        .aws => {
            while (j < s.len and aws_char(s[j])) j += 1;
        },
        .run => j = key_run(s, j, "").end,
    }
    return j == s.len;
}

/// A secret's name and a sign at `i`, and a value that started and runs to the end.
fn assigned_open(s: []const u8, i: usize) bool {
    const at = assigned_value(s, i) orelse return false;
    if (at.value >= s.len) return false;
    return key_run(s, at.value, ASSIGNED_EXTRA).end == s.len;
}

// Tests. The secrets in them are built from parts, so no source line holds a whole one.

const testing = std.testing;

/// `prefix` and `n` mixed key characters.
fn sample(buffer: []u8, prefix: []const u8, n: usize) []const u8 {
    const pattern = "ab12";
    @memcpy(buffer[0..prefix.len], prefix);
    for (buffer[prefix.len..][0..n], 0..) |*c, i| c.* = pattern[i % pattern.len];
    return buffer[0 .. prefix.len + n];
}

fn expect_masked(want: []const u8, text: []const u8, known: ?*Known) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try mask(arena_state.allocator(), text, known);
    try testing.expectEqualStrings(want, got.text);
}

fn expect_same(text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const got = try mask(arena_state.allocator(), text, null);
    try testing.expectEqual(0, got.count);
    try testing.expectEqualStrings(text, got.text);
}

const ONE = "\n[ymir: 1 secret masked]";

test "secret mask: a text with no secret is the same bytes, not a copy" {
    const text =
        "commit 3f2a9c1e4b7d8a6f0e5c2b1a9d8c7e6f5a4b3c2d, id 123e4567-e89b-12d3-a456-426614174000";
    const got = try mask(testing.allocator, text, null);
    try testing.expectEqual(0, got.count);
    try testing.expectEqual(text.ptr, got.text.ptr);
    try testing.expectEqual(text.len, got.text.len);
}

test "secret mask: the count line says 1 secret or N secrets" {
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    const one = sample(&a, "ghp" ++ "_", 20);
    const two = sample(&b, "glpat" ++ "-", 20);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const single = try mask(arena, one, null);
    try testing.expectEqual(1, single.count);
    try testing.expectEqualStrings("[secret: github_token]\n[ymir: 1 secret masked]", single.text);
    const pair = try mask(arena, try std.mem.concat(arena, u8, &.{ one, " and ", two }), null);
    try testing.expectEqual(2, pair.count);
    try testing.expectEqualStrings(
        "[secret: github_token] and [secret: gitlab_token]\n[ymir: 2 secrets masked]",
        pair.text,
    );
}

test "secret mask: each prefix masks a mixed run of its MIN length and not one byte less" {
    const Case = struct { prefix: []const u8, kind: []const u8, min: usize };
    const cases = [_]Case{
        .{ .prefix = "sk-" ++ "ant-", .kind = "anthropic_key", .min = 20 },
        .{ .prefix = "sk" ++ "-", .kind = "openai_key", .min = 20 },
        .{ .prefix = "xai" ++ "-", .kind = "xai_key", .min = 20 },
        .{ .prefix = "gsk" ++ "_", .kind = "groq_key", .min = 20 },
        .{ .prefix = "AI" ++ "za", .kind = "google_key", .min = 30 },
        .{ .prefix = "ghp" ++ "_", .kind = "github_token", .min = 20 },
        .{ .prefix = "gho" ++ "_", .kind = "github_token", .min = 20 },
        .{ .prefix = "ghu" ++ "_", .kind = "github_token", .min = 20 },
        .{ .prefix = "ghs" ++ "_", .kind = "github_token", .min = 20 },
        .{ .prefix = "ghr" ++ "_", .kind = "github_token", .min = 20 },
        .{ .prefix = "github" ++ "_pat_", .kind = "github_token", .min = 20 },
        .{ .prefix = "glpat" ++ "-", .kind = "gitlab_token", .min = 20 },
        .{ .prefix = "xoxb" ++ "-", .kind = "slack_token", .min = 10 },
        .{ .prefix = "xoxp" ++ "-", .kind = "slack_token", .min = 10 },
        .{ .prefix = "xoxa" ++ "-", .kind = "slack_token", .min = 10 },
        .{ .prefix = "xoxr" ++ "-", .kind = "slack_token", .min = 10 },
        .{ .prefix = "xoxs" ++ "-", .kind = "slack_token", .min = 10 },
        .{ .prefix = "xapp" ++ "-", .kind = "slack_token", .min = 10 },
    };
    var buffer: [64]u8 = undefined;
    var want_buffer: [96]u8 = undefined;
    for (cases) |case| {
        const at_min = sample(&buffer, case.prefix, case.min);
        const want = try std.mem.print(&want_buffer, "key [secret: {s}] end" ++ ONE, .{case.kind});
        var text_buffer: [96]u8 = undefined;
        try expect_masked(want, try std.mem.print(&text_buffer, "key {s} end", .{at_min}), null);
        try expect_same(sample(&buffer, case.prefix, case.min - 1));
    }
}

test "secret mask: a prefix run without letters and digits both, or a failed sk-ant- run, is no secret" {
    try expect_same("sk" ++ "-abcdefghijklmnopqrstuvwxyz");
    try expect_same("ghp" ++ "_01234567890123456789");
    // The first prefix that matches decides: a short sk-ant- run is not an openai key.
    var buffer: [64]u8 = undefined;
    try expect_same(sample(&buffer, "sk-" ++ "ant-", 19));
}

test "secret mask: a prefix inside a word, a path or a base64 run is no secret" {
    var buffer: [64]u8 = undefined;
    const token = sample(&buffer, "ghp" ++ "_", 24);
    var text_buffer: [96]u8 = undefined;
    for ([_][]const u8{ "x", "_", "-", "/", ".", "+", "9" }) |before| {
        try expect_same(try std.mem.print(&text_buffer, "{s}{s}", .{ before, token }));
    }
    for ([_][]const u8{ " ", "(", "\"", "=" }) |before| {
        const text = try std.mem.print(&text_buffer, "{s}{s}", .{ before, token });
        var want_buffer: [96]u8 = undefined;
        try expect_masked(
            try std.mem.print(&want_buffer, "{s}[secret: github_token]" ++ ONE, .{before}),
            text,
            null,
        );
    }
}

test "secret mask: AWS access key ids have 20 bytes of A-Z0-9 and no key character after" {
    try expect_masked(
        "id [secret: aws_access_key]," ++ ONE,
        "id AK" ++ "IAABCDEFGH01234567,",
        null,
    );
    try expect_masked("[secret: aws_access_key]" ++ ONE, "AS" ++ "IAABCDEFGH01234567", null);
    try expect_same("AK" ++ "IAABCDEFGH0123456");
    try expect_same("AK" ++ "IAABCDEFGH012345678");
    try expect_same("AK" ++ "IAABCDEFGH01234567a");
    try expect_same("AK" ++ "IAABCDEFGH01234567_");
    try expect_same("AK" ++ "IAabcdefgh01234567");
    try expect_same("xAK" ++ "IAABCDEFGH01234567");
}

test "secret mask: a JWT has three parts of 10 or more key characters" {
    const head = "ey" ++ "JhbGciOiJI";
    try expect_masked(
        "t=[secret: jwt] ok" ++ ONE,
        "t=" ++ head ++ ".eyJzdWIiOi.SflKxwRJSM ok",
        null,
    );
    try expect_same(head ++ ".eyJzdWIiO.SflKxwRJSM");
    try expect_same(head ++ ".eyJzdWIiOi");
    try expect_same("x" ++ head ++ ".eyJzdWIiOi.SflKxwRJSM");
}

test "secret mask: Bearer takes a mixed run of 20 or more bytes and keeps the word" {
    const run = "abc.def_ghi~jk+l/m=1";
    try expect_masked(
        "Authorization: Bearer [secret: bearer_token]" ++ ONE,
        "Authorization: Bearer " ++ run,
        null,
    );
    try expect_masked("bearer [secret: bearer_token]" ++ ONE, "bearer " ++ run, null);
    try expect_same("Bearer " ++ run[1..]);
    try expect_same("Bearer abcdefghijklmnopqrstuvwxyz");
    try expect_same("xBearer " ++ run);
}

test "secret mask: a private key block goes to its END line or to the end of the text" {
    const begin = PEM_BEGIN ++ "RSA " ++ PEM_PRIVATE;
    const end = PEM_END ++ "RSA " ++ PEM_PRIVATE;
    try expect_masked(
        "a\n[secret: private_key]\nb" ++ ONE,
        "a\n" ++ begin ++ "\nMIIEow\nAAKC\n" ++ end ++ "\nb",
        null,
    );
    try expect_masked("a\n[secret: private_key]" ++ ONE, "a\n" ++ begin ++ "\nMIIEow\n", null);
    try expect_same(
        PEM_BEGIN ++ "CERTIFICATE" ++ DASHES ++ "\nMIIEow\n" ++ PEM_END ++ "CERTIFICATE" ++ DASHES,
    );
}

test "secret mask: the value after a secret's name and a sign" {
    const value = "abc123def456";
    try expect_masked("password=[secret: password]" ++ ONE, "password=" ++ value, null);
    try expect_masked(
        "\"api_key\": \"[secret: api_key]\"" ++ ONE,
        "\"api_key\": \"" ++ value ++ "\"",
        null,
    );
    try expect_masked("accessToken := [secret: token]" ++ ONE, "accessToken := " ++ value, null);
    try expect_masked("db_password: [secret: password]" ++ ONE, "db_password: " ++ value, null);
    try expect_masked("x-api-key: [secret: api_key]" ++ ONE, "x-api-key: " ++ value, null);
    try expect_masked("DB_PASSWD=[secret: password]" ++ ONE, "DB_PASSWD=" ++ value, null);
    try expect_masked("apikey='[secret: api_key]'" ++ ONE, "apikey='" ++ value ++ "'", null);
    try expect_masked("client_secret=[secret: secret]" ++ ONE, "client_secret=" ++ value, null);
    try expect_masked("ACCESS_KEY=[secret: access_key]" ++ ONE, "ACCESS_KEY=" ++ value, null);
    try expect_masked("SECRET_KEY=[secret: secret_key]" ++ ONE, "SECRET_KEY=" ++ value, null);
    try expect_masked("private_key=[secret: private_key]" ++ ONE, "private_key=" ++ value, null);
    try expect_masked(
        "AWS_SECRET_ACCESS_KEY=[secret: aws_secret]" ++ ONE,
        "AWS_SECRET_ACCESS_KEY=" ++ value,
        null,
    );
    try expect_masked("password=[secret: password]" ++ ONE, "password=p@ss!w0rd#2024", null);
    // MIN: 12 value bytes; 11 is not enough.
    try expect_same("password=" ++ value[1..]);
    // Not a word of its own, letters only, not a literal, comparisons and arrows.
    try expect_same("nexttoken=" ++ value);
    try expect_same("password=abcdefghijklmnop");
    try expect_same("token=" ++ value ++ "(x)");
    try expect_same("token=" ++ value ++ "[0]");
    try expect_same("token==" ++ value);
    try expect_same("token=>" ++ value);
    try expect_same("token:=>" ++ value);
    try expect_same("\"token\": \"" ++ value ++ "'");
    try expect_same("\"token\": \"" ++ value);
    try expect_same("user=" ++ value);
}

test "secret mask: a value that is itself a shape is named by the shape" {
    var buffer: [64]u8 = undefined;
    var text_buffer: [96]u8 = undefined;
    const text = try std.mem.print(&text_buffer, "token={s}", .{sample(&buffer, "ghp" ++ "_", 20)});
    try expect_masked("token=[secret: github_token]" ++ ONE, text, null);
}

test "secret mask: known values match exactly at any offset, the longest first" {
    const gpa = testing.allocator;
    var known: Known = .{};
    defer known.deinit(gpa);
    try known.add(gpa, "hunter2xyz", "my_key");
    try known.add(gpa, "hunter2xyz99", "long_key");
    try known.add(gpa, "short7x", "short_key");
    known.sort();
    for (known.items.items) |item| try testing.expect(item.value.len >= KNOWN_MIN);
    try expect_masked(
        "a[secret: long_key]b [secret: my_key]" ++ "\n[ymir: 2 secrets masked]",
        "ahunter2xyz99b hunter2xyz",
        &known,
    );
    try expect_same("short7x");
    try expect_masked("short7x [secret: my_key]" ++ ONE, "short7x hunter2xyz", &known);
}

test "secret mask: a known value's base64 forms are masked inside a longer encoded text" {
    const gpa = testing.allocator;
    var known: Known = .{};
    defer known.deinit(gpa);
    try known.add(gpa, "hunter2xyz", "my_key");
    known.sort();
    const encoder = std.base64.standard.Encoder;
    for ([_][]const u8{ "", "a", "ab" }) |before| {
        var plain_buffer: [32]u8 = undefined;
        const plain = try std.mem.print(&plain_buffer, "{s}hunter2xyz tail", .{before});
        var encoded_buffer: [64]u8 = undefined;
        const encoded = encoder.encode(&encoded_buffer, plain);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const got = try mask(arena_state.allocator(), encoded, &known);
        try testing.expectEqual(1, got.count);
        try testing.expect(std.mem.find(u8, got.text, "[secret: my_key_base64]") != null);
    }
}

test "secret mask: the environment gives the values of secret names worth masking" {
    const gpa = testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("GITHUB_TOKEN", "tok3nvalue99");
    try env.put("my_password", "pa55word!!");
    try env.put("API_KEY", "12345678901");
    try env.put("SECRET_DIR", "/home/x/secret");
    try env.put("SPACED_KEY", "two words here");
    try env.put("SHORT_KEY", "a1b2c3d");
    try env.put("PATH", "abcdef123456");
    var known: Known = try .of_environ(gpa, &env);
    defer known.deinit(gpa);
    try expect_masked(
        "[secret: github_token] [secret: my_password]" ++ "\n[ymir: 2 secrets masked]",
        "tok3nvalue99 pa55word!!",
        &known,
    );
    try expect_masked(
        "12345678901 /home/x/secret two words here a1b2c3d abcdef123456",
        "12345678901 /home/x/secret two words here a1b2c3d abcdef123456",
        &known,
    );
}

test "secret mask: a live tail that may grow into a secret is held into the next chunk" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = "key sk-" ++ "ant-api03";
    const part = try stream(arena, first, 0, null, false);
    try testing.expectEqualStrings("key ", part.text);
    try testing.expectEqual(4, part.cut);
    // The next chunk: the held tail and the new bytes, the sent bytes as look-behind.
    const joined = first ++ "ab12ab12ab12ab12 done";
    const next = try stream(arena, joined, part.cut, null, false);
    try testing.expectEqualStrings("[secret: anthropic_key] done", next.text);
    try testing.expectEqual(joined.len, next.cut);
}

test "secret mask: a secret's name in one chunk masks the value in the next" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = "x password=";
    const part = try stream(arena, first, 0, null, false);
    try testing.expectEqualStrings(first, part.text);
    const joined = first ++ "abc123def456";
    const held = try stream(arena, joined, first.len, null, false);
    try testing.expectEqualStrings("", held.text);
    try testing.expectEqual(first.len, held.cut);
    const final = try stream(arena, joined, first.len, null, true);
    try testing.expectEqualStrings("[secret: password]", final.text);
    try testing.expectEqual(joined.len, final.cut);
}

test "secret mask: replace masks without the count line" {
    var a: [64]u8 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try std.mem.concat(
        arena_state.allocator(),
        u8,
        &.{ "t ", sample(&a, "ghp" ++ "_", 20) },
    );
    const got = try replace(arena_state.allocator(), text, null);
    try testing.expectEqual(1, got.count);
    try testing.expectEqualStrings("t [secret: github_token]", got.text);
}

test "secret mask: JSON details mask decoded string values and stay JSON" {
    var a: [64]u8 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = sample(&a, "ghp" ++ "_", 20);
    // A private key block with escaped line feeds, a token deep in an array, a number kept.
    const json = try std.mem.concat(arena, u8, &.{
        "{\"n\":3,\"out\":[\"x\",{\"t\":\"tok ",
        token,
        "\"}],\"k\":\"" ++ DASHES ++ "BEGIN " ++ "PRIVATE KEY" ++ DASHES ++ "\\nAAAA\\n" ++
            DASHES ++ "END " ++ "PRIVATE KEY" ++ DASHES ++ "\"}",
    });
    const got = try mask_json(arena, json, null);
    try testing.expectEqual(2, got.count);
    try testing.expectEqualStrings(
        "{\"n\":3,\"out\":[\"x\",{\"t\":\"tok [secret: github_token]\"}],\"k\":\"[secret: " ++
            "private_key]\"}",
        got.text,
    );
    _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, got.text, .{});
    // No secret: the same bytes. Not JSON: masked as text.
    const plain = "{\"a\": 1}";
    try testing.expectEqual(plain.ptr, (try mask_json(arena, plain, null)).text.ptr);
    const broken = try std.mem.concat(arena, u8, &.{ "{x ", token });
    try testing.expectEqualStrings(
        "{x [secret: github_token]",
        (try mask_json(arena, broken, null)).text,
    );
}

test "secret mask: a file masked in chunks equals the whole text masked, a split secret too" {
    const gpa = testing.allocator;
    var a: [64]u8 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = sample(&a, "ghp" ++ "_", 20);
    const whole = try std.mem.concat(
        arena,
        u8,
        &.{ "line one\nx password=abc123def456 and ", token, " end\n" },
    );
    const want = (try replace(arena, whole, null)).text;
    // Every split point and 1-byte chunks.
    for (1..whole.len) |split| {
        var file_mask: FileMask = .{};
        defer file_mask.deinit(gpa);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, try file_mask.feed(gpa, arena, whole[0..split], null, false));
        try out.appendSlice(arena, try file_mask.feed(gpa, arena, whole[split..], null, false));
        try out.appendSlice(arena, try file_mask.feed(gpa, arena, "", null, true));
        try testing.expectEqualStrings(want, out.items);
    }
    var file_mask: FileMask = .{};
    defer file_mask.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    for (whole) |byte|
        try out.appendSlice(arena, try file_mask.feed(gpa, arena, &.{byte}, null, false));
    try out.appendSlice(arena, try file_mask.feed(gpa, arena, "", null, true));
    try testing.expectEqualStrings(want, out.items);
    try testing.expect(file_mask.kept.items.len <= LOOK_BEHIND);
}

test "secret mask: a known value's start is held; a tail past the hold limit goes" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var known: Known = .{};
    defer known.deinit(gpa);
    try known.add(gpa, "hunter2xyz", "my_key");
    known.sort();
    const part = try stream(arena, "pw hunter", 0, &known, false);
    try testing.expectEqualStrings("pw ", part.text);
    try testing.expectEqual(3, part.cut);
    // A token that may still grow, but longer than the hold limit, is masked now.
    const long = try arena.alloc(u8, "ghp_".len + STREAM_HOLD_MAX + 16);
    _ = sample(long, "ghp" ++ "_", long.len - 4);
    const big = try stream(arena, long, 0, null, false);
    try testing.expectEqualStrings("[secret: github_token]", big.text);
    try testing.expectEqual(long.len, big.cut);
}

test "secret mask: the env file's lines give the values of secret names; comments, export and quotes are read" {
    const gpa = testing.allocator;
    var known: Known = .{};
    defer known.deinit(gpa);
    try known.add_env_text(gpa,
        \\# MY_TOKEN=commented1x
        \\export MY_TOKEN = "quoted2xyz"
        \\API_KEY='single3xyz'
        \\DB_PASSWORD=plain4xyz
        \\HOME=/Users/someone
        \\EDITOR=notsecret5x
        \\SHORT_KEY=abc1
        \\NO_EQUALS_LINE
        \\
    );
    known.sort();
    try expect_masked(
        "[secret: my_token] [secret: api_key] [secret: db_password] commented1x " ++
            "notsecret5x" ++ "\n[ymir: 3 secrets masked]",
        "quoted2xyz single3xyz plain4xyz commented1x notsecret5x",
        &known,
    );
    // Only the values (and their base64 forms) of the 3 secret names.
    for (known.items.items) |item|
        try testing.expect(std.mem.find(u8, item.kind, "editor") == null);
}

test "secret mask: the secrets setting gives each string value under its name, with no name rule" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var known: Known = .{};
    defer known.deinit(gpa);
    try known.add_setting(
        gpa,
        arena_state.allocator(),
        "{\"Deploy\":\"hunter9xyz\",\"N\":12345678901,\"Pin\":\"1234\"}",
    );
    try known.add_setting(gpa, arena_state.allocator(), "[\"notanobject\"]");
    known.sort();
    try expect_masked(
        "[secret: deploy] 1234 notanobject" ++ ONE,
        "hunter9xyz 1234 notanobject",
        &known,
    );
}

test "secret mask: a granted file gives its long mixed tokens that are not paths" {
    const gpa = testing.allocator;
    var known: Known = .{};
    defer known.deinit(gpa);
    try known.add_file_tokens(gpa,
        \\[default]
        \\aws_access_key_id = abcdEFGH1234ijklMNOP
        \\aws_secret_access_key=wJalr/XUtnFEMI+K7MDENG.bPxRfiCY1
        \\region: us-east-1-and-more-words
        \\path "/home/user/abc123def456ghi"
        \\short ab12cd34
        \\odd tok@n1234567890abcdef
    );
    known.sort();
    const text = "abcdEFGH1234ijklMNOP wJalr/XUtnFEMI+K7MDENG.bPxRfiCY1 us-east-1-and-more-words" ++
        " /home/user/abc123def456ghi ab12cd34";
    try expect_masked("[secret: granted_secret] [secret: granted_secret] [secret: " ++
        "granted_secret] /home/user/abc123def456ghi ab12cd34" ++
        "\n[ymir: 3 secrets masked]", text, &known);
    // `@` is not a token character: the token is skipped whole.
    for (known.items.items) |item|
        try testing.expect(std.mem.find(u8, item.value, "n1234567890abcdef") == null);
}

test "secret mask: a swap puts the fresh values in force under the lock and frees the old ones" {
    const gpa = testing.allocator;
    var known: Known = .{ .io = testing.io };
    defer known.deinit(gpa);
    try known.add(gpa, "oldvalue1x", "old_key");
    known.sort();
    try expect_masked("[secret: old_key]" ++ ONE, "oldvalue1x", &known);
    {
        var fresh: Known = .{};
        errdefer fresh.deinit(gpa);
        try fresh.add(gpa, "newvalue2x", "new_key");
        fresh.sort();
        known.swap(gpa, fresh);
    }
    try expect_masked("oldvalue1x [secret: new_key]" ++ ONE, "oldvalue1x newvalue2x", &known);
    var file_mask: FileMask = .{};
    defer file_mask.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const written = try file_mask.feed(
        gpa,
        arena_state.allocator(),
        "x newvalue2x y",
        &known,
        true,
    );
    try testing.expectEqualStrings("x [secret: new_key] y", written);
}

// The reference shape table (secret_mask_test.odin). Each secret is split in the source, so a
// read of this file shows no secret to mask.
test "secret mask: the reference shapes mask one secret and keep every other byte" {
    const Case = struct { input: []const u8, want: []const u8 };
    const dash5 = "-" ++ "----";
    const cases = [_]Case{
        .{
            .input = "key sk-" ++ "proj-4fJ8kL2mN9pQ3rS7tU1vW5xY end",
            .want = "key [secret: openai_key] end",
        },
        .{
            .input = "sk-ant-" ++ "api03-Xy7Kp2Lm9Qr4St8Uv1Wx5Yz3Ab6Cd",
            .want = "[secret: anthropic_key]",
        },
        .{ .input = "XAI=xai-" ++ "Q8w7E6r5T4y3U2i1O0pAsDfGhJk", .want = "XAI=[secret: xai_key]" },
        .{ .input = "gsk_" ++ "a1B2c3D4e5F6g7H8i9J0kLmNoP", .want = "[secret: groq_key]" },
        .{
            .input = "\"AIza" ++ "SyD3x4mpl3K3y_f0r-T3st1ng0nlyAbCdE\"",
            .want = "\"[secret: google_key]\"",
        },
        .{ .input = "id: AKIA" ++ "IOSFODNN7EXAMPLE.", .want = "id: [secret: aws_access_key]." },
        .{
            .input = "aws_secret_access_key = " ++ "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            .want = "aws_secret_access_key = [secret: aws_secret]",
        },
        .{
            .input = "ghp_" ++ "1234567890abcdefghijABCDEFGHIJ123456",
            .want = "[secret: github_token]",
        },
        .{
            .input = "github_pat_" ++ "11ABCDEFG0123456789_abcdefghijklmnop",
            .want = "[secret: github_token]",
        },
        .{ .input = "glpat-" ++ "x9Y8z7W6v5U4t3S2r1Q0", .want = "[secret: gitlab_token]" },
        .{
            .input = "xoxb-" ++ "123456789012-1234567890123-AbCdEfGhIjKlMnOp",
            .want = "[secret: slack_token]",
        },
        .{
            .input = "t=eyJ" ++ "hbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0." ++
                "dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U;",
            .want = "t=[secret: jwt];",
        },
        .{
            .input = "Authorization: Bearer " ++ "abc123DEF456ghi789JKL012",
            .want = "Authorization: Bearer [secret: bearer_token]",
        },
        .{
            .input = "a\n" ++ dash5 ++ "BEGIN RSA " ++ "PRIVATE KEY" ++ dash5 ++
                "\nMIIEowIBAAKCAQEA\n" ++
                dash5 ++ "END RSA " ++ "PRIVATE KEY" ++ dash5 ++ "\nb",
            .want = "a\n[secret: private_key]\nb",
        },
        .{
            .input = dash5 ++ "BEGIN " ++ "PRIVATE KEY" ++ dash5 ++ "\nMIIEvQIBADANBg",
            .want = "[secret: private_key]",
        },
        .{
            .input = "DB_PASSWORD=" ++ "hunter2hunter2X9",
            .want = "DB_PASSWORD=[secret: password]",
        },
        .{
            .input = "{\"api_key\": \"" ++ "Zx81kq02mm73Lp4\"}",
            .want = "{\"api_key\": \"[secret: api_key]\"}",
        },
        .{
            .input = "accessToken: " ++ "a8f9e7d6c5b4a3f2e1d0",
            .want = "accessToken: [secret: token]",
        },
        .{
            .input = "client_secret := '" ++ "s3cr3t-v4lue-123'",
            .want = "client_secret := '[secret: secret]'",
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        const got = try mask(arena, case.input, null);
        try testing.expectEqual(1, got.count);
        const want = try std.mem.concat(arena, u8, &.{ case.want, ONE });
        try testing.expectEqualStrings(want, got.text);
    }
}

test "secret mask: the reference hashes and ids stay the same bytes, not a copy" {
    const keep = [_][]const u8{
        "commit 706add62b4f1c3e9a8d7b6c5f4e3d2c1b0a9f8e7",
        "id 123e4567-e89b-12d3-a456-426614174000",
        "data = \"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9" ++
            "awAAAABJRU5ErkJggg==\"",
        "toolu_01A09q90qw90lq917835lq9 chatcmpl-8xYz123abc456def789 yw_37e965c0ec818f8d",
        "task-1234567890abcdefghij desk-1234567890abcdefghijkl",
        "max_tokens: 4096\ntoken := next_token(p)\npassword: string\ntoken = tokens[12345678901]",
        "sk-learn-is-a-python-library-name and the secret_mask proc",
        "sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        "AKIA is a prefix; AKIA" ++ "SHORT1",
        "Bearer token",
    };
    for (keep) |text| {
        const got = try mask(testing.allocator, text, null);
        try testing.expectEqual(0, got.count);
        try testing.expectEqual(text.ptr, got.text.ptr);
        try testing.expectEqual(text.len, got.text.len);
    }
}

test "secret mask: a result's text is masked once; the masked text has nothing left" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = "plain output\nline 2";
    const kept = try mask(arena, plain, null);
    try testing.expectEqualStrings(plain, kept.text);
    const masked = try mask(
        arena,
        "a=" ++ "ghp_1234567890abcdefghijABCDEFGHIJ123456 b=" ++ "AKIA" ++ "IOSFODNN7EXAMPLE",
        null,
    );
    try testing.expectEqual(2, masked.count);
    try testing.expectEqualStrings(
        "a=[secret: github_token] b=[secret: aws_access_key]\n[ymir: 2 secrets masked]",
        masked.text,
    );
    const again = try mask(arena, masked.text, null);
    try testing.expectEqual(0, again.count);
    try testing.expectEqual(masked.text.ptr, again.text.ptr);
}

test "secret mask: protected env envelope round-trips and rejects malformed payloads" {
    const gpa = testing.allocator;
    const raw_cipher = "opaque\x00cipher\xffbytes";
    const env = try encode_protected_envelope(gpa, raw_cipher);
    defer gpa.free(env);
    try testing.expectEqual(EnvStorage.dpapi_v1, detect_env_storage(env));
    try testing.expectEqual(EnvStorage.plain, detect_env_storage("API_KEY=plain123456\n"));

    const decoded = try decode_protected_envelope(gpa, env);
    defer gpa.free(decoded);
    try testing.expectEqualStrings(raw_cipher, decoded);

    // CRLF header variant is also detected and decoded cleanly.
    const crlf = try std.mem.replaceOwned(u8, gpa, env, "\n", "\r\n");
    defer gpa.free(crlf);
    try testing.expectEqual(EnvStorage.dpapi_v1, detect_env_storage(crlf));
    const decoded_crlf = try decode_protected_envelope(gpa, crlf);
    defer gpa.free(decoded_crlf);
    try testing.expectEqualStrings(raw_cipher, decoded_crlf);

    // Reject missing header, empty body, and corrupt base64.
    try testing.expectError(error.InvalidFormat, decode_protected_envelope(gpa, "API_KEY=abc\n"));
    try testing.expectError(
        error.InvalidFormat,
        decode_protected_envelope(gpa, ENV_FILE_PROTECTED_HEADER ++ "\n"),
    );
    try testing.expectError(
        error.InvalidFormat,
        decode_protected_envelope(gpa, ENV_FILE_PROTECTED_HEADER ++ "not!valid!b64\n"),
    );
}

test "secret mask: hardened env file round-trips masking and enforces platform protection" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const path = try std.fs.path.join(gpa, &.{ base, "sub", "env" });
    defer gpa.free(path);

    const secret_val = "win_hardened_tok_987654";
    const content = "# provider secrets\nexport API_TOKEN=\"" ++ secret_val ++
        "\"\nPLAIN_NAME=visible9999\n";
    try write_env_file(gpa, io, path, content);

    // Round-trip read returns exact plaintext.
    const roundtrip = try read_env_file(gpa, io, path, 64 << 10);
    defer gpa.free(roundtrip);
    try testing.expectEqualStrings(content, roundtrip);

    // Loading directly via add_env_file masks secret values and leaves non-secrets alone.
    var known: Known = .{};
    defer known.deinit(gpa);
    try known.add_env_file(gpa, io, path, 64 << 10);
    known.sort();
    try expect_masked(
        "[secret: api_token] visible9999\n[ymir: 1 secret masked]",
        secret_val ++ " visible9999",
        &known,
    );

    // Raw on-disk file checks: platform-specific protection and transparent add_env_text.
    const on_disk = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 10));
    defer gpa.free(on_disk);
    if (builtin.os.tag == .windows) {
        try testing.expectEqual(EnvStorage.dpapi_v1, detect_env_storage(on_disk));
        try testing.expect(std.mem.find(u8, on_disk, secret_val) == null);
        // Transparent read-back through add_env_text (used by runner secret refresh).
        var from_raw: Known = .{};
        defer from_raw.deinit(gpa);
        try from_raw.add_env_text(gpa, on_disk);
        from_raw.sort();
        try expect_masked(
            "[secret: api_token]\n[ymir: 1 secret masked]",
            secret_val,
            &from_raw,
        );
        // File ACL matches owner-only protected DACL policy.
        const folder = std.fs.path.dirname(path).?;
        try @import("../store/private_windows.zig").check_existing(folder, path);
    } else {
        try testing.expectEqual(EnvStorage.plain, detect_env_storage(on_disk));
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
        try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
        // by add_env_text.
        const foreign = try encode_protected_envelope(gpa, "dpapi-ciphertext");
        defer gpa.free(foreign);
        try testing.expectError(
            error.UnsupportedProtection,
            unprotect_env_bytes(gpa, foreign),
        );
        var ignored: Known = .{};
        defer ignored.deinit(gpa);
        try ignored.add_env_text(gpa, foreign);
        try testing.expectEqual(@as(usize, 0), ignored.items.items.len);
    }

    // Overwrite atomically leaves no temporary files behind and keeps protection intact.
    const updated = "DB_PASSWORD=rotated_pw_2468\n";
    try write_env_file(gpa, io, path, updated);
    const after = try read_env_file(gpa, io, path, 64 << 10);
    defer gpa.free(after);
    try testing.expectEqualStrings(updated, after);
    if (builtin.os.tag != .windows) {
        const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
        try testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    }
    var sub_dir = try tmp.dir.openDir(io, "sub", .{ .iterate = true });
    defer sub_dir.close(io);
    var it = sub_dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, ".ymir-secret-env-"));
        count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}
