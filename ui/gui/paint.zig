//! The pixel painter: the commands of a ymui frame as fills, clips and images on a backend, in
//! physical pixels. The painter decides every coordinate; a backend only draws (the SDL
//! renderer in `window.zig`, a recorder in the tests).
//!
//! Text: each glyph of the role's font (`font.zig`) is one image from the atlas, placed by the
//! same run as the measure, so the drawn text matches the layout and the caret. Shapes: a fill
//! or a border with a radius takes its four corners from an antialiased mask in the atlas and
//! its straight parts from fills.

const std = @import("std");
const gpu_shapes = @import("gpu_shapes.zig");
const popup_shadow = @import("popup_shadow.zig");
const toast_shadow = @import("toast_shadow.zig");
const ymui = @import("ymui");
const font = @import("font.zig");
const raster = @import("raster.zig");
pub const ImageStore = @import("image_store.zig");
const assert = std.debug.assert;
const Frame = ymui.Frame;
const Command = ymui.Command;
const Rect = ymui.metrics.Rect;
const Size = ymui.metrics.Size;
const TextRole = ymui.metrics.TextRole;
const Rgba = ymui.command.Rgba;
const Caret = ymui.command.Caret;
const Area = font.Area;

/// The deepest nesting of clips: Levi nests one per scroll area.
pub const CLIP_DEPTH_MAX = 32;
const SHAPE_TILES_MAX = 512;
/// Segments per quarter circle of a dashed border's corner.
const DASH_CORNER_STEPS = 6;
const SHAPE_WORK_MAX = 32 * 1024 * 1024;
comptime {
    assert(raster.SIDE_MAX <= font.GLYPH_SIDE_MAX);
}
/// The width of a bar caret and the height of an underline caret, in logical pixels.
pub const CARET_PIXELS: f32 = 2;
const UI_LEADING_POINTS: f32 = 5;
/// A coordinate past this many physical pixels is cut: Levi gives finite boxes, so this only
/// guards the cast.
const COORDINATE_MAX: f32 = 1 << 24;

/// The window's scales.
pub const Scale = struct {
    /// The window in logical pixels (SDL window coordinates): the layout unit.
    logical: Size,
    /// Physical pixels per logical pixel: 2 on a Retina display.
    density: f32 = 1,
    /// The scale of the ui tokens (spacing, the line): the display's content scale.
    ui: f32 = 1,

    /// From the window size in logical and in physical pixels, and the display scale (the
    /// density times the content scale). A zero or unknown value counts as 1.
    pub fn of(logical: Size, physical_width: f32, display_scale: f32) Scale {
        const known = logical.width > 0 and physical_width > 0;
        const density = if (known) physical_width / logical.width else 1;
        const ui = if (display_scale > 0) display_scale / density else 1;
        return .{ .logical = logical, .density = density, .ui = @max(ui, 0.25) };
    }
};

/// A rectangle in physical pixels.
pub const PixelRect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,

    pub fn is_empty(rect: PixelRect) bool {
        return rect.width <= 0 or rect.height <= 0;
    }

    pub fn intersect(a: PixelRect, b: PixelRect) PixelRect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.width, b.x + b.width);
        const y1 = @min(a.y + a.height, b.y + b.height);
        return .{ .x = x0, .y = y0, .width = @max(x1 - x0, 0), .height = @max(y1 - y0, 0) };
    }
};

pub fn to_pixel(value: f32, density: f32) i32 {
    return @intFromFloat(@round(std.math.clamp(value * density, -COORDINATE_MAX, COORDINATE_MAX)));
}

/// The nearest turn step of the atlas to a clockwise rotation in radians.
pub fn turn_of(rotation: f32) u5 {
    if (!std.math.isFinite(rotation)) return 0;
    const steps = @as(f32, font.TURN_STEPS);
    const turns = @mod(@round(rotation / (2 * std.math.pi) * steps), steps);
    assert(turns >= 0 and turns < steps);
    return @intFromFloat(turns);
}

/// Round the baseline, not the slot edges. An odd spare pixel goes below the capitals.
fn label_baseline(box: Rect, density: f32, sized: font.Sized) i32 {
    const y = box.y * density;
    const height = box.height * density;
    const baseline = if (sized.cap > 0)
        @floor(y + (height + sized.cap) / 2 + 0.01)
    else
        @round(y + @max(0, @round((height - sized.line) / 2)) + sized.ascent);
    return @intFromFloat(std.math.clamp(baseline, -COORDINATE_MAX, COORDINATE_MAX));
}

/// Use the reference's baseline formula with the lowercase band and the nearest device row.
fn input_baseline(y: f32, height: f32, density: f32, sized: font.Sized) i32 {
    if (sized.x_height <= 0) return label_baseline(.{ .y = y, .height = height }, density, sized);
    const baseline = @round((y + height / 2) * density + sized.x_height / 2);
    return @intFromFloat(std.math.clamp(baseline, -COORDINATE_MAX, COORDINATE_MAX));
}

/// The device row that puts the capitals in the middle of the drawn box. An odd row of space goes
/// above them: a round top draws a pale row there.
fn middle_baseline(slot: Rect, density: f32, sized: font.Sized) i32 {
    if (sized.cap <= 0) return label_baseline(slot, density, sized);
    const box = pixel_rect(slot, density);
    // The font smoothing of a native face fills a part of a row; a bundled face leaves it pale.
    const native = sized.slot != 0;
    const cap: i32 = @intFromFloat(if (native) @ceil(sized.cap) else @floor(sized.cap));
    const above = @divFloor(box.height - cap + 1, 2);
    return box.y + above + cap;
}

/// Text uses its capital band, not the full line height or atlas padding. Return offsets
/// from the supplied slot so layout can use the same snapped baseline as the paint pass.
pub fn cap_ink(
    fonts: *const font.Fonts,
    kind: ymui.metrics.LabelType,
    slot: Rect,
    scale: Scale,
) ?ymui.context.InkBand {
    const sized = fonts.label_font(kind, scale.ui, scale.density);
    if (sized.cap <= 0 or slot.height <= 0) return null;
    const base: f32 = @floatFromInt(label_baseline(slot, scale.density, sized));
    return .{
        .top = (base - sized.cap) / scale.density - slot.y,
        .bottom = base / scale.density - slot.y,
    };
}

/// The physical pixels of a logical box: each edge rounds on its own, so boxes that touch in
/// logical pixels touch in physical pixels.
pub fn pixel_rect(box: Rect, density: f32) PixelRect {
    const x0 = to_pixel(box.x, density);
    const y0 = to_pixel(box.y, density);
    const x1 = to_pixel(box.x + box.width, density);
    const y1 = to_pixel(box.y + box.height, density);
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

/// The longest start of `text` that has at most `bytes_max` bytes, no NUL, and does not cut
/// a codepoint.
pub fn utf8_prefix(text: []const u8, bytes_max: usize) []const u8 {
    var end = @min(text.len, bytes_max);
    if (std.mem.findScalar(u8, text[0..end], 0)) |nul| end = nul;
    if (end == text.len) return text;
    // A continuation byte at the cut belongs to the codepoint before it: at most 3 steps back.
    for (0..3) |_| {
        if (end == 0 or text[end] & 0xc0 != 0x80) break;
        end -= 1;
    }
    return text[0..end];
}

/// The text measure in logical pixels: one line of the role's font at the physical size, and
/// the role's leading. The measure cache stores the pen, not a snapped label width. A whole
/// label snaps once in Context; wrapping, kerning and adjacent styled spans need raw advances.
pub fn measure(fonts: *const font.Fonts, role: TextRole, text: []const u8, scale: Scale) Size {
    return measure_label(fonts, .{ .role = role }, text, scale);
}

pub fn measure_label(
    fonts: *const font.Fonts,
    kind: ymui.metrics.LabelType,
    text: []const u8,
    scale: Scale,
) Size {
    const sized = fonts.label_font(kind, scale.ui, scale.density);
    var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = text };
    // The run ends at the text's end or at RUN_CODEPOINTS_MAX.
    while (run.next()) |_| {}
    const leading: f32 = switch (kind.role) {
        .ui, .medium, .bold, .h3 => UI_LEADING_POINTS,
        .mono, .small => 4,
        .h1, .h2 => 6,
    };
    return .{
        .width = run.pen / scale.density,
        // Reserve the complete font box: rounding down can cut its last device row.
        .height = switch (kind.style) {
            .stat => ymui.metrics.TypeStyle.stat.points().?.line * scale.ui,
            .editor => @ceil(sized.line) / scale.density,
            else => @ceil(sized.line) / scale.density + leading * scale.ui,
        },
    };
}

/// Shapes `text` once for `kind` at `scale`, filling `xs_out[i]` with the cumulative logical width
/// after byte `i` (`xs_out.len == text.len`). Invisible codepoints hold the prior pen; multi-byte
/// UTF-8 scalars and joined emoji sequences advance to the post-glyph pen across their span so
/// callers never split inside a grapheme.
pub fn shape_advances(
    fonts: *const font.Fonts,
    kind: ymui.metrics.LabelType,
    text: []const u8,
    scale: Scale,
    xs_out: []f32,
) void {
    assert(xs_out.len == text.len);
    if (text.len == 0) return;
    const sized = fonts.label_font(kind, scale.ui, scale.density);
    var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = text };
    var filled: usize = 0;
    var prev_w: f32 = 0;
    while (run.index < text.len) {
        while (run.index < text.len) {
            const cp, const step = font.decode(text[run.index..]);
            if (!font.is_invisible(cp)) break;
            const inv_end = run.index + step;
            @memset(xs_out[filled..inv_end], prev_w);
            filled = inv_end;
            run.index = inv_end;
            run.previous_scalar = null;
        }
        if (run.index >= text.len) break;
        run.count = 0;
        if (run.next() == null) break;
        const next_w = run.pen / scale.density;
        @memset(xs_out[filled..run.index], next_w);
        filled = run.index;
        prev_w = next_w;
    }
    if (filled < text.len) {
        @memset(xs_out[filled..text.len], prev_w);
    }
}

