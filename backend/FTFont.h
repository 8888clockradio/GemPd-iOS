// The slice of the FTGL API that Gem's text objects use, implemented with CoreText (see FTFont.mm).
#pragma once
#include <string>
typedef enum { ft_encoding_unicode } FT_Encoding;

class FTFont
{
public:
  enum Style { RASTER, ALIASED, FILLED, OUTLINE, EXTRUDED };
  FTFont(const char *file, Style style);
  virtual ~FTFont();
  int Error() const { return m_error; }
  bool FaceSize(unsigned size);
  bool CharMap(FT_Encoding) { return true; } // CoreText is always Unicode
  void Depth(float d) { m_depth = d; }
  float Ascender() const;
  float Descender() const;
  float LineHeight() const;
  void BBox(const char *s, float &x1, float &y1, float &z1, float &x2, float &y2, float &z2);
  void BBox(const wchar_t *s, float &x1, float &y1, float &z1, float &x2, float &y2, float &z2);
  void Render(const char *s);
  void Render(const wchar_t *s);
private:
  FTFont(const FTFont &);
  FTFont &operator=(const FTFont &);
  struct Impl;
  Impl *m;
  Style m_style;
  float m_depth;
  int m_error;
};
#define GEM_FTFONT(NAME, STYLE) \
  class NAME : public FTFont { public: explicit NAME(const char *file) : FTFont(file, STYLE) {} };
GEM_FTFONT(FTGLBitmapFont, ALIASED)
GEM_FTFONT(FTGLPixmapFont, RASTER)
GEM_FTFONT(FTGLTextureFont, FILLED)
GEM_FTFONT(FTGLPolygonFont, FILLED)
GEM_FTFONT(FTGLOutlineFont, OUTLINE)
GEM_FTFONT(FTGLExtrdFont, EXTRUDED)
#undef GEM_FTFONT
