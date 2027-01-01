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
@property (nonatomic, strong) HKCornerOverlayWindow *windowHost;
@property (nonatomic, weak) id<HKCornerTriggerViewDelegate> triggerDelegate;

- (void)setPullGlowProgress:(CGFloat)progress;
@end

@implementation HKCornerTriggerView {
	CAShapeLayer *_arcHint;
	CFAbsoluteTime _lastHitLogAt;
}

- (instancetype)initWithRightCorner:(BOOL)right rx:(CGFloat)rx ry:(CGFloat)ry
{
	self = [super initWithFrame:CGRectMake(0, 0, rx, ry)];
	if (self) {
		_isRightCorner = right;
		_rx = rx;
		_ry = ry;
		/* r92: alpha 0.0018 quantized to 0 in 8-bit compositing and got 0 touches in r91;
		 * match edge_tools.m's proven 0.03 backdrop alpha for reliable hit-testing. */
		self.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.03];
		SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
		if ([self.layer respondsToSelector:hitSel]) {
			((void (*)(id, SEL, BOOL))objc_msgSend)(self.layer, hitSel, YES);
		}

		_arcHint = [CAShapeLayer layer];
		_arcHint.fillColor = UIColor.clearColor.CGColor;
		_arcHint.strokeColor = [UIColor colorWithWhite:0.85 alpha:0.52].CGColor;
		_arcHint.lineWidth = 2.5;
		_arcHint.lineCap = kCALineCapRound;
		[self.layer addSublayer:_arcHint];
		[self updateArcHintPathWithScale:1.0];
	}
	return self;
}

- (void)updateArcHintPathWithScale:(CGFloat)s
{
	/* r93: place visible hint along the raised outer-bezel edge above the bottom 36 pt system-gesture zone. */
	UIBezierPath *p = [UIBezierPath bezierPath];
	CGFloat yTop = MAX(22.0, _ry - 96.0);
	CGFloat yBot = MAX(yTop + 26.0, _ry - 46.0);
	CGFloat x = _isRightCorner ? (_rx - 4.0) : 4.0;
	CGFloat bulge = (_isRightCorner ? -3.0 : 3.0) * (s - 1.0) * 2.0;
	[p moveToPoint:CGPointMake(x, yTop)];
	[p addQuadCurveToPoint:CGPointMake(x, yBot) controlPoint:CGPointMake(x + bulge, (yTop + yBot) * 0.5)];
	_arcHint.path = p.CGPath;
}

- (void)setPullGlowProgress:(CGFloat)progress
{
	CGFloat p = MIN(MAX(progress, 0.0), 1.0);
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	_arcHint.lineWidth = 2.5 + 2.0 * p;
	_arcHint.strokeColor = (p > 0.05)
	    ? [UIColor colorWithRed:0.20 green:0.56 blue:0.98 alpha:(0.36 + 0.58 * p)].CGColor
	    : [UIColor colorWithWhite:0.75 alpha:0.32].CGColor;
	[self updateArcHintPathWithScale:(1.0 + 0.28 * p)];
	[CATransaction commit];
}

/* 1/4-ellipse mask anchored at the screen corner pixel */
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
	CGFloat norm = (dx * dx) / (_rx * _rx) + (dy * dy) / (_ry * _ry);
	/* r93: log revealed r92 bottom 34 pt touches were stolen by Home-bar system gesture gate
	 * (haptic 55 Hz buzz, 0 touchesBegan). Extend an outer-edge strip up to y = H-150 (above the
	 * 36 pt bottom gesture zone) and attach a non-delaying UIPanGestureRecognizer alongside touches. */
	BOOL inside = (dy >= 36.0 && dx <= 28.0 && dy <= _ry) || (norm <= 1.0 && dy >= 28.0);
	BOOL accept = NO;
	if (inside) {
		/* H1: reject here (not in touchesBegan) so Control Center / Lock Screen / landscape touches pass through */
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
	[self.triggerDelegate cornerView:self endedAtScreenPoint:pt cancelled:YES];
}
@end

/* ---------- Main Corner + Fan Dock Manager ---------- */

@interface HKFreeformCornerManager () <HKCornerTriggerViewDelegate>
@end

