//! 2-layer streaming and multi-encoding redaction engine for vaulted credentials.
//!
//! Layer 1 (`StreamRedactor`) redacts arbitrary chunked byte streams with a bounded overlap tail
//! buffer (`R = max_needle_len`) and zero split-chunk bypass. Layer 2 (`redact_slice`,
//! `SinkWriter`) reuses the same engine for one-shot outputs, headers, and streaming spill files.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const flate = std.compress.flate;
const types = @import("types.zig");

/// Fixed replacement token emitted for every redacted secret occurrence.
pub const REDACTED_MARKER = "[REDACTED]";
/// Maximum concurrent active secrets compiled into one `Redactor`.
pub const REDACT_SECRETS_MAX: u32 = types.ACTIVE_SECRETS_MAX;
/// Maximum deduplicated needles generated per active secret across all encoding forms.
pub const NEEDLES_PER_SECRET_MAX: u32 = 24;
/// Hard ceiling on total deduplicated needles held by one `Redactor`.
pub const NEEDLES_TOTAL_MAX: u32 = REDACT_SECRETS_MAX * NEEDLES_PER_SECRET_MAX;
/// Maximum length of a single compiled needle in bytes.
pub const NEEDLE_BYTES_MAX: usize = types.NEEDLE_BYTES_MAX;
/// Minimum invariant Base64 character length for 3-phase shifted interior needles.
pub const BASE64_SHIFTED_MIN_CHARS: usize = 12;
/// Streaming redactor scan chunk size in bytes.
pub const STREAM_CHUNK_BYTES: usize = types.STREAM_CHUNK_BYTES;
/// Maximum Base64 credential token length buffered for `Basic <b64>` decoded payload inspection.
pub const BASIC_TOKEN_BYTES_MAX: usize = 12 * 1024;
/// Maximum decoded byte length corresponding to `BASIC_TOKEN_BYTES_MAX`.
const BASIC_DECODED_BYTES_MAX: usize = (BASIC_TOKEN_BYTES_MAX / 4) * 3;
/// Maximum HTTP header/trailer block accepted for obs-fold normalization.
pub const HEADER_BLOCK_BYTES_MAX: usize = 256 * 1024;
/// Default ceiling on decoded stream bytes before rejecting potential decompression bombs.
pub const DECOMPRESS_BYTES_MAX_DEFAULT: usize = 16 * 1024 * 1024;

const CONTEXT_RING_BYTES: usize = 16;

/// One active secret supplied to `Redactor.init`.
pub const SecretInput = struct {
    bytes: []const u8,
    strength: types.SecretStrength,
};

/// One compiled, deduplicated needle owned by a `Redactor`.
pub const Needle = struct {
    bytes: []u8,
    form: types.RedactForm,
    strength: types.SecretStrength,
    secret_index: u16,
};

/// Supported HTTP body compression containers decoded before Layer 1 redaction.
pub const CompressionKind = enum(u8) {
    identity,
    gzip,
    zlib,
    raw_deflate,
};

pub const InitError = Allocator.Error || types.SecretError || error{
    TooManySecrets,
    NeedleLimitExceeded,
};

pub const RedactError = Allocator.Error || Io.Writer.Error;

pub const HeaderError = Allocator.Error || Io.Writer.Error || error{
    HeaderTooLarge,
};

pub const ParseEncodingError = error{
    UnknownContentEncoding,
};

pub const DecodeStreamError = Allocator.Error || Io.Writer.Error || error{
    DecompressionFailed,
    DecompressedLimitExceeded,
};

/// Builds a `SecretInput` by classifying `bytes` with `types.classify_strength`.
pub fn secret_input(bytes: []const u8) types.SecretError!SecretInput {
    return .{
        .bytes = bytes,
        .strength = try types.classify_strength(bytes),
    };
}

/// Parses an HTTP `Content-Encoding` token into a closed-set `CompressionKind`.
pub fn parse_content_encoding(raw: []const u8) ParseEncodingError!CompressionKind {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "identity") or trimmed.len == 0) return .identity;
    if (std.ascii.eqlIgnoreCase(trimmed, "gzip") or std.ascii.eqlIgnoreCase(trimmed, "x-gzip")) {
        return .gzip;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "deflate") or std.ascii.eqlIgnoreCase(trimmed, "zlib")) {
        return .zlib;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "raw_deflate")) return .raw_deflate;
    return error.UnknownContentEncoding;
}

const BucketRange = struct {
    start: u16 = 0,
    len: u16 = 0,
};

const BucketEntry = struct {
    needle_idx: u16,
    len: u32,
    second_byte: u8,
    strength: types.SecretStrength,
};

/// Compiled multi-encoding needle set and first-byte length-descending index.
pub const Redactor = struct {
    needles: []Needle,
    bucket_entries: []BucketEntry,
    buckets: [256]BucketRange,
    max_needle_len: usize,

    /// Compiles and deduplicates raw and encoded needles for up to `REDACT_SECRETS_MAX` secrets.
    pub fn init(gpa: Allocator, secrets: []const SecretInput) InitError!Redactor {
        if (secrets.len > REDACT_SECRETS_MAX) return error.TooManySecrets;

        const max_cap = @min(secrets.len * NEEDLES_PER_SECRET_MAX, NEEDLES_TOTAL_MAX);
        var builder = try NeedleBuilder.init(gpa, max_cap);
        errdefer builder.deinit_all(gpa);

        for (secrets, 0..) |entry, idx| {
            if (entry.bytes.len == 0) return error.SecretTooShort;
            if (entry.bytes.len > types.SECRET_MAX_BYTES) return error.SecretTooLong;
            // Enforce standalone guard for short secrets (< SECRET_MIN_BYTES) even if mislabeled.
            const eff_strength: types.SecretStrength = if (entry.bytes.len < types.SECRET_MIN_BYTES)
                .weak
            else
                entry.strength;
            try expand_secret_needles(gpa, &builder, entry.bytes, eff_strength, @intCast(idx));
        }

        const needles = try builder.to_exact_slice(gpa);
        errdefer free_needle_slice(gpa, needles);

        var max_len: usize = 0;
        var counts: [256]u16 = @splat(0);
        defer std.crypto.secureZero(u16, &counts);
        for (needles) |needle| {
            assert(needle.bytes.len > 0);
            if (needle.bytes.len > max_len) max_len = needle.bytes.len;
            counts[needle.bytes[0]] += 1;
        }

        var buckets: [256]BucketRange = @splat(.{});
        var cursor: u16 = 0;
        for (0..256) |b| {
            buckets[b] = .{ .start = cursor, .len = counts[b] };
            cursor += counts[b];
        }

        const bucket_entries = try gpa.alloc(BucketEntry, needles.len);
        errdefer {
            zeroize_bucket_entries(bucket_entries);
            gpa.free(bucket_entries);
        }

        var write_pos: [256]u16 = @splat(0);
        defer std.crypto.secureZero(u16, &write_pos);
        for (0..256) |b| write_pos[b] = buckets[b].start;

        for (needles, 0..) |needle, idx| {
            const first = needle.bytes[0];
            const slot = write_pos[first];
            write_pos[first] += 1;
            bucket_entries[slot] = .{
                .needle_idx = @intCast(idx),
                .len = @intCast(needle.bytes.len),
                .second_byte = if (needle.bytes.len >= 2) needle.bytes[1] else 0,
                .strength = needle.strength,
            };
        }

        // Sort every first-byte bucket by length descending (`.strong` before `.weak` on ties)
        // so the first accepted match at any start position is guaranteed leftmost-longest.
        for (buckets) |range| {
            if (range.len <= 1) continue;
            const slice = bucket_entries[range.start .. range.start + range.len];
            std.mem.sort(BucketEntry, slice, {}, bucket_entry_less_than);
        }

        return .{
            .needles = needles,
            .bucket_entries = bucket_entries,
            .buckets = buckets,
            .max_needle_len = max_len,
        };
    }

    pub fn is_empty(self: *const Redactor) bool {
        return self.needles.len == 0;
    }

    /// Zeroizes every compiled needle buffer and prefix index in place via `secureZero`.
    pub fn zeroize(self: *Redactor) void {
        for (self.needles) |needle| {
            if (needle.bytes.len > 0) std.crypto.secureZero(u8, needle.bytes);
        }
        zeroize_bucket_entries(self.bucket_entries);
        std.crypto.secureZero(u8, std.mem.asBytes(&self.buckets));
        self.max_needle_len = 0;
    }

    /// Zeroizes all needle material and frees owned memory.
    pub fn deinit(self: *Redactor, gpa: Allocator) void {
        self.zeroize();
        for (self.needles) |needle| {
            if (needle.bytes.len > 0) gpa.free(needle.bytes);
        }
        if (self.needles.len > 0) {
            std.crypto.secureZero(u8, std.mem.sliceAsBytes(self.needles));
            gpa.free(self.needles);
        }
        if (self.bucket_entries.len > 0) gpa.free(self.bucket_entries);
        self.* = undefined;
    }
};

const BasicState = enum(u8) {
    none,
    expect_token,
};

