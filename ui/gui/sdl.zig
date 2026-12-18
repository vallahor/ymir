//! Zig C-ABI declarations for the SDL3 and Sherpa-ONNX APIs used by `ui/gui/`.
const std = @import("std");
const builtin = @import("builtin");

// ---- Primitive SDL types ----

pub const SDL_WindowID = u32;
pub const SDL_DisplayID = u32;
pub const SDL_KeyboardID = u32;
pub const SDL_MouseID = u32;
pub const SDL_AudioDeviceID = u32;
pub const SDL_PropertiesID = u32;
pub const SDL_Keycode = u32;
pub const SDL_Scancode = u32;
pub const SDL_Keymod = u16;
pub const SDL_MouseButtonFlags = u32;
pub const SDL_WindowFlags = u64;
pub const SDL_SurfaceFlags = u32;
pub const SDL_InitFlags = u32;
pub const SDL_BlendMode = u32;
pub const SDL_PixelFormat = c_uint;
pub const SDL_AudioFormat = c_uint;
pub const SDL_TextureAccess = c_uint;
pub const SDL_ScaleMode = c_int;
pub const SDL_HintPriority = c_uint;
pub const SDL_FlashOperation = c_uint;
pub const SDL_HitTestResult = c_uint;
pub const SDL_MouseWheelDirection = c_uint;
pub const SDL_GPUShaderFormat = u32;
pub const SDL_GPUShaderStage = c_uint;
pub const SDL_GPUBufferUsageFlags = u32;
pub const SDL_GPUTransferBufferUsage = c_uint;
pub const SDL_SystemCursor = c_uint;
pub const SDL_EventType = u32;

// ---- Opaque handles ----

pub const SDL_Window = opaque {};
pub const SDL_Renderer = opaque {};
pub const SDL_Texture = opaque {};
pub const SDL_Cursor = opaque {};
pub const SDL_AudioStream = opaque {};
pub const SDL_SharedObject = opaque {};
pub const SDL_GPUDevice = opaque {};
pub const SDL_GPUShader = opaque {};
pub const SDL_GPUBuffer = opaque {};
pub const SDL_GPUTransferBuffer = opaque {};
pub const SDL_GPUTexture = opaque {};
pub const SDL_GPURenderState = opaque {};
pub const SDL_GPUTextureSamplerBinding = opaque {};
pub const SDL_DisplayModeData = opaque {};
pub const SDL_GPUCommandBuffer = opaque {};
pub const SDL_GPUCopyPass = opaque {};

pub const SDL_FunctionPointer = ?*const fn () callconv(.c) void;
pub const SDL_EventFilter = ?*const fn (?*anyopaque, *SDL_Event) callconv(.c) bool;
pub const SDL_MainThreadCallback = ?*const fn (?*anyopaque) callconv(.c) void;
pub const SDL_HitTest = ?*const fn (
    *SDL_Window,
    *const SDL_Point,
    ?*anyopaque,
) callconv(.c) SDL_HitTestResult;
pub const SDL_AudioStreamCallback = ?*const fn (
    ?*anyopaque,
    ?*SDL_AudioStream,
    c_int,
    c_int,
) callconv(.c) void;
pub const SDL_DialogFileCallback = ?*const fn (
    ?*anyopaque,
    [*c]const [*c]const u8,
    c_int,
) callconv(.c) void;

// ---- Geometry & surfaces ----

pub const SDL_Point = extern struct {
    x: c_int = 0,
    y: c_int = 0,
};

pub const SDL_Rect = extern struct {
    x: c_int = 0,
    y: c_int = 0,
    w: c_int = 0,
    h: c_int = 0,
};

pub const SDL_FPoint = extern struct {
    x: f32 = 0,
    y: f32 = 0,
};

pub const SDL_FRect = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

pub const SDL_FColor = extern struct {
    r: f32 = 0,
    g: f32 = 0,
    b: f32 = 0,
    a: f32 = 0,
};

pub const SDL_Vertex = extern struct {
    position: SDL_FPoint = .{},
    color: SDL_FColor = .{},
    tex_coord: SDL_FPoint = .{},
};

pub const SDL_DialogFileFilter = extern struct {
    name: [*c]const u8 = null,
    pattern: [*c]const u8 = null,
};

pub const SDL_GPUTransferBufferLocation = extern struct {
    transfer_buffer: ?*SDL_GPUTransferBuffer = null,
    offset: u32 = 0,
};

pub const SDL_GPUBufferRegion = extern struct {
    buffer: ?*SDL_GPUBuffer = null,
    offset: u32 = 0,
    size: u32 = 0,
};

pub const SDL_Surface = extern struct {
    flags: SDL_SurfaceFlags,
    format: SDL_PixelFormat,
    w: c_int,
    h: c_int,
    pitch: c_int,
    pixels: ?*anyopaque,
    refcount: c_int,
    reserved: ?*anyopaque,
};

pub const SDL_DisplayMode = extern struct {
    displayID: SDL_DisplayID,
    format: SDL_PixelFormat,
    w: c_int,
    h: c_int,
    pixel_density: f32,
    refresh_rate: f32,
    refresh_rate_numerator: c_int,
    refresh_rate_denominator: c_int,
    internal: ?*SDL_DisplayModeData,
};

pub const SDL_AudioSpec = extern struct {
    format: SDL_AudioFormat = 0,
    channels: c_int = 0,
    freq: c_int = 0,
};

// ---- GPU & render state structs ----

pub const SDL_GPUShaderCreateInfo = extern struct {
    code_size: usize = 0,
    code: [*c]const u8 = null,
    entrypoint: [*c]const u8 = null,
    format: SDL_GPUShaderFormat = 0,
    stage: SDL_GPUShaderStage = 0,
    num_samplers: u32 = 0,
    num_storage_textures: u32 = 0,
    num_storage_buffers: u32 = 0,
    num_uniform_buffers: u32 = 0,
    props: SDL_PropertiesID = 0,
};

pub const SDL_GPUBufferCreateInfo = extern struct {
    usage: SDL_GPUBufferUsageFlags = 0,
    size: u32 = 0,
    props: SDL_PropertiesID = 0,
};

pub const SDL_GPUTransferBufferCreateInfo = extern struct {
    usage: SDL_GPUTransferBufferUsage = 0,
    size: u32 = 0,
    props: SDL_PropertiesID = 0,
};

pub const SDL_GPURenderStateCreateInfo = extern struct {
    fragment_shader: ?*SDL_GPUShader = null,
    num_sampler_bindings: i32 = 0,
    sampler_bindings: ?*const SDL_GPUTextureSamplerBinding = null,
    num_storage_textures: i32 = 0,
    storage_textures: ?[*]const ?*SDL_GPUTexture = null,
    num_storage_buffers: i32 = 0,
    storage_buffers: ?[*]const ?*SDL_GPUBuffer = null,
    props: SDL_PropertiesID = 0,
};

