// Draw the analytic shadow inside SDL's active Metal render pass.
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

void *ym_toast_pipeline(void *layer_ptr, const char *source, bool texture_target) {
    @autoreleasepool {
        CAMetalLayer *layer = (__bridge CAMetalLayer *)layer_ptr;
        NSError *error = nil;
        id<MTLDevice> device = layer.device;
        id<MTLLibrary> library = [device newLibraryWithSource:@(source) options:nil error:&error];
        if (!library) {
            NSLog(@"Toast shader: %@", error);
            return NULL;
        }
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        id<MTLFunction> vertex = [library newFunctionWithName:@"toast_vertex"];
        id<MTLFunction> fragment = [library newFunctionWithName:@"toast_fragment"];
        desc.vertexFunction = vertex;
        desc.fragmentFunction = fragment;
        [vertex release];
        [fragment release];
        MTLRenderPipelineColorAttachmentDescriptor *color = desc.colorAttachments[0];
        color.pixelFormat = texture_target ? MTLPixelFormatRGBA8Unorm : layer.pixelFormat;
        color.blendingEnabled = YES;
        color.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        color.sourceAlphaBlendFactor = MTLBlendFactorOne;
        color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTLRenderPipelineState> pipeline =
            [device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pipeline) NSLog(@"Toast shader pipeline: %@", error);
        [desc release];
        [library release];
        return (__bridge void *)pipeline;
    }
}

void ym_toast_pipeline_release(void *pipeline) {
    [(__bridge id<MTLRenderPipelineState>)pipeline release];
}

void ym_toast_draw(void *encoder_ptr, void *pipeline_ptr, const unsigned rect[4],
                   const float uniforms[12]) {
    id<MTLRenderCommandEncoder> encoder = (__bridge id<MTLRenderCommandEncoder>)encoder_ptr;
    [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)pipeline_ptr];
    [encoder setViewport:(MTLViewport){rect[0], rect[1], rect[2], rect[3], 0, 1}];
    [encoder setScissorRect:(MTLScissorRect){rect[0], rect[1], rect[2], rect[3]}];
    [encoder setFragmentBytes:uniforms length:12 * sizeof(float) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}