/// Bounded rolling context state for weak-secret boundary and header/field checks.
/// Never stores redacted secret bytes; maintains only non-secret prefix tokens and flags.
const ContextState = struct {
    prev_byte: ?u8 = null,
    recent: [CONTEXT_RING_BYTES]u8 = @splat(0),
    recent_len: u8 = 0,
    in_header_ctx: bool = false,
    in_field_ctx: bool = false,
    in_basic_payload: bool = false,
    basic_state: BasicState = .none,

    fn reset(self: *ContextState) void {
        self.zeroize();
        self.* = .{};
    }

    fn zeroize(self: *ContextState) void {
        std.crypto.secureZero(u8, &self.recent);
        self.prev_byte = null;
        self.recent_len = 0;
        self.in_header_ctx = false;
        self.in_field_ctx = false;
        self.in_basic_payload = false;
        self.basic_state = .none;
    }

    fn in_secret_context(self: *const ContextState) bool {
        return self.in_header_ctx or self.in_field_ctx or self.in_basic_payload;
    }

    fn allows_weak(self: *const ContextState, right_byte: ?u8) bool {
        if (self.in_secret_context()) return true;
        const left_ok = if (self.prev_byte) |b| is_standalone_delimiter(b) else true;
        const right_ok = if (right_byte) |b| is_standalone_delimiter(b) else true;
        return left_ok and right_ok;
    }

    fn feed_byte(self: *ContextState, byte: u8) void {
        self.prev_byte = byte;
        if (byte == '\n' or byte == '\r') {
            self.in_header_ctx = false;
            self.in_field_ctx = false;
            self.basic_state = .none;
            self.recent_len = 0;
            return;
        }

        if (is_field_terminator(byte)) self.in_field_ctx = false;
        if (byte != ' ' and byte != '\t') self.basic_state = .none;

        const lower = std.ascii.toLower(byte);
        if (self.recent_len < CONTEXT_RING_BYTES) {
            self.recent[self.recent_len] = lower;
            self.recent_len += 1;
        } else {
            @memmove(self.recent[0 .. CONTEXT_RING_BYTES - 1], self.recent[1..CONTEXT_RING_BYTES]);
            self.recent[CONTEXT_RING_BYTES - 1] = lower;
        }

        const win = self.recent[0..self.recent_len];
        if (byte == ':') {
            if (ends_with_header_prefix(win, "authorization:") or
                ends_with_header_prefix(win, "x-api-key:"))
            {
                self.in_header_ctx = true;
            }
        } else if (byte == '=') {
            if (ends_with_field_prefix(win, "token=") or
                ends_with_field_prefix(win, "password="))
            {
                self.in_field_ctx = true;
            }
        } else if (byte == ' ' or byte == '\t') {
            if (ends_with_word_boundary(win, "basic ") or
                ends_with_word_boundary(win, "basic\t"))
            {
                self.basic_state = .expect_token;
            }
        }
    }

    fn advance_redacted(self: *ContextState, redacted_span: []const u8) void {
        // Keep active header/field context unless the redacted span crossed a line break.
        if (std.mem.findAny(u8, redacted_span, "\r\n") != null) {
            self.feed_byte('\n');
            return;
        }
        self.prev_byte = ']';
        self.basic_state = .none;
        self.recent_len = 0;
    }
};

/// Layer 1 chunk-safe streaming redactor with bounded `O(R + C)` working memory.
///
/// [review:policy] Overlap tail size `R = max_needle_len` guarantees every match starting before
/// `safe_end = w - R` lies strictly inside the scan window along with its right lookahead byte
/// `W[e]`, preventing split-chunk leaks and weak-secret boundary fragmentation. In `Basic ` auth
/// contexts, the scan window holds up to `BASIC_TOKEN_BYTES_MAX` bytes so Base64 credentials
/// split across arbitrary chunks are decoded into a zeroized scratch buffer and redacted whole.
pub const StreamRedactor = struct {
    buf: []u8,
    decode_buf: []u8,
    tail_len: usize,
    max_needle_len: usize,
    ctx: ContextState,
    finished: bool,

    pub fn init(gpa: Allocator, redactor: *const Redactor) Allocator.Error!StreamRedactor {
        const max_len = redactor.max_needle_len;
        if (max_len == 0) {
            return .{
                .buf = &.{},
                .decode_buf = &.{},
                .tail_len = 0,
                .max_needle_len = 0,
                .ctx = .{},
                .finished = false,
            };
        }
        const hold_cap = @max(max_len, BASIC_TOKEN_BYTES_MAX);
        const cap = hold_cap + STREAM_CHUNK_BYTES;
        const buf = try gpa.alloc(u8, cap);
        errdefer {
            std.crypto.secureZero(u8, buf);
            gpa.free(buf);
        }
        const decode_buf = try gpa.alloc(u8, BASIC_DECODED_BYTES_MAX);
        return .{
            .buf = buf,
            .decode_buf = decode_buf,
            .tail_len = 0,
            .max_needle_len = max_len,
            .ctx = .{},
            .finished = false,
        };
    }

    pub fn zeroize(self: *StreamRedactor) void {
        if (self.buf.len > 0) std.crypto.secureZero(u8, self.buf);
        if (self.decode_buf.len > 0) std.crypto.secureZero(u8, self.decode_buf);
        self.ctx.zeroize();
        self.tail_len = 0;
    }

    pub fn reset(self: *StreamRedactor) void {
        self.zeroize();
        self.finished = false;
    }

    pub fn deinit(self: *StreamRedactor, gpa: Allocator) void {
        self.zeroize();
        if (self.buf.len > 0) gpa.free(self.buf);
        if (self.decode_buf.len > 0) gpa.free(self.decode_buf);
        self.* = undefined;
    }

    /// Feeds an arbitrary chunk into the streaming redactor, emitting only safe redacted bytes.
    pub fn feed(
        self: *StreamRedactor,
        redactor: *const Redactor,
        chunk: []const u8,
        out: *Io.Writer,
    ) Io.Writer.Error!void {
        assert(!self.finished);
        assert(self.max_needle_len == redactor.max_needle_len);
        if (chunk.len == 0) return;
        if (self.max_needle_len == 0) {
            try out.writeAll(chunk);
            return;
        }

        const r = self.max_needle_len;
        const hold_cap = @max(r, BASIC_TOKEN_BYTES_MAX);
        var offset: usize = 0;
        while (offset < chunk.len) {
            const avail = self.buf.len - self.tail_len;
            const take = @min(avail, chunk.len - offset);
            assert(take > 0);

            const w = self.tail_len + take;
            @memcpy(self.buf[self.tail_len..w], chunk[offset .. offset + take]);
            offset += take;

            const safe_end = if (w > r) w - r else 0;
            const consumed = try self.scan_and_emit(redactor, self.buf[0..w], safe_end, false, out);
            const remain = w - consumed;
            assert(remain <= hold_cap);
            if (remain > 0 and consumed > 0) {
                @memmove(self.buf[0..remain], self.buf[consumed..w]);
            }
            if (w > remain) {
                std.crypto.secureZero(u8, self.buf[remain..w]);
            }
            self.tail_len = remain;
        }
    }

    /// Flushes and redacts the remaining overlap tail at EOF, then zeroizes buffered bytes.
    pub fn finish(
        self: *StreamRedactor,
        redactor: *const Redactor,
        out: *Io.Writer,
    ) Io.Writer.Error!void {
        if (self.finished) return;
        assert(self.max_needle_len == redactor.max_needle_len);
        self.finished = true;
        if (self.tail_len == 0) return;

        const w = self.tail_len;
        const consumed = try self.scan_and_emit(redactor, self.buf[0..w], w, true, out);
        assert(consumed == w);
        std.crypto.secureZero(u8, self.buf[0..w]);
        self.tail_len = 0;
    }

    fn scan_and_emit(
        self: *StreamRedactor,
        redactor: *const Redactor,
        window: []const u8,
        safe_end: usize,
        is_eof: bool,
        out: *Io.Writer,
    ) Io.Writer.Error!usize {
        var pos: usize = 0;
        var emit_start: usize = 0;

        while (pos < safe_end) {
            if (self.ctx.basic_state == .expect_token and is_base64_token_byte(window[pos])) {
                var tok_end = pos;
                while (tok_end < window.len and
                    is_base64_token_byte(window[tok_end]) and
                    tok_end - pos < BASIC_TOKEN_BYTES_MAX) : (tok_end += 1)
                {}

                const token_complete = tok_end < window.len or is_eof or
                    (tok_end - pos == BASIC_TOKEN_BYTES_MAX);
                if (!token_complete) break;

                if (basic_token_contains_secret(redactor, window[pos..tok_end], self.decode_buf)) {
                    if (pos > emit_start) {
                        try out.writeAll(window[emit_start..pos]);
                    }
                    try out.writeAll(REDACTED_MARKER);
                    self.ctx.advance_redacted(window[pos..tok_end]);
                    pos = tok_end;
                    emit_start = pos;
                    continue;
                }
                self.ctx.basic_state = .none;
            }

            if (find_match_at(redactor, window, pos, &self.ctx)) |match_len| {
                if (pos > emit_start) {
                    try out.writeAll(window[emit_start..pos]);
                }
                try out.writeAll(REDACTED_MARKER);
                self.ctx.advance_redacted(window[pos .. pos + match_len]);
                pos += match_len;
                emit_start = pos;
            } else {
                self.ctx.feed_byte(window[pos]);
                pos += 1;
            }
        }

        if (pos > emit_start) {
            try out.writeAll(window[emit_start..pos]);
        }
        return pos;
    }
};