// ---- Event structs & union ----

pub const SDL_CommonEvent = extern struct {
    type: u32 = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
};

pub const SDL_WindowEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    data1: i32 = 0,
    data2: i32 = 0,
};

pub const SDL_KeyboardEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    which: SDL_KeyboardID = 0,
    scancode: SDL_Scancode = 0,
    key: SDL_Keycode = 0,
    mod: SDL_Keymod = 0,
    raw: u16 = 0,
    down: bool = false,
    repeat: bool = false,
};

pub const SDL_TextEditingEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    text: [*c]const u8 = null,
    start: i32 = 0,
    length: i32 = 0,
};

pub const SDL_TextEditingCandidatesEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    candidates: [*c]const [*c]const u8 = null,
    num_candidates: i32 = 0,
    selected_candidate: i32 = 0,
    horizontal: bool = false,
    padding1: u8 = 0,
    padding2: u8 = 0,
    padding3: u8 = 0,
};

pub const SDL_TextInputEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    text: [*c]const u8 = null,
};

pub const SDL_MouseMotionEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    which: SDL_MouseID = 0,
    state: SDL_MouseButtonFlags = 0,
    x: f32 = 0,
    y: f32 = 0,
    xrel: f32 = 0,
    yrel: f32 = 0,
};

pub const SDL_MouseButtonEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    which: SDL_MouseID = 0,
    button: u8 = 0,
    down: bool = false,
    clicks: u8 = 0,
    padding: u8 = 0,
    x: f32 = 0,
    y: f32 = 0,
};

pub const SDL_MouseWheelEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    which: SDL_MouseID = 0,
    x: f32 = 0,
    y: f32 = 0,
    direction: SDL_MouseWheelDirection = 0,
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,
    integer_x: i32 = 0,
    integer_y: i32 = 0,
};

pub const SDL_PinchFingerEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    scale: f32 = 0,
    windowID: SDL_WindowID = 0,
};

pub const SDL_DropEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    x: f32 = 0,
    y: f32 = 0,
    source: [*c]const u8 = null,
    data: [*c]const u8 = null,
};

pub const SDL_RenderEvent = extern struct {
    type: SDL_EventType = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
};

pub const SDL_UserEvent = extern struct {
    type: u32 = 0,
    reserved: u32 = 0,
    timestamp: u64 = 0,
    windowID: SDL_WindowID = 0,
    code: i32 = 0,
    data1: ?*anyopaque = null,
    data2: ?*anyopaque = null,
};

pub const SDL_Event = extern union {
    type: u32,
    common: SDL_CommonEvent,
    window: SDL_WindowEvent,
    key: SDL_KeyboardEvent,
    edit: SDL_TextEditingEvent,
    edit_candidates: SDL_TextEditingCandidatesEvent,
    text: SDL_TextInputEvent,
    motion: SDL_MouseMotionEvent,
    button: SDL_MouseButtonEvent,
    wheel: SDL_MouseWheelEvent,
    pinch: SDL_PinchFingerEvent,
    render: SDL_RenderEvent,
    drop: SDL_DropEvent,
    user: SDL_UserEvent,
    padding: [128]u8,
};

comptime {
    std.debug.assert(@sizeOf(SDL_Event) == 128);
}

// ---- Constants ----

pub const SDL_INIT_AUDIO: SDL_InitFlags = 0x00000010;
pub const SDL_INIT_VIDEO: SDL_InitFlags = 0x00000020;

pub const SDL_WINDOW_FULLSCREEN: SDL_WindowFlags = 0x0000000000000001;
pub const SDL_WINDOW_OCCLUDED: SDL_WindowFlags = 0x0000000000000004;
pub const SDL_WINDOW_HIDDEN: SDL_WindowFlags = 0x0000000000000008;
pub const SDL_WINDOW_RESIZABLE: SDL_WindowFlags = 0x0000000000000020;
pub const SDL_WINDOW_MINIMIZED: SDL_WindowFlags = 0x0000000000000040;
pub const SDL_WINDOW_INPUT_FOCUS: SDL_WindowFlags = 0x0000000000000200;
pub const SDL_WINDOW_HIGH_PIXEL_DENSITY: SDL_WindowFlags = 0x0000000000002000;

pub const SDL_FLASH_CANCEL: SDL_FlashOperation = 0;
pub const SDL_FLASH_BRIEFLY: SDL_FlashOperation = 1;
pub const SDL_FLASH_UNTIL_FOCUSED: SDL_FlashOperation = 2;

pub const SDL_HITTEST_NORMAL: SDL_HitTestResult = 0;
pub const SDL_HITTEST_DRAGGABLE: SDL_HitTestResult = 1;

pub const SDL_HINT_DEFAULT: SDL_HintPriority = 0;
pub const SDL_HINT_NORMAL: SDL_HintPriority = 1;
pub const SDL_HINT_OVERRIDE: SDL_HintPriority = 2;

pub const SDL_HINT_IME_IMPLEMENTED_UI = "SDL_IME_IMPLEMENTED_UI";
pub const SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH = "SDL_MOUSE_FOCUS_CLICKTHROUGH";
pub const SDL_HINT_RENDER_DRIVER = "SDL_RENDER_DRIVER";
pub const SDL_HINT_VIDEO_DRIVER = "SDL_VIDEO_DRIVER";

pub const SDL_PROP_RENDERER_CREATE_NAME_STRING = "SDL.renderer.create.name";
pub const SDL_PROP_RENDERER_CREATE_WINDOW_POINTER = "SDL.renderer.create.window";
pub const SDL_PROP_RENDERER_CREATE_GPU_SHADERS_MSL_BOOLEAN = "SDL.renderer.create.gpu.shaders_msl";
pub const SDL_PROP_RENDERER_MAX_TEXTURE_SIZE_NUMBER = "SDL.renderer.max_texture_size";
pub const SDL_PROP_WINDOW_COCOA_WINDOW_POINTER = "SDL.window.cocoa.window";
pub const SDL_PROP_WINDOW_WIN32_HWND_POINTER = "SDL.window.win32.hwnd";

pub const SDL_BLENDMODE_NONE: SDL_BlendMode = 0x00000000;
pub const SDL_BLENDMODE_BLEND: SDL_BlendMode = 0x00000001;
pub const SDL_BLENDMODE_BLEND_PREMULTIPLIED: SDL_BlendMode = 0x00000010;

