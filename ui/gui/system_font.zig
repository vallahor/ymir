//! The native face set lives as long as the renderer and its atlas. A face set gives the
//! renderer system fonts, their fallback cascade, metrics, advances, pair kerning and glyph
//! bitmaps through one contract, the `ym_fonts_*` functions, on each desktop system:
//!
//! - macOS: CoreText, in `system_font.m`, linked by the build.
//! - Windows: DirectWrite, in `system_font_win.zig`, with `dwrite.dll` loaded at run time.
//! - Linux: Fontconfig, FreeType and HarfBuzz, in `system_font_linux.zig`, with the shared
//!   libraries loaded at run time. A system without them has no native set (stb fallback).
//!
//! The Zig backends share one engine, `Native`: the slot and key layout, the lookup, advance
//! and pair caches, the family selection and the catalog. A backend source gives only the
//! calls into the system libraries.

const std = @import("std");
const builtin = @import("builtin");

const assert = std.debug.assert;
const log = std.log.scoped(.system_font);

/// The system library family that supplies native faces.
pub const Backend = enum {
    core_text,
    direct_write,
    fontconfig_ft_hb,
    none,

    pub fn of(os: std.Target.Os.Tag) Backend {
        return switch (os) {
            .macos => .core_text,
            .windows => .direct_write,
            .linux => .fontconfig_ft_hb,
            else => .none,
        };
    }
};

pub const backend: Backend = .of(builtin.os.tag);
pub const available = backend != .none;

pub const Faces = opaque {};
pub const FontCatalog = opaque {};

pub const DrawFormat = enum(u8) {
    alpha = 0,
    outline = 1,
    rgba = 2,
};

/// The CoreText face set in `system_font.m`.
const core_text = struct {
    pub extern fn ym_fonts_open() ?*Faces;
    pub extern fn ym_fonts_close(set: *Faces) void;
    pub extern fn ym_fonts_set_family(
        set: *Faces,
        code: bool,
        bytes: [*]const u8,
        len: c_uint,
    ) c_uint;
    pub extern fn ym_fonts_face(set: *Faces, kind: c_uint, points: c_uint) c_uint;
    pub extern fn ym_fonts_catalog_open() ?*FontCatalog;
    pub extern fn ym_fonts_catalog_count(cat: *const FontCatalog) c_uint;
    pub extern fn ym_fonts_catalog_name(cat: *const FontCatalog, index: c_uint) ?[*:0]const u8;
    pub extern fn ym_fonts_catalog_mono(cat: *const FontCatalog, index: c_uint) bool;
    pub extern fn ym_fonts_catalog_close(cat: *FontCatalog) void;
    pub extern fn ym_fonts_lookup(set: *Faces, slot: c_uint, scalar: u32) u32;
    pub extern fn ym_fonts_sequence(
        set: *Faces,
        slot: c_uint,
        bytes: [*]const u8,
        len: c_uint,
    ) u32;
    pub extern fn ym_fonts_metrics(
        set: *Faces,
        slot: c_uint,
        px: c_uint,
        ascent: *f32,
        line: *f32,
        cap: *f32,
        x_height: *f32,
    ) bool;
    pub extern fn ym_fonts_advance(set: *Faces, key: u32, px: c_uint) f32;
    pub extern fn ym_fonts_advance_stats(set: *const Faces, hits: *u64, misses: *u64) void;
    pub extern fn ym_fonts_pair(
        set: *Faces,
        left: u32,
        right: u32,
        a: u32,
        b: u32,
        px: c_uint,
    ) f32;
    pub extern fn ym_fonts_draw(
        set: *Faces,
        key: u32,
        px: c_uint,
        limit: c_uint,
        phase: c_uint,
        format: *DrawFormat,
        box: *[4]i16,
    ) ?[*]const u8;
};

const api = switch (backend) {
    .core_text => core_text,
    .direct_write => Api(@import("system_font_win.zig")),
    .fontconfig_ft_hb => Api(@import("system_font_linux.zig")),
    .none => Api(NoSource),
};

pub const ym_fonts_open = api.ym_fonts_open;
pub const ym_fonts_close = api.ym_fonts_close;
pub const ym_fonts_set_family = api.ym_fonts_set_family;
pub const ym_fonts_face = api.ym_fonts_face;
pub const ym_fonts_catalog_open = api.ym_fonts_catalog_open;
pub const ym_fonts_catalog_count = api.ym_fonts_catalog_count;
pub const ym_fonts_catalog_name = api.ym_fonts_catalog_name;
pub const ym_fonts_catalog_mono = api.ym_fonts_catalog_mono;
pub const ym_fonts_catalog_close = api.ym_fonts_catalog_close;
pub const ym_fonts_lookup = api.ym_fonts_lookup;
pub const ym_fonts_sequence = api.ym_fonts_sequence;
pub const ym_fonts_metrics = api.ym_fonts_metrics;
pub const ym_fonts_advance = api.ym_fonts_advance;
pub const ym_fonts_advance_stats = api.ym_fonts_advance_stats;
pub const ym_fonts_pair = api.ym_fonts_pair;
pub const ym_fonts_draw = api.ym_fonts_draw;

// Slots stay valid until the renderer closes. Slot zero means a bundled face.
pub const POINT_MIN: u32 = 6;
pub const POINT_MAX: u32 = 160;
pub const KINDS: u32 = 4;
pub const BASE_SLOTS: u32 = KINDS * (POINT_MAX - POINT_MIN + 1);
pub const FACE_LIMIT: u32 = BASE_SLOTS + FALLBACK_MAX;
pub const FALLBACK_MAX: u32 = 64;
pub const BITMAP_SIDE_MAX: u32 = 512;
pub const LOOKUP_COUNT: u32 = 4096;
pub const FAMILY_BYTES_MAX: u32 = 127;
pub const SEQUENCE_BYTES_MAX: u32 = 64;
pub const CATALOG_MAX: u32 = 4096;

