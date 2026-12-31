#pragma once
#include "Base/GemWindow.h"

// [gemmetalwindow]: Gem's output window on iOS, an MTKView inside the app's host view.
class GEM_EXPORT gemmetalwindow : public GemWindow
{
  CPPEXTERN_HEADER(gemmetalwindow, GemWindow);
public:
  gemmetalwindow(void);
  // called by the view on the main thread, with Pd locked
  void draw(int width, int height);
  void touch(int finger, int state, int x, int y); // state: 1 down, 0 up, -1 moved
private:
  virtual ~gemmetalwindow(void);
  virtual bool create(void);
  virtual void createMess(const std::string &);
  virtual void destroy(void);
  virtual bool makeCurrent(void);
  virtual void swapBuffers(void) {} // the view presents when draw() returns
  virtual void render(void);
  virtual void dimensionsMess(unsigned int, unsigned int) {} // the host view decides
  class PIMPL;
  PIMPL *m_pimpl;
};
