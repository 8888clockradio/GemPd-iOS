// How it works: a GLSL shader's globals and functions become the members of a C++ struct, which Metal's compiler
// accepts nearly as they are; the entry point fills in the inputs, calls main() and returns the outputs.
#include "GLSL.h"
#include <algorithm>
#include <cstring>
#include <functional>
#include <map>
#include <regex>

const char *const gemPreludeMSL = R"MSL(
#include <metal_stdlib>
using namespace metal;
// mirrors struct GemState in MetalGL.h
struct GemLight {
  float4 ambient, diffuse, specular, position, halfVector;
  packed_float3 spotDirection; float pad0;
  float spotExponent, spotCutoff, spotCosCutoff, constantAttenuation, linearAttenuation, quadraticAttenuation, on, pad1;
};
struct GemMaterial { float4 emission, ambient, diffuse, specular; float shininess, pad[3]; };
struct GemFog { float4 color; float density, start, end, scale; };
struct GemLightModel { float4 ambient; };
struct Gem {
  float4x4 mvp, mv, proj, normal, texM[2];
  float4 viewport;
  GemLightModel lightModel;
  GemMaterial material;
  GemFog fog;
  GemLight light[8];
  int lighting, colorMaterial, twoSided, fogMode;
  int tex[2], env[2];
  int alphaFunc; float alphaRef, lineWidth, pointSize;
};

typedef float2 vec2; typedef float3 vec3; typedef float4 vec4;
typedef int2 ivec2; typedef int3 ivec3; typedef int4 ivec4;
typedef bool2 bvec2; typedef bool3 bvec3; typedef bool4 bvec4;
typedef float2x2 mat2; typedef float3x3 mat3; typedef float4x4 mat4;

// GLSL constructors take any mix of scalars, vectors and matrices
struct GemFlat {
  float f[32]; int n = 0;
  void put(float v) { f[n++] = v; }
  void put(int v) { f[n++] = v; }
  void put(uint v) { f[n++] = v; }
  void put(bool v) { f[n++] = v; }
  void put(float2 v) { put(v.x); put(v.y); }
  void put(float3 v) { put(v.xy); put(v.z); }
  void put(float4 v) { put(v.xy); put(v.zw); }
  void put(int2 v) { put(float2(v)); }
  void put(int3 v) { put(float3(v)); }
  void put(int4 v) { put(float4(v)); }
  void put(bool2 v) { put(float2(v)); }
  void put(bool3 v) { put(float3(v)); }
  void put(bool4 v) { put(float4(v)); }
  void put(float2x2 m) { put(m[0]); put(m[1]); }
};
template<typename... A> GemFlat gem_flat(A... a) { GemFlat p; int d[] = {(p.put(a), 0)...}; (void)d; return p; }
template<typename... A> float2 gem_vec2(A... a) { GemFlat p = gem_flat(a...); return p.n == 1 ? float2(p.f[0]) : float2(p.f[0], p.f[1]); }
template<typename... A> float3 gem_vec3(A... a) { GemFlat p = gem_flat(a...); return p.n == 1 ? float3(p.f[0]) : float3(p.f[0], p.f[1], p.f[2]); }
template<typename... A> float4 gem_vec4(A... a) { GemFlat p = gem_flat(a...); return p.n == 1 ? float4(p.f[0]) : float4(p.f[0], p.f[1], p.f[2], p.f[3]); }
template<typename... A> int2 gem_ivec2(A... a) { return int2(gem_vec2(a...)); }
template<typename... A> int3 gem_ivec3(A... a) { return int3(gem_vec3(a...)); }
template<typename... A> int4 gem_ivec4(A... a) { return int4(gem_vec4(a...)); }
template<typename... A> float2x2 gem_mat2(A... a) {
  GemFlat p = gem_flat(a...);
  return p.n == 1 ? float2x2(p.f[0]) : float2x2(float2(p.f[0], p.f[1]), float2(p.f[2], p.f[3]));
}
template<typename... A> float3x3 gem_mat3(A... a) {
  GemFlat p = gem_flat(a...);
  return p.n == 1 ? float3x3(p.f[0]) : float3x3(float3(p.f[0], p.f[1], p.f[2]), float3(p.f[3], p.f[4], p.f[5]), float3(p.f[6], p.f[7], p.f[8]));
}
inline float3x3 gem_mat3(float3x3 m) { return m; }
inline float3x3 gem_mat3(float4x4 m) { return float3x3(m[0].xyz, m[1].xyz, m[2].xyz); }
template<typename... A> float4x4 gem_mat4(A... a) {
  GemFlat p = gem_flat(a...);
  return p.n == 1 ? float4x4(p.f[0]) : float4x4(float4(p.f[0], p.f[1], p.f[2], p.f[3]), float4(p.f[4], p.f[5], p.f[6], p.f[7]),
                                                float4(p.f[8], p.f[9], p.f[10], p.f[11]), float4(p.f[12], p.f[13], p.f[14], p.f[15]));
}
inline float4x4 gem_mat4(float4x4 m) { return m; }
inline float4x4 gem_mat4(float3x3 m) { return float4x4(float4(m[0], 0), float4(m[1], 0), float4(m[2], 0), float4(0, 0, 0, 1)); }

