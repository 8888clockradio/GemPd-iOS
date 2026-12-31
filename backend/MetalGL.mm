// Notes on the mapping
// - Everything is drawn upside down into textures whose row 0 is GL's bottom row, the screen included
//   (gem_clip in GLSL.mm), so that reading, copying and sampling need no special cases. mtlPresent turns it over.
// - Uploads go through the command buffer: draws that came before still see the old pixels.
// - shortcut: vertices are copied to the GPU at every draw, also from "static" vertex buffers; keep an MTLBuffer
//   per GL buffer if models of several 100k vertices get slow
#import <Metal/Metal.h>
#include "MetalGL.h"
#include "GLSL.h"
#include "MetalFrame.h"
#include <algorithm>
#include <array>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace
{
enum { TEXUNITS = 8, ATTRIBS = 16 };
const MTLPixelFormat DEPTH = MTLPixelFormatDepth32Float_Stencil8;

struct Texture {
  id<MTLTexture> tex = nil, view = nil; // view: what shaders sample; alpha reads as 1 if GL's format has none
  GLenum min = GL_LINEAR, mag = GL_LINEAR, wrapS = GL_REPEAT, wrapT = GL_REPEAT;
};
struct Framebuffer {
  GLuint color = 0, depth = 0; // texture and renderbuffer
};
struct Attribute {
  bool on = false, norm = false;
  GLint size = 4;
  GLenum type = GL_FLOAT;
  GLsizei stride = 0;
  const uint8_t *ptr = nullptr;
  GLuint vbo = 0;
  Vec4 value = {{0, 0, 0, 1}};
};
struct Shader {
  GLenum type;
  std::string source, log;
  GlslShader glsl;
  id<MTLFunction> function = nil;
};
struct Uniform { // one element: GL's locations index these
  std::string name, type;
  int size;       // of the whole array, 0 for elements after the first
  int slot[2];    // in the vertex and fragment stage, -1: not there
  bool sampler;
};
typedef std::array<uint32_t, 11> PipelineKey;
struct Program {
  std::vector<GLuint> shaders;
  std::string log;
  bool linked = false;
  GlslShader glsl[2];
  id<MTLFunction> function[2] = {nil, nil};
  std::vector<Uniform> uniforms;
  std::vector<Vec4> values[2];
  std::map<int, int> units; // sampler location -> texture unit
  std::map<PipelineKey, id<MTLRenderPipelineState>> pipelines;
};
struct State {
  std::map<GLenum, bool> caps = {{GL_DITHER, true}};
  GLint viewport[4] = {}, scissor[4] = {};
  Vec4 clear = {{0, 0, 0, 0}};
  float clearDepth = 1, depthNear = 0, depthFar = 1, lineWidth = 1, offsetFactor = 0, offsetUnits = 0;
  GLint clearStencil = 0, stencilRef = 0;
  GLenum blend[4] = {GL_ONE, GL_ZERO, GL_ONE, GL_ZERO}, blendEq = GL_FUNC_ADD;
  GLboolean colorMask[4] = {1, 1, 1, 1}, depthMask = 1;
  GLenum depthFunc = GL_LESS, cull = GL_BACK, front = GL_CCW;
  GLenum stencilFunc = GL_ALWAYS, stencilOp[3] = {GL_KEEP, GL_KEEP, GL_KEEP};
  GLuint stencilRead = ~0u, stencilWrite = ~0u;
  GLenum error = GL_NO_ERROR;

  std::map<GLuint, Texture> textures;
  std::map<GLuint, std::vector<uint8_t>> buffers;
  std::map<GLuint, Framebuffer> framebuffers;
  std::map<GLuint, id<MTLTexture>> renderbuffers;
  std::map<GLuint, Shader> shaders;
  std::map<GLuint, Program> programs;
  GLuint bound[TEXUNITS] = {}, unit = 0, arrayBuffer = 0, indexBuffer = 0, packBuffer = 0, fbo = 0, rbo = 0, program = 0;
  Attribute attribs[ATTRIBS];

  // the screen
  id<MTLTexture> color = nil, msColor = nil, depth = nil;
  bool fresh = false;

  id<MTLCommandBuffer> commands = nil;
  id<MTLRenderCommandEncoder> encoder = nil;
  id<MTLTexture> target = nil; // what encoder draws to
  bool targetDepth = false;
  int samples = 1;
  std::vector<id<MTLBuffer>> chunks; // vertex data of this command buffer
  size_t used = 0;
};
State *S = new State;
GLuint s_name = 0; // object names are never reused, not even by the next window

id<MTLDevice> device()
{
  static id<MTLDevice> d = MTLCreateSystemDefaultDevice();
  return d;
}
id<MTLCommandQueue> queue()
{
  static id<MTLCommandQueue> q = [device() newCommandQueue];
  return q;
}

/* ------------------------------------------------ command buffers ---- */

const size_t CHUNK = 1 << 20;
std::mutex s_poolLock;
std::vector<id<MTLBuffer>> s_pool; // chunks the GPU is done with

id<MTLCommandBuffer> commands()
{
  if(!S->commands) {
    S->commands = [queue() commandBuffer];
  }
  return S->commands;
}
void endPass()
{
  [S->encoder endEncoding];
  S->encoder = nil;
  S->target = nil;
}
void commit(bool wait)
{
  endPass();
  if(!S->commands) {
    return;
  }
  auto chunks = S->chunks;
  [S->commands addCompletedHandler:^(id<MTLCommandBuffer> b) {
    if(b.error) {
      NSLog(@"GEM: %@", b.error);
    }
    std::lock_guard<std::mutex> l(s_poolLock);
    for(auto &c : chunks) {
      if(c.length == CHUNK) {
        s_pool.push_back(c);
      }
    }
  }];
  [S->commands commit];
  if(wait) {
    [S->commands waitUntilCompleted];
  }
  S->commands = nil;
  S->chunks.clear();
  S->used = 0;
}
// memory for data that this command buffer reads
void *alloc(size_t n, id<MTLBuffer> __strong &buffer, size_t &offset)
{
  n = (n + 255) & ~size_t(255);
  if(S->chunks.empty() || S->used + n > S->chunks.back().length) {
    id<MTLBuffer> b = nil;
    if(n <= CHUNK) {
      std::lock_guard<std::mutex> l(s_poolLock);
      if(!s_pool.empty()) {
        b = s_pool.back();
        s_pool.pop_back();
      }
    }
    S->chunks.push_back(b ?: [device() newBufferWithLength:std::max(n, CHUNK) options:MTLResourceStorageModeShared]);
    S->used = 0;
  }
  buffer = S->chunks.back();
  offset = S->used;
  S->used += n;
  return static_cast<uint8_t *>(buffer.contents) + offset;
}

/* ------------------------------------------------ render targets ---- */

id<MTLTexture> newTexture(MTLPixelFormat format, NSUInteger w, NSUInteger h, bool mipmapped = false, int samples = 1)
{
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:mipmapped];
  d.usage = MTLTextureUsageRenderTarget | (samples > 1 || format == DEPTH ? 0 : MTLTextureUsageShaderRead);
  d.storageMode = MTLStorageModePrivate;
  if(samples > 1) {
    d.textureType = MTLTextureType2DMultisample;
    d.sampleCount = samples;
  }
  return [device() newTextureWithDescriptor:d];
}
id<MTLTexture> colorTarget() // of the bound framebuffer; row 0 is the bottom
{
  if(!S->fbo) {
    return S->color;
  }
  auto t = S->textures.find(S->framebuffers[S->fbo].color);
  return t == S->textures.end() ? nil : t->second.tex;
}
// the encoder for the bound framebuffer; clear: start with a cleared one
id<MTLRenderCommandEncoder> pass(GLbitfield clear = 0)
{
  if(S->encoder && !clear) {
    return S->encoder;
  }
  endPass();
  id<MTLTexture> color = colorTarget(), depth = S->depth;
  if(!color) {
    return nil;
  }
  if(S->fbo) {
    auto r = S->renderbuffers.find(S->framebuffers[S->fbo].depth);
    depth = r == S->renderbuffers.end() ? nil : r->second;
    if(depth && (depth.width < color.width || depth.height < color.height)) {
      depth = nil;
    }
  } else if(S->fresh) {
    clear = ~0u;
    S->fresh = false;
  }
  MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
  auto c = p.colorAttachments[0];
  const bool ms = !S->fbo && S->msColor;
  c.texture = ms ? S->msColor : color;
  c.resolveTexture = ms ? color : nil;
  c.storeAction = ms ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionStore;
  c.loadAction = clear & GL_COLOR_BUFFER_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
  c.clearColor = MTLClearColorMake(S->clear.r, S->clear.g, S->clear.b, S->clear.a);
  if(depth) {
    p.depthAttachment.texture = p.stencilAttachment.texture = depth;
    p.depthAttachment.storeAction = p.stencilAttachment.storeAction = MTLStoreActionStore;
    p.depthAttachment.loadAction = clear & GL_DEPTH_BUFFER_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
    p.depthAttachment.clearDepth = S->clearDepth;
    p.stencilAttachment.loadAction = clear & GL_STENCIL_BUFFER_BIT ? MTLLoadActionClear : MTLLoadActionLoad;
    p.stencilAttachment.clearStencil = S->clearStencil;
  }
  S->encoder = [commands() renderCommandEncoderWithDescriptor:p];
  S->target = color;
  S->targetDepth = depth != nil;
  S->samples = ms ? int(S->msColor.sampleCount) : 1;
  return S->encoder;
}

