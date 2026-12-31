// Threads: the patch runs on the audio thread, UIKit and GLKView drawing on the main thread. Everything that
// touches Pd or the EAGLContext holds sys_lock(). create/destroy/render never wait for the main thread:
// it may itself be waiting for the Pd lock.
#include "Gem/GemConfig.h"
#include "gemglkwindow.h"
#include "GemGLES.h"
#include "GemGLKView.h"
#include "GemPd.h"
#import <OpenGLES/EAGL.h>

static __weak UIView *s_host;
void gemglk_setHostView(UIView *view)
{
  s_host = view;
}

// GemGLKView.mm -> here, on the main thread with Pd locked
void gemglk_draw(void *window, unsigned framebuffer, int width, int height)
{
  static_cast<gemglkwindow *>(window)->draw(framebuffer, width, height);
}
void gemglk_touch(void *window, int finger, int state, int x, int y)
{
  static_cast<gemglkwindow *>(window)->touch(finger, state, x, y);
}

class gemglkwindow::PIMPL
{
public:
  EAGLContext *context = nil;
  UIView *view = nil;     // created and used on the main thread only
  int width = 0, height = 0;
  static gemglkwindow *s_open;
};
gemglkwindow *gemglkwindow::PIMPL::s_open = nullptr;

CPPEXTERN_NEW(gemglkwindow);

gemglkwindow::gemglkwindow(void) : m_pimpl(new PIMPL) {}
gemglkwindow::~gemglkwindow(void)
{
  destroy();
  delete m_pimpl;
}

bool gemglkwindow::create(void)
{
  if(PIMPL::s_open) { // the GL state in GemGLES.mm is for one context
    error("window already made!");
    return false;
  }
  m_pimpl->context = [[EAGLContext alloc] initWithAPI:kEAGLRenderingAPIOpenGLES3];
  if(!m_pimpl->context) {
    error("unable to create an OpenGL ES 3 context");
    return false;
  }
  PIMPL::s_open = this;
  gemgl_reset();
  if(!makeCurrent() || !createGemWindow()) {
    destroy();
    return false;
  }

  EAGLContext *context = m_pimpl->context;
  bool multisample = m_fsaa > 0;
  [EAGLContext setCurrentContext:nil]; // this may be the audio thread; drawing happens on the main one
  dispatch_async(dispatch_get_main_queue(), ^{
    UIView *host = s_host;
    if(!host) {
      NSLog(@"GEM: no host view, call gemglk_setHostView() first");
      return;
    }
    UIView *view = gemglk_newView(host.bounds, context, multisample);
    sys_lock();
    bool alive = PIMPL::s_open == this && m_pimpl->context == context; // or destroyed in the meantime
    if(alive) {
      gemglk_setWindow(view, this);
      m_pimpl->view = view;
    }
    sys_unlock();
    if(alive) {
      [host addSubview:view];
    }
  });
  return true;
}
void gemglkwindow::createMess(const std::string &) { create(); }

void gemglkwindow::destroy(void)
{
  if(PIMPL::s_open != this) {
    return;
  }
  makeCurrent();
  destroyGemWindow();
  UIView *view = m_pimpl->view;
  gemglk_setWindow(view, nullptr);
  m_pimpl->view = nil;
  m_pimpl->context = nil;
  m_pimpl->width = m_pimpl->height = 0;
  PIMPL::s_open = nullptr;
  [EAGLContext setCurrentContext:nil];
  if(view) {
    dispatch_async(dispatch_get_main_queue(), ^{ [view removeFromSuperview]; });
  }
  info("window", "closed");
}

bool gemglkwindow::makeCurrent(void)
{
  return m_pimpl->context && [EAGLContext setCurrentContext:m_pimpl->context];
}

// [gemwin]'s metro asks for a frame: have UIKit draw one at the next screen refresh
void gemglkwindow::render(void)
{
  UIView *view = m_pimpl->view;
  if(view) {
    dispatch_async(dispatch_get_main_queue(), ^{ [view setNeedsDisplay]; });
  }
}

void gemglkwindow::draw(unsigned framebuffer, int width, int height)
{
  gemgl_setDefaultFramebuffer(framebuffer);
  if(width != m_pimpl->width || height != m_pimpl->height) {
    m_pimpl->width = m_width = width;
    m_pimpl->height = m_height = height;
    dimension(width, height);
    framebuffersize(width, height);
  }
  GemWindow::render();
}

void gemglkwindow::touch(int finger, int state, int x, int y)
{
  motion(finger, x, y);
  if(state >= 0) {
    button(finger, 0, state);
  }
}

void gemglkwindow::obj_setupCallback(t_class *) {}