// GLSL built-ins that Metal lacks or names differently
template<typename T, typename U> T mod(T x, U y) { return x - y * floor(x / y); }
template<typename T> T atan(T y, T x) { return atan2(y, x); }
template<typename T> T inversesqrt(T x) { return rsqrt(x); }
template<typename T> T radians(T x) { return x * M_PI_F / 180.0; }
template<typename T> T degrees(T x) { return x * 180.0 / M_PI_F; }
inline float max(float a, int b) { return max(a, float(b)); }
inline float max(int a, float b) { return max(float(a), b); }
inline float min(float a, int b) { return min(a, float(b)); }
inline float min(int a, float b) { return min(float(a), b); }
inline float pow(float a, int b) { return pow(a, float(b)); }
template<typename T> auto lessThan(T a, T b) { return a < b; }
template<typename T> auto lessThanEqual(T a, T b) { return a <= b; }
template<typename T> auto greaterThan(T a, T b) { return a > b; }
template<typename T> auto greaterThanEqual(T a, T b) { return a >= b; }
template<typename T> auto equal(T a, T b) { return a == b; }
template<typename T> auto notEqual(T a, T b) { return a != b; }

struct sampler2D { texture2d<float> t; sampler s; };
typedef sampler2D sampler2DRect;
#ifdef GEM_VERTEX
inline vec4 texture2D(sampler2D x, vec2 p) { return x.t.sample(x.s, p, level(0)); }
inline vec4 texture2D(sampler2D x, vec2 p, float) { return x.t.sample(x.s, p, level(0)); }
#else
inline vec4 texture2D(sampler2D x, vec2 p) { return x.t.sample(x.s, p); }
inline vec4 texture2D(sampler2D x, vec2 p, float b) { return x.t.sample(x.s, p, bias(b)); }
#define dFdx dfdx
#define dFdy dfdy
#endif
inline vec4 texture2DLod(sampler2D x, vec2 p, float l) { return x.t.sample(x.s, p, level(l)); }
inline vec4 texture2DProj(sampler2D x, vec3 p) { return texture2D(x, p.xy / p.z); }
inline vec4 texture2DProj(sampler2D x, vec4 p) { return texture2D(x, p.xy / p.w); }
inline ivec2 textureSize2D(sampler2D x, int l) { return ivec2(x.t.get_width(l), x.t.get_height(l)); }
inline ivec2 textureSize2DRect(sampler2D x, int) { return textureSize2D(x, 0); }
inline ivec2 textureSize2DRect(sampler2D x) { return textureSize2D(x, 0); }
inline vec4 texture2DRect(sampler2D x, vec2 p) { return texture2DLod(x, p / vec2(textureSize2D(x, 0)), 0); }
inline vec4 texture2DRectProj(sampler2D x, vec3 p) { return texture2DRect(x, p.xy / p.z); }
inline vec4 gem_texture(sampler2D x, vec2 p) { return texture2D(x, p); }
inline vec4 gem_texture(sampler2D x, vec2 p, float b) { return texture2D(x, p, b); }

// Every render target is drawn upside down, so that row 0 is GL's bottom row, as in uploaded textures.
inline float4 gem_clip(float4 p) { return float4(p.x, -p.y, (p.z + p.w) * 0.5, p.w); }
// Metal has 1px lines only: corner c (0..5) of the two triangles that make up the wide line a-b.
// shortcut: a line that crosses the eye plane comes out wrong; clip it here if that ever shows
template<class V> V gem_wide(V a, V b, uint c, constant Gem &g) {
  bool atB = c == 2 || c == 3 || c == 5;
  float side = c == 1 || c == 4 || c == 5 ? 1 : -1;
  float2 px = g.viewport.zw * 0.5, d = (b.pos.xy / b.pos.w - a.pos.xy / a.pos.w) * px;
  V o = atB ? b : a;
  if(length(d) > 0) {
    o.pos.xy += normalize(float2(-d.y, d.x)) * side * g.lineWidth * 0.5 / px * o.pos.w;
  }
  return o;
}
#define gl_ModelViewProjectionMatrix gem.mvp
#define gl_ModelViewMatrix gem.mv
#define gl_ProjectionMatrix gem.proj
#define gl_NormalMatrix gem_mat3(gem.normal)
#define gl_TextureMatrix gem.texM
#define gl_LightSource gem.light
#define gl_LightModel gem.lightModel
#define gl_FrontMaterial gem.material
#define gl_BackMaterial gem.material
#define gl_Fog gem.fog
)MSL";

