// Fills Gem's GLEWContext: advertises what the Metal backend can do and wires up the extension functions.
#include "Gem/GemGL.h"
#include "MetalGL.h"
#include "m_pd.h"

extern "C" {
#include "gemgl_vars.inc"

void gemgl_unsupported(const char *name)
{
  pd_error(0, "GEM: %s is not available on iOS (ignored)", name);
}

// implemented in GemGL.mm
void gemglx_ActiveTexture(GLenum);
void gemglx_ClientActiveTexture(GLenum);
void gemglx_MultiTexCoord2f(GLenum, GLfloat, GLfloat);
void gemglx_MultiTexCoord4f(GLenum, GLfloat, GLfloat, GLfloat, GLfloat);

GLenum GLEWAPIENTRY glewContextInit(GLEWContext *c)
{
#define GEMGL_ENTRY(field, fun) field = reinterpret_cast<decltype(field)>(fun);
#include "gemgl_table.inc"
  GEMGL_ENTRY(__glewActiveTexture, gemglx_ActiveTexture)
  GEMGL_ENTRY(__glewActiveTextureARB, gemglx_ActiveTexture)
  GEMGL_ENTRY(__glewClientActiveTexture, gemglx_ClientActiveTexture)
  GEMGL_ENTRY(__glewClientActiveTextureARB, gemglx_ClientActiveTexture)
  GEMGL_ENTRY(__glewMultiTexCoord2f, gemglx_MultiTexCoord2f)
  GEMGL_ENTRY(__glewMultiTexCoord2fARB, gemglx_MultiTexCoord2f)
  GEMGL_ENTRY(__glewMultiTexCoord4f, gemglx_MultiTexCoord4f)
  GEMGL_ENTRY(__glewMultiTexCoord4fARB, gemglx_MultiTexCoord4f)
#undef GEMGL_ENTRY

  c->__GLEW_VERSION_1_1 = c->__GLEW_VERSION_1_2 = c->__GLEW_VERSION_1_3 = GL_TRUE;
  c->__GLEW_VERSION_1_4 = c->__GLEW_VERSION_1_5 = c->__GLEW_VERSION_2_0 = GL_TRUE;
  c->__GLEW_ARB_multitexture = c->__GLEW_ARB_vertex_buffer_object = GL_TRUE;
  c->__GLEW_ARB_framebuffer_object = c->__GLEW_EXT_framebuffer_object = GL_TRUE;
  c->__GLEW_EXT_texture_object = c->__GLEW_EXT_texture_edge_clamp = GL_TRUE;
  return GLEW_OK;
}

const GLubyte *GLEWAPIENTRY glewGetString(GLenum name)
{
  return reinterpret_cast<const GLubyte *>(name == GLEW_VERSION ? "Metal" : "");
}
const GLubyte *GLEWAPIENTRY glewGetErrorString(GLenum)
{
  return reinterpret_cast<const GLubyte *>("No error");
}
}