comptime {
    // The hash indexes use the top 12 bits; the slot and the scalar fit one lookup key.
    assert(LOOKUP_COUNT == 1 << 12);
    assert(FACE_LIMIT < 1 << 11);
}

/// The style of a base slot.
pub const Kind = enum(u8) {
    regular = 1,
    semibold = 2,
    mono = 3,
    medium = 4,

    pub fn from_number(number: u32) ?Kind {
        return switch (number) {
            1 => .regular,
            2 => .semibold,
            3 => .mono,
            4 => .medium,
            else => null,
        };
    }

    /// The OpenType weight class.
    pub fn weight(kind: Kind) u16 {
        return switch (kind) {
            .regular, .mono => 400,
            .medium => 500,
            .semibold => 600,
        };
    }

    pub fn is_code(kind: Kind) bool {
        return kind == .mono;
    }
};

/// The slot of a style at a whole point size, or 0 out of range.
pub fn base_slot(kind: Kind, points: u32) u32 {
    if (points < POINT_MIN or points > POINT_MAX) return 0;
    return (points - POINT_MIN) * KINDS + @backingInt(kind);
}

/// The style of a base slot.
pub fn slot_kind(slot: u32) Kind {
    assert(slot >= 1 and slot <= BASE_SLOTS);
    return Kind.from_number((slot - 1) % KINDS + 1).?;
}

/// An atlas key: the high bits name the owning face, the low 16 bits the glyph.
pub fn glyph_key(slot: u32, glyph: u32) u32 {
    assert(slot >= 1 and slot <= FACE_LIMIT);
    assert(glyph <= 0xffff);
    return (slot << 16) | glyph;
}

pub fn key_slot(key: u32) u32 {
    return key >> 16;
}

pub fn key_glyph(key: u32) u16 {
    return @truncate(key);
}

/// Face metrics in em units.
pub const Metrics = struct {
    ascent: f64,
    line: f64,
    cap: f64,
    x_height: f64,
};

/// Encodes `utf8` as UTF-16 with a terminating zero in `out`; null when it does not fit. A
/// bad sequence becomes U+FFFD.
pub fn utf8_to_utf16z(utf8: []const u8, out: []u16) ?[:0]u16 {
    var length: usize = 0;
    var at: usize = 0;
    while (at < utf8.len) {
        const size: usize = std.unicode.utf8ByteSequenceLength(utf8[at]) catch 0;
        const end = @min(at + size, utf8.len);
        const decoded: ?u21 =
            if (size == 0) null else std.unicode.utf8Decode(utf8[at..end]) catch null;
        const scalar = decoded orelse std.unicode.replacement_character;
        at = if (end > at) end else at + 1;
        const units = utf16_units(scalar);
        const count: usize = if (units[1] == 0) 1 else 2;
        if (length + count + 1 > out.len) return null;
        @memcpy(out[length..][0..count], units[0..count]);
        length += count;
    }
    if (length + 1 > out.len) return null;
    out[length] = 0;
    return out[0..length :0];
}

/// The UTF-16 units of one scalar; the second is 0 for a scalar in the basic plane.
pub fn utf16_units(scalar: u21) [2]u16 {
    if (scalar < 0x10000) return .{ @intCast(scalar), 0 };
    const value = scalar - 0x10000;
    return .{ @intCast(0xd800 + (value >> 10)), @intCast(0xdc00 + (value & 0x3ff)) };
}

/// Decodes UTF-16 into UTF-8 in `out`; null when it does not fit. A lone surrogate becomes
/// U+FFFD.
pub fn utf16_to_utf8(utf16: []const u16, out: []u8) ?[]u8 {
    var length: usize = 0;
    var at: usize = 0;
    while (at < utf16.len) {
        const unit = utf16[at];
        var scalar: u21 = unit;
        at += 1;
        if (unit >= 0xd800 and unit <= 0xdbff and at < utf16.len and
            utf16[at] >= 0xdc00 and utf16[at] <= 0xdfff)
        {
            scalar = 0x10000 + ((@as(u21, unit) - 0xd800) << 10) + (utf16[at] - 0xdc00);
            at += 1;
        } else if (unit >= 0xd800 and unit <= 0xdfff) {
            scalar = std.unicode.replacement_character;
        }
        var bytes: [4]u8 = undefined;
        const size = std.unicode.utf8Encode(scalar, &bytes) catch unreachable;
        if (length + size > out.len) return null;
        @memcpy(out[length..][0..size], bytes[0..size]);
        length += size;
    }
    return out[0..length];
}

/// Premultiplied RGBA to straight RGBA, in place.
pub fn unpremultiply_rgba(pixels: []u8) void {
    assert(pixels.len % 4 == 0);
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const pixel = pixels[index..][0..4];
        const alpha: u32 = pixel[3];
        if (alpha == 0) {
            pixel[0..3].* = .{ 0, 0, 0 };
        } else if (alpha < 255) {
            for (pixel[0..3]) |*channel| {
                const value = (@as(u32, channel.*) * 255 + alpha / 2) / alpha;
                channel.* = @intCast(@min(value, 255));
            }
        }
    }
}

/// Premultiplied BGRA (FreeType and Windows color bitmaps) to straight RGBA, in place.
pub fn bgra_to_rgba(pixels: []u8) void {
    assert(pixels.len % 4 == 0);
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        std.mem.swap(u8, &pixels[index], &pixels[index + 2]);
    }
    unpremultiply_rgba(pixels);
}