/// Longest whole-codepoint prefix of `text[from_byte..]` whose logical width is at most
/// `max_width`, shaped directly without touching the paragraph cache.
pub fn fit_from_uncached(
    fonts: *const font.Fonts,
    kind: ymui.metrics.LabelType,
    text: []const u8,
    from_byte: usize,
    max_width: f32,
    scale: Scale,
) ymui.context.FitResult {
    if (from_byte >= text.len or max_width < 0) return .{ .len = 0, .width = 0 };
    const slice = text[from_byte..];
    const sized = fonts.label_font(kind, scale.ui, scale.density);
    var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = slice };
    var best_len: usize = 0;
    var best_w: f32 = 0;
    while (run.index < slice.len) {
        while (run.index < slice.len) {
            const cp, const step = font.decode(slice[run.index..]);
            if (!font.is_invisible(cp)) break;
            run.index += step;
            run.previous_scalar = null;
            best_len = run.index;
        }
        if (run.index >= slice.len) break;
        run.count = 0;
        if (run.next() == null) break;
        const next_w = run.pen / scale.density;
        if (next_w > max_width) break;
        best_len = run.index;
        best_w = next_w;
    }
    return .{ .len = best_len, .width = best_w };
}

/// What the text measure depends on besides the text and its role: the font of each role, the
/// font families and the scales. `generation` changes when one of them changes, so a cache of
/// measured text (the timeline's wrapped lines) lays out again at the same width, and the placed
/// runs shape again from the new faces. The window size is not in it: the measure does not read it.
pub const MeasureState = struct {
    roles: std.EnumArray(TextRole, font.RoleFont),
    family_generation: u32,
    density: f32,
    ui: f32,
    generation: u32 = 0,

    pub fn of(fonts: *const font.Fonts, scale: Scale) MeasureState {
        return .{
            .roles = fonts.roles,
            .family_generation = fonts.family_generation,
            .density = scale.density,
            .ui = scale.ui,
        };
    }

    /// Takes the fonts and the scale of the next frame: a change starts a new generation.
    pub fn update(state: *MeasureState, fonts: *const font.Fonts, scale: Scale) void {
        const same = state.density == scale.density and state.ui == scale.ui and
            state.family_generation == fonts.family_generation and
            std.meta.eql(state.roles, fonts.roles);
        if (same) return;
        const generation = state.generation +% 1;
        state.* = .of(fonts, scale);
        state.generation = generation;
    }
};

/// Two-frame double-buffered cache of placed glyph runs, keyed by sized font and text bytes
/// (excluding color, position, and clip). Fixed capacity allocated once at init; zero allocations
/// per frame. Swapping at frame end evicts unused runs after one frame with no LRU bookkeeping.
pub const PlacedRunCache = struct {
    pub const RUN_BYTES_MAX = 256;
    pub const ENTRIES_MAX = 1024;
    const TABLE_SLOTS = 2048;
    const BYTES_MAX = 64 * 1024;
    const GLYPHS_MAX = 32 * 1024;
    const EMPTY_ENTRY: u16 = std.math.maxInt(u16);

    comptime {
        assert(std.math.isPowerOfTwo(TABLE_SLOTS));
        assert(ENTRIES_MAX < EMPTY_ENTRY);
    }

    pub const Key = struct {
        slot: u32,
        face: font.Face,
        pixels: u16,

        fn of(sized: font.Sized) Key {
            return .{ .slot = sized.slot, .face = sized.face, .pixels = sized.pixels };
        }
    };

    pub const Outcome = enum { hit_current, hit_previous, miss };
    pub const Lookup = struct { placed: []const font.Placed, outcome: Outcome };

    const Entry = struct {
        hash: u64,
        key: Key,
        bytes_offset: u32,
        bytes_len: u16,
        glyphs_offset: u32,
        glyphs_len: u16,
    };

    const Bank = struct {
        table: []u16,
        entries: []Entry,
        bytes: []u8,
        glyphs: []font.Placed,
        entry_count: u16 = 0,
        byte_len: u32 = 0,
        glyph_len: u32 = 0,

        fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Bank {
            const table = try gpa.alloc(u16, TABLE_SLOTS);
            errdefer gpa.free(table);
            const entries = try gpa.alloc(Entry, ENTRIES_MAX);
            errdefer gpa.free(entries);
            const bytes = try gpa.alloc(u8, BYTES_MAX);
            errdefer gpa.free(bytes);
            const glyphs = try gpa.alloc(font.Placed, GLYPHS_MAX);
            @memset(table, EMPTY_ENTRY);
            return .{
                .table = table,
                .entries = entries,
                .bytes = bytes,
                .glyphs = glyphs,
            };
        }

        fn deinit(bank: *Bank, gpa: std.mem.Allocator) void {
            gpa.free(bank.glyphs);
            gpa.free(bank.bytes);
            gpa.free(bank.entries);
            gpa.free(bank.table);
            bank.* = undefined;
        }

        fn reset(bank: *Bank) void {
            bank.entry_count = 0;
            bank.byte_len = 0;
            bank.glyph_len = 0;
            @memset(bank.table, EMPTY_ENTRY);
        }

        fn find(
            bank: *const Bank,
            hash: u64,
            key: Key,
            text_bytes: []const u8,
        ) ?[]const font.Placed {
            var idx: usize = @intCast(hash & (TABLE_SLOTS - 1));
            while (true) {
                const slot = bank.table[idx];
                if (slot == EMPTY_ENTRY) return null;
                const entry = &bank.entries[slot];
                const stored = bank.bytes[entry.bytes_offset..][0..entry.bytes_len];
                if (entry.hash == hash and entry.bytes_len == text_bytes.len and
                    std.meta.eql(entry.key, key) and std.mem.eql(u8, stored, text_bytes))
                {
                    return bank.glyphs[entry.glyphs_offset..][0..entry.glyphs_len];
                }
                idx = (idx + 1) & (TABLE_SLOTS - 1);
            }
        }

        fn insert_entry(bank: *Bank, hash: u64, entry_index: u16) void {
            var idx: usize = @intCast(hash & (TABLE_SLOTS - 1));
            while (bank.table[idx] != EMPTY_ENTRY) {
                idx = (idx + 1) & (TABLE_SLOTS - 1);
            }
            bank.table[idx] = entry_index;
        }

        fn copy_from(
            bank: *Bank,
            hash: u64,
            key: Key,
            text_bytes: []const u8,
            placed: []const font.Placed,
        ) ?[]const font.Placed {
            if (bank.entry_count >= ENTRIES_MAX) return null;
            if (bank.byte_len + text_bytes.len > BYTES_MAX) return null;
            if (bank.glyph_len + placed.len > GLYPHS_MAX) return null;
            const b_off = bank.byte_len;
            const g_off = bank.glyph_len;
            @memcpy(bank.bytes[b_off..][0..text_bytes.len], text_bytes);
            @memcpy(bank.glyphs[g_off..][0..placed.len], placed);
            const entry_index = bank.entry_count;
            bank.entries[entry_index] = .{
                .hash = hash,
                .key = key,
                .bytes_offset = b_off,
                .bytes_len = @intCast(text_bytes.len),
                .glyphs_offset = g_off,
                .glyphs_len = @intCast(placed.len),
            };
            bank.entry_count += 1;
            bank.byte_len += @intCast(text_bytes.len);
            bank.glyph_len += @intCast(placed.len);
            bank.insert_entry(hash, entry_index);
            return bank.glyphs[g_off..][0..placed.len];
        }
    };

    banks: [2]Bank,
    current: u1 = 0,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!PlacedRunCache {
        var b0: Bank = try .init(gpa);
        errdefer b0.deinit(gpa);
        const b1: Bank = try .init(gpa);
        return .{ .banks = .{ b0, b1 } };
    }

    pub fn deinit(cache: *PlacedRunCache, gpa: std.mem.Allocator) void {
        cache.banks[1].deinit(gpa);
        cache.banks[0].deinit(gpa);
        cache.* = undefined;
    }

    pub fn clear(cache: *PlacedRunCache) void {
        cache.banks[0].reset();
        cache.banks[1].reset();
    }

    /// Promote the current frame bank to previous and clear the new current frame bank.
    pub fn finish_frame(cache: *PlacedRunCache) void {
        cache.current = 1 - cache.current;
        cache.banks[cache.current].reset();
    }

    pub fn get_or_shape(
        cache: *PlacedRunCache,
        fonts: *const font.Fonts,
        sized: font.Sized,
        text_bytes: []const u8,
    ) ?Lookup {
        if (text_bytes.len > RUN_BYTES_MAX) return null;
        const key = Key.of(sized);
        const seed = (@as(u64, key.slot) << 24) | (@as(u64, key.pixels) << 8) |
            @as(u64, @backingInt(key.face));
        const hash = std.hash.Wyhash.hash(seed, text_bytes);

        const cur = &cache.banks[cache.current];
        if (cur.find(hash, key, text_bytes)) |placed| {
            return .{ .placed = placed, .outcome = .hit_current };
        }
        const prev = &cache.banks[1 - cache.current];
        if (prev.find(hash, key, text_bytes)) |placed| {
            const promoted = cur.copy_from(hash, key, text_bytes, placed) orelse placed;
            return .{ .placed = promoted, .outcome = .hit_previous };
        }

        if (cur.entry_count >= ENTRIES_MAX) return null;
        if (cur.byte_len + text_bytes.len > BYTES_MAX) return null;
        const g_start = cur.glyph_len;
        var g_cursor = g_start;
        var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = text_bytes };
        while (run.next()) |placed| {
            if (g_cursor >= GLYPHS_MAX) return null;
            cur.glyphs[g_cursor] = placed;
            g_cursor += 1;
        }
        const g_len: u16 = @intCast(g_cursor - g_start);
        const b_off = cur.byte_len;
        @memcpy(cur.bytes[b_off..][0..text_bytes.len], text_bytes);
        const entry_index = cur.entry_count;
        cur.entries[entry_index] = .{
            .hash = hash,
            .key = key,
            .bytes_offset = b_off,
            .bytes_len = @intCast(text_bytes.len),
            .glyphs_offset = g_start,
            .glyphs_len = g_len,
        };
        cur.entry_count += 1;
        cur.byte_len += @intCast(text_bytes.len);
        cur.glyph_len = g_cursor;
        cur.insert_entry(hash, entry_index);
        return .{ .placed = cur.glyphs[g_start..g_cursor], .outcome = .miss };
    }
};

