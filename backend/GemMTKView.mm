// The view that [gemmetalwindow] draws into, on demand.
#import <MetalKit/MetalKit.h>
#include "GemMTKView.h"
#include "MetalFrame.h"
#include "m_pd.h"

@interface GemMTKView : MTKView
@property (nonatomic, assign) void *window_; // guarded by sys_lock(); NULL once the window is destroyed
@end

@implementation GemMTKView {
  NSMutableArray *_fingers; // index = Gem device id
}
- (void)drawRect:(CGRect)rect
{
  id<MTLTexture> screen = nil;
  const CGSize size = self.drawableSize;
  sys_lock();
  if(self.window_ && size.width >= 1 && size.height >= 1) {
    gemmetal_draw(self.window_, int(size.width), int(size.height));
    screen = mtlScreen();
  }
  sys_unlock();
  // waits when the GPU is behind, so not while Pd is locked
  MTLRenderPassDescriptor *to = screen ? self.currentRenderPassDescriptor : nil;
  if(to && self.currentDrawable) {
    mtlPresent(screen, to, self.currentDrawable);
  }
}
- (void)send:(NSSet<UITouch *> *)touches state:(int)state
{
  _fingers = _fingers ?: [NSMutableArray array];
  sys_lock();
  for(UITouch *t in touches) {
    NSUInteger i = [_fingers indexOfObject:t];
    if(i == NSNotFound) {
      i = [_fingers indexOfObject:NSNull.null];
      if(i == NSNotFound) {
        i = _fingers.count;
        [_fingers addObject:t];
      } else {
        _fingers[i] = t;
      }
    }
    CGPoint p = [t locationInView:self];
    if(self.window_) { // in pixels, like the "dimen" message
      gemmetal_touch(self.window_, int(i), state, int(p.x * self.contentScaleFactor), int(p.y * self.contentScaleFactor));
    }
    if(state == 0) {
      _fingers[i] = NSNull.null;
    }
  }
  sys_unlock();
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self send:t state:1]; }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self send:t state:-1]; }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self send:t state:0]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self send:t state:0]; }
@end

UIView *gemmetal_newView(CGRect frame, id<MTLDevice> device)
{
  GemMTKView *view = [[GemMTKView alloc] initWithFrame:frame device:device];
  view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  view.paused = YES;                // draw when [gemwin]'s metro says so,
  view.enableSetNeedsDisplay = YES; // not at the screen's rate
  view.multipleTouchEnabled = YES;
  return view;
}
void gemmetal_setWindow(UIView *view, void *window)
{
  static_cast<GemMTKView *>(view).window_ = window;
}