/// Layer 2 streaming sink wrapper suitable for spill files and `std.Io.Writer` pipelines.
/// Zero unredacted bytes are written to `sink` or buffered outside `StreamRedactor`.
pub const SinkWriter = struct {
    stream: StreamRedactor,
    /// Borrowed compiled redactor; must outlive this stack-scoped sink writer.
    redactor: *const Redactor,
    /// Borrowed downstream sink (for example a spill file writer); must outlive this writer.
    sink: *Io.Writer,
    /// Unbuffered `std.Io.Writer` interface forwarding directly into `stream`.
    writer: Io.Writer,

    const VTABLE: Io.Writer.VTable = .{
        .drain = drain_impl,
    };

    pub fn init(
        gpa: Allocator,
        redactor: *const Redactor,
        sink: *Io.Writer,
    ) Allocator.Error!SinkWriter {
        return .{
            .stream = try StreamRedactor.init(gpa, redactor),
            .redactor = redactor,
            .sink = sink,
            .writer = .{
                .vtable = &VTABLE,
                .buffer = &.{},
                .end = 0,
            },
        };
    }

    pub fn write_all(self: *SinkWriter, bytes: []const u8) Io.Writer.Error!void {
        try self.stream.feed(self.redactor, bytes, self.sink);
    }

    pub fn finish(self: *SinkWriter) Io.Writer.Error!void {
        try self.stream.finish(self.redactor, self.sink);
        try self.sink.flush();
    }

    pub fn deinit(self: *SinkWriter, gpa: Allocator) void {
        self.stream.deinit(gpa);
        self.* = undefined;
    }

    fn drain_impl(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *SinkWriter = @fieldParentPtr("writer", w);
        assert(data.len > 0);
        if (w.end > 0) {
            try self.stream.feed(self.redactor, w.buffer[0..w.end], self.sink);
            w.end = 0;
        }
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            try self.stream.feed(self.redactor, slice, self.sink);
            consumed += slice.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.stream.feed(self.redactor, last, self.sink);
            consumed += last.len;
        }
        return consumed;
    }
};

/// Layer 2 one-shot redaction helper for tool outputs, errors, audit rows, and handoff payloads.
pub fn redact_slice(gpa: Allocator, redactor: *const Redactor, input: []const u8) RedactError![]u8 {
    if (input.len == 0) return gpa.alloc(u8, 0);
    if (redactor.is_empty()) return gpa.dupe(u8, input);

    var out: Io.Writer.Allocating = try .initCapacity(gpa, input.len);
    errdefer out.deinit();

    var stream = try StreamRedactor.init(gpa, redactor);
    defer stream.deinit(gpa);

    try stream.feed(redactor, input, &out.writer);
    try stream.finish(redactor, &out.writer);
    return out.toOwnedSlice();
}

/// Decompresses an HTTP body stream (`gzip`, `zlib`, `raw_deflate`, or `identity`) directly into
/// `StreamRedactor` so compressed secret echoes never reach callers unredacted.
///
/// [review:policy] Enforces `max_decoded_bytes` and zeroizes both the inflate history window and
/// chunk scratch buffer on every exit path.
pub fn redact_decoded_reader(
    gpa: Allocator,
    redactor: *const Redactor,
    encoding: CompressionKind,
    reader: *Io.Reader,
    out: *Io.Writer,
    max_decoded_bytes: usize,
) DecodeStreamError!usize {
    var stream = try StreamRedactor.init(gpa, redactor);
    defer stream.deinit(gpa);

    const chunk_buf = try gpa.alloc(u8, STREAM_CHUNK_BYTES);
    defer {
        std.crypto.secureZero(u8, chunk_buf);
        gpa.free(chunk_buf);
    }

    if (encoding == .identity) {
        const total = try pump_reader_to_stream(
            reader,
            &stream,
            redactor,
            out,
            chunk_buf,
            max_decoded_bytes,
        );
        try stream.finish(redactor, out);
        return total;
    }

    const container: flate.Container = switch (encoding) {
        .gzip => .gzip,
        .zlib => .zlib,
        .raw_deflate => .raw,
        .identity => unreachable,
    };

    const window = try gpa.alloc(u8, flate.max_window_len);
    defer {
        std.crypto.secureZero(u8, window);
        gpa.free(window);
    }

    // Heap-allocate Decompress (~16 KiB Huffman tables) to keep stack usage bounded.
    const dec = try gpa.create(flate.Decompress);
    defer {
        std.crypto.secureZero(u8, std.mem.asBytes(dec));
        gpa.destroy(dec);
    }
    dec.* = flate.Decompress.init(reader, container, window);

    const total = try pump_reader_to_stream(
        &dec.reader,
        &stream,
        redactor,
        out,
        chunk_buf,
        max_decoded_bytes,
    );
    if (dec.err != null) return error.DecompressionFailed;
    try stream.finish(redactor, out);
    return total;
}

/// Convenience wrapper over `redact_decoded_reader` for an in-memory compressed slice.
pub fn redact_decoded_slice(
    gpa: Allocator,
    redactor: *const Redactor,
    encoding: CompressionKind,
    compressed: []const u8,
    max_decoded_bytes: usize,
) DecodeStreamError![]u8 {
    var in: Io.Reader = .fixed(compressed);
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();

    _ = try redact_decoded_reader(
        gpa,
        redactor,
        encoding,
        &in,
        &out.writer,
        max_decoded_bytes,
    );
    return out.toOwnedSlice();
}

fn obs_fold_newline_len(raw: []const u8, i: usize) ?usize {
    if (raw[i] == '\r' and i + 2 < raw.len and raw[i + 1] == '\n' and
        (raw[i + 2] == ' ' or raw[i + 2] == '\t'))
    {
        return 2;
    }
    if (raw[i] == '\n' and i + 1 < raw.len and
        (raw[i + 1] == ' ' or raw[i + 1] == '\t'))
    {
        return 1;
    }
    return null;
}

/// Normalizes obsolete HTTP header/trailer line folding (`CRLF/LF` + SP/HTAB -> single SP).
pub fn unfold_http_headers(gpa: Allocator, raw: []const u8) HeaderError![]u8 {
    if (raw.len > HEADER_BLOCK_BYTES_MAX) return error.HeaderTooLarge;

    var exact_len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (obs_fold_newline_len(raw, i)) |nl_len| {
            i += nl_len;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
            exact_len += 1;
            continue;
        }
        exact_len += 1;
        i += 1;
    }

    const out = try gpa.alloc(u8, exact_len);
    errdefer {
        if (out.len > 0) std.crypto.secureZero(u8, out);
        gpa.free(out);
    }

    var pos: usize = 0;
    i = 0;
    while (i < raw.len) {
        if (obs_fold_newline_len(raw, i)) |nl_len| {
            i += nl_len;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
            out[pos] = ' ';
            pos += 1;
            continue;
        }
        out[pos] = raw[i];
        pos += 1;
        i += 1;
    }
    assert(pos == exact_len);
    return out;
}

/// Normalizes HTTP header/trailer folding and redacts the unfolded block in one pass.
pub fn redact_http_headers(
    gpa: Allocator,
    redactor: *const Redactor,
    raw_headers: []const u8,
) HeaderError![]u8 {
    const unfolded = try unfold_http_headers(gpa, raw_headers);
    defer {
        if (unfolded.len > 0) std.crypto.secureZero(u8, unfolded);
        gpa.free(unfolded);
    }
    return redact_slice(gpa, redactor, unfolded);
}

fn pump_reader_to_stream(
    reader: *Io.Reader,
    stream: *StreamRedactor,
    redactor: *const Redactor,
    out: *Io.Writer,
    chunk_buf: []u8,
    max_decoded_bytes: usize,
) DecodeStreamError!usize {
    var total: usize = 0;
    while (true) {
        const n = reader.readSliceShort(chunk_buf) catch return error.DecompressionFailed;
        if (n == 0) break;
        if (n > max_decoded_bytes or total > max_decoded_bytes - n) {
            return error.DecompressedLimitExceeded;
        }
        total += n;
        try stream.feed(redactor, chunk_buf[0..n], out);
    }
    return total;
}

fn find_match_at(
    redactor: *const Redactor,
    window: []const u8,
    pos: usize,
    ctx: *const ContextState,
) ?usize {
    const range = redactor.buckets[window[pos]];
    if (range.len == 0) return null;

    const entries = redactor.bucket_entries[range.start .. range.start + range.len];
    const remaining = window.len - pos;
    for (entries) |entry| {
        if (entry.len > remaining) continue;
        if (entry.len >= 2 and window[pos + 1] != entry.second_byte) continue;
        const needle = redactor.needles[entry.needle_idx];
        if (!std.mem.eql(u8, window[pos .. pos + entry.len], needle.bytes)) continue;

        switch (entry.strength) {
            .strong => return entry.len,
            .weak => {
                const end = pos + entry.len;
                const right_byte: ?u8 = if (end < window.len) window[end] else null;
                if (ctx.allows_weak(right_byte)) return entry.len;
            },
        }
    }
    return null;
}

