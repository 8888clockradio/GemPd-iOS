#pragma once
#include "Base/GemWindow.h"

// [gemglkwindow]: Gem's output window on iOS, a GLKView inside the app's host view.
class GEM_EXPORT gemglkwindow : public GemWindow
{
  CPPEXTERN_HEADER(gemglkwindow, GemWindow);
public:
  gemglkwindow(void);
  // called by the GLKView on the main thread, with Pd locked
  void draw(unsigned framebuffer, int width, int height);
  void touch(int finger, int state, int x, int y); // state: 1 down, 0 up, -1 moved
private:
  virtual ~gemglkwindow(void);
  virtual bool create(void);
  virtual void createMess(const std::string &);
  virtual void destroy(void);
  virtual bool makeCurrent(void);
  virtual void swapBuffers(void) {} // GLKView presents when draw() returns
  virtual void render(void);
  virtual void dimensionsMess(unsigned int, unsigned int) {} // the host view decides
  class PIMPL;
  PIMPL *m_pimpl;
};
