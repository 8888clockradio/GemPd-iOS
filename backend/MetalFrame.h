// Between MetalGL.mm and the window
#pragma once
#import <Metal/Metal.h>
id<MTLDevice> mtlDevice(void);
void mtlBeginFrame(int width, int height, bool multisample); // Pd locked
void mtlEndFrame(void);
id<MTLTexture> mtlScreen(void); // the last frame, or nil; Pd locked
void mtlPresent(id<MTLTexture> screen, MTLRenderPassDescriptor *to, id<MTLDrawable> drawable); // main thread