fn is_word_byte(b: u8) bool {
    return (b >= 'a' and b <= 'z') or
        (b >= 'A' and b <= 'Z') or
        (b >= '0' and b <= '9') or
        b == '_' or b == '-';
}

fn is_standalone_delimiter(b: u8) bool {
    if (is_word_byte(b)) return false;
    // Path separators keep filesystem paths like `/dev/null` intact for weak secrets.
    if (b == '/' or b == '\\') return false;
    return true;
}

fn is_field_terminator(b: u8) bool {
    return switch (b) {
        ' ', '\t', '&', ';', ',', '"', '\'', ')', ']', '}', '<', '>', '\r', '\n' => true,
        else => false,
    };
}

fn is_base64_token_byte(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or
        (b >= 'a' and b <= 'z') or
        (b >= '0' and b <= '9') or
        b == '+' or b == '/' or b == '-' or b == '_' or b == '=';
}

fn decode_basic_token(token: []const u8, dst: []u8) ?[]u8 {
    if (token.len == 0 or token.len > BASIC_TOKEN_BYTES_MAX) return null;
    const has_url = std.mem.findAny(u8, token, "-_") != null;
    const has_std = std.mem.findAny(u8, token, "+/") != null;
    if (has_url and has_std) return null;
    const has_pad = std.mem.findScalar(u8, token, '=') != null;

    const decoder: std.base64.Base64Decoder = if (has_url)
        (if (has_pad) std.base64.url_safe.Decoder else std.base64.url_safe_no_pad.Decoder)
    else
        (if (has_pad) std.base64.standard.Decoder else std.base64.standard_no_pad.Decoder);

    const decoded_len = decoder.calcSizeForSlice(token) catch return null;
    if (decoded_len == 0 or decoded_len > dst.len) return null;
    decoder.decode(dst[0..decoded_len], token) catch {
        std.crypto.secureZero(u8, dst[0..decoded_len]);
        return null;
    };
    return dst[0..decoded_len];
}

fn basic_token_contains_secret(
    redactor: *const Redactor,
    token: []const u8,
    decode_buf: []u8,
) bool {
    const decoded = decode_basic_token(token, decode_buf) orelse return false;
    defer std.crypto.secureZero(u8, decoded);

    var decoded_ctx: ContextState = .{ .in_basic_payload = true };
    defer decoded_ctx.zeroize();

    for (0..decoded.len) |i| {
        if (find_match_at(redactor, decoded, i, &decoded_ctx) != null) {
            return true;
        }
        decoded_ctx.feed_byte(decoded[i]);
    }
    return false;
}

fn ends_with_header_prefix(win: []const u8, suffix: []const u8) bool {
    if (!std.mem.endsWith(u8, win, suffix)) return false;
    if (win.len == suffix.len) return true;
    const prev = win[win.len - suffix.len - 1];
    return !is_word_byte(prev);
}

fn ends_with_field_prefix(win: []const u8, suffix: []const u8) bool {
    if (!std.mem.endsWith(u8, win, suffix)) return false;
    if (win.len == suffix.len) return true;
    const prev = win[win.len - suffix.len - 1];
    return !std.ascii.isAlphabetic(prev);
}

fn ends_with_word_boundary(win: []const u8, suffix: []const u8) bool {
    if (!std.mem.endsWith(u8, win, suffix)) return false;
    if (win.len == suffix.len) return true;
    const prev = win[win.len - suffix.len - 1];
    return !is_word_byte(prev);
}

fn bucket_entry_less_than(_: void, a: BucketEntry, b: BucketEntry) bool {
    if (a.len != b.len) return a.len > b.len;
    if (a.strength != b.strength) return a.strength == .strong;
    return a.needle_idx < b.needle_idx;
}

fn zeroize_bucket_entries(entries: []BucketEntry) void {
    if (entries.len > 0) {
        std.crypto.secureZero(u8, std.mem.sliceAsBytes(entries));
    }
}

const NeedleBuilder = struct {
    items: []Needle,
    len: usize = 0,

    fn init(gpa: Allocator, max_cap: usize) Allocator.Error!NeedleBuilder {
        const items: []Needle = if (max_cap == 0) &.{} else try gpa.alloc(Needle, max_cap);
        return .{ .items = items, .len = 0 };
    }

    fn slice(self: *const NeedleBuilder) []Needle {
        return self.items[0..self.len];
    }

    fn to_exact_slice(self: *NeedleBuilder, gpa: Allocator) Allocator.Error![]Needle {
        const exact: []Needle = if (self.len == 0) &.{} else try gpa.alloc(Needle, self.len);
        if (self.len > 0) @memcpy(exact, self.items[0..self.len]);
        if (self.items.len > 0) {
            std.crypto.secureZero(u8, std.mem.sliceAsBytes(self.items));
            gpa.free(self.items);
        }
        self.items = &.{};
        self.len = 0;
        return exact;
    }

    fn deinit_all(self: *NeedleBuilder, gpa: Allocator) void {
        for (self.items[0..self.len]) |needle| {
            if (needle.bytes.len > 0) {
                std.crypto.secureZero(u8, needle.bytes);
                gpa.free(needle.bytes);
            }
        }
        if (self.items.len > 0) {
            std.crypto.secureZero(u8, std.mem.sliceAsBytes(self.items));
            gpa.free(self.items);
        }
        self.* = undefined;
    }
};

fn free_needle_slice(gpa: Allocator, slice: []Needle) void {
    for (slice) |needle| {
        if (needle.bytes.len > 0) {
            std.crypto.secureZero(u8, needle.bytes);
            gpa.free(needle.bytes);
        }
    }
    if (slice.len > 0) {
        std.crypto.secureZero(u8, std.mem.sliceAsBytes(slice));
        gpa.free(slice);
    }
}

fn append_needle_dedup(
    gpa: Allocator,
    builder: *NeedleBuilder,
    per_secret_added: *u32,
    candidate: []const u8,
    form: types.RedactForm,
    strength: types.SecretStrength,
    secret_index: u16,
) InitError!void {
    if (candidate.len == 0) return;
    if (candidate.len > NEEDLE_BYTES_MAX) return error.NeedleLimitExceeded;
    for (builder.slice()) |*existing| {
        if (std.mem.eql(u8, existing.bytes, candidate)) {
            if (strength == .strong and existing.strength == .weak) {
                existing.strength = .strong;
            }
            return;
        }
    }
    if (per_secret_added.* >= NEEDLES_PER_SECRET_MAX) return error.NeedleLimitExceeded;
    if (builder.len >= NEEDLES_TOTAL_MAX or builder.len >= builder.items.len) {
        return error.NeedleLimitExceeded;
    }

    const owned = try gpa.dupe(u8, candidate);
    builder.items[builder.len] = .{
        .bytes = owned,
        .form = form,
        .strength = strength,
        .secret_index = secret_index,
    };
    builder.len += 1;
    per_secret_added.* += 1;
}

fn expand_secret_needles(
    gpa: Allocator,
    builder: *NeedleBuilder,
    secret: []const u8,
    strength: types.SecretStrength,
    secret_index: u16,
) InitError!void {
    var added: u32 = 0;

    // 1. Raw secret.
    try append_needle_dedup(gpa, builder, &added, secret, .raw, strength, secret_index);

    // 2. URL percent-encoded (RFC 3986 non-unreserved upper/lower + punctuation-heavy variants).
    try add_percent_variants(gpa, builder, &added, secret, strength, secret_index);

    // 3. Form-encoded (`application/x-www-form-urlencoded`, only distinct when spaces exist).
    if (std.mem.findScalar(u8, secret, ' ') != null) {
        try add_form_plus_variants(gpa, builder, &added, secret, strength, secret_index);
    }

    // 4. JSON-escaped (standard escapes, HTML-safe escapes, and forward-slash escape).
    try add_json_variants(gpa, builder, &added, secret, strength, secret_index);

    // 5. Base64 standard & URL-safe (exact padded/unpadded + strong 3-phase shifted slices).
    try add_base64_variants(gpa, builder, &added, secret, strength, secret_index);
}

fn is_url_unreserved(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or
        (b >= 'a' and b <= 'z') or
        (b >= '0' and b <= '9') or
        b == '.' or b == '_' or b == '~' or b == '-';
}

