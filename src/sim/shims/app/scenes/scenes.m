// scenes — app.dylib's in-process "FrontBoard host" for iOS-Simulator UIKit apps run as plain host processes.
//
// No Mach services are needed.
//
// How it works (see SCENES.md):
//  * UIKit's _UIApplicationMainPreparations calls FBSWorkspaceInitialize(options{delegate=UIApp}) (cross-image ->
//    interposable). We call the original, then register an extra "scenes source" with the FBSWorkspace: a
//    FBSWorkspaceScenesClient whose BSServiceConnection is a local fake (SRFakeConnection). Its remoteTarget is
//    SRFakeHost, an in-process implementation of <FBSWorkspaceServiceClientInterface> (what SpringBoard/FrontBoard
//    would implement).
//  * We then invoke, on the workspace queue, the same <FBSWorkspaceServiceServerInterface> method SpringBoard would
//    send over XPC: -[FBSWorkspaceScenesClient createSceneWithIdentity:parameters:transitionContext:completion:].
//    FrontBoardServices builds the FBSScene, calls UIApplicationSceneClientAgent -> -[UIApplication
//    workspace:didCreateScene:...] -> UIWindowScene + scene delegate -scene:willConnectToSession:options:.
//  * Later settings changes (resize, foreground/background, orientation) go through
//    -[FBSWorkspaceScenesClient sceneID:updateWithSettingsDiff:transitionContext:completion:] (SRScenesUpdate()).
//
// Also (each independent, see SCENES.md):
//  * BKSDisplayServicesStart stub + GSSetMainScreenInfo (no backboardd), and the backlight's notify state set to on.
//  * BackBoard HID BSService endpoint ("com.apple.backboard.hid-services.xpc") -> in-process anonymous XPC sink.
//  * No com.apple.runningboard: RBS assertion acquisition fails at once instead of a sleep-and-retry (~100 ms of launch).
//  * No LaunchServices: -[UTType conformsToType:nil] (unresolvable type) is NO instead of an assertion (drag & drop).
// Exported API (scenes.h): SRScenesUpdate, SRScenesSetLayersCallback, SRScenesGetMainContextID.
// Env: SCENES_W/SCENES_H/SCENES_SCALE (default: the display, SIMULATOR_MAINSCREEN_*), SCENES_VERBOSE, SCENES_NO_SINK.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <mach/mach.h>
#include <dlfcn.h>
#include <notify.h>
#import "app.h"
#include "scenes.h"
#include "protocol.h"

#define LOG(fmt, ...) fprintf(stderr, "[scenes] " fmt "\n", ##__VA_ARGS__)

// ---------------------------------------------------------------- private API declarations
@interface NSObject (SRPrivate)
// FBSWorkspace / BSServiceQueue
- (void)performAsync:(dispatch_block_t)b;
- (void)performAsyncAndWait:(dispatch_block_t)b;
// FBSWorkspaceScenesClient
- (void)_registerSource:(id)source;
- (id)delegate;
+ (id)nullEndpointForService:(NSString *)service instance:(NSString *)instance;
+ (NSString *)identifier;
- (void)handshakeWithRemnants:(id)r;
- (void)createSceneWithIdentity:(id)identity parameters:(id)params transitionContext:(id)tc completion:(void (^)(id))c;
- (void)sceneID:(id)sceneIdentity updateWithSettingsDiff:(id)diff transitionContext:(id)tc completion:(void (^)(id))c;
// FBSSceneIdentity / parameters / settings
+ (id)identityForIdentifier:(NSString *)i workspaceIdentifier:(NSString *)w;
+ (id)parametersForSpecification:(id)spec;
+ (id)specification;
- (void)updateSettingsWithBlock:(void (^)(id))b;
- (void)setDisplay:(id)displayConfiguration;
- (id)settings;
- (id)mutableCopy;
+ (id)diffFromSettings:(id)a toSettings:(id)b;
- (id)displayConfiguration;
- (id)sceneWithIdentity:(id)identity;
- (id)clientSettings;
- (id)layers;
- (uint32_t)contextID;
- (BOOL)statusBarHidden;
- (long long)statusBarStyle;
@end
// UIMutableApplicationSceneSettings / FBSMutableSceneSettings setters
@protocol SRMutableSceneSettings
- (void)setFrame:(CGRect)f;
- (void)setLevel:(double)l;
- (void)setInterfaceOrientation:(long long)o;
- (void)setForeground:(BOOL)f;
- (void)setDeactivationReasons:(unsigned long long)r;
- (void)setDeviceOrientation:(long long)o;
- (void)setUserInterfaceStyle:(long long)s;
- (void)setCanShowAlerts:(BOOL)b;
- (void)setStatusBarHeight:(double)h;
- (void)setDefaultStatusBarHeight:(double)h forOrientation:(long long)o;
- (void)setSafeAreaInsetsPortrait:(UIEdgeInsets)i;
- (void)setSafeAreaInsetsPortraitUpsideDown:(UIEdgeInsets)i;
- (void)setSafeAreaInsetsLandscapeLeft:(UIEdgeInsets)i;
- (void)setSafeAreaInsetsLandscapeRight:(UIEdgeInsets)i;
- (void)setPersistenceIdentifier:(NSString *)p;
- (void)setSystemProvidesVerticalBars:(BOOL)b;
- (void)setBarPositionResolver:(id)r;
- (void)setBarSizeClassResolver:(id)r;
@end
@interface NSObject (SRVerticalBarResolvers)
- (instancetype)initWithPreferredBarPositionForPortrait:(long long)p landscape:(long long)l;
- (instancetype)initWithRotatingPreferredVerticalBarPositionForPortraitAndLandscapeLeft:(long long)p;
- (instancetype)initWithConstantBarSizeClass:(long long)sc;
- (instancetype)initWithBarSizeClassForPortraitTop:(long long)pt portraitLeft:(long long)pl portraitBottom:(long long)pb portraitRight:(long long)pr
                                      landscapeTop:(long long)lt landscapeLeft:(long long)ll landscapeBottom:(long long)lb landscapeRight:(long long)lr;
