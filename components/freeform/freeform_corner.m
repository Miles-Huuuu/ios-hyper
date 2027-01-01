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
#include <math.h>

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
@property (nonatomic, assign) BOOL previewVisible;
@property (nonatomic, strong) HKCornerOverlayWindow *windowHost;
@property (nonatomic, weak) id<HKCornerTriggerViewDelegate> triggerDelegate;

- (void)setPullGlowProgress:(CGFloat)progress;
@end

@implementation HKCornerTriggerView {
	CAShapeLayer *_arcHint;
	CAShapeLayer *_previewFill;
	CFAbsoluteTime _lastHitLogAt;
}

- (instancetype)initWithRightCorner:(BOOL)right rx:(CGFloat)rx ry:(CGFloat)ry
{
	self = [super initWithFrame:CGRectMake(0, 0, rx, ry)];
	if (self) {
		_isRightCorner = right;
		_rx = rx;
		_ry = ry;
		/* r95: r94's alpha 0.004 fell below cross-process compositor culling (~0.01) so preview=0
		 * got 0 touches. Use 0.02 + hitTestsAsOpaque:YES (barely perceptible, reliably routed). */
		self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.02];
		SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
		if ([self.layer respondsToSelector:hitSel]) {
			((void (*)(id, SEL, BOOL))objc_msgSend)(self.layer, hitSel, YES);
		}

		_previewFill = [CAShapeLayer layer];
		_previewFill.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.18].CGColor;
		_previewFill.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.55].CGColor;
		_previewFill.lineWidth = 1.5;
		_previewFill.hidden = YES;
		[self.layer addSublayer:_previewFill];

		_arcHint = [CAShapeLayer layer];
		_arcHint.fillColor = UIColor.clearColor.CGColor;
		_arcHint.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.85].CGColor;
		_arcHint.lineWidth = 3.0;
		_arcHint.lineCap = kCALineCapRound;
		_arcHint.hidden = YES; /* r94: never show permanent corner bars; only visible in Settings preview mode */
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

- (void)updateArcHintPathWithScale:(CGFloat)s
{
	/* r94: quarter-circle arc hugged tightly to the screen R-corner for Settings preview / pull glow. */
	CGPoint anchor = CGPointMake(_isRightCorner ? _rx : 0.0, _ry);
	CGFloat r = MIN(_rx, _ry);
	CGFloat startA = _isRightCorner ? (CGFloat)M_PI : (CGFloat)(-M_PI_2);
	CGFloat endA   = _isRightCorner ? (CGFloat)(M_PI * 1.5) : 0.0;

	UIBezierPath *fp = [UIBezierPath bezierPath];
	[fp moveToPoint:anchor];
	[fp addArcWithCenter:anchor radius:r startAngle:startA endAngle:endA clockwise:YES];
	[fp closePath];
	_previewFill.path = fp.CGPath;

	CGFloat arcR = MAX(r - 4.0, 24.0) * MIN(MAX(s, 0.9), 1.18);
	UIBezierPath *p = [UIBezierPath bezierPathWithArcCenter:anchor
	                                                 radius:arcR
	                                             startAngle:startA + 0.14
	                                               endAngle:endA - 0.14
	                                              clockwise:YES];
	_arcHint.path = p.CGPath;
}

- (void)setPullGlowProgress:(CGFloat)progress
{
	CGFloat p = MIN(MAX(progress, 0.0), 1.0);
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	if (_previewVisible) {
		_arcHint.hidden = NO;
		_arcHint.lineWidth = 3.0;
		_arcHint.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.85].CGColor;
		[self updateArcHintPathWithScale:1.0];
	} else {
		_arcHint.hidden = (p <= 0.12);
		_arcHint.lineWidth = 2.5 + 1.5 * p;
		_arcHint.strokeColor = [UIColor colorWithRed:0.20 green:0.56 blue:0.98 alpha:(0.24 + 0.56 * p)].CGColor;
		[self updateArcHintPathWithScale:(1.0 + 0.12 * p)];
	}
	[CATransaction commit];
}