/// What the text and the shapes draw with. The atlas fills as the paint asks for glyphs and
/// masks.
pub const Resources = struct {
    fonts: *const font.Fonts,
    atlas: *font.Atlas,
    /// Counts the missing-glyph boxes (tofu) drawn, when set: a check of the fonts.
    notdef_drawn: ?*u32 = null,
    images: ?Images = null,
    /// Optional 2-frame cache of placed glyph runs, keyed by sized font and text bytes.
    placed_runs: ?*PlacedRunCache = null,
};

/// One store borrowed during paint. Backends resolve and consume images synchronously.
pub const Images = struct { store: *ImageStore, gpa: std.mem.Allocator };

/// Convert a normalized crop into source pixels. An empty or non-finite crop cannot draw.
pub fn source_rect(size: ImageStore.Dimensions, uv: Rect) ?Rect {
    if (!std.math.isFinite(uv.x) or !std.math.isFinite(uv.y)) return null;
    if (!std.math.isFinite(uv.width) or !std.math.isFinite(uv.height)) return null;
    const width: f32 = @floatFromInt(size.width);
    const height: f32 = @floatFromInt(size.height);
    const left = std.math.clamp(uv.x, 0, 1);
    const top = std.math.clamp(uv.y, 0, 1);
    const right = std.math.clamp(uv.x + uv.width, 0, 1);
    const bottom = std.math.clamp(uv.y + uv.height, 0, 1);
    if (right <= left or bottom <= top) return null;
    return .{
        .x = left * width,
        .y = top * height,
        .width = (right - left) * width,
        .height = (bottom - top) * height,
    };
}

/// The glyphs that one backend call can draw.
pub const GLYPH_BATCH_MAX = 128;

/// One atlas area drawn one atlas pixel per physical pixel.
pub const Glyph = struct { area: font.Area, target: PixelRect };

/// Paints `frame` and its caret on `backend`, which has `fill(PixelRect, Rgba)`,
/// `clip(?PixelRect)`, `upload(*const font.Atlas, font.Area)` (the atlas area changed),
/// `image(font.Area, PixelRect, Rgba)` (an atlas area as coverage in the color), `flush()`
/// (draw every image sent so far) and an `Error` set. An image comes after the upload of every
/// atlas change before it. When the atlas starts empty in a frame (more glyphs than it holds),
/// `flush` comes before the upload of the empty atlas, so the images sent before it draw from
/// the pixels they were sent with. A backend with `glyphs([]const Glyph, Rgba)` gets the glyphs
/// of a text run in one call, at most GLYPH_BATCH_MAX at a time.
pub fn paint(
    frame: *const Frame,
    backend: anytype,
    resources: Resources,
    scale: Scale,
    caret_color: Rgba,
) Painter(@TypeOf(backend.*)).Error!void {
    var painter: Painter(@TypeOf(backend.*)) = .{
        .backend = backend,
        .resources = resources,
        .scale = scale,
    };
    try ymui.dispatch(frame, &painter);
    try painter.flush_gpu();
    if (@hasDecl(@TypeOf(backend.*), "fade_reset")) try backend.fade_reset();
    if (painter.depth != 0) try backend.clip(null);
    if (frame.extras.caret) |caret| try painter.paint_caret(caret, caret_color);
}

/// Paints only the binned command indices intersecting `region`, with `region` enforced as the
/// base clip for every scissor, fade layer, and caret draw.
pub fn paint_binned(
    frame: *const Frame,
    backend: anytype,
    resources: Resources,
    scale: Scale,
    caret_color: Rgba,
    region: PixelRect,
    indices: []const u32,
) Painter(@TypeOf(backend.*)).Error!void {
    var painter: Painter(@TypeOf(backend.*)) = .{
        .backend = backend,
        .resources = resources,
        .scale = scale,
        .base_clip = region,
    };
    var image_clips: RegionClips = .init(frame.metrics.size);
    for (indices) |cmd_index| {
        const command = &frame.commands[cmd_index];
        try dispatch_pixel_command(frame, command, &painter, &image_clips);
    }
    try painter.flush_gpu();
    if (@hasDecl(@TypeOf(backend.*), "fade_reset")) try backend.fade_reset();
    if (painter.depth != 0) try backend.clip(region);
    if (frame.extras.caret) |caret| try painter.paint_caret(caret, caret_color);
}

/// Fallback when command-region bin entries exceed capacity: scans `cmd_bounds` directly and
/// paints only commands intersecting `region`, returning the number of visited commands.
pub fn paint_region_filtered(
    frame: *const Frame,
    backend: anytype,
    resources: Resources,
    scale: Scale,
    caret_color: Rgba,
    region: PixelRect,
    cmd_bounds: []const PixelRect,
) Painter(@TypeOf(backend.*)).Error!u64 {
    var painter: Painter(@TypeOf(backend.*)) = .{
        .backend = backend,
        .resources = resources,
        .scale = scale,
        .base_clip = region,
    };
    var image_clips: RegionClips = .init(frame.metrics.size);
    var visits: u64 = 0;
    for (frame.commands, 0..) |*command, index| {
        if (cmd_bounds[index].intersect(region).is_empty()) continue;
        visits += 1;
        try dispatch_pixel_command(frame, command, &painter, &image_clips);
    }
    try painter.flush_gpu();
    if (@hasDecl(@TypeOf(backend.*), "fade_reset")) try backend.fade_reset();
    if (painter.depth != 0) try backend.clip(region);
    if (frame.extras.caret) |caret| try painter.paint_caret(caret, caret_color);
    return visits;
}

const RegionClips = struct {
    stack: [CLIP_DEPTH_MAX]Rect = undefined,
    depth: u32 = 0,
    viewport: Rect,

    fn init(size: Size) RegionClips {
        return .{ .viewport = .{ .width = size.width, .height = size.height } };
    }

    fn bounds(clips: *const RegionClips) Rect {
        return if (clips.depth == 0) clips.viewport else clips.stack[clips.depth - 1];
    }

    fn push(clips: *RegionClips, box: Rect) void {
        if (clips.depth == clips.stack.len) return;
        clips.stack[clips.depth] = ymui.renderer.intersection(clips.bounds(), box);
        clips.depth += 1;
    }

    fn pop(clips: *RegionClips) void {
        if (clips.depth > 0) clips.depth -= 1;
    }
};

fn dispatch_pixel_command(
    frame: *const Frame,
    command: *const Command,
    painter: anytype,
    image_clips: *RegionClips,
) @TypeOf(painter.*).Error!void {
    switch (command.kind) {
        .scissor_start => |axes| {
            image_clips.push(command.box);
            try painter.scissor_start(frame, command, axes);
        },
        .scissor_end => {
            image_clips.pop();
            try painter.scissor_end(frame, command, {});
        },
        .image => |image| {
            if (image.mask == .circle and frame.metrics.unit == .pixel) {
                const bands = ymui.renderer.CircleBands.init(command.box, frame.metrics.density);
                const viewport = image_clips.bounds();
                for (0..bands.count) |row| {
                    const box = ymui.renderer.intersection(viewport, bands.at(@intCast(row)));
                    if (box.width <= 0 or box.height <= 0) continue;
                    var cropped = image;
                    cropped.uv = ymui.renderer.crop_uv(image.uv, command.box, box);
                    var item = command.*;
                    item.box = box;
                    item.kind = .{ .image = cropped };
                    const clip_cmd: Command = .{ .box = box, .z = command.z, .kind = .{
                        .scissor_start = .{ .horizontal = true, .vertical = true },
                    } };
                    try painter.scissor_start(frame, &clip_cmd, clip_cmd.kind.scissor_start);
                    try painter.image(frame, &item, cropped);
                    try painter.scissor_end(frame, &clip_cmd, {});
                }
            } else {
                try painter.image(frame, command, image);
            }
        },
        .shape => |index| try painter.shape(frame, command, index),
        .rectangle => |payload| try painter.rectangle(frame, command, payload),
        .border => |payload| try painter.border(frame, command, payload),
        .text => |payload| try painter.text(frame, command, payload),
        .overlay_start => |payload| try painter.overlay_start(frame, command, payload),
        .overlay_end => try painter.overlay_end(frame, command, {}),
        .custom => |payload| try painter.custom(frame, command, payload),
    }
}
/// RADIUS_PIXELS_MAX.
pub fn corner_pixels(radius: f32, rect: PixelRect, density: f32) u16 {
    const wanted = @max(0, to_pixel(radius, density));
    // Equal atlas quadrants must also fit when a snapped extent has an odd device size.
    const fit = @min(
        wanted,
        @divFloor(rect.width, 2),
        @divFloor(rect.height, 2),
        font.RADIUS_PIXELS_MAX,
    );
    return @intCast(@max(0, fit));
}

/// One signed distance, so the translucent circle and its flared feet never blend twice.
/// x is relative to the center; y is relative to the circle top and the composer top.
fn hill_coverage(x: f32, y_top: f32, y_base: f32, scale: f32) f32 {
    const radius = 13 * scale;
    const k = 12 * scale;
    const cy = y_top - radius;
    const circle = @sqrt(x * x + cy * cy) - radius;
    const qx = @abs(x) - (radius + k);
    const qy = @abs(y_base + scale / 2) - scale / 2;
    const dx = @max(qx, 0);
    const dy = @max(qy, 0);
    const hairline = @min(@max(qx, qy), 0) + @sqrt(dx * dx + dy * dy);
    const h = @max(k - @abs(circle - hairline), 0) / k;
    const distance = @min(circle, hairline) - h * h * k / 4;
    return std.math.clamp(0.5 - distance, 0, 1);
}