pub const SDL_PIXELFORMAT_ABGR8888: SDL_PixelFormat = 0x16762004;
pub const SDL_PIXELFORMAT_RGBA8888: SDL_PixelFormat = 0x16462004;
pub const SDL_PIXELFORMAT_RGBA32: SDL_PixelFormat =
    if (builtin.cpu.arch.endian() == .big) SDL_PIXELFORMAT_RGBA8888 else SDL_PIXELFORMAT_ABGR8888;

pub const SDL_TEXTUREACCESS_STATIC: SDL_TextureAccess = 0;
pub const SDL_TEXTUREACCESS_STREAMING: SDL_TextureAccess = 1;
pub const SDL_TEXTUREACCESS_TARGET: SDL_TextureAccess = 2;

pub const SDL_SCALEMODE_INVALID: SDL_ScaleMode = -1;
pub const SDL_SCALEMODE_NEAREST: SDL_ScaleMode = 0;
pub const SDL_SCALEMODE_LINEAR: SDL_ScaleMode = 1;

pub const SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ: SDL_GPUBufferUsageFlags = 1 << 3;
pub const SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD: SDL_GPUTransferBufferUsage = 0;
pub const SDL_GPU_SHADERSTAGE_VERTEX: SDL_GPUShaderStage = 0;
pub const SDL_GPU_SHADERSTAGE_FRAGMENT: SDL_GPUShaderStage = 1;
pub const SDL_GPU_SHADERFORMAT_MSL: SDL_GPUShaderFormat = 1 << 4;

pub const SDL_AUDIO_F32LE: SDL_AudioFormat = 0x8120;
pub const SDL_AUDIO_F32BE: SDL_AudioFormat = 0x9120;
pub const SDL_AUDIO_F32: SDL_AudioFormat =
    if (builtin.cpu.arch.endian() == .big) SDL_AUDIO_F32BE else SDL_AUDIO_F32LE;
pub const SDL_AUDIO_DEVICE_DEFAULT_RECORDING: SDL_AudioDeviceID = 0xFFFFFFFE;

pub const SDL_BUTTON_LEFT: u8 = 1;
pub const SDL_BUTTON_MIDDLE: u8 = 2;
pub const SDL_BUTTON_RIGHT: u8 = 3;
pub const SDL_BUTTON_X1: u8 = 4;
pub const SDL_BUTTON_X2: u8 = 5;
pub const SDL_BUTTON_LMASK: SDL_MouseButtonFlags = 1 << (SDL_BUTTON_LEFT - 1);
pub const SDL_MOUSEWHEEL_NORMAL: SDL_MouseWheelDirection = 0;
pub const SDL_MOUSEWHEEL_FLIPPED: SDL_MouseWheelDirection = 1;

pub const SDL_SYSTEM_CURSOR_DEFAULT: SDL_SystemCursor = 0;
pub const SDL_SYSTEM_CURSOR_TEXT: SDL_SystemCursor = 1;
pub const SDL_SYSTEM_CURSOR_WAIT: SDL_SystemCursor = 2;
pub const SDL_SYSTEM_CURSOR_CROSSHAIR: SDL_SystemCursor = 3;
pub const SDL_SYSTEM_CURSOR_PROGRESS: SDL_SystemCursor = 4;
pub const SDL_SYSTEM_CURSOR_NWSE_RESIZE: SDL_SystemCursor = 5;
pub const SDL_SYSTEM_CURSOR_NESW_RESIZE: SDL_SystemCursor = 6;
pub const SDL_SYSTEM_CURSOR_EW_RESIZE: SDL_SystemCursor = 7;
pub const SDL_SYSTEM_CURSOR_NS_RESIZE: SDL_SystemCursor = 8;
pub const SDL_SYSTEM_CURSOR_MOVE: SDL_SystemCursor = 9;
pub const SDL_SYSTEM_CURSOR_NOT_ALLOWED: SDL_SystemCursor = 10;
pub const SDL_SYSTEM_CURSOR_POINTER: SDL_SystemCursor = 11;

// Event types
pub const SDL_EVENT_FIRST: SDL_EventType = 0;
pub const SDL_EVENT_QUIT: SDL_EventType = 0x100;
pub const SDL_EVENT_WINDOW_SHOWN: SDL_EventType = 0x202;
pub const SDL_EVENT_WINDOW_HIDDEN: SDL_EventType = 0x203;
pub const SDL_EVENT_WINDOW_EXPOSED: SDL_EventType = 0x204;
pub const SDL_EVENT_WINDOW_MOVED: SDL_EventType = 0x205;
pub const SDL_EVENT_WINDOW_RESIZED: SDL_EventType = 0x206;
pub const SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED: SDL_EventType = 0x207;
pub const SDL_EVENT_WINDOW_METAL_VIEW_RESIZED: SDL_EventType = 0x208;
pub const SDL_EVENT_WINDOW_MINIMIZED: SDL_EventType = 0x209;
pub const SDL_EVENT_WINDOW_MAXIMIZED: SDL_EventType = 0x20A;
pub const SDL_EVENT_WINDOW_RESTORED: SDL_EventType = 0x20B;
pub const SDL_EVENT_WINDOW_MOUSE_ENTER: SDL_EventType = 0x20C;
pub const SDL_EVENT_WINDOW_MOUSE_LEAVE: SDL_EventType = 0x20D;
pub const SDL_EVENT_WINDOW_FOCUS_GAINED: SDL_EventType = 0x20E;
pub const SDL_EVENT_WINDOW_FOCUS_LOST: SDL_EventType = 0x20F;
pub const SDL_EVENT_WINDOW_CLOSE_REQUESTED: SDL_EventType = 0x210;
pub const SDL_EVENT_WINDOW_HIT_TEST: SDL_EventType = 0x211;
pub const SDL_EVENT_WINDOW_ICCPROF_CHANGED: SDL_EventType = 0x212;
pub const SDL_EVENT_WINDOW_DISPLAY_CHANGED: SDL_EventType = 0x213;
pub const SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED: SDL_EventType = 0x214;
pub const SDL_EVENT_WINDOW_SAFE_AREA_CHANGED: SDL_EventType = 0x215;
pub const SDL_EVENT_WINDOW_OCCLUDED: SDL_EventType = 0x216;
pub const SDL_EVENT_WINDOW_ENTER_FULLSCREEN: SDL_EventType = 0x217;
pub const SDL_EVENT_WINDOW_LEAVE_FULLSCREEN: SDL_EventType = 0x218;
pub const SDL_EVENT_WINDOW_DESTROYED: SDL_EventType = 0x219;
pub const SDL_EVENT_WINDOW_HDR_STATE_CHANGED: SDL_EventType = 0x21A;
pub const SDL_EVENT_WINDOW_FIRST: SDL_EventType = SDL_EVENT_WINDOW_SHOWN;
pub const SDL_EVENT_WINDOW_LAST: SDL_EventType = SDL_EVENT_WINDOW_HDR_STATE_CHANGED;
pub const SDL_EVENT_KEY_DOWN: SDL_EventType = 0x300;
pub const SDL_EVENT_KEY_UP: SDL_EventType = 0x301;
pub const SDL_EVENT_TEXT_EDITING: SDL_EventType = 0x302;
pub const SDL_EVENT_TEXT_INPUT: SDL_EventType = 0x303;
pub const SDL_EVENT_TEXT_EDITING_CANDIDATES: SDL_EventType = 0x307;
pub const SDL_EVENT_MOUSE_MOTION: SDL_EventType = 0x400;
pub const SDL_EVENT_MOUSE_BUTTON_DOWN: SDL_EventType = 0x401;
pub const SDL_EVENT_MOUSE_BUTTON_UP: SDL_EventType = 0x402;
pub const SDL_EVENT_MOUSE_WHEEL: SDL_EventType = 0x403;
pub const SDL_EVENT_PINCH_BEGIN: SDL_EventType = 0x710;
pub const SDL_EVENT_PINCH_UPDATE: SDL_EventType = 0x711;
pub const SDL_EVENT_PINCH_END: SDL_EventType = 0x712;
pub const SDL_EVENT_DROP_FILE: SDL_EventType = 0x1000;
pub const SDL_EVENT_DROP_TEXT: SDL_EventType = 0x1001;
pub const SDL_EVENT_DROP_BEGIN: SDL_EventType = 0x1002;
pub const SDL_EVENT_DROP_COMPLETE: SDL_EventType = 0x1003;
pub const SDL_EVENT_DROP_POSITION: SDL_EventType = 0x1004;
pub const SDL_EVENT_RENDER_TARGETS_RESET: SDL_EventType = 0x2000;
pub const SDL_EVENT_RENDER_DEVICE_RESET: SDL_EventType = 0x2001;
pub const SDL_EVENT_RENDER_DEVICE_LOST: SDL_EventType = 0x2002;
pub const SDL_EVENT_USER: SDL_EventType = 0x8000;
pub const SDL_EVENT_LAST: SDL_EventType = 0xFFFF;