/* 1/4-ellipse R-corner mask anchored tightly at the bottom corner pixel */
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event
{
	(void)event;
	if (!CGRectContainsPoint(self.bounds, point)) {
		return NO;
	}
	CGFloat dx = _isRightCorner ? (_rx - point.x) : point.x;
	CGFloat dy = _ry - point.y;
	if (dx < 0 || dy < 0 || _rx <= 1 || _ry <= 1) {
		return NO;
	}
	/* r94: hug the R-corner tightly (symmetric quarter-circle + narrow outer bezel edge),
	 * avoiding the oversized 64x150 side rectangle from r93. */
	CGFloat norm = (dx * dx) / (_rx * _rx) + (dy * dy) / (_ry * _ry);
	BOOL inside = (norm <= 1.0) && (dx <= _rx) && (dy <= _ry);
	BOOL accept = NO;
	if (inside) {
		accept = ![self.triggerDelegate respondsToSelector:@selector(cornerViewShouldAcceptTouch:)] ||
		    [self.triggerDelegate cornerViewShouldAcceptTouch:self];
	}
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - _lastHitLogAt >= 1.5) {
		_lastHitLogAt = now;
		hk_freeform_log(@"corner pointInside right=%d pt=%.0f,%.0f inside=%d accept=%d",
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
	BOOL _slotsDirty;
	BOOL _cachedRight;
	BOOL _cachedIncludeCurrent;
	NSDictionary<NSString *, NSString *> *_cachedNames;
	NSMutableDictionary<NSString *, UIImage *> *_cachedIcons;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_highlightedIndex = -1;
		_slots = [NSMutableArray array];
		_cachedIcons = [NSMutableDictionary dictionary];
		_slotsDirty = YES;
	}
	return self;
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
	w.windowLevel = 1000000 - 5 + offset;
	w.backgroundColor = UIColor.clearColor;
	w.opaque = NO;
	w.rootViewController.view.backgroundColor = UIColor.clearColor;
	return w;
}

- (HKCornerTriggerView *)attachTriggerOnRight:(BOOL)right cornerSize:(CGFloat)sz inWindow:(HKCornerOverlayWindow *)win
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	/* r95: generous R-corner radius (58..84 pt) so blind corner pulls reliably land inside arc. */
	CGFloat rx = MIN(MAX(sz + 8.0, 58.0), 84.0);
	CGFloat ry = rx + 10.0;
	HKCornerTriggerView *v = [[HKCornerTriggerView alloc] initWithRightCorner:right rx:rx ry:ry];
	CGRect vf = CGRectMake(right ? (scr.width - rx) : 0.0, scr.height - ry, rx, ry);
	v.frame = vf;
	v.autoresizingMask = UIViewAutoresizingNone;
	v.windowHost = win;
	v.triggerDelegate = self;
	v.previewVisible = _previewVisible;
	[win.rootViewController.view addSubview:v];
	hk_freeform_log(@"trigger attached right=%d win=%.0fx%.0f view=%.0f,%.0f %.0fx%.0f (r-corner)",
	    right ? 1 : 0, win.frame.size.width, win.frame.size.height, v.frame.origin.x, v.frame.origin.y,
	    v.frame.size.width, v.frame.size.height);
	return v;
}