fn is_alnum(b: u8) bool {
    return (b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9');
}

const PercentMode = enum(u8) {
    rfc3986_upper,
    rfc3986_lower,
    non_alnum_upper,
    all_bytes_upper,
};

fn keep_percent_byte(byte: u8, mode: PercentMode) bool {
    return switch (mode) {
        .rfc3986_upper, .rfc3986_lower => is_url_unreserved(byte),
        .non_alnum_upper => is_alnum(byte),
        .all_bytes_upper => false,
    };
}

fn encode_percent(gpa: Allocator, secret: []const u8, mode: PercentMode) Allocator.Error![]u8 {
    var exact_len: usize = 0;
    for (secret) |byte| {
        exact_len += if (keep_percent_byte(byte, mode)) 1 else 3;
    }

    const out = try gpa.alloc(u8, exact_len);
    errdefer {
        if (out.len > 0) std.crypto.secureZero(u8, out);
        gpa.free(out);
    }
    const digits = switch (mode) {
        .rfc3986_lower => "0123456789abcdef",
        .rfc3986_upper, .non_alnum_upper, .all_bytes_upper => "0123456789ABCDEF",
    };

    var pos: usize = 0;
    for (secret) |byte| {
        if (keep_percent_byte(byte, mode)) {
            out[pos] = byte;
            pos += 1;
        } else {
            out[pos] = '%';
            out[pos + 1] = digits[byte >> 4];
            out[pos + 2] = digits[byte & 0x0f];
            pos += 3;
        }
    }
    assert(pos == exact_len);
    return out;
}

fn add_percent_variants(
    gpa: Allocator,
    builder: *NeedleBuilder,
    added: *u32,
    secret: []const u8,
    strength: types.SecretStrength,
    secret_index: u16,
) InitError!void {
    const upper = try encode_percent(gpa, secret, .rfc3986_upper);
    defer {
        std.crypto.secureZero(u8, upper);
        gpa.free(upper);
    }
    try append_needle_dedup(gpa, builder, added, upper, .url_percent_upper, strength, secret_index);

    const lower = try encode_percent(gpa, secret, .rfc3986_lower);
    defer {
        std.crypto.secureZero(u8, lower);
        gpa.free(lower);
    }
    try append_needle_dedup(gpa, builder, added, lower, .url_percent_lower, strength, secret_index);

    var punct_count: usize = 0;
    var has_unreserved_punct = false;
    for (secret) |byte| {
        if (!is_alnum(byte)) {
            punct_count += 1;
            if (is_url_unreserved(byte)) has_unreserved_punct = true;
        }
    }

    if (has_unreserved_punct) {
        const non_alnum = try encode_percent(gpa, secret, .non_alnum_upper);
        defer {
            std.crypto.secureZero(u8, non_alnum);
            gpa.free(non_alnum);
        }
        try append_needle_dedup(
            gpa,
            builder,
            added,
            non_alnum,
            .url_percent_upper,
            strength,
            secret_index,
        );
    }

    // Include fully percent-encoded form for punctuation-heavy secrets when within needle cap.
    if (punct_count > 0 and secret.len * 3 <= NEEDLE_BYTES_MAX) {
        const full = try encode_percent(gpa, secret, .all_bytes_upper);
        defer {
            std.crypto.secureZero(u8, full);
            gpa.free(full);
        }
        try append_needle_dedup(
            gpa,
            builder,
            added,
            full,
            .url_percent_upper,
            strength,
            secret_index,
        );
    }
}

fn encode_form_plus(gpa: Allocator, secret: []const u8, uppercase: bool) Allocator.Error![]u8 {
    var exact_len: usize = 0;
    for (secret) |byte| {
        exact_len += if (byte == ' ' or is_url_unreserved(byte)) 1 else 3;
    }

    const out = try gpa.alloc(u8, exact_len);
    errdefer {
        if (out.len > 0) std.crypto.secureZero(u8, out);
        gpa.free(out);
    }
    const digits = if (uppercase) "0123456789ABCDEF" else "0123456789abcdef";

    var pos: usize = 0;
    for (secret) |byte| {
        if (byte == ' ') {
            out[pos] = '+';
            pos += 1;
        } else if (is_url_unreserved(byte)) {
            out[pos] = byte;
            pos += 1;
        } else {
            out[pos] = '%';
            out[pos + 1] = digits[byte >> 4];
            out[pos + 2] = digits[byte & 0x0f];
            pos += 3;
        }
    }
    assert(pos == exact_len);
    return out;
}

fn add_form_plus_variants(
    gpa: Allocator,
    builder: *NeedleBuilder,
    added: *u32,
    secret: []const u8,
    strength: types.SecretStrength,
    secret_index: u16,
) InitError!void {
    const upper = try encode_form_plus(gpa, secret, true);
    defer {
        std.crypto.secureZero(u8, upper);
        gpa.free(upper);
    }
    try append_needle_dedup(gpa, builder, added, upper, .form_plus, strength, secret_index);

    const lower = try encode_form_plus(gpa, secret, false);
    defer {
        std.crypto.secureZero(u8, lower);
        gpa.free(lower);
    }
    try append_needle_dedup(gpa, builder, added, lower, .form_plus, strength, secret_index);
}

const JsonEscapeMode = struct {
    escape_html: bool = false,
    escape_slash: bool = false,
    uppercase_hex: bool = false,
};

fn json_escaped_byte_len(byte: u8, mode: JsonEscapeMode) usize {
    return switch (byte) {
        '"', '\\', 0x08, 0x0c, '\n', '\r', '\t' => 2,
        '/' => if (mode.escape_slash) 2 else 1,
        '<', '>', '&' => if (mode.escape_html) 6 else 1,
        else => if (byte < 0x20) 6 else 1,
    };
}

fn copy_into(dst: []u8, pos: *usize, src: []const u8) void {
    @memcpy(dst[pos.* .. pos.* + src.len], src);
    pos.* += src.len;
}

fn encode_json_escaped(
    gpa: Allocator,
    secret: []const u8,
    mode: JsonEscapeMode,
) Allocator.Error![]u8 {
    var exact_len: usize = 0;
    for (secret) |byte| {
        exact_len += json_escaped_byte_len(byte, mode);
    }

    const out = try gpa.alloc(u8, exact_len);
    errdefer {
        if (out.len > 0) std.crypto.secureZero(u8, out);
        gpa.free(out);
    }
    const digits = if (mode.uppercase_hex) "0123456789ABCDEF" else "0123456789abcdef";

    var pos: usize = 0;
    for (secret) |byte| {
        switch (byte) {
            '"' => copy_into(out, &pos, "\\\""),
            '\\' => copy_into(out, &pos, "\\\\"),
            '/' => copy_into(out, &pos, if (mode.escape_slash) "\\/" else "/"),
            0x08 => copy_into(out, &pos, "\\b"),
            0x0c => copy_into(out, &pos, "\\f"),
            '\n' => copy_into(out, &pos, "\\n"),
            '\r' => copy_into(out, &pos, "\\r"),
            '\t' => copy_into(out, &pos, "\\t"),
            '<', '>', '&' => if (mode.escape_html) {
                copy_into(out, &pos, &[_]u8{
                    '\\', 'u', '0', '0', digits[byte >> 4], digits[byte & 0x0f],
                });
            } else copy_into(out, &pos, &.{byte}),
            else => if (byte < 0x20) {
                copy_into(out, &pos, &[_]u8{
                    '\\', 'u', '0', '0', digits[byte >> 4], digits[byte & 0x0f],
                });
            } else copy_into(out, &pos, &.{byte}),
        }
    }
    assert(pos == exact_len);
    return out;
}

fn add_json_mode(
    gpa: Allocator,
    builder: *NeedleBuilder,
    added: *u32,
    secret: []const u8,
    strength: types.SecretStrength,
    secret_index: u16,
    mode: JsonEscapeMode,
) InitError!void {
    const enc = try encode_json_escaped(gpa, secret, mode);
    defer {
        std.crypto.secureZero(u8, enc);
        gpa.free(enc);
    }
    try append_needle_dedup(gpa, builder, added, enc, .json_escaped, strength, secret_index);
}

fn add_json_variants(
    gpa: Allocator,
    builder: *NeedleBuilder,
    added: *u32,
    secret: []const u8,
    strength: types.SecretStrength,
    secret_index: u16,
) InitError!void {
    var has_html = false;
    var has_slash = false;
    var has_hex_ctrl = false;
    for (secret) |byte| {
        if (byte == '<' or byte == '>' or byte == '&') has_html = true;
        if (byte == '/') has_slash = true;
        if (byte < 0x20 and byte != 0x08 and byte != 0x0c and
            byte != '\n' and byte != '\r' and byte != '\t' and (byte & 0x0f) >= 10)
        {
            has_hex_ctrl = true;
        }
    }

    try add_json_mode(gpa, builder, added, secret, strength, secret_index, .{});
    if (has_hex_ctrl) {
        try add_json_mode(gpa, builder, added, secret, strength, secret_index, .{
            .uppercase_hex = true,
        });
    }
    if (has_html) {
        try add_json_mode(gpa, builder, added, secret, strength, secret_index, .{
            .escape_html = true,
        });
        try add_json_mode(gpa, builder, added, secret, strength, secret_index, .{
            .escape_html = true,
            .uppercase_hex = true,
        });
    }
    if (has_slash) {
        try add_json_mode(gpa, builder, added, secret, strength, secret_index, .{
            .escape_slash = true,
        });
    }
}

fn add_base64_variants(
    gpa: Allocator,
    builder: *NeedleBuilder,
    added: *u32,
    secret: []const u8,
    strength: types.SecretStrength,
    secret_index: u16,
) InitError!void {
    try add_base64_family(
        gpa,
        builder,
        added,
        secret,
        strength,
        secret_index,
        .base64_std,
        std.base64.standard.Encoder,
        std.base64.standard_no_pad.Encoder,
    );
    try add_base64_family(
        gpa,
        builder,
        added,
        secret,
        strength,
        secret_index,
        .base64_url,
        std.base64.url_safe.Encoder,
        std.base64.url_safe_no_pad.Encoder,
    );
}

fn add_base64_family(
    gpa: Allocator,
    builder: *NeedleBuilder,
    added: *u32,
    secret: []const u8,
    strength: types.SecretStrength,
    secret_index: u16,
    form: types.RedactForm,
    padded_enc: std.base64.Base64Encoder,
    unpadded_enc: std.base64.Base64Encoder,
) InitError!void {
    // Exact padded encoding.
    const pad_len = padded_enc.calcSize(secret.len);
    const pad_buf = try gpa.alloc(u8, pad_len);
    defer {
        std.crypto.secureZero(u8, pad_buf);
        gpa.free(pad_buf);
    }
    const padded = padded_enc.encode(pad_buf, secret);
    try append_needle_dedup(gpa, builder, added, padded, form, strength, secret_index);

    // Exact unpadded encoding (deduplicated when secret.len % 3 == 0).
    const unpad_len = unpadded_enc.calcSize(secret.len);
    const unpad_buf = try gpa.alloc(u8, unpad_len);
    defer {
        std.crypto.secureZero(u8, unpad_buf);
        gpa.free(unpad_buf);
    }
    const unpadded = unpadded_enc.encode(unpad_buf, secret);
    try append_needle_dedup(gpa, builder, added, unpadded, form, strength, secret_index);

    // Weak secrets never emit shifted Base64 interior slices.
    if (strength != .strong) return;

    // 3-phase shifted interior slices for embedded Base64 alignment offsets o mod 3 in {0, 1, 2}.
    const shifted_in = try gpa.alloc(u8, secret.len + 2);
    defer {
        std.crypto.secureZero(u8, shifted_in);
        gpa.free(shifted_in);
    }
    const shifted_out = try gpa.alloc(u8, unpadded_enc.calcSize(secret.len + 2));
    defer {
        std.crypto.secureZero(u8, shifted_out);
        gpa.free(shifted_out);
    }

    for ([_]usize{ 0, 1, 2 }) |phase| {
        const m = secret.len + phase;
        if (phase > 0) @memset(shifted_in[0..phase], 0);
        @memcpy(shifted_in[phase..m], secret);

        const out_len = unpadded_enc.calcSize(m);
        const encoded = unpadded_enc.encode(shifted_out[0..out_len], shifted_in[0..m]);
        const lead_drop: usize = switch (phase) {
            0 => 0,
            1 => 2,
            2 => 3,
            else => unreachable,
        };
        const tail_drop: usize = switch (m % 3) {
            0 => 0,
            1 => 2,
            2 => 1,
            else => unreachable,
        };
        if (encoded.len <= lead_drop + tail_drop) continue;
        const interior = encoded[lead_drop .. encoded.len - tail_drop];
        if (interior.len < BASE64_SHIFTED_MIN_CHARS) continue;
        try append_needle_dedup(gpa, builder, added, interior, form, strength, secret_index);
    }
}

const testing = std.testing;

fn compress_payload(gpa: Allocator, container: flate.Container, data: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    errdefer out.deinit();

    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const comp = try gpa.create(flate.Compress);
    defer gpa.destroy(comp);
    comp.* = try flate.Compress.init(&out.writer, window, container, .default);
    try comp.writer.writeAll(data);
    try comp.finish();
    return out.toOwnedSlice();
}

test "vault redact: split-chunk adversarial test (1-byte, 2-byte, every split, chunk edge)" {
    const gpa = testing.allocator;
    const secret = "sk-live-secret-9876543210-ABCD";
    const inputs = [_]SecretInput{try secret_input(secret)};

    var redactor = try Redactor.init(gpa, &inputs);
    defer redactor.deinit(gpa);

    const payload = "prefix:" ++ secret ++ ":middle:" ++ secret ++ ":suffix";
    const expected = "prefix:" ++ REDACTED_MARKER ++ ":middle:" ++ REDACTED_MARKER ++ ":suffix";

    // 1-byte chunks and 2-byte chunks.
    for ([_]usize{ 1, 2, 3, 7 }) |step| {
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);

        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        var i: usize = 0;
        while (i < payload.len) {
            const end = @min(payload.len, i + step);
            try stream.feed(&redactor, payload[i..end], &out.writer);
            i = end;
        }
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings(expected, out.written());
        try testing.expect(std.mem.find(u8, out.written(), secret[0..8]) == null);
    }

    // Split at every single index 1 .. secret.len - 1 across the secret itself.
    const secret_start = "prefix:".len;
    for (1..secret.len) |split_off| {
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);

        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        const cut = secret_start + split_off;
        try stream.feed(&redactor, payload[0..cut], &out.writer);
        try stream.feed(&redactor, payload[cut..], &out.writer);
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings(expected, out.written());
    }

    // Secret straddling a STREAM_CHUNK_BYTES (16 KiB) boundary.
    const total_len = STREAM_CHUNK_BYTES + 128;
    const big = try gpa.alloc(u8, total_len);
    defer gpa.free(big);
    @memset(big, 'A');
    const boundary_pos = STREAM_CHUNK_BYTES - 7;
    @memcpy(big[boundary_pos .. boundary_pos + secret.len], secret);

    const redacted_big = try redact_slice(gpa, &redactor, big);
    defer gpa.free(redacted_big);
    try testing.expect(std.mem.find(u8, redacted_big, secret) == null);
    try testing.expect(std.mem.find(u8, redacted_big, secret[0..7]) == null);
    try testing.expect(std.mem.find(u8, redacted_big, secret[7..]) == null);
    try testing.expect(std.mem.find(u8, redacted_big, REDACTED_MARKER) != null);
}