// Keycodes & keymods
pub const SDLK_SCANCODE_MASK: SDL_Keycode = 1 << 30;
pub const SDLK_RETURN: SDL_Keycode = 0x0000000d;
pub const SDLK_ESCAPE: SDL_Keycode = 0x0000001b;
pub const SDLK_BACKSPACE: SDL_Keycode = 0x00000008;
pub const SDLK_TAB: SDL_Keycode = 0x00000009;
pub const SDLK_A: SDL_Keycode = 0x00000061;
pub const SDLK_D: SDL_Keycode = 0x00000064;
pub const SDLK_DELETE: SDL_Keycode = 0x0000007f;
pub const SDLK_CAPSLOCK: SDL_Keycode = 0x40000039;
pub const SDLK_F1: SDL_Keycode = 0x4000003a;
pub const SDLK_F2: SDL_Keycode = 0x4000003b;
pub const SDLK_F3: SDL_Keycode = 0x4000003c;
pub const SDLK_F4: SDL_Keycode = 0x4000003d;
pub const SDLK_F5: SDL_Keycode = 0x4000003e;
pub const SDLK_F6: SDL_Keycode = 0x4000003f;
pub const SDLK_F7: SDL_Keycode = 0x40000040;
pub const SDLK_F8: SDL_Keycode = 0x40000041;
pub const SDLK_F9: SDL_Keycode = 0x40000042;
pub const SDLK_F10: SDL_Keycode = 0x40000043;
pub const SDLK_F11: SDL_Keycode = 0x40000044;
pub const SDLK_F12: SDL_Keycode = 0x40000045;
pub const SDLK_INSERT: SDL_Keycode = 0x40000049;
pub const SDLK_HOME: SDL_Keycode = 0x4000004a;
pub const SDLK_PAGEUP: SDL_Keycode = 0x4000004b;
pub const SDLK_END: SDL_Keycode = 0x4000004d;
pub const SDLK_PAGEDOWN: SDL_Keycode = 0x4000004e;
pub const SDLK_RIGHT: SDL_Keycode = 0x4000004f;
pub const SDLK_LEFT: SDL_Keycode = 0x40000050;
pub const SDLK_DOWN: SDL_Keycode = 0x40000051;
pub const SDLK_UP: SDL_Keycode = 0x40000052;
pub const SDLK_KP_ENTER: SDL_Keycode = 0x40000058;
pub const SDLK_LCTRL: SDL_Keycode = 0x400000e0;
pub const SDLK_LSHIFT: SDL_Keycode = 0x400000e1;
pub const SDLK_LGUI: SDL_Keycode = 0x400000e3;
pub const SDLK_RCTRL: SDL_Keycode = 0x400000e4;
pub const SDLK_RSHIFT: SDL_Keycode = 0x400000e5;
pub const SDLK_RGUI: SDL_Keycode = 0x400000e7;

pub const SDL_KMOD_NONE: SDL_Keymod = 0x0000;
pub const SDL_KMOD_LSHIFT: SDL_Keymod = 0x0001;
pub const SDL_KMOD_RSHIFT: SDL_Keymod = 0x0002;
pub const SDL_KMOD_LCTRL: SDL_Keymod = 0x0040;
pub const SDL_KMOD_RCTRL: SDL_Keymod = 0x0080;
pub const SDL_KMOD_LALT: SDL_Keymod = 0x0100;
pub const SDL_KMOD_RALT: SDL_Keymod = 0x0200;
pub const SDL_KMOD_LGUI: SDL_Keymod = 0x0400;
pub const SDL_KMOD_RGUI: SDL_Keymod = 0x0800;
pub const SDL_KMOD_CTRL: SDL_Keymod = SDL_KMOD_LCTRL | SDL_KMOD_RCTRL;
pub const SDL_KMOD_SHIFT: SDL_Keymod = SDL_KMOD_LSHIFT | SDL_KMOD_RSHIFT;
pub const SDL_KMOD_ALT: SDL_Keymod = SDL_KMOD_LALT | SDL_KMOD_RALT;
pub const SDL_KMOD_GUI: SDL_Keymod = SDL_KMOD_LGUI | SDL_KMOD_RGUI;

// ---- SDL3 C functions ----

pub extern "c" fn SDL_Init(flags: SDL_InitFlags) bool;
pub extern "c" fn SDL_InitSubSystem(flags: SDL_InitFlags) bool;
pub extern "c" fn SDL_QuitSubSystem(flags: SDL_InitFlags) void;
pub extern "c" fn SDL_Quit() void;
pub extern "c" fn SDL_RunOnMainThread(
    callback: SDL_MainThreadCallback,
    userdata: ?*anyopaque,
    wait_complete: bool,
) bool;