@implementation HKFreeformCornerManager {
	NSDictionary *_prefs;
	BOOL _hidden;
	HKCornerOverlayWindow *_triggerWin;
	HKCornerTriggerView *_rightTrigger;
	HKCornerTriggerView *_leftTrigger;

	BOOL _tracking;
	BOOL _activeRight;
	CGPoint _startPt;
	BOOL _fanOpen;
	BOOL _directArmed;

	HKCornerOverlayWindow *_fanWin;
	UIView *_backdrop;
	UIVisualEffectView *_arcBlurView;
	UILabel *_hoverPill;
	CAShapeLayer *_pullHintLayer;
	NSMutableArray<HKFanSlotItem *> *_slots;
	NSInteger _highlightedIndex;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_highlightedIndex = -1;
		_slots = [NSMutableArray array];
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

- (void)handleTriggerPan:(UIPanGestureRecognizer *)gr
{
	HKCornerTriggerView *v = (HKCornerTriggerView *)gr.view;
	if (![v isKindOfClass:[HKCornerTriggerView class]]) return;
	CGPoint pt = [gr locationInView:v.windowHost];
	CGPoint o = v.windowHost.frame.origin;
	CGPoint sp = CGPointMake(pt.x + o.x, pt.y + o.y);
	if (gr.state == UIGestureRecognizerStateBegan) {
		hk_freeform_log(@"corner pan began right=%d x=%.0f y=%.0f", v.isRightCorner ? 1 : 0, sp.x, sp.y);
		if (!_tracking) {
			[self cornerView:v beganAtScreenPoint:sp];
		}
	} else if (gr.state == UIGestureRecognizerStateChanged) {
		if (_tracking) {
			[self cornerView:v movedToScreenPoint:sp];
		}
	} else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		if (_tracking) {
			[self cornerView:v endedAtScreenPoint:sp cancelled:(gr.state == UIGestureRecognizerStateCancelled)];
		}
	}
}

