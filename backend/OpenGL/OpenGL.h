/* Gem includes this on __APPLE__. There is no CGL on iOS; these keep Gem and QuartzCore's CAOpenGLLayer.h compiling. */
#pragma once
typedef struct _CGLContextObject *CGLContextObj;
typedef struct _CGLPixelFormatObject *CGLPixelFormatObj;
#ifdef __cplusplus
typedef int GemCGLint;
enum { kCGLCPGPUVertexProcessing, kCGLCPGPUFragmentProcessing };
static inline CGLContextObj CGLGetCurrentContext(void) { return 0; }
static inline int CGLGetParameter(CGLContextObj, int, GemCGLint *v) { *v = 1; return 0; } /* always the GPU */
#endif