@end
// UISApplicationSupportDisplayEdgeInfo (what SpringBoard tells apps about the display's edges) and its insets
@interface NSObject (SRDisplayEdgeInfo)
+ (id)defaultDisplayEdgeInfo;
- (id)safeAreaInsetsPortrait;
- (id)homeAffordanceOverlayAllowance;
- (double)topInset;
- (double)leftInset;
- (double)bottomInset;
- (double)rightInset;
+ (BOOL)_hasHomeButton;
@end

static void SRSetIvar(id obj, const char *name, id value);
static BOOL SRSetIvarIfPresent(id obj, const char *name, id value);
static void SRWorkspaceAsync(dispatch_block_t block);
static UIEdgeInsets gInsetsPortrait, gInsetsUpsideDown, gInsetsLandscape;
static void SRLoadSafeArea(void);
static void SRReportStatusBar(void);

// ---------------------------------------------------------------- config
static CGFloat gW = 402, gH = 874, gScale = 3;
static CGFloat gCoverW = 402, gCoverH = 874, gCoverScale = 3;
static CGFloat gInnerW, gInnerH, gInnerScale = 3;
static BOOL gHasInner;
static UIInterfaceOrientation gInnerDefaultOrient = UIInterfaceOrientationPortrait;
static UIInterfaceOrientation gInitOrient = UIInterfaceOrientationPortrait;
static long gCurrentOrient = UIInterfaceOrientationPortrait;
static int gPosture;   // 0 = folded (cover), 1 = unfolded (inner)
static SRScenesDisplayCallback gDisplayCB;
static void *gDisplayCtx;
static NSString *gSceneID;
static id gWorkspace, gScenesClient, gHost, gConn, gIdentity;
static id gCurrentSettings; // last settings we sent (immutable FBSSceneSettings subclass)

// ---------------------------------------------------------------- fake host (<FBSWorkspaceServiceClientInterface>)
static void SRCallBlockWithNils(id blk) {
  if (!blk) {
    return;
  }
  ((void (^)(id, id))blk)(nil, nil); // completion blocks here take (error) or (response, error); extra nil is harmless
}

// Integrator API: get told which CAContext IDs the scene wants displayed (FBSSceneClientSettings.layers), i.e. what a
// host would wrap in CALayerHost(contextId). Called on the FBS workspace queue whenever the client settings change.
static SRScenesLayersCallback gLayersCB;
static void *gLayersCtx;
__attribute__((visibility("default"))) void SRScenesSetLayersCallback(SRScenesLayersCallback cb, void *ctx) {
  gLayersCB = cb;
  gLayersCtx = ctx;
}
static uint32_t gMainContextID;
__attribute__((visibility("default"))) uint32_t SRScenesGetMainContextID(void) {
  return gMainContextID;
}
__attribute__((visibility("default"))) long SRScenesGetOrientation(void) {
  return gCurrentOrient;
}
__attribute__((visibility("default"))) int SRScenesGetPosture(void) {
  return gPosture;
}
__attribute__((visibility("default"))) void SRScenesSetDisplayCallback(SRScenesDisplayCallback cb, void *ctx) {
  gDisplayCB = cb;
  gDisplayCtx = ctx;
}
static void SRNotifyDisplay(int posture, long orient) {
  gPosture = posture;
  gCurrentOrient = orient;
  SRReportStatusBar();
  if (gDisplayCB) {
    gDisplayCB(posture, orient, gDisplayCtx);
  }
}

static void SRReportLayers(void) {
  id scene = [gScenesClient sceneWithIdentity:gIdentity];
  id cs = [scene clientSettings];
  id layers = [cs respondsToSelector:@selector(layers)] ? ((id (*)(id, SEL))objc_msgSend)(cs, @selector(layers)) : nil; // NSOrderedSet<FBSSceneLayer *>
  uint32_t ids[16];
  double lv[16];
  size_t n = 0;
  for (id l in layers) {
    if (n == 16) {
      break;
    }
    if ([l respondsToSelector:@selector(contextID)]) {
      ids[n] = [l contextID];
      lv[n] = ((double (*)(id, SEL))objc_msgSend)(l, @selector(level));
      n++;
    }
  }
  uint32_t main = n ? ids[0] : 0;
  if (main != gMainContextID) {
    LOG("scene layers: %zu, main CAContext id 0x%x", n, main);
  }
  gMainContextID = main;
  if (gLayersCB) {
    gLayersCB(ids, lv, n, gLayersCtx);
  }
}

static void SRReportStatusBar(void) {
  mach_port_t host = SRSessionPort();
  if (!host || !gScenesClient || !gIdentity) {
    return;
  }
  id scene = [gScenesClient sceneWithIdentity:gIdentity];
  id cs = [scene clientSettings];
  BOOL hidden = [cs respondsToSelector:@selector(statusBarHidden)] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(cs, @selector(statusBarHidden));
  long long style = [cs respondsToSelector:@selector(statusBarStyle)]
                        ? ((long long (*)(id, SEL))objc_msgSend)(cs, @selector(statusBarStyle))
                        : 0;
  SRLoadSafeArea();
  float height = (float)(gPosture ? 24 : gInsetsPortrait.top);
  static BOOL sent = NO;
  static BOOL lastHidden = NO;
  static long long lastStyle = 0;
  static float lastHeight = 0;
  if (sent && hidden == lastHidden && style == lastStyle && fabsf(height - lastHeight) < 0.01f) {
    return;
  }
  sent = YES;
  lastHidden = hidden;
  lastStyle = style;
  lastHeight = height;
  sr_status_bar_msg_t m = { .hidden = hidden ? 1u : 0u, .style = (int32_t)style, .height = height };
  m.h.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
  m.h.msgh_size = sizeof m;
  m.h.msgh_remote_port = host;
  m.h.msgh_id = SR_MSG_STATUS_BAR;
  mach_msg(&m.h, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 100, MACH_PORT_NULL);
}

