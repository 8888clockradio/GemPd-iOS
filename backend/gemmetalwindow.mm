// Threads: the patch runs on the audio thread, UIKit and drawing on the main thread. Everything that
// touches Pd or the GL state holds sys_lock(). create/destroy/render never wait for the main thread:
// it may itself be waiting for the Pd lock.
#include "Gem/GemConfig.h"
#include "gemmetalwindow.h"
#include "GemGL.h"
#include "GemMTKView.h"
#include "GemPd.h"
#include "MetalFrame.h"

static __weak UIView *s_host;
void gemmetal_setHostView(UIView *view)
{
  s_host = view;
}

// GemMTKView.mm -> here, on the main thread with Pd locked
void gemmetal_draw(void *window, int width, int height)
{
  static_cast<gemmetalwindow *>(window)->draw(width, height);
}
void gemmetal_touch(void *window, int finger, int state, int x, int y)
{
  static_cast<gemmetalwindow *>(window)->touch(finger, state, x, y);
}

class gemmetalwindow::PIMPL
{
public:
  UIView *view = nil;     // created and used on the main thread only
  int width = 0, height = 0;
  static gemmetalwindow *s_open;
  static int s_serial;    // tells a window from one that was destroyed before its view was made
};
gemmetalwindow *gemmetalwindow::PIMPL::s_open = nullptr;
int gemmetalwindow::PIMPL::s_serial = 0;

CPPEXTERN_NEW(gemmetalwindow);

gemmetalwindow::gemmetalwindow(void) : m_pimpl(new PIMPL) {}
gemmetalwindow::~gemmetalwindow(void)
{
  destroy();
  delete m_pimpl;
}

bool gemmetalwindow::create(void)
{
  if(PIMPL::s_open) { // the GL state in GemGL.mm is for one window
    error("window already made!");
    return false;
  }
  if(!mtlDevice()) {
    error("Metal is not available");
    return false;
  }
  PIMPL::s_open = this;
  gemgl_reset();
  if(!makeCurrent() || !createGemWindow()) {
    destroy();
    return false;
  }

  const int serial = ++PIMPL::s_serial;
  dispatch_async(dispatch_get_main_queue(), ^{
    UIView *host = s_host;
    if(!host) {
      NSLog(@"GEM: no host view, call gemmetal_setHostView() first");
      return;
    }
    UIView *view = gemmetal_newView(host.bounds, mtlDevice());
    sys_lock();
    bool alive = PIMPL::s_open == this && PIMPL::s_serial == serial; // or destroyed in the meantime
    if(alive) {
      gemmetal_setWindow(view, this);
      m_pimpl->view = view;
    }
    sys_unlock();
    if(alive) {
      [host addSubview:view];
    }
  });
  return true;
}
void gemmetalwindow::createMess(const std::string &) { create(); }

void gemmetalwindow::destroy(void)
{
  if(PIMPL::s_open != this) {
    return;
  }
  destroyGemWindow();
  UIView *view = m_pimpl->view;
  gemmetal_setWindow(view, nullptr);
  m_pimpl->view = nil;
  PIMPL::s_serial++;
  m_pimpl->width = m_pimpl->height = 0;
  PIMPL::s_open = nullptr;
  if(view) {
    dispatch_async(dispatch_get_main_queue(), ^{ [view removeFromSuperview]; });
  }
  info("window", "closed");
}

bool gemmetalwindow::makeCurrent(void)
{
  return PIMPL::s_open == this;
}

// [gemwin]'s metro asks for a frame: have UIKit draw one at the next screen refresh
void gemmetalwindow::render(void)
{
  UIView *view = m_pimpl->view;
  if(view) {
    dispatch_async(dispatch_get_main_queue(), ^{ [view setNeedsDisplay]; });
  }
}

void gemmetalwindow::draw(int width, int height)
{
  if(width != m_pimpl->width || height != m_pimpl->height) {
    m_pimpl->width = m_width = width;
    m_pimpl->height = m_height = height;
    dimension(width, height);
    framebuffersize(width, height);
    render(); // the patch learns the size at Pd's next tick: draw then
    return;
  }
  mtlBeginFrame(width, height, m_fsaa > 0);
  GemWindow::render();
  mtlEndFrame();
}

void gemmetalwindow::touch(int finger, int state, int x, int y)
{
  motion(finger, x, y);
  if(state >= 0) {
    button(finger, 0, state);
  }
}

void gemmetalwindow::obj_setupCallback(t_class *) {}
