//! DirectWrite faces for `system_font.zig` on Windows. `dwrite.dll` loads at run time
//! (`LoadLibraryW` and `GetProcAddress`), and every DirectWrite object is a COM object called
//! through its method table. A system without DirectWrite 2 (`IDWriteFactory2`, Windows 8.1)
//! has no native set, and the renderer keeps its bundled faces.
//!
//! - Fallback faces come from the system font fallback (`IDWriteFontFallback`).
//! - Joined emoji are shaped with the text analyzer, after its script analysis.
//! - Gray glyphs rasterize with grayscale antialiasing at a quarter-pixel phase.
//! - Color glyphs are color layers (`TranslateColorGlyphRun`), composited into RGBA.

const std = @import("std");
const builtin = @import("builtin");
const system_font = @import("system_font.zig");

const assert = std.debug.assert;
const log = std.log.scoped(.system_font);

const Kind = system_font.Kind;
const Metrics = system_font.Metrics;
const DrawFormat = system_font.DrawFormat;
const CatalogBuilder = system_font.CatalogBuilder;
const BITMAP_SIDE_MAX = system_font.BITMAP_SIDE_MAX;

const HRESULT = i32;
const BOOL = i32;
const GUID = std.os.windows.GUID;

/// The COM calling convention; the C one lets the pure helpers be tested on any host.
const WINAPI: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

const S_OK: HRESULT = 0;
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));

/// UTF-16 units for a family name or a joined emoji, with the terminating zero.
const WIDE_MAX = 256;
/// Color layers of one emoji glyph.
const LAYERS_MAX = 64;
/// Glyphs that the shaper may return for one joined emoji.
const SHAPED_MAX = 64;

const FACTORY_TYPE_SHARED: u32 = 0;
const WEIGHT_REGULAR: u32 = 400;
const STRETCH_NORMAL: u32 = 5;
const STYLE_NORMAL: u32 = 0;
const RENDERING_NATURAL_SYMMETRIC: u32 = 5;
const MEASURING_NATURAL: u32 = 0;
const GRID_FIT_DEFAULT: u32 = 0;
const ANTIALIAS_GRAYSCALE: u32 = 1;
const TEXTURE_ALIASED_1X1: u32 = 0;
const PALETTE_FOREGROUND: u16 = 0xffff;

const IID_UNKNOWN = GUID.parse("{00000000-0000-0000-c000-000000000046}");
const IID_FACTORY2 = GUID.parse("{0439fc60-ca44-4994-8dee-3a9af7b732ec}");
const IID_FONT_FACE1 = GUID.parse("{a71efdb4-9fdb-4838-ad90-cfc3be8c3daf}");
const IID_ANALYSIS_SOURCE = GUID.parse("{688e1a58-5094-47c8-adc8-fbcea60ae92b}");
const IID_ANALYSIS_SINK = GUID.parse("{5810cd44-0ca0-4701-b3fa-bec5182ae4f6}");

const Win32 = struct {
    extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(WINAPI) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(WINAPI) BOOL;
    extern "kernel32" fn GetProcAddress(
        module: *anyopaque,
        name: [*:0]const u8,
    ) callconv(WINAPI) ?*const anyopaque;
};

const CreateFactory = *const fn (u32, *const GUID, *?*Object) callconv(WINAPI) HRESULT;

/// A COM object: its first word points at its method table.
const Object = extern struct {
    vtable: [*]const *const anyopaque,
};

fn method(comptime F: type, object: *Object, index: u32) F {
    return @ptrCast(@alignCast(object.vtable[index]));
}

fn add_ref(object: *Object) void {
    _ = method(*const fn (*Object) callconv(WINAPI) u32, object, 1)(object);
}

fn release_object(object: *Object) void {
    _ = method(*const fn (*Object) callconv(WINAPI) u32, object, 2)(object);
}

fn query(object: *Object, iid: *const GUID) ?*Object {
    const Query = *const fn (*Object, *const GUID, *?*Object) callconv(WINAPI) HRESULT;
    var out: ?*Object = null;
    if (method(Query, object, 0)(object, iid, &out) < 0) return null;
    return out;
}