@interface SRFakeHost : NSObject
@end
@implementation SRFakeHost
- (void)handshakeWithRemnants:(id)remnants {
  LOG("host <- handshakeWithRemnants: %s", [[remnants description] UTF8String]);
}
- (void)sceneID:(id)sid didUpdateClientSettingsWithDiff:(id)diff transitionContext:(id)tc completion:(void (^)(id))c {
  if (getenv("SCENES_VERBOSE")) {
    LOG("host <- sceneID:%s didUpdateClientSettingsWithDiff: %s", [[sid description] UTF8String], [[diff description] UTF8String]);
  }
  SRReportLayers();
  SRReportStatusBar();
  if (c) {
    c(nil);
  }
}
- (void)sceneID:(id)sid didReceiveActions:(NSSet *)actions forExtension:(id)ext {
  LOG("host <- sceneID:%s didReceiveActions: %s", [[sid description] UTF8String], [[actions description] UTF8String]);
}
- (void)sceneID:(id)sid invalidateWithContext:(id)ctx clientError:(id)err {
  LOG("host <- sceneID:%s invalidateWithContext: err=%s", [[sid description] UTF8String], [[err description] UTF8String]);
}
- (void)sceneID:(id)sid sendMessage:(id)msg withResponse:(id)resp {
  LOG("host <- sceneID:%s sendMessage: %s", [[sid description] UTF8String], [[msg description] UTF8String]);
  SRCallBlockWithNils(resp);
}
- (void)sceneID:(id)sid handleInvocation:(id)inv completion:(id)c {
  LOG("host <- sceneID:%s handleInvocation:", [[sid description] UTF8String]);
  SRCallBlockWithNils(c);
}
- (void)workspaceID:(id)wid sendActions:(id)actions completion:(id)c {
  LOG("host <- workspaceID:sendActions: %s", [[actions description] UTF8String]);
  SRCallBlockWithNils(c);
}
- (void)requestSceneWithOptions:(id)opts completion:(id)c {
  LOG("host <- requestSceneWithOptions: %s (unsupported)", [[opts description] UTF8String]);
  SRCallBlockWithNils(c);
}
- (void)createSceneWithOptions:(id)opts completion:(id)c {
  LOG("host <- createSceneWithOptions: %s (unsupported)", [[opts description] UTF8String]);
  SRCallBlockWithNils(c);
}
// catch-all so an unexpected message can't crash the app
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
  NSMethodSignature *m = [super methodSignatureForSelector:s];
  return m ?: [NSMethodSignature signatureWithObjCTypes:"v@:@@@@"];
}
- (void)forwardInvocation:(NSInvocation *)inv {
  LOG("host <- UNHANDLED %s", sel_getName(inv.selector));
}
@end

// ---------------------------------------------------------------- fake BSServiceConnection (also acts as its own config)
@interface SRFakeConnection : NSObject
@property (strong) id localTarget, queue, interface, serviceQuality, activationHandler, interruptionHandler, invalidationHandler, batchingHandler;
@end
@implementation SRFakeConnection
- (void)configure:(void (^)(id))block {
  if (block) {
    block(self);
  }
}
- (void)activate {
  LOG("conn activate");
}
- (void)invalidate {
  LOG("conn invalidate");
}
- (id)remoteTarget {
  return gHost;
}
- (id)immediateMessagingRemoteTargetWithLaunchingAssertionAttributes:(id)a {
  return gHost;
}
- (id)activeMessageBatch {
  return nil;
}
- (id)remoteToken {
  return nil;
}
- (id)remoteProcess {
  Class PH = NSClassFromString(@"BSProcessHandle");
  return [PH respondsToSelector:@selector(processHandle)] ? ((id (*)(id, SEL))objc_msgSend)(PH, @selector(processHandle)) : nil;
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s {
  NSMethodSignature *m = [super methodSignatureForSelector:s];
  return m ?: [NSMethodSignature signatureWithObjCTypes:"@@:@@@@"];
}
- (void)forwardInvocation:(NSInvocation *)inv {
  LOG("conn <- UNHANDLED %s", sel_getName(inv.selector));
  id nilv = nil;
  if (inv.methodSignature.methodReturnLength == sizeof(id)) {
    [inv setReturnValue:&nilv];
  }
}
@end

// ---------------------------------------------------------------- scene settings
// The safe area in each orientation, as SpringBoard would give it: UIKit's default display edge info for this device
// (from MobileGestalt, i.e. the device type's capabilities.plist: status bar under the sensor housing, home indicator).
// Without it (a home-button iPhone or an iPad, or a device this UIKit has no data for), from the kind of device.
static void SRLoadSafeArea(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class E = NSClassFromString(@"UISApplicationSupportDisplayEdgeInfo");
    id info = [E respondsToSelector:@selector(defaultDisplayEdgeInfo)] ? [E defaultDisplayEdgeInfo] : nil;
    id p = [info respondsToSelector:@selector(safeAreaInsetsPortrait)] ? [info safeAreaInsetsPortrait] : nil;
    id home = [info respondsToSelector:@selector(homeAffordanceOverlayAllowance)] ? [info homeAffordanceOverlayAllowance] : nil;
    BOOL homeButton = [UIDevice respondsToSelector:@selector(_hasHomeButton)] && [UIDevice _hasHomeButton];
    BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    if ([p respondsToSelector:@selector(topInset)]) {
      gInsetsPortrait = UIEdgeInsetsMake([p topInset], [p leftInset], [p bottomInset], [p rightInset]);
      CGFloat bottom = [home isKindOfClass:NSNumber.class] ? [home doubleValue] : 21;
      gInsetsLandscape = UIEdgeInsetsMake(0, gInsetsPortrait.top, bottom, gInsetsPortrait.top);
    } else if (pad) {
      gInsetsPortrait = gInsetsLandscape = UIEdgeInsetsMake(24, 0, homeButton ? 0 : 20, 0);
    } else if (homeButton) {
      gInsetsPortrait = UIEdgeInsetsMake(20, 0, 0, 0);   // in landscape an iPhone hides the status bar: none
    } else {
      gInsetsPortrait = UIEdgeInsetsMake(62, 0, 34, 0);
      gInsetsLandscape = UIEdgeInsetsMake(0, 62, 21, 62);
    }
    gInsetsUpsideDown = pad ? gInsetsPortrait : UIEdgeInsetsMake(gInsetsPortrait.bottom, 0, gInsetsPortrait.top, 0);
    if (getenv("SCENES_VERBOSE")) {
      LOG("safe area: portrait %s, landscape %s (%s)", NSStringFromUIEdgeInsets(gInsetsPortrait).UTF8String,
          NSStringFromUIEdgeInsets(gInsetsLandscape).UTF8String, p ? "display edge info" : pad ? "iPad" : homeButton ? "home button" : "default");
    }
  });
}

