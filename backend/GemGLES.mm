// The part of desktop OpenGL 1.x that Gem draws with, on top of OpenGL ES 3 and GLKit:
// GLKBaseEffect does transform/lighting/texturing/fog, this file feeds it.
// All calls happen with Pd locked and the one EAGLContext current (see gemglkwindow.mm).
//
// Not covered, because GLKBaseEffect has no equivalent: alpha test, clip planes, texgen, more than
// 3 lights or 2 texture units, GL_ADD/GL_BLEND/GL_COMBINE texture environments (treated as modulate).
#import <GLKit/GLKit.h>
#import <OpenGLES/ES3/gl.h>
#import <OpenGLES/ES3/glext.h>
#import <Accelerate/Accelerate.h>
#include "gemgl_const.h"
#include "GemGLES.h"
#include <algorithm>
#include <array>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#define GL_TEXTURE_RECTANGLE 0x84F5
typedef double GLdouble;
typedef double GLclampd;

namespace
{
enum { UNITS = 2, LIGHTS = 3, STACK = 32 };

struct Vertex {
  GLKVector4 pos;
  GLKVector3 normal;
  GLKVector4 color;
  GLKVector4 tex[UNITS];
};
struct Array {
  bool on = false;
  GLint size = 4;
  GLenum type = GL_FLOAT;
  GLsizei stride = 0;
  const void *ptr = nullptr;
  GLuint vbo = 0;
};
struct Light {
  bool on = false;
  GLKVector4 ambient = {{0, 0, 0, 1}}, diffuse, specular;
  GLKVector4 position = {{0, 0, 1, 0}}; // eye space, like GL keeps it
  GLKVector3 spotDirection = {{0, 0, -1}};
  GLfloat spotExponent = 0, spotCutoff = 180, constant = 1, linear = 0, quadratic = 0;
};
struct Map {
  int dim = 0, uorder = 0, vorder = 0;
  float u1 = 0, u2 = 1, v1 = 0, v2 = 1;
  std::vector<float> pts;
};
// everything glPushAttrib can save
struct Attrib {
  Vertex cur;
  bool lighting = false, colorMaterial = false, normalize = false, fog = false, autoNormal = false;
  bool twoSided = false;
  GLKVector4 modelAmbient = {{.2f, .2f, .2f, 1}};
  Light light[LIGHTS];
  GLKVector4 matAmbient = {{.2f, .2f, .2f, 1}}, matDiffuse = {{.8f, .8f, .8f, 1}};
  GLKVector4 matSpecular = {{0, 0, 0, 1}}, matEmission = {{0, 0, 0, 1}};
  GLfloat shininess = 0;
  GLenum fogMode = GL_EXP;
  GLKVector4 fogColor = {{0, 0, 0, 0}};
  GLfloat fogDensity = 1, fogStart = 0, fogEnd = 1;
  bool texOn[UNITS] = {};
  GLuint texName[UNITS] = {};
  GLenum env[UNITS] = {GL_MODULATE, GL_MODULATE};
  GLenum polygonMode = GL_FILL, matrixMode = GL_MODELVIEW;
  GLfloat pointSize = 1;
  GLKVector4 raster = {{0, 0, 0, 1}}; // window coordinates
  bool rasterValid = true;
  GLKVector4 rasterColor = {{1, 1, 1, 1}};
  GLfloat zoomX = 1, zoomY = 1;
};
struct Saved {
  Attrib a;
  GLbitfield mask;
  std::vector<std::pair<GLenum, GLboolean>> caps;
  GLint viewport[4], blend[4], blendEq, depthFunc, cullMode, frontFace, scissor[4];
  GLboolean depthMask, colorMask[4];
  GLfloat clear[4], lineWidth;
};
struct Program {
  GLint mvp, mv, proj, normal, texMatrix, pointSize;
};

struct State : Attrib {
  std::vector<GLKMatrix4> mv, proj, texM[UNITS], color;
  int unit = 0, clientUnit = 0;
  bool inBegin = false;
  GLenum mode = 0;
  std::vector<Vertex> verts;
  Array vertex, normalA, colorA, texA[UNITS];
  std::vector<Saved> attribs;
  std::vector<std::vector<Array>> clientAttribs;
  std::map<GLuint, std::vector<std::function<void()>>> lists;
  std::vector<std::function<void()>> *rec = nullptr;
  bool recOnly = false;
  std::map<GLenum, Map> maps1, maps2;
  int grid1 = 1, gridU = 1, gridV = 1;
  float g1a = 0, g1b = 1, gu1 = 0, gu2 = 1, gv1 = 0, gv2 = 1;
  GLint unpackRow = 0, unpackAlign = 4, packAlign = 4;
  GLuint defaultFBO = 0, program = 0;
  std::map<GLuint, Program> programs;
  GLKBaseEffect *effect = nil, *blit = nil;
  GLenum error = GL_NO_ERROR;

  State()
  {
    cur.pos = GLKVector4Make(0, 0, 0, 1);
    cur.normal = GLKVector3Make(0, 0, 1);
    cur.color = GLKVector4Make(1, 1, 1, 1);
    for(auto &t : cur.tex) {
      t = GLKVector4Make(0, 0, 0, 1);
    }
    for(int i = 0; i < LIGHTS; i++) {
      float v = i ? 0.f : 1.f;
      light[i].diffuse = light[i].specular = GLKVector4Make(v, v, v, 1);
    }
    mv = proj = color = {GLKMatrix4Identity};
    for(auto &t : texM) {
      t = {GLKMatrix4Identity};
    }
  }
  std::vector<GLKMatrix4> &stack()
  {
    switch(matrixMode) {
    case GL_PROJECTION: return proj;
    case GL_TEXTURE:    return texM[unit];
    case GL_COLOR:      return color;
    default:            return mv;
    }
  }
};
State *G = new State;

// inside glNewList: remember the call; returns true if it must not run now
bool record(std::function<void()> f)
{
  if(!G->rec) {
    return false;
  }
  G->rec->push_back(std::move(f));
  return G->recOnly;
}

GLKVector4 vec4(const GLfloat *v)
{
  return GLKVector4Make(v[0], v[1], v[2], v[3]);
}
bool identity(const GLKMatrix4 &m)
{
  return !memcmp(m.m, GLKMatrix4Identity.m, sizeof(m.m));
}

/* ------------------------------------------------ drawing ---- */

void attribPointer(GLuint idx, const Array &a, GLKVector4 fallback)
{
  if(a.on) {
    glBindBuffer(GL_ARRAY_BUFFER, a.vbo);
    glEnableVertexAttribArray(idx);
    GLboolean norm = a.type != GL_FLOAT && (idx == GLKVertexAttribColor || idx == GLKVertexAttribNormal);
    glVertexAttribPointer(idx, a.size, a.type, norm, a.stride, a.ptr);
  } else {
    glDisableVertexAttribArray(idx);
    glVertexAttrib4fv(idx, fallback.v);
  }
}

GLKTextureEnvMode envMode(GLenum e)
{
  return e == GL_REPLACE ? GLKTextureEnvModeReplace : e == GL_DECAL ? GLKTextureEnvModeDecal : GLKTextureEnvModeModulate;
}

void prepare()
{
  const GLKMatrix4 &mv = G->mv.back(), &proj = G->proj.back();
  if(G->program) {
    glUseProgram(G->program);
    const Program &p = G->programs[G->program];
    GLKMatrix4 mvp = GLKMatrix4Multiply(proj, mv);
    GLKMatrix3 n = GLKMatrix3InvertAndTranspose(GLKMatrix4GetMatrix3(mv), nullptr);
    glUniformMatrix4fv(p.mvp, 1, GL_FALSE, mvp.m); // location -1 is silently ignored
    glUniformMatrix4fv(p.mv, 1, GL_FALSE, mv.m);
    glUniformMatrix4fv(p.proj, 1, GL_FALSE, proj.m);
    glUniformMatrix3fv(p.normal, 1, GL_FALSE, n.m);
    GLKMatrix4 t[UNITS];
    for(int i = 0; i < UNITS; i++) {
      t[i] = G->texM[i].back();
    }
    glUniformMatrix4fv(p.texMatrix, UNITS, GL_FALSE, t[0].m);
    glUniform1f(p.pointSize, G->pointSize);
    return;
  }

  if(!G->effect) {
    G->effect = [[GLKBaseEffect alloc] init];
  }
  GLKBaseEffect *e = G->effect;
  e.transform.projectionMatrix = proj;
  e.useConstantColor = GL_FALSE;
  e.colorMaterialEnabled = G->colorMaterial;
  e.lightModelTwoSided = G->twoSided;
  e.lightModelAmbientColor = G->modelAmbient;
  NSArray<GLKEffectPropertyLight *> *lights = @[ e.light0, e.light1, e.light2 ];
  for(int i = 0; i < LIGHTS; i++) {
    const Light &l = G->light[i];
    GLKEffectPropertyLight *k = lights[i];
    k.enabled = G->lighting && l.on;
    if(!k.enabled) {
      continue;
    }
    k.transform.modelviewMatrix = GLKMatrix4Identity; // position is already in eye space
    k.position = l.position;
    k.ambientColor = l.ambient;
    k.diffuseColor = l.diffuse;
    k.specularColor = l.specular;
    k.spotDirection = l.spotDirection;
    k.spotExponent = l.spotExponent;
    k.spotCutoff = l.spotCutoff;
    k.constantAttenuation = l.constant;
    k.linearAttenuation = l.linear;
    k.quadraticAttenuation = l.quadratic;
  }
  e.transform.modelviewMatrix = mv;
  e.material.ambientColor = G->matAmbient;
  e.material.diffuseColor = G->matDiffuse;
  e.material.specularColor = G->matSpecular;
  e.material.emissiveColor = G->matEmission;
  e.material.shininess = G->shininess;
  NSArray<GLKEffectPropertyTexture *> *tex = @[ e.texture2d0, e.texture2d1 ];
  for(int i = 0; i < UNITS; i++) {
    tex[i].enabled = G->texOn[i] && G->texName[i];
    tex[i].name = G->texName[i];
    tex[i].envMode = envMode(G->env[i]);
  }
  e.fog.enabled = G->fog;
  e.fog.mode = G->fogMode == GL_LINEAR ? GLKFogModeLinear : G->fogMode == GL_EXP2 ? GLKFogModeExp2 : GLKFogModeExp;
  e.fog.color = G->fogColor;
  e.fog.density = G->fogDensity;
  e.fog.start = G->fogStart;
  e.fog.end = G->fogEnd;
  [e prepareToDraw];
}

// Draw n vertices (idx: vertex numbers, or null for first..first+n) with any desktop primitive.
void drawPrimitive(GLenum mode, GLint first, GLsizei n, const GLuint *idx)
{
  if(n <= 0) {
    return;
  }
  bool polygonal = mode >= GL_TRIANGLES && mode <= GL_POLYGON;
  auto at = [&](GLsizei i) { return idx ? idx[i] : GLuint(first + i); };
  std::vector<GLuint> out;
  GLenum esMode = mode;

  if(polygonal && G->polygonMode != GL_FILL) {
    // outlines (or corners) of every face
    auto face = [&](std::initializer_list<GLsizei> c) {
      for(auto it = c.begin(); it != c.end(); ++it) {
        out.push_back(at(*it));
        if(G->polygonMode == GL_LINE) {
          out.push_back(at(it + 1 == c.end() ? *c.begin() : *(it + 1)));
        }
      }
    };
    switch(mode) {
    case GL_TRIANGLES:      for(int i = 0; i + 2 < n; i += 3) { face({i, i + 1, i + 2}); } break;
    case GL_TRIANGLE_STRIP: for(int i = 0; i + 2 < n; i++)    { face({i, i + 1, i + 2}); } break;
    case GL_TRIANGLE_FAN:   for(int i = 1; i + 1 < n; i++)    { face({0, i, i + 1}); } break;
    case GL_QUADS:          for(int i = 0; i + 3 < n; i += 4) { face({i, i + 1, i + 2, i + 3}); } break;
    case GL_QUAD_STRIP:     for(int i = 0; i + 3 < n; i += 2) { face({i, i + 1, i + 3, i + 2}); } break;
    default: // GL_POLYGON
      for(int i = 0; i < n; i++) {
        out.push_back(at(i));
        if(G->polygonMode == GL_LINE) {
          out.push_back(at((i + 1) % n));
        }
      }
    }
    esMode = G->polygonMode == GL_LINE ? GL_LINES : GL_POINTS;
  } else if(mode == GL_QUADS) {
    for(int i = 0; i + 3 < n; i += 4) {
      for(int k : {0, 1, 2, 0, 2, 3}) {
        out.push_back(at(i + k));
      }
    }
    esMode = GL_TRIANGLES;
  } else {
    if(mode == GL_QUAD_STRIP) {
      esMode = GL_TRIANGLE_STRIP;
      n &= ~1;
    } else if(mode == GL_POLYGON) {
      esMode = GL_TRIANGLE_FAN;
    }
    if(idx) {
      out.assign(idx, idx + n);
    }
  }

  prepare();
  glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
  if(!out.empty()) {
    glDrawElements(esMode, GLsizei(out.size()), GL_UNSIGNED_INT, out.data());
  } else if(!idx) {
    glDrawArrays(esMode, first, n);
  }
}

void drawVertices(GLenum mode, const std::vector<Vertex> &v)
{
  if(v.empty()) {
    return;
  }
  auto arr = [&](const void *p, int size) {
    Array a;
    a.on = true;
    a.size = size;
    a.stride = sizeof(Vertex);
    a.ptr = p;
    return a;
  };
  GLint oldVBO;
  glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &oldVBO);
  attribPointer(GLKVertexAttribPosition, arr(&v[0].pos, 4), {});
  attribPointer(GLKVertexAttribNormal, arr(&v[0].normal, 3), {});
  attribPointer(GLKVertexAttribColor, arr(&v[0].color, 4), {});
  attribPointer(GLKVertexAttribTexCoord0, arr(&v[0].tex[0], 4), {});
  attribPointer(GLKVertexAttribTexCoord1, arr(&v[0].tex[1], 4), {});
  drawPrimitive(mode, 0, GLsizei(v.size()), nullptr);
  for(GLuint i = GLKVertexAttribPosition; i <= GLKVertexAttribTexCoord1; i++) {
    glDisableVertexAttribArray(i);
  }
  glBindBuffer(GL_ARRAY_BUFFER, oldVBO);
}