/// Scales a premultiplied RGBA image with a box filter (each output pixel averages the
/// source pixels under it), for bitmap emoji strikes drawn at another size.
pub fn scale_rgba(
    source: []const u8,
    source_width: u32,
    source_height: u32,
    out: []u8,
    out_width: u32,
    out_height: u32,
) void {
    assert(source.len >= @as(usize, source_width) * source_height * 4);
    assert(out.len >= @as(usize, out_width) * out_height * 4);
    assert(source_width > 0 and source_height > 0 and out_width > 0 and out_height > 0);
    for (0..out_height) |row| {
        const y0 = row * source_height / out_height;
        const y1 = @max(y0 + 1, (row + 1) * source_height / out_height);
        for (0..out_width) |column| {
            const x0 = column * source_width / out_width;
            const x1 = @max(x0 + 1, (column + 1) * source_width / out_width);
            var sum: [4]u32 = @splat(0);
            for (y0..y1) |y| for (x0..x1) |x| {
                const pixel = source[(y * source_width + x) * 4 ..][0..4];
                for (&sum, pixel) |*total, channel| total.* += channel;
            };
            const count: u32 = @intCast((y1 - y0) * (x1 - x0));
            const target = out[(row * out_width + column) * 4 ..][0..4];
            for (target, sum) |*channel, total| channel.* = @intCast((total + count / 2) / count);
        }
    }
}

/// A scalar that a color emoji face draws, so a fallback search asks for color first.
pub fn is_emoji_scalar(scalar: u21) bool {
    return switch (scalar) {
        0x231a, 0x231b, 0x23e9...0x23f3, 0x2600...0x27bf, 0x2b50, 0x2b55 => true,
        0x1f000...0x1faff => true,
        else => false,
    };
}

/// Collects font family names into a sorted catalog: names that start with `.` or `@`
/// (hidden and vertical faces) and empty names drop; equal names merge, monospaced when
/// any face of the family is.
pub const CatalogBuilder = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        name: [:0]const u8,
        mono: bool,
    };

    pub const Error = error{ OutOfMemory, CatalogFull };

    pub fn init(gpa: std.mem.Allocator) CatalogBuilder {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(builder: *CatalogBuilder) void {
        builder.arena.deinit();
        builder.* = undefined;
    }

    pub fn add(builder: *CatalogBuilder, name: []const u8, mono: bool) Error!void {
        if (name.len == 0 or name[0] == '.' or name[0] == '@') return;
        if (builder.entries.items.len == CATALOG_MAX) return error.CatalogFull;
        const arena = builder.arena.allocator();
        const copy = try arena.dupeSentinel(u8, name, 0);
        try builder.entries.append(arena, .{ .name = copy, .mono = mono });
    }

    /// Sorts the names without regard to ASCII case and merges equal ones; the builder's
    /// memory moves into the catalog.
    pub fn finish(builder: *CatalogBuilder) Error!*Catalog {
        const items = builder.entries.items;
        std.mem.sort(Entry, items, {}, entry_before);
        var count: usize = 0;
        for (items) |entry| {
            if (count > 0 and std.mem.eql(u8, items[count - 1].name, entry.name)) {
                items[count - 1].mono = items[count - 1].mono or entry.mono;
                continue;
            }
            items[count] = entry;
            count += 1;
        }
        const catalog = try builder.arena.allocator().create(Catalog);
        catalog.* = .{ .arena = builder.arena, .entries = items[0..count] };
        builder.* = undefined;
        return catalog;
    }

    fn entry_before(_: void, a: Entry, b: Entry) bool {
        return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, a.name, b.name) == .lt,
        };
    }
};

pub const Catalog = struct {
    /// Owns the catalog itself, its entries and their names.
    arena: std.heap.ArenaAllocator,
    entries: []const CatalogBuilder.Entry,

    pub fn deinit(catalog: *Catalog) void {
        var arena = catalog.arena;
        arena.deinit();
    }
};

