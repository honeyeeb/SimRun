// statusbar.m — see statusbar.h.
#import "statusbar.h"
#import <CoreText/CoreText.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include "protocol.h"

typedef struct {
  CGFloat level;   // 0.0 .. 1.0
  BOOL charging;
} SRBatteryState;

static SRBatteryState ReadBatteryState(void) {
  SRBatteryState st = { .level = 1.0, .charging = NO };
  CFTypeRef info = IOPSCopyPowerSourcesInfo();
  if (!info) {
    return st;
  }
  CFArrayRef list = IOPSCopyPowerSourcesList(info);
  if (list) {
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count; i++) {
      CFDictionaryRef ps = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
      if (!ps) {
        continue;
      }
      CFStringRef type = CFDictionaryGetValue(ps, CFSTR(kIOPSTypeKey));
      if (!type || !CFEqual(type, CFSTR(kIOPSInternalBatteryType))) {
        continue;
      }
      NSNumber *cur = (__bridge NSNumber *)CFDictionaryGetValue(ps, CFSTR(kIOPSCurrentCapacityKey));
      NSNumber *max = (__bridge NSNumber *)CFDictionaryGetValue(ps, CFSTR(kIOPSMaxCapacityKey));
      if (cur && max && max.doubleValue > 0) {
        st.level = MAX(0.0, MIN(1.0, cur.doubleValue / max.doubleValue));
      }
      CFBooleanRef chg = CFDictionaryGetValue(ps, CFSTR(kIOPSIsChargingKey));
      if (chg && CFBooleanGetValue(chg)) {
        st.charging = YES;
      }
      break;
    }
    CFRelease(list);
  }
  CFRelease(info);
  return st;
}

static NSString *CurrentTimeString(void) {
  static NSDateFormatter *fmt;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    fmt = [NSDateFormatter new];
    NSString *pattern = [NSDateFormatter dateFormatFromTemplate:@"jjmm" options:0 locale:NSLocale.currentLocale];
    // iOS status bar omits AM/PM marker
    pattern = [pattern stringByReplacingOccurrencesOfString:@"a" withString:@""];
    pattern = [pattern stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    fmt.dateFormat = pattern.length ? pattern : @"HH:mm";
  });
  return [fmt stringFromDate:NSDate.date];
}

BOOL SRStatusBarIsVisible(SRStatusBarConfig cfg) {
  if (cfg.hidden || cfg.deviceKind == SRStatusBarDeviceNone) {
    return NO;
  }
  BOOL landscape = cfg.orientation == SR_ORIENT_LANDSCAPE_LEFT || cfg.orientation == SR_ORIENT_LANDSCAPE_RIGHT;
  if (landscape && (cfg.deviceKind == SRStatusBarDeviceModernPhone || cfg.deviceKind == SRStatusBarDeviceClassicPhone)) {
    return NO;
  }
  return YES;
}

static void AddRoundedRect(CGContextRef ctx, CGRect r, CGFloat radius) {
  CGFloat rad = MIN(radius, MIN(r.size.width, r.size.height) * 0.5);
  CGPathRef p = CGPathCreateWithRoundedRect(r, rad, rad, NULL);
  CGContextAddPath(ctx, p);
  CGPathRelease(p);
}

static CGSize MeasureText(NSString *text, CTFontRef font) {
  NSDictionary *attrs = @{ (__bridge id)kCTFontAttributeName: (__bridge id)font };
  NSAttributedString *as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
  CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
  CGFloat ascent = 0, descent = 0, leading = 0;
  double width = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
  CFRelease(line);
  return CGSizeMake((CGFloat)width, ascent + descent);
}

// Draws text horizontally starting at `x`, vertically centered around `cy`, in a top-left-origin CGContext.
static void DrawText(CGContextRef ctx, NSString *text, CTFontRef font, CGColorRef color, CGFloat x, CGFloat cy) {
  NSDictionary *attrs = @{
    (__bridge id)kCTFontAttributeName: (__bridge id)font,
    (__bridge id)kCTForegroundColorAttributeName: (__bridge id)color,
  };
  NSAttributedString *as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
  CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
  CGFloat ascent = 0, descent = 0, leading = 0;
  CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
  CGFloat baselineY = cy + (ascent - descent) * 0.5;
  CGContextSaveGState(ctx);
  CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1.0, -1.0));
  CGContextSetTextPosition(ctx, x, baselineY);
  CTLineDraw(line, ctx);
  CGContextRestoreGState(ctx);
  CFRelease(line);
}