test "vault redact: multi-encoding matrix (raw, url, form, json, b64 std/url 3-phase)" {
    const gpa = testing.allocator;
    // Contains space, quotes, backslash, slash, HTML chars (< &), and triggers + / in Base64.
    const secret = "tok \"a\\b/c\" <x&y> 99??";
    const inputs = [_]SecretInput{try secret_input(secret)};

    var redactor = try Redactor.init(gpa, &inputs);
    defer redactor.deinit(gpa);

    // Raw.
    const r_raw = try redact_slice(gpa, &redactor, "echo=" ++ secret ++ "!");
    defer gpa.free(r_raw);
    try testing.expectEqualStrings("echo=" ++ REDACTED_MARKER ++ "!", r_raw);

    // URL percent-encoded (uppercase and lowercase hex).
    const url_u = try encode_percent(gpa, secret, .rfc3986_upper);
    defer gpa.free(url_u);
    const url_l = try encode_percent(gpa, secret, .rfc3986_lower);
    defer gpa.free(url_l);
    const r_url_u = try redact_slice(gpa, &redactor, url_u);
    defer gpa.free(r_url_u);
    try testing.expectEqualStrings(REDACTED_MARKER, r_url_u);
    const r_url_l = try redact_slice(gpa, &redactor, url_l);
    defer gpa.free(r_url_l);
    try testing.expectEqualStrings(REDACTED_MARKER, r_url_l);

    // Form '+'-encoded (upper & lower).
    const form_u = try encode_form_plus(gpa, secret, true);
    defer gpa.free(form_u);
    const form_l = try encode_form_plus(gpa, secret, false);
    defer gpa.free(form_l);
    const r_form_u = try redact_slice(gpa, &redactor, form_u);
    defer gpa.free(r_form_u);
    try testing.expectEqualStrings(REDACTED_MARKER, r_form_u);
    const r_form_l = try redact_slice(gpa, &redactor, form_l);
    defer gpa.free(r_form_l);
    try testing.expectEqualStrings(REDACTED_MARKER, r_form_l);

    // JSON-escaped standard (\", \\) and HTML-safe (\u003c, \u0026).
    const json_std = try encode_json_escaped(gpa, secret, .{});
    defer gpa.free(json_std);
    const json_html = try encode_json_escaped(gpa, secret, .{ .escape_html = true });
    defer gpa.free(json_html);
    const json_slash = try encode_json_escaped(gpa, secret, .{ .escape_slash = true });
    defer gpa.free(json_slash);

    const r_json_std = try redact_slice(gpa, &redactor, json_std);
    defer gpa.free(r_json_std);
    try testing.expectEqualStrings(REDACTED_MARKER, r_json_std);
    const r_json_html = try redact_slice(gpa, &redactor, json_html);
    defer gpa.free(r_json_html);
    try testing.expectEqualStrings(REDACTED_MARKER, r_json_html);
    const r_json_slash = try redact_slice(gpa, &redactor, json_slash);
    defer gpa.free(r_json_slash);
    try testing.expectEqualStrings(REDACTED_MARKER, r_json_slash);

    // Base64 standard & URL-safe across all 3 alignment phases (o mod 3 in {0, 1, 2})
    // and all secret length residues (n mod 3 in {0, 1, 2}: 10, 11, 12, and 23 bytes).
    const b64_secrets = [_][]const u8{
        secret, // len 23 (mod 3 == 2)
        "aB3$xY9!qW", // len 10 (mod 3 == 1)
        "aB3$xY9!qW1", // len 11 (mod 3 == 2)
        "Abcdefgh1234", // len 12 (mod 3 == 0)
    };
    const prefixes = [_][]const u8{
        "usr:", // len 4 -> o mod 3 == 1
        "user:", // len 5 -> o mod 3 == 2
        "admin:", // len 6 -> o mod 3 == 0
    };
    for (b64_secrets) |sec| {
        const one = [_]SecretInput{try secret_input(sec)};
        var sec_red = try Redactor.init(gpa, &one);
        defer sec_red.deinit(gpa);

        for (prefixes) |prefix| {
            const joined = try std.fmt.allocPrint(gpa, "{s}{s}:tail", .{ prefix, sec });
            defer gpa.free(joined);

            inline for (.{
                std.base64.standard.Encoder,
                std.base64.url_safe.Encoder,
                std.base64.standard_no_pad.Encoder,
                std.base64.url_safe_no_pad.Encoder,
            }) |enc| {
                const b64_buf = try gpa.alloc(u8, enc.calcSize(joined.len));
                defer gpa.free(b64_buf);
                const b64 = enc.encode(b64_buf, joined);

                const line = try std.fmt.allocPrint(gpa, "Authorization: Basic {s}\n", .{b64});
                defer gpa.free(line);
                const redacted = try redact_slice(gpa, &sec_red, line);
                defer gpa.free(redacted);
                try testing.expectEqualStrings(
                    "Authorization: Basic " ++ REDACTED_MARKER ++ "\n",
                    redacted,
                );

                // Exercise 3-phase shifted Base64 interior needles outside Basic context as well.
                const blob_line = try std.fmt.allocPrint(gpa, "blob: {s}\n", .{b64});
                defer gpa.free(blob_line);
                const blob_redacted = try redact_slice(gpa, &sec_red, blob_line);
                defer gpa.free(blob_redacted);
                try testing.expect(std.mem.find(u8, blob_redacted, REDACTED_MARKER) != null);
                try testing.expect(!std.mem.eql(u8, blob_redacted, blob_line));
            }
        }
    }

    // Control-byte JSON escapes (\u000b and \u000B).
    const ctrl_secret = "tok\x0bsecret-123456";
    const ctrl_in = [_]SecretInput{try secret_input(ctrl_secret)};
    var ctrl_red = try Redactor.init(gpa, &ctrl_in);
    defer ctrl_red.deinit(gpa);
    const r_ctrl_l = try redact_slice(gpa, &ctrl_red, "{\"k\":\"tok\\u000bsecret-123456\"}");
    defer gpa.free(r_ctrl_l);
    try testing.expectEqualStrings("{\"k\":\"" ++ REDACTED_MARKER ++ "\"}", r_ctrl_l);
    const r_ctrl_u = try redact_slice(gpa, &ctrl_red, "{\"k\":\"tok\\u000Bsecret-123456\"}");
    defer gpa.free(r_ctrl_u);
    try testing.expectEqualStrings("{\"k\":\"" ++ REDACTED_MARKER ++ "\"}", r_ctrl_u);
}