// watchOS: Carousel's own metrics for the display (safe area, system minimum margin, artwork subtype), which it sets on
// every app scene; nil off watchOS
typedef void (*SRConfigureWatchSceneSettings)(id settings);
static SRConfigureWatchSceneSettings SRWatchSceneMetrics(void) {
  static SRConfigureWatchSceneSettings f;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    if (SRIsWatch()) {
      f = (SRConfigureWatchSceneSettings)dlsym(RTLD_DEFAULT, "CSLUIKitSceneMetricsConfigureSceneSettingsForCurrentDisplay");
    }
    if (SRIsWatch() && !f) {
      LOG("no CSLUIKitSceneMetricsConfigureSceneSettingsForCurrentDisplay: the iPhone's safe area");
    }
  });
  return f;
}

static void SRApplySettings(id<SRMutableSceneSettings> s, CGFloat w, CGFloat h, BOOL foreground, UIInterfaceOrientation orient) {
  [s setFrame:CGRectMake(0, 0, w, h)];
  [s setLevel:1];
  [s setInterfaceOrientation:orient];
  [s setForeground:foreground];
  if ([(id)s respondsToSelector:@selector(setDeactivationReasons:)] && SRWatchSceneMetrics()) {
    [s setDeactivationReasons:0];
    [s setCanShowAlerts:YES];
    SRWatchSceneMetrics()(s);
    [s setPersistenceIdentifier:gSceneID];
  } else if ([(id)s respondsToSelector:@selector(setDeactivationReasons:)]) {
    [s setDeactivationReasons:0];
    [s setDeviceOrientation:orient];
    [s setUserInterfaceStyle:UIUserInterfaceStyleLight];
    [s setCanShowAlerts:YES];
    SRLoadSafeArea();
    UIEdgeInsets pInsets = gPosture ? UIEdgeInsetsMake(24, 0, 20, 0) : gInsetsPortrait;
    UIEdgeInsets uInsets = gPosture ? UIEdgeInsetsMake(24, 0, 20, 0) : gInsetsUpsideDown;
    UIEdgeInsets lInsets = gPosture ? UIEdgeInsetsMake(24, 0, 20, 0) : gInsetsLandscape;
    [s setStatusBarHeight:pInsets.top];
    [s setDefaultStatusBarHeight:pInsets.top forOrientation:UIInterfaceOrientationPortrait];
    [s setSafeAreaInsetsPortrait:pInsets];
    [s setSafeAreaInsetsPortraitUpsideDown:uInsets];
    [s setSafeAreaInsetsLandscapeLeft:lInsets];
    [s setSafeAreaInsetsLandscapeRight:lInsets];
    [s setPersistenceIdentifier:gSceneID];
    // iPhone Duo (foldable) vertical side tab bar: SpringBoard's SBSceneBarPositionResolverUtility sets
    // systemProvidesVerticalBars + barPositionResolver + barSizeClassResolver on FBSSceneSettings (iOS 27+).
    if (gHasInner && [(id)s respondsToSelector:@selector(setSystemProvidesVerticalBars:)]) {
      [s setSystemProvidesVerticalBars:YES];
      Class PosC = NSClassFromString(@"_UISceneBarPositionResolver");
      if (PosC && [(id)s respondsToSelector:@selector(setBarPositionResolver:)]) {
        id pr = nil;
        if (gPosture) {
          if ([PosC instancesRespondToSelector:@selector(initWithPreferredBarPositionForPortrait:landscape:)]) {
            pr = [[PosC alloc] initWithPreferredBarPositionForPortrait:1 landscape:3];
          }
        } else {
          if ([PosC instancesRespondToSelector:@selector(initWithRotatingPreferredVerticalBarPositionForPortraitAndLandscapeLeft:)]) {
            pr = [[PosC alloc] initWithRotatingPreferredVerticalBarPositionForPortraitAndLandscapeLeft:3];
          }
        }
        if (pr) {
          [s setBarPositionResolver:pr];
        }
      }
      Class ScC = NSClassFromString(@"_UISceneBarSizeClassResolver");
      if (ScC && [(id)s respondsToSelector:@selector(setBarSizeClassResolver:)]) {
        id sr = nil;
        if (gPosture) {
          if ([ScC instancesRespondToSelector:@selector(initWithConstantBarSizeClass:)]) {
            sr = [[ScC alloc] initWithConstantBarSizeClass:2];
          }
        } else {
          if ([ScC instancesRespondToSelector:@selector(initWithBarSizeClassForPortraitTop:portraitLeft:portraitBottom:portraitRight:landscapeTop:landscapeLeft:landscapeBottom:landscapeRight:)]) {
            sr = [[ScC alloc] initWithBarSizeClassForPortraitTop:2 portraitLeft:2 portraitBottom:2 portraitRight:2
                                                    landscapeTop:1 landscapeLeft:1 landscapeBottom:1 landscapeRight:1];
          }
        }
        if (sr) {
          [s setBarSizeClassResolver:sr];
        }
      }
    }
  }
}