/* ------------------------------------------------ pipelines ---- */

MTLBlendFactor blendFactor(GLenum f)
{
  switch(f) {
  case GL_ZERO: return MTLBlendFactorZero;
  case GL_SRC_COLOR: return MTLBlendFactorSourceColor;
  case GL_ONE_MINUS_SRC_COLOR: return MTLBlendFactorOneMinusSourceColor;
  case GL_SRC_ALPHA: return MTLBlendFactorSourceAlpha;
  case GL_ONE_MINUS_SRC_ALPHA: return MTLBlendFactorOneMinusSourceAlpha;
  case GL_DST_COLOR: return MTLBlendFactorDestinationColor;
  case GL_ONE_MINUS_DST_COLOR: return MTLBlendFactorOneMinusDestinationColor;
  case GL_DST_ALPHA: return MTLBlendFactorDestinationAlpha;
  case GL_ONE_MINUS_DST_ALPHA: return MTLBlendFactorOneMinusDestinationAlpha;
  case GL_SRC_ALPHA_SATURATE: return MTLBlendFactorSourceAlphaSaturated;
  default: return MTLBlendFactorOne;
  }
}
MTLBlendOperation blendOperation(GLenum e)
{
  switch(e) {
  case GL_FUNC_SUBTRACT: return MTLBlendOperationSubtract;
  case GL_FUNC_REVERSE_SUBTRACT: return MTLBlendOperationReverseSubtract;
  case GL_MIN: return MTLBlendOperationMin;
  case GL_MAX: return MTLBlendOperationMax;
  default: return MTLBlendOperationAdd;
  }
}
MTLCompareFunction compare(GLenum f) // both count never, less, equal, lequal, greater, notequal, gequal, always
{
  return MTLCompareFunction(f - GL_NEVER);
}
MTLStencilOperation stencilOperation(GLenum o)
{
  switch(o) {
  case GL_ZERO: return MTLStencilOperationZero;
  case GL_REPLACE: return MTLStencilOperationReplace;
  case GL_INCR: return MTLStencilOperationIncrementClamp;
  case GL_DECR: return MTLStencilOperationDecrementClamp;
  case GL_INVERT: return MTLStencilOperationInvert;
  case GL_INCR_WRAP: return MTLStencilOperationIncrementWrap;
  case GL_DECR_WRAP: return MTLStencilOperationDecrementWrap;
  default: return MTLStencilOperationKeep;
  }
}

id<MTLFunction> compile(const std::string &msl, NSString *name, std::string &log)
{
  NSError *e = nil;
  id<MTLLibrary> l = [device() newLibraryWithSource:@(msl.c_str()) options:nil error:&e];
  if(!l) {
    log = e.localizedDescription.UTF8String;
  }
  return [l newFunctionWithName:name];
}
id<MTLFunction> builtinFunction(NSString *name)
{
  static id<MTLLibrary> l = [] {
    NSError *e = nil;
    id<MTLLibrary> lib = [device() newLibraryWithSource:[@(gemPreludeMSL) stringByAppendingString:@(gemFixedMSL)] options:nil error:&e];
    if(!lib) {
      NSLog(@"GEM: %@", e);
    }
    return lib;
  }();
  return [l newFunctionWithName:name];
}
Program &builtin(NSString *name) // gem_<name>_vs and _fs
{
  static std::map<std::string, Program> all;
  Program &p = all[name.UTF8String];
  if(!p.function[0]) {
    p.function[0] = builtinFunction([NSString stringWithFormat:@"gem_%@_vs", name]);
    p.function[1] = builtinFunction([NSString stringWithFormat:@"gem_%@_fs", name]);
  }
  return p;
}
id<MTLRenderPipelineState> pipeline(Program &p, MTLPixelFormat format, bool depth, int samples, bool blend)
{
  uint32_t mask = 0;
  for(int i = 0; i < 4; i++) {
    mask |= S->colorMask[i] ? 8 >> i : 0; // MTLColorWriteMaskRed is 8, Alpha 1
  }
  PipelineKey key = {uint32_t(format), depth, uint32_t(samples), mask, blend};
  if(blend) {
    std::copy(S->blend, S->blend + 4, &key[5]);
    key[9] = S->blendEq;
  }
  auto it = p.pipelines.find(key);
  if(it != p.pipelines.end()) {
    return it->second;
  }
  MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
  d.vertexFunction = p.function[0];
  d.fragmentFunction = p.function[1];
  d.rasterSampleCount = samples;
  auto c = d.colorAttachments[0];
  c.pixelFormat = format;
  c.writeMask = mask;
  c.blendingEnabled = blend;
  if(blend) {
    c.sourceRGBBlendFactor = blendFactor(S->blend[0]);
    c.destinationRGBBlendFactor = blendFactor(S->blend[1]);
    c.sourceAlphaBlendFactor = blendFactor(S->blend[2]);
    c.destinationAlphaBlendFactor = blendFactor(S->blend[3]);
    c.rgbBlendOperation = c.alphaBlendOperation = blendOperation(S->blendEq);
  }
  if(depth) {
    d.depthAttachmentPixelFormat = d.stencilAttachmentPixelFormat = DEPTH;
  }
  NSError *e = nil;
  id<MTLRenderPipelineState> s = p.function[0] && p.function[1] ? [device() newRenderPipelineStateWithDescriptor:d error:&e] : nil;
  if(!s) {
    NSLog(@"GEM: cannot build a render pipeline: %@", e);
  }
  return p.pipelines[key] = s;
}
id<MTLDepthStencilState> depthStencil(bool clearDepth, bool clearing, bool clearStencil)
{
  std::array<uint32_t, 9> key = {};
  const bool test = !clearing && S->caps[GL_DEPTH_TEST], stencil = clearing ? clearStencil : S->caps[GL_STENCIL_TEST];
  key[0] = test ? S->depthFunc : GL_ALWAYS;
  key[1] = S->depthMask && (clearing ? clearDepth : test); // GL does not write depth with the test off
  if(stencil) {
    key[2] = clearing ? GL_ALWAYS : S->stencilFunc;
    for(int i = 0; i < 3; i++) {
      key[3 + i] = clearing ? GL_REPLACE : S->stencilOp[i];
    }
    key[6] = S->stencilRead;
    key[7] = S->stencilWrite;
    key[8] = 1;
  }
  static std::map<std::array<uint32_t, 9>, id<MTLDepthStencilState>> all;
  auto &s = all[key];
  if(!s) {
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.depthCompareFunction = compare(key[0]);
    d.depthWriteEnabled = key[1];
    if(key[8]) {
      MTLStencilDescriptor *t = [MTLStencilDescriptor new];
      t.stencilCompareFunction = compare(key[2]);
      t.stencilFailureOperation = stencilOperation(key[3]);
      t.depthFailureOperation = stencilOperation(key[4]);
      t.depthStencilPassOperation = stencilOperation(key[5]);
      t.readMask = key[6];
      t.writeMask = key[7];
      d.frontFaceStencil = d.backFaceStencil = t;
    }
    s = [device() newDepthStencilStateWithDescriptor:d];
  }
  return s;
}
id<MTLSamplerState> samplerState(const Texture &t)
{
  static std::map<std::array<GLenum, 4>, id<MTLSamplerState>> all;
  auto &s = all[{t.min, t.mag, t.wrapS, t.wrapT}];
  if(!s) {
    auto wrap = [](GLenum w) {
      return w == GL_REPEAT ? MTLSamplerAddressModeRepeat : w == GL_MIRRORED_REPEAT ? MTLSamplerAddressModeMirrorRepeat : MTLSamplerAddressModeClampToEdge;
    };
    MTLSamplerDescriptor *d = [MTLSamplerDescriptor new];
    d.magFilter = t.mag == GL_NEAREST ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    d.minFilter = t.min == GL_NEAREST || t.min == GL_NEAREST_MIPMAP_NEAREST || t.min == GL_NEAREST_MIPMAP_LINEAR ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    d.mipFilter = t.min == GL_NEAREST || t.min == GL_LINEAR ? MTLSamplerMipFilterNotMipmapped
                  : t.min == GL_LINEAR_MIPMAP_LINEAR || t.min == GL_NEAREST_MIPMAP_LINEAR ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
    d.sAddressMode = wrap(t.wrapS);
    d.tAddressMode = wrap(t.wrapT);
    s = [device() newSamplerStateWithDescriptor:d];
  }
  return s;
}