/// The face set over one backend source. `Source` declares:
/// - `Library` with `fn init(*Library) bool` and `fn deinit(*Library) void`: the loaded
///   system libraries, initialized in place;
/// - `Face`, a face handle with its own references;
/// - `open_family(*Library, family, Kind) ?Face` (the family must match the name) and
///   `open_default(*Library, Kind) ?Face`;
/// - `retain(*Library, Face) Face`, `release(*Library, Face) void`, `same_face(Face, Face)`;
/// - `glyph_index(*Library, Face, u21) u32` (0 when missing), `fallback(*Library, Face, u21)
///   ?Face`, `sequence(*Library, Face, []const u8) ?Shaped`;
/// - `design_advance(*Library, Face, u16) f64` and `metrics(*Library, Face) ?Metrics` in em;
/// - `pair_em(*Library, Face, u16, u16, u21, u21) f32`;
/// - `draw(*Library, Face, u16, px, limit, phase, scratch, *[4]i16) ?DrawFormat`;
/// - `catalog(*CatalogBuilder) bool`.
pub fn Native(comptime Source: type) type {
    return struct {
        const State = @This();
        const Face = Source.Face;

        library: Source.Library,
        /// The face of each style; every base slot of a style draws with it.
        kind_faces: [KINDS + 1]?Face,
        /// The faces the fallback cascade added, for the slots after `BASE_SLOTS`.
        fallbacks: [FALLBACK_MAX]Face,
        fallback_count: u32,
        families: [2]Family,
        code: [LOOKUP_COUNT]u32,
        glyph: [LOOKUP_COUNT]u32,
        advance_key: [LOOKUP_COUNT]u32,
        advance_em: [LOOKUP_COUNT]f64,
        advance_hits: u64,
        advance_misses: u64,
        pair_code: [LOOKUP_COUNT]u64,
        pair_em: [LOOKUP_COUNT]f32,
        scratch: [BITMAP_SIDE_MAX * BITMAP_SIDE_MAX * 4]u8,

        const Family = struct {
            bytes: [FAMILY_BYTES_MAX]u8,
            len: u8,
            missing: bool,

            fn name(family: *const Family) []const u8 {
                return family.bytes[0..family.len];
            }
        };

        pub fn open(gpa: std.mem.Allocator) ?*State {
            const state = gpa.create(State) catch |err| {
                log.warn("native font set: {t}", .{err});
                return null;
            };
            if (!Source.Library.init(&state.library)) {
                gpa.destroy(state);
                return null;
            }
            state.kind_faces = @splat(null);
            state.fallback_count = 0;
            state.families = @splat(.{ .bytes = undefined, .len = 0, .missing = false });
            state.clear_caches();
            state.advance_hits = 0;
            state.advance_misses = 0;
            return state;
        }

        pub fn close(state: *State, gpa: std.mem.Allocator) void {
            for (&state.kind_faces) |*kind_face| {
                if (kind_face.*) |held| Source.release(&state.library, held);
                kind_face.* = null;
            }
            state.release_fallbacks();
            state.library.deinit();
            gpa.destroy(state);
        }

        fn clear_caches(state: *State) void {
            @memset(&state.code, 0);
            @memset(&state.glyph, 0);
            @memset(&state.advance_key, 0);
            @memset(&state.advance_em, 0);
            @memset(&state.pair_code, 0);
            @memset(&state.pair_em, 0);
        }

        fn release_fallbacks(state: *State) void {
            for (state.fallbacks[0..state.fallback_count]) |held| {
                Source.release(&state.library, held);
            }
            state.fallback_count = 0;
        }

        /// Sets the UI or code family. Returns bit 0 = found (or system), bit 1 = changed.
        pub fn set_family(state: *State, code: bool, bytes: []const u8) u32 {
            const length: u8 = @intCast(@min(bytes.len, FAMILY_BYTES_MAX));
            const family = &state.families[@intFromBool(code)];
            if (std.mem.eql(u8, family.name(), bytes[0..length])) {
                return if (family.missing) 0 else 1;
            }
            @memcpy(family.bytes[0..length], bytes[0..length]);
            family.len = length;
            for (std.enums.values(Kind)) |kind| {
                if (kind.is_code() != code) continue;
                const slot = &state.kind_faces[@backingInt(kind)];
                if (slot.*) |held| Source.release(&state.library, held);
                slot.* = null;
            }
            state.release_fallbacks();
            state.clear_caches();
            if (length == 0) {
                family.missing = false;
                return 3;
            }
            const kind: Kind = if (code) .mono else .regular;
            if (Source.open_family(&state.library, family.name(), kind)) |probe| {
                Source.release(&state.library, probe);
                family.missing = false;
                return 3;
            }
            family.missing = true;
            return 2;
        }

        /// A stable slot per style and whole point size; 0 when out of range or missing.
        pub fn face(state: *State, kind_number: u32, points: u32) u32 {
            const kind = Kind.from_number(kind_number) orelse return 0;
            const slot = base_slot(kind, points);
            if (slot == 0) return 0;
            const held = &state.kind_faces[@backingInt(kind)];
            if (held.* == null) {
                const family = &state.families[@intFromBool(kind.is_code())];
                const custom = if (family.len > 0 and !family.missing)
                    Source.open_family(&state.library, family.name(), kind)
                else
                    null;
                held.* = custom orelse Source.open_default(&state.library, kind);
            }
            return if (held.* == null) 0 else slot;
        }

        pub fn face_of(state: *const State, slot: u32) ?Face {
            if (slot == 0 or slot > FACE_LIMIT) return null;
            if (slot <= BASE_SLOTS) return state.kind_faces[@backingInt(slot_kind(slot))];
            const index = slot - BASE_SLOTS - 1;
            if (index >= state.fallback_count) return null;
            return state.fallbacks[index];
        }

        /// The key of `glyph` in `face`, which the call owns: the base slot when it is the
        /// base face, else a fallback slot, added when new.
        fn keep_glyph(state: *State, slot: u32, face_held: Face, glyph: u32) u32 {
            const library = &state.library;
            if (glyph == 0 or glyph > 0xffff) {
                Source.release(library, face_held);
                return 0;
            }
            if (state.face_of(slot)) |base| if (Source.same_face(base, face_held)) {
                Source.release(library, face_held);
                return glyph_key(slot, glyph);
            };
            for (state.fallbacks[0..state.fallback_count], 0..) |known, index| {
                if (!Source.same_face(known, face_held)) continue;
                Source.release(library, face_held);
                return glyph_key(BASE_SLOTS + 1 + @as(u32, @intCast(index)), glyph);
            }
            if (state.fallback_count == FALLBACK_MAX) {
                Source.release(library, face_held);
                return 0;
            }
            state.fallbacks[state.fallback_count] = face_held;
            state.fallback_count += 1;
            return glyph_key(BASE_SLOTS + state.fallback_count, glyph);
        }

        fn resolve_glyph(state: *State, slot: u32, scalar: u32) u32 {
            const base = state.face_of(slot) orelse return 0;
            if (scalar > 0x10ffff) return 0;
            const library = &state.library;
            const code_point: u21 = @intCast(scalar);
            const glyph = Source.glyph_index(library, base, code_point);
            if (glyph != 0 and glyph <= 0xffff) return glyph_key(slot, glyph);
            const other = Source.fallback(library, base, code_point) orelse return 0;
            return state.keep_glyph(slot, other, Source.glyph_index(library, other, code_point));
        }

        /// Misses are cached too: measuring and then painting the same missing character does
        /// not search the fallback cascade again.
        pub fn lookup(state: *State, slot: u32, scalar: u32) u32 {
            if (slot == 0 or slot > FACE_LIMIT or scalar > 0x10ffff) return 0;
            const code = (slot << 21) | (scalar & 0x1fffff);
            const index = (code *% 2654435761) >> 20;
            if (state.code[index] != code) {
                state.code[index] = code;
                state.glyph[index] = state.resolve_glyph(slot, scalar);
            }
            return state.glyph[index];
        }

        /// One glyph for a whole grapheme (a joined emoji), from the base face or its fallback.
        pub fn sequence(state: *State, slot: u32, bytes: []const u8) u32 {
            const base = state.face_of(slot) orelse return 0;
            if (bytes.len == 0 or bytes.len > SEQUENCE_BYTES_MAX) return 0;
            const shaped = Source.sequence(&state.library, base, bytes) orelse return 0;
            return state.keep_glyph(slot, shaped.face, shaped.glyph);
        }

        pub fn metrics(
            state: *State,
            slot: u32,
            px: u32,
            ascent: *f32,
            line: *f32,
            cap: *f32,
            x_height: *f32,
        ) bool {
            const held = state.face_of(slot) orelse return false;
            const em = Source.metrics(&state.library, held) orelse return false;
            const scale: f64 = @floatFromInt(px);
            ascent.* = @floatCast(em.ascent * scale);
            line.* = @floatCast(em.line * scale);
            cap.* = @floatCast(em.cap * scale);
            x_height.* = @floatCast(em.x_height * scale);
            return true;
        }

        pub fn advance(state: *State, key: u32, px: u32) f32 {
            const held = state.face_of(key_slot(key)) orelse return 0;
            const index = (key *% 2654435761) >> 20;
            if (state.advance_key[index] != key) {
                state.advance_em[index] = Source.design_advance(
                    &state.library,
                    held,
                    key_glyph(key),
                );
                state.advance_key[index] = key;
                state.advance_misses += 1;
            } else {
                state.advance_hits += 1;
            }
            return @floatCast(state.advance_em[index] * @as(f64, @floatFromInt(px)));
        }

        /// The pen adjustment between two glyphs of one face. The face and the two scalars
        /// decide the glyphs, so the cache keeps zeroes too.
        pub fn pair(state: *State, left: u32, right: u32, a: u32, b: u32, px: u32) f32 {
            const slot = key_slot(left);
            if (slot == 0 or slot != key_slot(right)) return 0;
            const held = state.face_of(slot) orelse return 0;
            if (a > 0x10ffff or b > 0x10ffff) return 0;
            const key = (@as(u64, slot) << 42) | (@as(u64, a) << 21) | b;
            const index: u32 = @intCast((key *% 11400714819323198485) >> 52);
            if (state.pair_code[index] != key) {
                state.pair_em[index] = Source.pair_em(
                    &state.library,
                    held,
                    key_glyph(left),
                    key_glyph(right),
                    @intCast(a),
                    @intCast(b),
                );
                state.pair_code[index] = key;
            }
            return state.pair_em[index] * @as(f32, @floatFromInt(px));
        }

        pub fn draw(
            state: *State,
            key: u32,
            px: u32,
            limit: u32,
            phase: u32,
            format: *DrawFormat,
            box: *[4]i16,
        ) ?[*]const u8 {
            const held = state.face_of(key_slot(key)) orelse return null;
            if (limit > BITMAP_SIDE_MAX or phase >= 4 or px == 0) return null;
            format.* = Source.draw(
                &state.library,
                held,
                key_glyph(key),
                px,
                limit,
                phase,
                &state.scratch,
                box,
            ) orelse return null;
            return &state.scratch;
        }
    };
}

