/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_corner.m -- Clean-room Flyme-style bottom-corner trigger & radial Fan Dock.
 *
 * Ergonomics:
 *   - 1/4-ellipse hit-test mask with an L-shaped bezel strip anchored at bottom-right /
 *     bottom-left corner, leaving the Home Bar center and app tab-bar buttons untouched.
 *   - Instant pre-threshold corner pull glow + diagonal inward-upward swipe (28 deg..75 deg,
 *     separated from Edge Back's near-horizontal swipe).
 *   - Frosted radial Fan Dock with staggered spring fan-out, continuous drag-select-release
 *     ("one-swipe launch"), dynamic arc span for 1..7 apps, plus tap fallback.
 *   - Zero idle timers / zero PrivateFrameworks static linkage.
 */
#import "freeform_corner.h"
#import "freeform_shared.h"
#import "freeform_scene.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <board/ffedge.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <notify.h>
#include <pthread.h>
#include <unistd.h>

static UIColor *
ff_dyn_color(UIColor *light, UIColor *dark)
{
	return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
		return t.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
	}];
}

static BOOL
ff_is_chinese(void)
{
	return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
}

static UIImage *
ff_app_icon(NSString *bid)
{
	static NSCache *cache;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ cache = [NSCache new]; });
	UIImage *img = [cache objectForKey:bid];
	if (img != nil) {
		return img;
	}
	SEL s = sel_registerName("_applicationIconImageForBundleIdentifier:format:scale:");
	if ([UIImage respondsToSelector:s]) {
		img = ((UIImage *(*)(id, SEL, NSString *, int, CGFloat))objc_msgSend)(
		    UIImage.class, s, bid, 2, UIScreen.mainScreen.scale);
		if (img != nil) {
			[cache setObject:img forKey:bid];
		}
	}
	return img;
}

static NSDictionary<NSString *, NSString *> *
ff_installed_app_names(void)
{
	NSMutableDictionary *out = [NSMutableDictionary dictionary];
	Class ctrlCls = objc_getClass("SBApplicationController");
	if (ctrlCls && [ctrlCls respondsToSelector:sel_registerName("sharedInstance")]) {
		id ctrl = ((id (*)(id, SEL))objc_msgSend)(ctrlCls, sel_registerName("sharedInstance"));
		SEL allSel = sel_registerName("allInstalledApplications");
		if (ctrl && [ctrl respondsToSelector:allSel]) {
			NSArray *apps = ((id (*)(id, SEL))objc_msgSend)(ctrl, allSel);
			for (id app in apps) {
				NSString *bid = [app respondsToSelector:sel_registerName("bundleIdentifier")]
				    ? ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier")) : nil;
				NSString *name = [app respondsToSelector:sel_registerName("displayName")]
				    ? ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("displayName")) : nil;
				if ([bid isKindOfClass:[NSString class]] && bid.length > 0 &&
				    [name isKindOfClass:[NSString class]] && name.length > 0) {
					out[bid] = name;
				}
			}
		}
	}
	return out;
}

/* ---------- Overlay Window Base ---------- */

@interface HKCornerOverlayWindow : UIWindow
@end

@implementation HKCornerOverlayWindow
/* r91: match the proven touch-receiving pattern of edge_tools.m's HKToolWindow (non-secure
 * window, small frame, windowLevel 1000000-12): r90 marked this window _isSecure/_shouldCreate-
 * ContextAsSecure and the 2027-01-01 log shows the trigger views never received a single touch.
 * EdgeBack's secure window is display-only (_ignoresHitTest) and does not take input. */
+ (BOOL)_isSecure { return NO; }
- (BOOL)canBecomeKeyWindow { return NO; }
/* r91 review P0-1: a full-screen UIWindow's own -hitTest: returns self when no subview takes the
 * point, which would swallow the whole screen. Only a real subview hit (corner trigger, or the fan
 * dock's backdrop/buttons) is returned; the window/root itself lets the touch fall through. */
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
	UIView *v = [super hitTest:point withEvent:event];
	if (v == self || v == self.rootViewController.view) {
		return nil;
	}
	return v;
}
@end

/* r91: triggers live in a full-screen pass-through window (UIWindowScene keeps resetting a small
 * window's frame to the screen rect after hidden = NO). This root view returns nil for any point
 * not covered by a subview (the corner trigger / fan dock), so the touch falls through to the App
 * or Control Center below. */
@interface HKCornerPassThroughView : UIView
@end
@implementation HKCornerPassThroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
	UIView *v = [super hitTest:point withEvent:event];
	return (v == self) ? nil : v;
}
@end

@interface HKCornerOverlayRootVC : UIViewController
@end

@implementation HKCornerOverlayRootVC
- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
- (void)loadView
{
	self.view = [[HKCornerPassThroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
	self.view.backgroundColor = UIColor.clearColor;
	self.view.opaque = NO;
}
@end

/* ---------- Fan Dock Item View ---------- */

@interface HKFanSlotItem : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) BOOL isCurrentAppAction;
@property (nonatomic, assign) CGPoint targetCenter;
@property (nonatomic, assign) double slotAngleDeg;
@property (nonatomic, assign) NSInteger ringKind; /* 0=current, 1=inner, 2=outer */
@property (nonatomic, strong) UIControl *view;
@end

@implementation HKFanSlotItem
@end

/* ---------- Corner Trigger Handle View ---------- */

@class HKCornerTriggerView;
@protocol HKCornerTriggerViewDelegate <NSObject>
- (void)cornerView:(HKCornerTriggerView *)view beganAtScreenPoint:(CGPoint)pt;
- (void)cornerView:(HKCornerTriggerView *)view movedToScreenPoint:(CGPoint)pt;
- (void)cornerView:(HKCornerTriggerView *)view endedAtScreenPoint:(CGPoint)pt cancelled:(BOOL)cancelled;
@optional
/* r90 (H1): evaluated inside pointInside: so a rejected touch falls through to Control Center / Lock Screen below */
- (BOOL)cornerViewShouldAcceptTouch:(HKCornerTriggerView *)view;
@end

@interface HKCornerTriggerView : UIView
@property (nonatomic, assign) BOOL isRightCorner;
@property (nonatomic, assign) CGFloat rx;
@property (nonatomic, assign) CGFloat ry;
@property (nonatomic, assign) double curvePower;
@property (nonatomic, assign) CGFloat bottomStripPt;
@property (nonatomic, assign) CGFloat deviceCornerR;
@property (nonatomic, assign) BOOL previewVisible;
@property (nonatomic, strong) HKCornerOverlayWindow *windowHost;
@property (nonatomic, weak) id<HKCornerTriggerViewDelegate> triggerDelegate;

- (void)setPullGlowProgress:(CGFloat)progress;
- (void)updateGeometryRx:(CGFloat)rx ry:(CGFloat)ry curvePower:(double)p bottomStrip:(CGFloat)strip deviceCornerR:(CGFloat)devR screen:(CGSize)scr;
@end

@implementation HKCornerTriggerView {
	CAShapeLayer *_shapeMask;
	CAShapeLayer *_arcHint;
	CAShapeLayer *_previewFill;
	CFAbsoluteTime _lastHitLogAt;
}

static CGFloat
ff_device_corner_radius(void)
{
	CGFloat r = 0.0;
	SEL s = sel_registerName("_displayCornerRadius");
	if ([UIScreen.mainScreen respondsToSelector:s]) {
		r = ((CGFloat (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen, s);
	}
	if (!(r >= 24.0 && r <= 96.0)) {
		r = 62.0; /* devicetree.c: island_subtype 2868 (6.9" Xiaomi 17 Pro Max) = 62 pt */
	}
	return r;
}

static void
ff_fill_curve_lut(uint32_t out[17], double p)
{
	double safeP = MAX(p, 0.5);
	double invP = 1.0 / safeP;
	for (int i = 0; i <= 16; i++) {
		double t = (double)i / 16.0;
		double rem = 1.0 - pow(t, safeP);
		if (rem <= 0.0) {
			out[i] = 0u;
		} else {
			uint32_t pm = (uint32_t)llround(pow(rem, invP) * 1000.0);
			out[i] = pm > 1000u ? 1000u : pm;
		}
	}
}

/* Inner curved boundary anchored at bottom corner vertex:
 * (dx / rx)^p + (dy / ry)^p <= 1.0, optionally unioned with a flat bottom-edge band (stripPt). */
static UIBezierPath *
ff_build_corner_region_path(BOOL right, CGFloat rx, CGFloat ry, double p, CGFloat stripPt)
{
	UIBezierPath *path = [UIBezierPath bezierPath];
	CGPoint corner = CGPointMake(right ? rx : 0.0, ry);
	[path moveToPoint:corner];
	[path addLineToPoint:CGPointMake(right ? rx : 0.0, 0.0)];

	const int steps = 28;
	double safeP = MAX(p, 0.5);
	double invP = 1.0 / safeP;
	CGFloat st = MIN(MAX(stripPt, 0.0), ry);
	for (int i = 0; i <= steps; i++) {
		double t = (double)i / (double)steps; /* 0 = top tangent (dx=0, dy=ry), 1 = bottom tangent (dx=rx, dy=0) */
		double theta = (M_PI * 0.5) * (1.0 - t);
		double dx = rx * pow(cos(theta), 2.0 * invP);
		double dy = ry * pow(sin(theta), 2.0 * invP);
		if (st > 0.0 && dy < st) dy = st;
		CGFloat x = right ? (rx - (CGFloat)dx) : (CGFloat)dx;
		CGFloat y = ry - (CGFloat)dy;
		[path addLineToPoint:CGPointMake(x, y)];
	}
	if (st > 0.0) {
		[path addLineToPoint:CGPointMake(right ? 0.0 : rx, ry)];
	}
	[path closePath];
	return path;
}

/* Physical Xiaomi 17 Pro Max super-ellipse corner highlight arc (n = 2.84). */
static UIBezierPath *
ff_build_bezel_arc_path(BOOL right, CGFloat rx, CGFloat ry, CGFloat devR, CGFloat inset, CGFloat scale)
{
	const double n = 2.84;
	const double invN = 1.0 / n;
	CGFloat r = MAX(MIN(devR, MIN(rx, ry)) * scale, 20.0);
	CGFloat cx = right ? (rx - r) : r;
	CGFloat cy = ry - r;
	CGFloat rr = MAX(r - inset, 12.0);
	UIBezierPath *path = [UIBezierPath bezierPath];
	const int steps = 24;
	for (int i = 0; i <= steps; i++) {
		/* Avoid the extreme flat tangent ends so the indicator arc sits cleanly inside the curved corner */
		double t = 0.06 + 0.88 * ((double)i / (double)steps);
		double theta = (M_PI * 0.5) * t;
		double ux = pow(cos(theta), 2.0 * invN);
		double vy = pow(sin(theta), 2.0 * invN);
		CGFloat x = right ? (cx + rr * (CGFloat)ux) : (cx - rr * (CGFloat)ux);
		CGFloat y = cy + rr * (CGFloat)vy;
		if (i == 0) [path moveToPoint:CGPointMake(x, y)];
		else [path addLineToPoint:CGPointMake(x, y)];
	}
	return path;
}

- (instancetype)initWithRightCorner:(BOOL)right rx:(CGFloat)rx ry:(CGFloat)ry curvePower:(double)curvePower deviceCornerR:(CGFloat)devR
{
	self = [super initWithFrame:CGRectMake(0, 0, rx, ry)];
	if (self) {
		_isRightCorner = right;
		_rx = rx;
		_ry = ry;
		_curvePower = curvePower;
		_deviceCornerR = devR;
		/* Neutral mid-gray at 0.012 + hitTestsAsOpaque:YES avoids compositor culling (<0.01),
		 * while _shapeMask clips strictly to the curved R-corner pocket (zero square shadow, zero side strips). */
		self.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.012];
		SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
		if ([self.layer respondsToSelector:hitSel]) {
			((void (*)(id, SEL, BOOL))objc_msgSend)(self.layer, hitSel, YES);
		}

		UIBezierPath *regionPath = ff_build_corner_region_path(right, rx, ry, curvePower, 0.0);
		_shapeMask = [CAShapeLayer layer];
		_shapeMask.frame = self.bounds;
		_shapeMask.path = regionPath.CGPath;
		self.layer.mask = _shapeMask;

		_previewFill = [CAShapeLayer layer];
		_previewFill.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.20].CGColor;
		_previewFill.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.65].CGColor;
		_previewFill.lineWidth = 1.5;
		_previewFill.hidden = YES;
		[self.layer addSublayer:_previewFill];

		_arcHint = [CAShapeLayer layer];
		_arcHint.fillColor = UIColor.clearColor.CGColor;
		_arcHint.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.90].CGColor;
		_arcHint.lineWidth = 3.0;
		_arcHint.lineCap = kCALineCapRound;
		_arcHint.hidden = YES; /* Never show permanent corner indicators; only visible in Settings preview or pull glow */
		[self.layer addSublayer:_arcHint];
		[self updateArcHintPathWithScale:1.0];
	}
	return self;
}

