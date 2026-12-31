// The part of OpenGL that is not fixed-function (textures, buffers, framebuffers, shaders, draw state), on Metal.
// mglFoo has the signature of glFoo; gen_gl.py points Gem's extension functions at the ones declared here.
#pragma once
#include <cstddef>
#include "GemMath.h"
#include "gemgl_const.h"

typedef unsigned int GLenum, GLbitfield, GLuint;
typedef int GLint, GLsizei;
typedef unsigned char GLboolean, GLubyte;
typedef signed char GLbyte;
typedef short GLshort;
typedef unsigned short GLushort;
typedef float GLfloat, GLclampf;
typedef double GLdouble, GLclampd;
typedef char GLchar;
typedef ptrdiff_t GLintptr, GLsizeiptr;

// GemState-function state, handed to every shader. Mirrors struct Gem in GLSL.mm.
struct GemLight {
  Vec4 ambient = {{0, 0, 0, 1}}, diffuse = {{0, 0, 0, 1}}, specular = {{0, 0, 0, 1}};
  Vec4 position = {{0, 0, 1, 0}}, halfVector = {{0, 0, 1, 0}}; // eye space, like GL keeps it
  Vec3 spotDirection = {{0, 0, -1}};
  float pad0 = 0;
  float spotExponent = 0, spotCutoff = 180, spotCosCutoff = -1, constant = 1, linear = 0, quadratic = 0, on = 0, pad1 = 0;
};
struct GemMaterial {
  Vec4 emission = {{0, 0, 0, 1}}, ambient = {{.2f, .2f, .2f, 1}}, diffuse = {{.8f, .8f, .8f, 1}}, specular = {{0, 0, 0, 1}};
  float shininess = 0, pad[3] = {};
};
struct GemFog {
  Vec4 color = {{0, 0, 0, 0}};
  float density = 1, start = 0, end = 1, scale = 1;
};
struct GemState {
  Mat4 mvp, mv, proj, normal, texM[2];
  Vec4 viewport;
  Vec4 modelAmbient;
  GemMaterial material;
  GemFog fog;
  GemLight light[8];
  int lighting, colorMaterial, twoSided, fogMode; // fogMode: 0 off, 1 linear, 2 exp, 3 exp2
  int tex[2], env[2];                             // env: 0 modulate, 1 replace, 2 decal, 3 add
  int alphaFunc;                                  // 0 off, else GL_NEVER.. counted from 1
  float alphaRef, lineWidth, pointSize;
};
static_assert(sizeof(GemLight) == 128 && sizeof(GemMaterial) == 80 && sizeof(GemState) == 6 * 64 + 32 + 80 + 32 + 8 * 128 + 48, "must match GLSL.mm");
enum { ATTR_VERTEX, ATTR_NORMAL, ATTR_COLOR, ATTR_TEX0, ATTR_TEX1 }; // then a program's own (GEM_ATTRIBS in GLSL.h)

// frames; Pd must be locked
void mtlReset(void); // forget all objects and state
void mtlBeginFrame(int width, int height, bool multisample);
void mtlEndFrame(void);

// Draw n vertices (idx: vertex numbers, or null for first..first+n) with points, lines or triangles of any kind.
// Reads f.tex etc.; lineWidth and viewport are filled in here.
void mtlDraw(GLenum mode, GLint first, GLsizei n, const GLuint *idx, GemState f);
// tightly packed RGBA8 or half-float RGBA; data may be null
void mtlTexImage(GLsizei w, GLsizei h, bool half, bool alpha, const void *data);
void mtlTexSubImage(GLint x, GLint y, GLsizei w, GLsizei h, bool half, const void *data);
bool mtlTexReady(int unit);

