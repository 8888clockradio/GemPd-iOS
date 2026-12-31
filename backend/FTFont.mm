#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#include "FTFont.h"
#include "Gem/GemGL.h"
#include "GemGL.h"
#include "GemMath.h"
#include <algorithm>
#include <cmath>
#include <vector>

struct FTFont::Impl {
  CGFontRef face = nullptr;
  CTFontRef font = nullptr;
  // the last line rendered, as an alpha texture
  std::wstring text;
  GLuint texture = 0;
  int w = 0, h = 0;     // in pixels, like
  float x = 0, y = 0;   // the lower left corner
  float scale = 1;      // pixels per font unit
  std::vector<uint8_t> rgba;

  CTLineRef line(const std::wstring &s) const
  {
    NSString *str = [[NSString alloc] initWithBytes:s.data() length:s.size() * sizeof(wchar_t)
                                           encoding:NSUTF32LittleEndianStringEncoding];
    NSDictionary *attr = @{(id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorFromContextAttributeName: @YES};
    return CTLineCreateWithAttributedString((CFAttributedStringRef)[[NSAttributedString alloc] initWithString:str ?: @"" attributes:attr]);
  }

  // Pixels that a font unit covers on the screen, where the text is about to be drawn
  static float pixelsPerUnit(CGRect b)
  {
    Mat4 mv, proj;
    GLint vp[4];
    glGetFloatv(GL_MODELVIEW_MATRIX, mv.m);
    glGetFloatv(GL_PROJECTION_MATRIX, proj.m);
    glGetIntegerv(GL_VIEWPORT, vp);
    const Mat4 m = Mat4Multiply(proj, mv);
    const float x[4] = {float(CGRectGetMinX(b)), float(CGRectGetMaxX(b)), float(CGRectGetMaxX(b)), float(CGRectGetMinX(b))};
    const float y[4] = {float(CGRectGetMinY(b)), float(CGRectGetMinY(b)), float(CGRectGetMaxY(b)), float(CGRectGetMaxY(b))};
    CGPoint q[4];
    for(int i = 0; i < 4; i++) {
      Vec4 c = Mat4MultiplyVector4(m, Vec4Make(x[i], y[i], 0, 1));
      if(c.w <= 0) {
        return 1; // reaches behind the viewer
      }
      q[i] = CGPointMake(c.x / c.w * vp[2] / 2, c.y / c.w * vp[3] / 2);
    }
    float best = 0;
    for(int i = 0; i < 4; i++) {
      const int j = (i + 1) % 4;
      const float len = hypotf(x[j] - x[i], y[j] - y[i]);
      best = len > 0 ? std::max(best, float(hypot(q[j].x - q[i].x, q[j].y - q[i].y)) / len) : best;
    }
    return best;
  }

  // onScreen: for a quad in space, as opposed to one pixel per unit
  bool rasterize(const std::wstring &s, bool antialias, bool onScreen)
  {
    const bool same = s == text && !rgba.empty();
    if(same && !onScreen) {
      return true;
    }
    CTLineRef l = line(s);
    CGRect b = CTLineGetBoundsWithOptions(l, kCTLineBoundsUseGlyphPathBounds);
    if(CGRectIsEmpty(b)) {
      CFRelease(l);
      return false;
    }
    float want = 1;
    if(onScreen) {
      // in steps, so that moving text is not redrawn at every frame; when it gets smaller, mipmaps do
      want = powf(2, ceilf(log2f(std::max(pixelsPerUnit(b), .01f)) * 2) / 2);
      want = std::min(want, float(4000 / std::max(b.size.width, b.size.height)));
      if(same && want <= scale) {
        CFRelease(l);
        return true;
      }
    }
    text = s;
    scale = want;
    if(texture) {
      glDeleteTextures(1, &texture);
      texture = 0;
    }
    x = floor(b.origin.x * scale) - 1, y = floor(b.origin.y * scale) - 1;
    w = int(ceil(CGRectGetMaxX(b) * scale) + 1 - x), h = int(ceil(CGRectGetMaxY(b) * scale) + 1 - y);
    if(w > 4096 || h > 4096) {
      rgba.clear();
      CFRelease(l);
      return false;
    }
    std::vector<uint8_t> a(size_t(w) * h);
    CGContextRef c = CGBitmapContextCreate(a.data(), w, h, 8, w, nullptr, (CGBitmapInfo)kCGImageAlphaOnly);
    CGContextSetShouldAntialias(c, antialias);
    CGContextTranslateCTM(c, -x, -y);
    CGContextScaleCTM(c, scale, scale);
    CGContextSetTextPosition(c, 0, 0);
    CTLineDraw(l, c);
    CGContextRelease(c);
    CFRelease(l);
    rgba.assign(a.size() * 4, 255);
    for(int j = 0; j < h; j++) { // CoreGraphics rows run top-down, GL bottom-up
      for(int i = 0; i < w; i++) {
        rgba[(size_t(j) * w + i) * 4 + 3] = a[size_t(h - 1 - j) * w + i];
      }
    }
    return true;
  }

  void quad(float z, float nz)
  {
    glPushAttrib(GL_TEXTURE_BIT | GL_ENABLE_BIT);
    if(!texture) {
      glGenTextures(1, &texture);
      glBindTexture(GL_TEXTURE_2D, texture);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR_MIPMAP_NEAREST);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
      glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
      glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, rgba.data());
      glGenerateMipmap(GL_TEXTURE_2D);
    }
    glEnable(GL_TEXTURE_2D);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexEnvf(GL_TEXTURE_ENV, GL_TEXTURE_ENV_MODE, GL_MODULATE);
    glNormal3f(0, 0, nz);
    const float x0 = x / scale, y0 = y / scale, x1 = (x + w) / scale, y1 = (y + h) / scale;
    glBegin(GL_QUADS);
    glTexCoord2f(0, 0), glVertex3f(x0, y0, z);
    glTexCoord2f(1, 0), glVertex3f(x1, y0, z);
    glTexCoord2f(1, 1), glVertex3f(x1, y1, z);
    glTexCoord2f(0, 1), glVertex3f(x0, y1, z);
    glEnd();
    glPopAttrib();
  }

  std::vector<std::vector<CGPoint>> contours(const std::wstring &s) const
  {
    __block std::vector<std::vector<CGPoint>> out;
    CTLineRef l = line(s);
    for(id r in (__bridge NSArray *)CTLineGetGlyphRuns(l)) {
      CTRunRef run = (__bridge CTRunRef)r;
      CTFontRef f = (CTFontRef)CFDictionaryGetValue(CTRunGetAttributes(run), kCTFontAttributeName);
      std::vector<CGGlyph> g(CTRunGetGlyphCount(run));
      std::vector<CGPoint> p(g.size());
      CTRunGetGlyphs(run, CFRangeMake(0, 0), g.data());
      CTRunGetPositions(run, CFRangeMake(0, 0), p.data());
      for(size_t i = 0; i < g.size(); i++) {
        CGAffineTransform t = CGAffineTransformMakeTranslation(p[i].x, p[i].y);
        CGPathRef path = CTFontCreatePathForGlyph(f, g[i], &t);
        if(!path) {
          continue; // e.g. a space
        }
        CGPathApplyWithBlock(path, ^(const CGPathElement *e) {
          if(e->type == kCGPathElementMoveToPoint) {
            out.push_back({e->points[0]});
          } else if(e->type == kCGPathElementAddLineToPoint) {
            out.back().push_back(e->points[0]);
          } else if(e->type != kCGPathElementCloseSubpath) {
            const bool cubic = e->type == kCGPathElementAddCurveToPoint;
            const CGPoint a = out.back().back(), b = e->points[0], c = e->points[1], d = cubic ? e->points[2] : c;
            for(int k = 1; k <= 8; k++) {
              const double u = k / 8., v = 1 - u;
              out.back().push_back(cubic
              ? CGPointMake(v*v*v*a.x + 3*v*v*u*b.x + 3*v*u*u*c.x + u*u*u*d.x, v*v*v*a.y + 3*v*v*u*b.y + 3*v*u*u*c.y + u*u*u*d.y)
              : CGPointMake(v*v*a.x + 2*v*u*b.x + u*u*c.x, v*v*a.y + 2*v*u*b.y + u*u*c.y));
            }
          }
        });
        CGPathRelease(path);
      }
    }
    CFRelease(l);
    return out;
  }
};