- (void)setPreviewVisible:(BOOL)previewVisible
{
	_previewVisible = previewVisible;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	_previewFill.hidden = !previewVisible;
	_arcHint.hidden = !previewVisible;
	if (previewVisible) {
		[self updateArcHintPathWithScale:1.0];
	}
	[CATransaction commit];
}

- (void)updateGeometryRx:(CGFloat)rx ry:(CGFloat)ry curvePower:(double)p bottomStrip:(CGFloat)strip deviceCornerR:(CGFloat)devR screen:(CGSize)scr
{
	_rx = rx;
	_ry = ry;
	_curvePower = p;
	_bottomStripPt = strip;
	_deviceCornerR = devR;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	self.frame = CGRectMake(_isRightCorner ? (scr.width - rx) : 0.0, scr.height - ry, rx, ry);
	_shapeMask.frame = self.bounds;
	_shapeMask.path = ff_build_corner_region_path(_isRightCorner, rx, ry, p, strip).CGPath;
	[self updateArcHintPathWithScale:1.0];
	[CATransaction commit];
}

- (void)updateArcHintPathWithScale:(CGFloat)s
{
	/* Exact WYSIWYG R-corner region fill + super-ellipse bezel arc matching Xiaomi 17 Pro Max (n=2.84). */
	_previewFill.path = ff_build_corner_region_path(_isRightCorner, _rx, _ry, _curvePower, _bottomStripPt).CGPath;
	_arcHint.path = ff_build_bezel_arc_path(_isRightCorner, _rx, _ry, _deviceCornerR, 3.5, MIN(MAX(s, 0.92), 1.12)).CGPath;
}

- (void)setPullGlowProgress:(CGFloat)progress
{
	CGFloat p = MIN(MAX(progress, 0.0), 1.0);
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	if (_previewVisible) {
		_arcHint.hidden = NO;
		_arcHint.lineWidth = 3.0;
		_arcHint.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.90].CGColor;
		[self updateArcHintPathWithScale:1.0];
	} else {
		_arcHint.hidden = (p <= 0.12);
		_arcHint.lineWidth = 2.5 + 1.5 * p;
		_arcHint.strokeColor = [UIColor colorWithRed:0.20 green:0.56 blue:0.98 alpha:(0.24 + 0.56 * p)].CGColor;
		[self updateArcHintPathWithScale:(1.0 + 0.08 * p)];
	}
	[CATransaction commit];
}

/* Curved R-corner hit test matching _shapeMask and _previewFill 1:1 (no side-edge bar). */
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event
{
	(void)event;
	BOOL inside = NO;
	if (CGRectContainsPoint(self.bounds, point) && _rx > 1.0 && _ry > 1.0) {
		CGFloat dx = _isRightCorner ? (_rx - point.x) : point.x;
		CGFloat dy = _ry - point.y;
		if (dx >= 0.0 && dy >= 0.0) {
			if (_bottomStripPt > 0.0 && dy <= _bottomStripPt) {
				inside = YES;
			} else {
				double norm = pow((double)(dx / _rx), _curvePower) + pow((double)(dy / _ry), _curvePower);
				inside = (norm <= 1.0);
			}
		}
	}
	BOOL accept = NO;
	if (inside) {
		accept = ![self.triggerDelegate respondsToSelector:@selector(cornerViewShouldAcceptTouch:)] ||
		    [self.triggerDelegate cornerViewShouldAcceptTouch:self];
	}
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - _lastHitLogAt >= 1.5) {
		_lastHitLogAt = now;
		hk_freeform_log(@"rcorner pointInside right=%d pt=%.0f,%.0f inside=%d accept=%d",
		    _isRightCorner ? 1 : 0, point.x, point.y, inside ? 1 : 0, accept ? 1 : 0);
	}
	return accept;
}

- (CGPoint)screenPointForTouch:(UITouch *)t
{
	CGPoint p = [t locationInView:self.windowHost];
	CGPoint o = self.windowHost.frame.origin;
	return CGPointMake(p.x + o.x, p.y + o.y);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
	(void)event;
	UITouch *t = touches.anyObject;
	if (t) {
		[self.triggerDelegate cornerView:self beganAtScreenPoint:[self screenPointForTouch:t]];
	}
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
	(void)event;
	UITouch *t = touches.anyObject;
	if (t) {
		[self.triggerDelegate cornerView:self movedToScreenPoint:[self screenPointForTouch:t]];
	}
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
	(void)event;
	UITouch *t = touches.anyObject;
	if (t) {
		[self.triggerDelegate cornerView:self endedAtScreenPoint:[self screenPointForTouch:t] cancelled:NO];
	}
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
	(void)event;
	UITouch *t = touches.anyObject;
	CGPoint pt = t ? [self screenPointForTouch:t] : CGPointZero;
	hk_freeform_log(@"corner touch cancelled right=%d x=%.0f y=%.0f", _isRightCorner ? 1 : 0, pt.x, pt.y);
	[self.triggerDelegate cornerView:self endedAtScreenPoint:pt cancelled:YES];
}
@end

/* ---------- Main Corner + Fan Dock Manager ---------- */