pub extern "c" fn SDL_GetError() [*:0]const u8;
pub extern "c" fn SDL_SetError(fmt: [*:0]const u8, ...) bool;
pub extern "c" fn SDL_free(mem: ?*anyopaque) void;
pub extern "c" fn SDL_strdup(str: [*:0]const u8) [*c]u8;
pub extern "c" fn SDL_OpenURL(url: [*:0]const u8) bool;
pub extern "c" fn SDL_GetTicks() u64;
pub extern "c" fn SDL_Delay(ms: u32) void;

pub extern "c" fn SDL_SetHint(name: [*:0]const u8, value: [*:0]const u8) bool;
pub extern "c" fn SDL_SetHintWithPriority(
    name: [*:0]const u8,
    value: [*:0]const u8,
    priority: SDL_HintPriority,
) bool;
pub extern "c" fn SDL_GetHint(name: [*:0]const u8) ?[*:0]const u8;

pub extern "c" fn SDL_CreateProperties() SDL_PropertiesID;
pub extern "c" fn SDL_DestroyProperties(props: SDL_PropertiesID) void;
pub extern "c" fn SDL_SetPointerProperty(
    props: SDL_PropertiesID,
    name: [*:0]const u8,
    value: ?*anyopaque,
) bool;
pub extern "c" fn SDL_SetStringProperty(
    props: SDL_PropertiesID,
    name: [*:0]const u8,
    value: ?[*:0]const u8,
) bool;
pub extern "c" fn SDL_SetNumberProperty(
    props: SDL_PropertiesID,
    name: [*:0]const u8,
    value: i64,
) bool;
pub extern "c" fn SDL_SetBooleanProperty(
    props: SDL_PropertiesID,
    name: [*:0]const u8,
    value: bool,
) bool;
pub extern "c" fn SDL_GetPointerProperty(
    props: SDL_PropertiesID,
    name: [*:0]const u8,
    default_value: ?*anyopaque,
) ?*anyopaque;
pub extern "c" fn SDL_GetNumberProperty(
    props: SDL_PropertiesID,
    name: [*:0]const u8,
    default_value: i64,
) i64;

pub extern "c" fn SDL_CreateWindow(
    title: [*:0]const u8,
    w: c_int,
    h: c_int,
    flags: SDL_WindowFlags,
) ?*SDL_Window;
pub extern "c" fn SDL_DestroyWindow(window: ?*SDL_Window) void;
pub extern "c" fn SDL_ShowWindow(window: *SDL_Window) bool;
pub extern "c" fn SDL_HideWindow(window: *SDL_Window) bool;
pub extern "c" fn SDL_GetWindowID(window: *SDL_Window) SDL_WindowID;
pub extern "c" fn SDL_GetWindowFromID(id: SDL_WindowID) ?*SDL_Window;
pub extern "c" fn SDL_GetWindowFlags(window: *SDL_Window) SDL_WindowFlags;
pub const SDL_PowerState = c_int;
pub const SDL_POWERSTATE_ERROR: SDL_PowerState = -1;
pub const SDL_POWERSTATE_UNKNOWN: SDL_PowerState = 0;
pub const SDL_POWERSTATE_ON_BATTERY: SDL_PowerState = 1;
pub const SDL_POWERSTATE_NO_BATTERY: SDL_PowerState = 2;
pub const SDL_POWERSTATE_CHARGING: SDL_PowerState = 3;
pub const SDL_POWERSTATE_CHARGED: SDL_PowerState = 4;
pub extern "c" fn SDL_GetPowerInfo(seconds: ?*c_int, percent: ?*c_int) SDL_PowerState;
pub extern "c" fn SDL_GetWindowProperties(window: *SDL_Window) SDL_PropertiesID;
pub extern "c" fn SDL_GetWindowSize(window: *SDL_Window, w: ?*c_int, h: ?*c_int) bool;
pub extern "c" fn SDL_GetWindowSizeInPixels(window: *SDL_Window, w: ?*c_int, h: ?*c_int) bool;
pub extern "c" fn SDL_GetWindowPosition(window: *SDL_Window, x: ?*c_int, y: ?*c_int) bool;
pub extern "c" fn SDL_SetWindowTitle(window: ?*SDL_Window, title: [*:0]const u8) bool;
pub extern "c" fn SDL_SetWindowSize(window: *SDL_Window, w: c_int, h: c_int) bool;
pub extern "c" fn SDL_SetWindowPosition(window: *SDL_Window, x: c_int, y: c_int) bool;
pub extern "c" fn SDL_SetWindowFocusable(window: *SDL_Window, focusable: bool) bool;
pub extern "c" fn SDL_SetWindowHitTest(
    window: *SDL_Window,
    callback: SDL_HitTest,
    callback_data: ?*anyopaque,
) bool;
pub extern "c" fn SDL_GetWindowDisplayScale(window: *SDL_Window) f32;
pub extern "c" fn SDL_GetDisplayForWindow(window: *SDL_Window) SDL_DisplayID;
pub extern "c" fn SDL_GetPrimaryDisplay() SDL_DisplayID;
pub extern "c" fn SDL_GetCurrentDisplayMode(displayID: SDL_DisplayID) [*c]const SDL_DisplayMode;
pub extern "c" fn SDL_FlashWindow(window: *SDL_Window, operation: SDL_FlashOperation) bool;