void drawClientArrays(GLenum mode, GLint first, GLsizei n, const GLuint *idx)
{
  if(!G->vertex.on) {
    return;
  }
  GLint oldVBO, oldIBO;
  glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &oldVBO);
  glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &oldIBO);
  attribPointer(GLKVertexAttribPosition, G->vertex, G->cur.pos);
  attribPointer(GLKVertexAttribNormal, G->normalA, GLKVector4MakeWithVector3(G->cur.normal, 0));
  attribPointer(GLKVertexAttribColor, G->colorA, G->cur.color);
  attribPointer(GLKVertexAttribTexCoord0, G->texA[0], G->cur.tex[0]);
  attribPointer(GLKVertexAttribTexCoord1, G->texA[1], G->cur.tex[1]);
  // shortcut: the texture matrix is not applied to client arrays (GLKBaseEffect has none), only to
  // glBegin/glEnd geometry and to GLSL programs; transform the coordinates here if a patch needs it
  drawPrimitive(mode, first, n, idx);
  for(GLuint i = GLKVertexAttribPosition; i <= GLKVertexAttribTexCoord1; i++) {
    glDisableVertexAttribArray(i);
  }
  glBindBuffer(GL_ARRAY_BUFFER, oldVBO);
  glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, oldIBO);
}

/* ------------------------------------------------ pixels ---- */

// Gem's Apple pixel layouts -> something ES accepts
struct Pixels {
  GLenum format, type;
  const void *data;
  std::vector<uint8_t> buf;
};
int components(GLenum format)
{
  switch(format) {
  case GL_RGBA: case GL_BGRA_EXT: return 4;
  case GL_RGB: case GL_BGR_EXT: return 3;
  case GL_LUMINANCE_ALPHA: return 2;
  default: return 1;
  }
}
// index of R,G,B,A inside a packed 4-byte pixel
void order4(GLenum format, GLenum type, uint8_t m[4])
{
  bool bgra = format == GL_BGRA_EXT;
  bool swapped = type == GL_UNSIGNED_INT_8_8_8_8; // little endian: first component is the last byte
  const uint8_t o[4] = {uint8_t(bgra ? 2 : 0), 1, uint8_t(bgra ? 0 : 2), 3};
  for(int i = 0; i < 4; i++) {
    m[i] = swapped ? 3 - o[i] : o[i];
  }
}
bool bytes(GLenum type)
{
  return type == GL_UNSIGNED_BYTE || type == GL_UNSIGNED_INT_8_8_8_8 || type == GL_UNSIGNED_INT_8_8_8_8_REV;
}
void toES(Pixels &p, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *data)
{
  p.format = format == GL_BGRA_EXT ? GL_RGBA : format == GL_BGR_EXT ? GL_RGB : format;
  p.type = bytes(type) ? GL_UNSIGNED_BYTE : type == GL_DOUBLE ? GL_FLOAT : type;
  p.data = data;
  if(!data || w <= 0 || h <= 0) {
    return;
  }
  if(bytes(type) && components(format) == 4) {
    uint8_t m[4];
    order4(format, type, m);
    if(m[0] == 0 && m[2] == 2) {
      return;
    }
    size_t row = (G->unpackRow ? G->unpackRow : w) * 4;
    p.buf.resize(row * h);
    vImage_Buffer in = {const_cast<void *>(data), vImagePixelCount(h), vImagePixelCount(w), row};
    vImage_Buffer out = {p.buf.data(), in.height, in.width, row};
    vImagePermuteChannels_ARGB8888(&in, &out, m, kvImageNoFlags);
    p.data = p.buf.data();
  } else if(format == GL_BGR_EXT && bytes(type)) {
    size_t row = ((G->unpackRow ? G->unpackRow : w) * 3 + G->unpackAlign - 1) / G->unpackAlign * G->unpackAlign;
    p.buf.resize(row * h);
    for(GLsizei y = 0; y < h; y++) {
      const uint8_t *s = static_cast<const uint8_t *>(data) + y * row;
      uint8_t *d = p.buf.data() + y * row;
      for(GLsizei x = 0; x < w; x++, s += 3, d += 3) {
        d[0] = s[2], d[1] = s[1], d[2] = s[0];
      }
    }
    p.data = p.buf.data();
  } else if(type == GL_DOUBLE) {
    size_t n = size_t(G->unpackRow ? G->unpackRow : w) * h * components(format);
    p.buf.resize(n * sizeof(float));
    vDSP_vdpsp(static_cast<const double *>(data), 1, reinterpret_cast<float *>(p.buf.data()), 1, n);
    p.data = p.buf.data();
  } else if(type == GL_FLOAT && format == GL_BGRA_EXT) {
    size_t n = size_t(G->unpackRow ? G->unpackRow : w) * h;
    p.buf.resize(n * 16);
    const float *s = static_cast<const float *>(data);
    float *d = reinterpret_cast<float *>(p.buf.data());
    for(size_t i = 0; i < n; i++, s += 4, d += 4) {
      d[0] = s[2], d[1] = s[1], d[2] = s[0], d[3] = s[3];
    }
    p.data = p.buf.data();
  }
}
GLint internalFormat(const Pixels &p)
{
  if(p.type == GL_FLOAT) {
    return p.format == GL_RGB ? GL_RGB16F : p.format == GL_RGBA ? GL_RGBA16F : GLint(p.format); // 32F is not filterable
  }
  return GLint(p.format);
}