/// The `ym_fonts_*` contract over `Native(Source)`.
fn Api(comptime Source: type) type {
    return struct {
        const State = Native(Source);
        const gpa = std.heap.page_allocator;

        fn state_of(set: *Faces) *State {
            return @ptrCast(@alignCast(set));
        }

        fn catalog_of(cat: *const FontCatalog) *const Catalog {
            return @ptrCast(@alignCast(cat));
        }

        pub fn ym_fonts_open() ?*Faces {
            const state = State.open(gpa) orelse return null;
            return @ptrCast(state);
        }

        pub fn ym_fonts_close(set: *Faces) void {
            state_of(set).close(gpa);
        }

        pub fn ym_fonts_set_family(
            set: *Faces,
            code: bool,
            bytes: [*]const u8,
            len: c_uint,
        ) c_uint {
            return state_of(set).set_family(code, bytes[0..len]);
        }

        pub fn ym_fonts_face(set: *Faces, kind: c_uint, points: c_uint) c_uint {
            return state_of(set).face(kind, points);
        }

        pub fn ym_fonts_catalog_open() ?*FontCatalog {
            var builder: CatalogBuilder = .init(gpa);
            if (!Source.catalog(&builder)) {
                builder.deinit();
                return null;
            }
            const catalog = builder.finish() catch |err| {
                log.warn("font catalog: {t}", .{err});
                builder.deinit();
                return null;
            };
            return @ptrCast(catalog);
        }

        pub fn ym_fonts_catalog_count(cat: *const FontCatalog) c_uint {
            return @intCast(catalog_of(cat).entries.len);
        }

        pub fn ym_fonts_catalog_name(cat: *const FontCatalog, index: c_uint) ?[*:0]const u8 {
            const entries = catalog_of(cat).entries;
            if (index >= entries.len) return null;
            return entries[index].name.ptr;
        }

        pub fn ym_fonts_catalog_mono(cat: *const FontCatalog, index: c_uint) bool {
            const entries = catalog_of(cat).entries;
            if (index >= entries.len) return false;
            return entries[index].mono;
        }

        pub fn ym_fonts_catalog_close(cat: *FontCatalog) void {
            const catalog: *Catalog = @ptrCast(@alignCast(cat));
            catalog.deinit();
        }

        pub fn ym_fonts_lookup(set: *Faces, slot: c_uint, scalar: u32) u32 {
            return state_of(set).lookup(slot, scalar);
        }

        pub fn ym_fonts_sequence(set: *Faces, slot: c_uint, bytes: [*]const u8, len: c_uint) u32 {
            return state_of(set).sequence(slot, bytes[0..len]);
        }

        pub fn ym_fonts_metrics(
            set: *Faces,
            slot: c_uint,
            px: c_uint,
            ascent: *f32,
            line: *f32,
            cap: *f32,
            x_height: *f32,
        ) bool {
            return state_of(set).metrics(slot, px, ascent, line, cap, x_height);
        }

        pub fn ym_fonts_advance(set: *Faces, key: u32, px: c_uint) f32 {
            return state_of(set).advance(key, px);
        }

        pub fn ym_fonts_advance_stats(set: *const Faces, hits: *u64, misses: *u64) void {
            const state: *const State = @ptrCast(@alignCast(set));
            hits.* = state.advance_hits;
            misses.* = state.advance_misses;
        }

        pub fn ym_fonts_pair(set: *Faces, left: u32, right: u32, a: u32, b: u32, px: c_uint) f32 {
            return state_of(set).pair(left, right, a, b, px);
        }

        pub fn ym_fonts_draw(
            set: *Faces,
            key: u32,
            px: c_uint,
            limit: c_uint,
            phase: c_uint,
            format: *DrawFormat,
            box: *[4]i16,
        ) ?[*]const u8 {
            return state_of(set).draw(key, px, limit, phase, format, box);
        }
    };
}