pub extern "c" fn SDL_CreateRenderer(window: *SDL_Window, name: ?[*:0]const u8) ?*SDL_Renderer;
pub extern "c" fn SDL_CreateRendererWithProperties(props: SDL_PropertiesID) ?*SDL_Renderer;
pub extern "c" fn SDL_CreateSoftwareRenderer(surface: *SDL_Surface) ?*SDL_Renderer;
pub extern "c" fn SDL_DestroyRenderer(renderer: ?*SDL_Renderer) void;
pub extern "c" fn SDL_GetRendererProperties(renderer: *SDL_Renderer) SDL_PropertiesID;
pub extern "c" fn SDL_GetCurrentRenderOutputSize(
    renderer: *SDL_Renderer,
    w: ?*c_int,
    h: ?*c_int,
) bool;
pub extern "c" fn SDL_GetRenderMetalLayer(renderer: *SDL_Renderer) ?*anyopaque;
pub extern "c" fn SDL_GetRenderTarget(renderer: *SDL_Renderer) ?*SDL_Texture;
pub extern "c" fn SDL_SetRenderTarget(renderer: *SDL_Renderer, texture: ?*SDL_Texture) bool;
pub extern "c" fn SDL_SetRenderDrawBlendMode(
    renderer: *SDL_Renderer,
    blendMode: SDL_BlendMode,
) bool;
pub extern "c" fn SDL_RenderClipEnabled(renderer: *SDL_Renderer) bool;
pub extern "c" fn SDL_GetRenderClipRect(renderer: *SDL_Renderer, rect: *SDL_Rect) bool;
pub extern "c" fn SDL_SetRenderClipRect(renderer: ?*SDL_Renderer, rect: ?*const SDL_Rect) bool;
pub extern "c" fn SDL_SetRenderScale(renderer: ?*SDL_Renderer, scaleX: f32, scaleY: f32) bool;
pub extern "c" fn SDL_SetRenderDrawColor(
    renderer: ?*SDL_Renderer,
    r: u8,
    g: u8,
    b: u8,
    a: u8,
) bool;
pub extern "c" fn SDL_RenderClear(renderer: ?*SDL_Renderer) bool;
pub extern "c" fn SDL_RenderFillRect(renderer: ?*SDL_Renderer, rect: ?*const SDL_FRect) bool;
/// The SDL built-in 8x8 debug font: the perf HUD draws with it (no atlas, no allocation).
pub extern "c" fn SDL_RenderDebugText(
    renderer: ?*SDL_Renderer,
    x: f32,
    y: f32,
    str: [*:0]const u8,
) bool;
pub extern "c" fn SDL_RenderTexture(
    renderer: ?*SDL_Renderer,
    texture: ?*SDL_Texture,
    srcrect: ?*const SDL_FRect,
    dstrect: ?*const SDL_FRect,
) bool;
pub extern "c" fn SDL_RenderGeometry(
    renderer: ?*SDL_Renderer,
    texture: ?*SDL_Texture,
    vertices: [*c]const SDL_Vertex,
    num_vertices: c_int,
    indices: [*c]const c_int,
    num_indices: c_int,
) bool;
pub extern "c" fn SDL_SetGPURenderState(
    renderer: ?*SDL_Renderer,
    state: ?*SDL_GPURenderState,
) bool;
pub extern "c" fn SDL_RenderReadPixels(
    renderer: *SDL_Renderer,
    rect: ?*const SDL_Rect,
) ?*SDL_Surface;
pub extern "c" fn SDL_FlushRenderer(renderer: *SDL_Renderer) bool;
pub extern "c" fn SDL_RenderPresent(renderer: *SDL_Renderer) bool;
pub extern "c" fn SDL_SetRenderVSync(renderer: *SDL_Renderer, vsync: c_int) bool;
pub extern "c" fn SDL_GetRenderVSync(renderer: *SDL_Renderer, vsync: *c_int) bool;

pub extern "c" fn SDL_CreateTexture(
    renderer: *SDL_Renderer,
    format: SDL_PixelFormat,
    access: SDL_TextureAccess,
    w: c_int,
    h: c_int,
) ?*SDL_Texture;
pub extern "c" fn SDL_DestroyTexture(texture: ?*SDL_Texture) void;
pub extern "c" fn SDL_SetTextureColorMod(
    texture: ?*SDL_Texture,
    r: u8,
    g: u8,
    b: u8,
) bool;
pub extern "c" fn SDL_SetTextureAlphaMod(texture: ?*SDL_Texture, alpha: u8) bool;
pub extern "c" fn SDL_SetTextureBlendMode(
    texture: ?*SDL_Texture,
    blendMode: SDL_BlendMode,
) bool;
pub extern "c" fn SDL_SetTextureScaleMode(
    texture: ?*SDL_Texture,
    scaleMode: SDL_ScaleMode,
) bool;
pub extern "c" fn SDL_LockTexture(
    texture: ?*SDL_Texture,
    rect: ?*const SDL_Rect,
    pixels: *?*anyopaque,
    pitch: *c_int,
) bool;
pub extern "c" fn SDL_UnlockTexture(texture: ?*SDL_Texture) void;
pub extern "c" fn SDL_UpdateTexture(
    texture: ?*SDL_Texture,
    rect: ?*const SDL_Rect,
    pixels: ?*const anyopaque,
    pitch: c_int,
) bool;

pub extern "c" fn SDL_CreateSurface(
    width: c_int,
    height: c_int,
    format: SDL_PixelFormat,
) ?*SDL_Surface;
pub extern "c" fn SDL_ConvertSurface(
    surface: *SDL_Surface,
    format: SDL_PixelFormat,
) ?*SDL_Surface;
pub extern "c" fn SDL_DestroySurface(surface: ?*SDL_Surface) void;
pub extern "c" fn SDL_LockSurface(surface: *SDL_Surface) bool;
pub extern "c" fn SDL_UnlockSurface(surface: *SDL_Surface) void;

pub extern "c" fn SDL_CreateSystemCursor(id: SDL_SystemCursor) ?*SDL_Cursor;
pub extern "c" fn SDL_SetCursor(cursor: ?*SDL_Cursor) bool;
pub extern "c" fn SDL_DestroyCursor(cursor: ?*SDL_Cursor) void;

pub extern "c" fn SDL_GetGPURendererDevice(renderer: *SDL_Renderer) ?*SDL_GPUDevice;
pub extern "c" fn SDL_GetGPUShaderFormats(device: *SDL_GPUDevice) SDL_GPUShaderFormat;
pub extern "c" fn SDL_CreateGPUShader(
    device: *SDL_GPUDevice,
    createinfo: *const SDL_GPUShaderCreateInfo,
) ?*SDL_GPUShader;
pub extern "c" fn SDL_ReleaseGPUShader(device: *SDL_GPUDevice, shader: ?*SDL_GPUShader) void;
pub extern "c" fn SDL_CreateGPUBuffer(
    device: *SDL_GPUDevice,
    createinfo: *const SDL_GPUBufferCreateInfo,
) ?*SDL_GPUBuffer;
pub extern "c" fn SDL_ReleaseGPUBuffer(device: *SDL_GPUDevice, buffer: ?*SDL_GPUBuffer) void;
pub extern "c" fn SDL_CreateGPUTransferBuffer(
    device: *SDL_GPUDevice,
    createinfo: *const SDL_GPUTransferBufferCreateInfo,
) ?*SDL_GPUTransferBuffer;
pub extern "c" fn SDL_ReleaseGPUTransferBuffer(
    device: *SDL_GPUDevice,
    transfer_buffer: ?*SDL_GPUTransferBuffer,
) void;
pub extern "c" fn SDL_MapGPUTransferBuffer(
    device: ?*SDL_GPUDevice,
    transfer_buffer: ?*SDL_GPUTransferBuffer,
    cycle: bool,
) ?*anyopaque;
pub extern "c" fn SDL_UnmapGPUTransferBuffer(
    device: ?*SDL_GPUDevice,
    transfer_buffer: ?*SDL_GPUTransferBuffer,
) void;
pub extern "c" fn SDL_AcquireGPUCommandBuffer(device: ?*SDL_GPUDevice) ?*SDL_GPUCommandBuffer;
pub extern "c" fn SDL_BeginGPUCopyPass(command_buffer: ?*SDL_GPUCommandBuffer) ?*SDL_GPUCopyPass;
pub extern "c" fn SDL_UploadToGPUBuffer(
    copy_pass: ?*SDL_GPUCopyPass,
    source: *const SDL_GPUTransferBufferLocation,
    destination: *const SDL_GPUBufferRegion,
    cycle: bool,
) void;
pub extern "c" fn SDL_EndGPUCopyPass(copy_pass: ?*SDL_GPUCopyPass) void;
pub extern "c" fn SDL_SubmitGPUCommandBuffer(command_buffer: ?*SDL_GPUCommandBuffer) bool;
pub extern "c" fn SDL_CreateGPURenderState(
    renderer: *SDL_Renderer,
    createinfo: *const SDL_GPURenderStateCreateInfo,
) ?*SDL_GPURenderState;
pub extern "c" fn SDL_DestroyGPURenderState(state: ?*SDL_GPURenderState) void;