// textured quad in window coordinates, origin bottom left
void blit(GLuint tex, float x, float y, float w, float h, float z, float u, float v, GLKVector4 color)
{
  if(!G->blit) {
    G->blit = [[GLKBaseEffect alloc] init];
    G->blit.texture2d0.enabled = GL_TRUE;
    G->blit.texture2d0.envMode = GLKTextureEnvModeModulate;
  }
  GLint vp[4], vbo, bound, unit;
  glGetIntegerv(GL_VIEWPORT, vp);
  glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &vbo);
  glGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
  glActiveTexture(GL_TEXTURE0);
  glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
  G->blit.transform.projectionMatrix = GLKMatrix4MakeOrtho(vp[0], vp[0] + vp[2], vp[1], vp[1] + vp[3], 0, 1);
  G->blit.texture2d0.name = tex;
  G->blit.useConstantColor = GL_TRUE;
  G->blit.constantColor = color;
  [G->blit prepareToDraw];
  const float p[] = {x, y, -z, x + w, y, -z, x, y + h, -z, x + w, y + h, -z};
  const float t[] = {0, 0, u, 0, 0, v, u, v};
  glBindBuffer(GL_ARRAY_BUFFER, 0);
  glEnableVertexAttribArray(GLKVertexAttribPosition);
  glEnableVertexAttribArray(GLKVertexAttribTexCoord0);
  glVertexAttribPointer(GLKVertexAttribPosition, 3, GL_FLOAT, GL_FALSE, 0, p);
  glVertexAttribPointer(GLKVertexAttribTexCoord0, 2, GL_FLOAT, GL_FALSE, 0, t);
  GLboolean cull = glIsEnabled(GL_CULL_FACE);
  glDisable(GL_CULL_FACE);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
  if(cull) {
    glEnable(GL_CULL_FACE);
  }
  glDisableVertexAttribArray(GLKVertexAttribPosition);
  glDisableVertexAttribArray(GLKVertexAttribTexCoord0);
  glBindBuffer(GL_ARRAY_BUFFER, vbo);
  glBindTexture(GL_TEXTURE_2D, bound);
  glActiveTexture(unit);
}

GLuint tempTexture()
{
  GLuint t;
  glGenTextures(1, &t);
  glBindTexture(GL_TEXTURE_2D, t);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  return t;
}

/* ------------------------------------------------ evaluators ---- */

float bernstein(int n, int i, float t)
{
  float c = 1;
  for(int k = 0; k < i; k++) {
    c = c * (n - k) / (k + 1);
  }
  return c * powf(t, i) * powf(1 - t, n - i);
}
GLKVector4 evalMap(const Map &m, float u, float v)
{
  u = (u - m.u1) / (m.u2 - m.u1);
  v = m.vorder > 1 ? (v - m.v1) / (m.v2 - m.v1) : 0;
  GLKVector4 r = {{0, 0, 0, 1}};
  for(int c = 0; c < m.dim; c++) {
    r.v[c] = 0;
  }
  for(int i = 0; i < m.uorder; i++) {
    float bu = bernstein(m.uorder - 1, i, u);
    for(int j = 0; j < m.vorder; j++) {
      float b = bu * bernstein(m.vorder - 1, j, v);
      for(int c = 0; c < m.dim; c++) {
        r.v[c] += b * m.pts[(i * m.vorder + j) * m.dim + c];
      }
    }
  }
  return r;
}
int mapDim(GLenum target)
{
  switch(target) {
  case GL_MAP1_VERTEX_3: case GL_MAP2_VERTEX_3:
  case GL_MAP1_NORMAL: case GL_MAP2_NORMAL:
  case GL_MAP1_TEXTURE_COORD_3: case GL_MAP2_TEXTURE_COORD_3: return 3;
  case GL_MAP1_VERTEX_4: case GL_MAP2_VERTEX_4:
  case GL_MAP1_COLOR_4: case GL_MAP2_COLOR_4:
  case GL_MAP1_TEXTURE_COORD_4: case GL_MAP2_TEXTURE_COORD_4: return 4;
  case GL_MAP1_TEXTURE_COORD_2: case GL_MAP2_TEXTURE_COORD_2: return 2;
  default: return 1;
  }
}
const Map *activeMap(const std::map<GLenum, Map> &maps, GLenum target)
{
  auto it = maps.find(target);
  return it == maps.end() || it->second.pts.empty() ? nullptr : &it->second;
}
void emit(GLKVector4 p)
{
  G->cur.pos = p;
  if(!G->inBegin) {
    return;
  }
  Vertex v = G->cur;
  for(int i = 0; i < UNITS; i++) {
    if(!identity(G->texM[i].back()) && !G->program) {
      v.tex[i] = GLKMatrix4MultiplyVector4(G->texM[i].back(), v.tex[i]);
    }
  }
  G->verts.push_back(v);
}

/* ------------------------------------------------ state ---- */

bool *flag(GLenum cap)
{
  switch(cap) {
  case GL_LIGHTING:       return &G->lighting;
  case GL_COLOR_MATERIAL: return &G->colorMaterial;
  case GL_NORMALIZE:      return &G->normalize;
  case GL_FOG:            return &G->fog;
  case GL_AUTO_NORMAL:    return &G->autoNormal;
  case GL_TEXTURE_2D:     return &G->texOn[G->unit];
  default:
    if(cap >= GL_LIGHT0 && cap < GL_LIGHT0 + LIGHTS) {
      return &G->light[cap - GL_LIGHT0].on;
    }
    return nullptr;
  }
}
const GLenum esCaps[] = {GL_BLEND, GL_DEPTH_TEST, GL_CULL_FACE, GL_SCISSOR_TEST, GL_STENCIL_TEST, GL_DITHER,
                         GL_POLYGON_OFFSET_FILL, GL_SAMPLE_ALPHA_TO_COVERAGE, GL_SAMPLE_COVERAGE
                        };
bool isESCap(GLenum cap)
{
  return std::find(std::begin(esCaps), std::end(esCaps), cap) != std::end(esCaps);
}
void setCap(GLenum cap, bool on)
{
  if(record([=] { setCap(cap, on); })) {
    return;
  }
  if(bool *f = flag(cap)) {
    *f = on;
  } else if(isESCap(cap)) {
    on ? glEnable(cap) : glDisable(cap);
  }
}
void multMatrix(GLKMatrix4 m)
{
  if(record([=] { multMatrix(m); })) {
    return;
  }
  GLKMatrix4 &t = G->stack().back();
  t = GLKMatrix4Multiply(t, m);
}
void material(GLenum name, std::array<GLfloat, 4> v)
{
  if(record([=] { material(name, v); })) {
    return;
  }
  GLKVector4 c = vec4(v.data());
  switch(name) {
  case GL_AMBIENT:   G->matAmbient = c; break;
  case GL_DIFFUSE:   G->matDiffuse = c; break;
  case GL_SPECULAR:  G->matSpecular = c; break;
  case GL_EMISSION:  G->matEmission = c; break;
  case GL_SHININESS: G->shininess = v[0]; break;
  case GL_AMBIENT_AND_DIFFUSE: G->matAmbient = G->matDiffuse = c; break;
  }
}
void light(GLenum id, GLenum name, const GLfloat *v)
{
  if(id < GL_LIGHT0 || id >= GL_LIGHT0 + LIGHTS) {
    return;
  }
  Light &l = G->light[id - GL_LIGHT0];
  const GLKMatrix4 &mv = G->mv.back();
  switch(name) {
  case GL_AMBIENT:  l.ambient = vec4(v); break;
  case GL_DIFFUSE:  l.diffuse = vec4(v); break;
  case GL_SPECULAR: l.specular = vec4(v); break;
  case GL_POSITION: l.position = GLKMatrix4MultiplyVector4(mv, vec4(v)); break;
  case GL_SPOT_DIRECTION:
    l.spotDirection = GLKMatrix4MultiplyVector3(mv, GLKVector3Make(v[0], v[1], v[2]));
    break;
  case GL_SPOT_EXPONENT: l.spotExponent = v[0]; break;
  case GL_SPOT_CUTOFF:   l.spotCutoff = v[0]; break;
  case GL_CONSTANT_ATTENUATION:  l.constant = v[0]; break;
  case GL_LINEAR_ATTENUATION:    l.linear = v[0]; break;
  case GL_QUADRATIC_ATTENUATION: l.quadratic = v[0]; break;
  }
}
int lightDim(GLenum name)
{
  return name == GL_SPOT_DIRECTION ? 3 : name >= GL_AMBIENT && name <= GL_POSITION ? 4 : 1;
}

/* ------------------------------------------------ GLSL ---- */

void replaceAll(std::string &s, const std::string &from, const std::string &to)
{
  for(size_t p = 0; (p = s.find(from, p)) != std::string::npos;) {
    size_t e = p + from.size();
    bool word = (p && (isalnum(s[p - 1]) || s[p - 1] == '_')) || (e < s.size() && (isalnum(s[e]) || s[e] == '_'));
    if(word) {
      p = e;
    } else {
      s.replace(p, from.size(), to);
      p += to.size();
    }
  }
}
// Gem patches ship desktop GLSL 1.x: keep it working by declaring the built-ins ES dropped.
// Shaders that already say "#version 100" or "#version 300 es" are passed through.
std::string translate(std::string s, bool vertex)
{
  size_t v = s.find("#version");
  if(v != std::string::npos) {
    size_t eol = s.find('\n', v);
    std::string line = s.substr(v, eol - v);
    if(line.find(" es") != std::string::npos || line.find("100") != std::string::npos) {
      return s;
    }
    s.erase(v, eol == std::string::npos ? eol : eol - v);
  }
  static const std::pair<const char *, const char *> names[] = {
    {"gl_ModelViewProjectionMatrix", "gem_ModelViewProjectionMatrix"}, {"gl_ModelViewMatrix", "gem_ModelViewMatrix"},
    {"gl_ProjectionMatrix", "gem_ProjectionMatrix"}, {"gl_NormalMatrix", "gem_NormalMatrix"},
    {"gl_TextureMatrix", "gem_TextureMatrix"}, {"gl_Vertex", "gem_Vertex"}, {"gl_Normal", "gem_Normal"},
    {"gl_MultiTexCoord0", "gem_MultiTexCoord0"}, {"gl_MultiTexCoord1", "gem_MultiTexCoord1"},
    {"gl_TexCoord", "gem_TexCoord"}, {"gl_FrontColor", "gem_FrontColor"},
    {"ftransform()", "(gem_ModelViewProjectionMatrix * gem_Vertex)"},
  };
  for(auto &n : names) {
    replaceAll(s, n.first, n.second);
  }
  replaceAll(s, "gl_Color", vertex ? "gem_Color" : "gem_FrontColor");
  std::string head = "precision highp float;\nprecision highp int;\n"
                     "varying vec4 gem_TexCoord[2];\nvarying vec4 gem_FrontColor;\n"
                     "uniform mat4 gem_ModelViewProjectionMatrix, gem_ModelViewMatrix, gem_ProjectionMatrix, gem_TextureMatrix[2];\n"
                     "uniform mat3 gem_NormalMatrix;\n";
  if(vertex) {
    head += "attribute vec4 gem_Vertex, gem_Color, gem_MultiTexCoord0, gem_MultiTexCoord1;\nattribute vec3 gem_Normal;\n"
            "uniform float gem_PointSize;\n";
    size_t m = s.find("main"), b = m == std::string::npos ? m : s.find('{', m);
    if(b != std::string::npos) {
      s.insert(b + 1, " gl_PointSize = gem_PointSize; gem_FrontColor = gem_Color; "
               "gem_TexCoord[0] = gem_MultiTexCoord0; gem_TexCoord[1] = gem_MultiTexCoord1; ");
    }
  } else {
    head = "#extension GL_OES_standard_derivatives : enable\n" + head;
  }
  return "#version 100\n" + head + s;
}
} // namespace