@interface HKFreeformCornerManager () <HKCornerTriggerViewDelegate>
@end

@implementation HKFreeformCornerManager {
	NSDictionary *_prefs;
	BOOL _hidden;
	BOOL _previewVisible;
	HKCornerOverlayWindow *_triggerWin;
	HKCornerTriggerView *_rightTrigger;
	HKCornerTriggerView *_leftTrigger;
	CALayer *_touchDot;
	int _ffedgeFd;
	BOOL _ffedgeReaderStarted;
	BOOL _kernelBlocked;
	int _lastTouchToken;

	BOOL _tracking;
	BOOL _activeRight;
	CGPoint _startPt;
	BOOL _fanOpen;
	BOOL _fanHapticFired;
	BOOL _directArmed;

	HKCornerOverlayWindow *_fanWin;
	UIView *_backdrop;
	UIVisualEffectView *_arcBlurView;
	UILabel *_hoverPill;
	CAShapeLayer *_pullHintLayer;
	NSMutableArray<HKFanSlotItem *> *_slots;
	NSInteger _highlightedIndex;
	NSInteger _lastHighlightedIndex;
	CFAbsoluteTime _lastHighlightLostAt;
	CFAbsoluteTime _fanOpenedAt;
	BOOL _fanTwoRows;
	CGPoint _fanAnchor;
	CGFloat _fanIconSize;
	CGFloat _fanCurR;
	CGFloat _fanInnerR;
	CGFloat _fanOuterR;
	double _fanInnerStartDeg;
	double _fanInnerEndDeg;
	double _fanOuterStartDeg;
	double _fanOuterEndDeg;
	/* r115: third Fan Dock ring (4 + 6 + 8 = 18 slots). */
	BOOL _fanThreeRows;
	CGFloat _fanThirdR;
	double _fanThirdStartDeg;
	double _fanThirdEndDeg;
	BOOL _slotsDirty;
	BOOL _cachedRight;
	BOOL _cachedIncludeCurrent;
	NSDictionary<NSString *, NSString *> *_cachedNames;
	NSMutableDictionary<NSString *, UIImage *> *_cachedIcons;
	NSString *_capturedFrontBundleID;
}

- (NSString *)capturedFrontBundleID
{
	return _capturedFrontBundleID;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_highlightedIndex = -1;
		_lastHighlightedIndex = -1;
		_slots = [NSMutableArray array];
		_cachedIcons = [NSMutableDictionary dictionary];
		_slotsDirty = YES;
		_ffedgeFd = -1;
		_lastTouchToken = -1;
		(void)notify_register_check(HK_FREEFORM_NOTIFY_LAST_TOUCH, &_lastTouchToken);
	}
	return self;
}

- (void)dealloc
{
	if (_ffedgeFd >= 0) {
		close(_ffedgeFd);
		_ffedgeFd = -1;
	}
}

- (HKCornerOverlayWindow *)makeWindowWithFrame:(CGRect)frame levelOffset:(CGFloat)offset
{
	UIWindowScene *scene = [self.delegate freeformActiveWindowScene];
	if (scene == nil) {
		return nil;
	}
	HKCornerOverlayWindow *w = [[HKCornerOverlayWindow alloc] initWithWindowScene:scene];
	w.rootViewController = [HKCornerOverlayRootVC new];
	w.frame = frame;
	w.windowLevel = 845 + offset;
	w.backgroundColor = UIColor.clearColor;
	w.opaque = NO;
	w.rootViewController.view.backgroundColor = UIColor.clearColor;
	return w;
}

- (HKCornerTriggerView *)attachTriggerOnRight:(BOOL)right cornerSize:(CGFloat)sz regionStyle:(NSInteger)style inWindow:(HKCornerOverlayWindow *)win
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat devR = ff_device_corner_radius();
	CGFloat rx = sz;
	CGFloat ry = sz;
	double curveP = 1.35; /* Tight: hugs the Xiaomi 17 Pro Max R-corner arc without poking into tab bars */
	const char *styleName = "tight";
	if (style == HKFreeformCornerRegionStandard) {
		curveP = 2.0;
		styleName = "standard";
	} else if (style == HKFreeformCornerRegionExtended) {
		rx = sz + 8.0;
		ry = sz + 18.0;
		curveP = 2.0;
		styleName = "extended";
	}
	rx = MIN(MAX(rx, 40.0), 96.0);
	ry = MIN(MAX(ry, 40.0), 108.0);
	HKCornerTriggerView *v = [[HKCornerTriggerView alloc] initWithRightCorner:right rx:rx ry:ry curvePower:curveP deviceCornerR:devR];
	CGRect vf = CGRectMake(right ? (scr.width - rx) : 0.0, scr.height - ry, rx, ry);
	v.frame = vf;
	v.autoresizingMask = UIViewAutoresizingNone;
	v.windowHost = win;
	v.triggerDelegate = self;
	v.previewVisible = _previewVisible;
	[win.rootViewController.view addSubview:v];
	hk_freeform_log(@"trigger attached right=%d win=%.0fx%.0f view=%.0f,%.0f %.0fx%.0f (rcorner-%s devR=%.0f p=%.2f)",
	    right ? 1 : 0, win.frame.size.width, win.frame.size.height, v.frame.origin.x, v.frame.origin.y,
	    v.frame.size.width, v.frame.size.height, styleName, devR, curveP);
	return v;
}

- (void)resolveCornerRx:(CGFloat *)rxOut ry:(CGFloat *)ryOut p:(double *)pOut strip:(CGFloat *)stripOut pullDist:(CGFloat *)pullOut
{
	CGFloat fallbackSz = (CGFloat)[_prefs[@"cornerSizePt"] integerValue];
	if (fallbackSz < 36.0) fallbackSz = 62.0;
	NSInteger style = [_prefs[@"cornerRegionStyle"] integerValue];
	double defP = (style == HKFreeformCornerRegionTight) ? 1.35 : 2.0;
	CGFloat defRx = (style == HKFreeformCornerRegionExtended) ? (fallbackSz + 8.0) : fallbackSz;
	CGFloat defRy = (style == HKFreeformCornerRegionExtended) ? (fallbackSz + 18.0) : fallbackSz;

	CGFloat rx = [_prefs[@"cornerWidthPt"] isKindOfClass:[NSNumber class]]
	    ? (CGFloat)[_prefs[@"cornerWidthPt"] integerValue] : defRx;
	CGFloat ry = [_prefs[@"cornerHeightPt"] isKindOfClass:[NSNumber class]]
	    ? (CGFloat)[_prefs[@"cornerHeightPt"] integerValue] : defRy;
	double p = [_prefs[@"cornerCurveP10"] isKindOfClass:[NSNumber class]]
	    ? ((double)[_prefs[@"cornerCurveP10"] integerValue] / 10.0) : defP;
	CGFloat strip = [_prefs[@"cornerBottomStripPt"] isKindOfClass:[NSNumber class]]
	    ? (CGFloat)[_prefs[@"cornerBottomStripPt"] integerValue] : 12.0;
	CGFloat pull = [_prefs[@"cornerPullDistPt"] isKindOfClass:[NSNumber class]]
	    ? (CGFloat)[_prefs[@"cornerPullDistPt"] integerValue] : 16.0;

	*rxOut = MIN(MAX(rx, 36.0), 150.0);
	*ryOut = MIN(MAX(ry, 36.0), 150.0);
	*pOut = MIN(MAX(p, 1.0), 3.0);
	*stripOut = MIN(MAX(strip, 0.0), 36.0);
	*pullOut = MIN(MAX(pull, 8.0), 36.0);
}

static void *
ff_edge_reader_main(void *arg)
{
	HKFreeformCornerManager *mgr = (__bridge HKFreeformCornerManager *)arg;
	pthread_setname_np("hk-ffedge-ui");
	struct hk_ffedge_event batch[16];
	for (;;) {
		int fd = mgr->_ffedgeFd;
		if (fd < 0) break;
		ssize_t n = read(fd, batch, sizeof(batch));
		if (n < 0) {
			if (errno == EINTR) continue;
			if (errno == EAGAIN || errno == EWOULDBLOCK) { usleep(10000); continue; }
			hk_freeform_log(@"ffedge reader stopped errno=%d", errno);
			break;
		}
		if (n == 0) break;
		size_t count = (size_t)n / sizeof(struct hk_ffedge_event);
		if (count == 0) continue;
		NSData *data = [NSData dataWithBytes:batch length:count * sizeof(struct hk_ffedge_event)];
		dispatch_async(dispatch_get_main_queue(), ^{
			[mgr handleKernelEdgeEvents:data];
		});
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		mgr->_ffedgeReaderStarted = NO;
	});
	return NULL;
}

- (void)ensureKernelEdgeOpen
{
	if (_ffedgeFd < 0) {
		int fd = open(HK_FFE_DEVICE, O_RDWR);
		if (fd >= 0) {
			_ffedgeFd = fd;
			hk_freeform_log(@"ffedge: opened %s (fd=%d)", HK_FFE_DEVICE, fd);
		}
	}
	if (_ffedgeFd >= 0 && !_ffedgeReaderStarted) {
		_ffedgeReaderStarted = YES;
		pthread_t th;
		pthread_attr_t attr;
		pthread_attr_init(&attr);
		pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
		if (pthread_create(&th, &attr, ff_edge_reader_main, (__bridge void *)self) != 0) {
			_ffedgeReaderStarted = NO;
		}
		pthread_attr_destroy(&attr);
	}
}

