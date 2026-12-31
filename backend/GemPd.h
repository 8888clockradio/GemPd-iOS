// What an app needs to run Gem patches with libpd.
#pragma once
#import <UIKit/UIKit.h>
#ifdef __cplusplus
extern "C" {
#endif
/// Register all Gem objects. Call once, after libpd is initialized (e.g. after configuring PdAudioController)
/// and after adding Gem's abstractions folder to the search path.
void Gem_setup(void);
/// The view that [gemwin] fills when a patch sends it "create". Main thread; the view is not retained.
void gemmetal_setHostView(UIView *view);
#ifdef __cplusplus
}
#endif