extern "C" {
void gemgl_unsupported(const char *name);

void mglEnable(GLenum), mglDisable(GLenum);
GLboolean mglIsEnabled(GLenum);
void mglViewport(GLint, GLint, GLsizei, GLsizei), mglScissor(GLint, GLint, GLsizei, GLsizei);
void mglClear(GLbitfield), mglClearColor(GLfloat, GLfloat, GLfloat, GLfloat), mglClearDepthf(GLfloat), mglClearStencil(GLint);
void mglBlendFunc(GLenum, GLenum), mglBlendFuncSeparate(GLenum, GLenum, GLenum, GLenum), mglBlendEquation(GLenum);
void mglColorMask(GLboolean, GLboolean, GLboolean, GLboolean), mglDepthMask(GLboolean), mglDepthFunc(GLenum), mglDepthRangef(GLfloat, GLfloat);
void mglCullFace(GLenum), mglFrontFace(GLenum), mglLineWidth(GLfloat), mglPolygonOffset(GLfloat, GLfloat);
void mglStencilFunc(GLenum, GLint, GLuint), mglStencilOp(GLenum, GLenum, GLenum), mglStencilMask(GLuint);
void mglFlush(void), mglFinish(void);
void mglGetIntegerv(GLenum, GLint *), mglGetFloatv(GLenum, GLfloat *), mglGetBooleanv(GLenum, GLboolean *);
const GLubyte *mglGetString(GLenum);
GLenum mglGetError(void);

void mglActiveTexture(GLenum), mglBindTexture(GLenum, GLuint);
void mglGenTextures(GLsizei, GLuint *), mglDeleteTextures(GLsizei, const GLuint *);
GLboolean mglIsTexture(GLuint);
void mglTexParameteri(GLenum, GLenum, GLint), mglGenerateMipmap(GLenum);
void mglCopyTexImage2D(GLenum, GLint, GLenum, GLint, GLint, GLsizei, GLsizei, GLint);
void mglCopyTexSubImage2D(GLenum, GLint, GLint, GLint, GLint, GLint, GLsizei, GLsizei);
void mglReadPixels(GLint, GLint, GLsizei, GLsizei, GLenum, GLenum, void *); // always writes RGBA bytes

void mglGenBuffers(GLsizei, GLuint *), mglDeleteBuffers(GLsizei, const GLuint *), mglBindBuffer(GLenum, GLuint);
void mglBufferData(GLenum, GLsizeiptr, const void *, GLenum), mglBufferSubData(GLenum, GLintptr, GLsizeiptr, const void *);
void mglGetBufferSubData(GLenum, GLintptr, GLsizeiptr, void *), mglGetBufferParameteriv(GLenum, GLenum, GLint *);
void *mglMapBuffer(GLenum, GLenum);
GLboolean mglUnmapBuffer(GLenum), mglIsBuffer(GLuint);
void mglEnableVertexAttribArray(GLuint), mglDisableVertexAttribArray(GLuint), mglVertexAttrib4fv(GLuint, const GLfloat *);
void mglVertexAttribPointer(GLuint, GLint, GLenum, GLboolean, GLsizei, const void *);

void mglGenFramebuffers(GLsizei, GLuint *), mglDeleteFramebuffers(GLsizei, const GLuint *), mglBindFramebuffer(GLenum, GLuint);
void mglGenRenderbuffers(GLsizei, GLuint *), mglDeleteRenderbuffers(GLsizei, const GLuint *), mglBindRenderbuffer(GLenum, GLuint);
void mglRenderbufferStorage(GLenum, GLenum, GLsizei, GLsizei);
void mglFramebufferTexture2D(GLenum, GLenum, GLenum, GLuint, GLint), mglFramebufferRenderbuffer(GLenum, GLenum, GLenum, GLuint);
GLenum mglCheckFramebufferStatus(GLenum);

GLuint mglCreateShader(GLenum), mglCreateProgram(void);
void mglShaderSource(GLuint, GLsizei, const GLchar *const *, const GLint *), mglCompileShader(GLuint), mglDeleteShader(GLuint);
void mglGetShaderiv(GLuint, GLenum, GLint *), mglGetShaderInfoLog(GLuint, GLsizei, GLsizei *, GLchar *);
void mglAttachShader(GLuint, GLuint), mglDetachShader(GLuint, GLuint), mglLinkProgram(GLuint), mglUseProgram(GLuint), mglDeleteProgram(GLuint);
void mglGetProgramiv(GLuint, GLenum, GLint *), mglGetProgramInfoLog(GLuint, GLsizei, GLsizei *, GLchar *);
GLint mglGetUniformLocation(GLuint, const GLchar *), mglGetAttribLocation(GLuint, const GLchar *);
void mglGetActiveUniform(GLuint, GLuint, GLsizei, GLsizei *, GLint *, GLenum *, GLchar *);
void mglGetActiveUniformsiv(GLuint, GLsizei, const GLuint *, GLenum, GLint *);
void mglGetActiveAttrib(GLuint, GLuint, GLsizei, GLsizei *, GLint *, GLenum *, GLchar *);
void mglUniform1f(GLint, GLfloat), mglUniform1i(GLint, GLint);
void mglUniform1fv(GLint, GLsizei, const GLfloat *), mglUniform2fv(GLint, GLsizei, const GLfloat *);
void mglUniform3fv(GLint, GLsizei, const GLfloat *), mglUniform4fv(GLint, GLsizei, const GLfloat *);
void mglUniform1iv(GLint, GLsizei, const GLint *), mglUniform2iv(GLint, GLsizei, const GLint *);
void mglUniform3iv(GLint, GLsizei, const GLint *), mglUniform4iv(GLint, GLsizei, const GLint *);
void mglUniformMatrix2fv(GLint, GLsizei, GLboolean, const GLfloat *), mglUniformMatrix3fv(GLint, GLsizei, GLboolean, const GLfloat *);
void mglUniformMatrix4fv(GLint, GLsizei, GLboolean, const GLfloat *);
}