- (void)pushKernelEdgeConfig
{
	if (_ffedgeFd < 0) return;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat rx = 64, ry = 64, strip = 12, pull = 16;
	double p = 1.6;
	[self resolveCornerRx:&rx ry:&ry p:&p strip:&strip pullDist:&pull];

	struct hk_ffedge_config cfg;
	memset(&cfg, 0, sizeof(cfg));
	cfg.version = HK_FFE_ABI_VERSION;
	BOOL enabled = [_prefs[@"enabled"] boolValue] && !_hidden;
	cfg.enabled = enabled ? 1u : 0u;
	cfg.corner_mask = ([_prefs[@"bottomRightTrigger"] boolValue] ? HK_FFE_CORNER_RIGHT : 0u) |
	                  ([_prefs[@"bottomLeftTrigger"] boolValue] ? HK_FFE_CORNER_LEFT : 0u);
	cfg.screen_w_pt = (uint32_t)llround(MAX(scr.width, 240.0));
	cfg.screen_h_pt = (uint32_t)llround(MAX(scr.height, 400.0));
	cfg.rx_pt = (uint32_t)llround(rx);
	cfg.ry_pt = (uint32_t)llround(ry);
	cfg.pull_dist_pt = (uint32_t)llround(pull);
	cfg.bottom_strip_pt = (uint32_t)llround(strip);
	cfg.pending_timeout_ms = 180u;
	ff_fill_curve_lut(cfg.curve_lut, p);
	if (ioctl(_ffedgeFd, HK_FFE_IOC_SET_CONFIG, &cfg) != 0) {
		hk_freeform_log(@"ffedge: SET_CONFIG failed errno=%d", errno);
	} else {
		hk_freeform_log(@"ffedge cfg: on=%u mask=%u scr=%ux%u rx=%u ry=%u strip=%u pull=%u p=%.2f",
		    cfg.enabled, cfg.corner_mask, cfg.screen_w_pt, cfg.screen_h_pt,
		    cfg.rx_pt, cfg.ry_pt, cfg.bottom_strip_pt, cfg.pull_dist_pt, p);
	}
}

- (void)updateKernelContextBlocked:(BOOL)blocked
{
	_kernelBlocked = blocked;
	if (_ffedgeFd < 0) return;
	struct hk_ffedge_context ctx;
	memset(&ctx, 0, sizeof(ctx));
	ctx.version = HK_FFE_ABI_VERSION;
	if (blocked) ctx.flags |= HK_FFE_CTX_BLOCKED;
	if (_previewVisible) ctx.flags |= HK_FFE_CTX_PREVIEW;
	(void)ioctl(_ffedgeFd, HK_FFE_IOC_SET_CONTEXT, &ctx);
}

- (void)handleKernelEdgeEvents:(NSData *)data
{
	const struct hk_ffedge_event *evts = (const struct hk_ffedge_event *)data.bytes;
	size_t count = data.length / sizeof(struct hk_ffedge_event);
	for (size_t i = 0; i < count; i++) {
		const struct hk_ffedge_event *ev = &evts[i];
		CGPoint pt = CGPointMake((CGFloat)ev->x_pt_x10 / 10.0, (CGFloat)ev->y_pt_x10 / 10.0);
		CGPoint spt = CGPointMake((CGFloat)ev->start_x_pt_x10 / 10.0, (CGFloat)ev->start_y_pt_x10 / 10.0);
		BOOL right = (ev->is_right != 0);
		if (ev->kind == HK_FFE_EVT_HOME_BAR_SWIPE) {
			if ([self.delegate respondsToSelector:@selector(freeformCornerDidDetectHomeBarSwipe)]) {
				[self.delegate freeformCornerDidDetectHomeBarSwipe];
			}
			continue;
		}
		if (ev->kind == HK_FFE_EVT_PEEK_DOWN) {
			if (_previewVisible && _lastTouchToken >= 0) {
				uint32_t ix = (uint32_t)MIN(MAX(llround(pt.x), 0), 65535);
				uint32_t iy = (uint32_t)MIN(MAX(llround(pt.y), 0), 65535);
				(void)notify_set_state(_lastTouchToken, ((uint64_t)ix << 16) | (uint64_t)iy);
				notify_post(HK_FREEFORM_NOTIFY_LAST_TOUCH);
			}
			if (_previewVisible && _touchDot) {
				[CATransaction begin];
				[CATransaction setDisableActions:YES];
				_touchDot.position = pt;
				_touchDot.hidden = NO;
				_touchDot.opacity = 1.0f;
				[CATransaction commit];
				CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
				fade.fromValue = @1.0;
				fade.toValue = @0.0;
				fade.duration = 0.75;
				fade.fillMode = kCAFillModeForwards;
				fade.removedOnCompletion = NO;
				[_touchDot addAnimation:fade forKey:@"fade"];
			}
			continue;
		}
		HKCornerTriggerView *v = right ? _rightTrigger : _leftTrigger;
		if (ev->kind == HK_FFE_EVT_BEGIN) {
			if ([self.delegate respondsToSelector:@selector(freeformCornerShouldAcceptTouch)] &&
			    ![self.delegate freeformCornerShouldAcceptTouch]) {
				_tracking = NO;
				continue;
			}
			_tracking = YES;
			_activeRight = right;
			_startPt = spt;
			_fanOpen = NO;
			_fanHapticFired = NO;
			_directArmed = NO;
			_highlightedIndex = -1;
			_lastHighlightedIndex = -1;
			_lastHighlightLostAt = 0.0;
			/* r100: snapshot foreground app BEFORE Fan Dock appears (prevents SpringBoard/nil race). */
			_capturedFrontBundleID = [self.delegate respondsToSelector:@selector(freeformFrontmostBundleID)]
			    ? [[self.delegate freeformFrontmostBundleID] copy] : nil;
			hk_freeform_log(@"ffedge BEGIN right=%d x=%.0f y=%.0f front=%@",
			    right ? 1 : 0, spt.x, spt.y, _capturedFrontBundleID ?: @"nil");
		} else if (ev->kind == HK_FFE_EVT_MOVE) {
			[self cornerView:v movedToScreenPoint:pt];
		} else if (ev->kind == HK_FFE_EVT_END || ev->kind == HK_FFE_EVT_CANCEL) {
			[self cornerView:v endedAtScreenPoint:pt cancelled:(ev->kind == HK_FFE_EVT_CANCEL)];
		}
	}
}

- (void)setPreviewVisible:(BOOL)visible
{
	_previewVisible = visible;
	_rightTrigger.previewVisible = visible;
	_leftTrigger.previewVisible = visible;
	if (!visible && _touchDot) {
		_touchDot.hidden = YES;
	}
	[self updateKernelContextBlocked:_kernelBlocked];
	hk_freeform_log(@"trigger preview=%d", visible ? 1 : 0);
}

- (void)prewarmFanAssetsAsync
{
	NSArray<NSString *> *configured = [_prefs[@"fanApps"] isKindOfClass:[NSArray class]]
	    ? [_prefs[@"fanApps"] copy] : hk_freeform_default_fan_apps();
	__weak HKFreeformCornerManager *me = self;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		NSDictionary<NSString *, NSString *> *names = ff_installed_app_names();
		NSMutableDictionary<NSString *, UIImage *> *icons = [NSMutableDictionary dictionary];
		for (NSString *bid in configured) {
			if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
			/* r115: shortcut entries have no app icon; use an SF Symbol at layout time. */
			if ([bid hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]) continue;
			UIImage *img = ff_app_icon(bid);
			if (img) icons[bid] = img;
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			HKFreeformCornerManager *s = me;
			if (!s) return;
			s->_cachedNames = names;
			[s->_cachedIcons addEntriesFromDictionary:icons];
			s->_slotsDirty = YES;
		});
	});
}

- (void)removeAllTriggers
{
	if (_rightTrigger) { _rightTrigger.windowHost = nil; [_rightTrigger removeFromSuperview]; _rightTrigger = nil; }
	if (_leftTrigger)  { _leftTrigger.windowHost = nil;  [_leftTrigger removeFromSuperview];  _leftTrigger = nil; }
	if (_triggerWin)   { _triggerWin.hidden = YES; _triggerWin = nil; }
}

