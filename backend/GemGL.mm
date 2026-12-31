// The part of desktop OpenGL 1.x that Gem draws with. This file keeps the fixed-function state (matrices, lights,
// display lists, glBegin/glEnd, evaluators...) and turns it into draws; MetalGL.mm does everything else.
// All calls happen with Pd locked.
//
// Not covered: clip planes, texgen, more than 2 texture units, GL_BLEND/GL_COMBINE texture environments (treated as modulate).
#import <Accelerate/Accelerate.h>
#include "MetalGL.h"
#include "GemGL.h"
#include <algorithm>
#include <array>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#undef GL_TEXTURE_RECTANGLE
#define GL_TEXTURE_RECTANGLE 0x84F5

namespace
{
enum { UNITS = 2, LIGHTS = 8, STACK = 32 };

struct Vertex {
  Vec4 pos;
  Vec3 normal;
  Vec4 color;
  Vec4 tex[UNITS];
};
struct Array {
  bool on = false;
  GLint size = 4;
  GLenum type = GL_FLOAT;
  GLsizei stride = 0;
  const void *ptr = nullptr;
  GLuint vbo = 0;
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
  bool twoSided = false, alphaTest = false;
  GLenum alphaFunc = GL_ALWAYS;
  GLfloat alphaRef = 0;
  Vec4 modelAmbient = {{.2f, .2f, .2f, 1}};
  GemLight light[LIGHTS];
  GemMaterial mat;
  GLenum fogMode = GL_EXP;
  GemFog fogP;
  bool texOn[UNITS] = {};
  GLuint texName[UNITS] = {};
  GLenum env[UNITS] = {GL_MODULATE, GL_MODULATE};
  GLenum polygonMode = GL_FILL, matrixMode = GL_MODELVIEW;
  GLfloat pointSize = 1;
  Vec4 raster = {{0, 0, 0, 1}}; // window coordinates
  bool rasterValid = true;
  Vec4 rasterColor = {{1, 1, 1, 1}};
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
struct State : Attrib {
  std::vector<Mat4> mv, proj, texM[UNITS], color;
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
  GLenum error = GL_NO_ERROR;

  State()
  {
    cur.pos = Vec4Make(0, 0, 0, 1);
    cur.normal = Vec3Make(0, 0, 1);
    cur.color = Vec4Make(1, 1, 1, 1);
    for(auto &t : cur.tex) {
      t = Vec4Make(0, 0, 0, 1);
    }
    for(int i = 0; i < LIGHTS; i++) {
      float v = i ? 0.f : 1.f;
      light[i].diffuse = light[i].specular = Vec4Make(v, v, v, 1);
    }
    mv = proj = color = {Mat4Identity};
    for(auto &t : texM) {
      t = {Mat4Identity};
    }
  }
  std::vector<Mat4> &stack()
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

Vec4 vec4(const GLfloat *v)
{
  return Vec4Make(v[0], v[1], v[2], v[3]);
}
bool identity(const Mat4 &m)
{
  return !memcmp(m.m, Mat4Identity.m, sizeof(m.m));
}

/* ------------------------------------------------ drawing ---- */

void attribPointer(GLuint idx, const Array &a, Vec4 fallback)
{
  if(a.on) {
    mglBindBuffer(GL_ARRAY_BUFFER, a.vbo);
    mglEnableVertexAttribArray(idx);
    GLboolean norm = a.type != GL_FLOAT && (idx == ATTR_COLOR || idx == ATTR_NORMAL);
    mglVertexAttribPointer(idx, a.size, a.type, norm, a.stride, a.ptr);
  } else {
    mglDisableVertexAttribArray(idx);
    mglVertexAttrib4fv(idx, fallback.v);
  }
}

GLint program()
{
  GLint p;
  mglGetIntegerv(GL_CURRENT_PROGRAM, &p);
  return p;
}

// the state as shaders see it
GemState fixedState()
{
  GemState f = {};
  f.mv = G->mv.back();
  f.proj = G->proj.back();
  f.mvp = Mat4Multiply(f.proj, f.mv);
  f.normal = Mat4Normal(f.mv);
  f.lighting = G->lighting;
  f.colorMaterial = G->colorMaterial;
  f.twoSided = G->twoSided;
  f.modelAmbient = G->modelAmbient;
  f.material = G->mat;
  for(int i = 0; i < LIGHTS; i++) {
    GemLight &l = f.light[i] = G->light[i];
    l.spotCosCutoff = cosf(l.spotCutoff * float(M_PI) / 180);
    Vec3 h = Vec3Normalize({{l.position.x, l.position.y, l.position.z}});
    h = Vec3Normalize({{h.x, h.y, h.z + 1}});
    l.halfVector = Vec4Make(h.x, h.y, h.z, 0);
  }
  for(int i = 0; i < UNITS; i++) {
    const GLenum e = G->env[i];
    f.texM[i] = G->texM[i].back();
    f.tex[i] = G->texOn[i] && mtlTexReady(i);
    f.env[i] = e == GL_REPLACE ? 1 : e == GL_DECAL ? 2 : e == GL_ADD ? 3 : 0;
  }
  f.fog = G->fogP;
  f.fog.scale = f.fog.end != f.fog.start ? 1 / (f.fog.end - f.fog.start) : 0;
  f.fogMode = !G->fog ? 0 : G->fogMode == GL_LINEAR ? 1 : G->fogMode == GL_EXP2 ? 3 : 2;
  f.alphaFunc = G->alphaTest ? int(G->alphaFunc) - GL_NEVER + 1 : 0;
  f.alphaRef = G->alphaRef;
  f.pointSize = G->pointSize;
  return f;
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
  GLenum m = mode;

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
    m = G->polygonMode == GL_LINE ? GL_LINES : GL_POINTS;
  } else if(mode == GL_QUADS) {
    for(int i = 0; i + 3 < n; i += 4) {
      for(int k : {0, 1, 2, 0, 2, 3}) {
        out.push_back(at(i + k));
      }
    }
    m = GL_TRIANGLES;
  } else {
    if(mode == GL_QUAD_STRIP) {
      m = GL_TRIANGLE_STRIP;
      n &= ~1;
    } else if(mode == GL_POLYGON) {
      m = GL_TRIANGLE_FAN;
    }
    if(idx) {
      out.assign(idx, idx + n);
    }
  }