- (HKCornerTriggerView *)attachTriggerOnRight:(BOOL)right cornerSize:(CGFloat)sz inWindow:(HKCornerOverlayWindow *)win
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	/* r93: extend height up to 150 pt along the outer edge so the active grip starts clearly above the Home-bar zone. */
	CGFloat rx = MIN(MAX(sz, 44.0), 76.0);
	CGFloat ry = 150.0;
	HKCornerTriggerView *v = [[HKCornerTriggerView alloc] initWithRightCorner:right rx:rx ry:ry];
	CGRect vf = CGRectMake(right ? (scr.width - rx) : 0.0, scr.height - ry, rx, ry);
	v.frame = vf;
	v.autoresizingMask = UIViewAutoresizingNone;
	v.windowHost = win;
	v.triggerDelegate = self;
	UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleTriggerPan:)];
	pan.delaysTouchesBegan = NO;
	pan.cancelsTouchesInView = NO;
	[v addGestureRecognizer:pan];
	[win.rootViewController.view addSubview:v];
	hk_freeform_log(@"trigger attached right=%d win=%.0fx%.0f view=%.0f,%.0f %.0fx%.0f (single-win)",
	    right ? 1 : 0, win.frame.size.width, win.frame.size.height, v.frame.origin.x, v.frame.origin.y,
	    v.frame.size.width, v.frame.size.height);
	return v;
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
					_fanOpen = YES;
					[view setPullGlowProgress:0.0];
					[self.delegate freeformFireHapticSelection:YES];
					hk_freeform_log(@"Fan Dock opened right=%d angle=%.0f dist=%.0f",
					    _activeRight ? 1 : 0, angleDeg, dist);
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
	[self dismissFanDockAnimated:NO];
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat u = MIN(scr.width, scr.height) / 400.0;

	_fanWin = [self makeWindowWithFrame:(CGRect){ CGPointZero, scr } levelOffset:3];
	if (_fanWin == nil) {
		return;
	}
	UIView *root = _fanWin.rootViewController.view;

	/* Dimmed tap-to-dismiss backdrop */
	UIControl *bg = [[UIControl alloc] initWithFrame:root.bounds];
	bg.backgroundColor = [UIColor colorWithWhite:0 alpha:0.26];
	bg.alpha = 0.0;
	[bg addTarget:self action:@selector(backdropTapped) forControlEvents:UIControlEventTouchDown];
	[root addSubview:bg];
	_backdrop = bg;

	/* Anchor point at bottom corner */
	CGPoint anchor = CGPointMake(right ? (scr.width - 14.0 * u) : 14.0 * u, scr.height - 18.0 * u);
	CGFloat outerR = 166.0 * u;
	CGFloat innerR = 88.0 * u;

	/* Frosted quarter-ring glass track masked by a smooth stroked arc */
	_arcBlurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
	_arcBlurView.frame = root.bounds;
	_arcBlurView.userInteractionEnabled = NO;
	_arcBlurView.alpha = 0.0;

	CAShapeLayer *maskArc = [CAShapeLayer layer];
	maskArc.frame = root.bounds;
	maskArc.fillColor = UIColor.clearColor.CGColor;
	maskArc.strokeColor = UIColor.blackColor.CGColor;
	maskArc.lineWidth = 64.0 * u;
	maskArc.lineCap = kCALineCapRound;
	CGFloat trackStart = right ? (CGFloat)(M_PI + 0.12) : (CGFloat)(-M_PI_2 + 0.12);
	CGFloat trackEnd   = right ? (CGFloat)(M_PI * 1.5 - 0.12) : (CGFloat)(-0.12);
	maskArc.path = [UIBezierPath bezierPathWithArcCenter:anchor radius:outerR startAngle:trackStart endAngle:trackEnd clockwise:YES].CGPath;
	_arcBlurView.layer.mask = maskArc;
	[root addSubview:_arcBlurView];

	/* Build Fan Dock items */
	[_slots removeAllObjects];
	NSDictionary<NSString *, NSString *> *names = ff_installed_app_names();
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

	CGFloat iconSize = 48.0 * u;
	NSUInteger count = apps.count;
	/* Dynamically tighten arc span when fewer apps are configured so icons stay ergonomic */
	CGFloat span = (count <= 3) ? 44.0 : (count <= 4 ? 56.0 : 68.0);
	CGFloat startDeg = 46.0 - span / 2.0;
	CGFloat endDeg   = 46.0 + span / 2.0;

	for (NSUInteger i = 0; i < count; i++) {
		NSString *bid = apps[i];
		double t = (count == 1) ? 0.5 : ((double)i / (double)(count - 1));
		double deg = startDeg + t * (endDeg - startDeg);
		double rad = deg * (M_PI / 180.0);
		CGFloat cx = right ? (anchor.x - outerR * (CGFloat)cos(rad)) : (anchor.x + outerR * (CGFloat)cos(rad));
		CGFloat cy = anchor.y - outerR * (CGFloat)sin(rad);

		UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
		btn.frame = CGRectMake(0, 0, iconSize, iconSize);
		btn.center = anchor;
		btn.layer.cornerRadius = 12.0 * u;
		btn.layer.cornerCurve = kCACornerCurveContinuous;
		btn.clipsToBounds = YES;
		btn.backgroundColor = ff_dyn_color([UIColor colorWithWhite:0.94 alpha:1], [UIColor colorWithWhite:0.22 alpha:1]);
		UIImage *ico = ff_app_icon(bid);
		if (ico) {
			[btn setBackgroundImage:ico forState:UIControlStateNormal];
		} else {
			[btn setImage:[UIImage systemImageNamed:@"app.fill"] forState:UIControlStateNormal];
			btn.tintColor = UIColor.systemBlueColor;
		}
		btn.alpha = 0.0;
		btn.transform = CGAffineTransformMakeScale(0.32, 0.32);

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
		double rad = 45.0 * (M_PI / 180.0);
		CGFloat cx = right ? (anchor.x - innerR * (CGFloat)cos(rad)) : (anchor.x + innerR * (CGFloat)cos(rad));
		CGFloat cy = anchor.y - innerR * (CGFloat)sin(rad);

		UIButton *curBtn = [UIButton buttonWithType:UIButtonTypeCustom];
		curBtn.frame = CGRectMake(0, 0, 44.0 * u, 44.0 * u);
		curBtn.center = anchor;
		curBtn.layer.cornerRadius = 22.0 * u;
		curBtn.backgroundColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.95];
		curBtn.tintColor = UIColor.whiteColor;
		UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18 * u weight:UIImageSymbolWeightSemibold];
		[curBtn setImage:[UIImage systemImageNamed:@"pip.enter" withConfiguration:cfg] forState:UIControlStateNormal];
		curBtn.alpha = 0.0;
		curBtn.transform = CGAffineTransformMakeScale(0.32, 0.32);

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

	_hoverPill = [self makeHoverPill];
	_hoverPill.text = ff_is_chinese() ? @"滑到应用松手打开 · 空白处松手关闭" : @"Slide to an app & release (release elsewhere to close)";
	[self layoutHoverPillForScreen:scr];
	_hoverPill.alpha = 0.0;
	[root addSubview:_hoverPill];

	_fanWin.hidden = NO;

	[UIView animateWithDuration:0.24 animations:^{
		bg.alpha = 1.0;
		self->_arcBlurView.alpha = 1.0;
		self->_hoverPill.alpha = 1.0;
	}];

	/* Staggered radial Flyme spring fan-out */
	for (NSUInteger i = 0; i < _slots.count; i++) {
		HKFanSlotItem *s = _slots[i];
		NSTimeInterval delay = 0.014 * (double)i;
		[UIView animateWithDuration:0.34 delay:delay usingSpringWithDamping:0.76 initialSpringVelocity:0.45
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
	NSInteger bestIdx = -1;
	CGFloat bestDist = 42.0;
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
	HKCornerOverlayWindow *w = _fanWin;
	_fanWin = nil;
	_backdrop = nil;
	_arcBlurView = nil;
	_hoverPill = nil;
	_pullHintLayer = nil;
	_fanOpen = NO;
	_directArmed = NO;
	_highlightedIndex = -1;
	[_slots removeAllObjects];

	if (w == nil) {
		return;
	}
	if (!animated) {
		w.hidden = YES;
		return;
	}
	w.userInteractionEnabled = NO;
	[UIView animateWithDuration:0.18 animations:^{
		w.alpha = 0.0;
	} completion:^(BOOL finished) {
		(void)finished;
		w.hidden = YES;
	}];
}
@end
