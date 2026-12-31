#pragma once
#import <UIKit/UIKit.h>
@protocol MTLDevice;
UIView *gemmetal_newView(CGRect frame, id<MTLDevice> device); // main thread
void gemmetal_setWindow(UIView *view, void *window);                            // Pd locked
void gemmetal_draw(void *window, int width, int height);
void gemmetal_touch(void *window, int finger, int state, int x, int y);