/* ------------------------------------------------ drawing ---- */

// viewport and scissor; false if nothing can be visible
bool area(id<MTLRenderCommandEncoder> e, bool viewport)
{
  GLint w = GLint(S->target.width), h = GLint(S->target.height), x0 = 0, y0 = 0, x1 = w, y1 = h;
  if(S->caps[GL_SCISSOR_TEST]) {
    x0 = std::clamp(S->scissor[0], 0, w), x1 = std::clamp(S->scissor[0] + S->scissor[2], 0, w);
    y0 = std::clamp(S->scissor[1], 0, h), y1 = std::clamp(S->scissor[1] + S->scissor[3], 0, h);
  }
  if(x1 <= x0 || y1 <= y0 || (viewport && (S->viewport[2] <= 0 || S->viewport[3] <= 0))) {
    return false;
  }
  [e setScissorRect:{NSUInteger(x0), NSUInteger(y0), NSUInteger(x1 - x0), NSUInteger(y1 - y0)}];
  if(viewport) {
    [e setViewport:{double(S->viewport[0]), double(S->viewport[1]), double(S->viewport[2]), double(S->viewport[3]), S->depthNear, S->depthFar}];
  } else {
    [e setViewport:{0, 0, double(w), double(h), 0, 1}];
  }
  return true;
}

float component(const uint8_t *p, GLenum type, int i, bool norm)
{
  switch(type) {
  case GL_FLOAT:  { float v; memcpy(&v, p + i * 4, 4); return v; }
  case GL_DOUBLE: { double v; memcpy(&v, p + i * 8, 8); return v; }
  case GL_UNSIGNED_BYTE: return p[i] / (norm ? 255.f : 1.f);
  case GL_BYTE:   return int8_t(p[i]) / (norm ? 127.f : 1.f);
  case GL_SHORT:  { int16_t v; memcpy(&v, p + i * 2, 2); return v / (norm ? 32767.f : 1.f); }
  case GL_UNSIGNED_SHORT: { uint16_t v; memcpy(&v, p + i * 2, 2); return v / (norm ? 65535.f : 1.f); }
  case GL_INT:    { int32_t v; memcpy(&v, p + i * 4, 4); return v / (norm ? 2147483647.f : 1.f); }
  case GL_UNSIGNED_INT: { uint32_t v; memcpy(&v, p + i * 4, 4); return v / (norm ? 4294967295.f : 1.f); }
  default: return 0;
  }
}
int typeSize(GLenum type)
{
  return type == GL_DOUBLE ? 8 : type == GL_FLOAT || type == GL_INT || type == GL_UNSIGNED_INT ? 4 : type == GL_SHORT || type == GL_UNSIGNED_SHORT ? 2 : 1;
}
// writes attribute a of n vertices, vertex(i) being their numbers, every stride float4s
template<class F> void gather(const Attribute &a, Vec4 *out, size_t stride, size_t n, F vertex)
{
  const size_t item = typeSize(a.type) * a.size, step = a.stride ? a.stride : item;
  const uint8_t *base = a.ptr;
  size_t limit = ~size_t(0);
  if(a.on && a.vbo) {
    auto b = S->buffers.find(a.vbo);
    limit = b == S->buffers.end() ? 0 : b->second.size();
    base = limit ? b->second.data() + reinterpret_cast<size_t>(a.ptr) : nullptr;
    limit -= std::min(limit, reinterpret_cast<size_t>(a.ptr));
  }
  if(!a.on || !base) {
    for(size_t i = 0; i < n; i++) {
      out[i * stride] = a.on ? Vec4Make(0, 0, 0, 1) : a.value;
    }
    return;
  }
  for(size_t i = 0; i < n; i++) {
    const size_t at = vertex(i) * step;
    Vec4 v = {{0, 0, 0, 1}};
    if(limit >= item && at <= limit - item) {
      if(a.type == GL_FLOAT) {
        memcpy(v.v, base + at, a.size * 4);
      } else {
        for(int c = 0; c < a.size; c++) {
          v.v[c] = component(base + at, a.type, c, a.norm);
        }
      }
    }
    out[i * stride] = v;
  }
}

id<MTLTexture> white()
{
  static id<MTLTexture> t = nil;
  if(!t) {
    t = newTexture(MTLPixelFormatRGBA8Unorm, 1, 1);
    id<MTLBuffer> b;
    size_t at;
    memset(alloc(4, b, at), 255, 4);
    endPass();
    id<MTLBlitCommandEncoder> e = [commands() blitCommandEncoder];
    [e copyFromBuffer:b sourceOffset:at sourceBytesPerRow:4 sourceBytesPerImage:4 sourceSize:MTLSizeMake(1, 1, 1)
            toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [e endEncoding];
  }
  return t;
}
void bindTexture(id<MTLRenderCommandEncoder> e, bool fragment, int index, int unit)
{
  static const Texture none;
  auto it = unit >= 0 && unit < TEXUNITS ? S->textures.find(S->bound[unit]) : S->textures.end();
  const Texture &t = it == S->textures.end() ? none : it->second;
  id<MTLTexture> m = t.view && t.tex != S->target ? t.view : white(); // reading what is being drawn to is undefined in GL
  if(fragment) {
    [e setFragmentTexture:m atIndex:index];
    [e setFragmentSamplerState:samplerState(t) atIndex:index];
  } else {
    [e setVertexTexture:m atIndex:index];
    [e setVertexSamplerState:samplerState(t) atIndex:index];
  }
}
} // namespace

