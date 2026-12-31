// Fills Gem's GLEWContext on iOS: advertises what the ES3/GLKit backend can do and wires up the entry points.
#include "Gem/GemGL.h"
#include "m_pd.h"
#include <dlfcn.h>

extern "C" {
#include "gemgl_vars.inc"

void gemgl_unsupported(const char *name)
{
  pd_error(0, "GEM: %s is not available on iOS (ignored)", name);
}

// wrappers in GemGLES.mm
void gemglx_ActiveTexture(GLenum);
void gemglx_ClientActiveTexture(GLenum);
void gemglx_MultiTexCoord2f(GLenum, GLfloat, GLfloat);
void gemglx_MultiTexCoord4f(GLenum, GLfloat, GLfloat, GLfloat, GLfloat);
void gemglx_BindFramebuffer(GLenum, GLuint);
void gemglx_FramebufferTexture2D(GLenum, GLenum, GLenum, GLuint, GLint);
void gemglx_ShaderSource(GLuint, GLsizei, const GLchar *const *, const GLint *);
void gemglx_LinkProgram(GLuint);
void gemglx_UseProgram(GLuint);

GLenum GLEWAPIENTRY glewContextInit(GLEWContext *c)
{
  void *es = dlopen("/System/Library/Frameworks/OpenGLES.framework/OpenGLES", RTLD_LAZY);
  if(!es) {
    return GLEW_ERROR_NO_GL_VERSION;
  }
#define GEMGL_ENTRY(field, name) field = reinterpret_cast<decltype(field)>(dlsym(es, name));
#include "gemgl_table.inc"
#define WRAP(field, fun) field = reinterpret_cast<decltype(field)>(fun);
  WRAP(__glewActiveTexture, gemglx_ActiveTexture)
  WRAP(__glewActiveTextureARB, gemglx_ActiveTexture)
  WRAP(__glewClientActiveTexture, gemglx_ClientActiveTexture)
  WRAP(__glewClientActiveTextureARB, gemglx_ClientActiveTexture)
  WRAP(__glewMultiTexCoord2f, gemglx_MultiTexCoord2f)
  WRAP(__glewMultiTexCoord2fARB, gemglx_MultiTexCoord2f)
  WRAP(__glewMultiTexCoord4f, gemglx_MultiTexCoord4f)
  WRAP(__glewMultiTexCoord4fARB, gemglx_MultiTexCoord4f)
  WRAP(__glewBindFramebuffer, gemglx_BindFramebuffer)
  WRAP(__glewBindFramebufferEXT, gemglx_BindFramebuffer)
  WRAP(__glewFramebufferTexture2D, gemglx_FramebufferTexture2D)
  WRAP(__glewFramebufferTexture2DEXT, gemglx_FramebufferTexture2D)
  WRAP(__glewBindTextureEXT, glBindTexture)
  WRAP(__glewShaderSource, gemglx_ShaderSource)
  WRAP(__glewLinkProgram, gemglx_LinkProgram)
  WRAP(__glewUseProgram, gemglx_UseProgram)
#undef WRAP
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
  return reinterpret_cast<const GLubyte *>(name == GLEW_VERSION ? "GLES3/GLKit" : "");
}
const GLubyte *GLEWAPIENTRY glewGetErrorString(GLenum error)
{
  return reinterpret_cast<const GLubyte *>(error == GLEW_OK ? "No error" : "OpenGLES unavailable");
}
}
