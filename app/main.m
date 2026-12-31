// Minimal host: libpd for sound, Gem for pictures, demo.pd for both.
#import <UIKit/UIKit.h>
#import "GemPd.h"
#import "PdAudioController.h"
#import "PdBase.h"

@interface AppDelegate : UIResponder <UIApplicationDelegate, PdReceiverDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) PdAudioController *audio;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options
{
  self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
  self.window.rootViewController = [UIViewController new];
  self.window.backgroundColor = UIColor.blackColor;
  [self.window makeKeyAndVisible];

  self.audio = [PdAudioController new];
  if([self.audio configurePlaybackWithSampleRate:44100 numberChannels:2 inputEnabled:NO mixingEnabled:YES] == PdAudioError) {
    NSLog(@"could not start audio");
  }
  [PdBase setDelegate:self];
  [PdBase addToSearchPath:NSBundle.mainBundle.resourcePath];
  Gem_setup();
  gemmetal_setHostView(self.window.rootViewController.view);

  // "-patch name" on the command line opens another patch from the bundle or Documents
  NSString *name = [NSUserDefaults.standardUserDefaults stringForKey:@"patch"] ?: @"demo.pd";
  NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  BOOL inDocs = [NSFileManager.defaultManager fileExistsAtPath:[docs stringByAppendingPathComponent:name]];
  if(![PdBase openFile:name path:inDocs ? docs : NSBundle.mainBundle.resourcePath]) {
    NSLog(@"could not open %@", name);
  }
  self.audio.active = YES;
  return YES;
}
- (void)applicationWillResignActive:(UIApplication *)app { self.audio.active = NO; } // stops Pd's clock, and Gem with it
- (void)applicationDidBecomeActive:(UIApplication *)app { self.audio.active = YES; }
- (void)receivePrint:(NSString *)message { NSLog(@"pd: %@", message); }
@end

int main(int argc, char *argv[])
{
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class));
  }
}