/* ================================================ API ==== */

void gemgl_reset(void)
{
  delete G;
  G = new State;
}
void gemgl_setDefaultFramebuffer(GLuint fbo)
{
  G->defaultFBO = fbo;
}

extern "C" {

/* --- immediate mode --- */
void gemgl_glBegin(GLenum mode)
{
  G->inBegin = true;
  G->mode = mode;
  G->verts.clear();
}
void gemgl_glEnd(void)
{
  if(!G->inBegin) {
    return;
  }
  G->inBegin = false;
  if(G->rec) {
    auto v = std::make_shared<std::vector<Vertex>>(G->verts);
    GLenum m = G->mode;
    if(record([=] { drawVertices(m, *v); })) {
      return;
    }
  }
  drawVertices(G->mode, G->verts);
}

void gemgl_glColor4f(GLfloat r, GLfloat g, GLfloat b, GLfloat a)
{
  if(!G->inBegin && record([=] { gemgl_glColor4f(r, g, b, a); })) {
    return;
  }
  G->cur.color = GLKVector4Make(r, g, b, a);
}
void gemgl_glNormal3f(GLfloat x, GLfloat y, GLfloat z)
{
  G->cur.normal = GLKVector3Make(x, y, z);
}
void gemgl_glTexCoord4f(GLfloat s, GLfloat t, GLfloat r, GLfloat q)
{
  G->cur.tex[0] = GLKVector4Make(s, t, r, q);
}
void gemgl_glVertex4f(GLfloat x, GLfloat y, GLfloat z, GLfloat w)
{
  emit(GLKVector4Make(x, y, z, w));
}

// the type zoo (colors and normals of integer types are normalized)
#define ID(v) GLfloat(v)
#define FAMILY(S, T) \
  void gemgl_glVertex2##S(T x, T y) { gemgl_glVertex4f(x, y, 0, 1); } \
  void gemgl_glVertex3##S(T x, T y, T z) { gemgl_glVertex4f(x, y, z, 1); } \
  void gemgl_glVertex2##S##v(const T *v) { gemgl_glVertex4f(v[0], v[1], 0, 1); } \
  void gemgl_glVertex3##S##v(const T *v) { gemgl_glVertex4f(v[0], v[1], v[2], 1); } \
  void gemgl_glVertex4##S##v(const T *v) { gemgl_glVertex4f(v[0], v[1], v[2], v[3]); } \
  void gemgl_glTexCoord1##S(T s) { gemgl_glTexCoord4f(s, 0, 0, 1); } \
  void gemgl_glTexCoord2##S(T s, T t) { gemgl_glTexCoord4f(s, t, 0, 1); } \
  void gemgl_glTexCoord3##S(T s, T t, T r) { gemgl_glTexCoord4f(s, t, r, 1); } \
  void gemgl_glTexCoord1##S##v(const T *v) { gemgl_glTexCoord4f(v[0], 0, 0, 1); } \
  void gemgl_glTexCoord2##S##v(const T *v) { gemgl_glTexCoord4f(v[0], v[1], 0, 1); } \
  void gemgl_glTexCoord3##S##v(const T *v) { gemgl_glTexCoord4f(v[0], v[1], v[2], 1); } \
  void gemgl_glTexCoord4##S##v(const T *v) { gemgl_glTexCoord4f(v[0], v[1], v[2], v[3]); } \
  void gemgl_glRasterPos2##S(T x, T y) { gemgl_glRasterPos4f(x, y, 0, 1); } \
  void gemgl_glRasterPos3##S(T x, T y, T z) { gemgl_glRasterPos4f(x, y, z, 1); } \
  void gemgl_glRasterPos2##S##v(const T *v) { gemgl_glRasterPos4f(v[0], v[1], 0, 1); } \
  void gemgl_glRasterPos3##S##v(const T *v) { gemgl_glRasterPos4f(v[0], v[1], v[2], 1); } \
  void gemgl_glRasterPos4##S##v(const T *v) { gemgl_glRasterPos4f(v[0], v[1], v[2], v[3]); }
#define FAMILY4(S, T) \
  void gemgl_glVertex4##S(T x, T y, T z, T w) { gemgl_glVertex4f(x, y, z, w); } \
  void gemgl_glTexCoord4##S(T s, T t, T r, T q) { gemgl_glTexCoord4f(s, t, r, q); } \
  void gemgl_glRasterPos4##S(T x, T y, T z, T w) { gemgl_glRasterPos4f(x, y, z, w); }
#define COLORS(S, T, N) \
  void gemgl_glColor3##S(T r, T g, T b) { gemgl_glColor4f(N(r), N(g), N(b), 1); } \
  void gemgl_glColor3##S##v(const T *v) { gemgl_glColor4f(N(v[0]), N(v[1]), N(v[2]), 1); } \
  void gemgl_glColor4##S##v(const T *v) { gemgl_glColor4f(N(v[0]), N(v[1]), N(v[2]), N(v[3])); }
#define COLOR4(S, T, N) void gemgl_glColor4##S(T r, T g, T b, T a) { gemgl_glColor4f(N(r), N(g), N(b), N(a)); }
#define NORMALV(S, T, N) void gemgl_glNormal3##S##v(const T *v) { gemgl_glNormal3f(N(v[0]), N(v[1]), N(v[2])); }
#define NORMAL(S, T, N) void gemgl_glNormal3##S(T x, T y, T z) { gemgl_glNormal3f(N(x), N(y), N(z)); }
#define NB(v) GLfloat((v) / 127.)
#define NS(v) GLfloat((v) / 32767.)
#define NI(v) GLfloat((v) / 2147483647.)
#define NUB(v) GLfloat((v) / 255.)
#define NUS(v) GLfloat((v) / 65535.)
#define NUI(v) GLfloat((v) / 4294967295.)

void gemgl_glRasterPos4f(GLfloat x, GLfloat y, GLfloat z, GLfloat w)
{
  GLKVector4 c = GLKMatrix4MultiplyVector4(GLKMatrix4Multiply(G->proj.back(), G->mv.back()), GLKVector4Make(x, y, z, w));
  G->rasterValid = c.w > 0 && fabsf(c.x) <= c.w && fabsf(c.y) <= c.w && fabsf(c.z) <= c.w;
  G->rasterColor = G->cur.color;
  if(!G->rasterValid) {
    return;
  }
  GLint vp[4];
  glGetIntegerv(GL_VIEWPORT, vp);
  G->raster = GLKVector4Make(vp[0] + (c.x / c.w + 1) * vp[2] / 2, vp[1] + (c.y / c.w + 1) * vp[3] / 2, (c.z / c.w + 1) / 2, 1);
}
FAMILY(f, GLfloat)
FAMILY(d, GLdouble) FAMILY4(d, GLdouble)
FAMILY(i, GLint) FAMILY4(i, GLint)
FAMILY(s, GLshort) FAMILY4(s, GLshort)
COLORS(f, GLfloat, ID) COLORS(d, GLdouble, ID) COLORS(b, GLbyte, NB) COLORS(s, GLshort, NS) COLORS(i, GLint, NI)
COLORS(ub, GLubyte, NUB) COLORS(us, GLushort, NUS) COLORS(ui, GLuint, NUI)
COLOR4(d, GLdouble, ID) COLOR4(b, GLbyte, NB) COLOR4(s, GLshort, NS) COLOR4(i, GLint, NI)
COLOR4(ub, GLubyte, NUB) COLOR4(us, GLushort, NUS) COLOR4(ui, GLuint, NUI)
NORMALV(f, GLfloat, ID) NORMALV(d, GLdouble, ID) NORMALV(b, GLbyte, NB) NORMALV(s, GLshort, NS) NORMALV(i, GLint, NI)
NORMAL(d, GLdouble, ID) NORMAL(b, GLbyte, NB) NORMAL(s, GLshort, NS) NORMAL(i, GLint, NI)

void gemgl_glRectf(GLfloat x1, GLfloat y1, GLfloat x2, GLfloat y2)
{
  gemgl_glBegin(GL_QUADS);
  gemgl_glVertex2f(x1, y1);
  gemgl_glVertex2f(x2, y1);
  gemgl_glVertex2f(x2, y2);
  gemgl_glVertex2f(x1, y2);
  gemgl_glEnd();
}
void gemgl_glRectd(GLdouble a, GLdouble b, GLdouble c, GLdouble d) { gemgl_glRectf(a, b, c, d); }
void gemgl_glRecti(GLint a, GLint b, GLint c, GLint d) { gemgl_glRectf(a, b, c, d); }
void gemgl_glRects(GLshort a, GLshort b, GLshort c, GLshort d) { gemgl_glRectf(a, b, c, d); }

void gemglx_MultiTexCoord4f(GLenum unit, GLfloat s, GLfloat t, GLfloat r, GLfloat q)
{
  unsigned u = unit - GL_TEXTURE0;
  if(u < UNITS) {
    G->cur.tex[u] = GLKVector4Make(s, t, r, q);
  }
}
void gemglx_MultiTexCoord2f(GLenum unit, GLfloat s, GLfloat t) { gemglx_MultiTexCoord4f(unit, s, t, 0, 1); }

/* --- client arrays --- */
static void setArray(Array &a, GLint size, GLenum type, GLsizei stride, const void *ptr)
{
  GLint vbo;
  glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &vbo);
  a.size = size, a.type = type, a.stride = stride, a.ptr = ptr, a.vbo = vbo;
}
void gemgl_glVertexPointer(GLint size, GLenum type, GLsizei stride, const void *p) { setArray(G->vertex, size, type, stride, p); }
void gemgl_glNormalPointer(GLenum type, GLsizei stride, const void *p) { setArray(G->normalA, 3, type, stride, p); }
void gemgl_glColorPointer(GLint size, GLenum type, GLsizei stride, const void *p) { setArray(G->colorA, size, type, stride, p); }
void gemgl_glTexCoordPointer(GLint size, GLenum type, GLsizei stride, const void *p) { setArray(G->texA[G->clientUnit], size, type, stride, p); }
static void clientState(GLenum a, bool on)
{
  switch(a) {
  case GL_VERTEX_ARRAY:        G->vertex.on = on; break;
  case GL_NORMAL_ARRAY:        G->normalA.on = on; break;
  case GL_COLOR_ARRAY:         G->colorA.on = on; break;
  case GL_TEXTURE_COORD_ARRAY: G->texA[G->clientUnit].on = on; break;
  }
}
void gemgl_glEnableClientState(GLenum a) { clientState(a, true); }
void gemgl_glDisableClientState(GLenum a) { clientState(a, false); }
void gemgl_glPushClientAttrib(GLbitfield)
{
  G->clientAttribs.push_back({G->vertex, G->normalA, G->colorA, G->texA[0], G->texA[1]});
}
void gemgl_glPopClientAttrib(void)
{
  if(G->clientAttribs.empty()) {
    return;
  }
  auto &s = G->clientAttribs.back();
  G->vertex = s[0], G->normalA = s[1], G->colorA = s[2], G->texA[0] = s[3], G->texA[1] = s[4];
  G->clientAttribs.pop_back();
}
void gemgl_glDrawArrays(GLenum mode, GLint first, GLsizei n) { drawClientArrays(mode, first, n, nullptr); }
void gemgl_glDrawElements(GLenum mode, GLsizei n, GLenum type, const void *indices)
{
  if(n <= 0) {
    return;
  }
  GLint ibo;
  glGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &ibo);
  size_t sz = type == GL_UNSIGNED_INT ? 4 : type == GL_UNSIGNED_SHORT ? 2 : 1;
  const void *p = indices;
  if(ibo) {
    p = glMapBufferRange(GL_ELEMENT_ARRAY_BUFFER, reinterpret_cast<GLintptr>(indices), n * sz, GL_MAP_READ_BIT);
  }
  if(!p) {
    return;
  }
  std::vector<GLuint> idx(n);
  for(GLsizei i = 0; i < n; i++) {
    idx[i] = sz == 4 ? static_cast<const GLuint *>(p)[i] : sz == 2 ? static_cast<const GLushort *>(p)[i] : static_cast<const GLubyte *>(p)[i];
  }
  if(ibo) {
    glUnmapBuffer(GL_ELEMENT_ARRAY_BUFFER);
  }
  drawClientArrays(mode, 0, n, idx.data());
}