// 4 ascending cellular signal bars; returns width consumed.
static CGFloat DrawCellular(CGContextRef ctx, CGFloat x, CGFloat cy, CGFloat scale, CGColorRef fg) {
  const CGFloat barW = 3.0 * scale;
  const CGFloat gap = 1.6 * scale;
  const CGFloat heights[4] = { 4.2 * scale, 6.2 * scale, 8.4 * scale, 10.6 * scale };
  const CGFloat bottomY = cy + heights[3] * 0.5;
  CGContextSetFillColorWithColor(ctx, fg);
  for (int i = 0; i < 4; i++) {
    CGFloat bx = x + i * (barW + gap);
    CGFloat bh = heights[i];
    AddRoundedRect(ctx, CGRectMake(bx, bottomY - bh, barW, bh), 1.0 * scale);
    CGContextFillPath(ctx);
  }
  return 4 * barW + 3 * gap;
}

// Wi-Fi icon (3 concentric arcs + dot); returns width consumed.
static CGFloat DrawWifi(CGContextRef ctx, CGFloat x, CGFloat cy, CGFloat scale, CGColorRef fg) {
  const CGFloat w = 15.0 * scale;
  const CGFloat h = 11.0 * scale;
  const CGFloat cx = x + w * 0.5;
  const CGFloat originY = cy + h * 0.5 - 1.3 * scale;
  const CGFloat startAngle = -3.0 * M_PI / 4.0;
  const CGFloat endAngle = -M_PI / 4.0;

  CGContextSaveGState(ctx);
  CGContextSetFillColorWithColor(ctx, fg);
  CGFloat dotR = 1.35 * scale;
  CGContextFillEllipseInRect(ctx, CGRectMake(cx - dotR, originY - dotR, dotR * 2, dotR * 2));

  CGContextSetStrokeColorWithColor(ctx, fg);
  CGContextSetLineWidth(ctx, 1.65 * scale);
  CGContextSetLineCap(ctx, kCGLineCapRound);
  const CGFloat radii[3] = { 3.8 * scale, 6.7 * scale, 9.6 * scale };
  for (int i = 0; i < 3; i++) {
    CGContextBeginPath(ctx);
    CGContextAddArc(ctx, cx, originY, radii[i], startAngle, endAngle, 0);
    CGContextStrokePath(ctx);
  }
  CGContextRestoreGState(ctx);
  return w;
}

// Battery icon (outline + terminal nub + fill); returns width consumed.
static CGFloat DrawBattery(CGContextRef ctx, CGFloat x, CGFloat cy, CGFloat scale, CGColorRef fg, CGColorRef muted, SRBatteryState bat) {
  const CGFloat bodyW = 22.0 * scale;
  const CGFloat bodyH = 11.5 * scale;
  const CGFloat nubGap = 1.2 * scale;
  const CGFloat nubW = 1.5 * scale;
  const CGFloat nubH = 4.0 * scale;
  const CGFloat y = cy - bodyH * 0.5;

  CGContextSaveGState(ctx);
  // Outer border
  CGFloat stroke = 1.0 * scale;
  AddRoundedRect(ctx, CGRectInset(CGRectMake(x, y, bodyW, bodyH), stroke * 0.5, stroke * 0.5), 3.0 * scale);
  CGContextSetStrokeColorWithColor(ctx, muted);
  CGContextSetLineWidth(ctx, stroke);
  CGContextStrokePath(ctx);

  // Positive terminal nub
  CGFloat nx = x + bodyW + nubGap;
  AddRoundedRect(ctx, CGRectMake(nx, cy - nubH * 0.5, nubW, nubH), nubW * 0.5);
  CGContextSetFillColorWithColor(ctx, muted);
  CGContextFillPath(ctx);

  // Level fill
  CGFloat inset = 2.0 * scale;
  CGFloat maxFillW = bodyW - inset * 2;
  CGFloat fillW = MAX(2.0 * scale, maxFillW * bat.level);
  CGColorRef fillColor = fg;
  CGColorRef customColor = NULL;
  if (bat.charging) {
    customColor = CGColorCreateGenericRGB(0.20, 0.78, 0.35, 1.0);
    fillColor = customColor;
  } else if (bat.level <= 0.20) {
    customColor = CGColorCreateGenericRGB(1.0, 0.23, 0.19, 1.0);
    fillColor = customColor;
  }
  AddRoundedRect(ctx, CGRectMake(x + inset, y + inset, fillW, bodyH - inset * 2), 1.4 * scale);
  CGContextSetFillColorWithColor(ctx, fillColor);
  CGContextFillPath(ctx);
  if (customColor) {
    CGColorRelease(customColor);
  }
  CGContextRestoreGState(ctx);
  return bodyW + nubGap + nubW;
}

