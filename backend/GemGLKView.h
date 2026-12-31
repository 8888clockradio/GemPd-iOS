#pragma once
#import <UIKit/UIKit.h>
@class EAGLContext;
UIView *gemglk_newView(CGRect frame, EAGLContext *context, bool multisample); // main thread
void gemglk_setWindow(UIView *view, void *window);                            // Pd locked
void gemglk_draw(void *window, unsigned framebuffer, int width, int height);
void gemglk_touch(void *window, int finger, int state, int x, int y);