/* --- matrices --- */
void gemgl_glMatrixMode(GLenum m)
{
  if(record([=] { gemgl_glMatrixMode(m); })) {
    return;
  }
  G->matrixMode = m;
}
void gemgl_glLoadMatrixf(const GLfloat *m)
{
  GLKMatrix4 k = GLKMatrix4MakeWithArray(const_cast<GLfloat *>(m));
  if(record([=] { G->stack().back() = k; })) {
    return;
  }
  G->stack().back() = k;
}
void gemgl_glLoadIdentity(void) { gemgl_glLoadMatrixf(GLKMatrix4Identity.m); }
void gemgl_glMultMatrixf(const GLfloat *m) { multMatrix(GLKMatrix4MakeWithArray(const_cast<GLfloat *>(m))); }
void gemgl_glLoadMatrixd(const GLdouble *m)
{
  GLfloat f[16];
  std::copy(m, m + 16, f);
  gemgl_glLoadMatrixf(f);
}
void gemgl_glMultMatrixd(const GLdouble *m)
{
  GLfloat f[16];
  std::copy(m, m + 16, f);
  gemgl_glMultMatrixf(f);
}
void gemgl_glPushMatrix(void)
{
  if(record([] { gemgl_glPushMatrix(); })) {
    return;
  }
  auto &s = G->stack();
  if(s.size() >= STACK) {
    G->error = GL_STACK_OVERFLOW;
    return;
  }
  GLKMatrix4 top = s.back();
  s.push_back(top);
}
void gemgl_glPopMatrix(void)
{
  if(record([] { gemgl_glPopMatrix(); })) {
    return;
  }
  auto &s = G->stack();
  if(s.size() < 2) {
    G->error = GL_STACK_UNDERFLOW;
    return;
  }
  s.pop_back();
}
void gemgl_glTranslatef(GLfloat x, GLfloat y, GLfloat z) { multMatrix(GLKMatrix4MakeTranslation(x, y, z)); }
void gemgl_glTranslated(GLdouble x, GLdouble y, GLdouble z) { gemgl_glTranslatef(x, y, z); }
void gemgl_glScalef(GLfloat x, GLfloat y, GLfloat z) { multMatrix(GLKMatrix4MakeScale(x, y, z)); }
void gemgl_glScaled(GLdouble x, GLdouble y, GLdouble z) { gemgl_glScalef(x, y, z); }
void gemgl_glRotatef(GLfloat a, GLfloat x, GLfloat y, GLfloat z)
{
  if(x || y || z) { // GLKit normalizes the axis: a zero axis would yield NaNs
    multMatrix(GLKMatrix4MakeRotation(GLKMathDegreesToRadians(a), x, y, z));
  }
}
void gemgl_glRotated(GLdouble a, GLdouble x, GLdouble y, GLdouble z) { gemgl_glRotatef(a, x, y, z); }
void gemgl_glFrustum(GLdouble l, GLdouble r, GLdouble b, GLdouble t, GLdouble n, GLdouble f)
{
  multMatrix(GLKMatrix4MakeFrustum(l, r, b, t, n, f));
}
void gemgl_glOrtho(GLdouble l, GLdouble r, GLdouble b, GLdouble t, GLdouble n, GLdouble f)
{
  multMatrix(GLKMatrix4MakeOrtho(l, r, b, t, n, f));
}

/* --- enable, attributes --- */
void gemgl_glEnable(GLenum cap) { setCap(cap, true); }
void gemgl_glDisable(GLenum cap) { setCap(cap, false); }
GLboolean gemgl_glIsEnabled(GLenum cap)
{
  bool *f = flag(cap);
  return f ? *f : isESCap(cap) ? glIsEnabled(cap) : GL_FALSE;
}
void gemgl_glPushAttrib(GLbitfield mask)
{
  Saved s;
  s.a = *G;
  s.mask = mask;
  for(GLenum c : esCaps) {
    s.caps.push_back({c, glIsEnabled(c)});
  }
  glGetIntegerv(GL_VIEWPORT, s.viewport);
  glGetIntegerv(GL_SCISSOR_BOX, s.scissor);
  glGetIntegerv(GL_BLEND_SRC_RGB, &s.blend[0]);
  glGetIntegerv(GL_BLEND_DST_RGB, &s.blend[1]);
  glGetIntegerv(GL_BLEND_SRC_ALPHA, &s.blend[2]);
  glGetIntegerv(GL_BLEND_DST_ALPHA, &s.blend[3]);
  glGetIntegerv(GL_BLEND_EQUATION_RGB, &s.blendEq);
  glGetIntegerv(GL_DEPTH_FUNC, &s.depthFunc);
  glGetIntegerv(GL_CULL_FACE_MODE, &s.cullMode);
  glGetIntegerv(GL_FRONT_FACE, &s.frontFace);
  glGetBooleanv(GL_DEPTH_WRITEMASK, &s.depthMask);
  glGetBooleanv(GL_COLOR_WRITEMASK, s.colorMask);
  glGetFloatv(GL_COLOR_CLEAR_VALUE, s.clear);
  glGetFloatv(GL_LINE_WIDTH, &s.lineWidth);
  G->attribs.push_back(s);
}
void gemgl_glPopAttrib(void)
{
  if(G->attribs.empty()) {
    G->error = GL_STACK_UNDERFLOW;
    return;
  }
  Saved s = G->attribs.back();
  G->attribs.pop_back();
  const Attrib &a = s.a;
  const GLbitfield m = s.mask;
  auto cap = [&](GLenum c) {
    for(auto &p : s.caps) {
      if(p.first == c) {
        p.second ? glEnable(c) : glDisable(c);
      }
    }
  };
  if(m & GL_ENABLE_BIT) {
    for(auto &p : s.caps) {
      cap(p.first);
    }
  }
  if(m & GL_CURRENT_BIT) {
    G->cur = a.cur;
    G->raster = a.raster, G->rasterValid = a.rasterValid, G->rasterColor = a.rasterColor;
  }
  if(m & (GL_ENABLE_BIT | GL_LIGHTING_BIT)) {
    G->lighting = a.lighting, G->colorMaterial = a.colorMaterial;
    for(int i = 0; i < LIGHTS; i++) {
      G->light[i].on = a.light[i].on;
    }
  }
  if(m & GL_LIGHTING_BIT) {
    std::copy(a.light, a.light + LIGHTS, G->light);
    G->twoSided = a.twoSided, G->modelAmbient = a.modelAmbient;
    G->matAmbient = a.matAmbient, G->matDiffuse = a.matDiffuse, G->matSpecular = a.matSpecular;
    G->matEmission = a.matEmission, G->shininess = a.shininess;
  }
  if(m & (GL_ENABLE_BIT | GL_FOG_BIT)) {
    G->fog = a.fog;
  }
  if(m & GL_FOG_BIT) {
    G->fogMode = a.fogMode, G->fogColor = a.fogColor, G->fogDensity = a.fogDensity;
    G->fogStart = a.fogStart, G->fogEnd = a.fogEnd;
  }
  if(m & (GL_ENABLE_BIT | GL_TEXTURE_BIT)) {
    std::copy(a.texOn, a.texOn + UNITS, G->texOn);
  }
  if(m & GL_TEXTURE_BIT) {
    std::copy(a.env, a.env + UNITS, G->env);
    std::copy(a.texName, a.texName + UNITS, G->texName);
    for(int i = 0; i < UNITS; i++) {
      glActiveTexture(GL_TEXTURE0 + i);
      glBindTexture(GL_TEXTURE_2D, a.texName[i]);
    }
    glActiveTexture(GL_TEXTURE0 + G->unit);
  }
  if(m & (GL_ENABLE_BIT | GL_TRANSFORM_BIT)) {
    G->normalize = a.normalize;
  }
  if(m & GL_TRANSFORM_BIT) {
    G->matrixMode = a.matrixMode;
  }
  if(m & (GL_ENABLE_BIT | GL_EVAL_BIT)) {
    G->autoNormal = a.autoNormal;
  }
  if(m & GL_POINT_BIT) {
    G->pointSize = a.pointSize;
  }
  if(m & GL_PIXEL_MODE_BIT) {
    G->zoomX = a.zoomX, G->zoomY = a.zoomY;
  }
  if(m & GL_POLYGON_BIT) {
    G->polygonMode = a.polygonMode;
    cap(GL_CULL_FACE);
    glCullFace(s.cullMode);
    glFrontFace(s.frontFace);
  }
  if(m & GL_LINE_BIT) {
    glLineWidth(s.lineWidth);
  }
  if(m & GL_VIEWPORT_BIT) {
    glViewport(s.viewport[0], s.viewport[1], s.viewport[2], s.viewport[3]);
  }
  if(m & GL_SCISSOR_BIT) {
    cap(GL_SCISSOR_TEST);
    glScissor(s.scissor[0], s.scissor[1], s.scissor[2], s.scissor[3]);
  }
  if(m & GL_COLOR_BUFFER_BIT) {
    cap(GL_BLEND);
    glBlendFuncSeparate(s.blend[0], s.blend[1], s.blend[2], s.blend[3]);
    glBlendEquation(s.blendEq);
    glColorMask(s.colorMask[0], s.colorMask[1], s.colorMask[2], s.colorMask[3]);
    glClearColor(s.clear[0], s.clear[1], s.clear[2], s.clear[3]);
  }
  if(m & GL_DEPTH_BUFFER_BIT) {
    cap(GL_DEPTH_TEST);
    glDepthFunc(s.depthFunc);
    glDepthMask(s.depthMask);
  }
}