// The scene's specification and transition contexts: UIKit's, as SpringBoard uses them; on watchOS, Carousel's
// (CarouselUIServices' spec, whose settings are PepperUICore's PUICApplicationSceneSettings, which watch apps' UIKit
// expects: UIKit's settings lack -keepsContextsInBackground).
static Class SRSceneSpecificationClass(void) {
  Class c = SRIsWatch() ? NSClassFromString(@"CUISWKApplicationSceneSpecification") : nil;
  return c ?: NSClassFromString(@"UIApplicationSceneSpecification");
}
static id SRNewTransitionContext(void) {
  Class c = SRIsWatch() ? NSClassFromString(@"PUICApplicationSceneTransitionContext") : nil;
  return [c ?: NSClassFromString(@"UIApplicationSceneTransitionContext") new];
}

static void SRCreateScene(void) {
  Class ParamsC = NSClassFromString(@"FBSMutableSceneParameters");
  Class IdentityC = NSClassFromString(@"FBSSceneIdentity");
  id spec = [SRSceneSpecificationClass() specification];
  id params = [ParamsC parametersForSpecification:spec];
  // UIScreen.mainScreen is backed by the render server's FBSDisplayConfiguration; the scene must use the same display
  // identity.
  id dc = [[UIScreen mainScreen] displayConfiguration];
  if (dc) {
    [params setDisplay:dc];
  }
  [params updateSettingsWithBlock:^(id s) {
    SRApplySettings(s, gW, gH, YES, gInitOrient);
  }];
  SRNotifyDisplay(gPosture, gInitOrient);
  gCurrentSettings = [[params settings] copy];
  id identity = gIdentity = [IdentityC identityForIdentifier:gSceneID workspaceIdentifier:@"com.apple.frontboard.systemappservices"];
  id tc = SRNewTransitionContext();
  LOG("createScene %s %gx%g@%g display=%s", gSceneID.UTF8String, gW, gH, gScale, dc ? "main" : "nil");
  [gScenesClient createSceneWithIdentity:identity parameters:params transitionContext:tc completion:^(id err) {
    LOG("createScene completion err=%s", [[err description] UTF8String]);
    id scene = [gScenesClient sceneWithIdentity:identity];
    // Install the specification's default FBSSceneExtensions (e.g. _UISceneGeometryExtension ->
    // _UISceneBarPositionClientComponent, which drives iPhone Duo's vertical side tab bar traits).
    if (scene && [spec respondsToSelector:@selector(defaultExtensions)] && [scene respondsToSelector:@selector(addLocalExtensions:)]) {
      NSArray *exts = ((id (*)(id, SEL))objc_msgSend)(spec, @selector(defaultExtensions));
      if (exts.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
          ((void (*)(id, SEL, id))objc_msgSend)(scene, @selector(addLocalExtensions:), exts);
        });
      }
    }
  }];
}

// Public helper for the integrator: change the scene's size / foreground / orientation (call on any thread).
__attribute__((visibility("default")))
void SRScenesUpdate(CGFloat w, CGFloat h, BOOL foreground, long orient) {
  SRWorkspaceAsync(^{
    if (!gCurrentSettings) {
      return;
    }
    gW = w;
    gH = h;
    id m = [gCurrentSettings mutableCopy];
    SRApplySettings(m, w, h, foreground, orient);
    id newSettings = [m copy];
    id diff = [NSClassFromString(@"FBSSceneSettingsDiff") diffFromSettings:gCurrentSettings toSettings:newSettings];
    gCurrentSettings = newSettings;
    SRNotifyDisplay(gPosture, orient);
    LOG("updateScene %gx%g fg=%d orient=%ld posture=%d", w, h, foreground, (long)orient, gPosture);
    [gScenesClient sceneID:gIdentity updateWithSettingsDiff:diff
         transitionContext:SRNewTransitionContext()
                completion:^(id err) {
      if (err) {
        LOG("updateScene err=%s", [[err description] UTF8String]);
      }
    }];
  });
}

__attribute__((visibility("default")))
void SRScenesSetOrientation(long orient) {
  if (orient < UIInterfaceOrientationPortrait || orient > UIInterfaceOrientationLandscapeLeft) {
    return;
  }
  SRScenesUpdate(gW, gH, YES, orient);
}