test "vault redact: weak-secret standalone guard vs strong secret and chunk-split boundaries" {
    const gpa = testing.allocator;
    const strong = "StrongSecretToken-987654";
    const inputs = [_]SecretInput{
        .{ .bytes = "dev", .strength = .weak },
        try secret_input(strong),
    };

    var redactor = try Redactor.init(gpa, &inputs);
    defer redactor.deinit(gpa);

    // Weak secret "dev" redacts in standalone/secret contexts.
    const r_token = try redact_slice(gpa, &redactor, "token=dev");
    defer gpa.free(r_token);
    try testing.expectEqualStrings("token=" ++ REDACTED_MARKER, r_token);

    const r_quoted = try redact_slice(gpa, &redactor, "\"dev\"");
    defer gpa.free(r_quoted);
    try testing.expectEqualStrings("\"" ++ REDACTED_MARKER ++ "\"", r_quoted);

    const r_auth = try redact_slice(gpa, &redactor, "Authorization: Bearer dev");
    defer gpa.free(r_auth);
    try testing.expectEqualStrings("Authorization: Bearer " ++ REDACTED_MARKER, r_auth);

    const r_apikey = try redact_slice(gpa, &redactor, "X-Api-Key: mydev");
    defer gpa.free(r_apikey);
    try testing.expectEqualStrings("X-Api-Key: my" ++ REDACTED_MARKER, r_apikey);

    const r_pass = try redact_slice(gpa, &redactor, "password=dev&next=developer");
    defer gpa.free(r_pass);
    try testing.expectEqualStrings("password=" ++ REDACTED_MARKER ++ "&next=developer", r_pass);

    // Exact Base64 of weak secret "dev" ("ZGV2") redacts standalone/Basic, not inside words.
    const r_basic_b64 = try redact_slice(gpa, &redactor, "Authorization: Basic ZGV2");
    defer gpa.free(r_basic_b64);
    try testing.expectEqualStrings("Authorization: Basic " ++ REDACTED_MARKER, r_basic_b64);
    const r_word_b64 = try redact_slice(gpa, &redactor, "prefixZGV2suffix");
    defer gpa.free(r_word_b64);
    try testing.expectEqualStrings("prefixZGV2suffix", r_word_b64);

    // Weak secret "dev" must NOT corrupt "developer" or "/dev/null".
    const r_word = try redact_slice(gpa, &redactor, "developer");
    defer gpa.free(r_word);
    try testing.expectEqualStrings("developer", r_word);

    const r_path = try redact_slice(gpa, &redactor, "/dev/null");
    defer gpa.free(r_path);
    try testing.expectEqualStrings("/dev/null", r_path);

    // Strong 24-byte secret redacts everywhere, even concatenated inside words.
    const concat = "prefix" ++ strong ++ "suffix";
    const r_strong = try redact_slice(gpa, &redactor, concat);
    defer gpa.free(r_strong);
    try testing.expectEqualStrings("prefix" ++ REDACTED_MARKER ++ "suffix", r_strong);

    // Weak secret boundary across chunk split: "token=de" + "v " -> redacted.
    {
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        try stream.feed(&redactor, "token=de", &out.writer);
        try stream.feed(&redactor, "v ", &out.writer);
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings("token=" ++ REDACTED_MARKER ++ " ", out.written());
    }

    // Weak secret non-boundary across chunk split: "de" + "veloper" -> preserved.
    {
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        try stream.feed(&redactor, "de", &out.writer);
        try stream.feed(&redactor, "veloper", &out.writer);
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings("developer", out.written());
    }

    // Weak secret must NOT emit shifted Base64 needles (only exact padded/unpadded Base64).
    const weak_only = [_]SecretInput{.{ .bytes = "abcdefghij", .strength = .weak }};
    var weak_red = try Redactor.init(gpa, &weak_only);
    defer weak_red.deinit(gpa);
    const shifted_payload = "XabcdefghijY";
    var b64_buf: [32]u8 = undefined;
    const shifted_b64 = std.base64.standard.Encoder.encode(&b64_buf, shifted_payload);
    const r_weak_b64 = try redact_slice(gpa, &weak_red, shifted_b64);
    defer gpa.free(r_weak_b64);
    try testing.expectEqualStrings(shifted_b64, r_weak_b64);
}

test "vault redact: decompressed gzip/zlib stream echo and HTTP header unfolding" {
    const gpa = testing.allocator;
    const secret = "sk-live-gzip-echo-0123456789";
    const inputs = [_]SecretInput{try secret_input(secret)};

    var redactor = try Redactor.init(gpa, &inputs);
    defer redactor.deinit(gpa);

    const plain = "{\"echo\": \"" ++ secret ++ "\", \"status\": \"ok\"}";
    const expected = "{\"echo\": \"" ++ REDACTED_MARKER ++ "\", \"status\": \"ok\"}";

    inline for (.{
        .{ CompressionKind.gzip, flate.Container.gzip },
        .{ CompressionKind.zlib, flate.Container.zlib },
        .{ CompressionKind.raw_deflate, flate.Container.raw },
    }) |pair| {
        const compressed = try compress_payload(gpa, pair[1], plain);
        defer gpa.free(compressed);

        const redacted = try redact_decoded_slice(
            gpa,
            &redactor,
            pair[0],
            compressed,
            DECOMPRESS_BYTES_MAX_DEFAULT,
        );
        defer gpa.free(redacted);
        try testing.expectEqualStrings(expected, redacted);
        try testing.expect(std.mem.find(u8, redacted, secret[0..8]) == null);
    }

    // Decompression cap rejects oversized payloads fail-closed.
    const gzipped = try compress_payload(gpa, .gzip, plain);
    defer gpa.free(gzipped);
    try testing.expectError(
        error.DecompressedLimitExceeded,
        redact_decoded_slice(gpa, &redactor, .gzip, gzipped, 16),
    );

    // Content-Encoding parser rejects unknown encodings.
    try testing.expectEqual(CompressionKind.gzip, try parse_content_encoding("gzip"));
    try testing.expectEqual(CompressionKind.zlib, try parse_content_encoding("deflate"));
    try testing.expectError(error.UnknownContentEncoding, parse_content_encoding("br-unknown"));

    // HTTP obs-fold normalization keeps Authorization context across folded lines.
    const weak_inputs = [_]SecretInput{.{ .bytes = "dev", .strength = .weak }};
    var weak_red = try Redactor.init(gpa, &weak_inputs);
    defer weak_red.deinit(gpa);

    const folded = "Authorization: Bearer\r\n   dev\r\nX-Path: /dev/null\r\n";
    const hdr_out = try redact_http_headers(gpa, &weak_red, folded);
    defer gpa.free(hdr_out);
    try testing.expectEqualStrings(
        "Authorization: Bearer " ++ REDACTED_MARKER ++ "\r\nX-Path: /dev/null\r\n",
        hdr_out,
    );
}