/// Method numbers in the DirectWrite tables, counted from the start of `IUnknown`.
const Slot = struct {
    const factory_get_system_font_collection = 3;
    const factory_create_text_analyzer = 21;
    const factory2_get_system_font_fallback = 26;
    const factory2_translate_color_glyph_run = 28;
    const factory2_create_glyph_run_analysis = 30;
    const collection_get_font_family_count = 3;
    const collection_get_font_family = 4;
    const collection_find_family_name = 5;
    const family_get_family_names = 6;
    const family_get_first_matching_font = 7;
    const font_create_font_face = 13;
    const strings_find_locale_name = 4;
    const strings_get_string_length = 7;
    const strings_get_string = 8;
    const face_get_metrics = 8;
    const face_get_design_glyph_metrics = 10;
    const face_get_glyph_indices = 11;
    const face1_is_monospaced_font = 22;
    const face1_get_kerning_pair_adjustments = 25;
    const analysis_get_alpha_texture_bounds = 3;
    const analysis_create_alpha_texture = 4;
    const color_enumerator_move_next = 3;
    const color_enumerator_get_current_run = 4;
    const fallback_map_characters = 3;
    const analyzer_analyze_script = 3;
    const analyzer_get_glyphs = 7;
};

const FontMetrics = extern struct {
    design_units_per_em: u16,
    ascent: u16,
    descent: u16,
    line_gap: i16,
    cap_height: u16,
    x_height: u16,
    underline_position: i16,
    underline_thickness: u16,
    strikethrough_position: i16,
    strikethrough_thickness: u16,
};

const GlyphMetrics = extern struct {
    left_side_bearing: i32,
    advance_width: u32,
    right_side_bearing: i32,
    top_side_bearing: i32,
    advance_height: u32,
    bottom_side_bearing: i32,
    vertical_origin_y: i32,
};

const GlyphRun = extern struct {
    font_face: ?*Object,
    font_em_size: f32,
    glyph_count: u32,
    glyph_indices: ?[*]const u16,
    glyph_advances: ?[*]const f32,
    glyph_offsets: ?*const anyopaque,
    is_sideways: BOOL,
    bidi_level: u32,
};

const ColorF = extern struct { r: f32, g: f32, b: f32, a: f32 };

const ColorGlyphRun = extern struct {
    glyph_run: GlyphRun,
    glyph_run_description: ?*const anyopaque,
    baseline_origin_x: f32,
    baseline_origin_y: f32,
    run_color: ColorF,
    palette_index: u16,
};

const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

const ScriptAnalysis = extern struct { script: u16, shapes: u32 };

fn face_metrics(face: *Object) FontMetrics {
    var font: FontMetrics = undefined;
    const GetMetrics = *const fn (*Object, *FontMetrics) callconv(WINAPI) void;
    method(GetMetrics, face, Slot.face_get_metrics)(face, &font);
    return font;
}

/// The DLL and the shared factory.
const Loaded = struct {
    module: *anyopaque,
    factory: *Object,

    fn open() ?Loaded {
        const name = std.unicode.utf8ToUtf16LeStringLiteral("dwrite.dll");
        const module = Win32.LoadLibraryW(name) orelse return null;
        const address = Win32.GetProcAddress(module, "DWriteCreateFactory") orelse {
            _ = Win32.FreeLibrary(module);
            return null;
        };
        const create: CreateFactory = @ptrCast(@alignCast(address));
        var factory: ?*Object = null;
        if (create(FACTORY_TYPE_SHARED, &IID_FACTORY2, &factory) < 0 or factory == null) {
            log.debug("DirectWrite 2 is not available", .{});
            _ = Win32.FreeLibrary(module);
            return null;
        }
        return .{ .module = module, .factory = factory.? };
    }

    fn close(loaded: *Loaded) void {
        release_object(loaded.factory);
        _ = Win32.FreeLibrary(loaded.module);
        loaded.* = undefined;
    }

    fn system_collection(loaded: *const Loaded) ?*Object {
        const Get = *const fn (*Object, *?*Object, BOOL) callconv(WINAPI) HRESULT;
        var collection: ?*Object = null;
        const get = method(Get, loaded.factory, Slot.factory_get_system_font_collection);
        if (get(loaded.factory, &collection, 0) < 0) return null;
        return collection;
    }
};

pub const Library = struct {
    loaded: Loaded,
    collection: *Object,
    fallback_source: *Object,
    analyzer: *Object,
    wide: [WIDE_MAX]u16,
    alpha: [BITMAP_SIDE_MAX * BITMAP_SIDE_MAX]u8,

    pub fn init(library: *Library) bool {
        library.loaded = Loaded.open() orelse return false;
        const factory = library.loaded.factory;
        library.collection = library.loaded.system_collection() orelse {
            library.loaded.close();
            return false;
        };
        const GetFallback = *const fn (*Object, *?*Object) callconv(WINAPI) HRESULT;
        var system_fallback: ?*Object = null;
        const get_fallback = method(GetFallback, factory, Slot.factory2_get_system_font_fallback);
        var analyzer: ?*Object = null;
        const CreateAnalyzer = *const fn (*Object, *?*Object) callconv(WINAPI) HRESULT;
        const create_analyzer = method(CreateAnalyzer, factory, Slot.factory_create_text_analyzer);
        if (get_fallback(factory, &system_fallback) < 0 or system_fallback == null or
            create_analyzer(factory, &analyzer) < 0 or analyzer == null)
        {
            if (system_fallback) |object| release_object(object);
            release_object(library.collection);
            library.loaded.close();
            return false;
        }
        library.fallback_source = system_fallback.?;
        library.analyzer = analyzer.?;
        return true;
    }

    pub fn deinit(library: *Library) void {
        release_object(library.analyzer);
        release_object(library.fallback_source);
        release_object(library.collection);
        library.loaded.close();
        library.* = undefined;
    }
};