__attribute__((visibility("default")))
void SRScenesSetPosture(int posture, long orient) {
  if (!gHasInner) {
    return;
  }
  int p = posture ? 1 : 0;
  long targetOrient = (orient >= UIInterfaceOrientationPortrait && orient <= UIInterfaceOrientationLandscapeLeft)
                    ? orient : (p ? gInnerDefaultOrient : UIInterfaceOrientationPortrait);
  CGFloat w = p ? gInnerW : gCoverW;
  CGFloat h = p ? gInnerH : gCoverH;
  SRWorkspaceAsync(^{
    gPosture = p;
    gW = w;
    gH = h;
    gScale = p ? gInnerScale : gCoverScale;
    if (!gCurrentSettings) {
      SRNotifyDisplay(p, targetOrient);
      return;
    }
    id m = [gCurrentSettings mutableCopy];
    SRApplySettings(m, w, h, YES, targetOrient);
    id newSettings = [m copy];
    id diff = [NSClassFromString(@"FBSSceneSettingsDiff") diffFromSettings:gCurrentSettings toSettings:newSettings];
    gCurrentSettings = newSettings;
    SRNotifyDisplay(p, targetOrient);
    LOG("setPosture %d (%gx%g orient=%ld)", p, w, h, targetOrient);
    [gScenesClient sceneID:gIdentity updateWithSettingsDiff:diff
         transitionContext:SRNewTransitionContext()
                completion:^(id err) {
      if (err) {
        LOG("setPosture err=%s", [[err description] UTF8String]);
      }
    }];
  });
}

static void SRSetIvar(id obj, const char *name, id value) {
  if (!SRSetIvarIfPresent(obj, name, value)) {
    LOG("missing ivar %s on %s", name, object_getClassName(obj));
    abort();
  }
}
static BOOL SRSetIvarIfPresent(id obj, const char *name, id value) {
  Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
  if (iv) {
    object_setIvarWithStrongDefault(obj, iv, value);
  }
  return iv != NULL;
}

// Runs `block` on the FBSWorkspace queue, where FrontBoardServices expects its scene calls: a BSServiceDispatchQueue
// since iOS 26, a plain dispatch queue before (iOS 18).
static void SRWorkspaceAsync(dispatch_block_t block) {
  id q = [gWorkspace valueForKey:@"_queue"];
  if ([q respondsToSelector:@selector(performAsync:)]) {
    [q performAsync:block];
  } else {
    dispatch_async(q, block);
  }
}

// ---------------------------------------------------------------- FBSWorkspaceInitialize hook
extern id FBSWorkspaceInitialize(id options);
static id my_FBSWorkspaceInitialize(id options) {
  id ws = FBSWorkspaceInitialize(options);
  if (!SRModuleOn(SRModuleScenes)) {
    return ws;
  }
  gWorkspace = ws;
  id q = [ws valueForKey:@"_queue"];          // "com.apple.frontboardservices.workspace" (SRWorkspaceAsync)
  id cq = [ws valueForKey:@"_callOutQueue"];  // UIKit's main-thread callout queue
  gHost = [SRFakeHost new];
  gConn = [SRFakeConnection new];
  // FBSWorkspaceScenesClient's initializers, queue_activate and _queue_sendHandshake are objc_direct (not callable
  // via objc_msgSend), so build the object by hand: alloc + ivars exactly as
  // -_initWithIdentifier:connection:queue:calloutQueue:workspace: and a completed handshake would leave them.
  Class IdC = NSClassFromString(@"FBSWorkspaceScenesClientIdentifier");
  id ident = [IdC new];
  // FBSSceneIdentityToken needs a non-nil host endpoint; a BoardServices "null endpoint" for the workspace service
  // is a valid object that never connects (nothing ever connects it here anyway).
  id ep = [NSClassFromString(@"BSServiceConnectionEndpoint")
      nullEndpointForService:[NSClassFromString(@"FBSWorkspaceServiceSpecification") identifier] instance:nil];
  SRSetIvar(ident, "_hostEndpoint", ep);
  SRSetIvar(ident, "_description", @"simrun-local-host");
  id c = class_createInstance(NSClassFromString(@"FBSWorkspaceScenesClient"), 0);
  SRSetIvar(c, "_workspace", ws);
  SRSetIvar(c, "_workspaceDelegate", [ws delegate]);
  SRSetIvar(c, "_queue", q);
  SRSetIvar(c, "_callOutQueue", cq);
  SRSetIvar(c, "_connection", gConn);
  SRSetIvar(c, "_identifier", ident);
  SRSetIvar(c, "_scenesByIdentity", [NSMutableDictionary dictionary]);
  SRSetIvar(c, "_clientSettingsByIdentity", [NSMutableDictionary dictionary]);
  SRSetIvar(c, "_reconnectingScenes", [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory]);
  SRSetIvar(c, "_pendedSendBlocks", nil); // nil == handshake done (sends go straight to the remote target)
  SRSetIvarIfPresent(c, "_hostEvent_pendingEvents", [NSMutableArray array]);   // iOS 26+
  SRSetIvar(c, "_reportingLock_scenesByIdentity", [NSMutableDictionary dictionary]);
  SRSetIvar(c, "_handshakeLock_remoteTarget", gHost);
  *(BOOL *)((char *)(__bridge void *)c + ivar_getOffset(class_getInstanceVariable(object_getClass(c), "_activated"))) = YES;
  gScenesClient = c;
  [ws _registerSource:c]; // -> -[FBSWorkspace _queue_registerSource:] on the workspace queue
  [gHost handshakeWithRemnants:nil];
  LOG("local scenes source registered: %s", [[gScenesClient description] UTF8String]);
  SRWorkspaceAsync(^{
    SRCreateScene();
  });
  return ws;
}