- (void)applyPrefs:(NSDictionary *)prefs hidden:(BOOL)hidden
{
	_prefs = [prefs copy] ?: hk_freeform_load_prefs();
	_hidden = hidden;

	BOOL enabled = [_prefs[@"enabled"] boolValue];
	BOOL wantRight = enabled && !hidden && [_prefs[@"bottomRightTrigger"] boolValue];
	BOOL wantLeft  = enabled && !hidden && [_prefs[@"bottomLeftTrigger"] boolValue];
	CGFloat rx = 64, ry = 64, strip = 12, pull = 16;
	double p = 1.6;
	[self resolveCornerRx:&rx ry:&ry p:&p strip:&strip pullDist:&pull];
	CGFloat devR = ff_device_corner_radius();
	CGSize scr = UIScreen.mainScreen.bounds.size;

	_slotsDirty = YES;
	if (hidden || !enabled) {
		[self dismissFanDockAnimated:NO];
	}

	[self ensureKernelEdgeOpen];
	[self pushKernelEdgeConfig];
	[self updateKernelContextBlocked:_kernelBlocked];
	BOOL kernelOwnsInput = (_ffedgeFd >= 0);

	if (wantRight || wantLeft) {
		CGRect full = CGRectMake(0.0, 0.0, scr.width, scr.height);
		if (!_triggerWin) {
			_triggerWin = [self makeWindowWithFrame:full levelOffset:0];
			if (_triggerWin != nil) {
				_triggerWin.rootViewController.view.frame = _triggerWin.bounds;
				_touchDot = [CALayer layer];
				_touchDot.bounds = CGRectMake(0, 0, 14, 14);
				_touchDot.cornerRadius = 7.0;
				_touchDot.borderWidth = 2.0;
				_touchDot.borderColor = UIColor.systemCyanColor.CGColor;
				_touchDot.backgroundColor = [UIColor colorWithRed:0.18 green:0.78 blue:1.0 alpha:0.35].CGColor;
				_touchDot.hidden = YES;
				[_triggerWin.rootViewController.view.layer addSublayer:_touchDot];
			}
		}
		if (_triggerWin != nil) {
			if (wantRight) {
				if (!_rightTrigger) {
					_rightTrigger = [self attachTriggerOnRight:YES cornerSize:rx regionStyle:0 inWindow:_triggerWin];
				}
				[_rightTrigger updateGeometryRx:rx ry:ry curvePower:p bottomStrip:strip deviceCornerR:devR screen:scr];
				_rightTrigger.previewVisible = _previewVisible;
				_rightTrigger.userInteractionEnabled = !kernelOwnsInput;
			} else if (_rightTrigger) {
				_rightTrigger.windowHost = nil; [_rightTrigger removeFromSuperview]; _rightTrigger = nil;
			}
			if (wantLeft) {
				if (!_leftTrigger) {
					_leftTrigger = [self attachTriggerOnRight:NO cornerSize:rx regionStyle:0 inWindow:_triggerWin];
				}
				[_leftTrigger updateGeometryRx:rx ry:ry curvePower:p bottomStrip:strip deviceCornerR:devR screen:scr];
				_leftTrigger.previewVisible = _previewVisible;
				_leftTrigger.userInteractionEnabled = !kernelOwnsInput;
			} else if (_leftTrigger) {
				_leftTrigger.windowHost = nil; [_leftTrigger removeFromSuperview]; _leftTrigger = nil;
			}
			if (_touchDot) [_triggerWin.rootViewController.view.layer addSublayer:_touchDot];
			_triggerWin.hidden = NO;
			_triggerWin.frame = full;
		}
		[self prewarmFanAssetsAsync];
	} else {
		[self removeAllTriggers];
	}
	if (enabled && !hidden) {
		hk_freeform_log(@"triggers ready: right=%d left=%d rx=%.0f ry=%.0f strip=%.0f p=%.2f pull=%.0f kernel=%d",
		    _rightTrigger != nil, _leftTrigger != nil, rx, ry, strip, p, pull, kernelOwnsInput ? 1 : 0);
	}
}

- (void)teardown
{
	[self dismissFanDockAnimated:NO];
	[self removeAllTriggers];
}

/* ---------- Gesture State Machine ---------- */

- (BOOL)cornerViewShouldAcceptTouch:(HKCornerTriggerView *)view
{
	(void)view;
	if ([self.delegate respondsToSelector:@selector(freeformCornerShouldAcceptTouch)]) {
		return [self.delegate freeformCornerShouldAcceptTouch];
	}
	return YES;
}

- (void)cornerView:(HKCornerTriggerView *)view beganAtScreenPoint:(CGPoint)pt
{
	/* H1: pointInside: already gates this; keep the guard for a touch that began before a state change */
	if ([self.delegate respondsToSelector:@selector(freeformCornerShouldAcceptTouch)] &&
	    ![self.delegate freeformCornerShouldAcceptTouch]) {
		_tracking = NO;
		return;
	}
	_tracking = YES;
	_activeRight = view.isRightCorner;
	_startPt = pt;
	_fanOpen = NO;
	_fanHapticFired = NO;
	_directArmed = NO;
	_highlightedIndex = -1;
	_lastHighlightedIndex = -1;
	_lastHighlightLostAt = 0.0;
	_capturedFrontBundleID = [self.delegate respondsToSelector:@selector(freeformFrontmostBundleID)]
	    ? [[self.delegate freeformFrontmostBundleID] copy] : nil;
	[view setPullGlowProgress:0.25];
	hk_freeform_log(@"corner touch began right=%d x=%.0f y=%.0f mode=%ld",
	    _activeRight ? 1 : 0, pt.x, pt.y, (long)[_prefs[@"triggerMode"] integerValue]);
}

- (void)cornerView:(HKCornerTriggerView *)view movedToScreenPoint:(CGPoint)pt
{
	if (!_tracking) {
		return;
	}
	CGFloat inward = _activeRight ? (_startPt.x - pt.x) : (pt.x - _startPt.x);
	CGFloat upward = _startPt.y - pt.y;
	CGFloat dist = hypot(inward, upward);

	NSInteger mode = [_prefs[@"triggerMode"] integerValue];

	CGFloat rx = 64, ry = 64, strip = 12, pull = 16;
	double p = 1.6;
	[self resolveCornerRx:&rx ry:&ry p:&p strip:&strip pullDist:&pull];
	if (!_fanOpen) {
		if (inward > 3.0 && upward > 3.0) {
			[view setPullGlowProgress:MIN(dist / MAX(pull, 8.0), 1.0)];
		}
		if (inward > 4.0 && upward > 4.0 && dist >= pull) {
			double angleDeg = atan2(upward, inward) * (180.0 / M_PI);
			if (angleDeg >= 15.0 && angleDeg <= 84.0) {
				if (mode == HKFreeformTriggerCurrentApp) {
					if (!_directArmed && dist >= 36.0) {
						_directArmed = YES;
						[self.delegate freeformFireHapticSelection:YES];
						[self showDirectPullFeedbackAtPoint:pt armed:YES];
					} else {
						[self showDirectPullFeedbackAtPoint:pt armed:_directArmed];
					}
				} else {
					if (!_fanHapticFired) {
						_fanHapticFired = YES;
						[self.delegate freeformFireHapticSelection:YES];
					}
					[view setPullGlowProgress:0.0];
					hk_freeform_log(@"Fan Dock opened right=%d angle=%.0f dist=%.0f",
					    _activeRight ? 1 : 0, angleDeg, dist);
					/* r100: locked to Hybrid mode (always include Current App floating window action). */
					[self openFanDockFromRight:_activeRight includeCurrent:YES];
					[self updateFanHoverAtScreenPoint:pt];
				}
			}
		}
		return;
	}

	[self updateFanHoverAtScreenPoint:pt];
}

