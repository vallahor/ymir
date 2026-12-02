// Clay's implementation in one translation unit (clay.h comes from the dependency pinned in
// build.zig.zon). The sizes and offsets below let a test check the Zig declarations of
// ui/ymui/clay.zig against the C ones.
#define CLAY_IMPLEMENTATION
#include "clay.h"

// Keep the natural and minimum sizes of an empty replay slot. Its parent uses
// both when it fits and shrinks the row during layout.
void ymui_clay_intrinsic(uint32_t id, Clay_Dimensions sizes[2], bool restore) {
    Clay_LayoutElement *row = Clay__GetHashMapItem(id)->layoutElement;
    if (!row) return;
    if (restore) {
        row->dimensions = sizes[0];
        row->minDimensions = sizes[1];
    } else {
        sizes[0] = row->dimensions;
        sizes[1] = row->minDimensions;
    }
}

// Text nodes receive a Clay id instead of our element id. Keep the actual id for hit
// tests and inspection, including text that has no visible render commands.
uint32_t ymui_open_text(Clay_String text, Clay_TextElementConfig config) {
    Clay_Context *ctx = Clay_GetCurrentContext();
    int32_t before = ctx->layoutElements.length;
    Clay__OpenTextElement(text, config);
    if (ctx->layoutElements.length == before) return 0;
    return ctx->layoutElements.internalArray[before].id;
}

// Clay keeps 100 clip (scroll container) records, from the last frame and this one, and
// stops the layout with an internal error past them. ymui clips each truncated row, so a
// full sidebar with the settings window passes 100. Give each element of two frames a
// record, in the same arena, before the first frame.
size_t ymui_clay_clips_bytes(int32_t capacity) {
    return (size_t)capacity * sizeof(Clay__ScrollContainerDataInternal) + 64;
}

bool ymui_clay_clips_capacity(int32_t capacity) {
    Clay_Context *ctx = Clay_GetCurrentContext();
    Clay_Arena *arena = &ctx->internalArena;
    // Drop the per-frame arrays, take the records, then lay the per-frame arrays out again.
    arena->nextAllocation = ctx->arenaResetOffset;
    Clay__ScrollContainerDataInternalArray clips =
        Clay__ScrollContainerDataInternalArray_Allocate_Arena(capacity, arena);
    if (!clips.internalArray) return false;
    ctx->scrollContainerDatas = clips;
    ctx->arenaResetOffset = arena->nextAllocation;
    Clay__InitializeEphemeralMemory(ctx);
    return true;
}

const uint32_t ymui_clay_layout[] = {
    sizeof(Clay_String),
    sizeof(Clay_ElementId),
    sizeof(Clay_SizingAxis),
    sizeof(Clay_LayoutConfig),
    sizeof(Clay_TextElementConfig),
    sizeof(Clay_FloatingElementConfig),
    sizeof(Clay_TransitionElementConfig),
    sizeof(Clay_ElementDeclaration),
    sizeof(Clay_RenderData),
    sizeof(Clay_RenderCommand),
    sizeof(Clay_RenderCommandArray),
    sizeof(Clay_ElementData),
    sizeof(Clay_ErrorData),
    sizeof(Clay_ErrorHandler),
    offsetof(Clay_ElementDeclaration, clip),
    offsetof(Clay_ElementDeclaration, transition),
    offsetof(Clay_ElementDeclaration, userData),
    offsetof(Clay_RenderCommand, userData),
    offsetof(Clay_RenderCommand, commandType),
    offsetof(Clay_TextElementConfig, wrapMode),
};