// iPhone Duo (V68) CombinedView: circular battery ring (ringDiameter = 38 pt) with 4 arc cellular dots
// (arcDotDiameter = 4 pt, arcDotSpacing = 3 pt) and centered Wi-Fi symbol (wifiSymbolSize = 16 pt).
static void DrawDuoCombinedRing(CGContextRef ctx, CGFloat cx, CGFloat cy, CGFloat ringDiameter,
                                CGColorRef fg, CGColorRef muted, SRBatteryState bat) {
  const CGFloat k = ringDiameter / 38.0;
  const CGFloat strokeW = 2.6 * k;
  const CGFloat r = (ringDiameter - strokeW) * 0.5;

  CGContextSaveGState(ctx);
  // Battery ring track
  CGContextSetStrokeColorWithColor(ctx, muted);
  CGContextSetLineWidth(ctx, strokeW);
  CGContextBeginPath(ctx);
  CGContextAddArc(ctx, cx, cy, r, 0, 2.0 * M_PI, 0);
  CGContextStrokePath(ctx);

  // Battery ring active progress arc (starting from 12 o'clock, clockwise)
  CGColorRef ringColor = fg;
  CGColorRef customColor = NULL;
  if (bat.charging) {
    customColor = CGColorCreateGenericRGB(0.20, 0.78, 0.35, 1.0);
    ringColor = customColor;
  } else if (bat.level <= 0.20) {
    customColor = CGColorCreateGenericRGB(1.0, 0.23, 0.19, 1.0);
    ringColor = customColor;
  }
  CGFloat sweep = MAX(0.05, MIN(1.0, bat.level)) * 2.0 * M_PI;
  CGContextSetStrokeColorWithColor(ctx, ringColor);
  CGContextSetLineCap(ctx, kCGLineCapRound);
  CGContextBeginPath(ctx);
  CGContextAddArc(ctx, cx, cy, r, -M_PI_2, -M_PI_2 + sweep, 0);
  CGContextStrokePath(ctx);
  if (customColor) {
    CGColorRelease(customColor);
  }

  // 4 cellular signal dots along upper arc inside the ring
  const CGFloat dotD = 3.6 * k;
  const CGFloat dotR = dotD * 0.5;
  const CGFloat arcR = r - 5.2 * k;
  const CGFloat stepAngle = (dotD + 2.4 * k) / arcR;
  CGContextSetFillColorWithColor(ctx, fg);
  for (int i = 0; i < 4; i++) {
    CGFloat angle = -M_PI_2 + ((CGFloat)i - 1.5) * stepAngle;
    CGFloat dx = cx + arcR * cos(angle);
    CGFloat dy = cy + arcR * sin(angle);
    CGContextFillEllipseInRect(ctx, CGRectMake(dx - dotR, dy - dotR, dotD, dotD));
  }

  // Wi-Fi symbol centered inside the ring (offset slightly downward to clear the upper signal arc)
  const CGFloat wifiScale = 0.92 * k;
  const CGFloat wifiW = 15.0 * wifiScale;
  DrawWifi(ctx, cx - wifiW * 0.5, cy + 3.2 * k, wifiScale, fg);

  CGContextRestoreGState(ctx);
}