/// The dispatch target of `paint`: one handler per command kind.
pub fn Painter(comptime Backend: type) type {
    return struct {
        const P = @This();

        /// Valid for one `paint` call.
        backend: *Backend,
        resources: Resources,
        scale: Scale,
        clips: [CLIP_DEPTH_MAX]PixelRect = undefined,
        base_clip: ?PixelRect = null,
        depth: u8 = 0,
        shape_tiles: u16 = 0,
        shape_work: u32 = 0,
        /// GPU shapes not yet drawn: each other backend call draws them first (`sink`).
        gpu_run: GpuRun = if (has_gpu_batch) .{} else {},

        pub const Error = Backend.Error || error{ ClipTooDeep, ClipUnbalanced };

        /// The caret goes over the whole frame, after the last clip ends.
        fn paint_caret(p: *P, caret: Caret, color: Rgba) Error!void {
            const scale = p.scale;
            const box = pixel_rect(caret.box, scale.density);
            const thickness: i32 = @max(1, to_pixel(CARET_PIXELS, scale.density));
            const rect: PixelRect = switch (caret.shape) {
                .bar => bar: {
                    // The input method uses the full slot. Center only the visible ink on it.
                    const fonts = p.resources.fonts;
                    const sized = fonts.sized_scaled(caret.role, scale.ui, scale.density);
                    const line: i32 = @intFromFloat(@ceil(sized.line));
                    const height: i32 = @min(box.height, line);
                    const logical = @as(f32, @floatFromInt(height)) / scale.density;
                    const top = caret.box.y + (caret.box.height - logical) / 2;
                    const y = to_pixel(top, scale.density);
                    break :bar .{ .x = box.x, .y = y, .width = 2, .height = height };
                },
                .block => box,
                .underline => .{
                    .x = box.x,
                    .y = box.y + box.height - thickness,
                    .width = box.width,
                    .height = thickness,
                },
            };
            if (p.base_clip) |base| {
                if (rect.intersect(base).is_empty()) return;
            }
            if (!rect.is_empty()) try (try p.sink()).fill(rect, color);
        }
        const has_gpu_shapes = @hasDecl(Backend, "gpu_active") and @hasDecl(Backend, "gpu_shape");
        /// A backend with `gpu_shape_batch` takes consecutive GPU shapes as one batch.
        const has_gpu_batch = has_gpu_shapes and @hasDecl(Backend, "gpu_shape_batch");
        const GpuRun = if (has_gpu_batch) gpu_shapes.BatchStream else void;

        fn gpu_active(p: *const P) bool {
            if (comptime !has_gpu_shapes) return false;
            const backend = p.backend;
            return backend.gpu_active();
        }

        fn emit_gpu_shape(p: *P, cmd: gpu_shapes.Cmd, bounds: PixelRect) Error!void {
            if (comptime !has_gpu_shapes) unreachable;
            const backend = p.backend;
            if (comptime !has_gpu_batch) return backend.gpu_shape(cmd, bounds);
            if (bounds.is_empty()) return;
            if (p.gpu_run.is_full()) try p.flush_gpu();
            const clip = if (p.depth > 0) p.clips[p.depth - 1] else p.base_clip;
            p.gpu_run.push(cmd, .{ .clip = clip, .bounds = bounds }) catch unreachable;
        }

        /// Draws the pending GPU shapes, one backend call per batch.
        fn flush_gpu(p: *P) Error!void {
            if (comptime !has_gpu_batch) return;
            const run = &p.gpu_run;
            if (run.len == 0) return;
            defer run.reset();
            const backend = p.backend;
            var cmds: [gpu_shapes.BATCH_INSTANCES_MAX]gpu_shapes.Cmd = undefined;
            var quads: [gpu_shapes.BATCH_INSTANCES_MAX]PixelRect = undefined;
            for (run.build_batches()) |batch| {
                const count = run.gather(batch, &cmds, &quads);
                try backend.gpu_shape_batch(cmds[0..count], quads[0..count]);
            }
        }

        /// The backend for a draw or state call, after the pending GPU shapes: the visible
        /// order stays the call order.
        fn sink(p: *P) Error!*Backend {
            try p.flush_gpu();
            return p.backend;
        }
        pub fn fill_linear(
            p: *P,
            box: Rect,
            radius: f32,
            c0: Rgba,
            c1: Rgba,
            from: ymui.metrics.Point,
            to: ymui.metrics.Point,
        ) Error!void {
            const d = p.scale.density;
            const rect = pixel_rect(box, d);
            if (rect.is_empty()) return;
            if (p.gpu_active()) {
                const fit = @min(box.width, box.height) / 2;
                const r_px = @min(radius, fit) * d;
                const cmd = gpu_shapes.rect_cmd(.from_pixels(rect), .{ r_px, r_px, r_px, r_px })
                    .with_linear_gradient(
                    c0,
                    c1,
                    .{ from.x * d, from.y * d },
                    .{ to.x * d, to.y * d },
                );
                return p.emit_gpu_shape(cmd, cmd.bounds());
            }
            return p.fill_shape(box, rect, .{
                .color = midpoint_rgba(c0, c1),
                .radius = radius,
            });
        }

        /// Radial gradient fill inside a rounded rectangle; falls back to the midpoint color
        /// when the GPU SDF pipeline is unavailable.
        pub fn fill_radial(
            p: *P,
            box: Rect,
            radius: f32,
            c0: Rgba,
            c1: Rgba,
            center: ymui.metrics.Point,
            grad_radius: f32,
        ) Error!void {
            const d = p.scale.density;
            const rect = pixel_rect(box, d);
            if (rect.is_empty()) return;
            if (p.gpu_active()) {
                const fit = @min(box.width, box.height) / 2;
                const r_px = @min(radius, fit) * d;
                const cmd = gpu_shapes.rect_cmd(.from_pixels(rect), .{ r_px, r_px, r_px, r_px })
                    .with_radial_gradient(
                    c0,
                    c1,
                    .{ center.x * d, center.y * d },
                    grad_radius * d,
                );
                return p.emit_gpu_shape(cmd, cmd.bounds());
            }
            return p.fill_shape(box, rect, .{
                .color = midpoint_rgba(c0, c1),
                .radius = radius,
            });
        }

        /// A fill, with round corners when the command has a radius: the selection and
        /// focus fills take the same path.
        pub fn rectangle(
            p: *P,
            frame: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            const d = p.scale.density;
            const box = command.box;
            const rect = pixel_rect(box, d);
            if (command.surface_distance == 0) return p.fill_shape(box, rect, payload);
            const offset = @intFromPtr(command) - @intFromPtr(frame.commands.ptr);
            const index = @divExact(offset, @sizeOf(Command));
            const stroke = frame.commands[index + command.surface_distance].kind.border;
            const w = stroke.width;
            const uniform = w.left == w.right and w.left == w.top and w.left == w.bottom;
            const b = band(w.left, d, is_hairline(frame, command));
            if (p.gpu_active() and !rect.is_empty() and uniform and b > 0 and stroke.color.a > 0) {
                const fit = @min(box.width, box.height) / 2;
                const r_px = @min(payload.radius, fit) * d;
                const radii: [4]f32 = if (payload.square_bottom)
                    .{ r_px, r_px, 0, 0 }
                else
                    .{ r_px, r_px, r_px, r_px };
                const dash_on: f32 = if (stroke.dash) |ds| ds.on * d else 0;
                const dash_off: f32 = if (stroke.dash) |ds| ds.off * d else 0;
                const cmd = gpu_shapes.rect_cmd(.from_pixels(rect), radii).with_fill(
                    payload.color,
                    @floatFromInt(b),
                    stroke.color,
                    .inside,
                    dash_on,
                    dash_off,
                );
                try p.emit_gpu_shape(cmd, cmd.bounds());
                const join = corner_pixels(@min(payload.join_radius, fit), rect, d);
                if (join != 0) {
                    try p.bottom_join(rect, join, payload.flush_left, stroke.color);
                }
                return;
            }
            var outer = payload;
            outer.color = stroke.color;
            try p.fill_shape(box, rect, outer);
            const inset = @as(f32, @floatFromInt(b)) / d;
            var inner = payload;
            inner.radius = @max(0, payload.radius - inset);
            inner.join_radius = 0;
            try p.fill_shape(.{
                .x = box.x + inset,
                .y = box.y + inset,
                .width = box.width - 2 * inset,
                .height = box.height - 2 * inset,
            }, .{
                .x = rect.x + b,
                .y = rect.y + b,
                .width = rect.width - 2 * b,
                .height = rect.height - 2 * b,
            }, inner);
        }

        fn fill_shape(
            p: *P,
            box: Rect,
            rect: PixelRect,
            payload: @FieldType(Command.Kind, "rectangle"),
        ) Error!void {
            if (rect.is_empty() or payload.color.a == 0) return;
            const fit = @min(box.width, box.height) / 2;
            const radius = corner_pixels(@min(payload.radius, fit), rect, p.scale.density);
            if (radius == 0) return (try p.sink()).fill(rect, payload.color);
            if (p.gpu_active()) {
                const r_px = @min(payload.radius, fit) * p.scale.density;
                const radii: [4]f32 = if (payload.square_bottom)
                    .{ r_px, r_px, 0, 0 }
                else
                    .{ r_px, r_px, r_px, r_px };
                const cmd = gpu_shapes.rect_cmd(.from_pixels(rect), radii)
                    .with_fill(payload.color, 0, .{}, .inside, 0, 0);
                try p.emit_gpu_shape(cmd, cmd.bounds());
                const join = corner_pixels(@min(payload.join_radius, fit), rect, p.scale.density);
                if (join != 0) try p.bottom_join(rect, join, payload.flush_left, payload.color);
                return;
            }
            const mask = p.resources.atlas.disc(radius);
            try p.upload();
            try p.corners(rect, mask.area, radius, payload.color, payload.square_bottom);
            const join = corner_pixels(@min(payload.join_radius, fit), rect, p.scale.density);
            if (join != 0) try p.bottom_join(rect, join, payload.flush_left, payload.color);
            const r: i32 = radius;
            const parts = [_]PixelRect{
                .{ .x = rect.x + r, .y = rect.y, .width = rect.width - 2 * r, .height = r },
                .{
                    .x = rect.x,
                    .y = rect.y + r,
                    .width = rect.width,
                    .height = rect.height - 2 * r,
                },
                .{
                    .x = rect.x + r,
                    .y = rect.y + rect.height - r,
                    .width = rect.width - 2 * r,
                    .height = r,
                },
            };
            for (parts) |part| {
                if (!part.is_empty()) try (try p.sink()).fill(part, payload.color);
            }
        }
        /// Paint only the outside of each circle. A joined corner must not erase its neighbour.
        fn bottom_join(p: *P, box: PixelRect, r: u16, flush_left: f32, color: Rgba) Error!void {
            const mask = p.resources.atlas.outside_disc(r).area;
            try p.upload();
            const bottom = box.y + box.height;
            var area: Area = .{
                .x = mask.x,
                .y = mask.y + r,
                .width = r,
                .height = r,
                .page = mask.page,
            };
            var dest: PixelRect = .{
                .x = box.x + box.width,
                .y = bottom - r,
                .width = r,
                .height = r,
            };
            try (try p.sink()).image(area, dest, color);
            if (flush_left > 0) {
                const width = corner_pixels(flush_left, box, p.scale.density);
                try (try p.sink()).fill(
                    .{ .x = box.x, .y = bottom, .width = width, .height = width },
                    color,
                );
            } else {
                area.x += r;
                dest.x = box.x - r;
                try (try p.sink()).image(area, dest, color);
            }
        }

        /// A border without a paired fill. One width on every side with a radius follows the
        /// box's corners: ring quarters there, and fills between them. Sides of more than one
        /// width keep square corners: the horizontal strips own the corners even on a box
        /// narrower than its borders, so no pixel blends twice.
        pub fn border(
            p: *P,
            frame: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            if (command.surface_distance != 0 or payload.color.a == 0) return;
            const box = pixel_rect(command.box, p.scale.density);
            if (box.is_empty()) return;
            const w = payload.width;
            const d = p.scale.density;
            const physical = is_hairline(frame, command);
            const top = @min(box.height, band(w.top, d, physical));
            const bottom = @min(box.height - top, band(w.bottom, d, physical));
            const left = @min(box.width, band(w.left, d, physical));
            const right = @min(box.width - left, band(w.right, d, physical));
            const uniform = top > 0 and top == bottom and top == left and top == right;
            if (p.gpu_active() and uniform and (payload.dash != null or payload.radius > 0)) {
                const fit = @min(command.box.width, command.box.height) / 2;
                const r_px = @min(payload.radius, fit) * d;
                const dash_on: f32 = if (payload.dash) |ds| ds.on * d else 0;
                const dash_off: f32 = if (payload.dash) |ds| ds.off * d else 0;
                const cmd = gpu_shapes.rect_cmd(.from_pixels(box), .{ r_px, r_px, r_px, r_px })
                    .with_fill(.{}, @floatFromInt(top), payload.color, .inside, dash_on, dash_off);
                return p.emit_gpu_shape(cmd, cmd.bounds());
            }
            if (payload.dash) |dash| {
                const line = @as(f32, @floatFromInt(top)) / d;
                return p.dashed_border(command.box, payload.radius, line, dash, payload.color);
            }
            const radius = corner_pixels(payload.radius, box, d);
            if (radius > 0 and uniform) {
                const line: u16 = @intCast(@min(top, radius));
                const mask = p.resources.atlas.ring(radius, line);
                try p.upload();
                try p.corners(box, mask.area, radius, payload.color, false);
                const r: i32 = radius;
                const sides = [_]PixelRect{
                    .{ .x = box.x + r, .y = box.y, .width = box.width - 2 * r, .height = top },
                    .{
                        .x = box.x + r,
                        .y = box.y + box.height - top,
                        .width = box.width - 2 * r,
                        .height = top,
                    },
                    .{ .x = box.x, .y = box.y + r, .width = left, .height = box.height - 2 * r },
                    .{
                        .x = box.x + box.width - left,
                        .y = box.y + r,
                        .width = left,
                        .height = box.height - 2 * r,
                    },
                };
                for (sides) |side| {
                    if (!side.is_empty()) try (try p.sink()).fill(side, payload.color);
                }
                return;
            }
            const middle = box.height - top - bottom;
            const strips = [_]PixelRect{
                .{ .x = box.x, .y = box.y, .width = box.width, .height = top },
                .{
                    .x = box.x,
                    .y = box.y + box.height - bottom,
                    .width = box.width,
                    .height = bottom,
                },
                .{ .x = box.x, .y = box.y + top, .width = left, .height = middle },
                .{
                    .x = box.x + box.width - right,
                    .y = box.y + top,
                    .width = right,
                    .height = middle,
                },
            };
            for (strips) |strip| {
                if (!strip.is_empty()) try (try p.sink()).fill(strip, payload.color);
            }
        }

        /// A dashed border is a closed stroke along the rounded outline, `line` wide and
        /// inside `box`, with the shape rasterizer: its dashes follow the corners.
        fn dashed_border(
            p: *P,
            box: Rect,
            radius: f32,
            line: f32,
            dash: ymui.command.Dash,
            color: Rgba,
        ) Error!void {
            const density = p.scale.density;
            const width = box.width - line;
            const height = box.height - line;
            if (!(line > 0) or !(width > 0) or !(height > 0)) return;
            var visible = shape_pixels(box, density);
            const size = p.scale.logical;
            const window: Rect = .{ .width = size.width, .height = size.height };
            visible = visible.intersect(pixel_rect(window, density));
            if (p.depth > 0) visible = visible.intersect(p.clips[p.depth - 1]);
            if (visible.is_empty()) return;
            const half = line / 2;
            const r = std.math.clamp(radius - half, 0, @min(width, height) / 2);
            const centers = [4]ymui.metrics.Point{
                .{ .x = half + width - r, .y = half + r },
                .{ .x = half + width - r, .y = half + height - r },
                .{ .x = half + r, .y = half + height - r },
                .{ .x = half + r, .y = half + r },
            };
            const quarter: f32 = std.math.tau / 4.0;
            var points: [4 * (DASH_CORNER_STEPS + 1)]ymui.metrics.Point = undefined;
            for (centers, 0..) |center, corner| {
                for (0..DASH_CORNER_STEPS + 1) |step| {
                    const part = @as(f32, @floatFromInt(step)) / DASH_CORNER_STEPS;
                    const angle = (@as(f32, @floatFromInt(corner)) + part - 1) * quarter;
                    points[corner * (DASH_CORNER_STEPS + 1) + step] = .{
                        .x = center.x + r * @cos(angle),
                        .y = center.y + r * @sin(angle),
                    };
                }
            }
            const path: ymui.command.Shape = .{
                .kind = .rect,
                .points = .empty,
                .paint = .{ .stroke = .border, .width = line, .closed = true, .dash = dash },
                .fill = .{},
                .stroke = color,
            };
            const origin: ymui.metrics.Point = .{ .x = box.x * density, .y = box.y * density };
            try p.shape_pass(visible, origin, path, &points, .stroke);
        }

        /// The four quarters of a 2 × radius mask at the four corners of `box`.
        fn corners(
            p: *P,
            box: PixelRect,
            mask: Area,
            radius: u16,
            color: Rgba,
            square_bottom: bool,
        ) Error!void {
            assert(mask.width == 2 * radius and mask.height == 2 * radius);
            const r: i32 = radius;
            const right = box.x + box.width - r;
            const bottom = box.y + box.height - r;
            const quarters = [_]struct { Area, PixelRect }{
                .{
                    .{
                        .x = mask.x,
                        .y = mask.y,
                        .width = radius,
                        .height = radius,
                        .page = mask.page,
                    },
                    .{ .x = box.x, .y = box.y, .width = r, .height = r },
                },
                .{
                    .{
                        .x = mask.x + radius,
                        .y = mask.y,
                        .width = radius,
                        .height = radius,
                        .page = mask.page,
                    },
                    .{ .x = right, .y = box.y, .width = r, .height = r },
                },
                .{
                    .{
                        .x = mask.x,
                        .y = mask.y + radius,
                        .width = radius,
                        .height = radius,
                        .page = mask.page,
                    },
                    .{ .x = box.x, .y = bottom, .width = r, .height = r },
                },
                .{
                    .{
                        .x = mask.x + radius,
                        .y = mask.y + radius,
                        .width = radius,
                        .height = radius,
                        .page = mask.page,
                    },
                    .{ .x = right, .y = bottom, .width = r, .height = r },
                },
            };
            for (quarters, 0..) |quarter, index| {
                const source, const target = quarter;
                if (square_bottom and index >= 2) {
                    try (try p.sink()).fill(target, color);
                } else {
                    try (try p.sink()).image(source, target, color);
                }
            }
        }

        /// Upload before the next image. If existing slots changed, draw pending images
        /// first while their old coverage is still on the texture.
        fn upload(p: *P) Error!void {
            const atlas = p.resources.atlas;
            const color_area = atlas.color_dirty;
            if (atlas.next_dirty() == null and color_area == null) return;
            if (atlas.coverage_generation != atlas.uploaded_generation) try (try p.sink()).flush();
            // Each coverage page sends only the box written since its last upload.
            for (0..font.ATLAS_PAGES_MAX) |_| {
                const area = atlas.next_dirty() orelse break;
                try (try p.sink()).upload(atlas, area);
                atlas.clear_dirty(area);
            }
            if (color_area) |area| {
                try (try p.sink()).upload(atlas, area);
                atlas.color_dirty = null;
            }
            atlas.uploaded_generation = atlas.coverage_generation;
        }

        /// The text starts at the box's left edge and its line sits in the middle of the box.
        /// Weight comes from the measured role face. Never widen ink by repeating a glyph.
        pub fn text(
            p: *P,
            frame: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            const data = frame.user_data(command);
            const role: TextRole = if (data) |item| item.role else .ui;
            const fonts = p.resources.fonts;
            const bytes = frame.bytes(payload.text);
            if (bytes.len == 0 or payload.color.a == 0) return;
            if (data) |item| if (item.icon != .none) {
                const scale = p.scale.ui * p.scale.density;
                const em = item.icon_em();
                const pixels = std.math.clamp(@round(em * scale), font.PIXELS_MIN, font.PIXELS_MAX);
                const px: u16 = @intFromFloat(pixels);
                if (item.file_icon) |file_icon| {
                    const layers = @import("file_layers.zig");
                    const span = layers.LAYERS.get(file_icon);
                    for (span.first..@as(usize, span.first) + span.count) |k| {
                        const rgba = layers.COLORS[k];
                        const cp = layers.FIRST + @as(u21, @intCast(k));
                        try p.icon_layer(command.box, .files, cp, px, .{}, 0, .{
                            .r = @truncate(rgba >> 24),
                            .g = @truncate(rgba >> 16),
                            .b = @truncate(rgba >> 8),
                            .a = @truncate(rgba),
                        });
                    }
                } else {
                    const bias = if (item.icon_size == .small) bias: {
                        const small = fonts.sized(.small, scale);
                        break :bias @max(0, small.cap - small.x_height) / 4;
                    } else 0;
                    var alignment: IconAlignment = .{ .bias = bias };
                    if (payload.ink_slot) |ink| {
                        const kind = ink.kind orelse ymui.metrics.LabelType{ .role = role };
                        const sized = fonts.label_font(kind, p.scale.ui, p.scale.density);
                        const slot: Rect = .{
                            .y = command.box.y + ink.offset_y,
                            .height = ink.height,
                        };
                        const pixel_y = label_baseline(slot, p.scale.density, sized);
                        const base: f32 = @floatFromInt(pixel_y);
                        alignment.middle = switch (ink.center) {
                            .middle => (slot.y + slot.height / 2) * p.scale.density,
                            // The reference's middle between the capital and lowercase bands.
                            .bands => base - (sized.cap + sized.x_height) / 4,
                            // The middle of "H": src/gui/app_sidebar.odin:599-612.
                            .capital => base - sized.cap / 2,
                        };
                    }
                    const cp = @import("icon.zig").codepoint(item.icon);
                    const turn = turn_of(item.rotation);
                    try p.icon_layer(command.box, .lucide, cp, px, alignment, turn, payload.color);
                }
                return;
            };
            const sized = fonts.label_font(.{
                .role = role,
                .style = if (data) |item| item.type_style else .normal,
            }, p.scale.ui, p.scale.density);
            const centered = if (payload.ink_slot) |ink| ink.center == .middle else false;
            const baseline = if (payload.ink_slot) |ink| baseline: {
                const y = command.box.y + ink.offset_y;
                const slot: Rect = .{ .y = y, .height = ink.height };
                break :baseline if (centered)
                    middle_baseline(slot, p.scale.density, sized)
                else
                    input_baseline(y, ink.height, p.scale.density, sized);
            } else label_baseline(command.box, p.scale.density, sized);
            // Glyphs past the clip's right edge do not show: the run stops there.
            const clip_right: i32 = if (p.depth > 0)
                p.clips[p.depth - 1].x + p.clips[p.depth - 1].width
            else
                std.math.maxInt(i32);
            const x = command.box.x * p.scale.density;
            var left = std.math.clamp(x, -COORDINATE_MAX, COORDINATE_MAX);
            if (centered) left += p.ink_shift(sized, bytes, left, command.box);
            if (p.resources.placed_runs) |cache| {
                if (cache.get_or_shape(fonts, sized, bytes)) |lookup| {
                    try p.paint_placed_slice(
                        fonts,
                        sized,
                        left,
                        clip_right,
                        baseline,
                        payload.color,
                        lookup.placed,
                    );
                } else {
                    try p.paint_run(fonts, sized, bytes, left, clip_right, baseline, payload.color);
                }
            } else {
                try p.paint_run(fonts, sized, bytes, left, clip_right, baseline, payload.color);
            }
            if (data) |item| {
                const box = pixel_rect(command.box, p.scale.density);
                if (item.mods.strike and !box.is_empty()) try (try p.sink()).fill(.{
                    .x = box.x,
                    .y = box.y + @divFloor(box.height, 2),
                    .width = box.width,
                    .height = @max(1, to_pixel(1, p.scale.density)),
                }, payload.color);
            }
        }

        fn draw_glyphs(p: *P, glyphs: []const Glyph, color: Rgba) Error!void {
            assert(glyphs.len <= GLYPH_BATCH_MAX);
            if (@hasDecl(Backend, "glyphs")) return (try p.sink()).glyphs(glyphs, color);
            for (glyphs) |item| try (try p.sink()).image(item.area, item.target, color);
        }

        /// The whole pixels that bring the ink of `bytes`, drawn from `left`, to the middle of
        /// `box`: whole, so that the glyphs keep their subpixel phases.
        fn ink_shift(p: *P, sized: font.Sized, bytes: []const u8, left: f32, box: Rect) f32 {
            const fonts = p.resources.fonts;
            const atlas = p.resources.atlas;
            var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = bytes };
            var first: f32 = std.math.inf(f32);
            var last: f32 = -std.math.inf(f32);
            while (run.next()) |placed| {
                const pen = font.GlyphPen.at(left + placed.x);
                const glyph_image = atlas.glyph_at(fonts, placed.glyph, sized.pixels, pen);
                const entry = glyph_image.entry;
                const start, const end = atlas.ink_span(entry.area) orelse continue;
                const x: f32 = @floatFromInt(glyph_image.x + entry.offset_x);
                first = @min(first, x + start);
                last = @max(last, x + end);
            }
            if (first > last) return 0;
            const middle = (box.x + box.width / 2) * p.scale.density;
            return @round(middle - (first + last) / 2);
        }

        fn paint_placed_slice(
            p: *P,
            fonts: *const font.Fonts,
            sized: font.Sized,
            left: f32,
            clip_right: i32,
            baseline: i32,
            color: Rgba,
            placed_slice: []const font.Placed,
        ) Error!void {
            var visible: usize = 0;
            while (visible < placed_slice.len) : (visible += 1) {
                if (font.GlyphPen.at(left + placed_slice[visible].x).x > clip_right) break;
            }
            var offset: usize = 0;
            while (offset < visible) {
                const end = @min(offset + GLYPH_BATCH_MAX, visible);
                try p.paint_batch(
                    fonts,
                    sized,
                    left,
                    baseline,
                    color,
                    placed_slice[offset..end],
                );
                offset = end;
            }
        }

        fn paint_run(
            p: *P,
            fonts: *const font.Fonts,
            sized: font.Sized,
            bytes: []const u8,
            left: f32,
            clip_right: i32,
            baseline: i32,
            color: Rgba,
        ) Error!void {
            var run: font.Run = .{ .fonts = fonts, .sized = sized, .bytes = bytes };
            var chunk: [GLYPH_BATCH_MAX]font.Placed = undefined;
            var count: usize = 0;
            while (run.next()) |placed| {
                if (font.GlyphPen.at(left + placed.x).x > clip_right) break;
                chunk[count] = placed;
                count += 1;
                if (count == GLYPH_BATCH_MAX) {
                    try p.paint_batch(fonts, sized, left, baseline, color, chunk[0..count]);
                    count = 0;
                }
            }
            if (count > 0) {
                try p.paint_batch(fonts, sized, left, baseline, color, chunk[0..count]);
            }
        }

        fn paint_batch(
            p: *P,
            fonts: *const font.Fonts,
            sized: font.Sized,
            left: f32,
            baseline: i32,
            color: Rgba,
            batch: []const font.Placed,
        ) Error!void {
            assert(batch.len <= GLYPH_BATCH_MAX);
            if (p.resources.notdef_drawn) |count| {
                for (batch) |placed| {
                    if (placed.glyph == .tofu) count.* +|= 1;
                }
            }
            const atlas = p.resources.atlas;
            var queued: [GLYPH_BATCH_MAX]Glyph = undefined;
            var queued_len: usize = 0;
            const gen_before = atlas.coverage_generation;
            var reset = false;
            for (batch) |placed| {
                const pen = font.GlyphPen.at(left + placed.x);
                const glyph_image = atlas.glyph_at(fonts, placed.glyph, sized.pixels, pen);
                if (atlas.coverage_generation != gen_before) {
                    reset = true;
                    break;
                }
                const entry = glyph_image.entry;
                if (entry.area.is_empty()) continue;
                queued[queued_len] = .{
                    .area = entry.area,
                    .target = .{
                        .x = glyph_image.x + entry.offset_x,
                        .y = baseline + entry.offset_y,
                        .width = entry.area.width,
                        .height = entry.area.height,
                    },
                };
                queued_len += 1;
            }
            if (!reset) {
                if (queued_len == 0) return;
                try p.upload();
                return p.draw_glyphs(queued[0..queued_len], color);
            }
            // The atlas reset mid-batch, clearing earlier batch slots before they uploaded.
            // Re-resolve the whole batch in the freshly cleared atlas, then flush and upload once.
            const gen_after = atlas.coverage_generation;
            queued_len = 0;
            var second_reset = false;
            for (batch) |placed| {
                const pen = font.GlyphPen.at(left + placed.x);
                const glyph_image = atlas.glyph_at(fonts, placed.glyph, sized.pixels, pen);
                if (atlas.coverage_generation != gen_after) {
                    second_reset = true;
                    break;
                }
                const entry = glyph_image.entry;
                if (entry.area.is_empty()) continue;
                queued[queued_len] = .{
                    .area = entry.area,
                    .target = .{
                        .x = glyph_image.x + entry.offset_x,
                        .y = baseline + entry.offset_y,
                        .width = entry.area.width,
                        .height = entry.area.height,
                    },
                };
                queued_len += 1;
            }
            if (!second_reset) {
                if (queued_len == 0) return;
                try p.upload();
                return p.draw_glyphs(queued[0..queued_len], color);
            }
            for (batch) |placed| {
                const pen = font.GlyphPen.at(left + placed.x);
                const glyph_image = atlas.glyph_at(fonts, placed.glyph, sized.pixels, pen);
                const entry = glyph_image.entry;
                if (entry.area.is_empty()) continue;
                try p.upload();
                try (try p.sink()).image(entry.area, .{
                    .x = glyph_image.x + entry.offset_x,
                    .y = baseline + entry.offset_y,
                    .width = entry.area.width,
                    .height = entry.area.height,
                }, color);
            }
        }

        const IconAlignment = struct { bias: f32 = 0, middle: ?f32 = null };

        fn icon_layer(
            p: *P,
            slot: Rect,
            face: font.IconFace,
            codepoint: u21,
            px: u16,
            alignment: IconAlignment,
            /// Of font.TURN_STEPS, clockwise; only a thin icon turns.
            turn: u5,
            color: Rgba,
        ) Error!void {
            if (turn != 0) assert(face == .lucide);
            const density = p.scale.density;
            const em: f32 = @floatFromInt(px);
            const x = (slot.x + slot.width / 2) * density - em / 2;
            const pen = font.GlyphPen.at(std.math.clamp(x, -COORDINATE_MAX, COORDINATE_MAX));
            const fonts = p.resources.fonts;
            const atlas = p.resources.atlas;
            // A turned bitmap has no subpixel phases: it starts at the nearest pixel.
            const entry = if (turn == 0)
                atlas.icon_at(fonts, face, codepoint, px, pen.phase)
            else
                atlas.icon_turned(fonts, codepoint, px, turn);
            const pen_x = if (turn == 0) pen.x else pen.nearest;
            if (entry.area.is_empty()) return;
            const middle = (slot.y + slot.height / 2) * density;
            const y = switch (face) {
                .lucide => if (alignment.middle) |target|
                    @round(target + entry.ink_center)
                else
                    @floor(middle + entry.ink_center + alignment.bias + 0.01),
                .files => @round(middle - em / 2),
            };
            const origin: i32 = @intFromFloat(std.math.clamp(y, -COORDINATE_MAX, COORDINATE_MAX));
            try p.upload();
            try (try p.sink()).image(entry.area, .{
                .x = pen_x + entry.offset_x,
                .y = origin + entry.offset_y,
                .width = entry.area.width,
                .height = entry.area.height,
            }, color);
        }

        pub fn shape(
            p: *P,
            frame: *const Frame,
            item: *const Command,
            index: ymui.command.ShapeIndex,
        ) Error!void {
            const density = p.scale.density;
            const origin: ymui.metrics.Point = .{
                .x = item.box.x * density,
                .y = item.box.y * density,
            };
            var visible = shape_pixels(item.box, density);
            const size = p.scale.logical;
            const window: Rect = .{ .width = size.width, .height = size.height };
            visible = visible.intersect(pixel_rect(window, density));
            if (p.depth > 0) visible = visible.intersect(p.clips[p.depth - 1]);
            if (visible.is_empty()) return;
            const path = frame.shape(index);
            const points = frame.points(path.points);
            if (p.gpu_active()) {
                if (try_gpu_shape(origin, path, points, density)) |cmd| {
                    return p.emit_gpu_shape(cmd, cmd.bounds());
                }
            }
            if (path.fill.a > 0) try p.shape_pass(visible, origin, path, points, .fill);
            if (path.stroke.a > 0 and path.paint.width > 0)
                try p.shape_pass(visible, origin, path, points, .stroke);
        }

        fn shape_pass(
            p: *P,
            visible: PixelRect,
            origin: ymui.metrics.Point,
            path: ymui.command.Shape,
            points: []const ymui.metrics.Point,
            pass: raster.Pass,
        ) Error!void {
            const right = visible.x + visible.width;
            const bottom = visible.y + visible.height;
            const color = if (pass == .fill) path.fill else path.stroke;
            var x = visible.x;
            var y = visible.y;
            for (0..SHAPE_TILES_MAX) |_| {
                if (p.shape_tiles == SHAPE_TILES_MAX or y >= bottom) return;
                p.shape_tiles += 1;
                const tile: raster.Tile = .{
                    .origin = .{
                        .x = @as(f32, @floatFromInt(x)) - origin.x,
                        .y = @as(f32, @floatFromInt(y)) - origin.y,
                    },
                    .width = @intCast(@min(right - x, raster.SIDE_MAX)),
                    .height = @intCast(@min(bottom - y, raster.SIDE_MAX)),
                    .density = p.scale.density,
                };
                if (p.shape_tile(points, path.paint, pass, tile)) |area| {
                    try p.upload();
                    try (try p.sink()).image(area, .{
                        .x = x,
                        .y = y,
                        .width = tile.width,
                        .height = tile.height,
                    }, color);
                }
                x += tile.width;
                if (x == right) {
                    x = visible.x;
                    y += tile.height;
                }
            }
        }

        noinline fn shape_tile(
            p: *P,
            points: []const ymui.metrics.Point,
            ink: ymui.command.ShapePaint,
            pass: raster.Pass,
            tile: raster.Tile,
        ) ?Area {
            const atlas = p.resources.atlas;
            const key = raster.key(points, ink, pass, tile);
            if (atlas.lookup(.{ .canvas_tile = key })) |entry| return entry.area;
            const cost = @as(usize, tile.height) * raster.SAMPLES * (points.len + tile.width);
            if (cost > SHAPE_WORK_MAX - p.shape_work) return null;
            p.shape_work += @intCast(cost);
            var mask: raster.Mask = undefined;
            var scan: ymui.renderer.ShapeRow = .{};
            const alpha = raster.coverage(&mask, &scan, points, ink, pass, tile);
            return atlas.store_canvas_tile(key, tile.width, tile.height, alpha);
        }

        pub fn image(
            p: *P,
            frame: *const Frame,
            command: *const Command,
            payload: ymui.command.Image,
        ) Error!void {
            const rect = pixel_rect(command.box, p.scale.density);
            const visible = if (p.depth == 0) rect else rect.intersect(p.clips[p.depth - 1]);
            if (@hasDecl(Backend, "draw_source")) {
                if (!visible.is_empty()) if (p.resources.images) |images| {
                    if (payload.source) |source| {
                        if (p.gpu_active() and payload.mask == .circle and
                            @hasDecl(Backend, "draw_source_rounded"))
                        {
                            if (try (try p.sink()).draw_source_rounded(
                                images,
                                source,
                                payload.uv,
                                rect,
                                gpu_shapes.PILL_RADIUS,
                            )) return;
                        }
                        const backend = try p.sink();
                        if (try backend.draw_source(images, source, payload.uv, rect)) return;
                    }
                };
            }
            if (ymui.renderer.image_fallback(command, payload, .pixel)) |fallback| {
                const axes = fallback.clip.kind.scissor_start;
                try p.scissor_start(frame, &fallback.clip, axes);
                try p.text(frame, &fallback.caption, fallback.caption.kind.text);
                try p.scissor_end(frame, &fallback.clip, {});
            } else if (!visible.is_empty() and payload.color.a != 0) {
                try (try p.sink()).fill(rect, payload.color);
            }
        }

        fn composer_hill(p: *P, box: Rect, hill: ymui.command.ComposerHill) Error!void {
            if (box.height <= 0) return;
            assert(hill.scale > 0);
            const density = p.scale.density;
            const center = box.x + box.width / 2;
            const reach = 37 * hill.scale; // Radius plus two smoothing lengths.
            const headroom = 12 * hill.scale;
            var clip = pixel_rect(.{
                .x = center - reach,
                .y = box.y - headroom,
                .width = 2 * reach,
                .height = box.height + headroom,
            }, density);
            clip = clip.intersect(pixel_rect(.{
                .width = p.scale.logical.width,
                .height = p.scale.logical.height,
            }, density));
            if (p.depth > 0) clip = clip.intersect(p.clips[p.depth - 1]);
            if (clip.is_empty()) return;

            // Emit disjoint runs of equal coverage through the normal fill and replay paths.
            const alpha: f32 = @floatFromInt(hill.color.a);
            const right = clip.x + clip.width;
            var y = clip.y;
            while (y < clip.y + clip.height) : (y += 1) {
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const y_top = py - box.y * density;
                const y_base = py - (box.y + box.height) * density;
                var first = clip.x;
                var ink: u8 = 0;
                var x = first;
                while (x <= right) : (x += 1) {
                    const px = @as(f32, @floatFromInt(x)) + 0.5 - center * density;
                    const next: u8 = if (x == right) 0 else @intFromFloat(@round(alpha *
                        hill_coverage(px, y_top, y_base, hill.scale * density)));
                    if (next == ink) continue;
                    if (ink != 0) {
                        var color = hill.color;
                        color.a = ink;
                        try (try p.sink()).fill(.{
                            .x = first,
                            .y = y,
                            .width = x - first,
                            .height = 1,
                        }, color);
                    }
                    ink = next;
                    first = x;
                }
            }
        }

        pub fn frame_scissor(p: *P) Error!void {
            if (!@hasDecl(Backend, "frame_scissor")) return;
            try p.flush_gpu();
            p.backend.frame_scissor();
        }

        /// A clip is the box inside the clip around it.
        pub fn scissor_start(
            p: *P,
            _: *const Frame,
            command: *const Command,
            _: anytype,
        ) Error!void {
            if (p.depth >= CLIP_DEPTH_MAX) return error.ClipTooDeep;
            var rect = pixel_rect(command.box, p.scale.density);
            if (p.depth > 0) {
                rect = rect.intersect(p.clips[p.depth - 1]);
            } else if (p.base_clip) |base| {
                rect = rect.intersect(base);
            }
            p.clips[p.depth] = rect;
            p.depth += 1;
            try (try p.sink()).clip(rect);
        }

        pub fn scissor_end(p: *P, _: *const Frame, _: *const Command, _: anytype) Error!void {
            if (p.depth == 0) return error.ClipUnbalanced;
            p.depth -= 1;
            const next = if (p.depth > 0) p.clips[p.depth - 1] else p.base_clip;
            try (try p.sink()).clip(next);
        }

        /// Group opacity layer: draws commands inside onto a lazily allocated premultiplied
        /// target texture and composites once with `payload.color.a` at `overlay_end`.
        pub fn overlay_start(
            p: *P,
            _: *const Frame,
            command: *const Command,
            payload: anytype,
        ) Error!void {
            if (!@hasDecl(Backend, "fade_start")) return;
            const window = pixel_rect(
                .{ .width = p.scale.logical.width, .height = p.scale.logical.height },
                p.scale.density,
            );
            var region = pixel_rect(command.box, p.scale.density);
            region = if (region.is_empty()) window else region.intersect(window);
            if (p.depth > 0) {
                region = region.intersect(p.clips[p.depth - 1]);
            } else if (p.base_clip) |base| {
                region = region.intersect(base);
            }
            try (try p.sink()).fade_start(region, payload.color.a);
        }

        pub fn overlay_end(p: *P, _: *const Frame, _: *const Command, _: anytype) Error!void {
            if (!@hasDecl(Backend, "fade_end")) return;
            try (try p.sink()).fade_end();
        }
        pub fn custom(
            p: *P,
            frame: *const Frame,
            item: *const Command,
            effect: @FieldType(Command.Kind, "custom"),
        ) Error!void {
            var storage: ymui.command.PaintBands = undefined;
            const bands = switch (effect) {
                .color => return, // Levi can emit a custom color with no drawing operation.
                .composer_hill => |hill| return p.composer_hill(item.box, hill),
                .shimmer => |shine| shine.bands(item.box, &storage),
                .popup_shadow => |shadow| blk: {
                    if (p.gpu_active()) {
                        const density = p.scale.density;
                        const box = pixel_rect(item.box, density);
                        if (!box.is_empty() and shadow.color.a > 0) {
                            const half_min = @as(f32, @floatFromInt(@min(box.width, box.height))) *
                                0.5;
                            const r_px = std.math.clamp(shadow.radius * density, 0, half_min);
                            const cmd = gpu_shapes.rect_cmd(
                                .from_pixels(box),
                                .{ r_px, r_px, r_px, r_px },
                            ).with_shadow(
                                shadow.color,
                                shadow.blur * density,
                                .{ 0, shadow.offset_y * density },
                                0,
                                false,
                            );
                            try p.emit_gpu_shape(cmd, cmd.bounds());
                        }
                        return;
                    }
                    if (item.z == ymui.layer.Layer.toast.z()) {
                        if (@hasDecl(Backend, "shadow")) {
                            const density = p.scale.density;
                            const box = pixel_rect(item.box, density);
                            if (toast_shadow.Shape.from(box, shadow, density)) |geometry| {
                                const backend = try p.sink();
                                try backend.shadow(geometry, geometry.bounds(), shadow.color);
                            }
                        }
                        return;
                    }
                    break :blk popup_shadow.bands(item.box, shadow, &storage);
                },
            };
            for (bands) |part| switch (part) {
                .fill => |fill| {
                    var rect = item.*;
                    rect.box = fill.box;
                    rect.kind = .{ .rectangle = fill.ink };
                    try p.rectangle(frame, &rect, fill.ink);
                },
                .label => |label| {
                    const axes: @FieldType(Command.Kind, "scissor_start") = .{
                        .horizontal = true,
                        .vertical = true,
                    };
                    var clip: Command = .{ .box = label.clip, .kind = .{ .scissor_start = axes } };
                    try p.scissor_start(frame, &clip, axes);
                    const text_command: Command = .{
                        .box = label.box,
                        .data = item.data,
                        .kind = .{ .text = label.ink },
                    };
                    try p.text(frame, &text_command, label.ink);
                    clip.kind = .scissor_end;
                    try p.scissor_end(frame, &clip, {});
                },
            };
        }
    };
}

