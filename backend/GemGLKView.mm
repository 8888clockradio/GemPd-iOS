// The GLKView that [gemglkwindow] draws into. A file of its own: GLKit's ES headers and Gem's glew.h don't mix.
#import <GLKit/GLKit.h>
#import <OpenGLES/ES3/gl.h>
#include "GemGLKView.h"
#include "m_pd.h"

@interface GemGLKView : GLKView
@property (nonatomic, assign) void *window_; // guarded by sys_lock(); NULL once the window is destroyed
@end

@implementation GemGLKView {
  NSMutableArray *_fingers; // index = Gem device id
}
- (void)drawRect:(CGRect)rect
{
  [self bindDrawable];
  GLint fbo = 0;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fbo);
  sys_lock();
  if(self.window_) {
    gemglk_draw(self.window_, fbo, int(self.drawableWidth), int(self.drawableHeight));
  }
  sys_unlock();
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
      gemglk_touch(self.window_, int(i), state, int(p.x * self.contentScaleFactor), int(p.y * self.contentScaleFactor));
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

UIView *gemglk_newView(CGRect frame, EAGLContext *context, bool multisample)
{
  GemGLKView *view = [[GemGLKView alloc] initWithFrame:frame context:context];
  view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  view.drawableColorFormat = GLKViewDrawableColorFormatRGBA8888;
  view.drawableDepthFormat = GLKViewDrawableDepthFormat24;
  view.drawableStencilFormat = GLKViewDrawableStencilFormat8;
  view.drawableMultisample = multisample ? GLKViewDrawableMultisample4X : GLKViewDrawableMultisampleNone;
  view.multipleTouchEnabled = YES;
  return view;
}
void gemglk_setWindow(UIView *view, void *window)
{
  static_cast<GemGLKView *>(view).window_ = window;
}