/* --- light, material, fog --- */
void gemgl_glLightfv(GLenum id, GLenum name, const GLfloat *v)
{
  std::vector<GLfloat> c(v, v + lightDim(name));
  if(record([=] { light(id, name, c.data()); })) {
    return;
  }
  light(id, name, v);
}
void gemgl_glLightf(GLenum id, GLenum name, GLfloat v)
{
  if(lightDim(name) == 1) {
    gemgl_glLightfv(id, name, &v);
  }
}
void gemgl_glLighti(GLenum id, GLenum name, GLint v) { gemgl_glLightf(id, name, v); }
void gemgl_glLightModeli(GLenum name, GLint v)
{
  if(name == GL_LIGHT_MODEL_TWO_SIDE) {
    G->twoSided = v;
  }
}
void gemgl_glLightModelf(GLenum name, GLfloat v) { gemgl_glLightModeli(name, v); }
void gemgl_glLightModelfv(GLenum name, const GLfloat *v)
{
  if(name == GL_LIGHT_MODEL_AMBIENT) {
    G->modelAmbient = vec4(v);
  } else {
    gemgl_glLightModelf(name, v[0]);
  }
}
void gemgl_glMaterialfv(GLenum, GLenum name, const GLfloat *v)
{
  if(name == GL_SHININESS) {
    material(name, {v[0]});
  } else {
    material(name, {v[0], v[1], v[2], v[3]});
  }
}
void gemgl_glMaterialf(GLenum, GLenum name, GLfloat v)
{
  if(name == GL_SHININESS) {
    material(name, {v});
  }
}
void gemgl_glMateriali(GLenum f, GLenum name, GLint v) { gemgl_glMaterialf(f, name, v); }
void gemgl_glColorMaterial(GLenum, GLenum) {} // GLKit always tracks ambient+diffuse
void gemgl_glShadeModel(GLenum) {}            // ES interpolates; there is no flat mode
void gemgl_glFogfv(GLenum name, const GLfloat *v)
{
  switch(name) {
  case GL_FOG_MODE:    G->fogMode = v[0]; break;
  case GL_FOG_DENSITY: G->fogDensity = v[0]; break;
  case GL_FOG_START:   G->fogStart = v[0]; break;
  case GL_FOG_END:     G->fogEnd = v[0]; break;
  case GL_FOG_COLOR:   G->fogColor = vec4(v); break;
  }
}
void gemgl_glFogf(GLenum name, GLfloat v)
{
  if(name != GL_FOG_COLOR) {
    gemgl_glFogfv(name, &v);
  }
}
void gemgl_glFogi(GLenum name, GLint v) { gemgl_glFogf(name, v); }
void gemgl_glFogiv(GLenum name, const GLint *v)
{
  if(name == GL_FOG_COLOR) {
    G->fogColor = GLKVector4Make(NI(v[0]), NI(v[1]), NI(v[2]), NI(v[3]));
  } else {
    gemgl_glFogi(name, v[0]);
  }
}

/* --- textures --- */
void gemglx_ActiveTexture(GLenum t)
{
  unsigned u = t - GL_TEXTURE0;
  glActiveTexture(t);
  if(u < UNITS) {
    G->unit = u;
  }
}
void gemglx_ClientActiveTexture(GLenum t)
{
  unsigned u = t - GL_TEXTURE0;
  if(u < UNITS) {
    G->clientUnit = u;
  }
}
void gemgl_glBindTexture(GLenum target, GLuint t)
{
  if(record([=] { gemgl_glBindTexture(target, t); })) {
    return;
  }
  if(target == GL_TEXTURE_RECTANGLE) {
    return; // [pix_texture] starts out with it on Apple, and picks 2D once it has seen an image
  }
  if(target == GL_TEXTURE_2D) {
    G->texName[G->unit] = t;
  }
  glBindTexture(target, t);
}
void gemgl_glDeleteTextures(GLsizei n, const GLuint *t)
{
  for(GLsizei i = 0; i < n; i++) {
    std::replace(G->texName, G->texName + UNITS, t[i], 0u);
  }
  glDeleteTextures(n, t);
}
void gemgl_glGenTextures(GLsizei n, GLuint *t) { glGenTextures(n, t); }
GLboolean gemgl_glIsTexture(GLuint t) { return glIsTexture(t); }
void gemgl_glTexParameteri(GLenum target, GLenum name, GLint v)
{
  if(target == GL_TEXTURE_RECTANGLE) {
    return;
  }
  switch(name) {
  case GL_TEXTURE_WRAP_S: case GL_TEXTURE_WRAP_T:
    glTexParameteri(target, name, v == GL_CLAMP || v == GL_CLAMP_TO_BORDER ? GL_CLAMP_TO_EDGE : v);
    break;
  case GL_TEXTURE_MIN_FILTER: case GL_TEXTURE_MAG_FILTER:
    glTexParameteri(target, name, v);
    break;
  }
}
void gemgl_glTexParameterf(GLenum target, GLenum name, GLfloat v) { gemgl_glTexParameteri(target, name, v); }
void gemgl_glTexEnvi(GLenum target, GLenum name, GLint v)
{
  if(target == GL_TEXTURE_ENV && name == GL_TEXTURE_ENV_MODE) {
    G->env[G->unit] = v;
  }
}
void gemgl_glTexEnvf(GLenum target, GLenum name, GLfloat v) { gemgl_glTexEnvi(target, name, v); }
void gemgl_glTexImage2D(GLenum target, GLint level, GLint, GLsizei w, GLsizei h, GLint, GLenum format, GLenum type, const void *data)
{
  Pixels p;
  toES(p, w, h, format, type, data);
  glTexImage2D(target, level, internalFormat(p), w, h, 0, p.format, p.type, p.data);
}
void gemgl_glTexSubImage2D(GLenum target, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *data)
{
  Pixels p;
  toES(p, w, h, format, type, data);
  glTexSubImage2D(target, level, x, y, w, h, p.format, p.type, p.data);
}
void gemgl_glCopyTexImage2D(GLenum t, GLint l, GLenum, GLint x, GLint y, GLsizei w, GLsizei h, GLint)
{
  glCopyTexImage2D(t, l, GL_RGB, x, y, w, h, 0); // RGB works whether or not the view has alpha
}
void gemgl_glCopyTexSubImage2D(GLenum t, GLint l, GLint xo, GLint yo, GLint x, GLint y, GLsizei w, GLsizei h)
{
  glCopyTexSubImage2D(t, l, xo, yo, x, y, w, h);
}
void gemgl_glPixelStorei(GLenum name, GLint v)
{
  switch(name) {
  case GL_UNPACK_ROW_LENGTH: G->unpackRow = v; break;
  case GL_UNPACK_ALIGNMENT:  G->unpackAlign = v; break;
  case GL_PACK_ALIGNMENT:    G->packAlign = v; break;
  case GL_UNPACK_SKIP_ROWS: case GL_UNPACK_SKIP_PIXELS:
  case GL_PACK_ROW_LENGTH: case GL_PACK_SKIP_ROWS: case GL_PACK_SKIP_PIXELS: break;
  default: return; // GL_UNPACK_CLIENT_STORAGE_APPLE & co
  }
  glPixelStorei(name, v);
}
void gemgl_glPixelStoref(GLenum name, GLfloat v) { gemgl_glPixelStorei(name, v); }