/// An `IDWriteFontFace` with one reference held by its owner.
pub const Face = *Object;

pub const Shaped = struct { face: Face, glyph: u32 };

fn family_face(collection: *Object, name: [*:0]const u16, weight: u32) ?Face {
    const Find = *const fn (*Object, [*:0]const u16, *u32, *BOOL) callconv(WINAPI) HRESULT;
    var index: u32 = 0;
    var exists: BOOL = 0;
    const find = method(Find, collection, Slot.collection_find_family_name);
    if (find(collection, name, &index, &exists) < 0 or exists == 0) return null;
    const GetFamily = *const fn (*Object, u32, *?*Object) callconv(WINAPI) HRESULT;
    var family: ?*Object = null;
    const get_family = method(GetFamily, collection, Slot.collection_get_font_family);
    if (get_family(collection, index, &family) < 0) return null;
    const found = family orelse return null;
    defer release_object(found);
    return first_face(found, weight);
}

fn first_face(family: *Object, weight: u32) ?Face {
    const Match = *const fn (*Object, u32, u32, u32, *?*Object) callconv(WINAPI) HRESULT;
    var font: ?*Object = null;
    const match = method(Match, family, Slot.family_get_first_matching_font);
    if (match(family, weight, STRETCH_NORMAL, STYLE_NORMAL, &font) < 0) return null;
    const matched = font orelse return null;
    defer release_object(matched);
    return font_face(matched);
}

fn font_face(font: *Object) ?Face {
    const Create = *const fn (*Object, *?*Object) callconv(WINAPI) HRESULT;
    var face: ?*Object = null;
    if (method(Create, font, Slot.font_create_font_face)(font, &face) < 0) return null;
    return face;
}

pub fn open_family(library: *Library, family: []const u8, kind: Kind) ?Face {
    const name = system_font.utf8_to_utf16z(family, &library.wide) orelse return null;
    return family_face(library.collection, name.ptr, kind.weight());
}