  if(out.empty() && idx) {
    return; // fewer corners than one face
  }
  mtlDraw(m, first, out.empty() ? n : GLsizei(out.size()), out.empty() ? nullptr : out.data(), fixedState());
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
  mglGetIntegerv(GL_ARRAY_BUFFER_BINDING, &oldVBO);
  attribPointer(ATTR_VERTEX, arr(&v[0].pos, 4), {});
  attribPointer(ATTR_NORMAL, arr(&v[0].normal, 3), {});
  attribPointer(ATTR_COLOR, arr(&v[0].color, 4), {});
  attribPointer(ATTR_TEX0, arr(&v[0].tex[0], 4), {});
  attribPointer(ATTR_TEX1, arr(&v[0].tex[1], 4), {});
  drawPrimitive(mode, 0, GLsizei(v.size()), nullptr);
  for(GLuint i = ATTR_VERTEX; i <= ATTR_TEX1; i++) {
    mglDisableVertexAttribArray(i);
  }
  mglBindBuffer(GL_ARRAY_BUFFER, oldVBO);
}

void drawClientArrays(GLenum mode, GLint first, GLsizei n, const GLuint *idx)
{
  if(!G->vertex.on) {
    return;
  }
  GLint oldVBO, oldIBO;
  mglGetIntegerv(GL_ARRAY_BUFFER_BINDING, &oldVBO);
  mglGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &oldIBO);
  attribPointer(ATTR_VERTEX, G->vertex, G->cur.pos);
  attribPointer(ATTR_NORMAL, G->normalA, Vec4Make(G->cur.normal.x, G->cur.normal.y, G->cur.normal.z, 0));
  attribPointer(ATTR_COLOR, G->colorA, G->cur.color);
  attribPointer(ATTR_TEX0, G->texA[0], G->cur.tex[0]);
  attribPointer(ATTR_TEX1, G->texA[1], G->cur.tex[1]);
  // shortcut: the texture matrix is not applied to client arrays (neither fixed function nor glBegin needs it), only to
  // glBegin/glEnd geometry and to GLSL programs; transform the coordinates here if a patch needs it
  drawPrimitive(mode, first, n, idx);
  for(GLuint i = ATTR_VERTEX; i <= ATTR_TEX1; i++) {
    mglDisableVertexAttribArray(i);
  }
  mglBindBuffer(GL_ARRAY_BUFFER, oldVBO);
  mglBindBuffer(GL_ELEMENT_ARRAY_BUFFER, oldIBO);
}

/* ------------------------------------------------ pixels ---- */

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
// Gem's pixel layouts -> tightly packed RGBA, bytes or half floats
struct Pixels {
  bool half = false, alpha = true;
  std::vector<uint8_t> buf;
  const void *data() const { return buf.empty() ? nullptr : buf.data(); }
};
bool convert(Pixels &p, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *data)
{
  const int n = components(format);
  p.half = type == GL_FLOAT || type == GL_DOUBLE;
  p.alpha = n == 4 || n == 2 || format == GL_ALPHA;
  if(!data || w <= 0 || h <= 0) {
    return true;
  }
  if(!bytes(type) && !p.half) {
    static int once;
    if(!once++) {
      gemgl_unsupported("this pixel type");
    }
    return false;
  }
  const size_t item = type == GL_DOUBLE ? 8 : type == GL_FLOAT ? 4 : 1, a = G->unpackAlign;
  const size_t row = ((G->unpackRow ? G->unpackRow : w) * n * item + a - 1) / a * a;
  p.buf.resize(size_t(w) * h * (p.half ? 8 : 4));
  uint8_t m[4] = {0, 1, 2, 3};
  if(n == 4) {
    order4(format, type, m);
    if(!p.half) {
      vImage_Buffer in = {const_cast<void *>(data), vImagePixelCount(h), vImagePixelCount(w), row};
      vImage_Buffer out = {p.buf.data(), in.height, in.width, size_t(w) * 4};
      vImagePermuteChannels_ARGB8888(&in, &out, m, kvImageNoFlags);
      return true;
    }
  } else if(n == 3) {
    m[0] = format == GL_BGR_EXT ? 2 : 0, m[2] = 2 - m[0];
  } else {
    m[1] = m[2] = 0, m[3] = n - 1;
  }
  const int none = 4, black = 5; // no such component: alpha is 1; GL_ALPHA has no color
  if(n == 3 || (n == 1 && format != GL_ALPHA)) {
    m[3] = none;
  }
  if(format == GL_ALPHA) {
    m[0] = m[1] = m[2] = black;
  }
  for(GLsizei y = 0; y < h; y++) {
    const uint8_t *s = static_cast<const uint8_t *>(data) + y * row;
    uint8_t *d = &p.buf[size_t(y) * w * (p.half ? 8 : 4)];
    for(GLsizei x = 0; x < w * 4; x++) {
      const int c = m[x & 3], i = x / 4 * n + c;
      if(p.half) {
        reinterpret_cast<__fp16 *>(d)[x] = c == none ? 1 : c == black ? 0 : item == 8 ? __fp16(reinterpret_cast<const double *>(s)[i]) : __fp16(reinterpret_cast<const float *>(s)[i]);
      } else {
        d[x] = c == none ? 255 : c == black ? 0 : s[i];
      }
    }
  }
  return true;
}

GLuint tempTexture(GLsizei w, GLsizei h, const void *rgba)
{
  GLuint t;
  mglGenTextures(1, &t);
  mglBindTexture(GL_TEXTURE_2D, t);
  mglTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
  mglTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  if(rgba) {
    mtlTexImage(w, h, false, true, rgba);
  }
  return t;
}
// draw the texture bound to unit 0 as a rectangle in window coordinates, origin bottom left
void blit(float x, float y, float w, float h, float z, Vec4 color)
{
  GLint vp[4];
  mglGetIntegerv(GL_VIEWPORT, vp);
  const GLint p = program();
  GemState f = {};
  f.mvp = Mat4MakeOrtho(vp[0], vp[0] + vp[2], vp[1], vp[1] + vp[3], 0, 1);
  f.mv = f.proj = f.normal = f.texM[0] = f.texM[1] = Mat4Identity;
  f.tex[0] = 1;
  const float quad[] = {x, y, -z, 0, 0, x + w, y, -z, 1, 0, x, y + h, -z, 0, 1, x + w, y + h, -z, 1, 1};
  Array pos, tex, off;
  pos.on = tex.on = true;
  pos.size = 3, tex.size = 2;
  pos.stride = tex.stride = 5 * sizeof(float);
  pos.ptr = quad, tex.ptr = quad + 3;
  GLint vbo;
  mglGetIntegerv(GL_ARRAY_BUFFER_BINDING, &vbo);
  attribPointer(ATTR_VERTEX, pos, {});
  attribPointer(ATTR_NORMAL, off, {});
  attribPointer(ATTR_COLOR, off, color);
  attribPointer(ATTR_TEX0, tex, {});
  attribPointer(ATTR_TEX1, off, {});
  const GLboolean cull = mglIsEnabled(GL_CULL_FACE);
  mglDisable(GL_CULL_FACE);
  mglUseProgram(0);
  mtlDraw(GL_TRIANGLE_STRIP, 0, 4, nullptr, f);
  mglUseProgram(p);
  if(cull) {
    mglEnable(GL_CULL_FACE);
  }
  mglDisableVertexAttribArray(ATTR_VERTEX);
  mglDisableVertexAttribArray(ATTR_TEX0);
  mglBindBuffer(GL_ARRAY_BUFFER, vbo);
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
Vec4 evalMap(const Map &m, float u, float v)
{
  u = (u - m.u1) / (m.u2 - m.u1);
  v = m.vorder > 1 ? (v - m.v1) / (m.v2 - m.v1) : 0;
  Vec4 r = {{0, 0, 0, 1}};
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
void emit(Vec4 p)
{
  G->cur.pos = p;
  if(!G->inBegin) {
    return;
  }
  Vertex v = G->cur;
  for(int i = 0; i < UNITS; i++) {
    if(!identity(G->texM[i].back()) && !program()) {
      v.tex[i] = Mat4MultiplyVector4(G->texM[i].back(), v.tex[i]);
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
  case GL_ALPHA_TEST:     return &G->alphaTest;
  case GL_AUTO_NORMAL:    return &G->autoNormal;
  case GL_TEXTURE_2D:     return &G->texOn[G->unit];
  default:
    return nullptr;
  }
}
const GLenum drawCaps[] = {GL_BLEND, GL_DEPTH_TEST, GL_CULL_FACE, GL_SCISSOR_TEST, GL_STENCIL_TEST, GL_DITHER,
                         GL_POLYGON_OFFSET_FILL, GL_SAMPLE_ALPHA_TO_COVERAGE, GL_SAMPLE_COVERAGE
                        };
bool isDrawCap(GLenum cap)
{
  return std::find(std::begin(drawCaps), std::end(drawCaps), cap) != std::end(drawCaps);
}
void setCap(GLenum cap, bool on)
{
  if(record([=] { setCap(cap, on); })) {
    return;
  }
  if(bool *f = flag(cap)) {
    *f = on;
  } else if(cap >= GL_LIGHT0 && cap < GL_LIGHT0 + LIGHTS) {
    G->light[cap - GL_LIGHT0].on = on;
  } else if(isDrawCap(cap)) {
    on ? mglEnable(cap) : mglDisable(cap);
  }
}
void multMatrix(Mat4 m)
{
  if(record([=] { multMatrix(m); })) {
    return;
  }
  Mat4 &t = G->stack().back();
  t = Mat4Multiply(t, m);
}
void material(GLenum name, std::array<GLfloat, 4> v)
{
  if(record([=] { material(name, v); })) {
    return;
  }
  Vec4 c = vec4(v.data());
  switch(name) {
  case GL_AMBIENT:   G->mat.ambient = c; break;
  case GL_DIFFUSE:   G->mat.diffuse = c; break;
  case GL_SPECULAR:  G->mat.specular = c; break;
  case GL_EMISSION:  G->mat.emission = c; break;
  case GL_SHININESS: G->mat.shininess = v[0]; break;
  case GL_AMBIENT_AND_DIFFUSE: G->mat.ambient = G->mat.diffuse = c; break;
  }
}
void light(GLenum id, GLenum name, const GLfloat *v)
{
  if(id < GL_LIGHT0 || id >= GL_LIGHT0 + LIGHTS) {
    return;
  }
  GemLight &l = G->light[id - GL_LIGHT0];
  const Mat4 &mv = G->mv.back();
  switch(name) {
  case GL_AMBIENT:  l.ambient = vec4(v); break;
  case GL_DIFFUSE:  l.diffuse = vec4(v); break;
  case GL_SPECULAR: l.specular = vec4(v); break;
  case GL_POSITION: l.position = Mat4MultiplyVector4(mv, vec4(v)); break;
  case GL_SPOT_DIRECTION:
    l.spotDirection = Mat4MultiplyVector3(mv, Vec3Make(v[0], v[1], v[2]));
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

} // namespace

/* ================================================ API ==== */

void gemgl_reset(void)
{
  delete G;
  G = new State;
  mtlReset();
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
  G->cur.color = Vec4Make(r, g, b, a);
}
void gemgl_glNormal3f(GLfloat x, GLfloat y, GLfloat z)
{
  G->cur.normal = Vec3Make(x, y, z);
}
void gemgl_glTexCoord4f(GLfloat s, GLfloat t, GLfloat r, GLfloat q)
{
  G->cur.tex[0] = Vec4Make(s, t, r, q);
}
void gemgl_glVertex4f(GLfloat x, GLfloat y, GLfloat z, GLfloat w)
{
  emit(Vec4Make(x, y, z, w));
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
  Vec4 c = Mat4MultiplyVector4(Mat4Multiply(G->proj.back(), G->mv.back()), Vec4Make(x, y, z, w));
  G->rasterValid = c.w > 0 && fabsf(c.x) <= c.w && fabsf(c.y) <= c.w && fabsf(c.z) <= c.w;
  G->rasterColor = G->cur.color;
  if(!G->rasterValid) {
    return;
  }
  GLint vp[4];
  mglGetIntegerv(GL_VIEWPORT, vp);
  G->raster = Vec4Make(vp[0] + (c.x / c.w + 1) * vp[2] / 2, vp[1] + (c.y / c.w + 1) * vp[3] / 2, (c.z / c.w + 1) / 2, 1);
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
    G->cur.tex[u] = Vec4Make(s, t, r, q);
  }
}
void gemglx_MultiTexCoord2f(GLenum unit, GLfloat s, GLfloat t) { gemglx_MultiTexCoord4f(unit, s, t, 0, 1); }

/* --- client arrays --- */
static void setArray(Array &a, GLint size, GLenum type, GLsizei stride, const void *ptr)
{
  GLint vbo;
  mglGetIntegerv(GL_ARRAY_BUFFER_BINDING, &vbo);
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
  mglGetIntegerv(GL_ELEMENT_ARRAY_BUFFER_BINDING, &ibo);
  size_t sz = type == GL_UNSIGNED_INT ? 4 : type == GL_UNSIGNED_SHORT ? 2 : 1;
  const void *p = indices;
  if(ibo) {
    const size_t at = reinterpret_cast<size_t>(indices);
    GLint size;
    mglGetBufferParameteriv(GL_ELEMENT_ARRAY_BUFFER, GL_BUFFER_SIZE, &size);
    p = at + n * sz <= size_t(size) ? static_cast<const char *>(mglMapBuffer(GL_ELEMENT_ARRAY_BUFFER, GL_READ_ONLY)) + at : nullptr;
  }
  if(!p) {
    return;
  }
  std::vector<GLuint> idx(n);
  for(GLsizei i = 0; i < n; i++) {
    idx[i] = sz == 4 ? static_cast<const GLuint *>(p)[i] : sz == 2 ? static_cast<const GLushort *>(p)[i] : static_cast<const GLubyte *>(p)[i];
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
  Mat4 k = Mat4MakeWithArray(const_cast<GLfloat *>(m));
  if(record([=] { G->stack().back() = k; })) {
    return;
  }
  G->stack().back() = k;
}
void gemgl_glLoadIdentity(void) { gemgl_glLoadMatrixf(Mat4Identity.m); }
void gemgl_glMultMatrixf(const GLfloat *m) { multMatrix(Mat4MakeWithArray(const_cast<GLfloat *>(m))); }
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
  Mat4 top = s.back();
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
void gemgl_glTranslatef(GLfloat x, GLfloat y, GLfloat z) { multMatrix(Mat4MakeTranslation(x, y, z)); }
void gemgl_glTranslated(GLdouble x, GLdouble y, GLdouble z) { gemgl_glTranslatef(x, y, z); }
void gemgl_glScalef(GLfloat x, GLfloat y, GLfloat z) { multMatrix(Mat4MakeScale(x, y, z)); }
void gemgl_glScaled(GLdouble x, GLdouble y, GLdouble z) { gemgl_glScalef(x, y, z); }
void gemgl_glRotatef(GLfloat a, GLfloat x, GLfloat y, GLfloat z)
{
  if(x || y || z) {
    multMatrix(Mat4MakeRotation(a * float(M_PI) / 180, x, y, z));
  }
}
void gemgl_glRotated(GLdouble a, GLdouble x, GLdouble y, GLdouble z) { gemgl_glRotatef(a, x, y, z); }
void gemgl_glFrustum(GLdouble l, GLdouble r, GLdouble b, GLdouble t, GLdouble n, GLdouble f)
{
  multMatrix(Mat4MakeFrustum(l, r, b, t, n, f));
}
void gemgl_glOrtho(GLdouble l, GLdouble r, GLdouble b, GLdouble t, GLdouble n, GLdouble f)
{
  multMatrix(Mat4MakeOrtho(l, r, b, t, n, f));
}

/* --- enable, attributes --- */
void gemgl_glEnable(GLenum cap) { setCap(cap, true); }
void gemgl_glDisable(GLenum cap) { setCap(cap, false); }
GLboolean gemgl_glIsEnabled(GLenum cap)
{
  if(cap >= GL_LIGHT0 && cap < GL_LIGHT0 + LIGHTS) {
    return G->light[cap - GL_LIGHT0].on != 0;
  }
  bool *f = flag(cap);
  return f ? *f : isDrawCap(cap) ? mglIsEnabled(cap) : GL_FALSE;
}
void gemgl_glPushAttrib(GLbitfield mask)
{
  Saved s;
  s.a = *G;
  s.mask = mask;
  for(GLenum c : drawCaps) {
    s.caps.push_back({c, mglIsEnabled(c)});
  }
  mglGetIntegerv(GL_VIEWPORT, s.viewport);
  mglGetIntegerv(GL_SCISSOR_BOX, s.scissor);
  mglGetIntegerv(GL_BLEND_SRC_RGB, &s.blend[0]);
  mglGetIntegerv(GL_BLEND_DST_RGB, &s.blend[1]);
  mglGetIntegerv(GL_BLEND_SRC_ALPHA, &s.blend[2]);
  mglGetIntegerv(GL_BLEND_DST_ALPHA, &s.blend[3]);
  mglGetIntegerv(GL_BLEND_EQUATION, &s.blendEq);
  mglGetIntegerv(GL_DEPTH_FUNC, &s.depthFunc);
  mglGetIntegerv(GL_CULL_FACE_MODE, &s.cullMode);
  mglGetIntegerv(GL_FRONT_FACE, &s.frontFace);
  mglGetBooleanv(GL_DEPTH_WRITEMASK, &s.depthMask);
  mglGetBooleanv(GL_COLOR_WRITEMASK, s.colorMask);
  mglGetFloatv(GL_COLOR_CLEAR_VALUE, s.clear);
  mglGetFloatv(GL_LINE_WIDTH, &s.lineWidth);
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
        p.second ? mglEnable(c) : mglDisable(c);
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
    G->mat = a.mat;
  }
  if(m & (GL_ENABLE_BIT | GL_FOG_BIT)) {
    G->fog = a.fog;
  }
  if(m & GL_FOG_BIT) {
    G->fogMode = a.fogMode, G->fogP = a.fogP;
  }
  if(m & (GL_ENABLE_BIT | GL_TEXTURE_BIT)) {
    std::copy(a.texOn, a.texOn + UNITS, G->texOn);
  }
  if(m & GL_TEXTURE_BIT) {
    std::copy(a.env, a.env + UNITS, G->env);
    std::copy(a.texName, a.texName + UNITS, G->texName);
    for(int i = 0; i < UNITS; i++) {
      mglActiveTexture(GL_TEXTURE0 + i);
      mglBindTexture(GL_TEXTURE_2D, a.texName[i]);
    }
    mglActiveTexture(GL_TEXTURE0 + G->unit);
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
    mglCullFace(s.cullMode);
    mglFrontFace(s.frontFace);
  }
  if(m & GL_LINE_BIT) {
    mglLineWidth(s.lineWidth);
  }
  if(m & GL_VIEWPORT_BIT) {
    mglViewport(s.viewport[0], s.viewport[1], s.viewport[2], s.viewport[3]);
  }
  if(m & GL_SCISSOR_BIT) {
    cap(GL_SCISSOR_TEST);
    mglScissor(s.scissor[0], s.scissor[1], s.scissor[2], s.scissor[3]);
  }
  if(m & (GL_ENABLE_BIT | GL_COLOR_BUFFER_BIT)) {
    G->alphaTest = a.alphaTest;
  }
  if(m & GL_COLOR_BUFFER_BIT) {
    G->alphaFunc = a.alphaFunc, G->alphaRef = a.alphaRef;
    cap(GL_BLEND);
    mglBlendFuncSeparate(s.blend[0], s.blend[1], s.blend[2], s.blend[3]);
    mglBlendEquation(s.blendEq);
    mglColorMask(s.colorMask[0], s.colorMask[1], s.colorMask[2], s.colorMask[3]);
    mglClearColor(s.clear[0], s.clear[1], s.clear[2], s.clear[3]);
  }
  if(m & GL_DEPTH_BUFFER_BIT) {
    cap(GL_DEPTH_TEST);
    mglDepthFunc(s.depthFunc);
    mglDepthMask(s.depthMask);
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
void gemgl_glColorMaterial(GLenum, GLenum) {} // always tracks ambient+diffuse
void gemgl_glShadeModel(GLenum) {}            // always smooth
void gemgl_glFogfv(GLenum name, const GLfloat *v)
{
  switch(name) {
  case GL_FOG_MODE:    G->fogMode = v[0]; break;
  case GL_FOG_DENSITY: G->fogP.density = v[0]; break;
  case GL_FOG_START:   G->fogP.start = v[0]; break;
  case GL_FOG_END:     G->fogP.end = v[0]; break;
  case GL_FOG_COLOR:   G->fogP.color = vec4(v); break;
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
    G->fogP.color = Vec4Make(NI(v[0]), NI(v[1]), NI(v[2]), NI(v[3]));
  } else {
    gemgl_glFogi(name, v[0]);
  }
}

/* --- textures --- */
void gemglx_ActiveTexture(GLenum t)
{
  unsigned u = t - GL_TEXTURE0;
  mglActiveTexture(t);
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
  mglBindTexture(target, t);
}
void gemgl_glDeleteTextures(GLsizei n, const GLuint *t)
{
  for(GLsizei i = 0; i < n; i++) {
    std::replace(G->texName, G->texName + UNITS, t[i], 0u);
  }
  mglDeleteTextures(n, t);
}
void gemgl_glGenTextures(GLsizei n, GLuint *t) { mglGenTextures(n, t); }
GLboolean gemgl_glIsTexture(GLuint t) { return mglIsTexture(t); }
void gemgl_glTexParameteri(GLenum target, GLenum name, GLint v)
{
  if(target == GL_TEXTURE_RECTANGLE) {
    return;
  }
  switch(name) {
  case GL_TEXTURE_WRAP_S: case GL_TEXTURE_WRAP_T:
    mglTexParameteri(target, name, v == GL_CLAMP || v == GL_CLAMP_TO_BORDER ? GL_CLAMP_TO_EDGE : v);
    break;
  case GL_TEXTURE_MIN_FILTER: case GL_TEXTURE_MAG_FILTER:
    mglTexParameteri(target, name, v);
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
void gemgl_glTexImage2D(GLenum target, GLint level, GLint internal, GLsizei w, GLsizei h, GLint, GLenum format, GLenum type, const void *data)
{
  Pixels p;
  if(target == GL_TEXTURE_2D && !level && convert(p, w, h, format, type, data)) { // other levels: see glGenerateMipmap
    const bool half = internal >= GL_RGBA32F_ARB && internal <= GL_LUMINANCE_ALPHA16F_ARB;
    if(half && !p.half) { // a float render target, described with byte pixels
      p.half = !data;
    }
    mtlTexImage(w, h, p.half, p.alpha, p.data());
  }
}
void gemgl_glTexSubImage2D(GLenum target, GLint level, GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, const void *data)
{
  Pixels p;
  if(target == GL_TEXTURE_2D && !level && convert(p, w, h, format, type, data)) {
    mtlTexSubImage(x, y, w, h, p.half, p.data());
  }
}
void gemgl_glCopyTexImage2D(GLenum t, GLint l, GLenum, GLint x, GLint y, GLsizei w, GLsizei h, GLint)
{
  mglCopyTexImage2D(t, l, GL_RGB, x, y, w, h, 0);
}
void gemgl_glCopyTexSubImage2D(GLenum t, GLint l, GLint xo, GLint yo, GLint x, GLint y, GLsizei w, GLsizei h)
{
  mglCopyTexSubImage2D(t, l, xo, yo, x, y, w, h);
}
void gemgl_glPixelStorei(GLenum name, GLint v)
{
  switch(name) {
  case GL_UNPACK_ROW_LENGTH: G->unpackRow = v; break;
  case GL_UNPACK_ALIGNMENT:  G->unpackAlign = v > 0 ? v : 4; break;
  case GL_PACK_ALIGNMENT:    G->packAlign = v > 0 ? v : 4; break;
  }
}
void gemgl_glPixelStoref(GLenum name, GLfloat v) { gemgl_glPixelStorei(name, v); }

void gemgl_glReadPixels(GLint x, GLint y, GLsizei w, GLsizei h, GLenum format, GLenum type, void *out)
{
  if(!out || w <= 0 || h <= 0) {
    return;
  }
  std::vector<uint8_t> rgba(size_t(w) * h * 4);
  mglReadPixels(x, y, w, h, GL_RGBA, GL_UNSIGNED_BYTE, rgba.data());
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
static void unit0(const std::function<void()> &f) // run f with texture unit 0 selected, and put its texture back
{
  GLint bound, unit;
  mglGetIntegerv(GL_ACTIVE_TEXTURE, &unit);
  mglActiveTexture(GL_TEXTURE0);
  mglGetIntegerv(GL_TEXTURE_BINDING_2D, &bound);
  f();
  mglBindTexture(GL_TEXTURE_2D, bound);
  mglActiveTexture(unit);
}
void gemgl_drawAtRaster(const void *rgba, GLsizei w, GLsizei h, GLfloat dx, GLfloat dy, bool tint)
{
  if(!G->rasterValid) {
    return;
  }
  unit0([&] {
    GLuint t = tempTexture(w, h, rgba);
    GLboolean blend = mglIsEnabled(GL_BLEND);
    if(tint && !blend) {
      mglEnable(GL_BLEND);
      mglBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    }
    blit(roundf(G->raster.x + dx), roundf(G->raster.y + dy), // on whole pixels, or it would get blurred
         w * (tint ? 1 : G->zoomX), h * (tint ? 1 : G->zoomY), G->raster.z,
         tint ? G->rasterColor : Vec4Make(1, 1, 1, 1));
    if(tint && !blend) {
      mglDisable(GL_BLEND);
    }
    mglDeleteTextures(1, &t);
  });
}
void gemgl_glDrawPixels(GLsizei w, GLsizei h, GLenum format, GLenum type, const void *data)
{
  Pixels p;
  if(data && w > 0 && h > 0 && convert(p, w, h, format, type, data) && !p.half) {
    gemgl_drawAtRaster(p.data(), w, h, 0, 0, false);
  }
}
void gemgl_glCopyPixels(GLint x, GLint y, GLsizei w, GLsizei h, GLenum type)
{
  if(type != GL_COLOR || w <= 0 || h <= 0 || !G->rasterValid) {
    return;
  }
  unit0([&] {
    GLuint t = tempTexture(w, h, nullptr);
    mglCopyTexImage2D(GL_TEXTURE_2D, 0, GL_RGB, x, y, w, h, 0);
    blit(G->raster.x, G->raster.y, w * G->zoomX, h * G->zoomY, G->raster.z, Vec4Make(1, 1, 1, 1));
    mglDeleteTextures(1, &t);
  });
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
  Vec4 tex = G->cur.tex[0];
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
        Vec4 p = evalMap(*m, a, b);
        return Vec3Make(p.x, p.y, p.z);
      };
      Vec3 n = Vec3CrossProduct(Vec3Subtract(at(u + du, v), at(u - du, v)),
                                            Vec3Subtract(at(u, v + dv), at(u, v - dv)));
      if(Vec3Length(n) > 1e-12f) {
        G->cur.normal = Vec3Normalize(n);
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
  default:                   mglGetFloatv(name, v);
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
  default:                          mglGetIntegerv(name, v);
  }
}
void gemgl_glGetBooleanv(GLenum name, GLboolean *v)
{
  if(name == GL_STEREO || name == GL_DOUBLEBUFFER) {
    *v = name == GL_DOUBLEBUFFER;
  } else {
    mglGetBooleanv(name, v);
  }
}
const GLubyte *gemgl_glGetString(GLenum name) { return mglGetString(name); }
GLenum gemgl_glGetError(void)
{
  GLenum e = G->error;
  G->error = GL_NO_ERROR;
  return e ? e : mglGetError();
}

/* --- one-to-one --- */
void gemgl_glClear(GLbitfield m) { mglClear(m & (GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT)); }
void gemgl_glClearColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a) { mglClearColor(r, g, b, a); }
void gemgl_glClearDepth(GLdouble d) { mglClearDepthf(d); }
void gemgl_glClearStencil(GLint s) { mglClearStencil(s); }
void gemgl_glViewport(GLint x, GLint y, GLsizei w, GLsizei h) { mglViewport(x, y, w, h); }
void gemgl_glScissor(GLint x, GLint y, GLsizei w, GLsizei h) { mglScissor(x, y, w, h); }
void gemgl_glBlendFunc(GLenum s, GLenum d)
{
  if(record([=] { gemgl_glBlendFunc(s, d); })) {
    return;
  }
  mglBlendFunc(s, d);
}
void gemgl_glColorMask(GLboolean r, GLboolean g, GLboolean b, GLboolean a) { mglColorMask(r, g, b, a); }
void gemgl_glDepthMask(GLboolean f) { mglDepthMask(f); }
void gemgl_glDepthFunc(GLenum f) { mglDepthFunc(f); }
void gemgl_glDepthRange(GLdouble n, GLdouble f) { mglDepthRangef(n, f); }
void gemgl_glCullFace(GLenum f) { mglCullFace(f); }
void gemgl_glFrontFace(GLenum f) { mglFrontFace(f); }
void gemgl_glLineWidth(GLfloat w)
{
  if(w > 0 && !record([=] { gemgl_glLineWidth(w); })) {
    mglLineWidth(w);
  }
}
void gemgl_glPointSize(GLfloat s) { G->pointSize = s; }
void gemgl_glPolygonMode(GLenum, GLenum mode) { G->polygonMode = mode; }
void gemgl_glPolygonOffset(GLfloat f, GLfloat u) { mglPolygonOffset(f, u); }
void gemgl_glStencilFunc(GLenum f, GLint r, GLuint m) { mglStencilFunc(f, r, m); }
void gemgl_glStencilOp(GLenum a, GLenum b, GLenum c) { mglStencilOp(a, b, c); }
void gemgl_glStencilMask(GLuint m) { mglStencilMask(m); }
void gemgl_glAlphaFunc(GLenum f, GLclampf ref) { G->alphaFunc = f, G->alphaRef = ref; }
void gemgl_glHint(GLenum, GLenum) {}
void gemgl_glFlush(void) { mglFlush(); }
void gemgl_glFinish(void) { mglFinish(); }
void gemgl_glDrawBuffer(GLenum) {} // there is exactly one buffer to draw to
void gemgl_glReadBuffer(GLenum) {}
} // extern "C"