- (void)setPreviewVisible:(BOOL)visible
{
	_previewVisible = visible;
	_rightTrigger.previewVisible = visible;
	_leftTrigger.previewVisible = visible;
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
	CGFloat sz = (CGFloat)[_prefs[@"cornerSizePt"] integerValue];
	if (sz < 28.0) sz = 56.0;

	_slotsDirty = YES;
	if (hidden || !enabled) {
		[self dismissFanDockAnimated:NO];
	}

	[self removeAllTriggers];

	if (wantRight || wantLeft) {
		CGSize scr = UIScreen.mainScreen.bounds.size;
		CGRect full = CGRectMake(0.0, 0.0, scr.width, scr.height);
		_triggerWin = [self makeWindowWithFrame:full levelOffset:0];
		if (_triggerWin != nil) {
			_triggerWin.rootViewController.view.frame = _triggerWin.bounds;
			if (wantRight) {
				_rightTrigger = [self attachTriggerOnRight:YES cornerSize:sz inWindow:_triggerWin];
			}
			if (wantLeft) {
				_leftTrigger = [self attachTriggerOnRight:NO cornerSize:sz inWindow:_triggerWin];
			}
			_triggerWin.hidden = NO;
			_triggerWin.frame = full;
		}
		[self prewarmFanAssetsAsync];
	}
	if (enabled && !hidden) {
		hk_freeform_log(@"triggers attached: right=%d left=%d size=%.0fpt", _rightTrigger != nil, _leftTrigger != nil, sz);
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

	if (!_fanOpen) {
		if (inward > 3.0 && upward > 3.0) {
			[view setPullGlowProgress:MIN(dist / 20.0, 1.0)];
		}
		if (inward > 6.0 && upward > 6.0 && dist >= 16.0) {
			double angleDeg = atan2(upward, inward) * (180.0 / M_PI);
			if (angleDeg >= 24.0 && angleDeg <= 78.0) {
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
					/* r94: openFanDockFromRight: sets _fanOpen = YES AFTER hiding any stale dock so
					 * movedToScreenPoint: never re-triggers the open+haptic loop (r93 161x vibration bug). */
					[self openFanDockFromRight:_activeRight includeCurrent:(mode == HKFreeformTriggerHybrid)];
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

	/* r90: releasing off any slot always closes the Fan Dock (no lingering "hovering" sheet). */
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGPoint anchor = CGPointMake(_activeRight ? scr.width : 0.0, scr.height);
	CGFloat anchorDist = hypot(pt.x - anchor.x, pt.y - anchor.y);
	hk_freeform_log(@"Fan Dock released off-slot dist=%.0f -> closing", anchorDist);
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
	_hoverPill.alpha = armed ? 1.0 : 0.65;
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
		bg.backgroundColor = [UIColor colorWithWhite:0 alpha:0.26];
		bg.alpha = 0.0;
		[bg addTarget:self action:@selector(backdropTapped) forControlEvents:UIControlEventTouchDown];
		[root addSubview:bg];
		_backdrop = bg;

		_arcBlurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
		_arcBlurView.frame = root.bounds;
		_arcBlurView.userInteractionEnabled = NO;
		_arcBlurView.alpha = 0.0;
		[root addSubview:_arcBlurView];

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
	CGFloat rInner = MAX(108.0 * u, iconSize * 2.55);
	CGFloat rOuter = rInner + iconSize + 16.0 * u;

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
		/* r94: dual-row staggered Fan Dock when count > 5. */
		BOOL twoRows = (count > 5);
		NSUInteger innerCount = twoRows ? MIN(MAX((NSUInteger)3, count / 2), (NSUInteger)4) : count;
		NSUInteger outerCount = twoRows ? (count - innerCount) : 0;

		CGFloat blurR = twoRows ? ((rInner + rOuter) * 0.5) : rInner;
		CGFloat blurW = twoRows ? ((rOuter - rInner) + iconSize + 24.0 * u) : (iconSize + 26.0 * u);
		CAShapeLayer *maskArc = [CAShapeLayer layer];
		maskArc.frame = root.bounds;
		maskArc.fillColor = UIColor.clearColor.CGColor;
		maskArc.strokeColor = UIColor.blackColor.CGColor;
		maskArc.lineWidth = blurW;
		maskArc.lineCap = kCALineCapRound;
		CGFloat trackStart = right ? (CGFloat)(M_PI + 0.12) : (CGFloat)(-M_PI_2 + 0.12);
		CGFloat trackEnd   = right ? (CGFloat)(M_PI * 1.5 - 0.12) : (CGFloat)(-0.12);
		maskArc.path = [UIBezierPath bezierPathWithArcCenter:anchor radius:blurR startAngle:trackStart endAngle:trackEnd clockwise:YES].CGPath;
		_arcBlurView.layer.mask = maskArc;

		for (NSUInteger i = 0; i < count; i++) {
			NSString *bid = apps[i];
			BOOL isOuter = (twoRows && i >= innerCount);
			NSUInteger rowIdx = isOuter ? (i - innerCount) : i;
			NSUInteger rowCnt = isOuter ? outerCount : innerCount;
			CGFloat radius = isOuter ? rOuter : rInner;
			CGFloat span = (rowCnt <= 3) ? 46.0 : (rowCnt <= 4 ? 58.0 : (rowCnt <= 6 ? 68.0 : 74.0));
			CGFloat startDeg = 46.0 - span * 0.5 + (isOuter ? 2.0 : 0.0);
			CGFloat endDeg   = 46.0 + span * 0.5 - (isOuter ? 2.0 : 0.0);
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
			UIImage *ico = _cachedIcons[bid] ?: ff_app_icon(bid);
			if (ico) {
				_cachedIcons[bid] = ico;
				[btn setBackgroundImage:ico forState:UIControlStateNormal];
			} else {
				[btn setImage:[UIImage systemImageNamed:@"app.fill"] forState:UIControlStateNormal];
				btn.tintColor = UIColor.systemBlueColor;
			}

			HKFanSlotItem *slot = [HKFanSlotItem new];
			slot.bundleID = bid;
			slot.title = names[bid] ?: bid.pathExtension ?: bid;
			slot.targetCenter = CGPointMake(cx, cy);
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
			CGFloat curR = MAX(62.0 * u, rInner - iconSize - 8.0 * u);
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
	_highlightedIndex = -1;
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
		self->_hoverPill.alpha = 1.0;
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
	CGFloat prefIcon = (CGFloat)[_prefs[@"fanIconSizePt"] integerValue];
	if (prefIcon < 30.0) prefIcon = 40.0;
	NSInteger bestIdx = -1;
	CGFloat bestDist = MAX(prefIcon * 0.72, 28.0);
	for (NSUInteger i = 0; i < _slots.count; i++) {
		HKFanSlotItem *s = _slots[i];
		CGFloat d = hypot(pt.x - s.targetCenter.x, pt.y - s.targetCenter.y);
		if (d < bestDist) {
			bestDist = d;
			bestIdx = (NSInteger)i;
		}
	}
	if (bestIdx == _highlightedIndex) {
		return;
	}
	_highlightedIndex = bestIdx;
	if (bestIdx >= 0) {
		[self.delegate freeformFireHapticSelection:NO];
		_hoverPill.text = _slots[(NSUInteger)bestIdx].title;
	} else {
		_hoverPill.text = ff_is_chinese() ? @"滑到应用松手打开 · 空白处松手关闭" : @"Slide to an app & release (release elsewhere to close)";
	}
	[self layoutHoverPillForScreen:UIScreen.mainScreen.bounds.size];

	[UIView animateWithDuration:0.16 delay:0 usingSpringWithDamping:0.74 initialSpringVelocity:0
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		for (NSUInteger i = 0; i < self->_slots.count; i++) {
			HKFanSlotItem *s = self->_slots[i];
			BOOL hi = ((NSInteger)i == bestIdx);
			s.view.transform = hi ? CGAffineTransformMakeScale(1.26, 1.26) : CGAffineTransformIdentity;
			s.view.layer.borderWidth = hi ? 2.5 : 0.0;
			s.view.layer.borderColor = hi ? [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:1.0].CGColor : nil;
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