- (void)cornerView:(HKCornerTriggerView *)view endedAtScreenPoint:(CGPoint)pt cancelled:(BOOL)cancelled
{
	[view setPullGlowProgress:0.0];
	if (!_tracking) {
		return;
	}
	_tracking = NO;

	NSInteger mode = [_prefs[@"triggerMode"] integerValue];
	if (mode == HKFreeformTriggerCurrentApp) {
		BOOL fire = (!cancelled && _directArmed);
		[self dismissFanDockAnimated:YES];
		if (fire) {
			[self.delegate freeformCornerDidRequestFloatCurrentAppFromRightCorner:_activeRight];
		}
		return;
	}

	if (!_fanOpen) {
		return;
	}
	if (cancelled) {
		[self dismissFanDockAnimated:YES];
		return;
	}

	if (_highlightedIndex >= 0 && (NSUInteger)_highlightedIndex < _slots.count) {
		HKFanSlotItem *item = _slots[(NSUInteger)_highlightedIndex];
		[self dismissFanDockAnimated:YES];
		if (item.isCurrentAppAction) {
			[self.delegate freeformCornerDidRequestFloatCurrentAppFromRightCorner:_activeRight];
		} else if (item.bundleID.length > 0) {
			[self.delegate freeformCornerDidSelectBundleID:item.bundleID fromRightCorner:_activeRight];
		}
		return;
	}

	/* r97: 90ms lift-drift grace — if thumb slipped slightly off a slot right on touch-up, still launch it. */
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (_lastHighlightedIndex >= 0 && (NSUInteger)_lastHighlightedIndex < _slots.count &&
	    (now - _lastHighlightLostAt) <= 0.09) {
		HKFanSlotItem *item = _slots[(NSUInteger)_lastHighlightedIndex];
		if (hypot(pt.x - item.targetCenter.x, pt.y - item.targetCenter.y) <= 64.0) {
			hk_freeform_log(@"Fan Dock lift-grace selected %@ (dt=%.0fms)",
			    item.isCurrentAppAction ? @"current" : item.bundleID, (now - _lastHighlightLostAt) * 1000.0);
			[self dismissFanDockAnimated:YES];
			if (item.isCurrentAppAction) {
				[self.delegate freeformCornerDidRequestFloatCurrentAppFromRightCorner:_activeRight];
			} else if (item.bundleID.length > 0) {
				[self.delegate freeformCornerDidSelectBundleID:item.bundleID fromRightCorner:_activeRight];
			}
			return;
		}
	}

	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat u = MIN(scr.width, scr.height) / 400.0;
	CGFloat inward = _activeRight ? (_fanAnchor.x - pt.x) : (pt.x - _fanAnchor.x);
	CGFloat upward = _fanAnchor.y - pt.y;
	CGFloat r = hypot(MAX(inward, 0.0), MAX(upward, 0.0));
	/* r97: quick short swipe released near the corner keeps the Fan Dock open for easy tapping. */
	if ((now - _fanOpenedAt) <= 0.38 && r < 48.0 * u) {
		_arcBlurView.alpha = 1.0;
		_hoverPill.text = ff_is_chinese() ? @"点选应用 · 点空白处关闭" : @"Tap an app · Tap outside to close";
		[self layoutHoverPillForScreen:scr];
		hk_freeform_log(@"Fan Dock short-swipe stay-open (dt=%.0fms r=%.0f)", (now - _fanOpenedAt) * 1000.0, r);
		return;
	}

	CGPoint anchor = CGPointMake(_activeRight ? scr.width : 0.0, scr.height);
	CGFloat anchorDist = hypot(pt.x - anchor.x, pt.y - anchor.y);
	hk_freeform_log(@"Fan Dock released off-slot dist=%.0f r=%.0f -> closing", anchorDist, r);
	[self dismissFanDockAnimated:YES];
}

/* ---------- Direct Current-App Pull Feedback ---------- */

- (void)showDirectPullFeedbackAtPoint:(CGPoint)pt armed:(BOOL)armed
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	if (_fanWin == nil) {
		_fanWin = [self makeWindowWithFrame:(CGRect){ CGPointZero, scr } levelOffset:2];
		if (_fanWin == nil) return;
		_fanWin.userInteractionEnabled = NO;
		_pullHintLayer = [CAShapeLayer layer];
		_pullHintLayer.lineWidth = 3.0;
		_pullHintLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.16].CGColor;
		_pullHintLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.85].CGColor;
		[_fanWin.rootViewController.view.layer addSublayer:_pullHintLayer];

		_hoverPill = [self makeHoverPill];
		_hoverPill.text = ff_is_chinese() ? @"松手将当前应用变为小窗" : @"Release to Float Current App";
		[_hoverPill sizeToFit];
		_hoverPill.frame = CGRectMake((scr.width - (_hoverPill.bounds.size.width + 28)) / 2,
		    scr.height * 0.56, _hoverPill.bounds.size.width + 28, 34);
		[_fanWin.rootViewController.view addSubview:_hoverPill];
		_fanWin.hidden = NO;
	}
	CGFloat prog = MIN(MAX(hypot(pt.x - _startPt.x, pt.y - _startPt.y) / 90.0, 0.25), 1.0);
	CGFloat w = scr.width * (0.48 + 0.16 * prog);
	CGFloat h = w * 1.48;
	CGRect preview = CGRectMake((scr.width - w) / 2, (scr.height - h) / 2, w, h);
	_pullHintLayer.path = [UIBezierPath bezierPathWithRoundedRect:preview cornerRadius:22.0].CGPath;
	_pullHintLayer.strokeColor = (armed
	    ? [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.95]
	    : [UIColor colorWithWhite:1.0 alpha:0.55]).CGColor;
	_hoverPill.alpha = 0.0; /* r115: fan dock hint pill removed per user request */
}

/* ---------- Flyme Frosted Radial Fan Dock UI ---------- */

- (UILabel *)makeHoverPill
{
	UILabel *l = [UILabel new];
	l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
	l.textAlignment = NSTextAlignmentCenter;
	l.textColor = ff_dyn_color(UIColor.labelColor, UIColor.whiteColor);
	l.backgroundColor = ff_dyn_color([UIColor colorWithWhite:0.98 alpha:0.92], [UIColor colorWithWhite:0.16 alpha:0.92]);
	l.layer.cornerRadius = 17.0;
	l.layer.cornerCurve = kCACornerCurveContinuous;
	l.clipsToBounds = YES;
	return l;
}

