// Backend internals shared between GemGL.mm, FTFont.mm and gemmetalwindow.mm
#pragma once
void gemgl_reset(void);                          // new window: forget all state
extern "C" {
void gemgl_glRasterPos4f(float x, float y, float z, float w);
void gemgl_drawAtRaster(const void *rgba, int w, int h, float dx, float dy, bool tint);
}