pub fn open_default(library: *Library, kind: Kind) ?Face {
    const ui = [_][*:0]const u16{std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI")};
    const code = [_][*:0]const u16{
        std.unicode.utf8ToUtf16LeStringLiteral("Cascadia Mono"),
        std.unicode.utf8ToUtf16LeStringLiteral("Consolas"),
        std.unicode.utf8ToUtf16LeStringLiteral("Courier New"),
    };
    const names: []const [*:0]const u16 = if (kind.is_code()) &code else &ui;
    for (names) |name| {
        if (family_face(library.collection, name, kind.weight())) |face| return face;
    }
    return null;
}

pub fn retain(_: *Library, face: Face) Face {
    add_ref(face);
    return face;
}

pub fn release(_: *Library, face: Face) void {
    release_object(face);
}

/// DirectWrite hands out one cached face object per font, so the object names the face.
pub fn same_face(a: Face, b: Face) bool {
    return a == b;
}

pub fn glyph_index(_: *Library, face: Face, scalar: u21) u32 {
    const Indices = *const fn (*Object, [*]const u32, u32, [*]u16) callconv(WINAPI) HRESULT;
    const scalars = [1]u32{scalar};
    var glyphs = [1]u16{0};
    const get = method(Indices, face, Slot.face_get_glyph_indices);
    if (get(face, &scalars, 1, &glyphs) < 0) return 0;
    return glyphs[0];
}

/// An `IDWriteTextAnalysisSource` over one UTF-16 string that lives on the stack.
const TextSource = extern struct {
    vtable: [*]const *const anyopaque = &source_table,
    text: [*]const u16,
    len: u32,

    const source_table = [_]*const anyopaque{
        @ptrCast(&source_query),
        @ptrCast(&static_add_ref),
        @ptrCast(&static_release),
        @ptrCast(&source_text_at),
        @ptrCast(&source_text_before),
        @ptrCast(&source_direction),
        @ptrCast(&source_locale),
        @ptrCast(&source_number_substitution),
    };

    fn object(source: *TextSource) *Object {
        return @ptrCast(source);
    }

    fn of(this: *Object) *TextSource {
        return @ptrCast(@alignCast(this));
    }

    fn source_query(this: *Object, iid: *const GUID, out: *?*Object) callconv(WINAPI) HRESULT {
        if (std.meta.eql(iid.*, IID_UNKNOWN) or std.meta.eql(iid.*, IID_ANALYSIS_SOURCE)) {
            out.* = this;
            return S_OK;
        }
        out.* = null;
        return E_NOINTERFACE;
    }

    fn source_text_at(
        this: *Object,
        position: u32,
        text: *?[*]const u16,
        len: *u32,
    ) callconv(WINAPI) HRESULT {
        const source = of(this);
        if (position >= source.len) {
            text.* = null;
            len.* = 0;
        } else {
            text.* = source.text + position;
            len.* = source.len - position;
        }
        return S_OK;
    }

    fn source_text_before(
        this: *Object,
        position: u32,
        text: *?[*]const u16,
        len: *u32,
    ) callconv(WINAPI) HRESULT {
        const source = of(this);
        if (position == 0 or position > source.len) {
            text.* = null;
            len.* = 0;
        } else {
            text.* = source.text;
            len.* = position;
        }
        return S_OK;
    }

    fn source_direction(_: *Object) callconv(WINAPI) u32 {
        return 0;
    }

    fn source_locale(
        this: *Object,
        position: u32,
        len: *u32,
        locale: *?[*:0]const u16,
    ) callconv(WINAPI) HRESULT {
        const source = of(this);
        len.* = if (position < source.len) source.len - position else 0;
        locale.* = std.unicode.utf8ToUtf16LeStringLiteral("en-us");
        return S_OK;
    }

    fn source_number_substitution(
        this: *Object,
        position: u32,
        len: *u32,
        substitution: *?*Object,
    ) callconv(WINAPI) HRESULT {
        const source = of(this);
        len.* = if (position < source.len) source.len - position else 0;
        substitution.* = null;
        return S_OK;
    }
};

/// An `IDWriteTextAnalysisSink` that keeps the first script analysis.
const ScriptSink = extern struct {
    vtable: [*]const *const anyopaque = &sink_table,
    script: ScriptAnalysis = .{ .script = 0, .shapes = 0 },

    const sink_table = [_]*const anyopaque{
        @ptrCast(&sink_query),
        @ptrCast(&static_add_ref),
        @ptrCast(&static_release),
        @ptrCast(&sink_script),
        @ptrCast(&sink_ignore_breakpoints),
        @ptrCast(&sink_ignore_bidi),
        @ptrCast(&sink_ignore_substitution),
    };

    fn sink_query(this: *Object, iid: *const GUID, out: *?*Object) callconv(WINAPI) HRESULT {
        if (std.meta.eql(iid.*, IID_UNKNOWN) or std.meta.eql(iid.*, IID_ANALYSIS_SINK)) {
            out.* = this;
            return S_OK;
        }
        out.* = null;
        return E_NOINTERFACE;
    }

    fn sink_script(
        this: *Object,
        position: u32,
        _: u32,
        script: *const ScriptAnalysis,
    ) callconv(WINAPI) HRESULT {
        const sink: *ScriptSink = @ptrCast(@alignCast(this));
        if (position == 0) sink.script = script.*;
        return S_OK;
    }

    fn sink_ignore_breakpoints(
        _: *Object,
        _: u32,
        _: u32,
        _: *const anyopaque,
    ) callconv(WINAPI) HRESULT {
        return S_OK;
    }

    fn sink_ignore_bidi(_: *Object, _: u32, _: u32, _: u8, _: u8) callconv(WINAPI) HRESULT {
        return S_OK;
    }

    fn sink_ignore_substitution(
        _: *Object,
        _: u32,
        _: u32,
        _: ?*Object,
    ) callconv(WINAPI) HRESULT {
        return S_OK;
    }
};

/// The stack objects are never freed through their count.
fn static_add_ref(_: *Object) callconv(WINAPI) u32 {
    return 1;
}

fn static_release(_: *Object) callconv(WINAPI) u32 {
    return 1;
}

/// The face the system fallback picks for `units`, when it covers all of them.
fn map_characters(library: *Library, units: []const u16) ?Face {
    var source: TextSource = .{ .text = units.ptr, .len = @intCast(units.len) };
    const Map = *const fn (
        *Object,
        *Object,
        u32,
        u32,
        ?*Object,
        ?[*:0]const u16,
        u32,
        u32,
        u32,
        *u32,
        *?*Object,
        *f32,
    ) callconv(WINAPI) HRESULT;
    var mapped_len: u32 = 0;
    var font: ?*Object = null;
    var scale: f32 = 1;
    const fallback_source = library.fallback_source;
    const map = method(Map, fallback_source, Slot.fallback_map_characters);
    const result = map(
        fallback_source,
        source.object(),
        0,
        source.len,
        library.collection,
        null,
        WEIGHT_REGULAR,
        STYLE_NORMAL,
        STRETCH_NORMAL,
        &mapped_len,
        &font,
        &scale,
    );
    if (result < 0) return null;
    const mapped = font orelse return null;
    defer release_object(mapped);
    if (mapped_len != source.len) return null;
    return font_face(mapped);
}

pub fn fallback(library: *Library, _: Face, scalar: u21) ?Face {
    const units = system_font.utf16_units(scalar);
    const count: usize = if (units[1] == 0) 1 else 2;
    return map_characters(library, units[0..count]);
}

/// The one glyph that `units` shape to in `face`, or 0.
fn shape_one(library: *Library, face: Face, units: []const u16) u32 {
    const analyzer = library.analyzer;
    var source: TextSource = .{ .text = units.ptr, .len = @intCast(units.len) };
    var sink: ScriptSink = .{};
    const Analyze = *const fn (*Object, *Object, u32, u32, *Object) callconv(WINAPI) HRESULT;
    const analyze = method(Analyze, analyzer, Slot.analyzer_analyze_script);
    if (analyze(analyzer, source.object(), 0, source.len, @ptrCast(&sink)) < 0) return 0;
    const GetGlyphs = *const fn (
        *Object,
        [*]const u16,
        u32,
        *Object,
        BOOL,
        BOOL,
        *const ScriptAnalysis,
        ?[*:0]const u16,
        ?*Object,
        ?*const anyopaque,
        ?*const u32,
        u32,
        u32,
        [*]u16,
        [*]u16,
        [*]u16,
        [*]u16,
        *u32,
    ) callconv(WINAPI) HRESULT;
    var cluster_map: [WIDE_MAX]u16 = undefined;
    var text_properties: [WIDE_MAX]u16 = undefined;
    var glyphs: [SHAPED_MAX]u16 = undefined;
    var glyph_properties: [SHAPED_MAX]u16 = undefined;
    var count: u32 = 0;
    const get_glyphs = method(GetGlyphs, analyzer, Slot.analyzer_get_glyphs);
    const result = get_glyphs(
        analyzer,
        units.ptr,
        source.len,
        face,
        0,
        0,
        &sink.script,
        null,
        null,
        null,
        null,
        0,
        SHAPED_MAX,
        &cluster_map,
        &text_properties,
        &glyphs,
        &glyph_properties,
        &count,
    );
    if (result < 0 or count != 1) return 0;
    return glyphs[0];
}

pub fn sequence(library: *Library, base: Face, bytes: []const u8) ?Shaped {
    var units_buffer: [WIDE_MAX]u16 = undefined;
    const units = system_font.utf8_to_utf16z(bytes, &units_buffer) orelse return null;
    if (units.len == 0) return null;
    const own = shape_one(library, base, units);
    if (own != 0) return .{ .face = retain(library, base), .glyph = own };
    const other = map_characters(library, units) orelse return null;
    const glyph = shape_one(library, other, units);
    if (glyph == 0) {
        release_object(other);
        return null;
    }
    return .{ .face = other, .glyph = glyph };
}

pub fn design_advance(_: *Library, face: Face, glyph: u16) f64 {
    const units_per_em = face_metrics(face).design_units_per_em;
    if (units_per_em == 0) return 0;
    const Get = *const fn (
        *Object,
        [*]const u16,
        u32,
        [*]GlyphMetrics,
        BOOL,
    ) callconv(WINAPI) HRESULT;
    const glyphs = [1]u16{glyph};
    var glyph_metrics: [1]GlyphMetrics = undefined;
    const get = method(Get, face, Slot.face_get_design_glyph_metrics);
    if (get(face, &glyphs, 1, &glyph_metrics, 0) < 0) return 0;
    const advance: f64 = @floatFromInt(glyph_metrics[0].advance_width);
    return advance / @as(f64, @floatFromInt(units_per_em));
}

pub fn metrics(_: *Library, face: Face) ?Metrics {
    const font = face_metrics(face);
    if (font.design_units_per_em == 0) return null;
    const em: f64 = @floatFromInt(font.design_units_per_em);
    const line = @as(f64, @floatFromInt(font.ascent)) + @as(f64, @floatFromInt(font.descent)) +
        @as(f64, @floatFromInt(font.line_gap));
    return .{
        .ascent = @as(f64, @floatFromInt(font.ascent)) / em,
        .line = line / em,
        .cap = @as(f64, @floatFromInt(font.cap_height)) / em,
        .x_height = @as(f64, @floatFromInt(font.x_height)) / em,
    };
}

/// The kerning of a simple pair from the font's pair table, in em.
pub fn pair_em(_: *Library, face: Face, left: u16, right: u16, _: u21, _: u21) f32 {
    const units_per_em = face_metrics(face).design_units_per_em;
    if (units_per_em == 0) return 0;
    const face1 = query(face, &IID_FONT_FACE1) orelse return 0;
    defer release_object(face1);
    const Kerning = *const fn (*Object, u32, [*]const u16, [*]i32) callconv(WINAPI) HRESULT;
    const glyphs = [2]u16{ left, right };
    var adjustments = [2]i32{ 0, 0 };
    const get = method(Kerning, face1, Slot.face1_get_kerning_pair_adjustments);
    if (get(face1, 2, &glyphs, &adjustments) < 0) return 0;
    const adjustment: f32 = @floatFromInt(adjustments[0]);
    return adjustment / @as(f32, @floatFromInt(units_per_em));
}

fn glyph_run(face: Face, px: u32, glyph: *const u16) GlyphRun {
    return .{
        .font_face = face,
        .font_em_size = @floatFromInt(px),
        .glyph_count = 1,
        .glyph_indices = @ptrCast(glyph),
        .glyph_advances = null,
        .glyph_offsets = null,
        .is_sideways = 0,
        .bidi_level = 0,
    };
}

/// A grayscale glyph run analysis at a baseline origin.
fn run_analysis(factory: *Object, run: *const GlyphRun, x: f32, y: f32) ?*Object {
    const Create = *const fn (
        *Object,
        *const GlyphRun,
        ?*const anyopaque,
        u32,
        u32,
        u32,
        u32,
        f32,
        f32,
        *?*Object,
    ) callconv(WINAPI) HRESULT;
    var analysis: ?*Object = null;
    const create = method(Create, factory, Slot.factory2_create_glyph_run_analysis);
    const result = create(
        factory,
        run,
        null,
        RENDERING_NATURAL_SYMMETRIC,
        MEASURING_NATURAL,
        GRID_FIT_DEFAULT,
        ANTIALIAS_GRAYSCALE,
        x,
        y,
        &analysis,
    );
    if (result < 0) return null;
    return analysis;
}

fn texture_bounds(analysis: *Object) ?Rect {
    const Bounds = *const fn (*Object, u32, *Rect) callconv(WINAPI) HRESULT;
    var rect: Rect = undefined;
    const get = method(Bounds, analysis, Slot.analysis_get_alpha_texture_bounds);
    if (get(analysis, TEXTURE_ALIASED_1X1, &rect) < 0) return null;
    if (rect.right <= rect.left or rect.bottom <= rect.top) return null;
    return rect;
}

fn texture(analysis: *Object, rect: *const Rect, out: []u8) bool {
    const Create = *const fn (*Object, u32, *const Rect, [*]u8, u32) callconv(WINAPI) HRESULT;
    const create = method(Create, analysis, Slot.analysis_create_alpha_texture);
    return create(analysis, TEXTURE_ALIASED_1X1, rect, out.ptr, @intCast(out.len)) >= 0;
}

fn fits(rect: Rect, limit: u32) bool {
    const width = rect.right - rect.left;
    const height = rect.bottom - rect.top;
    return width > 0 and height > 0 and width <= limit and height <= limit and
        @abs(rect.left) < 32767 and @abs(rect.top) < 32767;
}

fn rect_box(rect: Rect) [4]i16 {
    return .{
        @intCast(rect.left),
        @intCast(rect.top),
        @intCast(rect.right - rect.left),
        @intCast(rect.bottom - rect.top),
    };
}

pub fn draw(
    library: *Library,
    face: Face,
    glyph: u16,
    px: u32,
    limit: u32,
    phase: u32,
    scratch: []u8,
    box: *[4]i16,
) ?DrawFormat {
    assert(phase < 4);
    const factory = library.loaded.factory;
    const run = glyph_run(face, px, &glyph);
    const Translate = *const fn (
        *Object,
        f32,
        f32,
        *const GlyphRun,
        ?*const anyopaque,
        u32,
        ?*const anyopaque,
        u32,
        *?*Object,
    ) callconv(WINAPI) HRESULT;
    var layers: ?*Object = null;
    const translate = method(Translate, factory, Slot.factory2_translate_color_glyph_run);
    if (translate(factory, 0, 0, &run, null, MEASURING_NATURAL, null, 0, &layers) >= 0) {
        if (layers) |enumerator| {
            defer release_object(enumerator);
            return draw_color(library, enumerator, limit, scratch, box);
        }
    }
    const x = @as(f32, @floatFromInt(phase)) * 0.25;
    const analysis = run_analysis(factory, &run, x, 0) orelse return null;
    defer release_object(analysis);
    const rect = texture_bounds(analysis) orelse return null;
    if (!fits(rect, limit)) return null;
    const size: usize = @intCast((rect.right - rect.left) * (rect.bottom - rect.top));
    if (!texture(analysis, &rect, scratch[0..size])) return null;
    box.* = rect_box(rect);
    return .outline;
}

/// Composites the color layers, each a gray coverage mask times its color, into straight
/// RGBA.
fn draw_color(
    library: *Library,
    enumerator: *Object,
    limit: u32,
    scratch: []u8,
    box: *[4]i16,
) ?DrawFormat {
    const factory = library.loaded.factory;
    var analyses: [LAYERS_MAX]*Object = undefined;
    var colors: [LAYERS_MAX]ColorF = undefined;
    var rects: [LAYERS_MAX]Rect = undefined;
    var count: u32 = 0;
    defer for (analyses[0..count]) |analysis| release_object(analysis);
    var bounds: ?Rect = null;
    const MoveNext = *const fn (*Object, *BOOL) callconv(WINAPI) HRESULT;
    const Current = *const fn (*Object, **const ColorGlyphRun) callconv(WINAPI) HRESULT;
    const move_next = method(MoveNext, enumerator, Slot.color_enumerator_move_next);
    const current = method(Current, enumerator, Slot.color_enumerator_get_current_run);
    while (count < LAYERS_MAX) {
        var more: BOOL = 0;
        if (move_next(enumerator, &more) < 0) return null;
        if (more == 0) break;
        var layer: *const ColorGlyphRun = undefined;
        if (current(enumerator, &layer) < 0) return null;
        const x = layer.baseline_origin_x;
        const y = layer.baseline_origin_y;
        const analysis = run_analysis(factory, &layer.glyph_run, x, y) orelse return null;
        const rect = texture_bounds(analysis) orelse {
            release_object(analysis);
            continue;
        };
        analyses[count] = analysis;
        rects[count] = rect;
        colors[count] = if (layer.palette_index == PALETTE_FOREGROUND)
            .{ .r = 1, .g = 1, .b = 1, .a = 1 }
        else
            layer.run_color;
        count += 1;
        bounds = if (bounds) |known| .{
            .left = @min(known.left, rect.left),
            .top = @min(known.top, rect.top),
            .right = @max(known.right, rect.right),
            .bottom = @max(known.bottom, rect.bottom),
        } else rect;
    }
    const whole = bounds orelse return null;
    if (!fits(whole, limit)) return null;
    const width: usize = @intCast(whole.right - whole.left);
    const height: usize = @intCast(whole.bottom - whole.top);
    const pixels = scratch[0 .. width * height * 4];
    @memset(pixels, 0);
    for (analyses[0..count], rects[0..count], colors[0..count]) |analysis, rect, color| {
        const layer_width: usize = @intCast(rect.right - rect.left);
        const layer_height: usize = @intCast(rect.bottom - rect.top);
        const coverage = library.alpha[0 .. layer_width * layer_height];
        if (!texture(analysis, &rect, coverage)) return null;
        const left: usize = @intCast(rect.left - whole.left);
        const top: usize = @intCast(rect.top - whole.top);
        for (0..layer_height) |row| for (0..layer_width) |column| {
            const cover: f32 = @floatFromInt(coverage[row * layer_width + column]);
            const alpha = cover / 255 * color.a;
            if (alpha == 0) continue;
            const pixel = pixels[((top + row) * width + left + column) * 4 ..][0..4];
            blend(pixel, color, alpha);
        };
    }
    system_font.unpremultiply_rgba(pixels);
    box.* = rect_box(whole);
    return .rgba;
}

/// Premultiplied "source over" of one color at `alpha`.
fn blend(pixel: *[4]u8, color: ColorF, alpha: f32) void {
    const keep = 1 - alpha;
    const source = [4]f32{ color.r * alpha, color.g * alpha, color.b * alpha, alpha };
    for (pixel, source) |*channel, value| {
        const mixed = value * 255 + @as(f32, @floatFromInt(channel.*)) * keep;
        channel.* = @intFromFloat(std.math.clamp(@round(mixed), 0, 255));
    }
}

/// Lists the system families with their English name (else the first) and whether their
/// regular face is monospaced.
pub fn catalog(builder: *CatalogBuilder) bool {
    var loaded = Loaded.open() orelse return false;
    defer loaded.close();
    const collection = loaded.system_collection() orelse return false;
    defer release_object(collection);
    const Count = *const fn (*Object) callconv(WINAPI) u32;
    const total = method(Count, collection, Slot.collection_get_font_family_count)(collection);
    const GetFamily = *const fn (*Object, u32, *?*Object) callconv(WINAPI) HRESULT;
    const get_family = method(GetFamily, collection, Slot.collection_get_font_family);
    for (0..@min(total, system_font.CATALOG_MAX)) |index| {
        var family: ?*Object = null;
        if (get_family(collection, @intCast(index), &family) < 0) continue;
        const found = family orelse continue;
        defer release_object(found);
        var name_buffer: [WIDE_MAX * 3]u8 = undefined;
        const name = family_name(found, &name_buffer) orelse continue;
        builder.add(name, family_is_mono(found)) catch |err| switch (err) {
            error.CatalogFull => break,
            error.OutOfMemory => return false,
        };
    }
    return true;
}

fn family_name(family: *Object, out: []u8) ?[]u8 {
    const GetNames = *const fn (*Object, *?*Object) callconv(WINAPI) HRESULT;
    var strings: ?*Object = null;
    const get_names = method(GetNames, family, Slot.family_get_family_names);
    if (get_names(family, &strings) < 0) return null;
    const names = strings orelse return null;
    defer release_object(names);
    const Find = *const fn (*Object, [*:0]const u16, *u32, *BOOL) callconv(WINAPI) HRESULT;
    var index: u32 = 0;
    var exists: BOOL = 0;
    const english = std.unicode.utf8ToUtf16LeStringLiteral("en-us");
    const find = method(Find, names, Slot.strings_find_locale_name);
    if (find(names, english, &index, &exists) < 0 or exists == 0) index = 0;
    const Length = *const fn (*Object, u32, *u32) callconv(WINAPI) HRESULT;
    var length: u32 = 0;
    const get_length = method(Length, names, Slot.strings_get_string_length);
    if (get_length(names, index, &length) < 0 or length + 1 > WIDE_MAX) return null;
    const GetString = *const fn (*Object, u32, [*]u16, u32) callconv(WINAPI) HRESULT;
    var wide: [WIDE_MAX]u16 = undefined;
    const get_string = method(GetString, names, Slot.strings_get_string);
    if (get_string(names, index, &wide, length + 1) < 0) return null;
    return system_font.utf16_to_utf8(wide[0..length], out);
}

fn family_is_mono(family: *Object) bool {
    const face = first_face(family, WEIGHT_REGULAR) orelse return false;
    defer release_object(face);
    const face1 = query(face, &IID_FONT_FACE1) orelse return false;
    defer release_object(face1);
    const IsMono = *const fn (*Object) callconv(WINAPI) BOOL;
    return method(IsMono, face1, Slot.face1_is_monospaced_font)(face1) != 0;
}

test "gui system font win: the stack COM objects answer their own interfaces" {
    const units = [_]u16{ 'a', 'b', 'c' };
    var source: TextSource = .{ .text = &units, .len = units.len };
    const object = source.object();
    var out: ?*Object = null;
    try std.testing.expectEqual(S_OK, TextSource.source_query(object, &IID_UNKNOWN, &out));
    try std.testing.expectEqual(object, out.?);
    const refused = TextSource.source_query(object, &IID_FACTORY2, &out);
    try std.testing.expectEqual(E_NOINTERFACE, refused);
    try std.testing.expectEqual(null, out);
    var text: ?[*]const u16 = null;
    var len: u32 = 0;
    try std.testing.expectEqual(S_OK, TextSource.source_text_at(object, 1, &text, &len));
    try std.testing.expectEqual(2, len);
    try std.testing.expectEqual('b', text.?[0]);
    _ = TextSource.source_text_at(object, 3, &text, &len);
    try std.testing.expectEqual(0, len);
    _ = TextSource.source_text_before(object, 2, &text, &len);
    try std.testing.expectEqual(2, len);
    var sink: ScriptSink = .{};
    const script: ScriptAnalysis = .{ .script = 7, .shapes = 0 };
    _ = ScriptSink.sink_script(@ptrCast(&sink), 0, 3, &script);
    try std.testing.expectEqual(7, sink.script.script);
}

test "gui system font win: color layers blend source over" {
    var pixel = [4]u8{ 0, 0, 0, 0 };
    blend(&pixel, .{ .r = 1, .g = 0, .b = 0, .a = 1 }, 1);
    try std.testing.expectEqual([4]u8{ 255, 0, 0, 255 }, pixel);
    blend(&pixel, .{ .r = 0, .g = 0, .b = 1, .a = 1 }, 0.5);
    try std.testing.expectEqual([4]u8{ 128, 0, 128, 255 }, pixel);
    try std.testing.expect(fits(.{ .left = -2, .top = -10, .right = 8, .bottom = 2 }, 16));
    try std.testing.expect(!fits(.{ .left = 0, .top = 0, .right = 17, .bottom = 2 }, 16));
    const box = rect_box(.{ .left = -2, .top = -10, .right = 8, .bottom = 2 });
    try std.testing.expectEqual([4]i16{ -2, -10, 10, 12 }, box);
}