void SRStatusBarDraw(CGContextRef ctx, CGSize screenPoints, SRStatusBarConfig cfg) {
  if (!SRStatusBarIsVisible(cfg) || screenPoints.width <= 0 || screenPoints.height <= 0) {
    return;
  }
  BOOL light = (cfg.style == 1);   // UIStatusBarStyleLightContent
  CGColorRef fg = CGColorCreateGenericRGB(light ? 1.0 : 0.0, light ? 1.0 : 0.0, light ? 1.0 : 0.0, 1.0);
  CGColorRef muted = CGColorCreateGenericRGB(light ? 1.0 : 0.0, light ? 1.0 : 0.0, light ? 1.0 : 0.0, 0.40);
  NSString *timeStr = CurrentTimeString();
  SRBatteryState bat = ReadBatteryState();

  if (cfg.deviceKind == SRStatusBarDeviceModernPhone) {
    CGFloat barH = cfg.barHeight > 0 ? cfg.barHeight : 54.0;
    CGFloat cy = (barH >= 58.0) ? 27.0 : (barH * 0.5);
    NSFont *nsFont = [NSFont systemFontOfSize:15.5 weight:NSFontWeightSemibold];
    CTFontRef font = (__bridge CTFontRef)nsFont;

    // Time centered in left ear
    CGSize ts = MeasureText(timeStr, font);
    CGFloat leftCenter = MIN(screenPoints.width * 0.175, 74.0);
    CGFloat timeX = MAX(18.0, leftCenter - ts.width * 0.5);
    DrawText(ctx, timeStr, font, fg, timeX, cy);

    // Right ear: cellular + Wi-Fi + battery
    CGFloat iconScale = 1.0;
    CGFloat gap = 6.0;
    CGFloat cellW = 4 * 3.0 + 3 * 1.6;
    CGFloat wifiW = 15.0;
    CGFloat batW = 22.0 + 1.2 + 1.5;
    CGFloat totalRightW = cellW + gap + wifiW + gap + batW;
    CGFloat rightPad = MAX(20.0, screenPoints.width * 0.068);
    CGFloat rx = screenPoints.width - rightPad - totalRightW;
    rx += DrawCellular(ctx, rx, cy, iconScale, fg) + gap;
    rx += DrawWifi(ctx, rx, cy, iconScale, fg) + gap;
    DrawBattery(ctx, rx, cy, iconScale, fg, muted, bat);
  } else if (cfg.deviceKind == SRStatusBarDeviceClassicPhone) {
    CGFloat barH = cfg.barHeight > 0 ? cfg.barHeight : 20.0;
    CGFloat cy = barH * 0.5;
    NSFont *nsFont = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    CTFontRef font = (__bridge CTFontRef)nsFont;
    CGFloat iconScale = 0.85;
    CGFloat gap = 5.0;

    // Left: cellular + Wi-Fi
    CGFloat lx = 8.0;
    lx += DrawCellular(ctx, lx, cy, iconScale, fg) + gap;
    DrawWifi(ctx, lx, cy, iconScale, fg);

    // Center: time
    CGSize ts = MeasureText(timeStr, font);
    DrawText(ctx, timeStr, font, fg, (screenPoints.width - ts.width) * 0.5, cy);

    // Right: battery percentage + battery icon
    NSString *pct = [NSString stringWithFormat:@"%d%%", (int)lround(bat.level * 100)];
    CGSize ps = MeasureText(pct, font);
    CGFloat batW = (22.0 + 1.2 + 1.5) * iconScale;
    CGFloat rx = screenPoints.width - 8.0 - batW;
    DrawText(ctx, pct, font, fg, rx - 4.0 - ps.width, cy);
    DrawBattery(ctx, rx, cy, iconScale, fg, muted, bat);
  } else if (cfg.deviceKind == SRStatusBarDevicePad) {
    CGFloat barH = cfg.barHeight > 0 ? cfg.barHeight : 24.0;
    CGFloat cy = barH * 0.5;
    NSFont *nsFont = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    CTFontRef font = (__bridge CTFontRef)nsFont;
    CGFloat iconScale = 0.90;
    CGFloat gap = 6.0;

    // Left: time
    DrawText(ctx, timeStr, font, fg, 16.0, cy);

    // Right: Wi-Fi + battery percentage + battery icon
    NSString *pct = [NSString stringWithFormat:@"%d%%", (int)lround(bat.level * 100)];
    CGSize ps = MeasureText(pct, font);
    CGFloat wifiW = 15.0 * iconScale;
    CGFloat batW = (22.0 + 1.2 + 1.5) * iconScale;
    CGFloat rx = screenPoints.width - 16.0 - batW;
    DrawBattery(ctx, rx, cy, iconScale, fg, muted, bat);
    rx -= (4.0 + ps.width);
    DrawText(ctx, pct, font, fg, rx, cy);
    rx -= (gap + wifiW);
    DrawWifi(ctx, rx, cy, iconScale, fg);
  } else if (cfg.deviceKind == SRStatusBarDeviceDuoCover || cfg.deviceKind == SRStatusBarDeviceDuoInner) {
    // iPhone Duo (V68) AxisAlignableSplit status bar:
    //   - Inner (unfolded): vertical on right edge in landscape, horizontal at top in portrait
    //   - Cover (folded):   vertical on right edge in portrait / landscapeLeft, horizontal at top otherwise
    BOOL isCover = (cfg.deviceKind == SRStatusBarDeviceDuoCover);
    BOOL landscape = (cfg.orientation == SR_ORIENT_LANDSCAPE_LEFT || cfg.orientation == SR_ORIENT_LANDSCAPE_RIGHT);
    BOOL vertical = isCover
                        ? (cfg.orientation == SR_ORIENT_PORTRAIT || cfg.orientation == SR_ORIENT_LANDSCAPE_LEFT)
                        : landscape;
    NSFont *nsFont = [NSFont systemFontOfSize:15.0 weight:NSFontWeightSemibold];
    CTFontRef font = (__bridge CTFontRef)nsFont;
    CGSize ts = MeasureText(timeStr, font);

    if (vertical) {
      // Right-edge vertical column (combinedBoundingBoxSize width = 80 pt)
      CGFloat cx = screenPoints.width - 40.0;
      CGFloat topY = (isCover && cfg.orientation == SR_ORIENT_PORTRAIT) ? (37.0 + 5.33) : 19.67;
      CGFloat timeCY = topY + ts.height * 0.5;
      DrawText(ctx, timeStr, font, fg, cx - ts.width * 0.5, timeCY);

      // Combined circular ring item (47 pt box, 38 pt ring) below the time
      CGFloat ringCY = topY + ts.height + 6.0 + 23.5;
      DrawDuoCombinedRing(ctx, cx, ringCY, 38.0, fg, muted, bat);
    } else {
      // Top horizontal bar (combinedBoundingBoxSize height = 48 pt)
      CGFloat cy = 24.0;
      DrawText(ctx, timeStr, font, fg, 24.0, cy);
      CGFloat ringD = 34.0;
      DrawDuoCombinedRing(ctx, screenPoints.width - 24.0 - ringD * 0.5, cy, ringD, fg, muted, bat);
    }
  }

  CGColorRelease(fg);
  CGColorRelease(muted);
}