// ---------------------------------------------------------------- BackBoard display services stub
extern Boolean BKSDisplayServicesStart(void);
extern void GSSetMainScreenInfo(double pixelW, double pixelH, float scale, float orientation);
// backboardd publishes the backlight in this notify state (100 in a booted Simulator). At 0, the backlight is off,
// and on iOS 26.5 almost no animation is drawn: UIKit and SwiftUI still run them, but their frames aren't rendered, so
// views jump to their end state. With no notifyd every read failed and the default applied; now that simns runs
// notifyd, the state needs an owner. The registration is kept for the app's life, as backboardd keeps its own:
// notifyd drops a name's state when its last registration goes.
static void SRSetBacklightOn(void) {
  static const char *name = "com.apple.backboardd.backlight.changed";
  int token;
  uint32_t r = notify_register_check(name, &token);
  if (r == NOTIFY_STATUS_OK) {
    uint64_t state = 0;
    notify_get_state(token, &state);
    if (state != 100 && (r = notify_set_state(token, 100)) == NOTIFY_STATUS_OK) {
      notify_post(name);
    }
  }
  if (r != NOTIFY_STATUS_OK) {
    LOG("backlight state not set (notify status %u)", r);
  }
}
static Boolean my_BKSDisplayServicesStart(void) {
  if (!SRModuleOn(SRModuleScenes)) {
    return BKSDisplayServicesStart();
  }
  GSSetMainScreenInfo(gW * gScale, gH * gScale, (float)gScale, 0.0f);
  SRSetBacklightOn();
  LOG("BKSDisplayServicesStart stubbed (main screen %gx%g px @%g)", gW * gScale, gH * gScale, gScale);
  return 1;
}

__attribute__((used, section("__DATA,__interpose"))) static struct {
  void *n, *o;
} interposers[] = {
  { (void *)my_BKSDisplayServicesStart, (void *)BKSDisplayServicesStart },
  { (void *)my_FBSWorkspaceInitialize, (void *)FBSWorkspaceInitialize },
};

// BKSHIDEventDeliveryManager / BKSHIDEventObserver (used by UIKit's key-window / event-deferring code during
// -makeKeyAndVisible) need a live BSServiceConnection to "com.apple.backboard.hid-services.xpc": a nil endpoint is a
// hard assert, and an invalidated connection makes BKSHIDEventObserver exit() ("backboardd must have unloaded").
// When the Mach service can't be resolved we hand out an endpoint for an in-process *anonymous* XPC listener that
// accepts connections and swallows every message ("sink"). The HID/input workstream replaces this with a real
// in-process BackBoard HID service.
#include <xpc/xpc.h>
static NSMutableArray *gSinkPeers;
static id SRSinkEndpoint(NSString *mach, NSString *service, NSString *instance) {
  static xpc_connection_t listener;
  static dispatch_queue_t q;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    gSinkPeers = [NSMutableArray array];
    q = dispatch_queue_create("dev.simrun.scenes.sink", DISPATCH_QUEUE_SERIAL);
    listener = xpc_connection_create(NULL, q); // anonymous listener, no launchd needed
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
      if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) {
        return;
      }
      [gSinkPeers addObject:peer];
      xpc_connection_set_event_handler(peer, ^(xpc_object_t msg) {
        if (getenv("SCENES_VERBOSE")) {
          char *d = xpc_copy_description(msg);
          LOG("sink <- %.300s", d);
          free(d);
        }
      });
      xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
  });
  id e = class_createInstance(NSClassFromString(@"BSServiceConnectionEndpoint"), 0);
  SRSetIvar(e, "_service", service);
  SRSetIvar(e, "_instance", instance);
  id xpcEndpoint = (id)xpc_endpoint_create(listener);
  NSString *target = [@"sink:" stringByAppendingString:mach];
  Class X = NSClassFromString(@"BSXPCServiceConnectionEndpoint");
  if (X) {   // iOS 26+: the XPC endpoint lives in an underlying BSXPCServiceConnectionEndpoint
    id x = class_createInstance(X, 0);
    SRSetIvar(x, "_xpcEndpoint", xpcEndpoint);
    SRSetIvar(x, "_targetDescription", target);
    SRSetIvar(e, "_underlyingEndpoint", x);
  } else {   // iOS 18: on the endpoint itself
    SRSetIvar(e, "_endpoint", xpcEndpoint);
    SRSetIvar(e, "_targetDescription", target);
  }
  return e;
}
static IMP gOrigEndpointForMachName;
static id sr_endpointForMachName(id self, SEL _cmd, NSString *mach, NSString *service, NSString *instance) {
  id e = ((id (*)(id, SEL, id, id, id))gOrigEndpointForMachName)(self, _cmd, mach, service, instance);
  if (!e && [mach isEqualToString:@"com.apple.backboard.hid-services.xpc"] && !getenv("SCENES_NO_SINK")) {
    LOG("no %s: in-process sink endpoint for BS service %s", mach.UTF8String, service.UTF8String);
    e = SRSinkEndpoint(mach, service, instance);
  }
  return e;
}

// No runningboardd: -[RBSConnection acquireAssertion:error:] retries forever, sleeping between tries, while the reply
// is NSXPCConnectionReplyInvalid (4101) — which the first attempt on a connection to the missing service sometimes
// returns, depending on timing. UIKit acquires its launch background task this way, and the main thread waits for
// that (_UIApplicationWaitForBackgroundAssertionsToFlush): ~100 ms of most launches. Fail at once, with the error the
// retried attempt ends with anyway.
extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *name, mach_port_t *out);
static IMP gOrigAcquireAssertion;
static id sr_acquireAssertion(id self, SEL _cmd, id assertion, NSError **error) {
  static BOOL missing;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    mach_port_t p = MACH_PORT_NULL;
    missing = bootstrap_look_up(bootstrap_port, "com.apple.runningboard", &p) != KERN_SUCCESS;
    if (p) {
      mach_port_deallocate(mach_task_self(), p);
    }
  });
  if (!missing) {
    return ((id (*)(id, SEL, id, NSError **))gOrigAcquireAssertion)(self, _cmd, assertion, error);
  }
  if (error) {
    *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSXPCConnectionInvalid
                                      userInfo:@{ NSLocalizedFailureReasonErrorKey: @"no runningboardd (SimRun)" }];
  }
  return nil;
}