pub extern "c" fn SDL_PumpEvents() void;
pub extern "c" fn SDL_PollEvent(event: ?*SDL_Event) bool;
pub extern "c" fn SDL_WaitEvent(event: ?*SDL_Event) bool;
pub extern "c" fn SDL_WaitEventTimeout(event: ?*SDL_Event, timeoutMS: i32) bool;
pub extern "c" fn SDL_HasEvent(type: u32) bool;
pub extern "c" fn SDL_FlushEvents(minType: u32, maxType: u32) void;
pub extern "c" fn SDL_PushEvent(event: *SDL_Event) bool;
pub extern "c" fn SDL_RegisterEvents(numevents: c_int) u32;
pub extern "c" fn SDL_AddEventWatch(filter: SDL_EventFilter, userdata: ?*anyopaque) bool;
pub extern "c" fn SDL_RemoveEventWatch(filter: SDL_EventFilter, userdata: ?*anyopaque) void;

pub extern "c" fn SDL_HasClipboardText() bool;
pub extern "c" fn SDL_GetClipboardText() [*c]u8;
pub extern "c" fn SDL_SetClipboardText(text: [*:0]const u8) bool;
pub extern "c" fn SDL_HasClipboardData(mime_type: [*:0]const u8) bool;
pub extern "c" fn SDL_GetClipboardData(mime_type: [*:0]const u8, size: *usize) ?*anyopaque;
pub extern "c" fn SDL_GetModState() SDL_Keymod;
pub extern "c" fn SDL_StartTextInput(window: ?*SDL_Window) bool;
pub extern "c" fn SDL_StopTextInput(window: ?*SDL_Window) bool;
pub extern "c" fn SDL_SetTextInputArea(
    window: ?*SDL_Window,
    rect: ?*const SDL_Rect,
    cursor: c_int,
) bool;
pub extern "c" fn SDL_ShowOpenFileDialog(
    callback: SDL_DialogFileCallback,
    userdata: ?*anyopaque,
    window: ?*SDL_Window,
    filters: [*c]const SDL_DialogFileFilter,
    nfilters: c_int,
    default_location: ?[*:0]const u8,
    allow_many: bool,
) void;
pub extern "c" fn SDL_ShowOpenFolderDialog(
    callback: SDL_DialogFileCallback,
    userdata: ?*anyopaque,
    window: ?*SDL_Window,
    default_location: ?[*:0]const u8,
    allow_many: bool,
) void;

pub extern "c" fn SDL_GetAudioRecordingDevices(count: ?*c_int) [*c]SDL_AudioDeviceID;
pub extern "c" fn SDL_GetAudioDeviceName(instance_id: SDL_AudioDeviceID) ?[*:0]const u8;
pub extern "c" fn SDL_OpenAudioDeviceStream(
    devid: SDL_AudioDeviceID,
    spec: ?*const SDL_AudioSpec,
    callback: SDL_AudioStreamCallback,
    userdata: ?*anyopaque,
) ?*SDL_AudioStream;
pub extern "c" fn SDL_ResumeAudioStreamDevice(stream: *SDL_AudioStream) bool;
pub extern "c" fn SDL_GetAudioStreamData(
    stream: *SDL_AudioStream,
    buf: *anyopaque,
    len: c_int,
) c_int;
pub extern "c" fn SDL_DestroyAudioStream(stream: ?*SDL_AudioStream) void;

pub extern "c" fn SDL_LoadObject(sofile: [*:0]const u8) ?*SDL_SharedObject;
pub extern "c" fn SDL_LoadFunction(
    handle: *SDL_SharedObject,
    name: [*:0]const u8,
) SDL_FunctionPointer;
pub extern "c" fn SDL_UnloadObject(handle: ?*SDL_SharedObject) void;

// ---- Sherpa-ONNX offline recognizer C-ABI types ----

pub const SherpaOnnxOfflineRecognizer = opaque {};
pub const SherpaOnnxOfflineStream = opaque {};

pub const SherpaOnnxFeatureConfig = extern struct {
    sample_rate: i32,
    feature_dim: i32,
};

pub const SherpaOnnxOfflineCtcFstDecoderConfig = extern struct {
    graph: [*c]const u8,
    max_active: i32,
};

pub const SherpaOnnxHomophoneReplacerConfig = extern struct {
    dict_dir: [*c]const u8,
    lexicon: [*c]const u8,
    rule_fsts: [*c]const u8,
};

pub const SherpaOnnxOfflineTransducerModelConfig = extern struct {
    encoder: [*c]const u8,
    decoder: [*c]const u8,
    joiner: [*c]const u8,
};

pub const SherpaOnnxOfflineParaformerModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineNemoEncDecCtcModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineWhisperModelConfig = extern struct {
    encoder: [*c]const u8,
    decoder: [*c]const u8,
    language: [*c]const u8,
    task: [*c]const u8,
    tail_paddings: i32,
    enable_token_timestamps: i32,
    enable_segment_timestamps: i32,
};

pub const SherpaOnnxOfflineCanaryModelConfig = extern struct {
    encoder: [*c]const u8,
    decoder: [*c]const u8,
    src_lang: [*c]const u8,
    tgt_lang: [*c]const u8,
    use_pnc: i32,
};

pub const SherpaOnnxOfflineCohereTranscribeModelConfig = extern struct {
    encoder: [*c]const u8,
    decoder: [*c]const u8,
    language: [*c]const u8,
    use_punct: i32,
    use_itn: i32,
};