void gemgl_glReadPixels(GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, void *out)
{
  if(!out || w <= 0 || h <= 0) {
    return;
  }
  std::vector<uint8_t> rgba(size_t(w) * h * 4);
  glReadPixels(x, y, w, h, GL_RGBA, GL_UNSIGNED_BYTE, rgba.data());
  const int n = components(format);
  const size_t item = type == GL_FLOAT ? 4 : 1;
  const size_t row = (w * n * item + G->packAlign - 1) / G->packAlign * G->packAlign;
  uint8_t m[4] = {0, 1, 2, 3};
  if(n == 4) {
    order4(format, type, m);
  } else if(format == GL_BGR_EXT) {
    m[0] = 2, m[2] = 0;
  }
  for(GLsizei j = 0; j < h; j++) {
    const uint8_t *s = &rgba[size_t(j) * w * 4];
    uint8_t *d = static_cast<uint8_t *>(out) + j * row;
    for(GLsizei i = 0; i < w; i++, s += 4, d += n * item) {
      for(int c = 0; c < n; c++) {
        uint8_t v = n >= 3 ? s[c] : c ? s[3] : uint8_t((s[0] * 77 + s[1] * 151 + s[2] * 28) >> 8);
        if(item == 4) {
          reinterpret_cast<float *>(d)[m[c]] = v / 255.f;
        } else {
          d[m[c]] = v;
        }
      }
    }
  }
}

/* --- raster operations: textured quads --- */
void gemgl_glPixelZoom(GLfloat x, GLfloat y) { G->zoomX = x, G->zoomY = y; }
void gemgl_glBitmap(GLsizei w, GLsizei h, GLfloat xo, GLfloat yo, GLfloat xmove, GLfloat ymove, const GLubyte *bits)
{
  if(bits && w > 0 && h > 0 && G->rasterValid) {
    std::vector<uint8_t> rgba(size_t(w) * h * 4, 255);
    for(GLsizei y = 0; y < h; y++) {
      for(GLsizei x = 0; x < w; x++) {
        rgba[(size_t(y) * w + x) * 4 + 3] = bits[y * ((w + 7) / 8) + x / 8] & (0x80 >> (x & 7)) ? 255 : 0;
      }
    }
    gemgl_drawAtRaster(rgba.data(), w, h, -xo, -yo, true);
  }
  G->raster.x += xmove;
  G->raster.y += ymove;
}
void gemgl_drawAtRaster(const void *rgba, GLsizei w, GLsizei h, GLfloat dx, GLfloat dy, bool tint)
{
  if(!G->rasterValid) {
    return;
  }
  GLint bound, unit, row;
  glGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
  glActiveTexture(GL_TEXTURE0);
  glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
  glGetIntegerv(GL_UNPACK_ROW_LENGTH, &row);
  glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
  GLuint t = tempTexture();
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, rgba);
  glPixelStorei(GL_UNPACK_ROW_LENGTH, row);
  GLboolean blend = glIsEnabled(GL_BLEND);
  if(tint && !blend) {
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
  }
  blit(t, G->raster.x + dx, G->raster.y + dy, w * (tint ? 1 : G->zoomX), h * (tint ? 1 : G->zoomY), G->raster.z, 1, 1,
       tint ? G->rasterColor : GLKVector4Make(1, 1, 1, 1));
  if(tint && !blend) {
    glDisable(GL_BLEND);
  }
  glDeleteTextures(1, &t);
  glBindTexture(GL_TEXTURE_2D, bound);
  glActiveTexture(unit);
}
void gemgl_glDrawPixels(GLsizei w, GLsizei h, GLenum format, GLenum type, const void *data)
{
  if(!data || w <= 0 || h <= 0) {
    return;
  }
  Pixels p;
  toES(p, w, h, format, type, data);
  if(p.type != GL_UNSIGNED_BYTE) {
    return;
  }
  const int n = components(p.format);
  if(n == 4) {
    gemgl_drawAtRaster(p.data, w, h, 0, 0, false);
    return;
  }
  const size_t row = ((G->unpackRow ? G->unpackRow : w) * n + G->unpackAlign - 1) / G->unpackAlign * G->unpackAlign;
  std::vector<uint8_t> rgba(size_t(w) * h * 4);
  for(GLsizei y = 0; y < h; y++) {
    const uint8_t *s = static_cast<const uint8_t *>(p.data) + y * row;
    uint8_t *d = &rgba[size_t(y) * w * 4];
    for(GLsizei x = 0; x < w; x++, s += n, d += 4) {
      d[0] = s[0], d[1] = s[n >= 3 ? 1 : 0], d[2] = s[n >= 3 ? 2 : 0], d[3] = n == 2 ? s[1] : 255;
    }
  }
  gemgl_drawAtRaster(rgba.data(), w, h, 0, 0, false);
}
void gemgl_glCopyPixels(GLint x, GLint y, GLsizei w, GLsizei h, GLenum type)
{
  if(type != GL_COLOR || w <= 0 || h <= 0 || !G->rasterValid) {
    return;
  }
  GLint bound, unit;
  glGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
  glActiveTexture(GL_TEXTURE0);
  glGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
  GLuint t = tempTexture();
  glCopyTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, x, y, w, h, 0);
  blit(t, G->raster.x, G->raster.y, w * G->zoomX, h * G->zoomY, G->raster.z, 1, 1, GLKVector4Make(1, 1, 1, 1));
  glDeleteTextures(1, &t);
  glBindTexture(GL_TEXTURE_2D, bound);
  glActiveTexture(unit);
}

/* --- display lists --- */
GLuint gemgl_glGenLists(GLsizei n)
{
  GLuint first = G->lists.empty() ? 1 : G->lists.rbegin()->first + 1;
  for(GLsizei i = 0; i < n; i++) {
    G->lists[first + i];
  }
  return first;
}
void gemgl_glNewList(GLuint id, GLenum mode)
{
  G->lists[id].clear();
  G->rec = &G->lists[id];
  G->recOnly = mode == GL_COMPILE;
}
void gemgl_glEndList(void) { G->rec = nullptr; }
void gemgl_glCallList(GLuint id)
{
  if(record([=] { gemgl_glCallList(id); })) {
    return;
  }
  auto it = G->lists.find(id);
  if(it == G->lists.end()) {
    return;
  }
  auto *rec = G->rec; // COMPILE_AND_EXECUTE: the call itself is recorded already
  G->rec = nullptr;
  for(auto &f : it->second) {
    f();
  }
  G->rec = rec;
}
void gemgl_glDeleteLists(GLuint id, GLsizei n)
{
  for(GLsizei i = 0; i < n; i++) {
    G->lists.erase(id + i);
  }
}
GLboolean gemgl_glIsList(GLuint id) { return G->lists.count(id) ? GL_TRUE : GL_FALSE; }

/* --- evaluators --- */
void gemgl_glMap2f(GLenum target, GLfloat u1, GLfloat u2, GLint ustride, GLint uorder, GLfloat v1, GLfloat v2, GLint vstride, GLint vorder, const GLfloat *p)
{
  Map m;
  m.dim = mapDim(target), m.uorder = uorder, m.vorder = vorder;
  m.u1 = u1, m.u2 = u2, m.v1 = v1, m.v2 = v2;
  for(int i = 0; i < uorder; i++) {
    for(int j = 0; j < vorder; j++) {
      const GLfloat *s = p + i * ustride + j * vstride;
      m.pts.insert(m.pts.end(), s, s + m.dim);
    }
  }
  G->maps2[target] = m;
}
void gemgl_glMap1f(GLenum target, GLfloat u1, GLfloat u2, GLint stride, GLint order, const GLfloat *p)
{
  Map m;
  m.dim = mapDim(target), m.uorder = order, m.vorder = 1;
  m.u1 = u1, m.u2 = u2;
  for(int i = 0; i < order; i++) {
    m.pts.insert(m.pts.end(), p + i * stride, p + i * stride + m.dim);
  }
  G->maps1[target] = m;
}
void gemgl_glMapGrid1f(GLint n, GLfloat a, GLfloat b) { G->grid1 = n, G->g1a = a, G->g1b = b; }
void gemgl_glMapGrid2f(GLint un, GLfloat u1, GLfloat u2, GLint vn, GLfloat v1, GLfloat v2)
{
  G->gridU = un, G->gu1 = u1, G->gu2 = u2, G->gridV = vn, G->gv1 = v1, G->gv2 = v2;
}
void gemgl_glEvalCoord1f(GLfloat u)
{
  GLKVector4 tex = G->cur.tex[0];
  if(const Map *t = activeMap(G->maps1, GL_MAP1_TEXTURE_COORD_2)) {
    G->cur.tex[0] = evalMap(*t, u, 0);
  }
  if(const Map *v = activeMap(G->maps1, GL_MAP1_VERTEX_3)) {
    emit(evalMap(*v, u, 0));
  }
  G->cur.tex[0] = tex;
}
void gemgl_glEvalCoord2f(GLfloat u, GLfloat v)
{
  Vertex saved = G->cur;
  if(const Map *t = activeMap(G->maps2, GL_MAP2_TEXTURE_COORD_2)) {
    G->cur.tex[0] = evalMap(*t, u, v);
  }
  if(const Map *m = activeMap(G->maps2, GL_MAP2_VERTEX_3)) {
    if(G->autoNormal) {
      const float du = (m->u2 - m->u1) * 1e-2f, dv = (m->v2 - m->v1) * 1e-2f;
      auto at = [&](float a, float b) { 
        GLKVector4 p = evalMap(*m, a, b);
        return GLKVector3Make(p.x, p.y, p.z);
      };
      GLKVector3 n = GLKVector3CrossProduct(GLKVector3Subtract(at(u + du, v), at(u - du, v)),
                                            GLKVector3Subtract(at(u, v + dv), at(u, v - dv)));
      if(GLKVector3Length(n) > 1e-12f) {
        G->cur.normal = GLKVector3Normalize(n);
      }
    }
    emit(evalMap(*m, u, v));
  }
  G->cur = saved;
}
void gemgl_glEvalCoord1fv(const GLfloat *u) { gemgl_glEvalCoord1f(u[0]); }
void gemgl_glEvalCoord1d(GLdouble u) { gemgl_glEvalCoord1f(u); }
void gemgl_glEvalCoord1dv(const GLdouble *u) { gemgl_glEvalCoord1f(u[0]); }
void gemgl_glEvalCoord2fv(const GLfloat *u) { gemgl_glEvalCoord2f(u[0], u[1]); }
void gemgl_glEvalCoord2d(GLdouble u, GLdouble v) { gemgl_glEvalCoord2f(u, v); }
void gemgl_glEvalCoord2dv(const GLdouble *u) { gemgl_glEvalCoord2f(u[0], u[1]); }
void gemgl_glEvalPoint1(GLint i) { gemgl_glEvalCoord1f(G->g1a + (G->g1b - G->g1a) * i / G->grid1); }
void gemgl_glEvalPoint2(GLint i, GLint j)
{
  gemgl_glEvalCoord2f(G->gu1 + (G->gu2 - G->gu1) * i / G->gridU, G->gv1 + (G->gv2 - G->gv1) * j / G->gridV);
}
void gemgl_glEvalMesh1(GLenum mode, GLint a, GLint b)
{
  gemgl_glBegin(mode == GL_POINT ? GL_POINTS : GL_LINE_STRIP);
  for(GLint i = a; i <= b; i++) {
    gemgl_glEvalPoint1(i);
  }
  gemgl_glEnd();
}
void gemgl_glEvalMesh2(GLenum mode, GLint i1, GLint i2, GLint j1, GLint j2)
{
  if(mode == GL_FILL) {
    for(GLint j = j1; j < j2; j++) {
      gemgl_glBegin(GL_QUAD_STRIP);
      for(GLint i = i1; i <= i2; i++) {
        gemgl_glEvalPoint2(i, j);
        gemgl_glEvalPoint2(i, j + 1);
      }
      gemgl_glEnd();
    }
    return;
  }
  for(GLint j = j1; j <= j2; j++) {
    gemgl_glBegin(mode == GL_POINT ? GL_POINTS : GL_LINE_STRIP);
    for(GLint i = i1; i <= i2; i++) {
      gemgl_glEvalPoint2(i, j);
    }
    gemgl_glEnd();
  }
  for(GLint i = i1; mode == GL_LINE && i <= i2; i++) {
    gemgl_glBegin(GL_LINE_STRIP);
    for(GLint j = j1; j <= j2; j++) {
      gemgl_glEvalPoint2(i, j);
    }
    gemgl_glEnd();
  }
}