// No LaunchServices (lsd and its containermanagerd chain don't run): UTType resolves only the built-in core types, so
// +[UTType typeWithIdentifier:] (even _typeWithIdentifier:allowUndeclared:YES) returns nil for anything else, e.g.
// UIKit's own com.apple.uikit.useractivity. Callers that assume a type, like the drag statistics logged when a drag
// begins, then hit -conformsToType:'s "type != nil" assertion and crash the app. A type that can't be resolved
// conforms to nothing.
static IMP gOrigConformsToType;
static BOOL sr_conformsToType(id self, SEL _cmd, id type) {
  return type ? ((BOOL (*)(id, SEL, id))gOrigConformsToType)(self, _cmd, type) : NO;
}

void SRScenesStart(void) {
  {
    Method m = class_getClassMethod(NSClassFromString(@"BSServiceConnectionEndpoint"), NSSelectorFromString(@"endpointForMachName:service:instance:"));
    gOrigEndpointForMachName = method_setImplementation(m, (IMP)sr_endpointForMachName);
    Method a = class_getInstanceMethod(NSClassFromString(@"RBSConnection"), NSSelectorFromString(@"acquireAssertion:error:"));
    if (a) {
      gOrigAcquireAssertion = method_setImplementation(a, (IMP)sr_acquireAssertion);
    }
    Method c = class_getInstanceMethod(NSClassFromString(@"UTType"), @selector(conformsToType:));
    if (c) {
      gOrigConformsToType = method_setImplementation(c, (IMP)sr_conformsToType);
    }
  }
  const char *e;
  // the display's size (the device type's screen, in pixels), unless SCENES_* say otherwise
  if ((e = getenv("SIMULATOR_MAINSCREEN_SCALE")) && atof(e) > 0) {
    gScale = atof(e);
  }
  if ((e = getenv("SIMULATOR_MAINSCREEN_WIDTH")) && atof(e) > 0) {
    gW = atof(e) / gScale;
  }
  if ((e = getenv("SIMULATOR_MAINSCREEN_HEIGHT")) && atof(e) > 0) {
    gH = atof(e) / gScale;
  }
  if ((e = getenv("SCENES_W"))) {
    gW = atof(e);
  }
  if ((e = getenv("SCENES_H"))) {
    gH = atof(e);
  }
  if ((e = getenv("SCENES_SCALE"))) {
    gScale = atof(e);
  }
  gCoverW = gW;
  gCoverH = gH;
  gCoverScale = gScale;
  if ((e = getenv("SIMULATOR_INNERSCREEN_SCALE")) && atof(e) > 0) {
    gInnerScale = atof(e);
  } else {
    gInnerScale = gCoverScale;
  }
  if ((e = getenv("SIMULATOR_INNERSCREEN_WIDTH")) && atof(e) > 0) {
    gInnerW = atof(e) / gInnerScale;
  }
  if ((e = getenv("SIMULATOR_INNERSCREEN_HEIGHT")) && atof(e) > 0) {
    gInnerH = atof(e) / gInnerScale;
  }
  if (gInnerW > 0 && gInnerH > 0) {
    gHasInner = YES;
    int deg = (e = getenv("SIMULATOR_INNERSCREEN_ORIENTATION")) ? atoi(e) : 0;
    if (deg == 270) {
      gInnerDefaultOrient = UIInterfaceOrientationLandscapeRight;
    } else if (deg == 90) {
      gInnerDefaultOrient = UIInterfaceOrientationLandscapeLeft;
    } else if (deg == 180) {
      gInnerDefaultOrient = UIInterfaceOrientationPortraitUpsideDown;
    }
  }
  if ((e = getenv("SCENES_POSTURE")) && *e && gHasInner) {
    NSString *p = [@(e) lowercaseString];
    if ([p isEqualToString:@"unfolded"] || [p isEqualToString:@"1"]) {
      gPosture = 1;
      gW = gInnerW;
      gH = gInnerH;
      gScale = gInnerScale;
      gInitOrient = gInnerDefaultOrient;
    }
  }
  if ((e = getenv("SCENES_ORIENTATION")) && *e) {
    NSString *o = [@(e) lowercaseString];
    if ([o isEqualToString:@"portrait"] || [o isEqualToString:@"1"]) {
      gInitOrient = UIInterfaceOrientationPortrait;
    } else if ([o isEqualToString:@"portrait-upside-down"] || [o isEqualToString:@"upside-down"] || [o isEqualToString:@"2"]) {
      gInitOrient = UIInterfaceOrientationPortraitUpsideDown;
    } else if ([o isEqualToString:@"landscape"] || [o isEqualToString:@"landscape-right"] || [o isEqualToString:@"3"]) {
      gInitOrient = UIInterfaceOrientationLandscapeRight;
    } else if ([o isEqualToString:@"landscape-left"] || [o isEqualToString:@"4"]) {
      gInitOrient = UIInterfaceOrientationLandscapeLeft;
    }
  }
  gCurrentOrient = gInitOrient;
  gSceneID = [NSString stringWithFormat:@"sceneID:%@-default", NSBundle.mainBundle.bundleIdentifier ?: @"app"];
  // watchOS: Carousel's scene identifier is the bundle identifier, and SPApplicationDelegate gives the scene its
  // SPApplicationSceneDelegate (and with it the app's window) only when the session's persistent identifier is that
  if (SRIsWatch() && NSBundle.mainBundle.bundleIdentifier) {
    gSceneID = NSBundle.mainBundle.bundleIdentifier;
  }
}