const char *const gemFixedMSL = R"MSL(
struct FixedOut {
  float4 pos [[position]]; float size [[point_size]];
  float4 front, back, tc0, tc1; float fog;
};
static float4 gem_light(constant Gem &g, float3 eye, float3 n, float4 color) {
  float4 amb = g.colorMaterial ? color : g.material.ambient, dif = g.colorMaterial ? color : g.material.diffuse;
  float3 c = g.material.emission.rgb + amb.rgb * g.lightModel.ambient.rgb;
  for(int i = 0; i < 8; i++) {
    constant GemLight &l = g.light[i];
    if(l.on == 0) continue;
    float3 L = l.position.xyz; float att = 1;
    if(l.position.w != 0) {
      L = L / l.position.w - eye;
      float d = length(L);
      att = 1 / (l.constantAttenuation + l.linearAttenuation * d + l.quadraticAttenuation * d * d);
    }
    L = normalize(L);
    if(l.spotCutoff < 180) {
      float s = dot(-L, normalize(float3(l.spotDirection)));
      att *= s < l.spotCosCutoff ? 0 : powr(max(s, 0.0), l.spotExponent);
    }
    float nl = max(dot(n, L), 0.0);
    c += att * (l.ambient.rgb * amb.rgb + nl * l.diffuse.rgb * dif.rgb);
    if(nl > 0) {
      float nh = max(dot(n, normalize(L + float3(0, 0, 1))), 0.0);
      c += att * (g.material.shininess > 0 ? powr(nh, g.material.shininess) : 1) * l.specular.rgb * g.material.specular.rgb;
    }
  }
  return saturate(float4(c, dif.a));
}
static FixedOut gem_vertex(device const float4 *a, constant Gem &g) {
  FixedOut o;
  o.pos = gem_clip(g.mvp * a[0]);
  o.size = g.pointSize;
  float4 eye = g.mv * a[0];
  o.front = o.back = a[2];
  if(g.lighting) {
    float3 n = gem_mat3(g.normal) * a[1].xyz;
    n = length(n) > 0 ? normalize(n) : n;
    o.front = gem_light(g, eye.xyz / eye.w, n, a[2]);
    o.back = g.twoSided ? gem_light(g, eye.xyz / eye.w, -n, a[2]) : o.front;
  }
  o.tc0 = a[3]; o.tc1 = a[4];
  o.fog = abs(eye.z / eye.w);
  return o;
}
vertex FixedOut gem_fixed_vs(uint i [[vertex_id]], device const float4 *a [[buffer(0)]], constant Gem &g [[buffer(1)]]) {
  if(g.lineWidth > 0) {
    uint s = i / 6 * 2;
    return gem_wide(gem_vertex(a + s * 5, g), gem_vertex(a + (s + 1) * 5, g), i % 6, g);
  }
  return gem_vertex(a + i * 5, g);
}
static float4 gem_env(float4 c, float4 t, int mode) {
  switch(mode) {
  case 1: return t;                                       // replace
  case 2: return float4(mix(c.rgb, t.rgb, t.a), c.a);     // decal
  case 3: return float4(saturate(c.rgb + t.rgb), c.a * t.a); // add
  default: return c * t;
  }
}
fragment float4 gem_fixed_fs(FixedOut in [[stage_in]], bool front [[front_facing]], constant Gem &g [[buffer(1)]],
                             texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]],
                             sampler s0 [[sampler(0)]], sampler s1 [[sampler(1)]]) {
  float4 c = front ? in.front : in.back;
  if(g.tex[0]) c = gem_env(c, t0.sample(s0, in.tc0.xy / in.tc0.w), g.env[0]);
  if(g.tex[1]) c = gem_env(c, t1.sample(s1, in.tc1.xy / in.tc1.w), g.env[1]);
  if(g.fogMode) {
    float z = in.fog * g.fog.density;
    float f = g.fogMode == 1 ? (g.fog.end - in.fog) * g.fog.scale : g.fogMode == 2 ? exp(-z) : exp(-z * z);
    c.rgb = mix(g.fog.color.rgb, c.rgb, saturate(f));
  }
  bool pass = true;
  switch(g.alphaFunc) { // 0: off, else GL_NEVER.. + 1 - 0x200
  case 1: pass = false; break;
  case 2: pass = c.a < g.alphaRef; break;
  case 3: pass = c.a == g.alphaRef; break;
  case 4: pass = c.a <= g.alphaRef; break;
  case 5: pass = c.a > g.alphaRef; break;
  case 6: pass = c.a != g.alphaRef; break;
  case 7: pass = c.a >= g.alphaRef; break;
  }
  if(!pass) discard_fragment();
  return c;
}