/* --- queries --- */
void gemgl_glGetFloatv(GLenum name, GLfloat *v)
{
  switch(name) {
  case GL_MODELVIEW_MATRIX:  memcpy(v, G->mv.back().m, 64); break;
  case GL_PROJECTION_MATRIX: memcpy(v, G->proj.back().m, 64); break;
  case GL_TEXTURE_MATRIX:    memcpy(v, G->texM[G->unit].back().m, 64); break;
  case GL_COLOR_MATRIX:      memcpy(v, G->color.back().m, 64); break;
  case GL_CURRENT_COLOR:     memcpy(v, G->cur.color.v, 16); break;
  case GL_CURRENT_RASTER_POSITION: memcpy(v, G->raster.v, 16); break;
  case GL_POINT_SIZE:        *v = G->pointSize; break;
  default:                   glGetFloatv(name, v);
  }
}
void gemgl_glGetIntegerv(GLenum name, GLint *v)
{
  switch(name) {
  case GL_MAX_MODELVIEW_STACK_DEPTH: case GL_MAX_PROJECTION_STACK_DEPTH: case GL_MAX_TEXTURE_STACK_DEPTH:
  case GL_MAX_COLOR_MATRIX_STACK_DEPTH: *v = STACK; break;
  case GL_MODELVIEW_STACK_DEPTH:    *v = GLint(G->mv.size()); break;
  case GL_PROJECTION_STACK_DEPTH:   *v = GLint(G->proj.size()); break;
  case GL_TEXTURE_STACK_DEPTH:      *v = GLint(G->texM[G->unit].size()); break;
  case GL_COLOR_MATRIX_STACK_DEPTH: *v = GLint(G->color.size()); break;
  case GL_MATRIX_MODE:              *v = G->matrixMode; break;
  case GL_MAX_LIGHTS:               *v = LIGHTS; break;
  case GL_MAX_TEXTURE_UNITS: case GL_MAX_TEXTURE_COORDS: *v = UNITS; break;
  case GL_POLYGON_MODE:             v[0] = v[1] = G->polygonMode; break;
  case GL_CURRENT_PROGRAM:          *v = G->program; break;
  default:                          glGetIntegerv(name, v);
  }
}
void gemgl_glGetBooleanv(GLenum name, GLboolean *v)
{
  if(name == GL_STEREO || name == GL_DOUBLEBUFFER) {
    *v = name == GL_DOUBLEBUFFER;
  } else {
    glGetBooleanv(name, v);
  }
}
const GLubyte *gemgl_glGetString(GLenum name) { return glGetString(name); }
GLenum gemgl_glGetError(void)
{
  GLenum e = G->error;
  G->error = GL_NO_ERROR;
  return e ? e : glGetError();
}

/* --- one-to-one --- */
void gemgl_glClear(GLbitfield m) { glClear(m & (GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT)); }
void gemgl_glClearColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a) { glClearColor(r, g, b, a); }
void gemgl_glClearDepth(GLdouble d) { glClearDepthf(d); }
void gemgl_glClearStencil(GLint s) { glClearStencil(s); }
void gemgl_glViewport(GLint x, GLint y, GLsizei w, GLsizei h) { glViewport(x, y, w, h); }
void gemgl_glScissor(GLint x, GLint y, GLsizei w, GLsizei h) { glScissor(x, y, w, h); }
void gemgl_glBlendFunc(GLenum s, GLenum d)
{
  if(record([=] { gemgl_glBlendFunc(s, d); })) {
    return;
  }
  glBlendFunc(s, d);
}
void gemgl_glColorMask(GLboolean r, GLboolean g, GLboolean b, GLboolean a) { glColorMask(r, g, b, a); }
void gemgl_glDepthMask(GLboolean f) { glDepthMask(f); }
void gemgl_glDepthFunc(GLenum f) { glDepthFunc(f); }
void gemgl_glDepthRange(GLdouble n, GLdouble f) { glDepthRangef(n, f); }
void gemgl_glCullFace(GLenum f) { glCullFace(f); }
void gemgl_glFrontFace(GLenum f) { glFrontFace(f); }
void gemgl_glLineWidth(GLfloat w)
{
  if(w > 0 && !record([=] { gemgl_glLineWidth(w); })) {
    glLineWidth(w);
  }
}
void gemgl_glPointSize(GLfloat s) { G->pointSize = s; } // seen by GLSL programs only: GLKBaseEffect draws 1px points
void gemgl_glPolygonMode(GLenum, GLenum mode) { G->polygonMode = mode; }
void gemgl_glPolygonOffset(GLfloat f, GLfloat u) { glPolygonOffset(f, u); }
void gemgl_glStencilFunc(GLenum f, GLint r, GLuint m) { glStencilFunc(f, r, m); }
void gemgl_glStencilOp(GLenum a, GLenum b, GLenum c) { glStencilOp(a, b, c); }
void gemgl_glStencilMask(GLuint m) { glStencilMask(m); }
void gemgl_glHint(GLenum target, GLenum mode)
{
  if(target == GL_GENERATE_MIPMAP_HINT || target == GL_FRAGMENT_SHADER_DERIVATIVE_HINT) {
    glHint(target, mode);
  }
}
void gemgl_glFlush(void) { glFlush(); }
void gemgl_glFinish(void) { glFinish(); }
void gemgl_glDrawBuffer(GLenum) {} // the GLKView has exactly one buffer to draw to
void gemgl_glReadBuffer(GLenum) {}

/* --- framebuffers and programs --- */
void gemglx_BindFramebuffer(GLenum target, GLuint fbo)
{
  glBindFramebuffer(target, fbo ? fbo : G->defaultFBO); // on iOS the screen is not framebuffer 0
}
void gemglx_FramebufferTexture2D(GLenum t, GLenum a, GLenum tt, GLuint tex, GLint level)
{
  glFramebufferTexture2D(t, a, tt, tex, level);
}
void gemglx_ShaderSource(GLuint shader, GLsizei n, const GLchar *const *str, const GLint *len)
{
  std::string s;
  for(GLsizei i = 0; i < n; i++) {
    s += len && len[i] >= 0 ? std::string(str[i], len[i]) : std::string(str[i]);
  }
  GLint type;
  glGetShaderiv(shader, GL_SHADER_TYPE, &type);
  s = translate(s, type == GL_VERTEX_SHADER);
  const GLchar *p = s.c_str();
  glShaderSource(shader, 1, &p, nullptr);
}
void gemglx_LinkProgram(GLuint p)
{
  glBindAttribLocation(p, GLKVertexAttribPosition, "gem_Vertex");
  glBindAttribLocation(p, GLKVertexAttribNormal, "gem_Normal");
  glBindAttribLocation(p, GLKVertexAttribColor, "gem_Color");
  glBindAttribLocation(p, GLKVertexAttribTexCoord0, "gem_MultiTexCoord0");
  glBindAttribLocation(p, GLKVertexAttribTexCoord1, "gem_MultiTexCoord1");
  glLinkProgram(p);
  G->programs[p] = {glGetUniformLocation(p, "gem_ModelViewProjectionMatrix"), glGetUniformLocation(p, "gem_ModelViewMatrix"),
                    glGetUniformLocation(p, "gem_ProjectionMatrix"), glGetUniformLocation(p, "gem_NormalMatrix"),
                    glGetUniformLocation(p, "gem_TextureMatrix"), glGetUniformLocation(p, "gem_PointSize")
                   };
}
void gemglx_UseProgram(GLuint p)
{
  G->program = p;
  glUseProgram(p);
}
} // extern "C"