/// A system with no native backend: no face set opens.
const NoSource = struct {
    pub const Library = struct {
        pub fn init(library: *Library) bool {
            library.* = .{};
            return false;
        }

        pub fn deinit(library: *Library) void {
            library.* = undefined;
        }
    };

    pub const Face = struct {};

    pub const Shaped = struct { face: Face, glyph: u32 };

    pub fn open_family(_: *Library, _: []const u8, _: Kind) ?Face {
        return null;
    }

    pub fn open_default(_: *Library, _: Kind) ?Face {
        return null;
    }

    pub fn retain(_: *Library, face: Face) Face {
        return face;
    }

    pub fn release(_: *Library, _: Face) void {}

    pub fn same_face(_: Face, _: Face) bool {
        return true;
    }

    pub fn glyph_index(_: *Library, _: Face, _: u21) u32 {
        return 0;
    }

    pub fn fallback(_: *Library, _: Face, _: u21) ?Face {
        return null;
    }

    pub fn sequence(_: *Library, _: Face, _: []const u8) ?Shaped {
        return null;
    }

    pub fn design_advance(_: *Library, _: Face, _: u16) f64 {
        return 0;
    }

    pub fn metrics(_: *Library, _: Face) ?Metrics {
        return null;
    }

    pub fn pair_em(_: *Library, _: Face, _: u16, _: u16, _: u21, _: u21) f32 {
        return 0;
    }

    pub fn draw(
        _: *Library,
        _: Face,
        _: u16,
        _: u32,
        _: u32,
        _: u32,
        _: []u8,
        _: *[4]i16,
    ) ?DrawFormat {
        return null;
    }

    pub fn catalog(_: *CatalogBuilder) bool {
        return false;
    }
};

/// A source for the engine tests: face 1 has Latin, face 2 has CJK and emoji.
const FakeSource = struct {
    pub const Library = struct {
        open_faces: i32 = 0,
        fallback_calls: u32 = 0,
        advance_calls: u32 = 0,

        pub fn init(library: *Library) bool {
            library.* = .{};
            return true;
        }

        pub fn deinit(library: *Library) void {
            assert(library.open_faces == 0);
            library.* = undefined;
        }
    };

    pub const Face = struct { id: u8 };

    pub const Shaped = struct { face: Face, glyph: u32 };

    pub fn open_family(library: *Library, family: []const u8, _: Kind) ?Face {
        if (!std.ascii.eqlIgnoreCase(family, "Latin")) return null;
        library.open_faces += 1;
        return .{ .id = 1 };
    }

    pub fn open_default(library: *Library, _: Kind) ?Face {
        library.open_faces += 1;
        return .{ .id = 1 };
    }

    pub fn retain(library: *Library, face: Face) Face {
        library.open_faces += 1;
        return face;
    }

    pub fn release(library: *Library, _: Face) void {
        library.open_faces -= 1;
    }

    pub fn same_face(a: Face, b: Face) bool {
        return a.id == b.id;
    }

    pub fn glyph_index(_: *Library, face: Face, scalar: u21) u32 {
        return switch (face.id) {
            1 => if (scalar < 0x3000) scalar % 500 + 1 else 0,
            else => if (scalar >= 0x3000 and scalar < 0x10ffff) scalar % 900 + 1 else 0,
        };
    }

    pub fn fallback(library: *Library, _: Face, scalar: u21) ?Face {
        library.fallback_calls += 1;
        if (scalar < 0x3000 or scalar == 0x10ffff) return null;
        library.open_faces += 1;
        return .{ .id = 2 };
    }

    pub fn sequence(library: *Library, _: Face, bytes: []const u8) ?Shaped {
        if (bytes.len < 4) return null;
        library.open_faces += 1;
        return .{ .face = .{ .id = 2 }, .glyph = 77 };
    }

    pub fn design_advance(library: *Library, face: Face, glyph: u16) f64 {
        library.advance_calls += 1;
        return @as(f64, @floatFromInt(face.id)) * 0.25 + @as(f64, @floatFromInt(glyph)) / 1000;
    }

    pub fn metrics(_: *Library, _: Face) ?Metrics {
        return .{ .ascent = 0.75, .line = 1.25, .cap = 0.7, .x_height = 0.5 };
    }

    pub fn pair_em(_: *Library, _: Face, _: u16, _: u16, a: u21, b: u21) f32 {
        return if (a == 'T' and b == 'o') -0.125 else 0;
    }

    pub fn draw(
        _: *Library,
        _: Face,
        glyph: u16,
        px: u32,
        limit: u32,
        phase: u32,
        scratch: []u8,
        box: *[4]i16,
    ) ?DrawFormat {
        if (px > limit) return null;
        scratch[0] = @truncate(glyph);
        box.* = .{ @intCast(phase), -@as(i16, @intCast(px)), @intCast(px), @intCast(px) };
        return .outline;
    }

    pub fn catalog(builder: *CatalogBuilder) bool {
        const names = [_]struct { []const u8, bool }{
            .{ "Zapf", false },    .{ ".Hidden", false }, .{ "arial", false },
            .{ "Menlo", true },    .{ "Arial", false },   .{ "@Vertical", false },
            .{ "Courier", false }, .{ "Courier", true },  .{ "", false },
        };
        for (names) |entry| builder.add(entry[0], entry[1]) catch return false;
        return true;
    }
};