void mtlDraw(GLenum mode, GLint first, GLsizei n, const GLuint *idx, GemState f)
{
  if(n <= 0 || (S->caps[GL_CULL_FACE] && S->cull == GL_FRONT_AND_BACK && mode >= GL_TRIANGLES)) {
    return;
  }
  // everything becomes a list of points, lines or triangles
  std::vector<GLuint> list;
  auto at = [&](GLsizei i) { return idx ? idx[i] : GLuint(first + i); };
  auto add = [&](std::initializer_list<GLsizei> v) {
    for(GLsizei i : v) {
      list.push_back(at(i));
    }
  };
  int per = 1;
  switch(mode) {
  case GL_POINTS: break;
  case GL_LINES: per = 2; break;
  case GL_TRIANGLES: per = 3; break;
  case GL_LINE_STRIP: case GL_LINE_LOOP:
    per = 2;
    for(GLsizei i = 0; i + 1 < n; i++) { add({i, i + 1}); }
    if(mode == GL_LINE_LOOP && n > 2) { add({n - 1, 0}); }
    break;
  case GL_TRIANGLE_STRIP:
    per = 3;
    for(GLsizei i = 0; i + 2 < n; i++) { i & 1 ? add({i + 1, i, i + 2}) : add({i, i + 1, i + 2}); }
    break;
  case GL_TRIANGLE_FAN:
    per = 3;
    for(GLsizei i = 1; i + 1 < n; i++) { add({0, i, i + 1}); }
    break;
  default: return;
  }
  const bool listed = mode == GL_POINTS || mode == GL_LINES || mode == GL_TRIANGLES;
  if(listed) {
    n -= n % per;
    if(idx) {
      list.assign(idx, idx + n);
    }
  } else {
    n = GLsizei(list.size());
  }
  if(!n) {
    return;
  }

  auto user = S->programs.find(S->program);
  const bool own = user != S->programs.end() && user->second.linked;
  Program &p = own ? user->second : builtin(@"fixed");

  white(); // may end the pass
  id<MTLRenderCommandEncoder> e = pass();
  if(!e || !area(e, true)) {
    return;
  }
  id<MTLRenderPipelineState> ps = pipeline(p, S->target.pixelFormat, S->targetDepth, S->samples, S->caps[GL_BLEND]);
  if(!ps) {
    return;
  }

  // vertices: only the range in use, or one per corner for wide lines
  const bool wide = per == 2 && S->lineWidth > 1;
  GLuint lo = first, count = n;
  if(!list.empty() && !wide) {
    auto r = std::minmax_element(list.begin(), list.end());
    lo = *r.first, count = *r.second - lo + 1;
  }
  const size_t stride = GEM_ATTRIBS + (own ? p.glsl[0].attributes.size() : 0);
  id<MTLBuffer> vb;
  size_t offset;
  Vec4 *v = static_cast<Vec4 *>(alloc(stride * count * sizeof(Vec4), vb, offset));
  for(size_t a = 0; a < stride; a++) {
    static const Attribute none;
    const Attribute &src = a < ATTRIBS ? S->attribs[a] : none;
    wide && !list.empty() ? gather(src, v + a, stride, count, [&](size_t i) { return size_t(list[i]); })
    : gather(src, v + a, stride, count, [&](size_t i) { return lo + i; });
  }

  f.viewport = Vec4Make(S->viewport[0], S->viewport[1], S->viewport[2], S->viewport[3]);
  f.lineWidth = wide ? S->lineWidth : 0;
  [e setRenderPipelineState:ps];
  [e setDepthStencilState:depthStencil(false, false, false)];
  [e setStencilReferenceValue:S->stencilRef];
  [e setFrontFacingWinding:S->front == GL_CCW ? MTLWindingClockwise : MTLWindingCounterClockwise]; // upside down
  [e setCullMode:per < 3 || !S->caps[GL_CULL_FACE] ? MTLCullModeNone : S->cull == GL_FRONT ? MTLCullModeFront : MTLCullModeBack];
  const bool shift = per == 3 && S->caps[GL_POLYGON_OFFSET_FILL];
  [e setDepthBias:shift ? S->offsetUnits : 0 slopeScale:shift ? S->offsetFactor : 0 clamp:0];
  [e setVertexBuffer:vb offset:offset atIndex:0];
  [e setVertexBytes:&f length:sizeof(f) atIndex:1];
  [e setFragmentBytes:&f length:sizeof(f) atIndex:1];
  if(own) {
    for(int s = 0; s < 2; s++) {
      id<MTLBuffer> ub;
      size_t uo, size = std::max(p.values[s].size(), size_t(1)) * sizeof(Vec4);
      memcpy(alloc(size, ub, uo), p.values[s].data(), p.values[s].size() * sizeof(Vec4));
      s ? [e setFragmentBuffer:ub offset:uo atIndex:2] : [e setVertexBuffer:ub offset:uo atIndex:2];
    }
    for(auto &u : p.units) {
      const int *slot = p.uniforms[u.first].slot;
      for(int k = 0; k < 2; k++) {
        if(slot[k] >= 0) {
          bindTexture(e, k, slot[k], u.second);
        }
      }
    }
  } else {
    bindTexture(e, true, 0, 0);
    bindTexture(e, true, 1, 1);
  }

  if(wide) {
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:n / 2 * 6];
    return;
  }
  const MTLPrimitiveType type = per == 1 ? MTLPrimitiveTypePoint : per == 2 ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle;
  if(list.empty()) {
    [e drawPrimitives:type vertexStart:0 vertexCount:n];
    return;
  }
  id<MTLBuffer> ib;
  size_t io;
  uint32_t *i32 = static_cast<uint32_t *>(alloc(list.size() * 4, ib, io));
  for(size_t i = 0; i < list.size(); i++) {
    i32[i] = list[i] - lo;
  }
  [e drawIndexedPrimitives:type indexCount:list.size() indexType:MTLIndexTypeUInt32 indexBuffer:ib indexBufferOffset:io];
}

/* ================================================ frames ==== */

void mtlReset(void)
{
  commit(false);
  delete S;
  S = new State;
}
void mtlBeginFrame(int w, int h, bool multisample)
{
  if(S->color && int(S->color.width) == w && int(S->color.height) == h) {
    return;
  }
  endPass();
  const int samples = multisample ? 4 : 1; // every Metal GPU does 4
  S->color = newTexture(MTLPixelFormatRGBA8Unorm, w, h);
  S->msColor = multisample ? newTexture(MTLPixelFormatRGBA8Unorm, w, h, false, samples) : nil;
  S->depth = newTexture(DEPTH, w, h, false, samples);
  S->fresh = true;
  if(!S->viewport[2]) { // GL's initial viewport is the window
    S->viewport[2] = S->scissor[2] = w;
    S->viewport[3] = S->scissor[3] = h;
  }
}
void mtlEndFrame(void) { commit(false); }

id<MTLDevice> mtlDevice(void) { return device(); }
id<MTLTexture> mtlScreen(void) { return S->fresh ? nil : S->color; }
void mtlPresent(id<MTLTexture> screen, MTLRenderPassDescriptor *to, id<MTLDrawable> drawable)
{
  static id<MTLRenderPipelineState> ps = nil; // main thread only
  if(!ps) {
    NSError *e = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = builtinFunction(@"gem_present_vs");
    d.fragmentFunction = builtinFunction(@"gem_present_fs");
    d.colorAttachments[0].pixelFormat = to.colorAttachments[0].texture.pixelFormat;
    ps = [device() newRenderPipelineStateWithDescriptor:d error:&e];
    if(!ps) {
      NSLog(@"GEM: %@", e);
      return;
    }
  }
  id<MTLCommandBuffer> b = [queue() commandBuffer];
  id<MTLRenderCommandEncoder> e = [b renderCommandEncoderWithDescriptor:to];
  [e setRenderPipelineState:ps];
  [e setFragmentTexture:screen atIndex:0];
  [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  [e endEncoding];
  [b presentDrawable:drawable];
  [b commit];
}

/* ================================================ textures ==== */

namespace
{
Texture *current()
{
  auto it = S->textures.find(S->bound[S->unit]);
  return it == S->textures.end() ? nullptr : &it->second;
}
void setImage(Texture &t, id<MTLTexture> tex, bool alpha)
{
  t.tex = t.view = tex;
  if(!alpha) {
    t.view = [tex newTextureViewWithPixelFormat:tex.pixelFormat textureType:tex.textureType levels:NSMakeRange(0, tex.mipmapLevelCount) slices:NSMakeRange(0, 1)
                                        swizzle:MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleGreen, MTLTextureSwizzleBlue, MTLTextureSwizzleOne)];
  }
}
void clearImage(id<MTLTexture> t) // new textures hold whatever was in memory
{
  endPass();
  MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
  p.colorAttachments[0].texture = t;
  p.colorAttachments[0].loadAction = MTLLoadActionClear;
  p.colorAttachments[0].storeAction = MTLStoreActionStore;
  p.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
  [[commands() renderCommandEncoderWithDescriptor:p] endEncoding];
}
bool sizeOK(GLsizei w, GLsizei h)
{
  if(w > 0 && h > 0 && w <= 8192 && h <= 8192) { // 8192: every GPU that runs iOS 15
    return true;
  }
  S->error = GL_INVALID_VALUE;
  return false;
}
// copy part of the bound framebuffer into a texture of the same format
void copyFrom(GLint x, GLint y, GLsizei w, GLsizei h, id<MTLTexture> to, GLint xo, GLint yo)
{
  id<MTLTexture> from = colorTarget();
  if(!from || from == to || from.pixelFormat != to.pixelFormat) {
    S->error = GL_INVALID_OPERATION;
    return;
  }
  const GLint x0 = std::max({x, 0, x - xo}), y0 = std::max({y, 0, y - yo});
  const GLint x1 = std::min({x + w, GLint(from.width), x - xo + GLint(to.width)}), y1 = std::min({y + h, GLint(from.height), y - yo + GLint(to.height)});
  if(x1 <= x0 || y1 <= y0) {
    return;
  }
  pass(); // a fresh screen has to be cleared first
  endPass();
  id<MTLBlitCommandEncoder> e = [commands() blitCommandEncoder];
  [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x0, y0, 0) sourceSize:MTLSizeMake(x1 - x0, y1 - y0, 1)
           toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x0 - x + xo, y0 - y + yo, 0)];
  [e endEncoding];
}
} // namespace

