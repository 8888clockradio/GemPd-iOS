// Column-major 4x4 matrices and small vectors, laid out as GL and Metal expect them.
#pragma once
#include <cmath>

union Vec3 {
  struct { float x, y, z; };
  float v[3];
};
union alignas(16) Vec4 {
  struct { float x, y, z, w; };
  struct { float r, g, b, a; };
  float v[4];
};
struct alignas(16) Mat4 {
  float m[16];
};
const Mat4 Mat4Identity = {{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}};

inline Vec3 Vec3Make(float x, float y, float z) { return {{x, y, z}}; }
inline Vec4 Vec4Make(float x, float y, float z, float w) { return {{x, y, z, w}}; }
inline Vec3 Vec3Subtract(Vec3 a, Vec3 b) { return {{a.x - b.x, a.y - b.y, a.z - b.z}}; }
inline Vec3 Vec3CrossProduct(Vec3 a, Vec3 b) { return {{a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}}; }
inline float Vec3Length(Vec3 a) { return sqrtf(a.x * a.x + a.y * a.y + a.z * a.z); }
inline Vec3 Vec3Normalize(Vec3 a)
{
  float l = Vec3Length(a);
  return l > 0 ? Vec3{{a.x / l, a.y / l, a.z / l}} : a;
}

inline Mat4 Mat4Multiply(const Mat4 &a, const Mat4 &b)
{
  Mat4 r;
  for(int c = 0; c < 4; c++) {
    for(int i = 0; i < 4; i++) {
      r.m[c * 4 + i] = a.m[i] * b.m[c * 4] + a.m[4 + i] * b.m[c * 4 + 1] + a.m[8 + i] * b.m[c * 4 + 2] + a.m[12 + i] * b.m[c * 4 + 3];
    }
  }
  return r;
}
inline Vec4 Mat4MultiplyVector4(const Mat4 &a, Vec4 b)
{
  Vec4 r;
  for(int i = 0; i < 4; i++) {
    r.v[i] = a.m[i] * b.x + a.m[4 + i] * b.y + a.m[8 + i] * b.z + a.m[12 + i] * b.w;
  }
  return r;
}
inline Vec3 Mat4MultiplyVector3(const Mat4 &a, Vec3 b)
{
  Vec4 r = Mat4MultiplyVector4(a, {{b.x, b.y, b.z, 0}});
  return {{r.x, r.y, r.z}};
}
// inverse transpose of the upper 3x3, for normals: the cofactors over the determinant
inline Mat4 Mat4Normal(const Mat4 &a)
{
  Vec3 x = {{a.m[0], a.m[1], a.m[2]}}, y = {{a.m[4], a.m[5], a.m[6]}}, z = {{a.m[8], a.m[9], a.m[10]}};
  Vec3 c[3] = {Vec3CrossProduct(y, z), Vec3CrossProduct(z, x), Vec3CrossProduct(x, y)};
  float d = x.x * c[0].x + x.y * c[0].y + x.z * c[0].z;
  Mat4 r = Mat4Identity;
  for(int i = 0; i < 9; i++) {
    r.m[i / 3 * 4 + i % 3] = d != 0 ? c[i / 3].v[i % 3] / d : 0;
  }
  return r;
}
inline Mat4 Mat4MakeWithArray(const float *m)
{
  Mat4 r;
  for(int i = 0; i < 16; i++) {
    r.m[i] = m[i];
  }
  return r;
}
inline Mat4 Mat4MakeTranslation(float x, float y, float z) { return {{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1}}; }
inline Mat4 Mat4MakeScale(float x, float y, float z) { return {{x, 0, 0, 0, 0, y, 0, 0, 0, 0, z, 0, 0, 0, 0, 1}}; }
inline Mat4 Mat4MakeRotation(float radians, float x, float y, float z)
{
  Vec3 n = Vec3Normalize({{x, y, z}});
  float c = cosf(radians), s = sinf(radians), k = 1 - c;
  return {{k * n.x * n.x + c, k * n.x * n.y + s * n.z, k * n.x * n.z - s * n.y, 0,
           k * n.x * n.y - s * n.z, k * n.y * n.y + c, k * n.y * n.z + s * n.x, 0,
           k * n.x * n.z + s * n.y, k * n.y * n.z - s * n.x, k * n.z * n.z + c, 0, 0, 0, 0, 1}};
}
inline Mat4 Mat4MakeFrustum(float l, float r, float b, float t, float n, float f)
{
  return {{2 * n / (r - l), 0, 0, 0, 0, 2 * n / (t - b), 0, 0,
           (r + l) / (r - l), (t + b) / (t - b), -(f + n) / (f - n), -1, 0, 0, -2 * f * n / (f - n), 0}};
}
inline Mat4 Mat4MakeOrtho(float l, float r, float b, float t, float n, float f)
{
  return {{2 / (r - l), 0, 0, 0, 0, 2 / (t - b), 0, 0, 0, 0, -2 / (f - n), 0,
           -(r + l) / (r - l), -(t + b) / (t - b), -(f + n) / (f - n), 1}};
}
