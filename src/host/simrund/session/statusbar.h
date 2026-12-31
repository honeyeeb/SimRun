// statusbar.h — iOS-style status bar overlay drawn on top of the app screen (and composited into screenshots).
#pragma once
#import <Cocoa/Cocoa.h>

typedef NS_ENUM(NSInteger, SRStatusBarDeviceKind) {
  SRStatusBarDeviceModernPhone = 0,   // notched / Dynamic Island iPhone
  SRStatusBarDeviceClassicPhone,      // home-button iPhone (square corners)
  SRStatusBarDevicePad,               // iPad
  SRStatusBarDeviceDuoCover,          // iPhone Duo folded (cover screen, AxisAlignableSplit)
  SRStatusBarDeviceDuoInner,          // iPhone Duo unfolded (inner screen, AxisAlignableSplit)
  SRStatusBarDeviceNone,              // Apple Watch (no iOS status bar)
};

typedef struct {
  SRStatusBarDeviceKind deviceKind;
  NSInteger orientation;   // SR_ORIENT_*
  BOOL hidden;             // app's prefersStatusBarHidden
  NSInteger style;         // UIStatusBarStyle: 0 default, 1 lightContent, 3 darkContent
  CGFloat barHeight;       // portrait status bar height in points (0 = default)
} SRStatusBarConfig;

BOOL SRStatusBarIsVisible(SRStatusBarConfig cfg);
// Draws the status bar into a top-left-origin CGContext whose coordinate space is device points (0..screenPoints).
void SRStatusBarDraw(CGContextRef ctx, CGSize screenPoints, SRStatusBarConfig cfg);

// Transparent overlay view placed above the app's surface layer in SRView; passes all hits through.
@interface SRStatusBarView : NSView
@property (nonatomic) SRStatusBarConfig config;
@property (nonatomic) NSSize screenPoints;
@end
