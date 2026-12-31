# Gem + libpd on iOS

Pure Data's Gem, drawing through GLKit, inside libpd. iOS 15+, arm64, device and simulator.

    ./build.sh                  # both SDKs, unsigned
    open build/GemPd.xcodeproj  # to run on a phone: pick your team for the GemPd target, press Run

| | |
|---|---|
| `gem/` | upstream Gem 0.94 (commit 5a0003666); only `vertex_tabread.cpp` is edited (`error` -> `pd_error`) |
| `backend/` | the iOS part: desktop OpenGL on top of `GLKBaseEffect`/ES 3, fonts through CoreText, `[gemglkwindow]` on a `GLKView` |
| `app/` | the demo host. `-patch name.pd` opens another patch from the bundle or Documents; `test.pd` is the self-check |
| `../libpd` | libpd, used where it is (`-DLIBPD=/path` for another checkout) |

## In another app

Link `pd` and `gem`, the latter with `-force_load` (Gem's objects register themselves), and bundle `gem/abstractions`,
the two files in `build/generated/pd` and `vera.ttf`. Then, once libpd is initialised:

    [PdBase addToSearchPath:NSBundle.mainBundle.resourcePath];
    Gem_setup();
    gemglk_setHostView(view);   // [gemwin] fills this view

Turning audio off also stops Gem: libpd's clock is the audio callback.

## Limits

- No alpha test, clip planes or texture-coordinate generation. At most 3 lights and 2 texture units; texture
  environments other than replace/decal act as modulate. Unsupported calls are reported once in the Pd console.
- One window; its size is the host view's, not `dimen`'s. No keyboard events. Touches arrive as `[gemmouse]`.
- Pd messages run without a GL context, so `[pix_snap]`'s `snap` must be sent from the gem chain (see `test.pd`).
- Not built: `pix_share_*`, `pix_vpaint`.
- The simulator's software renderer drops some shapes that reach far past both sides of the screen. That is not Gem:
  a plain ES triangle pair does it too.
- Gem is GPL-2+, so an app that ships it has to be too. Apple has deprecated GLKit and OpenGL ES, but both still work.