static std::wstring widen(const char *s)
{
  NSData *d = [@(s) ?: @"" dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
  return std::wstring(static_cast<const wchar_t *>(d.bytes), d.length / sizeof(wchar_t));
}

FTFont::FTFont(const char *file, Style style) : m(new Impl), m_style(style), m_depth(0), m_error(0)
{
  CGDataProviderRef p = CGDataProviderCreateWithFilename(file);
  m->face = p ? CGFontCreateWithDataProvider(p) : nullptr;
  CGDataProviderRelease(p);
  m_error = m->face ? 0 : 1;
  FaceSize(20);
}
FTFont::~FTFont()
{
  if(m->texture) {
    glDeleteTextures(1, &m->texture);
  }
  if(m->font) {
    CFRelease(m->font);
  }
  CGFontRelease(m->face);
  delete m;
}
bool FTFont::FaceSize(unsigned size)
{
  if(!m->face) {
    return false;
  }
  if(m->font) {
    CFRelease(m->font);
  }
  m->font = CTFontCreateWithGraphicsFont(m->face, size ? size : 1, nullptr, nullptr);
  m->rgba.clear();
  return m->font != nullptr;
}
float FTFont::Ascender() const { return m->font ? CTFontGetAscent(m->font) : 0; }
float FTFont::Descender() const { return m->font ? -CTFontGetDescent(m->font) : 0; }
float FTFont::LineHeight() const { return m->font ? Ascender() - Descender() + CTFontGetLeading(m->font) : 0; }

void FTFont::BBox(const char *s, float &x1, float &y1, float &z1, float &x2, float &y2, float &z2)
{
  BBox(widen(s).c_str(), x1, y1, z1, x2, y2, z2);
}
void FTFont::BBox(const wchar_t *s, float &x1, float &y1, float &z1, float &x2, float &y2, float &z2)
{
  x1 = y1 = z1 = x2 = y2 = z2 = 0;
  if(!m->font) {
    return;
  }
  CTLineRef l = m->line(s);
  CGRect b = CTLineGetBoundsWithOptions(l, kCTLineBoundsUseGlyphPathBounds);
  CFRelease(l);
  if(!CGRectIsNull(b)) {
    x1 = CGRectGetMinX(b), y1 = CGRectGetMinY(b), x2 = CGRectGetMaxX(b), y2 = CGRectGetMaxY(b);
  }
  z2 = m_style == EXTRUDED ? m_depth : 0;
}
void FTFont::Render(const char *s) { Render(widen(s).c_str()); }
void FTFont::Render(const wchar_t *s)
{
  if(!m->font) {
    return;
  }
  if(m_style == OUTLINE) {
    for(auto &c : m->contours(s)) {
      glBegin(GL_LINE_LOOP);
      for(auto &p : c) {
        glVertex3f(p.x, p.y, 0);
      }
      glEnd();
    }
    return;
  }
  if(!m->rasterize(s, m_style != ALIASED, m_style == FILLED || m_style == EXTRUDED)) {
    return;
  }
  switch(m_style) {
  case RASTER:
  case ALIASED:
    gemgl_drawAtRaster(m->rgba.data(), m->w, m->h, m->x, m->y, true);
    break;
  case EXTRUDED:
    // shortcut: the faces are textured quads, so their transparent parts still write depth;
    // tessellate the contours if extruded text has to intersect other geometry
    m->quad(0, -1);
    for(auto &c : m->contours(s)) {
      glBegin(GL_QUADS);
      for(size_t i = 0; i < c.size(); i++) {
        CGPoint a = c[i], b = c[(i + 1) % c.size()];
        float dx = b.x - a.x, dy = b.y - a.y, len = hypotf(dx, dy);
        if(len == 0) {
          continue;
        }
        glNormal3f(-dy / len, dx / len, 0); // TrueType outlines run clockwise: outside is on the left
        glVertex3f(a.x, a.y, 0), glVertex3f(b.x, b.y, 0);
        glVertex3f(b.x, b.y, m_depth), glVertex3f(a.x, a.y, m_depth);
      }
      glEnd();
    }
    m->quad(m_depth, 1);
    break;
  default:
    m->quad(0, 1);
  }
}