pub const SherpaOnnxOfflineFireRedAsrModelConfig = extern struct {
    encoder: [*c]const u8,
    decoder: [*c]const u8,
};

pub const SherpaOnnxOfflineFireRedAsrCtcModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineMoonshineModelConfig = extern struct {
    preprocessor: [*c]const u8,
    encoder: [*c]const u8,
    uncached_decoder: [*c]const u8,
    cached_decoder: [*c]const u8,
    merged_decoder: [*c]const u8,
};

pub const SherpaOnnxOfflineTdnnModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineLMConfig = extern struct {
    model: [*c]const u8,
    scale: f32,
};

pub const SherpaOnnxOfflineSenseVoiceModelConfig = extern struct {
    model: [*c]const u8,
    language: [*c]const u8,
    use_itn: i32,
};

pub const SherpaOnnxOfflineDolphinModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineZipformerCtcModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineWenetCtcModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineOmnilingualAsrCtcModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineFunASRNanoModelConfig = extern struct {
    encoder_adaptor: [*c]const u8,
    llm: [*c]const u8,
    embedding: [*c]const u8,
    tokenizer: [*c]const u8,
    system_prompt: [*c]const u8,
    user_prompt: [*c]const u8,
    max_new_tokens: i32,
    temperature: f32,
    top_p: f32,
    seed: i32,
    language: [*c]const u8,
    itn: i32,
    hotwords: [*c]const u8,
};

pub const SherpaOnnxOfflineQwen3ASRModelConfig = extern struct {
    conv_frontend: [*c]const u8,
    encoder: [*c]const u8,
    decoder: [*c]const u8,
    tokenizer: [*c]const u8,
    max_total_len: i32,
    max_new_tokens: i32,
    temperature: f32,
    top_p: f32,
    seed: i32,
    hotwords: [*c]const u8,
};

pub const SherpaOnnxOfflineMedAsrCtcModelConfig = extern struct {
    model: [*c]const u8,
};

pub const SherpaOnnxOfflineModelConfig = extern struct {
    transducer: SherpaOnnxOfflineTransducerModelConfig,
    paraformer: SherpaOnnxOfflineParaformerModelConfig,
    nemo_ctc: SherpaOnnxOfflineNemoEncDecCtcModelConfig,
    whisper: SherpaOnnxOfflineWhisperModelConfig,
    tdnn: SherpaOnnxOfflineTdnnModelConfig,
    tokens: [*c]const u8,
    num_threads: i32,
    debug: i32,
    provider: [*c]const u8,
    model_type: [*c]const u8,
    modeling_unit: [*c]const u8,
    bpe_vocab: [*c]const u8,
    telespeech_ctc: [*c]const u8,
    sense_voice: SherpaOnnxOfflineSenseVoiceModelConfig,
    moonshine: SherpaOnnxOfflineMoonshineModelConfig,
    fire_red_asr: SherpaOnnxOfflineFireRedAsrModelConfig,
    dolphin: SherpaOnnxOfflineDolphinModelConfig,
    zipformer_ctc: SherpaOnnxOfflineZipformerCtcModelConfig,
    canary: SherpaOnnxOfflineCanaryModelConfig,
    wenet_ctc: SherpaOnnxOfflineWenetCtcModelConfig,
    omnilingual: SherpaOnnxOfflineOmnilingualAsrCtcModelConfig,
    medasr: SherpaOnnxOfflineMedAsrCtcModelConfig,
    funasr_nano: SherpaOnnxOfflineFunASRNanoModelConfig,
    fire_red_asr_ctc: SherpaOnnxOfflineFireRedAsrCtcModelConfig,
    qwen3_asr: SherpaOnnxOfflineQwen3ASRModelConfig,
    cohere_transcribe: SherpaOnnxOfflineCohereTranscribeModelConfig,
};

pub const SherpaOnnxOfflineRecognizerConfig = extern struct {
    feat_config: SherpaOnnxFeatureConfig,
    model_config: SherpaOnnxOfflineModelConfig,
    lm_config: SherpaOnnxOfflineLMConfig,
    decoding_method: [*c]const u8,
    max_active_paths: i32,
    hotwords_file: [*c]const u8,
    hotwords_score: f32,
    rule_fsts: [*c]const u8,
    rule_fars: [*c]const u8,
    blank_penalty: f32,
    hr: SherpaOnnxHomophoneReplacerConfig,
    ctc_fst_decoder_config: SherpaOnnxOfflineCtcFstDecoderConfig,
};

pub const SherpaOnnxOfflineRecognizerResult = extern struct {
    text: [*c]const u8,
    timestamps: [*c]f32,
    count: i32,
    tokens: [*c]const u8,
    tokens_arr: [*c]const [*c]const u8,
    json: [*c]const u8,
    lang: [*c]const u8,
    emotion: [*c]const u8,
    event: [*c]const u8,
    durations: [*c]f32,
    ys_log_probs: [*c]f32,
    segment_timestamps: [*c]const f32,
    segment_durations: [*c]const f32,
    segment_texts: [*c]const u8,
    segment_texts_arr: [*c]const [*c]const u8,
    segment_count: i32,
};

pub extern "c" fn SherpaOnnxGetVersionStr() [*c]const u8;
pub extern "c" fn SherpaOnnxCreateOfflineRecognizer(
    config: ?*const SherpaOnnxOfflineRecognizerConfig,
) ?*const SherpaOnnxOfflineRecognizer;
pub extern "c" fn SherpaOnnxDestroyOfflineRecognizer(
    recognizer: ?*const SherpaOnnxOfflineRecognizer,
) void;
pub extern "c" fn SherpaOnnxCreateOfflineStream(
    recognizer: ?*const SherpaOnnxOfflineRecognizer,
) ?*const SherpaOnnxOfflineStream;
pub extern "c" fn SherpaOnnxDestroyOfflineStream(
    stream: ?*const SherpaOnnxOfflineStream,
) void;
pub extern "c" fn SherpaOnnxAcceptWaveformOffline(
    stream: ?*const SherpaOnnxOfflineStream,
    sample_rate: i32,
    samples: [*c]const f32,
    n: i32,
) void;
pub extern "c" fn SherpaOnnxDecodeOfflineStream(
    recognizer: ?*const SherpaOnnxOfflineRecognizer,
    stream: ?*const SherpaOnnxOfflineStream,
) void;
pub extern "c" fn SherpaOnnxGetOfflineStreamResult(
    stream: ?*const SherpaOnnxOfflineStream,
) [*c]const SherpaOnnxOfflineRecognizerResult;
pub extern "c" fn SherpaOnnxDestroyOfflineRecognizerResult(
    r: [*c]const SherpaOnnxOfflineRecognizerResult,
) void;