void mtlTexSubImage(GLint x, GLint y, GLsizei w, GLsizei h, bool half, const void *data)
{
  Texture *t = current();
  if(!t || !t->tex || !data || w <= 0 || h <= 0) {
    return;
  }
  if(x < 0 || y < 0 || x + w > GLint(t->tex.width) || y + h > GLint(t->tex.height) || half != (t->tex.pixelFormat == MTLPixelFormatRGBA16Float)) {
    S->error = GL_INVALID_OPERATION;
    return;
  }
  const size_t row = size_t(w) * (half ? 8 : 4);
  id<MTLBuffer> b;
  size_t at;
  memcpy(alloc(row * h, b, at), data, row * h);
  endPass();
  id<MTLBlitCommandEncoder> e = [commands() blitCommandEncoder];
  [e copyFromBuffer:b sourceOffset:at sourceBytesPerRow:row sourceBytesPerImage:row * h sourceSize:MTLSizeMake(w, h, 1)
          toTexture:t->tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, y, 0)];
  [e endEncoding];
}
void mtlTexImage(GLsizei w, GLsizei h, bool half, bool alpha, const void *data)
{
  Texture *t = current();
  if(!t || !sizeOK(w, h)) {
    return;
  }
  endPass(); // it may be drawing to the old image
  setImage(*t, newTexture(half ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm, w, h), alpha);
  data ? mtlTexSubImage(0, 0, w, h, half, data) : clearImage(t->tex);
}
bool mtlTexReady(int unit)
{
  auto it = S->textures.find(S->bound[unit]);
  return it != S->textures.end() && it->second.view;
}

