// render — app.dylib's render module: rendering inside the sim app (SIM platform).
//   1. start the sim-QuartzCore render server in-process (what backboardd does), before the scenes module starts: the
//      app's UIScreen and scene take the render server's main display.
//   2. act as the scene host (SpringBoard's job): a displayable CAContext on the main display whose root is a
//      CALayerHost per scene layer context id reported by the scenes module.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#import "app.h"
#include "scenes/scenes.h"

@interface CAWindowServer : NSObject + (instancetype)serverWithOptions:(NSDictionary *)o;
@property (readonly) NSArray *displays;
@end
@interface CAContext : NSObject + (instancetype)remoteContextWithOptions:(NSDictionary *)o;
@property (strong) CALayer *layer;
@property (readonly) uint32_t contextId;
@end
@interface CALayerHost : CALayer @property uint32_t contextId;
@end
extern NSString *kCAContextDisplayable;

static CAWindowServer *gServer;
static CAContext *gHostCtx[2];
static CALayer *gHostRoot[2];
static CGSize gPixels[2];
static CGFloat gScale[2] = { 3, 3 };
static BOOL gHasInner;
static NSMutableArray<NSNumber *> *gHosted;
static int gPosture;
static long gOrient = 1;

static void LOGF(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  fprintf(stderr, "[render] %s\n", s.UTF8String);
}

static void set_fb_active_display(uint32_t displayID) {
  static void (*fn)(uint32_t);
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    fn = (void (*)(uint32_t))dlsym(RTLD_DEFAULT, "SimRunFBSetActiveDisplay");
  });
  if (fn) {
    fn(displayID);
  }
}

static void ensure_host_context(int slot) {
  if (gHostCtx[slot]) {
    return;
  }
  NSMutableDictionary *opts = [@{ kCAContextDisplayable: @YES } mutableCopy];
  if (slot == 1) {
    NSString * __unsafe_unretained *dn = (NSString * __unsafe_unretained *)dlsym(RTLD_DEFAULT, "kCAContextDisplayName");
    opts[dn && *dn ? *dn : @"displayName"] = @"LCD-1";
  }
  gHostCtx[slot] = [CAContext remoteContextWithOptions:opts];
  gHostRoot[slot] = [CALayer layer];
  gHostRoot[slot].anchorPoint = CGPointZero;
  gHostRoot[slot].bounds = CGRectMake(0, 0, gPixels[slot].width, gPixels[slot].height);
  CGFloat black[4] = {0, 0, 0, 1};
  CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
  CGColorRef blackColor = CGColorCreate(cs, black);
  gHostRoot[slot].backgroundColor = blackColor;
  CGColorRelease(blackColor);
  CGColorSpaceRelease(cs);
  gHostCtx[slot].layer = gHostRoot[slot];
}

static void apply_host_layer_layout(CALayer *h, int slot) {
  CGFloat scale = gScale[slot] > 0 ? gScale[slot] : 3;
  CGFloat w = gPixels[slot].width / scale, hgt = gPixels[slot].height / scale;
  BOOL landscape = gOrient == 3 || gOrient == 4;
  CGFloat angle = gOrient == 2 ? M_PI : gOrient == 3 ? M_PI_2 : gOrient == 4 ? -M_PI_2 : 0;
  h.anchorPoint = CGPointMake(0.5, 0.5);
  h.position = CGPointMake(gPixels[slot].width / 2.0, gPixels[slot].height / 2.0);
  // the app's layer tree is in scene points; the scene host rotates and scales it to display pixels (SpringBoard does the same)
  h.transform = CATransform3DIdentity;
  h.bounds = CGRectMake(0, 0, landscape ? hgt : w, landscape ? w : hgt);
  CATransform3D t = CATransform3DMakeScale(scale, scale, 1);
  if (angle != 0) {
    t = CATransform3DRotate(t, angle, 0, 0, 1);
  }
  h.transform = t;
}