- (void)openFanDockFromRight:(BOOL)right includeCurrent:(BOOL)includeCurrent
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat u = MIN(scr.width, scr.height) / 400.0;

	/* r94: reuse _fanWin and only rebuild slots when prefs/corner changed (fast launch). */
	BOOL needRebuild = (_fanWin == nil || _pullHintLayer != nil || _slotsDirty ||
	    _cachedRight != right || _cachedIncludeCurrent != includeCurrent);
	if (_pullHintLayer != nil) {
		[_pullHintLayer removeFromSuperlayer];
		_pullHintLayer = nil;
	}
	if (_fanWin == nil) {
		_fanWin = [self makeWindowWithFrame:(CGRect){ CGPointZero, scr } levelOffset:3];
		if (_fanWin == nil) {
			_fanOpen = NO;
			return;
		}
		UIView *root = _fanWin.rootViewController.view;
		UIControl *bg = [[UIControl alloc] initWithFrame:root.bounds];
		bg.backgroundColor = [UIColor colorWithWhite:0 alpha:0.18]; /* r116: lighter now that arc blur is gone */
		bg.alpha = 0.0;
		[bg addTarget:self action:@selector(backdropTapped) forControlEvents:UIControlEventTouchDown];
		[root addSubview:bg];
		_backdrop = bg;

		/* r116: no arc backdrop blur behind the Fan Dock; keep the ivar as nil so
		 * the existing alpha assignments below stay harmless no-ops. */
		_arcBlurView = nil;

		_hoverPill = [self makeHoverPill];
		_hoverPill.alpha = 0.0;
		[root addSubview:_hoverPill];
		needRebuild = YES;
	}

	UIView *root = _fanWin.rootViewController.view;
	CGPoint anchor = CGPointMake(right ? (scr.width - 14.0 * u) : 14.0 * u, scr.height - 18.0 * u);
	CGFloat prefIcon = (CGFloat)[_prefs[@"fanIconSizePt"] integerValue];
	if (prefIcon < 30.0) prefIcon = 40.0;
	CGFloat iconSize = MIN(MAX(prefIcon, 32.0), 52.0);
	/* r116: widen 3-ring radii & radial step so 4+6+8 slots never touch even at 52pt. */
	CGFloat rInner = MAX(134.0 * u, iconSize * 3.10);
	CGFloat dr = (iconSize >= 44.0) ? (iconSize + 20.0 * u) : (iconSize + 22.0 * u);
	CGFloat rOuter = rInner + dr;
	CGFloat rThird = rOuter + dr;
	CGFloat curR = MAX(72.0 * u, rInner - iconSize - 16.0 * u);
	_fanAnchor = anchor;
	_fanIconSize = iconSize;
	_fanInnerR = rInner;
	_fanOuterR = rOuter;
	_fanThirdR = rThird;
	_fanCurR = curR;

	if (needRebuild) {
		for (HKFanSlotItem *old in _slots) {
			[old.view removeFromSuperview];
		}
		[_slots removeAllObjects];

		NSDictionary<NSString *, NSString *> *names = _cachedNames ?: @{};
		NSArray<NSString *> *configured = [_prefs[@"fanApps"] isKindOfClass:[NSArray class]]
		    ? _prefs[@"fanApps"] : hk_freeform_default_fan_apps();
		NSMutableArray<NSString *> *apps = [NSMutableArray array];
		for (NSString *bid in configured) {
			if ([bid isKindOfClass:[NSString class]] && bid.length > 0 && apps.count < HK_FREEFORM_MAX_FAN_APPS) {
				[apps addObject:bid];
			}
		}
		if (apps.count == 0) {
			[apps addObjectsFromArray:hk_freeform_default_fan_apps()];
		}

		NSUInteger count = apps.count;
		/* r115: 1 row <=5, 2 rows 6..11, 3 rows 12..18 (4 + 6 + 8 = 18). */
		BOOL twoRows = (count > 5);
		BOOL threeRows = (count > 11);
		_fanTwoRows = twoRows;
		_fanThreeRows = threeRows;
		_fanInnerStartDeg = 90.0; _fanInnerEndDeg = 0.0;
		_fanOuterStartDeg = 90.0; _fanOuterEndDeg = 0.0;
		_fanThirdStartDeg = 90.0; _fanThirdEndDeg = 0.0;
		NSUInteger ringCnt[3] = { 0, 0, 0 };
		if (threeRows) {
			ringCnt[0] = 4;
			ringCnt[1] = 6;
			ringCnt[2] = MIN(count - 10, (NSUInteger)8);
		} else if (twoRows) {
			ringCnt[0] = MIN(MAX((NSUInteger)3, count / 2), (NSUInteger)4);
			ringCnt[1] = count - ringCnt[0];
		} else {
			ringCnt[0] = count;
		}

		/* r116: arc backdrop removed (was CAShapeLayer mask on _arcBlurView). */
		hk_freeform_log(@"r116-fan-wide-nobg count=%lu r=%.0f/%.0f/%.0f icon=%.0f",
		    (unsigned long)count, rInner, rOuter, rThird, iconSize);

		for (NSUInteger i = 0; i < count; i++) {
			NSString *bid = apps[i];
			/* r115: generic 3-ring placement; each ring gets a slightly wider arc so the
			 * staggered fan reads as three clean rows instead of a crowded two-row blob. */
			NSUInteger ring = 0, rowIdx = i, rowCnt = ringCnt[0];
			if (rowIdx >= ringCnt[0]) { ring = 1; rowIdx -= ringCnt[0]; rowCnt = ringCnt[1]; }
			if (ring == 1 && rowIdx >= ringCnt[1]) { ring = 2; rowIdx -= ringCnt[1]; rowCnt = ringCnt[2]; }
			CGFloat radius = (ring == 0) ? rInner : ((ring == 1) ? rOuter : rThird);
		/* r115 cross-review: outer rings must NOT narrow the arc (ring*2.0 shrank it by
		 * 4 deg per ring and made 8 slots physically overlap at 52pt icon size). */
		/* r116: wider angular span for the enlarged rings. */
		CGFloat span = (rowCnt <= 3) ? 50.0 : (rowCnt <= 4 ? 66.0 : (rowCnt <= 6 ? 76.0 : 80.0));
		CGFloat startDeg = 45.5 - span * 0.5;
		CGFloat endDeg   = 45.5 + span * 0.5;
			if (ring == 0) {
				_fanInnerStartDeg = MIN(_fanInnerStartDeg, startDeg);
				_fanInnerEndDeg = MAX(_fanInnerEndDeg, endDeg);
			} else if (ring == 1) {
				_fanOuterStartDeg = MIN(_fanOuterStartDeg, startDeg);
				_fanOuterEndDeg = MAX(_fanOuterEndDeg, endDeg);
			} else {
				_fanThirdStartDeg = MIN(_fanThirdStartDeg, startDeg);
				_fanThirdEndDeg = MAX(_fanThirdEndDeg, endDeg);
			}
			double t = (rowCnt <= 1) ? 0.5 : ((double)rowIdx / (double)(rowCnt - 1));
			double deg = startDeg + t * (endDeg - startDeg);
			double rad = deg * (M_PI / 180.0);
			CGFloat cx = right ? (anchor.x - radius * (CGFloat)cos(rad)) : (anchor.x + radius * (CGFloat)cos(rad));
			CGFloat cy = anchor.y - radius * (CGFloat)sin(rad);

			UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
			btn.frame = CGRectMake(0, 0, iconSize, iconSize);
			btn.center = anchor;
			btn.layer.cornerRadius = iconSize * 0.24;
			btn.layer.cornerCurve = kCACornerCurveContinuous;
			btn.clipsToBounds = YES;
			btn.backgroundColor = ff_dyn_color([UIColor colorWithWhite:0.94 alpha:1], [UIColor colorWithWhite:0.22 alpha:1]);
			/* r115: a prefixed entry is a URL-scheme shortcut, not a bundle ID. */
			NSDictionary *sc = [bid hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]
			    ? hk_freeform_shortcut_items()[bid] : nil;
			UIImage *ico = sc ? nil : (_cachedIcons[bid] ?: ff_app_icon(bid));
			if (sc) {
				UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
				    configurationWithPointSize:iconSize * 0.46 weight:UIImageSymbolWeightSemibold];
				[btn setImage:[UIImage systemImageNamed:(sc[@"symbol"] ?: @"link")
				    withConfiguration:cfg] forState:UIControlStateNormal];
				btn.tintColor = UIColor.systemBlueColor;
			} else if (ico) {
				_cachedIcons[bid] = ico;
				[btn setBackgroundImage:ico forState:UIControlStateNormal];
			} else {
				[btn setImage:[UIImage systemImageNamed:@"app.fill"] forState:UIControlStateNormal];
				btn.tintColor = UIColor.systemBlueColor;
			}

			HKFanSlotItem *slot = [HKFanSlotItem new];
			slot.bundleID = bid;
			slot.title = sc ? (ff_is_chinese() ? (sc[@"zh"] ?: bid) : (sc[@"en"] ?: bid))
			                : (names[bid] ?: bid.pathExtension ?: bid);
			slot.targetCenter = CGPointMake(cx, cy);
			slot.slotAngleDeg = deg;
			slot.ringKind = (int)(ring + 1); /* r115: 1 / 2 / 3 */
			slot.view = btn;

			NSUInteger idx = _slots.count;
			__weak HKFreeformCornerManager *me = self;
			[btn addAction:[UIAction actionWithHandler:^(UIAction *a) {
				(void)a;
				[me activateSlotAtIndex:(NSInteger)idx];
			}] forControlEvents:UIControlEventTouchUpInside];

			[_slots addObject:slot];
			[root addSubview:btn];
		}

		if (includeCurrent) {
			CGFloat curSize = MIN(MAX(iconSize * 0.90, 32.0), 42.0);
			CGFloat curR = _fanCurR; /* r116: keep polar snap and current-app slot consistent */
			double rad = 45.0 * (M_PI / 180.0);
			CGFloat cx = right ? (anchor.x - curR * (CGFloat)cos(rad)) : (anchor.x + curR * (CGFloat)cos(rad));
			CGFloat cy = anchor.y - curR * (CGFloat)sin(rad);

			UIButton *curBtn = [UIButton buttonWithType:UIButtonTypeCustom];
			curBtn.frame = CGRectMake(0, 0, curSize, curSize);
			curBtn.center = anchor;
			curBtn.layer.cornerRadius = curSize * 0.5;
			curBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.95];
			curBtn.tintColor = UIColor.whiteColor;
			UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:curSize * 0.42 weight:UIImageSymbolWeightSemibold];
			[curBtn setImage:[UIImage systemImageNamed:@"pip.enter" withConfiguration:cfg] forState:UIControlStateNormal];

			HKFanSlotItem *slot = [HKFanSlotItem new];
			slot.isCurrentAppAction = YES;
			slot.title = ff_is_chinese() ? @"当前应用小窗" : @"Float Current App";
			slot.targetCenter = CGPointMake(cx, cy);
			slot.slotAngleDeg = 45.0;
			slot.ringKind = 0;
			slot.view = curBtn;

			NSUInteger idx = _slots.count;
			__weak HKFreeformCornerManager *me = self;
			[curBtn addAction:[UIAction actionWithHandler:^(UIAction *a) {
				(void)a;
				[me activateSlotAtIndex:(NSInteger)idx];
			}] forControlEvents:UIControlEventTouchUpInside];

			[_slots addObject:slot];
			[root addSubview:curBtn];
		}

		[root bringSubviewToFront:_hoverPill];
		_slotsDirty = NO;
		_cachedRight = right;
		_cachedIncludeCurrent = includeCurrent;
	}

	/* Reset positions to anchor & show cleanly */
	_fanOpen = YES;
	_fanOpenedAt = CFAbsoluteTimeGetCurrent();
	_highlightedIndex = -1;
	_lastHighlightedIndex = -1;
	_lastHighlightLostAt = 0.0;
	_hoverPill.text = ff_is_chinese() ? @"滑到应用松手打开 · 空白处松手关闭" : @"Slide to an app & release (release elsewhere to close)";
	[self layoutHoverPillForScreen:scr];
	_fanWin.userInteractionEnabled = YES;
	_fanWin.alpha = 1.0;
	_backdrop.alpha = 0.0;
	_arcBlurView.alpha = 0.0;
	_hoverPill.alpha = 0.0;
	for (HKFanSlotItem *s in _slots) {
		s.view.center = anchor;
		s.view.alpha = 0.0;
		s.view.transform = CGAffineTransformMakeScale(0.32, 0.32);
		s.view.layer.borderWidth = 0.0;
		s.view.layer.borderColor = nil;
	}
	_fanWin.hidden = NO;

	[UIView animateWithDuration:0.18 animations:^{
		self->_backdrop.alpha = 1.0;
		self->_arcBlurView.alpha = 1.0;
		self->_hoverPill.alpha = 0.0; /* r115: no fan dock hint pill */
	}];

	/* Fast staggered radial spring fan-out */
	for (NSUInteger i = 0; i < _slots.count; i++) {
		HKFanSlotItem *s = _slots[i];
		NSTimeInterval delay = 0.006 * (double)i;
		[UIView animateWithDuration:0.22 delay:delay usingSpringWithDamping:0.80 initialSpringVelocity:0.55
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			s.view.center = s.targetCenter;
			s.view.alpha = 1.0;
			s.view.transform = CGAffineTransformIdentity;
		} completion:nil];
	}
}