test "gui system font: the backend follows the operating system" {
    try std.testing.expectEqual(Backend.core_text, Backend.of(.macos));
    try std.testing.expectEqual(Backend.direct_write, Backend.of(.windows));
    try std.testing.expectEqual(Backend.fontconfig_ft_hb, Backend.of(.linux));
    try std.testing.expectEqual(Backend.none, Backend.of(.freebsd));
    try std.testing.expectEqual(backend != .none, available);
    try std.testing.expectEqual(Backend.of(builtin.os.tag), backend);
}

test "gui system font: keys pack the slot over the glyph" {
    const slot = base_slot(.mono, 12);
    try std.testing.expectEqual((12 - POINT_MIN) * KINDS + 3, slot);
    try std.testing.expectEqual(Kind.mono, slot_kind(slot));
    try std.testing.expectEqual(Kind.medium, slot_kind(base_slot(.medium, POINT_MAX)));
    try std.testing.expectEqual(0, base_slot(.regular, POINT_MIN - 1));
    try std.testing.expectEqual(0, base_slot(.regular, POINT_MAX + 1));
    const key = glyph_key(FACE_LIMIT, 0xffff);
    try std.testing.expectEqual(FACE_LIMIT, key_slot(key));
    try std.testing.expectEqual(0xffff, key_glyph(key));
    try std.testing.expectEqual(null, Kind.from_number(0));
    try std.testing.expectEqual(null, Kind.from_number(5));
    try std.testing.expectEqual(600, Kind.semibold.weight());
}

test "gui system font: UTF-8 and UTF-16 convert both ways" {
    var wide: [32]u16 = undefined;
    const text = "Aé日😀";
    const encoded = utf8_to_utf16z(text, &wide).?;
    try std.testing.expectEqualSlices(u16, &.{ 'A', 0xe9, 0x65e5, 0xd83d, 0xde00 }, encoded);
    try std.testing.expectEqual(0, encoded.ptr[encoded.len]);
    var narrow: [32]u8 = undefined;
    try std.testing.expectEqualStrings(text, utf16_to_utf8(encoded, &narrow).?);
    try std.testing.expectEqual(null, utf8_to_utf16z(text, wide[0..5]));
    try std.testing.expectEqual(null, utf16_to_utf8(encoded, narrow[0..8]));
    // A lone surrogate and a bad byte become the replacement character.
    try std.testing.expectEqualStrings("\u{fffd}x", utf16_to_utf8(&.{ 0xd800, 'x' }, &narrow).?);
    const bad = utf8_to_utf16z("\xffa", &wide).?;
    try std.testing.expectEqualSlices(u16, &.{ 0xfffd, 'a' }, bad);
}

test "gui system font: premultiplied BGRA becomes straight RGBA" {
    var pixels = [_]u8{
        // Half-transparent blue, premultiplied: B=128, G=0, R=0, A=128.
        128, 0,   0,   128,
        // Opaque orange: B=0, G=128, R=255.
        0,   128, 255, 255,
        // Transparent with stray color.
        9,   9,   9,   0,
    };
    bgra_to_rgba(&pixels);
    try std.testing.expectEqualSlices(u8, &.{
        0, 0, 255, 128, 255, 128, 0, 255, 0, 0, 0, 0,
    }, &pixels);
}

test "gui system font: a box filter halves a bitmap strike" {
    var source: [4 * 4 * 4]u8 = @splat(0);
    // The left half is opaque white, the right half transparent.
    for (0..4) |row| for (0..2) |column| {
        @memset(source[(row * 4 + column) * 4 ..][0..4], 255);
    };
    var out: [2 * 2 * 4]u8 = undefined;
    scale_rgba(&source, 4, 4, &out, 2, 2);
    try std.testing.expectEqualSlices(u8, &.{
        255, 255, 255, 255, 0, 0, 0, 0, 255, 255, 255, 255, 0, 0, 0, 0,
    }, &out);
    var up: [8 * 8 * 4]u8 = undefined;
    scale_rgba(&source, 4, 4, &up, 8, 8);
    try std.testing.expectEqual(255, up[3]);
    try std.testing.expectEqual(0, up[(8 * 8 - 1) * 4 + 3]);
}

test "gui system font: the catalog sorts, merges and drops hidden names" {
    var builder: CatalogBuilder = .init(std.testing.allocator);
    try std.testing.expect(FakeSource.catalog(&builder));
    const catalog = try builder.finish();
    defer catalog.deinit();
    const names = catalog.entries;
    try std.testing.expectEqual(5, names.len);
    try std.testing.expectEqualStrings("Arial", names[0].name);
    try std.testing.expectEqualStrings("arial", names[1].name);
    try std.testing.expectEqualStrings("Courier", names[2].name);
    try std.testing.expect(names[2].mono);
    try std.testing.expectEqualStrings("Menlo", names[3].name);
    try std.testing.expectEqualStrings("Zapf", names[4].name);
    try std.testing.expect(!names[4].mono);
}