struct FlatOut { float4 pos [[position]]; float2 uv; };
static FlatOut gem_quad(uint i, float z) {
  float2 p = float2(i & 1, i >> 1);
  return {float4(p * 2 - 1, z, 1), p};
}
vertex FlatOut gem_clear_vs(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { return gem_quad(i, z); }
fragment float4 gem_clear_fs(FlatOut in [[stage_in]], constant float4 &c [[buffer(0)]]) { return c; }
vertex FlatOut gem_present_vs(uint i [[vertex_id]]) { return gem_quad(i, 0); } // uv.y up: row 0 of the texture is the bottom
fragment float4 gem_present_fs(FlatOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {
  return float4(t.sample(sampler(filter::nearest), in.uv).rgb, 1);
}
)MSL";

namespace
{
typedef std::map<std::string, std::string> Defs;
typedef std::vector<GlslVar> Vars;

std::string sub(const std::string &s, const char *re, const char *to)
{
  return std::regex_replace(s, std::regex(re), to);
}
std::string trim(const std::string &s)
{
  size_t a = s.find_first_not_of(" \t\r\n"), b = s.find_last_not_of(" \t\r\n");
  return a == std::string::npos ? "" : s.substr(a, b - a + 1);
}
size_t closing(const std::string &s, size_t open) // index of the bracket matching s[open]
{
  const char o = s[open], c = o == '(' ? ')' : o == '[' ? ']' : '}';
  int depth = 0;
  for(size_t i = open; i < s.size(); i++) {
    depth += s[i] == o ? 1 : s[i] == c ? -1 : 0;
    if(!depth) {
      return i;
    }
  }
  return std::string::npos;
}

// integer constant expressions, for #if and array sizes
struct Eval {
  const Defs &defs;
  std::string s;
  size_t p = 0;
  int depth = 0;
  bool take(const char *op)
  {
    while(p < s.size() && isspace(s[p])) {
      p++;
    }
    size_t n = strlen(op);
    if(s.compare(p, n, op)) {
      return false;
    }
    p += n;
    return true;
  }
  std::string word()
  {
    take("");
    size_t b = p;
    while(p < s.size() && (isalnum(s[p]) || s[p] == '_')) {
      p++;
    }
    return s.substr(b, p - b);
  }
  long atom()
  {
    if(take("!")) {
      return !atom();
    }
    if(take("-")) {
      return -atom();
    }
    if(take("(")) {
      long v = expr(0);
      take(")");
      return v;
    }
    std::string w = word();
    if(w == "defined") {
      bool paren = take("(");
      w = word();
      if(paren) {
        take(")");
      }
      return defs.count(w);
    }
    if(w.empty()) {
      p++; // not something we know: skip it
      return 0;
    }
    if(isdigit(w[0])) {
      return strtol(w.c_str(), nullptr, 0);
    }
    auto it = defs.find(w);
    return it == defs.end() || depth > 8 ? 0 : Eval{defs, it->second, 0, depth + 1}.expr(0);
  }
  long expr(int level)
  {
    static const std::vector<std::vector<const char *>> ops = {{"||"}, {"&&"}, {"==", "!="}, {"<=", ">=", "<", ">"}, {"+", "-"}, {"*", "/", "%"}};
    if(level == int(ops.size())) {
      return atom();
    }
    long a = expr(level + 1);
    for(bool again = true; again;) {
      again = false;
      for(const char *op : ops[level]) {
        if(!take(op)) {
          continue;
        }
        long b = expr(level + 1);
        std::string o = op;
        a = o == "||" ? a || b : o == "&&" ? a && b : o == "==" ? a == b : o == "!=" ? a != b : o == "<=" ? a <= b : o == ">=" ? a >= b
            : o == "<" ? a < b : o == ">" ? a > b : o == "+" ? a + b : o == "-" ? a - b : o == "*" ? a * b : !b ? 0 : o == "/" ? a / b : a % b;
        again = true;
        break;
      }
    }
    return a;
  }
};

// Runs the conditionals; collects the #defines in hoist (Metal's compiler expands them)
std::string preprocess(const std::string &src, Defs &defs, std::string &hoist)
{
  std::string out;
  std::vector<std::pair<bool, bool>> stack; // {this branch is live, some branch was}
  auto live = [&] {
    for(auto &f : stack) {
      if(!f.first) {
        return false;
      }
    }
    return true;
  };
  std::regex directive(R"(^\s*#\s*(\w+)\s*(.*)$)"), define(R"(^(\w+)(\([^)]*\))?\s*(.*)$)");
  for(size_t p = 0; p <= src.size();) {
    size_t e = std::min(src.find('\n', p), src.size());
    std::string line = src.substr(p, e - p);
    p = e + 1;
    std::smatch m, d;
    if(!std::regex_match(line, m, directive)) {
      out += (live() ? line : "") + "\n";
      continue;
    }
    const std::string cmd = m[1], arg = trim(m[2]);
    if(cmd == "if" || cmd == "ifdef" || cmd == "ifndef") {
      bool v = live() && (cmd == "if" ? Eval{defs, arg}.expr(0) != 0 : bool(defs.count(arg)) == (cmd == "ifdef"));
      stack.push_back({v, v});
    } else if((cmd == "elif" || cmd == "else") && !stack.empty()) {
      auto &f = stack.back();
      f.first = !f.second && (cmd == "else" || Eval{defs, arg}.expr(0));
      f.second |= f.first;
    } else if(cmd == "endif" && !stack.empty()) {
      stack.pop_back();
    } else if(cmd == "define" && live() && std::regex_match(arg, d, define)) {
      defs[d[1]] = d[3];
      hoist += line + "\n";
    } // #version, #extension and #pragma mean nothing here
    out += "\n";
  }
  return out;
}

std::string rewrite(std::string s)
{
  s = sub(s, R"(\\\r?\n)", " ");
  s = sub(s, R"(//[^\n]*)", "");
  for(size_t a; (a = s.find("/*")) != std::string::npos;) { // no regex: it recurses per character
    size_t b = s.find("*/", a + 2);
    std::string c = s.substr(a, b == std::string::npos ? b : b + 2 - a);
    s.replace(a, c.size(), std::string(std::count(c.begin(), c.end(), '\n'), '\n') + " ");
  }
  // words that are fine in GLSL but taken in Metal
  s = sub(s, R"(\b(kernel|vertex|fragment|constant|thread|device|half|sampler|template|class|new|delete|namespace|using|private|public|this|operator|short|char|long|unsigned|signed|auto|gem|size_t|access|array|M_PI)\b)", "$1_u");
  s = sub(s, R"(\b(lowp|mediump|highp|invariant|centroid|smooth)\b)", "");
  s = sub(s, R"(\blayout\s*\([^)]*\))", "");
  s = sub(s, R"(\bprecision\s+\w+\s*;)", "");
  s = sub(s, R"(\bftransform\s*\(\s*\))", "(gl_ModelViewProjectionMatrix * gl_Vertex)");
  s = sub(s, R"(\bdiscard\b)", "discard_fragment()");
  s = sub(s, R"(\btexture\s*\()", "gem_texture(");
  s = sub(s, R"(\bmain\b)", "gem_glsl_main");
  s = sub(s, R"(\((\s*)void(\s*)\))", "()");
  // array constructors: float[3](a, b, c) -> {a, b, c}
  std::regex arr(R"(\b(float|int|vec[234]|ivec[234]|mat[234])\s*\[\s*\w*\s*\]\s*\()");
  for(std::smatch m; std::regex_search(s, m, arr);) {
    size_t a = m.position(0), open = a + m.length(0) - 1, end = closing(s, open);
    if(end == std::string::npos) {
      break;
    }
    s = s.substr(0, a) + "{" + s.substr(open + 1, end - open - 1) + "}" + s.substr(end + 1);
  }
  s = sub(s, R"(\b(vec[234]|ivec[234]|mat[234])\s*\()", "gem_$1(");
  // .stpq swizzles
  std::regex swz(R"(\.\s*([stpq]{1,4})\b(?!\s*\())");
  std::string out;
  size_t last = 0;
  for(std::sregex_iterator i(s.begin(), s.end(), swz), e; i != e; ++i) {
    out += s.substr(last, i->position(0) - last) + ".";
    for(char c : i->str(1)) {
      out += c == 's' ? 'x' : c == 't' ? 'y' : c == 'p' ? 'z' : 'w';
    }
    last = i->position(0) + i->length(0);
  }
  return out + s.substr(last);
}

// "vec3 a, b[2] = ..." -> variables
void declare(const std::string &decl, const Defs &defs, Vars &out)
{
  std::smatch m;
  if(!std::regex_search(decl, m, std::regex(R"(^\s*(\w+)\s+)"))) {
    return;
  }
  const std::string type = m[1], rest = decl.substr(m.length(0));
  std::vector<std::string> parts(1);
  int depth = 0;
  for(char c : rest) {
    depth += c == '(' || c == '{' || c == '[' ? 1 : c == ')' || c == '}' || c == ']' ? -1 : 0;
    if(c == ',' && !depth) {
      parts.emplace_back();
    } else {
      parts.back() += c;
    }
  }
  std::regex one(R"(^\s*(\w+)\s*(\[([^\]]*)\])?\s*(=([\s\S]*))?$)"), number(R"((^|[^\w.])(-?(\d+\.?\d*|\.\d+)([eE][-+]?\d+)?))");
  for(auto &p : parts) {
    if(!std::regex_match(p, m, one)) {
      continue;
    }
    GlslVar v;
    v.id = m[1];
    v.name = sub(v.id, "_u$", "");
    v.type = type;
    v.array = m[2].matched;
    v.count = v.array ? std::max(1L, Eval{defs, m[3]}.expr(0)) : 1;
    const std::string init = m[5];
    for(std::sregex_iterator i(init.begin(), init.end(), number), e; i != e; ++i) {
      v.init.push_back(strtof(i->str(2).c_str(), nullptr));
    }
    out.push_back(v);
  }
}

// varyings as Metal stage inputs/outputs: no arrays or matrices there, so one member per vector
void leaves(const Vars &vars, const std::function<void(const std::string &type, const std::string &member, const std::string &expr)> &f)
{
  for(auto &v : vars) {
    int cols = v.type.compare(0, 3, "mat") ? 0 : v.type[3] - '0';
    for(int i = 0; i < v.count; i++) {
      std::string m = "v_" + v.id + "_" + std::to_string(i), e = v.id + (v.array ? "[" + std::to_string(i) + "]" : "");
      for(int c = 0; c < std::max(cols, 1); c++) {
        std::string k = std::to_string(c);
        cols ? f("vec" + std::to_string(cols), m + "_" + k, e + "[" + k + "]") : f(v.type, m, e);
      }
    }
  }
}
} // namespace

int glslSlots(const std::string &type)
{
  return type.compare(0, 3, "mat") ? 1 : type[3] - '0';
}

GlslShader translateGLSL(const std::string &source, bool vertex, const Vars &also)
{
  GlslShader out;
  Defs defs = {{"__VERSION__", "120"}};
  std::string hoist, body, members, frag;
  std::string s = preprocess(rewrite(source), defs, hoist);

  // split the global scope into declarations and functions
  for(size_t p = 0; p < s.size();) {
    size_t e = p;
    bool function = false;
    for(; e < s.size() && s[e] != ';'; e++) {
      if(s[e] != '{' && s[e] != '(') {
        continue;
      }
      size_t c = closing(s, e);
      if(c == std::string::npos) {
        out.error = "unbalanced brackets";
        return out;
      }
      bool head = s[e] == '(';
      e = c;
      size_t next = s.find_first_not_of(" \t\r\n", c + 1);
      if(head && next != std::string::npos && s[next] == '{') {
        e = closing(s, next);
        if(e == std::string::npos) {
          out.error = "unbalanced braces";
          return out;
        }
        function = true;
        break;
      }
    }
    std::string chunk = trim(s.substr(p, e - p + (function ? 1 : 0)));
    const size_t line = 1 + std::count(s.begin(), s.begin() + std::min(s.find_first_not_of(" \t\r\n", p), s.size()), '\n');
    p = e + 1;
    std::smatch m;
    if(chunk.empty()) {
      continue;
    }
    if(function) {
      size_t a = chunk.find('('), b = closing(chunk, a);
      std::string args = chunk.substr(a, b - a + 1);
      args = sub(args, R"(\b(inout|out)\s+(\w+)\s+)", "thread $2 &");
      args = sub(args, R"(\bin\s+)", "");
      // errors in functions are reported with the line of the patch's shader
      body += "#line " + std::to_string(line) + " \"shader\"\n" + chunk.substr(0, a) + args + chunk.substr(b + 1) + "\n#line 1 \"generated\"\n";
    } else if(std::regex_search(chunk, m, std::regex(R"(^(uniform|attribute|varying|in|out)\s+)"))) {
      const std::string q = m[1], decl = chunk.substr(m.length(0));
      Vars v;
      declare(decl, defs, v);
      if(v.empty()) {
        out.error = "cannot parse: " + chunk;
        return out;
      }
      if(v[0].type == "samplerCube" || v[0].type == "sampler3D" || v[0].type == "sampler1D" || v[0].type.find("Shadow") != std::string::npos) {
        out.error = v[0].type + " is not supported";
        return out;
      }
      const bool sampler = v[0].type.compare(0, 9, "sampler2D") == 0;
      Vars &to = q == "uniform" ? (sampler ? out.samplers : out.uniforms) : q == "attribute" || (q == "in" && vertex) ? out.attributes : out.varyings;
      if(q == "out" && !vertex) {
        frag = v[0].id;
      } else {
        to.insert(to.end(), v.begin(), v.end());
      }
      for(auto &x : v) {
        members += "  " + x.type + " " + x.id + (x.array ? "[" + std::to_string(x.count) + "]" : "") + ";\n";
      }
    } else if(std::regex_search(chunk, m, std::regex(R"(^const\s+int\s+(\w+)\s*=([\s\S]*)$)")) && m[2].str().find(',') == std::string::npos) {
      defs[m[1]] = m[2]; // may size an array, which a member cannot
      hoist += "constant int " + m[1].str() + " = " + m[2].str() + ";\n";
    } else if(!chunk.compare(0, 6, "struct")) {
      hoist += chunk + ";\n";
    } else if(!std::regex_match(chunk, std::regex(R"(^\w+\s+\w+\s*\([^)]*\)$)"))) { // prototypes are not needed
      members += "  " + chunk + ";\n";
    }
  }
  if(body.find("gem_glsl_main") == std::string::npos) {
    out.error = "no main() in shader";
    return out;
  }

  // entry point
  std::string io, in, ret;
  std::string load, tex;
  int nt = 0;
  for(auto &v : out.samplers) {
    if(v.array) {
      out.error = "arrays of samplers are not supported";
      return out;
    }
    v.slot = nt++;
    std::string i = std::to_string(v.slot);
    tex += ", texture2d<float> t" + i + " [[texture(" + i + ")]], sampler s" + i + " [[sampler(" + i + ")]]";
    load += "  s." + v.id + ".t = t" + i + "; s." + v.id + ".s = s" + i + ";\n";
  }
  for(auto &v : out.uniforms) {
    v.slot = out.slots;
    const int n = glslSlots(v.type);
    for(int i = 0; i < v.count; i++, out.slots += n) {
      auto u = [&](int k) { return "u[" + std::to_string(out.slots + k) + "]"; };
      std::string e, dim = std::string(".xyzw").substr(0, 1 + (isdigit(v.type.back()) ? v.type.back() - '0' : 1));
      if(!v.type.compare(0, 3, "mat")) {
        for(int k = 0; k < n; k++) {
          e += (k ? ", " : "") + u(k) + dim;
        }
        e = "float" + std::to_string(n) + "x" + std::to_string(n) + "(" + e + ")";
      } else if(v.type.compare(0, 3, "vec") && !isdigit(v.type.back())) {
        e = v.type + "(" + u(0) + ".x)";
      } else {
        e = v.type + "(" + u(0) + dim + ")";
      }
      load += "  s." + v.id + (v.array ? "[" + std::to_string(i) + "]" : "") + " = " + e + ";\n";
    }
  }
  Vars extra;
  for(auto &a : also) {
    bool have = false;
    for(auto &v : out.varyings) {
      have |= v.id == a.id;
    }
    if(!have) {
      extra.push_back(a);
    }
  }
  leaves(out.varyings, [&](const std::string &type, const std::string &m, const std::string &e) {
    const bool flat = type[0] == 'i';
    io += "  " + type + " " + m + " [[user(" + m + ")" + (flat && !vertex ? ", flat" : "") + "]];\n";
    in += "  s." + e + " = in." + m + ";\n";
    ret += "  o." + m + " = s." + e + ";\n";
  });
  leaves(extra, [&](const std::string &type, const std::string &m, const std::string &) {
    io += "  " + type + " " + m + " [[user(" + m + ")]];\n";
    ret += "  o." + m + " = " + type + "(0);\n";
  });
  const std::string common = "  float4 color [[user(gem_color)]], tc0 [[user(gem_tc0)]], tc1 [[user(gem_tc1)]];\n" + io + "};\n";
  const std::string bind = "constant Gem &g [[buffer(1)]], constant float4 *u [[buffer(2)]]" + tex;
  const std::string self = "struct Shader {\n  constant Gem &gem;\n  Shader(constant Gem &g) : gem(g) {}\n  vec4 gl_TexCoord[8];\n";
  out.msl = (vertex ? "#define GEM_VERTEX\n" : "") + std::string(gemPreludeMSL) + hoist;
  if(vertex) {
    const std::string n = std::to_string(GEM_ATTRIBS + out.attributes.size());
    std::string attr;
    for(size_t i = 0; i < out.attributes.size(); i++) {
      const GlslVar &v = out.attributes[i];
      const char d = v.type.back();
      attr += "  s." + v.id + " = " + v.type + "(a[" + std::to_string(GEM_ATTRIBS + i) + "]" + (d == '4' ? "" : d == '3' ? ".xyz" : d == '2' ? ".xy" : ".x") + ");\n";
    }
    std::string args = "g, u";
    std::string params = "constant Gem &g, constant float4 *u";
    for(int i = 0; i < nt; i++) {
      std::string k = std::to_string(i);
      args += ", t" + k + ", s" + k;
      params += ", texture2d<float> t" + k + ", sampler s" + k;
    }
    out.msl += self +
               "  vec4 gl_Vertex, gl_Color, gl_MultiTexCoord0, gl_MultiTexCoord1; vec3 gl_Normal;\n"
               "  vec4 gl_Position, gl_FrontColor, gl_BackColor, gl_ClipVertex; float gl_PointSize, gl_FogFragCoord;\n" + members + body + "};\n"
               "struct Out {\n  float4 pos [[position]]; float size [[point_size]];\n" + common +
               "static Out run(device const float4 *a, " + params + ") {\n  Shader s(g);\n"
               "  s.gl_Vertex = a[0]; s.gl_Normal = a[1].xyz; s.gl_Color = s.gl_FrontColor = a[2];\n"
               "  s.gl_TexCoord[0] = s.gl_MultiTexCoord0 = a[3]; s.gl_TexCoord[1] = s.gl_MultiTexCoord1 = a[4]; s.gl_PointSize = g.pointSize;\n" + attr + load +
               "  s.gem_glsl_main();\n"
               "  Out o;\n  o.pos = gem_clip(s.gl_Position); o.size = s.gl_PointSize; o.color = s.gl_FrontColor; o.tc0 = s.gl_TexCoord[0]; o.tc1 = s.gl_TexCoord[1];\n" + ret +
               "  return o;\n}\n"
               "vertex Out gem_main(uint i [[vertex_id]], device const float4 *a [[buffer(0)]], " + bind + ") {\n"
               "  if(g.lineWidth > 0) {\n    uint n = i / 6 * 2;\n"
               "    return gem_wide(run(a + n * " + n + ", " + args + "), run(a + (n + 1) * " + n + ", " + args + "), i % 6, g);\n  }\n"
               "  return run(a + i * " + n + ", " + args + ");\n}\n";
  } else {
    const bool point = s.find("gl_PointCoord") != std::string::npos;
    const std::string result = !frag.empty() ? frag : s.find("gl_FragData") != std::string::npos ? "gl_FragData[0]" : "gl_FragColor";
    out.msl += self + "  vec4 gl_Color, gl_FragCoord, gl_FragColor, gl_FragData[8]; vec2 gl_PointCoord; bool gl_FrontFacing;\n" + members + body + "};\n"
               "struct In {\n  float4 pos [[position]];\n" + common +
               "fragment float4 gem_main(In in [[stage_in]], bool front [[front_facing]], " + (point ? "float2 pc [[point_coord]], " : "") + bind + ") {\n"
               "  Shader s(g);\n  s.gl_FragCoord = in.pos; s.gl_Color = in.color; s.gl_TexCoord[0] = in.tc0; s.gl_TexCoord[1] = in.tc1; s.gl_FrontFacing = front;\n" +
               (point ? "  s.gl_PointCoord = float2(pc.x, 1 - pc.y);\n" : "") + in + load + "  s.gem_glsl_main();\n  return s." + result + ";\n}\n";
  }
  return out;
}
