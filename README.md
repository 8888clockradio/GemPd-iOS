# Gem + libpd on iOS

Pure Data's Gem, drawing through Metal, inside libpd. iOS 15+, arm64, device and simulator.

    open GemPd.xcodeproj   # press Run; for a phone, first pick your team for the GemPd target

The project builds everything: Pd (from `libpd/`), Gem, the backend, and the app with its
patches, shaders and font. `./build.sh` does the same with CMake, unsigned, for both SDKs. The two list their files
separately: add a new source file to the project, too (CMake finds those in the usual folders by itself).

| | |
|---|---|
| `gem/` | upstream Gem 0.94 (commit 5a0003666); only `vertex_tabread.cpp` is edited (`error` -> `pd_error`) |
| `backend/` | the iOS part: the OpenGL that Gem calls, written on Metal (`GemGL.mm` fixed function, `MetalGL.mm` textures/buffers/draws, `GLSL.mm` shaders), fonts through CoreText, `[gemmetalwindow]` on an `MTKView` |
| `app/` | the demo host. `-patch name.pd` opens another patch from the bundle or Documents; `test.pd` is the self-check |
| `libpd/` | a copy of the parts of `../libpd` that the build needs, local edits included; two changes: absolute `#include` paths were shortened, and `libpd_init_audio` opens the outputs itself (Pd 0.55 stayed silent otherwise) |

## In another app

Link `pd` and `gem`, the latter with `-force_load` (Gem's objects register themselves), and bundle `gem/abstractions`,
`vera.ttf`, and the two patches that the "Generate patches" build phase makes (also in the built app). Then, once libpd is initialised:

    [PdBase addToSearchPath:NSBundle.mainBundle.resourcePath];
    Gem_setup();
    gemmetal_setHostView(view);   // [gemwin] fills this view

Turning audio off also stops Gem: libpd's clock is the audio callback.

## Limits

- No clip planes or texture-coordinate generation, and 2 texture units (8 in shaders). Texture environments other than
  replace/decal/add act as modulate. Unsupported calls are reported once in the Pd console.
- GLSL shaders are translated to Metal when they load: vertex and fragment shaders up to about version 1.50, one of each
  per program. No geometry shaders, cube maps, 1D/3D or shadow samplers. `texture2DRect` takes pixel coordinates, but
  `[pix_texture]` always makes ordinary textures with coordinates from 0 to 1.
- Vertices are copied to the GPU at every draw, also from `[gemvertexbuffer]`; very large models will be slow.
- One window; its size is the host view's, not `dimen`'s. No keyboard events. Touches arrive as `[gemmouse]`.
- Not built: `pix_share_*`, `pix_vpaint`.
- Gem is GPL-2+, so an app that ships it has to be too.