@implementation SRStatusBarView {
  NSTimer *_timer;
  NSString *_lastTime;
  int _lastBatPct;
  BOOL _lastCharging;
}

- (instancetype)initWithFrame:(NSRect)frame {
  if (!(self = [super initWithFrame:frame])) {
    return nil;
  }
  self.wantsLayer = YES;
  self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  return self;
}

- (void)dealloc {
  [_timer invalidate];
}

- (BOOL)isFlipped {
  return YES;
}

- (NSView *)hitTest:(NSPoint)point {
  return nil;
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  [_timer invalidate];
  _timer = nil;
  if (!self.window) {
    return;
  }
  __weak SRStatusBarView *weakSelf = self;
  _timer = [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *t) {
    SRStatusBarView *v = weakSelf;
    if (!v) {
      [t invalidate];
      return;
    }
    [v refreshIfNeeded];
  }];
}

- (void)refreshIfNeeded {
  if (!SRStatusBarIsVisible(_config)) {
    return;
  }
  NSString *now = CurrentTimeString();
  SRBatteryState bat = ReadBatteryState();
  int pct = (int)lround(bat.level * 100);
  if (![now isEqualToString:_lastTime] || pct != _lastBatPct || bat.charging != _lastCharging) {
    _lastTime = now;
    _lastBatPct = pct;
    _lastCharging = bat.charging;
    self.needsDisplay = YES;
  }
}

- (void)setConfig:(SRStatusBarConfig)config {
  _config = config;
  self.hidden = !SRStatusBarIsVisible(config);
  self.needsDisplay = YES;
}

- (void)setScreenPoints:(NSSize)screenPoints {
  if (NSEqualSizes(_screenPoints, screenPoints)) {
    return;
  }
  _screenPoints = screenPoints;
  self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
  if (!SRStatusBarIsVisible(_config) || _screenPoints.width <= 0 || _screenPoints.height <= 0) {
    return;
  }
  CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
  if (!ctx) {
    return;
  }
  _lastTime = CurrentTimeString();
  SRBatteryState bat = ReadBatteryState();
  _lastBatPct = (int)lround(bat.level * 100);
  _lastCharging = bat.charging;

  CGFloat scaleX = NSWidth(self.bounds) / _screenPoints.width;
  CGFloat scaleY = NSHeight(self.bounds) / _screenPoints.height;
  CGContextSaveGState(ctx);
  CGContextScaleCTM(ctx, scaleX, scaleY);
  SRStatusBarDraw(ctx, _screenPoints, _config);
  CGContextRestoreGState(ctx);
}
@end
