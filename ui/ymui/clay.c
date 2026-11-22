// Clay's implementation in one translation unit (clay.h comes from the dependency pinned in
// build.zig.zon). The sizes and offsets below let a test check the Zig declarations of
// ui/ymui/clay.zig against the C ones.
#define CLAY_IMPLEMENTATION
#include "clay.h"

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