- (void)layoutHoverPillForScreen:(CGSize)scr
{
	[_hoverPill sizeToFit];
	CGFloat pw = MIN(_hoverPill.bounds.size.width + 28.0, scr.width - 40.0);
	_hoverPill.frame = CGRectMake((scr.width - pw) / 2.0, scr.height - 268.0, pw, 34.0);
}

- (void)updateFanHoverAtScreenPoint:(CGPoint)pt
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat u = MIN(scr.width, scr.height) / 400.0;
	CGFloat iconSize = (_fanIconSize >= 30.0) ? _fanIconSize : 40.0;
	CGFloat inward = _activeRight ? (_fanAnchor.x - pt.x) : (pt.x - _fanAnchor.x);
	CGFloat upward = _fanAnchor.y - pt.y;
	CGFloat r = hypot(MAX(inward, 0.0), MAX(upward, 0.0));
	double deg = atan2(MAX(upward, 0.0), MAX(inward, 0.001)) * (180.0 / M_PI);

	/* r97: seamless polar ring-sector snap (eliminates dead zones between curR/rInner/rOuter). */
	NSInteger bestIdx = -1;
	if (inward >= -6.0 && upward >= -6.0 && r >= 42.0 * u) {
		CGFloat innerMin = _cachedIncludeCurrent ? ((_fanCurR + _fanInnerR) * 0.5) : (42.0 * u);
		CGFloat mid12 = (_fanInnerR + _fanOuterR) * 0.5;
		CGFloat mid23 = (_fanOuterR + _fanThirdR) * 0.5;
		CGFloat innerMax = _fanTwoRows ? mid12 : (_fanInnerR + 68.0 * u);
		CGFloat outerMax = _fanThreeRows ? mid23 : (_fanOuterR + 64.0 * u);
		CGFloat thirdMax = _fanThirdR + 70.0 * u;
		NSInteger wantRing = -1;
		CGFloat distCap = MAX(iconSize * 1.55, 64.0); /* r116: match enlarged ring radii */
		double aMin = 12.0, aMax = 78.0;
		if (_cachedIncludeCurrent && r < innerMin) {
			wantRing = 0;
			aMin = 14.0; aMax = 76.0;
		} else if (r <= innerMax) {
			wantRing = 1;
			aMin = _fanInnerStartDeg - 14.0;
			aMax = _fanInnerEndDeg + 14.0;
		} else if (_fanTwoRows && r <= outerMax) {
			wantRing = 2;
			distCap = MAX(iconSize * 1.80, 62.0);
			aMin = _fanOuterStartDeg - 14.0;
			aMax = _fanOuterEndDeg + 14.0;
		} else if (_fanThreeRows && r <= thirdMax) {
			/* r115: third ring snap, with a slightly wider cap to avoid cross-ring mis-snap. */
			wantRing = 3;
			distCap = MAX(iconSize * 2.0, 76.0 * u);
			aMin = _fanThirdStartDeg - 14.0;
			aMax = _fanThirdEndDeg + 14.0;
		}
		if (wantRing == 0 && deg >= aMin && deg <= aMax) {
			for (NSUInteger i = 0; i < _slots.count; i++) {
				if (_slots[i].ringKind == 0) { bestIdx = (NSInteger)i; break; }
			}
		} else if ((wantRing == 1 || wantRing == 2 || wantRing == 3) && deg >= aMin && deg <= aMax) {
			double bestAng = 1e9;
			for (NSUInteger i = 0; i < _slots.count; i++) {
				HKFanSlotItem *s = _slots[i];
				if (s.ringKind != wantRing) continue;
				double da = fabs(deg - s.slotAngleDeg);
				if (da < bestAng) {
					CGFloat d = hypot(pt.x - s.targetCenter.x, pt.y - s.targetCenter.y);
					if (d <= distCap) {
						bestAng = da;
						bestIdx = (NSInteger)i;
					}
				}
			}
		}
	}

	/* Hysteresis: keep the active slot slightly longer to prevent jittery drop-outs at edges. */
	if (bestIdx < 0 && _highlightedIndex >= 0 && (NSUInteger)_highlightedIndex < _slots.count) {
		HKFanSlotItem *cur = _slots[(NSUInteger)_highlightedIndex];
		CGFloat keepCap = MAX(iconSize * 1.45, 58.0) + 12.0;
		if (hypot(pt.x - cur.targetCenter.x, pt.y - cur.targetCenter.y) <= keepCap &&
		    fabs(deg - cur.slotAngleDeg) <= 20.0) {
			bestIdx = _highlightedIndex;
		}
	}

	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	BOOL cancelHint = (bestIdx < 0 && (now - _fanOpenedAt) > 0.38 && r < 36.0 * u);
	if (bestIdx == _highlightedIndex) {
		if (cancelHint) {
			_arcBlurView.alpha = 0.65;
			_hoverPill.text = ff_is_chinese() ? @"松手取消" : @"Release to Cancel";
			[self layoutHoverPillForScreen:scr];
		} else if (bestIdx < 0 && _fanOpen) {
			_arcBlurView.alpha = 1.0;
		}
		return;
	}
	if (_highlightedIndex >= 0 && bestIdx < 0) {
		_lastHighlightedIndex = _highlightedIndex;
		_lastHighlightLostAt = now;
	}
	_highlightedIndex = bestIdx;
	if (bestIdx >= 0) {
		[self.delegate freeformFireHapticSelection:NO];
		_arcBlurView.alpha = 1.0;
		_hoverPill.text = _slots[(NSUInteger)bestIdx].title;
	} else {
		_arcBlurView.alpha = cancelHint ? 0.65 : 1.0;
		_hoverPill.text = cancelHint
		    ? (ff_is_chinese() ? @"松手取消" : @"Release to Cancel")
		    : (ff_is_chinese() ? @"滑到应用松手打开 · 空白处松手关闭" : @"Slide to an app & release (release elsewhere to close)");
	}
	[self layoutHoverPillForScreen:scr];

	[UIView animateWithDuration:0.15 delay:0 usingSpringWithDamping:0.74 initialSpringVelocity:0
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		for (NSUInteger i = 0; i < self->_slots.count; i++) {
			HKFanSlotItem *s = self->_slots[i];
			BOOL hi = ((NSInteger)i == bestIdx);
			if (hi) {
				double rad = s.slotAngleDeg * (M_PI / 180.0);
				CGFloat popX = self->_activeRight ? (-6.0 * (CGFloat)cos(rad)) : (6.0 * (CGFloat)cos(rad));
				CGFloat popY = -6.0 * (CGFloat)sin(rad);
				s.view.center = CGPointMake(s.targetCenter.x + popX, s.targetCenter.y + popY);
				s.view.transform = CGAffineTransformMakeScale(1.26, 1.26);
				s.view.layer.borderWidth = 2.5;
				s.view.layer.borderColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:1.0].CGColor;
			} else {
				s.view.center = s.targetCenter;
				s.view.transform = CGAffineTransformIdentity;
				s.view.layer.borderWidth = 0.0;
				s.view.layer.borderColor = nil;
			}
		}
	} completion:nil];
}

- (void)activateSlotAtIndex:(NSInteger)idx
{
	if (idx < 0 || (NSUInteger)idx >= _slots.count) {
		return;
	}
	HKFanSlotItem *item = _slots[(NSUInteger)idx];
	BOOL right = _activeRight;
	[self dismissFanDockAnimated:YES];
	if (item.isCurrentAppAction) {
		[self.delegate freeformCornerDidRequestFloatCurrentAppFromRightCorner:right];
	} else if (item.bundleID.length > 0) {
		[self.delegate freeformCornerDidSelectBundleID:item.bundleID fromRightCorner:right];
	}
}

- (void)backdropTapped
{
	[self dismissFanDockAnimated:YES];
}

- (void)dismissFanDockAnimated:(BOOL)animated
{
	_fanOpen = NO;
	_directArmed = NO;
	_highlightedIndex = -1;
	_lastHighlightedIndex = -1;
	_lastHighlightLostAt = 0.0;

	HKCornerOverlayWindow *w = _fanWin;
	if (w == nil) {
		return;
	}
	if (_pullHintLayer != nil) {
		/* direct-pull overlay is lightweight and non-reused: tear down cleanly */
		_fanWin = nil;
		_backdrop = nil;
		_arcBlurView = nil;
		_hoverPill = nil;
		_pullHintLayer = nil;
		[_slots removeAllObjects];
		if (!animated) {
			w.hidden = YES;
			return;
		}
		w.userInteractionEnabled = NO;
		[UIView animateWithDuration:0.15 animations:^{ w.alpha = 0.0; } completion:^(BOOL f) { (void)f; w.hidden = YES; }];
		return;
	}
	/* r94: keep cached Fan Dock window & buttons alive for instant next open. */
	if (!animated) {
		w.hidden = YES;
		w.alpha = 1.0;
		return;
	}
	w.userInteractionEnabled = NO;
	[UIView animateWithDuration:0.14 animations:^{
		w.alpha = 0.0;
	} completion:^(BOOL finished) {
		(void)finished;
		if (!self->_fanOpen) {
			w.hidden = YES;
			w.alpha = 1.0;
		}
	}];
}
@end