test "vault redact: SinkWriter streams redacted bytes and Redactor.zeroize wipes needles" {
    const gpa = testing.allocator;
    const secret = "sk-live-sink-spill-9988776655";
    const inputs = [_]SecretInput{try secret_input(secret)};

    var redactor = try Redactor.init(gpa, &inputs);
    defer redactor.deinit(gpa);

    var backing: Io.Writer.Allocating = .init(gpa);
    defer backing.deinit();

    var sink = try SinkWriter.init(gpa, &redactor, &backing.writer);
    defer sink.deinit(gpa);

    // Feed secret split across SinkWriter.write_all and std.Io.Writer interface calls.
    try sink.write_all("line1: " ++ secret[0..11]);
    try sink.writer.writeAll(secret[11..] ++ "\n");
    try sink.writer.print("line2: {s}\n", .{secret});
    try sink.finish();

    try testing.expectEqualStrings(
        "line1: " ++ REDACTED_MARKER ++ "\nline2: " ++ REDACTED_MARKER ++ "\n",
        backing.written(),
    );
    try testing.expect(std.mem.find(u8, backing.written(), secret[0..6]) == null);

    // Stream an oversized payload (> STREAM_CHUNK_BYTES) directly to a disk spill file.
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var file = try tmp.dir.createFile(io, "spill.log", .{ .truncate = true });
        defer file.close(io);
        var file_buf: [4096]u8 = undefined;
        var fw = file.writer(io, &file_buf);

        var file_sink = try SinkWriter.init(gpa, &redactor, &fw.interface);
        defer file_sink.deinit(gpa);

        const pad_len = STREAM_CHUNK_BYTES - 5;
        const pad = try gpa.alloc(u8, pad_len);
        defer gpa.free(pad);
        @memset(pad, 'z');

        try file_sink.write_all(pad);
        try file_sink.write_all(secret[0..10]);
        try file_sink.write_all(secret[10..]);
        try file_sink.write_all("\n");
        try file_sink.finish();
    }

    const on_disk = try tmp.dir.readFileAlloc(io, "spill.log", gpa, .limited(64 * 1024));
    defer gpa.free(on_disk);
    try testing.expect(std.mem.find(u8, on_disk, secret) == null);
    try testing.expect(std.mem.find(u8, on_disk, secret[0..8]) == null);
    try testing.expect(std.mem.find(u8, on_disk, secret[10..]) == null);
    try testing.expect(std.mem.find(u8, on_disk, REDACTED_MARKER) != null);

    // Verify Redactor.zeroize() zeroes every needle buffer in place before deinit().
    try testing.expect(redactor.needles.len > 0);
    redactor.zeroize();
    for (redactor.needles) |needle| {
        for (needle.bytes) |byte| {
            try testing.expectEqual(@as(u8, 0), byte);
        }
    }
}

test "vault redact: enforces REDACT_SECRETS_MAX limit and handles empty redactor" {
    const gpa = testing.allocator;
    var empty_red = try Redactor.init(gpa, &.{});
    defer empty_red.deinit(gpa);
    const unchanged = try redact_slice(gpa, &empty_red, "plain text");
    defer gpa.free(unchanged);
    try testing.expectEqualStrings("plain text", unchanged);

    var too_many: [REDACT_SECRETS_MAX + 1]SecretInput = undefined;
    for (&too_many) |*slot| {
        slot.* = .{ .bytes = "StrongSecret#1234", .strength = .strong };
    }
    try testing.expectError(error.TooManySecrets, Redactor.init(gpa, &too_many));

    // Oversized needle candidates fail closed with NeedleLimitExceeded instead of dropping.
    var builder = try NeedleBuilder.init(gpa, 1);
    defer builder.deinit_all(gpa);
    const oversized = try gpa.alloc(u8, NEEDLE_BYTES_MAX + 1);
    defer gpa.free(oversized);
    @memset(oversized, 'x');
    var added: u32 = 0;
    try testing.expectError(
        error.NeedleLimitExceeded,
        append_needle_dedup(gpa, &builder, &added, oversized, .raw, .strong, 0),
    );
}

test "vault redact: Basic auth decoded payload redacts weak secrets one-shot and chunk-split" {
    const gpa = testing.allocator;
    const inputs = [_]SecretInput{
        .{ .bytes = "dev", .strength = .weak },
    };

    var redactor = try Redactor.init(gpa, &inputs);
    defer redactor.deinit(gpa);

    // base64("user:dev") -> "dXNlcjpkZXY=" (padded) and "dXNlcjpkZXY" (unpadded).
    const basic_padded = "Authorization: Basic dXNlcjpkZXY=\r\n";
    const expected_crlf = "Authorization: Basic " ++ REDACTED_MARKER ++ "\r\n";

    // One-shot redaction: padded, unpadded, EOF-terminated, and URL-safe variants.
    const r_padded = try redact_slice(gpa, &redactor, basic_padded);
    defer gpa.free(r_padded);
    try testing.expectEqualStrings(expected_crlf, r_padded);

    const r_unpadded = try redact_slice(gpa, &redactor, "Authorization: Basic dXNlcjpkZXY");
    defer gpa.free(r_unpadded);
    try testing.expectEqualStrings("Authorization: Basic " ++ REDACTED_MARKER, r_unpadded);

    // URL-safe Base64 containing '-' / '_' around weak secret (0xfb 0xff -> "-_8" in url_safe).
    const url_raw = "\xfb\xff:dev";
    var url_b64_buf: [16]u8 = undefined;
    const url_b64 = std.base64.url_safe.Encoder.encode(&url_b64_buf, url_raw);
    const url_hdr = try std.fmt.allocPrint(gpa, "Authorization: Basic {s}\r\n", .{url_b64});
    defer gpa.free(url_hdr);
    const r_url = try redact_slice(gpa, &redactor, url_hdr);
    defer gpa.free(r_url);
    try testing.expectEqualStrings(expected_crlf, r_url);

    // HTTP obs-fold before Basic token.
    const folded_basic = "Authorization: Basic\r\n   dXNlcjpkZXY=\r\n";
    const r_folded = try redact_http_headers(gpa, &redactor, folded_basic);
    defer gpa.free(r_folded);
    try testing.expectEqualStrings(expected_crlf, r_folded);

    // Chunk-split adversarial tests: 1-byte, 2-byte, 3-byte, and every single split index.
    for ([_]usize{ 1, 2, 3 }) |step| {
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        var i: usize = 0;
        while (i < basic_padded.len) : (i += step) {
            const end = @min(i + step, basic_padded.len);
            try stream.feed(&redactor, basic_padded[i..end], &out.writer);
        }
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings(expected_crlf, out.written());
        try testing.expect(std.mem.find(u8, out.written(), "dXNl") == null);
    }

    for (1..basic_padded.len) |split| {
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        try stream.feed(&redactor, basic_padded[0..split], &out.writer);
        try stream.feed(&redactor, basic_padded[split..], &out.writer);
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings(expected_crlf, out.written());
    }

    // EOF right after token (no trailing CRLF), fed 1 byte at a time.
    {
        const eof_basic = "Authorization: Basic dXNlcjpkZXY=";
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        for (0..eof_basic.len) |i| {
            try stream.feed(&redactor, eof_basic[i .. i + 1], &out.writer);
        }
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings("Authorization: Basic " ++ REDACTED_MARKER, out.written());
    }

    // Negative case: Authorization: Basic base64("user:other") stays intact (one-shot & 1-byte).
    const benign = "Authorization: Basic dXNlcjpvdGhlcg==\r\n";
    const r_benign = try redact_slice(gpa, &redactor, benign);
    defer gpa.free(r_benign);
    try testing.expectEqualStrings(benign, r_benign);

    {
        var stream = try StreamRedactor.init(gpa, &redactor);
        defer stream.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        for (0..benign.len) |i| {
            try stream.feed(&redactor, benign[i .. i + 1], &out.writer);
        }
        try stream.finish(&redactor, &out.writer);
        try testing.expectEqualStrings(benign, out.written());
    }

    // Negative case: prose "basic developer" must not corrupt "developer".
    const prose = "This is basic developer documentation.";
    const r_prose = try redact_slice(gpa, &redactor, prose);
    defer gpa.free(r_prose);
    try testing.expectEqualStrings(prose, r_prose);
}