static void rebuild_hosted_layers(void) {
  if (!gHosted.count) {
    return;
  }
  int slot = (gPosture && gHasInner) ? 1 : 0;
  set_fb_active_display(slot ? 3 : 1);
  ensure_host_context(slot);
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  for (int i = 0; i < 2; i++) {
    if (i != slot && gHostRoot[i]) {
      gHostRoot[i].sublayers = nil;
    }
  }
  gHostRoot[slot].sublayers = nil;
  for (NSNumber *n in gHosted) {   // ids arrive ordered by level (bottom -> top)
    CALayerHost *h = [CALayerHost layer];
    h.contextId = n.unsignedIntValue;
    apply_host_layer_layout(h, slot);
    [gHostRoot[slot] addSublayer:h];
  }
  [CATransaction commit];
  [CATransaction flush];
  LOGF(@"hosting scene layers %@ in display %d context %u (orient %ld)", gHosted, slot, gHostCtx[slot].contextId, gOrient);
}

static void host_layers(NSArray<NSNumber *> *ids) {
  if ([ids isEqual:gHosted]) {
    return;
  }
  gHosted = [ids mutableCopy];
  rebuild_hosted_layers();
}

static void update_host_display(int posture, long orient) {
  BOOL slotChanged = (posture != gPosture);
  gPosture = posture;
  gOrient = orient;
  int slot = (gPosture && gHasInner) ? 1 : 0;
  set_fb_active_display(slot ? 3 : 1);
  if (slotChanged || !gHostRoot[slot] || !gHostRoot[slot].sublayers.count) {
    rebuild_hosted_layers();
    return;
  }
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  for (CALayer *h in gHostRoot[slot].sublayers) {
    apply_host_layer_layout(h, slot);
  }
  [CATransaction commit];
  [CATransaction flush];
}

static void layers_cb(const uint32_t *ids, const double *levels, size_t n, void *ctx) {
  NSMutableArray *a = [NSMutableArray array];
  for (size_t i = 0; i < n; i++) {
    [a addObject:@(ids[i])];
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    host_layers(a);
  });
}

static void display_cb(int posture, long orient, void *ctx) {
  dispatch_async(dispatch_get_main_queue(), ^{
    update_host_display(posture, orient);
  });
}

void SRRenderStart(void) {
  gServer = [NSClassFromString(@"CAWindowServer") serverWithOptions:@{}];
  id md = [NSClassFromString(@"CADisplay") valueForKey:@"mainDisplay"];
  CGRect b = CGRectZero;
  [(NSValue *)[md valueForKey:@"bounds"] getValue:&b size:sizeof b];
  gPixels[0] = b.size.width > 0 ? b.size : CGSizeMake(1206, 2622);
  NSNumber *ps = [md valueForKey:@"pointScale"];
  if (ps.doubleValue > 0) {
    gScale[0] = ps.doubleValue;
  }
  for (id d in gServer.displays) {
    NSString *name = [d valueForKey:@"name"];
    if ([name isEqualToString:@"LCD-1"]) {
      CGRect ib = CGRectZero;
      [(NSValue *)[d valueForKey:@"bounds"] getValue:&ib size:sizeof ib];
      if (ib.size.width > 0 && ib.size.height > 0) {
        gPixels[1] = ib.size;
        gHasInner = YES;
        const char *isc = getenv("SIMULATOR_INNERSCREEN_SCALE");
        gScale[1] = (isc && atof(isc) > 0) ? atof(isc) : gScale[0];
        LOGF(@"inner display LCD-1 %gx%g @%g", gPixels[1].width, gPixels[1].height, gScale[1]);
      }
    }
  }
  LOGF(@"render server %@ main display %@ %gx%g", gServer, [md valueForKey:@"name"], gPixels[0].width, gPixels[0].height);
  gPosture = SRScenesGetPosture();
  gOrient = SRScenesGetOrientation();
  SRScenesSetLayersCallback(layers_cb, NULL);
  SRScenesSetDisplayCallback(display_cb, NULL);
  dispatch_async(dispatch_get_main_queue(), ^{
    gPosture = SRScenesGetPosture();
    gOrient = SRScenesGetOrientation();
    uint32_t cid = SRScenesGetMainContextID();
    if (cid) {
      host_layers(@[@(cid)]);
    }
  });
}
