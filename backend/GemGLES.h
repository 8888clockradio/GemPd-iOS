// Backend internals shared between GemGLES.mm, FTFont.mm and gemglkwindow.mm
#pragma once
void gemgl_reset(void);                          // new context: forget all emulated state
void gemgl_setDefaultFramebuffer(unsigned fbo);  // the GLKView's framebuffer
extern "C" {
void gemgl_glRasterPos4f(float x, float y, float z, float w);
void gemgl_drawAtRaster(const void *rgba, int w, int h, float dx, float dy, bool tint);
}