extern "C" {

void mglActiveTexture(GLenum t)
{
  t - GL_TEXTURE0 < TEXUNITS ? S->unit = t - GL_TEXTURE0 : S->error = GL_INVALID_ENUM;
}
void mglBindTexture(GLenum target, GLuint t)
{
  if(target != GL_TEXTURE_2D) {
    S->error = GL_INVALID_ENUM;
    return;
  }
  if(t) {
    S->textures[t];
  }
  S->bound[S->unit] = t;
}
void mglGenTextures(GLsizei n, GLuint *t)
{
  for(GLsizei i = 0; i < n; i++) {
    S->textures[t[i] = ++s_name];
  }
}
void mglDeleteTextures(GLsizei n, const GLuint *t)
{
  for(GLsizei i = 0; i < n; i++) {
    std::replace(S->bound, S->bound + TEXUNITS, t[i], 0u);
    S->textures.erase(t[i]);
  }
}
GLboolean mglIsTexture(GLuint t) { return S->textures.count(t); }
void mglTexParameteri(GLenum target, GLenum name, GLint v)
{
  Texture *t = target == GL_TEXTURE_2D ? current() : nullptr;
  if(!t) {
    return;
  }
  switch(name) {
  case GL_TEXTURE_MIN_FILTER: t->min = v; break;
  case GL_TEXTURE_MAG_FILTER: t->mag = v; break;
  case GL_TEXTURE_WRAP_S: t->wrapS = v; break;
  case GL_TEXTURE_WRAP_T: t->wrapT = v; break;
  }
}
void mglGenerateMipmap(GLenum)
{
  Texture *t = current();
  if(!t || !t->tex || (t->tex.width == 1 && t->tex.height == 1)) {
    return;
  }
  id<MTLTexture> old = t->tex;
  endPass();
  if(old.mipmapLevelCount == 1) {
    setImage(*t, newTexture(old.pixelFormat, old.width, old.height, true), t->view == old);
  }
  id<MTLBlitCommandEncoder> e = [commands() blitCommandEncoder];
  if(old != t->tex) {
    [e copyFromTexture:old sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(old.width, old.height, 1)
             toTexture:t->tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
  }
  [e generateMipmapsForTexture:t->tex];
  [e endEncoding];
}
void mglCopyTexImage2D(GLenum, GLint level, GLenum format, GLint x, GLint y, GLsizei w, GLsizei h, GLint)
{
  Texture *t = current();
  id<MTLTexture> from = colorTarget();
  if(t && from && !level && sizeOK(w, h)) {
    setImage(*t, newTexture(from.pixelFormat, w, h), format != GL_RGB);
    clearImage(t->tex); // the rectangle may reach outside the screen
    copyFrom(x, y, w, h, t->tex, 0, 0);
  }
}
void mglCopyTexSubImage2D(GLenum, GLint level, GLint xo, GLint yo, GLint x, GLint y, GLsizei w, GLsizei h)
{
  Texture *t = current();
  if(t && t->tex && !level) {
    copyFrom(x, y, w, h, t->tex, xo, yo);
  }
}
void mglReadPixels(GLint x, GLint y, GLsizei w, GLsizei h, GLenum, GLenum, void *out)
{
  memset(out, 0, size_t(w) * h * 4);
  id<MTLTexture> from = colorTarget();
  const GLint x0 = std::max(x, 0), y0 = std::max(y, 0), x1 = std::min(x + w, GLint(from.width)), y1 = std::min(y + h, GLint(from.height));
  if(!from || x1 <= x0 || y1 <= y0) {
    return;
  }
  const bool half = from.pixelFormat == MTLPixelFormatRGBA16Float;
  const size_t px = half ? 8 : 4, row = ((x1 - x0) * px + 255) & ~size_t(255), size = row * (y1 - y0);
  pass();
  endPass();
  id<MTLBuffer> b = [device() newBufferWithLength:size options:MTLResourceStorageModeShared];
  id<MTLBlitCommandEncoder> e = [commands() blitCommandEncoder];
  [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x0, y0, 0) sourceSize:MTLSizeMake(x1 - x0, y1 - y0, 1)
            toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:size];
  [e endEncoding];
  commit(true);
  for(GLint j = y0; j < y1; j++) {
    const uint8_t *s = static_cast<const uint8_t *>(b.contents) + (j - y0) * row;
    uint8_t *d = static_cast<uint8_t *>(out) + (size_t(j - y) * w + (x0 - x)) * 4;
    for(size_t i = 0; i < size_t(x1 - x0) * 4; i++) {
      d[i] = half ? uint8_t(std::clamp(float(reinterpret_cast<const __fp16 *>(s)[i]), 0.f, 1.f) * 255 + .5f) : s[i];
    }
  }
}

/* --- framebuffers --- */
void mglGenFramebuffers(GLsizei n, GLuint *f)
{
  for(GLsizei i = 0; i < n; i++) {
    S->framebuffers[f[i] = ++s_name];
  }
}
void mglBindFramebuffer(GLenum, GLuint f)
{
  if(f != S->fbo) {
    endPass();
    S->fbo = f;
  }
}
void mglDeleteFramebuffers(GLsizei n, const GLuint *f)
{
  for(GLsizei i = 0; i < n; i++) {
    if(f[i] == S->fbo) {
      mglBindFramebuffer(GL_FRAMEBUFFER, 0);
    }
    S->framebuffers.erase(f[i]);
  }
}
void mglGenRenderbuffers(GLsizei n, GLuint *r)
{
  for(GLsizei i = 0; i < n; i++) {
    S->renderbuffers[r[i] = ++s_name] = nil;
  }
}
void mglBindRenderbuffer(GLenum, GLuint r) { S->rbo = r; }
void mglDeleteRenderbuffers(GLsizei n, const GLuint *r)
{
  for(GLsizei i = 0; i < n; i++) {
    S->renderbuffers.erase(r[i]);
  }
}
void mglRenderbufferStorage(GLenum, GLenum, GLsizei w, GLsizei h) // Gem uses them for depth only
{
  if(S->rbo && sizeOK(w, h)) {
    endPass();
    S->renderbuffers[S->rbo] = newTexture(DEPTH, w, h);
  }
}
void mglFramebufferTexture2D(GLenum, GLenum attachment, GLenum, GLuint t, GLint)
{
  if(S->fbo && attachment == GL_COLOR_ATTACHMENT0 && S->framebuffers[S->fbo].color != t) {
    endPass();
    S->framebuffers[S->fbo].color = t;
  }
}
void mglFramebufferRenderbuffer(GLenum, GLenum attachment, GLenum, GLuint r)
{
  if(S->fbo && attachment != GL_COLOR_ATTACHMENT0 && S->framebuffers[S->fbo].depth != r) {
    endPass();
    S->framebuffers[S->fbo].depth = r;
  }
}
GLenum mglCheckFramebufferStatus(GLenum) { return colorTarget() ? GL_FRAMEBUFFER_COMPLETE : GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT; }

/* ================================================ buffers ==== */

static GLuint &binding(GLenum target)
{
  return target == GL_ELEMENT_ARRAY_BUFFER ? S->indexBuffer : target == GL_ARRAY_BUFFER ? S->arrayBuffer : S->packBuffer;
}
static std::vector<uint8_t> *boundBuffer(GLenum target)
{
  auto it = S->buffers.find(binding(target));
  if(it != S->buffers.end()) {
    return &it->second;
  }
  S->error = GL_INVALID_OPERATION;
  return nullptr;
}
void mglGenBuffers(GLsizei n, GLuint *b)
{
  for(GLsizei i = 0; i < n; i++) {
    S->buffers[b[i] = ++s_name];
  }
}
void mglBindBuffer(GLenum target, GLuint b)
{
  if(b) {
    S->buffers[b];
  }
  binding(target) = b;
}
void mglDeleteBuffers(GLsizei n, const GLuint *b)
{
  for(GLsizei i = 0; i < n; i++) {
    for(GLuint *x : {&S->arrayBuffer, &S->indexBuffer, &S->packBuffer}) {
      *x = *x == b[i] ? 0 : *x;
    }
    S->buffers.erase(b[i]);
  }
}
void mglBufferData(GLenum target, GLsizeiptr n, const void *data, GLenum)
{
  auto *b = boundBuffer(target);
  if(b && n >= 0) {
    const uint8_t *p = static_cast<const uint8_t *>(data);
    p ? b->assign(p, p + n) : b->assign(n, 0);
  }
}
void mglBufferSubData(GLenum target, GLintptr at, GLsizeiptr n, const void *data)
{
  auto *b = boundBuffer(target);
  if(b && at >= 0 && n >= 0 && size_t(at + n) <= b->size()) {
    memcpy(b->data() + at, data, n);
  }
}
void mglGetBufferSubData(GLenum target, GLintptr at, GLsizeiptr n, void *data)
{
  auto *b = boundBuffer(target);
  if(b && at >= 0 && n >= 0 && size_t(at + n) <= b->size()) {
    memcpy(data, b->data() + at, n);
  }
}
void mglGetBufferParameteriv(GLenum target, GLenum name, GLint *v)
{
  auto *b = boundBuffer(target);
  *v = b && name == GL_BUFFER_SIZE ? GLint(b->size()) : 0;
}
void *mglMapBuffer(GLenum target, GLenum)
{
  auto *b = boundBuffer(target);
  return b ? b->data() : nullptr;
}
GLboolean mglUnmapBuffer(GLenum) { return GL_TRUE; }
GLboolean mglIsBuffer(GLuint b) { return S->buffers.count(b); }

void mglEnableVertexAttribArray(GLuint i) { if(i < ATTRIBS) { S->attribs[i].on = true; } }
void mglDisableVertexAttribArray(GLuint i) { if(i < ATTRIBS) { S->attribs[i].on = false; } }
void mglVertexAttrib4fv(GLuint i, const GLfloat *v) { if(i < ATTRIBS) { memcpy(S->attribs[i].value.v, v, 16); } }
void mglVertexAttribPointer(GLuint i, GLint size, GLenum type, GLboolean norm, GLsizei stride, const void *p)
{
  if(i < ATTRIBS && size >= 1 && size <= 4) {
    Attribute &a = S->attribs[i];
    a.size = size, a.type = type, a.norm = norm, a.stride = stride, a.vbo = S->arrayBuffer;
    a.ptr = static_cast<const uint8_t *>(p);
  }
}

/* ================================================ shaders ==== */

static void copyLog(const std::string &log, GLsizei n, GLsizei *length, GLchar *out)
{
  if(n > 0) {
    size_t c = log.copy(out, n - 1);
    out[c] = 0;
    n = GLsizei(c);
  }
  if(length) {
    *length = std::max(n, 0);
  }
}
GLuint mglCreateShader(GLenum type)
{
  if(type != GL_VERTEX_SHADER && type != GL_FRAGMENT_SHADER) {
    S->error = GL_INVALID_ENUM;
    return 0;
  }
  S->shaders[++s_name].type = type;
  return s_name;
}
void mglDeleteShader(GLuint s) { S->shaders.erase(s); } // programs keep what they were linked with
void mglShaderSource(GLuint s, GLsizei n, const GLchar *const *str, const GLint *len)
{
  auto it = S->shaders.find(s);
  if(it == S->shaders.end()) {
    return;
  }
  it->second.source.clear();
  for(GLsizei i = 0; i < n; i++) {
    it->second.source += len && len[i] >= 0 ? std::string(str[i], len[i]) : std::string(str[i]);
  }
}
void mglCompileShader(GLuint s)
{
  auto it = S->shaders.find(s);
  if(it == S->shaders.end()) {
    return;
  }
  Shader &x = it->second;
  x.glsl = translateGLSL(x.source, x.type == GL_VERTEX_SHADER);
  x.log = x.glsl.error;
  x.function = x.log.empty() ? compile(x.glsl.msl, @"gem_main", x.log) : nil;
}
void mglGetShaderiv(GLuint s, GLenum name, GLint *v)
{
  auto it = S->shaders.find(s);
  if(it == S->shaders.end()) {
    *v = 0;
    return;
  }
  switch(name) {
  case GL_COMPILE_STATUS: *v = it->second.function != nil; break;
  case GL_INFO_LOG_LENGTH: *v = GLint(it->second.log.size() + 1); break;
  case GL_SHADER_TYPE: *v = it->second.type; break;
  }
}
void mglGetShaderInfoLog(GLuint s, GLsizei n, GLsizei *length, GLchar *out)
{
  auto it = S->shaders.find(s);
  copyLog(it == S->shaders.end() ? "" : it->second.log, n, length, out);
}

GLuint mglCreateProgram(void)
{
  S->programs[++s_name];
  return s_name;
}
void mglDeleteProgram(GLuint p)
{
  S->programs.erase(p);
  S->program = S->program == p ? 0 : S->program;
}
void mglAttachShader(GLuint p, GLuint s) { S->programs[p].shaders.push_back(s); }
void mglDetachShader(GLuint p, GLuint s)
{
  auto &v = S->programs[p].shaders;
  v.erase(std::remove(v.begin(), v.end(), s), v.end());
}
void mglUseProgram(GLuint p) { S->program = p; }
void mglLinkProgram(GLuint id)
{
  auto it = S->programs.find(id);
  if(it == S->programs.end()) {
    return;
  }
  Program p;
  p.shaders = it->second.shaders;
  // like desktop GL, fill in the fixed function for a missing stage
  std::string source[2] = {"void main() { gl_Position = ftransform(); gl_TexCoord[0] = gl_TextureMatrix[0] * gl_MultiTexCoord0; }",
                           "void main() { gl_FragColor = gl_Color; }"
                          };
  for(GLuint s : p.shaders) {
    auto x = S->shaders.find(s);
    if(x == S->shaders.end() || !x->second.function) {
      p.log = "a shader did not compile";
      continue;
    }
    const int stage = x->second.type == GL_FRAGMENT_SHADER;
    if(p.function[stage]) {
      p.log = "more than one shader of a kind is not supported";
    }
    source[stage] = x->second.source;
    p.glsl[stage] = x->second.glsl;
    p.function[stage] = x->second.function;
  }
  if(p.log.empty() && !p.function[1]) {
    p.glsl[1] = translateGLSL(source[1], false);
    p.function[1] = compile(p.glsl[1].msl, @"gem_main", p.log);
  }
  if(p.log.empty()) { // again: it has to output all that the fragment shader reads
    GlslShader v = translateGLSL(source[0], true, p.glsl[1].varyings);
    if(!p.function[0] || v.msl != p.glsl[0].msl) {
      p.glsl[0] = v;
      p.function[0] = compile(v.msl, @"gem_main", p.log);
    }
  }
  for(int s = 0; s < 2 && p.log.empty(); s++) {
    p.values[s].assign(p.glsl[s].slots, Vec4Make(0, 0, 0, 0));
    auto addAll = [&](const std::vector<GlslVar> &vars, bool sampler) {
      for(auto &v : vars) {
        size_t at = 0;
        while(at < p.uniforms.size() && !(p.uniforms[at].name == v.name && p.uniforms[at].size)) {
          at++;
        }
        if(at == p.uniforms.size()) {
          for(int i = 0; i < v.count; i++) {
            p.uniforms.push_back({v.name, v.type, i ? 0 : v.array ? -v.count : 1, {-1, -1}, sampler}); // negative: an array
          }
          if(sampler) {
            p.units[int(at)] = 0;
          }
        } else if(p.uniforms[at].type != v.type || abs(p.uniforms[at].size) != v.count) {
          p.log = "uniform " + v.name + " differs between the shaders";
          return;
        }
        for(int i = 0; i < v.count; i++) {
          p.uniforms[at + i].slot[s] = v.slot + i * (sampler ? 1 : glslSlots(v.type));
        }
        const int comps = isdigit(v.type.back()) ? v.type.back() - '0' : 1; // "= vec3(1., .5, 0.)"
        if(!sampler && !v.array && v.type.compare(0, 3, "mat") && !v.init.empty()) {
          for(int c = 0; c < comps; c++) {
            p.values[s][v.slot].v[c] = v.init[std::min(size_t(c), v.init.size() - 1)];
          }
        }
      }
    };
    addAll(p.glsl[s].uniforms, false);
    addAll(p.glsl[s].samplers, true);
  }
  p.linked = p.log.empty();
  it->second = p;
}
void mglGetProgramiv(GLuint id, GLenum name, GLint *v)
{
  auto it = S->programs.find(id);
  *v = 0;
  if(it == S->programs.end()) {
    return;
  }
  const Program &p = it->second;
  switch(name) {
  case GL_LINK_STATUS: case GL_VALIDATE_STATUS: *v = p.linked; break;
  case GL_INFO_LOG_LENGTH: *v = GLint(p.log.size() + 1); break;
  case GL_ATTACHED_SHADERS: *v = GLint(p.shaders.size()); break;
  case GL_ACTIVE_UNIFORMS:
    *v = GLint(std::count_if(p.uniforms.begin(), p.uniforms.end(), [](const Uniform &u) { return u.size != 0; }));
    break;
  case GL_ACTIVE_ATTRIBUTES: *v = GLint(p.glsl[0].attributes.size()); break;
  case GL_ACTIVE_UNIFORM_MAX_LENGTH: case GL_ACTIVE_ATTRIBUTE_MAX_LENGTH: {
    size_t n = 0;
    for(auto &u : p.uniforms) {
      n = std::max(n, u.name.size() + 4); // "[0]" and the terminator
    }
    for(auto &a : p.glsl[0].attributes) {
      n = std::max(n, a.name.size() + 1);
    }
    *v = GLint(n);
    break;
  }
  }
}
void mglGetProgramInfoLog(GLuint p, GLsizei n, GLsizei *length, GLchar *out)
{
  auto it = S->programs.find(p);
  copyLog(it == S->programs.end() ? "" : it->second.log, n, length, out);
}
GLint mglGetUniformLocation(GLuint id, const GLchar *name)
{
  auto it = S->programs.find(id);
  std::string s = name;
  size_t b = s.find('['), element = 0;
  if(b != std::string::npos) {
    element = strtoul(s.c_str() + b + 1, nullptr, 10);
    s.resize(b);
  }
  if(it != S->programs.end()) {
    auto &u = it->second.uniforms;
    for(size_t i = 0; i < u.size(); i++) {
      if(u[i].name == s && u[i].size && element < size_t(abs(u[i].size))) {
        return GLint(i + element);
      }
    }
  }
  return -1;
}
GLint mglGetAttribLocation(GLuint id, const GLchar *name)
{
  auto it = S->programs.find(id);
  if(it != S->programs.end()) {
    auto &a = it->second.glsl[0].attributes;
    for(size_t i = 0; i < a.size(); i++) {
      if(a[i].name == name) {
        return GLint(GEM_ATTRIBS + i);
      }
    }
  }
  return -1;
}
static GLenum glType(const std::string &t)
{
  static const std::map<std::string, GLenum> types = {
    {"float", GL_FLOAT}, {"vec2", GL_FLOAT_VEC2}, {"vec3", GL_FLOAT_VEC3}, {"vec4", GL_FLOAT_VEC4},
    {"int", GL_INT}, {"ivec2", GL_INT_VEC2}, {"ivec3", GL_INT_VEC3}, {"ivec4", GL_INT_VEC4},
    {"bool", GL_BOOL}, {"bvec2", GL_BOOL_VEC2}, {"bvec3", GL_BOOL_VEC3}, {"bvec4", GL_BOOL_VEC4},
    {"mat2", GL_FLOAT_MAT2}, {"mat3", GL_FLOAT_MAT3}, {"mat4", GL_FLOAT_MAT4},
    {"sampler2D", GL_SAMPLER_2D}, {"sampler2DRect", GL_SAMPLER_2D_RECT},
  };
  auto it = types.find(t);
  return it == types.end() ? 0 : it->second;
}
static const Uniform *activeUniform(GLuint id, GLuint index)
{
  auto it = S->programs.find(id);
  if(it != S->programs.end()) {
    for(auto &u : it->second.uniforms) {
      if(u.size && !index--) {
        return &u;
      }
    }
  }
  S->error = GL_INVALID_VALUE;
  return nullptr;
}
void mglGetActiveUniform(GLuint id, GLuint index, GLsizei n, GLsizei *length, GLint *size, GLenum *type, GLchar *name)
{
  if(const Uniform *u = activeUniform(id, index)) {
    *size = abs(u->size);
    *type = glType(u->type);
    copyLog(u->name + (u->size < 0 ? "[0]" : ""), n, length, name);
  }
}
void mglGetActiveUniformsiv(GLuint id, GLsizei n, const GLuint *index, GLenum name, GLint *v)
{
  for(GLsizei i = 0; i < n; i++) {
    const Uniform *u = activeUniform(id, index[i]);
    v[i] = !u ? 0 : name == GL_UNIFORM_SIZE ? abs(u->size) : name == GL_UNIFORM_TYPE ? GLint(glType(u->type)) : 0;
  }
}
void mglGetActiveAttrib(GLuint id, GLuint index, GLsizei n, GLsizei *length, GLint *size, GLenum *type, GLchar *name)
{
  auto it = S->programs.find(id);
  if(it != S->programs.end() && index < it->second.glsl[0].attributes.size()) {
    const GlslVar &a = it->second.glsl[0].attributes[index];
    *size = 1;
    *type = glType(a.type);
    copyLog(a.name, n, length, name);
  }
}

// n elements of rows float4s, comps numbers in each
static void setUniform(GLint loc, GLsizei n, int rows, int comps, bool transpose, const std::function<float(int)> &at)
{
  auto it = S->programs.find(S->program);
  if(loc < 0 || it == S->programs.end()) {
    return;
  }
  Program &p = it->second;
  for(GLsizei e = 0; e < n && size_t(loc + e) < p.uniforms.size(); e++) {
    const Uniform &u = p.uniforms[loc + e];
    if(e && u.size) {
      return; // past the end of the array
    }
    if(u.sampler) {
      p.units[loc + e] = int(at(e));
      continue;
    }
    if(glslSlots(u.type) != rows) {
      S->error = GL_INVALID_OPERATION;
      return;
    }
    for(int s = 0; s < 2; s++) {
      for(int r = 0; u.slot[s] >= 0 && r < rows; r++) {
        for(int c = 0; c < comps; c++) {
          p.values[s][u.slot[s] + r].v[c] = at(e * rows * comps + (transpose ? c * comps + r : r * comps + c));
        }
      }
    }
  }
}
#define UNIFORM(N) \
  void mglUniform##N##fv(GLint l, GLsizei n, const GLfloat *v) { setUniform(l, n, 1, N, false, [=](int i) { return v[i]; }); } \
  void mglUniform##N##iv(GLint l, GLsizei n, const GLint *v) { setUniform(l, n, 1, N, false, [=](int i) { return float(v[i]); }); }
#define UNIFORM_MATRIX(N) \
  void mglUniformMatrix##N##fv(GLint l, GLsizei n, GLboolean t, const GLfloat *v) { setUniform(l, n, N, N, t, [=](int i) { return v[i]; }); }
UNIFORM(1) UNIFORM(2) UNIFORM(3) UNIFORM(4)
UNIFORM_MATRIX(2) UNIFORM_MATRIX(3) UNIFORM_MATRIX(4)
void mglUniform1f(GLint l, GLfloat v) { mglUniform1fv(l, 1, &v); }
void mglUniform1i(GLint l, GLint v) { mglUniform1iv(l, 1, &v); }

/* ================================================ state ==== */

void mglEnable(GLenum cap) { S->caps[cap] = true; }
void mglDisable(GLenum cap) { S->caps[cap] = false; }
GLboolean mglIsEnabled(GLenum cap) { return S->caps[cap]; }
void mglViewport(GLint x, GLint y, GLsizei w, GLsizei h) { S->viewport[0] = x, S->viewport[1] = y, S->viewport[2] = w, S->viewport[3] = h; }
void mglScissor(GLint x, GLint y, GLsizei w, GLsizei h) { S->scissor[0] = x, S->scissor[1] = y, S->scissor[2] = w, S->scissor[3] = h; }
void mglClearColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a) { S->clear = Vec4Make(r, g, b, a); }
void mglClearDepthf(GLfloat d) { S->clearDepth = std::clamp(d, 0.f, 1.f); }
void mglClearStencil(GLint s) { S->clearStencil = s; }
void mglClear(GLbitfield what)
{
  what &= GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT;
  const GLboolean *m = S->colorMask;
  const bool masked = (what & GL_COLOR_BUFFER_BIT && !(m[0] && m[1] && m[2] && m[3])) || (what & GL_DEPTH_BUFFER_BIT && !S->depthMask) ||
                      (what & GL_STENCIL_BUFFER_BIT && (S->stencilWrite & 255) != 255);
  if(!S->caps[GL_SCISSOR_TEST] && !masked) {
    pass(what);
    return;
  }
  // Metal clears whole attachments only: draw over the part that GL would clear
  id<MTLRenderCommandEncoder> e = pass();
  if(!e || !area(e, false)) {
    return;
  }
  GLboolean keep[4];
  std::copy(m, m + 4, keep);
  if(!(what & GL_COLOR_BUFFER_BIT)) {
    std::fill(S->colorMask, S->colorMask + 4, 0);
  }
  id<MTLRenderPipelineState> ps = pipeline(builtin(@"clear"), S->target.pixelFormat, S->targetDepth, S->samples, false);
  std::copy(keep, keep + 4, S->colorMask);
  if(!ps) {
    return;
  }
  [e setRenderPipelineState:ps];
  [e setDepthStencilState:depthStencil(what & GL_DEPTH_BUFFER_BIT, true, what & GL_STENCIL_BUFFER_BIT)];
  [e setStencilReferenceValue:S->clearStencil];
  [e setCullMode:MTLCullModeNone];
  [e setDepthBias:0 slopeScale:0 clamp:0];
  [e setVertexBytes:&S->clearDepth length:4 atIndex:0];
  [e setFragmentBytes:&S->clear length:16 atIndex:0];
  [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}
void mglBlendFuncSeparate(GLenum a, GLenum b, GLenum c, GLenum d) { S->blend[0] = a, S->blend[1] = b, S->blend[2] = c, S->blend[3] = d; }
void mglBlendFunc(GLenum s, GLenum d) { mglBlendFuncSeparate(s, d, s, d); }
void mglBlendEquation(GLenum e) { S->blendEq = e; }
void mglColorMask(GLboolean r, GLboolean g, GLboolean b, GLboolean a) { S->colorMask[0] = r, S->colorMask[1] = g, S->colorMask[2] = b, S->colorMask[3] = a; }
void mglDepthMask(GLboolean m) { S->depthMask = m; }
void mglDepthFunc(GLenum f)
{
  f >= GL_NEVER && f <= GL_ALWAYS ? S->depthFunc = f : S->error = GL_INVALID_ENUM;
}
void mglDepthRangef(GLfloat n, GLfloat f) { S->depthNear = n, S->depthFar = f; }
void mglCullFace(GLenum f) { S->cull = f; }
void mglFrontFace(GLenum f) { S->front = f; }
void mglLineWidth(GLfloat w) { S->lineWidth = w; }
void mglPolygonOffset(GLfloat f, GLfloat u) { S->offsetFactor = f, S->offsetUnits = u; }
void mglStencilFunc(GLenum f, GLint r, GLuint m)
{
  if(f < GL_NEVER || f > GL_ALWAYS) {
    S->error = GL_INVALID_ENUM;
    return;
  }
  S->stencilFunc = f, S->stencilRef = std::clamp(r, 0, 255), S->stencilRead = m;
}
void mglStencilOp(GLenum a, GLenum b, GLenum c) { S->stencilOp[0] = a, S->stencilOp[1] = b, S->stencilOp[2] = c; }
void mglStencilMask(GLuint m) { S->stencilWrite = m; }
void mglFlush(void) {} // mtlEndFrame does
void mglFinish(void) { commit(true); }

void mglGetFloatv(GLenum name, GLfloat *v)
{
  switch(name) {
  case GL_COLOR_CLEAR_VALUE: memcpy(v, S->clear.v, 16); break;
  case GL_LINE_WIDTH: *v = S->lineWidth; break;
  case GL_DEPTH_CLEAR_VALUE: *v = S->clearDepth; break;
  case GL_DEPTH_RANGE: v[0] = S->depthNear, v[1] = S->depthFar; break;
  default: {
    GLint i[4] = {};
    mglGetIntegerv(name, i);
    std::copy(i, i + (name == GL_VIEWPORT || name == GL_SCISSOR_BOX ? 4 : 1), v);
  }
  }
}
void mglGetIntegerv(GLenum name, GLint *v)
{
  switch(name) {
  case GL_VIEWPORT: std::copy(S->viewport, S->viewport + 4, v); break;
  case GL_SCISSOR_BOX: std::copy(S->scissor, S->scissor + 4, v); break;
  case GL_BLEND_SRC: case GL_BLEND_SRC_RGB: *v = S->blend[0]; break;
  case GL_BLEND_DST: case GL_BLEND_DST_RGB: *v = S->blend[1]; break;
  case GL_BLEND_SRC_ALPHA: *v = S->blend[2]; break;
  case GL_BLEND_DST_ALPHA: *v = S->blend[3]; break;
  case GL_BLEND_EQUATION: *v = S->blendEq; break;
  case GL_DEPTH_FUNC: *v = S->depthFunc; break;
  case GL_CULL_FACE_MODE: *v = S->cull; break;
  case GL_FRONT_FACE: *v = S->front; break;
  case GL_ACTIVE_TEXTURE: *v = GL_TEXTURE0 + S->unit; break;
  case GL_TEXTURE_BINDING_2D: *v = S->bound[S->unit]; break;
  case GL_ARRAY_BUFFER_BINDING: *v = S->arrayBuffer; break;
  case GL_ELEMENT_ARRAY_BUFFER_BINDING: *v = S->indexBuffer; break;
  case GL_FRAMEBUFFER_BINDING: *v = S->fbo; break;
  case GL_CURRENT_PROGRAM: *v = S->program; break;
  case GL_MAX_TEXTURE_SIZE: case GL_MAX_RENDERBUFFER_SIZE: *v = 8192; break;
  case GL_MAX_TEXTURE_IMAGE_UNITS: *v = TEXUNITS; break;
  case GL_MAX_VERTEX_ATTRIBS: *v = ATTRIBS; break;
  case GL_RED_BITS: case GL_GREEN_BITS: case GL_BLUE_BITS: case GL_ALPHA_BITS: case GL_STENCIL_BITS: *v = 8; break;
  case GL_DEPTH_BITS: *v = 32; break;
  default: *v = 0; S->error = GL_INVALID_ENUM;
  }
}
void mglGetBooleanv(GLenum name, GLboolean *v)
{
  if(name == GL_COLOR_WRITEMASK) {
    std::copy(S->colorMask, S->colorMask + 4, v);
  } else if(name == GL_DEPTH_WRITEMASK) {
    *v = S->depthMask;
  } else {
    GLint i[4] = {};
    mglGetIntegerv(name, i);
    *v = i[0] != 0;
  }
}
const GLubyte *mglGetString(GLenum name)
{
  static const std::string gpu = device().name.UTF8String;
  const char *s = name == GL_VENDOR ? "Gem" : name == GL_RENDERER ? gpu.c_str() : name == GL_VERSION ? "2.1 Metal" : name == GL_SHADING_LANGUAGE_VERSION ? "1.20" : "";
  return reinterpret_cast<const GLubyte *>(s);
}
GLenum mglGetError(void)
{
  GLenum e = S->error;
  S->error = GL_NO_ERROR;
  return e;
}
} // extern "C"