pub fn shape_pixels(box: Rect, density: f32) PixelRect {
    const left = to_pixel(@floor(box.x * density), 1);
    const top = to_pixel(@floor(box.y * density), 1);
    const right = to_pixel(@ceil((box.x + box.width) * density), 1);
    const bottom = to_pixel(@ceil((box.y + box.height) * density), 1);
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

pub fn is_hairline(frame: *const Frame, command: *const Command) bool {
    const data = frame.user_data(command) orelse return false;
    return data.border == .hairline;
}

/// A hairline occupies one device pixel at every density. Other widths are logical.
pub fn band(width: u16, density: f32, physical: bool) i32 {
    if (width == 0) return 0;
    if (physical) return 1;
    return @max(1, to_pixel(@floatFromInt(width), density));
}
fn midpoint_rgba(a: Rgba, b: Rgba) Rgba {
    return .{
        .r = @intCast((@as(u16, a.r) + b.r) / 2),
        .g = @intCast((@as(u16, a.g) + b.g) / 2),
        .b = @intCast((@as(u16, a.b) + b.b) / 2),
        .a = @intCast((@as(u16, a.a) + b.a) / 2),
    };
}

fn point_px(origin: ymui.metrics.Point, pt: ymui.metrics.Point, density: f32) [2]f32 {
    return .{ origin.x + pt.x * density, origin.y + pt.y * density };
}

fn wrap_pi(angle: f32) f32 {
    var a = angle;
    while (a > std.math.pi) a -= std.math.tau;
    while (a < -std.math.pi) a += std.math.tau;
    return a;
}

const CircleFit = struct { center: [2]f32, radius: f32 };

fn fit_closed_circle(
    origin: ymui.metrics.Point,
    points: []const ymui.metrics.Point,
    density: f32,
) ?CircleFit {
    if (points.len < 8) return null;
    var sx: f32 = 0;
    var sy: f32 = 0;
    for (points) |pt| {
        const p = point_px(origin, pt, density);
        sx += p[0];
        sy += p[1];
    }
    const inv = 1.0 / @as(f32, @floatFromInt(points.len));
    const cx = sx * inv;
    const cy = sy * inv;
    var sr: f32 = 0;
    for (points) |pt| {
        const p = point_px(origin, pt, density);
        sr += @sqrt((p[0] - cx) * (p[0] - cx) + (p[1] - cy) * (p[1] - cy));
    }
    const radius = sr * inv;
    if (!(radius > 0)) return null;
    const tol = 0.75 * density;
    for (points) |pt| {
        const p = point_px(origin, pt, density);
        const dist = @sqrt((p[0] - cx) * (p[0] - cx) + (p[1] - cy) * (p[1] - cy));
        if (@abs(dist - radius) > tol) return null;
    }
    return .{ .center = .{ cx, cy }, .radius = radius };
}

fn fit_arc_circle(
    origin: ymui.metrics.Point,
    points: []const ymui.metrics.Point,
    density: f32,
) ?CircleFit {
    if (points.len < 3) return null;
    const a = point_px(origin, points[0], density);
    const b = point_px(origin, points[points.len / 2], density);
    const c_pt = point_px(origin, points[points.len - 1], density);
    const d = 2.0 * (a[0] * (b[1] - c_pt[1]) + b[0] * (c_pt[1] - a[1]) + c_pt[0] * (a[1] - b[1]));
    if (@abs(d) < 1e-4) return null;
    const a2 = a[0] * a[0] + a[1] * a[1];
    const b2 = b[0] * b[0] + b[1] * b[1];
    const c2 = c_pt[0] * c_pt[0] + c_pt[1] * c_pt[1];
    const cx = (a2 * (b[1] - c_pt[1]) + b2 * (c_pt[1] - a[1]) + c2 * (a[1] - b[1])) / d;
    const cy = (a2 * (c_pt[0] - b[0]) + b2 * (a[0] - c_pt[0]) + c2 * (b[0] - a[0])) / d;
    const radius = @sqrt((a[0] - cx) * (a[0] - cx) + (a[1] - cy) * (a[1] - cy));
    if (!std.math.isFinite(radius) or !(radius > 0)) return null;
    const tol = 0.75 * density;
    for (points) |pt| {
        const p = point_px(origin, pt, density);
        const dist = @sqrt((p[0] - cx) * (p[0] - cx) + (p[1] - cy) * (p[1] - cy));
        if (@abs(dist - radius) > tol) return null;
    }
    return .{ .center = .{ cx, cy }, .radius = radius };
}

/// Converts a ymui canvas shape to a single GPU SDF command when it matches an exact
/// primitive (capsule, triangle, axis-aligned rect, circle, ring, or arc). Returns null for
/// arbitrary polylines, ellipses, or dashed curves so they use the CPU rasterizer.
pub fn try_gpu_shape(
    origin: ymui.metrics.Point,
    path: ymui.command.Shape,
    points: []const ymui.metrics.Point,
    density: f32,
) ?gpu_shapes.Cmd {
    if (path.paint.dash != null) return null;
    const stroke_w: f32 = if (path.stroke.a > 0 and path.paint.width > 0)
        path.paint.width * density
    else
        0;
    if (path.fill.a == 0 and stroke_w <= 0) return null;
    return switch (path.kind) {
        .line => blk: {
            if (points.len != 2 or stroke_w <= 0) break :blk null;
            const a = point_px(origin, points[0], density);
            const b = point_px(origin, points[1], density);
            break :blk gpu_shapes.capsule_cmd(a, b, stroke_w * 0.5)
                .with_fill(path.stroke, 0, .{}, .inside, 0, 0);
        },
        .polygon => blk: {
            if (points.len != 3) break :blk null;
            const p0 = point_px(origin, points[0], density);
            const p1 = point_px(origin, points[1], density);
            const p2 = point_px(origin, points[2], density);
            break :blk gpu_shapes.triangle_cmd(p0, p1, p2)
                .with_fill(path.fill, stroke_w, path.stroke, .center, 0, 0);
        },
        .rect => blk: {
            if (points.len != 4) break :blk null;
            const p0 = point_px(origin, points[0], density);
            const p1 = point_px(origin, points[1], density);
            const p2 = point_px(origin, points[2], density);
            const p3 = point_px(origin, points[3], density);
            const aligned = @abs(p0[1] - p1[1]) <= 0.05 and @abs(p1[0] - p2[0]) <= 0.05 and
                @abs(p2[1] - p3[1]) <= 0.05 and @abs(p3[0] - p0[0]) <= 0.05;
            if (!aligned) break :blk null;
            const x0 = @min(p0[0], p2[0]);
            const y0 = @min(p0[1], p2[1]);
            const r: gpu_shapes.RectF = .{
                .x = x0,
                .y = y0,
                .width = @max(p0[0], p2[0]) - x0,
                .height = @max(p0[1], p2[1]) - y0,
            };
            break :blk gpu_shapes.rect_cmd(r, .{ 0, 0, 0, 0 })
                .with_fill(path.fill, stroke_w, path.stroke, .center, 0, 0);
        },
        .circle => blk: {
            if (!path.paint.closed) break :blk null;
            const fit = fit_closed_circle(origin, points, density) orelse break :blk null;
            if (path.fill.a == 0) {
                break :blk gpu_shapes.ring_cmd(fit.center, fit.radius, stroke_w)
                    .with_fill(path.stroke, 0, .{}, .inside, 0, 0);
            }
            break :blk gpu_shapes.circle_cmd(fit.center, fit.radius)
                .with_fill(path.fill, stroke_w, path.stroke, .center, 0, 0);
        },
        .arc => blk: {
            if (path.fill.a > 0 or stroke_w <= 0) break :blk null;
            if (path.paint.closed) {
                const fit = fit_closed_circle(origin, points, density) orelse break :blk null;
                break :blk gpu_shapes.ring_cmd(fit.center, fit.radius, stroke_w)
                    .with_fill(path.stroke, 0, .{}, .inside, 0, 0);
            }
            const fit = fit_arc_circle(origin, points, density) orelse break :blk null;
            const first = point_px(origin, points[0], density);
            const start = std.math.atan2(first[1] - fit.center[1], first[0] - fit.center[0]);
            var prev = start;
            var sweep: f32 = 0;
            for (points[1..]) |pt| {
                const p = point_px(origin, pt, density);
                const angle = std.math.atan2(p[1] - fit.center[1], p[0] - fit.center[0]);
                sweep += wrap_pi(angle - prev);
                prev = angle;
            }
            break :blk gpu_shapes.arc_cmd(fit.center, fit.radius, stroke_w, start, sweep)
                .with_fill(path.stroke, 0, .{}, .inside, 0, 0);
        },
        .polyline => null,
    };
}
