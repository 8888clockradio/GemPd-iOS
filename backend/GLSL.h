// GLSL 1.x (what Gem patches ship) -> Metal Shading Language.
#pragma once
#include <string>
#include <vector>

struct GlslVar {
  std::string name, type; // GLSL names
  std::string id;         // the name in the Metal source
  int count = 1;
  bool array = false;
  int slot = 0;           // uniforms: first float4 in the uniform buffer; samplers: texture index
  std::vector<float> init;
};
struct GlslShader {
  std::string msl;   // entry point: gem_main
  std::string error; // empty if the translation worked
  std::vector<GlslVar> uniforms, samplers, attributes, varyings;
  int slots = 0;     // size of the uniform buffer, in float4s
};
enum { GEM_ATTRIBS = 5 }; // vertex, normal, color, texcoord 0 and 1; a shader's own attributes follow

int glslSlots(const std::string &type); // float4s per element
// also: varyings the other stage reads; a vertex shader that lacks them outputs zeros
GlslShader translateGLSL(const std::string &source, bool vertex, const std::vector<GlslVar> &also = {});
extern const char *const gemPreludeMSL; // declarations shared by all shaders
extern const char *const gemFixedMSL;   // the fixed-function pipeline: gem_fixed_vs/fs, clear and present