test "gui system font: the engine keeps fallback faces in their own slots" {
    const Engine = Native(FakeSource);
    const state = Engine.open(std.testing.allocator).?;
    defer state.close(std.testing.allocator);
    const slot = state.face(1, 14);
    try std.testing.expectEqual(base_slot(.regular, 14), slot);
    try std.testing.expectEqual(slot, state.face(1, 14));
    try std.testing.expectEqual(0, state.face(0, 14));
    try std.testing.expectEqual(0, state.face(1, 400));
    const latin = state.lookup(slot, 'A');
    try std.testing.expectEqual(glyph_key(slot, 'A' % 500 + 1), latin);
    const cjk = state.lookup(slot, 0x65e5);
    try std.testing.expectEqual(BASE_SLOTS + 1, key_slot(cjk));
    // A second fallback scalar reuses the fallback face; a repeated lookup is cached.
    try std.testing.expectEqual(BASE_SLOTS + 1, key_slot(state.lookup(slot, 0x1f600)));
    const calls = state.library.fallback_calls;
    _ = state.lookup(slot, 0x65e5);
    try std.testing.expectEqual(calls, state.library.fallback_calls);
    // A missing scalar is cached as zero.
    try std.testing.expectEqual(0, state.lookup(slot, 0x10ffff));
    try std.testing.expectEqual(0, state.lookup(slot, 0x10ffff));
    try std.testing.expectEqual(calls + 1, state.library.fallback_calls);
    const joined = state.sequence(slot, "\u{1f469}\u{200d}\u{1f4bb}");
    try std.testing.expectEqual(glyph_key(BASE_SLOTS + 1, 77), joined);
    try std.testing.expectEqual(0, state.sequence(slot, "ab"));
    try std.testing.expectEqual(1, state.fallback_count);
}

test "gui system font: advances hit the cache and pairs scale with the size" {
    const Engine = Native(FakeSource);
    const state = Engine.open(std.testing.allocator).?;
    defer state.close(std.testing.allocator);
    const slot = state.face(2, 12);
    const a = state.lookup(slot, 'A');
    const first = state.advance(a, 10);
    try std.testing.expectEqual(1, state.advance_misses);
    try std.testing.expectApproxEqAbs(first * 2, state.advance(a, 20), 0.0001);
    try std.testing.expectEqual(1, state.advance_hits);
    try std.testing.expectEqual(1, state.library.advance_calls);
    const t = state.lookup(slot, 'T');
    const o = state.lookup(slot, 'o');
    try std.testing.expectEqual(-2, state.pair(t, o, 'T', 'o', 16));
    try std.testing.expectEqual(0, state.pair(o, t, 'o', 'T', 16));
    try std.testing.expectEqual(0, state.pair(t, state.lookup(slot, 0x65e5), 'T', 0x65e5, 16));
    var ascent: f32 = 0;
    var line: f32 = 0;
    var cap: f32 = 0;
    var x_height: f32 = 0;
    try std.testing.expect(state.metrics(slot, 20, &ascent, &line, &cap, &x_height));
    try std.testing.expectEqual(15, ascent);
    try std.testing.expectEqual(25, line);
    try std.testing.expect(!state.metrics(0, 20, &ascent, &line, &cap, &x_height));
    var format: DrawFormat = .alpha;
    var box: [4]i16 = undefined;
    try std.testing.expect(state.draw(a, 20, 64, 2, &format, &box) != null);
    try std.testing.expectEqual(DrawFormat.outline, format);
    try std.testing.expectEqual([4]i16{ 2, -20, 20, 20 }, box);
    try std.testing.expectEqual(null, state.draw(a, 20, 64, 4, &format, &box));
    try std.testing.expectEqual(null, state.draw(a, 20, BITMAP_SIDE_MAX + 1, 0, &format, &box));
}

test "gui system font: a family change reports found and changed and clears the faces" {
    const Engine = Native(FakeSource);
    const state = Engine.open(std.testing.allocator).?;
    defer state.close(std.testing.allocator);
    const slot = state.face(1, 14);
    _ = state.lookup(slot, 0x65e5);
    try std.testing.expectEqual(1, state.fallback_count);
    try std.testing.expectEqual(3, state.set_family(false, "latin"));
    try std.testing.expectEqual(0, state.fallback_count);
    try std.testing.expectEqual(null, state.kind_faces[1]);
    try std.testing.expectEqual(1, state.set_family(false, "latin"));
    try std.testing.expectEqual(2, state.set_family(false, "Nowhere"));
    try std.testing.expectEqual(0, state.set_family(false, "Nowhere"));
    // A missing family still draws with the system face.
    try std.testing.expectEqual(slot, state.face(1, 14));
    try std.testing.expectEqual(3, state.set_family(false, ""));
    try std.testing.expectEqual(3, state.set_family(true, "Latin"));
}
test "gui system font: lookup rejects invalid slot or scalar without poisoning cache" {
    const Engine = Native(FakeSource);
    const state = Engine.open(std.testing.allocator).?;
    defer state.close(std.testing.allocator);
    const slot = state.face(1, 14);
    const valid = state.lookup(slot, 'A');
    try std.testing.expect(valid != 0);
    // Out-of-range scalar whose low 21 bits match 'A' must not alias or overwrite the cache entry.
    try std.testing.expectEqual(@as(u32, 0), state.lookup(slot, 0x200000 | 'A'));
    try std.testing.expectEqual(@as(u32, 0), state.lookup(0, 0));
    try std.testing.expectEqual(@as(u32, 0), state.lookup(FACE_LIMIT + 1, 'A'));
    try std.testing.expectEqual(valid, state.lookup(slot, 'A'));
}

test "gui system font: the backend sources compile on every host" {
    _ = @import("system_font_win.zig");
    _ = @import("system_font_linux.zig");
}
