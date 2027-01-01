/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_window.m -- Clean-room Flyme Small Window UI container.
 *
 * Features:
 *   - Pass-through UIWindow with timestamp-deduplicated hitTest focus routing
 *   - Top minimalist Flyme handle bar: drag to move, double-tap for fullscreen,
 *     live magnetic feedback for Edge Mini-Dock / Fullscreen Expand / Flick-Close
 *   - Bottom-left & bottom-right corner handles for smooth aspect-preserving resize
 *   - Edge Mini-Dock pill (vertically & cross-edge draggable, tap/pull to restore, long-press to close)
 *   - Persistent window frame & size across sessions (resettable via Settings)
 *   - Automatic keyboard avoidance & external scene-crash auto-cleanup
 */
#import "freeform_window.h"
#import "freeform_scene.h"
#import "freeform_shared.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <notify.h>
#include <math.h>

static UIColor *
ffw_dyn(UIColor *light, UIColor *dark)
{
	return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
		return t.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
	}];
}

static BOOL
ffw_zh(void)
{
	return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
}

static UIImage *
ffw_app_icon(NSString *bid)
{
	SEL s = sel_registerName("_applicationIconImageForBundleIdentifier:format:scale:");
	if ([UIImage respondsToSelector:s]) {
		return ((UIImage *(*)(id, SEL, NSString *, int, CGFloat))objc_msgSend)(
		    UIImage.class, s, bid, 2, UIScreen.mainScreen.scale);
	}
	return nil;
}

/* r93: Flyme minimalist frameless floating window — zero solid top/bottom bars.
 * Subtle overlay zones float inside the content edge: top 22 pt drag strip + bottom 24 pt home indicator. */
static const CGFloat kFFBarH = 0.0;
static const CGFloat kFFBottomBarH = 0.0;
static const CGFloat kFFTopDragH = 22.0;
static const CGFloat kFFBottomHomeH = 40.0;

/* Device body corner radius: UIScreen._displayCornerRadius when available, else 12.5% of width. */
static CGFloat
ffw_device_corner_radius(CGSize scr)
{
	CGFloat r = 0.0;
	SEL s = sel_registerName("_displayCornerRadius");
	if ([UIScreen.mainScreen respondsToSelector:s]) {
		r = ((CGFloat (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen, s);
	}
	if (!(r >= 20.0)) {
		r = scr.width * 0.125;
	}
	return r;
}

typedef NS_ENUM(NSInteger, HKFFDragHint) {
	HKFFDragHintNone       = 0,
	HKFFDragHintDockLeft   = 1,
	HKFFDragHintDockRight  = 2,
	HKFFDragHintFullscreen = 3,
	HKFFDragHintClose      = 4,
};

/* HKFFWindowMode declared in freeform_window.h */

/* EdgeHidden ear view with expanded inward/vertical hit-test zone (28x76 pt effective target) */
@interface HKEdgeEarView : UIView
@property (nonatomic, assign) BOOL onRight;
@end

@implementation HKEdgeEarView
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event
{
	(void)event;
	CGRect expanded = self.bounds;
	if (self.onRight) {
		expanded.origin.x -= 10.0;
		expanded.size.width += 10.0;
	} else {
		expanded.size.width += 10.0;
	}
	expanded.origin.y -= 6.0;
	expanded.size.height += 12.0;
	return CGRectContainsPoint(expanded, point);
}
@end

/* ---------- Pass-Through Host Window ---------- */

@interface HKFreeformPassThroughWindow : UIWindow
@property (nonatomic, weak) UIView *activeHitView;
@property (nonatomic, copy) void (^onTouchInside)(void);
@property (nonatomic, copy) void (^onTouchOutside)(void);
/* r91 (review P0-2): only swallow outside touches when the "tap outside to close" pref is on AND the
 * card is not docked; touches in the keyboard region always fall through to the keyboard. */
@property (nonatomic, assign) BOOL swallowOutsideTouch;
@property (nonatomic, assign) BOOL allowKeyWindow;
@property (nonatomic, assign) CGFloat keyboardTop;
@end

/* r100: card shadow host expands hit zone outward 16pt on bottom/left/right so outside resize brackets
 * always receive touches cleanly while keeping _cardClip rounded clipping intact. */
@interface HKFreeformCardShadowView : UIView
@end

@implementation HKFreeformCardShadowView
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event
{
	(void)event;
	CGRect expanded = self.bounds;
	expanded.origin.x -= 16.0;
	expanded.size.width += 32.0;
	expanded.size.height += 16.0;
	return CGRectContainsPoint(expanded, point);
}
@end

@implementation HKFreeformPassThroughWindow {
	NSTimeInterval _lastEventTS;
	int _lastEventInside; /* -1 unknown, 0 outside, 1 inside */
}

+ (BOOL)_isSecure { return NO; }
- (BOOL)canBecomeKeyWindow { return self.allowKeyWindow; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
	/* r100: System Home Bar center strip ALWAYS wins highest touch priority (outer 64pt corners
	 * remain owned by kernel /dev/hakios-ffedge). */
	CGSize bsz = self.bounds.size;
	if (point.y >= bsz.height - 34.0 && point.x >= 64.0 && point.x <= bsz.width - 64.0) {
		return nil;
	}
	UIView *target = self.activeHitView;
	if (!target || target.hidden || target.alpha < 0.02) {
		return nil;
	}
	/* r115 cross-review: in keyboard-overlap mode the card sits at the screen bottom,
	 * so anything below keyboardTop belongs to the system keyboard window (level 815
	 * < UIRemoteKeyboardWindow). Pass it through instead of swallowing it into the card. */
	if (self.keyboardTop < bsz.height - 10.0 && point.y >= self.keyboardTop - 1.0) {
		return nil;
	}
	CGPoint local = [target convertPoint:point fromView:self];
	BOOL inside = [target pointInside:local withEvent:event];
	BOOL inKeyboard = (!inside && self.keyboardTop < bsz.height - 10.0 &&
	    point.y >= self.keyboardTop - 1.0);

	if (event != nil && event.type == UIEventTypeTouches && !inKeyboard) {
		NSTimeInterval ts = event.timestamp;
		int cur = inside ? 1 : 0;
		if (fabs(ts - _lastEventTS) > 0.0005 || cur != _lastEventInside) {
			_lastEventTS = ts;
			_lastEventInside = cur;
			if (inside) {
				if (self.onTouchInside) self.onTouchInside();
			}
		}
	}

	if (!inside) {
		/* r98: outside touches are handled exclusively by backdrop UITapGestureRecognizer
		 * (never inside hitTest:, which killed the card on touch-down before swipe began). */
		return nil;
	}
	UIView *hit = [super hitTest:point withEvent:event];
	if (!hit && event != nil && event.type == UIEventTypeTouches) {
		static int sNilHitLog = 0;
		if (sNilHitLog < 6) {
			sNilHitLog++;
			hk_freeform_log(@"hitTest super returned nil inside card at %.0f,%.0f (target=%s alpha=%.2f hid=%d uie=%d)",
			    point.x, point.y, object_getClassName(target), target.alpha,
			    target.hidden ? 1 : 0, target.userInteractionEnabled ? 1 : 0);
		}
	}
	return hit;
}
@end

@interface HKFreeformRootVC : UIViewController
@end

@implementation HKFreeformRootVC
- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
@end

/* ---------- Flyme Window Controller ---------- */

@implementation HKFreeformWindowController {
	NSDictionary *_prefs;
	HKFreeformPassThroughWindow *_hostWin;
	HKFreeformSceneSession *_session;
	__weak UIViewController *_attachedChildVC;

	/* Floating card hierarchy */
	UIControl *_outsideTapBackdrop;
	UIView *_cardShadow;
	UIView *_cardClip;
	UIView *_topBar;
	UILabel *_barTitle;
	UIView *_contentHost;
	UIControl *_unfocusedTapShield; /* r101: intercepts touches over cross-process CALayerHost to raise unfocused Normal window */
	UIView *_placeholderView;
	UILabel *_statusLabel;
	UIView *_resizeBL;
	UIView *_resizeBR;
	CAShapeLayer *_resizeBLArc;
	CAShapeLayer *_resizeBRArc;
	CGFloat _lastBracketRadius;
	UIView *_bottomBar;
	UIView *_bottomGrabber;

	/* Live drag-zone preview overlay */
	CAShapeLayer *_zonePreviewLayer;
	UILabel *_zoneHintBadge;
	HKFFDragHint _activeDragHint;

	/* 4-state floating window model (r97: Normal <-> Hanging <-> EdgeHidden) */
	HKFFWindowMode _mode;
	UIControl *_hangingOverlay;
	HKEdgeEarView *_edgeEarView;
	UIView *_earTabVisual;
	UIView *_earBar;
	UIView *_earDot;
	UIView *_dockSnapView;
	BOOL _dockOnRight;
	CGFloat _dockYRatio;
	CGFloat _hangYRatio;
	CGPoint _hangDragStartCenter;
	CGPoint _earDragStartCenter;
	NSInteger _bottomIntent; /* 0=none, 1=close, 2=hangLeft, 3=hangRight, 4=fullscreen */
	NSUInteger _suspendGen;
	int _edgeZoneToken;
	BOOL _snapshotFrozen;
	CGRect _savedCardFrame;
	BOOL _originRight;
	HKFFOriginType _originType;
	BOOL _skipNextHangSnapshot;

	/* Drag & resize tracking */
	CGPoint _dragStartCenter;
	CGRect _resizeStartFrame;
	BOOL _focused;
	BOOL _tempHidden;
	CGFloat _kbShiftY;
	/* r91 additions */
	CGRect _baseCardFrame;        /* geometry without keyboard avoidance */
	CGFloat _kbTop;               /* current keyboard top (screen coords), scr.height if hidden */
	NSTimer *_kbTimer;
	BOOL _resizeDockArmed;
	BOOL _resizeDockRight;
	BOOL _resizeFullArmed;
	BOOL _bottomCloseArmed;
	BOOL _bottomFullArmed;
	CGFloat _dragFullProgress;
	CGFloat _dragCloseProgress;
	CGRect _bottomStartFrame;
	int _kbMissTicks;
	BOOL _isInteracting;
	BOOL _kbFromNotification;
	uint64_t _kbApplyGen;
	CFAbsoluteTime _lastRestoreAt;
	CGFloat _preHangKbTop;
}

- (instancetype)init
{
	return [self initWithManagedMode:NO];
}

- (instancetype)initManaged
{
	return [self initWithManagedMode:YES];
}

- (instancetype)initWithManagedMode:(BOOL)managed
{
	self = [super init];
	if (self) {
		_managedMultiMode = managed;
		_prefs = hk_freeform_load_prefs();
		_dockYRatio = 0.34;
		_hangYRatio = 0.16;
		_dockOnRight = YES;
		_mode = HKFFWindowModeClosed;
		_edgeZoneToken = -1;
		if (!managed) {
			(void)notify_register_check(HK_FREEFORM_NOTIFY_EDGEZONE, &_edgeZoneToken);
			[NSNotificationCenter.defaultCenter addObserver:self
			                                       selector:@selector(keyboardWillChange:)
			                                           name:UIKeyboardWillChangeFrameNotification
			                                         object:nil];
			[NSNotificationCenter.defaultCenter addObserver:self
			                                       selector:@selector(keyboardWillChange:)
			                                           name:UIKeyboardWillShowNotification
			                                         object:nil];
			[NSNotificationCenter.defaultCenter addObserver:self
			                                       selector:@selector(keyboardWillChange:)
			                                           name:UIKeyboardWillHideNotification
			                                         object:nil];
		}
		_kbTop = UIScreen.mainScreen.bounds.size.height;
	}
	return self;
}

- (void)dealloc
{
	[NSNotificationCenter.defaultCenter removeObserver:self];
	[self dismissAnimated:NO];
}

- (NSString *)activeBundleID
{
	return _session.bundleID;
}

- (NSString *)displayName
{
	return _session.displayName ?: _session.bundleID ?: @"";
}

- (HKFFWindowMode)mode
{
	return _mode;
}

- (BOOL)dockOnRight
{
	return _dockOnRight;
}

- (CGFloat)dockYRatio
{
	return _dockYRatio;
}

- (CGFloat)hangYRatio
{
	return _hangYRatio;
}

- (CGRect)currentCardFrame
{
	if (!_cardShadow) return _savedCardFrame;
	if (!CGAffineTransformIsIdentity(_cardShadow.transform)) {
		CGSize sz = _cardShadow.bounds.size;
		CGPoint c = _cardShadow.center;
		if (isfinite(sz.width) && isfinite(sz.height) && sz.width > 40.0 && sz.height > 40.0) {
			return CGRectMake(c.x - sz.width * 0.5, c.y - sz.height * 0.5, sz.width, sz.height);
		}
		return _savedCardFrame;
	}
	return _cardShadow.frame;
}

- (BOOL)isInteracting
{
	return _isInteracting;
}

- (BOOL)isSnapshotFrozen
{
	return _snapshotFrozen;
}

- (BOOL)isVisible
{
	return (_hostWin != nil && !_hostWin.hidden);
}

- (void)setWindowLevel:(CGFloat)level
{
	if (_hostWin) {
		_hostWin.windowLevel = level;
		_hostWin.layer.zPosition = level;
	}
}

- (void)orderWindowFrontWithoutMakingKey
{
	if (!_hostWin) return;
	SEL ordSel = sel_registerName("_orderFrontWithoutMakingKey");
	if ([_hostWin respondsToSelector:ordSel]) {
		((void (*)(id, SEL))objc_msgSend)(_hostWin, ordSel);
	}
}

- (void)syncUnfocusedTapShield
{
	if (!_unfocusedTapShield) return;
	BOOL show = (_managedMultiMode && _mode == HKFFWindowModeNormal && !_focused);
	_unfocusedTapShield.hidden = !show;
	if (show && _cardClip) {
		[_cardClip bringSubviewToFront:_unfocusedTapShield];
		if (_topBar) [_cardClip bringSubviewToFront:_topBar];
	}
}

- (void)setManagedFocused:(BOOL)focused
{
	BOOL wasFocused = _focused;
	_focused = focused;
	if (_mode == HKFFWindowModeNormal) {
		if (_hostWin) {
			_hostWin.allowKeyWindow = focused;
			if (focused && !_hostWin.isKeyWindow) {
				[_hostWin makeKeyWindow];
			} else if (!focused && _hostWin.isKeyWindow) {
				[_hostWin resignKeyWindow];
			}
		}
		if (focused) {
			if (!(wasFocused && _hostWin.isKeyWindow && [_session hasKeyboardFocus])) {
				[_session acquireKeyboardFocus];
			}
		} else {
			[_session releaseKeyboardFocus];
		}
		[self syncUnfocusedTapShield];
		[self updateFocusAppearance];
	}
}

- (void)notifyModeChangedFrom:(HKFFWindowMode)oldMode to:(HKFFWindowMode)newMode
{
	if (oldMode == newMode) return;
	if ([self.delegate respondsToSelector:@selector(freeformWindowController:didChangeMode:fromMode:)]) {
		[self.delegate freeformWindowController:self didChangeMode:newMode fromMode:oldMode];
	}
}

- (void)notifyDismissed
{
	if ([self.delegate respondsToSelector:@selector(freeformWindowControllerDidDismiss:)]) {
		[self.delegate freeformWindowControllerDidDismiss:self];
	} else {
		[self.delegate freeformWindowDidDismiss];
	}
}

- (void)updateOutsideBackdrop
{
	if (_managedMultiMode || !_outsideTapBackdrop || !_hostWin) return;
	CGSize scr = _hostWin.bounds.size;
	NSInteger mode = [_prefs[@"tapOutsideMode"] integerValue];
	BOOL active = (_mode == HKFFWindowModeNormal && mode != HKFreeformTapOutsideIgnore);
	_outsideTapBackdrop.hidden = !active;
	CGFloat h = MIN(scr.height, _kbTop > 10.0 ? _kbTop : scr.height);
	_outsideTapBackdrop.frame = CGRectMake(0, 0, scr.width, MAX(h, 0.0));
}

- (void)publishEdgeBackExclusionForEar:(BOOL)active right:(BOOL)right frame:(CGRect)fr screen:(CGSize)scr
{
	if (_managedMultiMode) return; /* Manager owns the single EdgeBack exclusion slot */
	uint64_t val = 0;
	if (active && scr.height > 1.0) {
		/* Match include/board/redwood_edgeback_zones.h rw_eb_zone_pack() bit layout */
		CGFloat y0 = MAX(fr.origin.y - 16.0, 0.0);
		CGFloat y1 = MIN(CGRectGetMaxY(fr) + 16.0, scr.height);
		uint32_t a = (uint32_t)MIN(MAX(y0 * 1000.0 / scr.height, 0.0), 1000.0);
		uint32_t b = (uint32_t)MIN(MAX(y1 * 1000.0 / scr.height, 0.0), 1000.0);
		val = (uint64_t)(0x8000u | (right ? 0x4000u : 0u) | ((a * 127u / 1000u) << 7) | (b * 127u / 1000u));
	}
	if (_edgeZoneToken < 0) {
		(void)notify_register_check(HK_FREEFORM_NOTIFY_EDGEZONE, &_edgeZoneToken);
	}
	if (_edgeZoneToken >= 0) {
		(void)notify_set_state(_edgeZoneToken, val);
	}
	notify_post("com.redwood.edgeback/reload");
}

- (void)applyPrefs:(NSDictionary *)prefs
{
	_prefs = [prefs copy] ?: hk_freeform_load_prefs();
	if (_hostWin && !_managedMultiMode && _mode == HKFFWindowModeNormal) {
		_hostWin.swallowOutsideTouch = [_prefs[@"tapOutsideCloses"] boolValue];
	}
	[self updateOutsideBackdrop];
	[self updateFocusAppearance];
}

- (void)setTemporarilyHidden:(BOOL)hidden
{
	[self setExternalHidden:hidden suspendScene:NO];
}

- (void)setExternalHidden:(BOOL)hidden suspendScene:(BOOL)suspend
{
	_tempHidden = hidden;
	if (!_hostWin) {
		return;
	}
	if (hidden) {
		if (suspend) {
			_hostWin.alpha = 1.0;
			_hostWin.hidden = YES;
		} else if (!_hostWin.hidden) {
			/* Smooth fade-out for transient overlays (e.g. Control Center) without suspending FBScene. */
			[UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
				self->_hostWin.alpha = 0.0;
			} completion:^(BOOL finished) {
				(void)finished;
				if (self->_tempHidden && self->_hostWin) {
					self->_hostWin.hidden = YES;
					self->_hostWin.alpha = 1.0;
				}
			}];
		}
	} else {
		if (suspend) {
			_hostWin.alpha = 1.0;
			_hostWin.hidden = NO;
		} else {
			BOOL wasHidden = _hostWin.hidden;
			if (wasHidden) {
				_hostWin.alpha = 0.0;
				_hostWin.hidden = NO;
			}
			[UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
				self->_hostWin.alpha = 1.0;
			} completion:nil];
		}
	}
	if (!_session || _mode == HKFFWindowModeClosed || _mode == HKFFWindowModeEdgeHidden) {
		return;
	}
	if (hidden && suspend) {
		[_session setSceneSuspended:YES deepBackground:NO];
	} else if (!hidden && !_snapshotFrozen) {
		[_session setSceneSuspended:NO deepBackground:NO];
	}
}

- (void)pulseFocusHighlight
{
	if (!_cardShadow || _mode != HKFFWindowModeNormal) return;
	[UIView animateWithDuration:0.12 delay:0 usingSpringWithDamping:0.65 initialSpringVelocity:0.4
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_cardShadow.transform = CGAffineTransformMakeScale(1.03, 1.03);
	} completion:^(BOOL finished) {
		(void)finished;
		[UIView animateWithDuration:0.18 animations:^{
			self->_cardShadow.transform = CGAffineTransformIdentity;
		}];
	}];
}

- (UIImage *)capturePreviewThumbnail
{
	UIView *src = _contentHost;
	if (!src || src.bounds.size.width < 20 || src.bounds.size.height < 20) {
		return ffw_app_icon(_session.bundleID);
	}
	UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
	fmt.scale = 1.0;
	UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(72, 112) format:fmt];
	return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
		(void)ctx;
		[src drawViewHierarchyInRect:CGRectMake(0, 0, 72, 112) afterScreenUpdates:NO];
	}] ?: ffw_app_icon(_session.bundleID);
}

- (void)setHangingSnapshotFrozen:(BOOL)frozen
{
	if (_snapshotFrozen == frozen) return;
	_snapshotFrozen = frozen;
	if (_mode != HKFFWindowModeHanging) return;
	if (frozen) {
		if (_dockSnapView) { [_dockSnapView removeFromSuperview]; _dockSnapView = nil; }
		if (_contentHost && _contentHost.bounds.size.width > 20) {
			_dockSnapView = [_contentHost snapshotViewAfterScreenUpdates:NO];
			if (_dockSnapView) {
				_dockSnapView.frame = _contentHost.bounds;
				_dockSnapView.contentMode = UIViewContentModeScaleAspectFill;
				_dockSnapView.clipsToBounds = YES;
				_dockSnapView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
				_dockSnapView.userInteractionEnabled = NO;
				[_contentHost addSubview:_dockSnapView];
			}
		}
		[_session setSceneSuspended:YES deepBackground:NO];
		hk_freeform_log(@"hanging frozen snapshot for %@", _session.bundleID ?: @"?");
	} else {
		if (!_tempHidden) {
			[_session setSceneSuspended:NO deepBackground:NO];
		}
		if (_dockSnapView) { [_dockSnapView removeFromSuperview]; _dockSnapView = nil; }
		hk_freeform_log(@"hanging thawed live for %@", _session.bundleID ?: @"?");
	}
}

- (void)detachForFullscreenTakeover
{
	HKFreeformSceneSession *sess = _session;
	_session = nil;
	_snapshotFrozen = NO;
	[self dismissWindowOnlyAnimated:YES];
	[sess invalidateBackgrounding:NO];
	[self notifyDismissed];
}

/* ---------- Persisted Geometry State ---------- */

- (BOOL)canSnapshotNormalCardFrame
{
	CGFloat scrH = UIScreen.mainScreen.bounds.size.height;
	return (_cardShadow != nil &&
	        _mode == HKFFWindowModeNormal &&
	        !_isInteracting &&
	        CGAffineTransformIsIdentity(_cardShadow.transform) &&
	        (_kbTop <= 1.0 || _kbTop >= scrH - 10.0));
}

- (void)cancelCardAnimations
{
	if (_cardShadow) [_cardShadow.layer removeAllAnimations];
	if (_cardClip) [_cardClip.layer removeAllAnimations];
	if (_session.presentationView) [_session.presentationView.layer removeAllAnimations];
}

- (void)setCardFrameClean:(CGRect)fr
{
	if (!_cardShadow) return;
	_cardShadow.transform = CGAffineTransformIdentity;
	_cardShadow.bounds = CGRectMake(0.0, 0.0, fr.size.width, fr.size.height);
	_cardShadow.center = CGPointMake(CGRectGetMidX(fr), CGRectGetMidY(fr));
}

- (CGRect)clampNormalCardFrame:(CGRect)fr screen:(CGSize)scr
{
	if (!isfinite(fr.origin.x) || !isfinite(fr.origin.y) ||
	    !isfinite(fr.size.width) || !isfinite(fr.size.height) ||
	    fr.size.width < 80.0 || fr.size.height < 100.0) {
		return [self defaultCardFrameForScreen:scr];
	}
	CGFloat w = MIN(MAX(fr.size.width, scr.width * 0.36), scr.width * 0.94);
	CGFloat h = MIN(MAX(fr.size.height, 220.0), scr.height * 0.84);
	CGFloat cx = MIN(MAX(CGRectGetMidX(fr), w * 0.5 + 8.0), scr.width - w * 0.5 - 8.0);
	CGFloat cy = MIN(MAX(CGRectGetMidY(fr), h * 0.5 + 56.0), scr.height - h * 0.5 - 44.0);
	return CGRectMake(round(cx - w * 0.5), round(cy - h * 0.5), round(w), round(h));
}

- (CGRect)initialCardFrameForScreen:(CGSize)scr
{
	CGFloat barH = kFFBarH + kFFBottomBarH;
	/* r99: bump schemaVer 4 -> 5 to discard r98 transform-corrupted persisted frames (e.g. 390x757). */
	NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:HK_FREEFORM_STATE_PATH];
	NSInteger scalePreset = [_prefs[@"defaultScale"] integerValue];
	NSInteger aspectPreset = [_prefs[@"contentAspectMode"] integerValue];
	BOOL stateValid = [st isKindOfClass:[NSDictionary class]] &&
	    [st[@"schemaVer"] integerValue] == 6 &&
	    [st[@"scalePreset"] integerValue] == scalePreset &&
	    [st[@"aspectPreset"] integerValue] == aspectPreset;
	if (stateValid &&
	    [st[@"w"] isKindOfClass:[NSNumber class]] &&
	    [st[@"h"] isKindOfClass:[NSNumber class]] &&
	    [st[@"cx"] isKindOfClass:[NSNumber class]] &&
	    [st[@"cy"] isKindOfClass:[NSNumber class]]) {
		CGFloat rw = [st[@"w"] doubleValue];
		CGFloat rh = [st[@"h"] doubleValue];
		CGFloat ratioChk = rh / MAX(rw, 1.0);
		if (isfinite(rw) && isfinite(rh) && ratioChk >= 1.05 && ratioChk <= 2.10) {
			CGFloat w = MIN(MAX(rw, scr.width * 0.36), scr.width * 0.94);
			CGFloat h = MIN(MAX(rh, 220.0), scr.height * 0.84);
			CGFloat cx = MIN(MAX([st[@"cx"] doubleValue], w / 2.0 + 8.0), scr.width - w / 2.0 - 8.0);
			CGFloat cy = MIN(MAX([st[@"cy"] doubleValue], h / 2.0 + 56.0), scr.height - h / 2.0 - 44.0);
			return CGRectMake(round(cx - w / 2.0), round(cy - h / 2.0), round(w), round(h));
		}
	}

	/* r90: fixed comfortable content aspect (16:9 default / 18:9 / screen) and 60/68/76% widths,
	 * capped at 80% of screen height with the width back-calculated so the card is never squashed. */
	CGFloat ratio = hk_freeform_scale_ratio([_prefs[@"defaultScale"] integerValue]);
	CGFloat aspect = hk_freeform_content_aspect([_prefs[@"contentAspectMode"] integerValue], scr);
	CGFloat cardW = round(scr.width * ratio);
	CGFloat contentH = round(cardW * aspect);
	CGFloat maxCardH = round(scr.height * 0.80);
	CGFloat cardH = contentH + barH;
	if (cardH > maxCardH) {
		cardH = maxCardH;
		cardW = round((cardH - barH) / MAX(aspect, 0.5));
	}
	hk_freeform_log(@"initial card %.0fx%.0f (ratio=%.2f aspect=%.2f bar=%.0f) on %.0fx%.0f",
	    cardW, cardH, ratio, aspect, barH, scr.width, scr.height);
	return CGRectMake(round((scr.width - cardW) / 2.0),
	    round(MAX(72.0, (scr.height - cardH) * 0.36)), cardW, cardH);
}

- (void)persistCardFrame:(CGRect)fr
{
	NSDictionary *st = @{
		@"schemaVer": @6,
		@"scalePreset": @([_prefs[@"defaultScale"] integerValue]),
		@"aspectPreset": @([_prefs[@"contentAspectMode"] integerValue]),
		@"w": @(fr.size.width),
		@"h": @(fr.size.height),
		@"cx": @(CGRectGetMidX(fr)),
		@"cy": @(CGRectGetMidY(fr)),
		@"dockRight": @(_dockOnRight),
		@"dockYRatio": @(_dockYRatio),
	};
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		[st writeToFile:HK_FREEFORM_STATE_PATH atomically:YES];
	});
}

/* ---------- Opening a Floating Window ---------- */

- (CGRect)defaultCardFrameForScreen:(CGSize)scr
{
	return [self initialCardFrameForScreen:scr];
}

- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight
{
	[self openBundleID:bundleID originType:HKFFOriginCorner fromRightCorner:fromRight initialFrame:CGRectZero];
}

- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight initialFrame:(CGRect)customFrame
{
	[self openBundleID:bundleID originType:HKFFOriginCorner fromRightCorner:fromRight initialFrame:customFrame];
}

- (void)openBundleID:(NSString *)bundleID originType:(HKFFOriginType)origin fromRightCorner:(BOOL)fromRight initialFrame:(CGRect)customFrame
{
	if (bundleID.length == 0) {
		return;
	}
	_originType = origin;
	_originRight = fromRight;
	if (_hostWin != nil || _session != nil) {
		[self dismissAnimated:NO];
	}

	UIWindowScene *scene = [self.delegate freeformActiveWindowScene];
	if (scene == nil) {
		hk_freeform_log(@"openBundleID(%@): no active UIWindowScene", bundleID);
		return;
	}

	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGRect cardFrame = (customFrame.size.width > 80.0 && customFrame.size.height > 120.0)
	    ? customFrame : [self initialCardFrameForScreen:scr];
	CGFloat cardW = cardFrame.size.width;
	CGFloat cardH = cardFrame.size.height;
	_kbTop = scr.height;
	_kbShiftY = 0;
	_baseCardFrame = cardFrame;
	_snapshotFrozen = NO;

	_hostWin = [[HKFreeformPassThroughWindow alloc] initWithWindowScene:scene];
	_hostWin.rootViewController = [HKFreeformRootVC new];
	_hostWin.frame = (CGRect){ CGPointZero, scr };
	_hostWin.windowLevel = 815;
	_hostWin.backgroundColor = UIColor.clearColor;
	_hostWin.opaque = NO;
	_hostWin.swallowOutsideTouch = _managedMultiMode ? NO : [_prefs[@"tapOutsideCloses"] boolValue];
	_hostWin.keyboardTop = CGFLOAT_MAX;
	_hostWin.rootViewController.view.backgroundColor = UIColor.clearColor;

	__weak HKFreeformWindowController *me = self;
	_hostWin.onTouchInside = ^{ [me handleWindowFocused:YES]; };
	_hostWin.onTouchOutside = nil;

	UIView *root = _hostWin.rootViewController.view;
	SEL hitSel = sel_registerName("setHitTestsAsOpaque:");

	if (!_managedMultiMode) {
		/* Standalone single-window mode keeps its own backdrop; multi-window uses Manager's _sharedBackdropWin. */
		_outsideTapBackdrop = [[UIControl alloc] initWithFrame:root.bounds];
		_outsideTapBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.004];
		if ([_outsideTapBackdrop.layer respondsToSelector:hitSel]) {
			((void (*)(id, SEL, BOOL))objc_msgSend)(_outsideTapBackdrop.layer, hitSel, YES);
		}
		UITapGestureRecognizer *outsideTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleOutsideTouch)];
		outsideTap.cancelsTouchesInView = NO;
		[_outsideTapBackdrop addGestureRecognizer:outsideTap];
		[root addSubview:_outsideTapBackdrop];
		[self updateOutsideBackdrop];
	}

	/* Live drag-zone preview layer (behind floating card) */
	_zonePreviewLayer = [CAShapeLayer layer];
	_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.16].CGColor;
	_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.78].CGColor;
	_zonePreviewLayer.lineWidth = 2.5;
	_zonePreviewLayer.opacity = 0.0;
	[root.layer addSublayer:_zonePreviewLayer];

	_zoneHintBadge = [UILabel new];
	_zoneHintBadge.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
	_zoneHintBadge.textAlignment = NSTextAlignmentCenter;
	_zoneHintBadge.textColor = UIColor.whiteColor;
	_zoneHintBadge.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.84];
	_zoneHintBadge.layer.cornerRadius = 15.0;
	_zoneHintBadge.layer.cornerCurve = kCACornerCurveContinuous;
	_zoneHintBadge.clipsToBounds = YES;
	_zoneHintBadge.alpha = 0.0;
	_zoneHintBadge.userInteractionEnabled = NO;
	[root addSubview:_zoneHintBadge];

	/* Outer shadow container (r100: custom hit-test expansion for outer resize brackets + explicit shadowPath) */
	_cardShadow = [[HKFreeformCardShadowView alloc] initWithFrame:cardFrame];
	_cardShadow.backgroundColor = UIColor.clearColor;
	_cardShadow.layer.shadowColor = UIColor.blackColor.CGColor;
	_cardShadow.layer.shadowOpacity = 0.28f;
	_cardShadow.layer.shadowRadius = 22.0;
	_cardShadow.layer.shadowOffset = CGSizeMake(0, 8.0);
	[root addSubview:_cardShadow];

	/* Clipped rounded Flyme window surface; r91 corner radius = device body ratio */
	_cardClip = [[UIView alloc] initWithFrame:_cardShadow.bounds];
	_cardClip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_cardClip.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.97 alpha:1], [UIColor colorWithWhite:0.12 alpha:1]);
	CGFloat initCornerR = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), cardW, scr.width);
	_cardClip.layer.cornerRadius = initCornerR;
	_cardClip.layer.cornerCurve = kCACornerCurveContinuous;
	_cardClip.layer.borderWidth = 0.8;
	_cardClip.layer.borderColor = ffw_dyn([UIColor colorWithWhite:0 alpha:0.12], [UIColor colorWithWhite:1 alpha:0.18]).CGColor;
	_cardClip.clipsToBounds = YES;
	[_cardShadow addSubview:_cardClip];
	_cardShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_cardShadow.bounds cornerRadius:initCornerR].CGPath;

	/* r93: full-bleed content viewport (zero solid top/bottom bars) */
	_contentHost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardW, cardH)];
	_contentHost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_contentHost.backgroundColor = ffw_dyn(UIColor.systemBackgroundColor, [UIColor colorWithWhite:0.08 alpha:1]);
	_contentHost.clipsToBounds = YES;
	/* r115: give the direct parent of the cross-process CALayerHost the same continuous corner
	 * clip, so a 1-frame geometry mismatch cannot tear the top R corners during IME changes. */
	_contentHost.layer.cornerRadius = initCornerR;
	_contentHost.layer.cornerCurve = kCACornerCurveContinuous;
	[_cardClip addSubview:_contentHost];

	/* r101: transparent SpringBoard tap shield over cross-process CALayerHost while unfocused,
	 * so tapping anywhere inside a lower Normal window immediately raises it above the upper window. */
	_unfocusedTapShield = [[UIControl alloc] initWithFrame:_cardClip.bounds];
	_unfocusedTapShield.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_unfocusedTapShield.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.001];
	if ([_unfocusedTapShield.layer respondsToSelector:hitSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(_unfocusedTapShield.layer, hitSel, YES);
	}
	[_unfocusedTapShield addTarget:self action:@selector(handleUnfocusedShieldTap) forControlEvents:UIControlEventTouchDown];
	_unfocusedTapShield.hidden = YES;
	[_cardClip addSubview:_unfocusedTapShield];

	/* r95: non-zero alpha + hitTestsAsOpaque:YES so backboardd routes touches to SpringBoard
	 * instead of falling straight through clearColor into the cross-process CALayerHost. */
	_topBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardW, 28.0)];
	_topBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
	_topBar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.015];
	if ([_topBar.layer respondsToSelector:hitSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(_topBar.layer, hitSel, YES);
	}
	[_cardClip addSubview:_topBar];

	UIView *pill = [[UIView alloc] initWithFrame:CGRectMake((cardW - 32) / 2, 7.0, 32, 3.5)];
	pill.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
	pill.backgroundColor = [UIColor colorWithWhite:0.90 alpha:0.55];
	pill.layer.cornerRadius = 1.75;
	pill.layer.shadowColor = UIColor.blackColor.CGColor;
	pill.layer.shadowOpacity = 0.35f;
	pill.layer.shadowRadius = 2.0;
	pill.layer.shadowOffset = CGSizeZero;
	pill.userInteractionEnabled = NO;
	[_topBar addSubview:pill];

	_barTitle = [[UILabel alloc] initWithFrame:CGRectMake(24, 14, MAX(cardW - 48, 40), 16)];
	_barTitle.autoresizingMask = UIViewAutoresizingFlexibleWidth;
	_barTitle.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightSemibold];
	_barTitle.textAlignment = NSTextAlignmentCenter;
	_barTitle.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
	_barTitle.layer.shadowColor = UIColor.blackColor.CGColor;
	_barTitle.layer.shadowOpacity = 0.45f;
	_barTitle.layer.shadowRadius = 2.0;
	_barTitle.layer.shadowOffset = CGSizeZero;
	_barTitle.lineBreakMode = NSLineBreakByTruncatingTail;
	_barTitle.alpha = 0.0;
	_barTitle.userInteractionEnabled = NO;
	[_topBar addSubview:_barTitle];

	/* Top drag strip pan (move / edge-dock / flick-close / pull-down expand) & double-tap (fullscreen) */
	UIPanGestureRecognizer *movePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleMovePan:)];
	[_topBar addGestureRecognizer:movePan];
	UITapGestureRecognizer *dblTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(expandToFullscreen)];
	dblTap.numberOfTapsRequired = 2;
	[_topBar addGestureRecognizer:dblTap];

	/* r100: Home indicator mounted on _cardShadow extending only 4pt below card (keeps Home Bar separated),
	 * using white:0.5 alpha:0.001 so hitTestsAsOpaque stays solid with zero visible box on white/dark screens. */
	CGFloat homeW = MIN(MAX(cardW - 88.0, 72.0), 160.0);
	_bottomBar = [[UIView alloc] initWithFrame:CGRectMake((cardW - homeW) / 2.0, cardH - kFFBottomHomeH + 4.0, homeW, kFFBottomHomeH)];
	_bottomBar.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
	_bottomBar.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.001];
	if ([_bottomBar.layer respondsToSelector:hitSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(_bottomBar.layer, hitSel, YES);
	}
	[_cardShadow addSubview:_bottomBar];
	CGFloat gw = MIN(MAX(homeW * 0.68, 48.0), 108.0);
	_bottomGrabber = [[UIView alloc] initWithFrame:CGRectMake((homeW - gw) / 2.0, kFFBottomHomeH - 17.0, gw, 4.0)];
	_bottomGrabber.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
	_bottomGrabber.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.78];
	_bottomGrabber.layer.cornerRadius = 2.0;
	_bottomGrabber.layer.shadowColor = UIColor.blackColor.CGColor;
	_bottomGrabber.layer.shadowOpacity = 0.40f;
	_bottomGrabber.layer.shadowRadius = 2.5;
	_bottomGrabber.layer.shadowOffset = CGSizeZero;
	_bottomGrabber.userInteractionEnabled = NO;
	[_bottomBar addSubview:_bottomGrabber];
	_bottomBar.userInteractionEnabled = YES;
	UIPanGestureRecognizer *bottomPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleBottomPan:)];
	[_bottomBar addGestureRecognizer:bottomPan];
	UITapGestureRecognizer *bottomDbl = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(expandToFullscreen)];
	bottomDbl.numberOfTapsRequired = 2;
	[_bottomBar addGestureRecognizer:bottomDbl];

	/* Start FrontBoard scene session */
	_session = [[HKFreeformSceneSession alloc] initWithBundleID:bundleID];
	_barTitle.text = _session.displayName;
	_session.onSceneInvalidated = ^{
		HKFreeformWindowController *s = me;
		if (s) {
			hk_freeform_log(@"Auto-dismissing floating window after external scene invalidation");
			[s dismissAnimated:YES];
		}
	};
	[self buildPlaceholderForSession:_session];

	/* r95: attach 52x52 resize handles directly to _cardShadow so rounded-corner clip never cuts hit zone. */
	_resizeBL = [self makeResizeCornerOnRight:NO inCardSize:cardFrame.size];
	_resizeBR = [self makeResizeCornerOnRight:YES inCardSize:cardFrame.size];
	[_cardShadow addSubview:_resizeBL];
	[_cardShadow addSubview:_resizeBR];

	_hostWin.activeHitView = _cardShadow;
	_mode = HKFFWindowModeNormal;
	_focused = YES;
	_lastFocusedAt = CFAbsoluteTimeGetCurrent();
	_activeDragHint = HKFFDragHintNone;
	_savedCardFrame = cardFrame;
	[self publishEdgeBackExclusionForEar:NO right:YES frame:CGRectZero screen:scr];
	[self notifyModeChangedFrom:HKFFWindowModeClosed to:HKFFWindowModeNormal];

	/* Spring entrance from origin (active bottom corner or top banner) */
	CGPoint originPt = (origin == HKFFOriginTop)
	    ? CGPointMake(scr.width * 0.5, 48.0)
	    : CGPointMake(fromRight ? scr.width - 30.0 : 30.0, scr.height - 30.0);
	CGPoint targetCenter = _cardShadow.center;
	_cardShadow.center = originPt;
	_cardShadow.transform = CGAffineTransformMakeScale(0.22, 0.22);
	_cardShadow.alpha = 0.0;
	_hostWin.hidden = _tempHidden;

	[UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.35
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_cardShadow.center = targetCenter;
		self->_cardShadow.transform = CGAffineTransformIdentity;
		self->_cardShadow.alpha = 1.0;
	} completion:nil];

	/* Attach live FBScene presenter (standalone owns its own timer; managed uses Manager's single timer) */
	if (!_managedMultiMode) {
		[self startKeyboardMonitor];
	}

	CGSize logicalSize = [self logicalSceneSizeForViewport:_contentHost.bounds.size];
	[_session attachWithLogicalSize:logicalSize completion:^(BOOL live, NSString *status) {
		HKFreeformWindowController *s = me;
		if (!s || !s->_session) return;
		if (live && s->_session.presentationView) {
			[s mountPresentationView:s->_session.presentationView];
			if (s->_mode == HKFFWindowModeNormal) {
				[s->_session acquireKeyboardFocus];
				/* r113: cold-launched _UISceneHostingController apps may finish scene/pid binding
				 * slightly after attach completion; retry once so IME works on the very first search. */
				dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
					HKFreeformWindowController *s2 = me;
					if (s2 && s2->_session && s2->_focused && s2->_mode == HKFFWindowModeNormal) {
						[s2->_session acquireKeyboardFocus];
					}
				});
			}
		} else {
			s->_statusLabel.text = [NSString stringWithFormat:@"%@\n%@",
			    ffw_zh() ? @"未绑定实时 FBScene（可在设置 > 小米 > 诊断与日志查看）"
			             : @"Live FBScene unavailable (check Diagnostics & Logs in Settings)",
			    status ?: @""];
		}
	}];
}

- (CGSize)logicalSceneSizeForViewport:(CGSize)vp
{
	/* r90: every app is laid out on a standard 390 pt logical width (capped by the physical
	 * width) and uniformly scaled into the viewport, so layouts and bottom bars are never squeezed. */
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat aspect = vp.height / MAX(vp.width, 1.0);
	CGFloat logicalW = MIN(390.0, scr.width);
	logicalW = MAX(logicalW, 320.0);
	CGFloat logicalH = round(logicalW * aspect);
	return CGSizeMake(round(logicalW), MAX(logicalH, 420.0));
}

- (void)detachHostedChildVC
{
	UIViewController *vc = _attachedChildVC;
	if (vc) {
		[vc willMoveToParentViewController:nil];
		[vc removeFromParentViewController];
		_attachedChildVC = nil;
	}
}

- (void)mountPresentationView:(UIView *)pv
{
	[_placeholderView removeFromSuperview];
	_placeholderView = nil;

	/* r106: wire _UISceneHostingController.sceneViewController into the responder/childVC chain
	 * so software keyboard / InputUI focus propagates cleanly on iOS 27. */
	UIViewController *hostedVC = _session.hostedViewController;
	if (hostedVC && _hostWin.rootViewController && hostedVC.parentViewController != _hostWin.rootViewController) {
		hostedVC.additionalSafeAreaInsets = UIEdgeInsetsZero;
		hostedVC.viewRespectsSystemMinimumLayoutMargins = NO;
		[_hostWin.rootViewController addChildViewController:hostedVC];
		_attachedChildVC = hostedVC;
	}
	pv.translatesAutoresizingMaskIntoConstraints = YES;
	[_contentHost addSubview:pv];
	if (hostedVC && _attachedChildVC == hostedVC) {
		[hostedVC didMoveToParentViewController:_hostWin.rootViewController];
	}
	[self layoutPresentationView];
	if (_unfocusedTapShield) [_cardClip bringSubviewToFront:_unfocusedTapShield];
	[_cardClip bringSubviewToFront:_topBar];
	[self syncUnfocusedTapShield];
	[_cardShadow bringSubviewToFront:_bottomBar];
	[_cardShadow bringSubviewToFront:_resizeBL];
	[_cardShadow bringSubviewToFront:_resizeBR];
}

- (void)updateCardShadowPathForCornerRadius:(CGFloat)cornerR
{
	if (!_cardShadow) return;
	CGRect b = _cardShadow.bounds;
	if (!isfinite(b.size.width) || !isfinite(b.size.height) || b.size.width < 10.0 || b.size.height < 10.0) {
		return;
	}
	_cardShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:cornerR].CGPath;
}

- (void)updateResizeBracketArcsForCornerRadius:(CGFloat)cardCornerR
{
	if (!_resizeBL || !_resizeBR) return;
	if (fabs(_lastBracketRadius - cardCornerR) < 0.25 && _resizeBLArc.path != NULL && _resizeBRArc.path != NULL) {
		return;
	}
	_lastBracketRadius = cardCornerR;
	CGFloat hit = 60.0;
	CGFloat out = 14.0;
	CGFloat arcR = cardCornerR + 4.5;
	if (_resizeBRArc) {
		UIBezierPath *pr = [UIBezierPath bezierPath];
		CGPoint cr = CGPointMake(hit - out - cardCornerR, hit - out - cardCornerR);
		[pr addArcWithCenter:cr radius:arcR startAngle:0.12 endAngle:(CGFloat)(M_PI_2 - 0.12) clockwise:YES];
		_resizeBRArc.path = pr.CGPath;
	}
	if (_resizeBLArc) {
		UIBezierPath *pl = [UIBezierPath bezierPath];
		CGPoint cl = CGPointMake(out + cardCornerR, hit - out - cardCornerR);
		[pl addArcWithCenter:cl radius:arcR startAngle:(CGFloat)(M_PI_2 + 0.12) endAngle:(CGFloat)(M_PI - 0.12) clockwise:YES];
		_resizeBLArc.path = pl.CGPath;
	}
}

- (void)layoutBottomBarForCardSize:(CGSize)sz
{
	if (!_bottomBar || !_bottomGrabber || !isfinite(sz.width) || !isfinite(sz.height) || sz.width < 60.0) {
		return;
	}
	/* r106: dynamically scale bottom home indicator bar width & height with card size
	 * (including keyboard-shrunk and user-resized compact windows). */
	CGFloat homeW = MIN(MAX(round(sz.width - 88.0), 64.0), 160.0);
	CGFloat gw = MIN(MAX(round(sz.width * 0.28), 38.0), 108.0);
	CGFloat gh = (sz.width < 260.0) ? 3.5 : 4.0;
	_bottomBar.frame = CGRectMake(round((sz.width - homeW) * 0.5), sz.height - kFFBottomHomeH + 4.0, homeW, kFFBottomHomeH);
	_bottomGrabber.frame = CGRectMake(round((homeW - gw) * 0.5), kFFBottomHomeH - 17.0, gw, gh);
	_bottomGrabber.layer.cornerRadius = gh * 0.5;
}

- (void)layoutPresentationView
{
	CGSize scrNow = UIScreen.mainScreen.bounds.size;
	if (_cardShadow && _cardClip) {
		CGFloat cr = hk_freeform_card_corner_radius(
		    ffw_device_corner_radius(scrNow), _cardShadow.bounds.size.width, scrNow.width);
		_cardClip.layer.cornerRadius = cr;
		_contentHost.layer.cornerRadius = cr; /* r115: keep the direct CALayerHost parent in sync */
		[self updateCardShadowPathForCornerRadius:cr];
		[self updateResizeBracketArcsForCornerRadius:cr];
		[self layoutBottomBarForCardSize:_cardShadow.bounds.size];
	}
	UIView *pv = _session.presentationView;
	if (!pv || pv.superview != _contentHost) {
		return;
	}
	if (!_cardShadow || !CGAffineTransformIsIdentity(_cardShadow.transform)) {
		return;
	}
	CGSize vp = _contentHost.bounds.size;
	if (vp.width < 10.0 || vp.height < 10.0) {
		return;
	}
	_contentHost.clipsToBounds = YES;
	CGSize logical = _session.targetLogicalSize;
	if (!isfinite(logical.width) || !isfinite(logical.height) || logical.width < 50.0 || logical.height < 50.0) {
		logical = [self logicalSceneSizeForViewport:vp];
	}
	/* r104: uniform AspectFill scaling WITHOUT resetting pv.transform = Identity mid-animation
	 * (resets snapped visual size and caused flicker during IME resize in CoolMarket/Safari). */
	CGFloat scale = MAX(vp.width / MAX(logical.width, 1.0), vp.height / MAX(logical.height, 1.0));
	if (fabs(pv.bounds.size.width - logical.width) > 0.5 ||
	    fabs(pv.bounds.size.height - logical.height) > 0.5) {
		pv.bounds = CGRectMake(0, 0, logical.width, logical.height);
	}
	pv.center = CGPointMake(vp.width / 2.0, vp.height / 2.0);
	pv.transform = CGAffineTransformMakeScale(scale, scale);
}

- (void)buildPlaceholderForSession:(HKFreeformSceneSession *)sess
{
	_placeholderView = [[UIView alloc] initWithFrame:_contentHost.bounds];
	_placeholderView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	[_contentHost addSubview:_placeholderView];

	UIImageView *ico = [[UIImageView alloc] initWithImage:ffw_app_icon(sess.bundleID)];
	ico.frame = CGRectMake(0, 0, 56, 56);
	ico.layer.cornerRadius = 14;
	ico.layer.cornerCurve = kCACornerCurveContinuous;
	ico.clipsToBounds = YES;
	ico.translatesAutoresizingMaskIntoConstraints = NO;
	[_placeholderView addSubview:ico];

	UILabel *title = [UILabel new];
	title.text = sess.displayName;
	title.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
	title.textAlignment = NSTextAlignmentCenter;
	title.translatesAutoresizingMaskIntoConstraints = NO;
	[_placeholderView addSubview:title];

	_statusLabel = [UILabel new];
	_statusLabel.text = ffw_zh() ? @"正在连接 FrontBoard 场景..." : @"Connecting to FrontBoard scene...";
	_statusLabel.font = [UIFont systemFontOfSize:12];
	_statusLabel.textColor = UIColor.secondaryLabelColor;
	_statusLabel.textAlignment = NSTextAlignmentCenter;
	_statusLabel.numberOfLines = 4;
	_statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
	[_placeholderView addSubview:_statusLabel];

	UIButton *openFull = [UIButton buttonWithType:UIButtonTypeSystem];
	[openFull setTitle:ffw_zh() ? @"全屏打开应用" : @"Open Fullscreen" forState:UIControlStateNormal];
	openFull.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
	openFull.translatesAutoresizingMaskIntoConstraints = NO;
	__weak HKFreeformWindowController *me = self;
	[openFull addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		[me expandToFullscreen];
	}] forControlEvents:UIControlEventTouchUpInside];
	[_placeholderView addSubview:openFull];

	[NSLayoutConstraint activateConstraints:@[
		[ico.centerXAnchor constraintEqualToAnchor:_placeholderView.centerXAnchor],
		[ico.centerYAnchor constraintEqualToAnchor:_placeholderView.centerYAnchor constant:-46],
		[ico.widthAnchor constraintEqualToConstant:56],
		[ico.heightAnchor constraintEqualToConstant:56],
		[title.topAnchor constraintEqualToAnchor:ico.bottomAnchor constant:12],
		[title.leadingAnchor constraintEqualToAnchor:_placeholderView.leadingAnchor constant:16],
		[title.trailingAnchor constraintEqualToAnchor:_placeholderView.trailingAnchor constant:-16],
		[_statusLabel.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],
		[_statusLabel.leadingAnchor constraintEqualToAnchor:_placeholderView.leadingAnchor constant:18],
		[_statusLabel.trailingAnchor constraintEqualToAnchor:_placeholderView.trailingAnchor constant:-18],
		[openFull.topAnchor constraintEqualToAnchor:_statusLabel.bottomAnchor constant:16],
		[openFull.centerXAnchor constraintEqualToAnchor:_placeholderView.centerXAnchor],
	]];
}

/* ---------- Corner Resize Handles ---------- */

- (UIView *)makeResizeCornerOnRight:(BOOL)right inCardSize:(CGSize)sz
{
	/* r100: 60x60 outer corner handle mounted on _cardShadow (extending 14pt outside corner for outer arc).
	 * Background uses white:0.5 alpha:0.001 so hitTestsAsOpaque stays solid with zero visible box. */
	CGFloat hit = 60.0;
	CGFloat out = 14.0;
	UIView *v = [[UIView alloc] initWithFrame:CGRectMake(right ? (sz.width - hit + out) : -out,
	    sz.height - hit + out, hit, hit)];
	v.autoresizingMask = (right ? UIViewAutoresizingFlexibleLeftMargin : UIViewAutoresizingFlexibleRightMargin)
	    | UIViewAutoresizingFlexibleTopMargin;
	v.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.001];
	SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
	if ([v.layer respondsToSelector:hitSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(v.layer, hitSel, YES);
	}
	v.tag = right ? 1 : 0;

	CAShapeLayer *arc = [CAShapeLayer layer];
	arc.fillColor = UIColor.clearColor.CGColor;
	arc.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.86].CGColor;
	arc.lineWidth = 2.8;
	arc.lineCap = kCALineCapRound;
	arc.shadowColor = UIColor.blackColor.CGColor;
	arc.shadowOpacity = 0.36f;
	arc.shadowRadius = 1.8;
	arc.shadowOffset = CGSizeZero;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat cardR = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), sz.width, scr.width);
	CGFloat arcR = cardR + 4.5;
	UIBezierPath *p = [UIBezierPath bezierPath];
	if (right) {
		[p addArcWithCenter:CGPointMake(hit - out - cardR, hit - out - cardR) radius:arcR startAngle:0.12 endAngle:(CGFloat)(M_PI_2 - 0.12) clockwise:YES];
		_resizeBRArc = arc;
	} else {
		[p addArcWithCenter:CGPointMake(out + cardR, hit - out - cardR) radius:arcR startAngle:(CGFloat)(M_PI_2 + 0.12) endAngle:(CGFloat)(M_PI - 0.12) clockwise:YES];
		_resizeBLArc = arc;
	}
	_lastBracketRadius = cardR;
	arc.path = p.CGPath;
	[v.layer addSublayer:arc];

	UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleResizePan:)];
	[v addGestureRecognizer:pan];
	return v;
}

- (void)handleResizePan:(UIPanGestureRecognizer *)gr
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	BOOL right = (gr.view.tag == 1);
	if (gr.state == UIGestureRecognizerStateBegan) {
		_isInteracting = YES;
		_resizeStartFrame = _cardShadow.frame;
		_resizeDockArmed = NO;
		_resizeFullArmed = NO;
		/* r96: inward push goes toward the OPPOSITE side of the grabbed corner (BL pushed right -> dock right). */
		_resizeDockRight = !right;
		[self.delegate freeformFireHapticSelection:NO];
		[UIView animateWithDuration:0.14 animations:^{ self->_barTitle.alpha = 1.0; }];
		return;
	}
	CGPoint t = [gr translationInView:_hostWin.rootViewController.view];
	CGPoint vel = [gr velocityInView:_hostWin.rootViewController.view];
	CGFloat dx = right ? t.x : -t.x;
	CGFloat vx = right ? vel.x : -vel.x;
	if (gr.state == UIGestureRecognizerStateChanged) {
		CGFloat startW = MAX(_resizeStartFrame.size.width, 1.0);
		CGFloat startContentH = MAX(_resizeStartFrame.size.height, 100.0);
		CGFloat contentAspect = startContentH / startW;
		/* r95: project pan translation onto the card corner diagonal so 45-deg drags feel natural. */
		CGFloat diagDelta = (dx + t.y * contentAspect) / (1.0 + contentAspect * contentAspect);
		CGFloat minW = scr.width * 0.36;
		CGFloat maxW = scr.width * 0.94;
		CGFloat fullW = scr.width * 0.92;
		CGFloat maxCardH = scr.height * 0.86;
		CGFloat rawW = startW + diagDelta;
		CGFloat newW = MIN(MAX(rawW, minW), maxW);
		/* r100: require explicit outward drag (dx > 28pt) so 90% wide cards never accidentally trigger fullscreen. */
		BOOL armFull = (dx > 28.0) && ((rawW >= fullW + 8.0) || (vx > 650.0 && newW >= scr.width * 0.88));
		BOOL armDock = !armFull && [_prefs[@"edgeDockEnabled"] boolValue] &&
		    ((rawW <= minW - 14.0) || (vx < -650.0 && newW <= minW + 24.0));
		CGFloat newH = newW * contentAspect;
		if (newH > maxCardH) {
			newH = maxCardH;
			newW = MIN(MAX(newH / contentAspect, minW), maxW);
			newH = MIN(newW * contentAspect, maxCardH);
		}
		CGFloat maxBottomH = scr.height - _resizeStartFrame.origin.y - 44.0;
		if (newH > maxBottomH) {
			newH = MAX(maxBottomH, 220.0);
			newW = MIN(MAX(newH / contentAspect, minW), maxW);
			newH = MIN(newW * contentAspect, MAX(maxBottomH, 220.0));
		}
		if (newH < 220.0) {
			newH = 220.0;
			newW = MIN(MAX(newH / contentAspect, minW), maxW);
		}
		CGFloat newX = right ? _resizeStartFrame.origin.x : (CGRectGetMaxX(_resizeStartFrame) - newW);
		newX = MIN(MAX(newX, 8.0), scr.width - newW - 8.0);
		_cardShadow.frame = CGRectMake(newX, _resizeStartFrame.origin.y, newW, newH);

		if (armDock != _resizeDockArmed || armFull != _resizeFullArmed) {
			_resizeDockArmed = armDock;
			_resizeFullArmed = armFull;
			[self.delegate freeformFireHapticSelection:(armDock || armFull)];
		}
		if (armFull) {
			CGRect fullRect = CGRectInset((CGRect){ CGPointZero, scr }, 10.0, 10.0);
			_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.16].CGColor;
			_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.82].CGColor;
			_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:fullRect cornerRadius:26.0].CGPath;
			_zonePreviewLayer.opacity = 1.0;
			_zoneHintBadge.text = ffw_zh() ? @"松手全屏展开" : @"Release for Fullscreen";
		} else if (armDock) {
			CGRect hangRect = [self hangingFrameForRight:_resizeDockRight yRatio:_hangYRatio screen:scr];
			_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.16].CGColor;
			_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.82].CGColor;
			_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:hangRect cornerRadius:18.0].CGPath;
			_zonePreviewLayer.opacity = 1.0;
			_zoneHintBadge.text = _resizeDockRight
			    ? (ffw_zh() ? @"松手挂起至右侧" : @"Release to Hang Right")
			    : (ffw_zh() ? @"松手挂起至左侧" : @"Release to Hang Left");
		} else {
			_zonePreviewLayer.opacity = 0.0;
			_zoneHintBadge.text = ffw_zh() ? @"外拉全屏 · 内推挂起" : @"Pull out: Full · Push in: Dock";
		}
		[_zoneHintBadge sizeToFit];
		CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
		_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, scr.height - 110.0, bw, 30.0);
		_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */
		[self layoutPresentationView];
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		_isInteracting = NO;
		_zonePreviewLayer.opacity = 0.0;
		[UIView animateWithDuration:0.15 animations:^{ self->_zoneHintBadge.alpha = 0.0; self->_barTitle.alpha = 0.0; }];
		BOOL doFull = _resizeFullArmed && gr.state == UIGestureRecognizerStateEnded;
		BOOL doDock = _resizeDockArmed && gr.state == UIGestureRecognizerStateEnded && [_prefs[@"edgeDockEnabled"] boolValue];
		_resizeFullArmed = NO;
		_resizeDockArmed = NO;
		if (doFull) {
			[self.delegate freeformFireHapticSelection:YES];
			[self expandToFullscreen];
			return;
		}
		if (doDock) {
			/* r102: preserve the pre-drag normal frame so tapping the hanging card restores full normal size,
			 * NOT the shrunken minW resize frame! */
			_savedCardFrame = [self clampNormalCardFrame:_resizeStartFrame screen:scr];
			_baseCardFrame = _savedCardFrame;
			_skipNextHangSnapshot = YES;
			_hangYRatio = MIN(MAX(CGRectGetMidY(_cardShadow.frame) / MAX(scr.height, 1.0), 0.12), 0.72);
			hk_freeform_log(@"resize inward hang -> right=%d (handle=%d saved=%.0fx%.0f)",
			    _resizeDockRight ? 1 : 0, right ? 1 : 0, _savedCardFrame.size.width, _savedCardFrame.size.height);
			[self.delegate freeformFireHapticSelection:YES];
			[self enterHangingOnRight:_resizeDockRight atYRatio:_hangYRatio];
			return;
		}
		if ([self canSnapshotNormalCardFrame]) {
			_savedCardFrame = [self clampNormalCardFrame:_cardShadow.frame screen:scr];
			_baseCardFrame = _savedCardFrame;
			[self persistCardFrame:_savedCardFrame];
		}
		if (_session) {
			[_session updateLogicalSize:[self logicalSceneSizeForViewport:_contentHost.bounds.size]];
		}
	}
}

/* ---------- Live Magnetic Drag-Zone Visual Feedback ---------- */

- (void)updateDragZoneHint:(HKFFDragHint)hint atCenter:(CGPoint)c screen:(CGSize)scr
{
	if (hint == _activeDragHint) {
		return;
	}
	_activeDragHint = hint;

	if (hint == HKFFDragHintNone) {
		_zonePreviewLayer.opacity = 0.0;
		[UIView animateWithDuration:0.15 animations:^{ self->_zoneHintBadge.alpha = 0.0; }];
		return;
	}

	[self.delegate freeformFireHapticSelection:NO];

	UIColor *accent = (hint == HKFFDragHintClose)
	    ? [UIColor colorWithRed:0.95 green:0.26 blue:0.24 alpha:1.0]
	    : [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:1.0];
	_zonePreviewLayer.fillColor = [accent colorWithAlphaComponent:0.16].CGColor;
	_zonePreviewLayer.strokeColor = [accent colorWithAlphaComponent:0.82].CGColor;

	CGRect rect = CGRectZero;
	CGFloat radius = 22.0;
	NSString *text = @"";
	if (hint == HKFFDragHintDockLeft || hint == HKFFDragHintDockRight) {
		BOOL r = (hint == HKFFDragHintDockRight);
		rect = [self hangingFrameForRight:r yRatio:MIN(MAX(c.y / MAX(scr.height, 1.0), 0.12), 0.72) screen:scr];
		radius = 18.0;
		text = r
		    ? (ffw_zh() ? @"松手挂起至右侧" : @"Release to Hang Right")
		    : (ffw_zh() ? @"松手挂起至左侧" : @"Release to Hang Left");
	} else if (hint == HKFFDragHintFullscreen) {
		rect = CGRectInset((CGRect){ CGPointZero, scr }, 10.0, 10.0);
		radius = 36.0;
		text = ffw_zh() ? @"松手展开全屏" : @"Release for Fullscreen";
	} else if (hint == HKFFDragHintClose) {
		rect = CGRectMake((scr.width - 140.0) / 2.0, 56.0, 140.0, 38.0);
		radius = 19.0;
		text = ffw_zh() ? @"松手关闭小窗" : @"Release to Close";
	}

	_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius].CGPath;
	_zonePreviewLayer.opacity = 1.0;

	_zoneHintBadge.text = text;
	[_zoneHintBadge sizeToFit];
	CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
	CGFloat by = (hint == HKFFDragHintClose) ? 104.0 : (scr.height - 110.0);
	_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, by, bw, 30.0);
	[UIView animateWithDuration:0.14 animations:^{ self->_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */ }];
}

/* ---------- Move, Edge-Dock, Flick-Dismiss, Pull-Expand ---------- */

- (void)handleMovePan:(UIPanGestureRecognizer *)gr
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	UIView *root = _hostWin.rootViewController.view;
	if (gr.state == UIGestureRecognizerStateBegan) {
		_isInteracting = YES;
		_dragStartCenter = _cardShadow.center;
		[self handleWindowFocused:YES];
		[UIView animateWithDuration:0.14 animations:^{ self->_barTitle.alpha = 1.0; }];
		return;
	}
	CGPoint t = [gr translationInView:root];
	CGPoint v = [gr velocityInView:root];
	if (gr.state == UIGestureRecognizerStateChanged) {
		CGPoint c = CGPointMake(_dragStartCenter.x + t.x, _dragStartCenter.y + t.y);
		_cardShadow.center = c;

		HKFFDragHint hint = HKFFDragHintNone;
		if (c.y < 110.0) {
			hint = HKFFDragHintClose;
		} else if (c.y > scr.height * 0.84) {
			hint = HKFFDragHintFullscreen;
		} else if ([_prefs[@"edgeDockEnabled"] boolValue]) {
			if (c.x < 56.0) hint = HKFFDragHintDockLeft;
			else if (c.x > scr.width - 56.0) hint = HKFFDragHintDockRight;
		}
		[self updateDragZoneHint:hint atCenter:c screen:scr];
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		_isInteracting = NO;
		CGPoint c = _cardShadow.center;
		HKFFDragHint chosen = _activeDragHint;
		[self updateDragZoneHint:HKFFDragHintNone atCenter:c screen:scr];
		[UIView animateWithDuration:0.20 animations:^{ self->_barTitle.alpha = 0.0; }];

		if (chosen == HKFFDragHintClose || (v.y < -900.0 && c.y < scr.height * 0.28)) {
			[self.delegate freeformFireHapticSelection:YES];
			[self dismissAnimated:YES];
			return;
		}
		if (chosen == HKFFDragHintFullscreen) {
			[self.delegate freeformFireHapticSelection:YES];
			[self expandToFullscreen];
			return;
		}
		if (chosen == HKFFDragHintDockLeft || chosen == HKFFDragHintDockRight) {
			_hangYRatio = MIN(MAX(c.y / MAX(scr.height, 1.0), 0.12), 0.72);
			[self.delegate freeformFireHapticSelection:YES];
			[self enterHangingOnRight:(chosen == HKFFDragHintDockRight) atYRatio:_hangYRatio];
			return;
		}

		/* Clamp smoothly within safe screen bounds (44 pt bottom clears iOS Home Bar) */
		CGFloat hw = _cardShadow.bounds.size.width / 2.0;
		CGFloat hh = _cardShadow.bounds.size.height / 2.0;
		CGFloat cx = MIN(MAX(c.x, hw + 8.0), scr.width - hw - 8.0);
		CGFloat cy = MIN(MAX(c.y, hh + 56.0), scr.height - hh - 44.0);
		[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.2
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			self->_cardShadow.center = CGPointMake(cx, cy);
		} completion:^(BOOL finished) {
			(void)finished;
			if ([self canSnapshotNormalCardFrame]) {
				self->_savedCardFrame = [self clampNormalCardFrame:self->_cardShadow.frame screen:scr];
				self->_baseCardFrame = self->_savedCardFrame;
				[self persistCardFrame:self->_savedCardFrame];
			}
		}];
	}
}

/* ---------- r97: 3-Stage Hanging Mini-Window & EdgeHidden Ear ---------- */

- (CGRect)hangingFrameForRight:(BOOL)right yRatio:(CGFloat)yRatio screen:(CGSize)scr
{
	CGFloat w = round(scr.width * 0.28);
	CGFloat aspect = (_savedCardFrame.size.width > 10.0)
	    ? (_savedCardFrame.size.height / _savedCardFrame.size.width) : 1.56;
	aspect = MIN(MAX(aspect, 1.25), 1.78);
	CGFloat h = MIN(round(w * aspect), 196.0);
	CGFloat margin = 10.0;
	CGFloat x = right ? (scr.width - w - margin) : margin;
	CGFloat y = round(yRatio * scr.height - h * 0.5);
	CGFloat maxY = MAX(scr.height - h - 96.0, 68.0); /* keep clear of bottom R-corner trigger & Home Bar */
	y = MIN(MAX(y, 68.0), maxY);
	return CGRectMake(x, y, w, h);
}

- (CGRect)edgeEarFrameForRight:(BOOL)right yRatio:(CGFloat)yRatio screen:(CGSize)scr
{
	/* Visual capsule 28x64 tucked 10pt offscreen -> 18x64 visible (clears Douyin right buttons). */
	CGFloat ew = 28.0, eh = 64.0;
	CGFloat x = right ? (scr.width - ew + 10.0) : -10.0;
	CGFloat y = round(yRatio * scr.height - eh * 0.5);
	y = MIN(MAX(y, 96.0), scr.height - eh - 110.0);
	return CGRectMake(x, y, ew, eh);
}

- (void)ensureHangingOverlay
{
	if (!_cardClip) return;
	if (_hangingOverlay == nil) {
		_hangingOverlay = [[UIControl alloc] initWithFrame:_cardClip.bounds];
		_hangingOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		_hangingOverlay.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.015];
		SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
		if ([_hangingOverlay.layer respondsToSelector:hitSel]) {
			((void (*)(id, SEL, BOOL))objc_msgSend)(_hangingOverlay.layer, hitSel, YES);
		}
		UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(restoreFromHangingToNormal)];
		[_hangingOverlay addGestureRecognizer:tap];
		UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleHangingPan:)];
		[_hangingOverlay addGestureRecognizer:pan];
		UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleHangingLongPress:)];
		lp.minimumPressDuration = 0.55;
		[_hangingOverlay addGestureRecognizer:lp];
		[_cardClip addSubview:_hangingOverlay];
	}
	_hangingOverlay.frame = _cardClip.bounds;
	[_cardClip bringSubviewToFront:_hangingOverlay];
	_hangingOverlay.hidden = NO;
}

- (void)ensureEdgeEarViewOnRight:(BOOL)right frame:(CGRect)earFrame
{
	if (!_hostWin) return;
	if (_edgeEarView == nil) {
		_edgeEarView = [[HKEdgeEarView alloc] initWithFrame:earFrame];
		_edgeEarView.backgroundColor = UIColor.clearColor;
		UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
		blur.frame = _edgeEarView.bounds;
		blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		blur.layer.cornerRadius = 12.0;
		blur.layer.cornerCurve = kCACornerCurveContinuous;
		blur.layer.borderWidth = 0.5;
		blur.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.42].CGColor;
		blur.clipsToBounds = YES;
		blur.userInteractionEnabled = NO;
		[_edgeEarView addSubview:blur];
		_earTabVisual = blur;

		_earBar = [[UIView alloc] initWithFrame:CGRectZero];
		_earBar.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.18 alpha:0.65], [UIColor colorWithWhite:1.0 alpha:0.82]);
		_earBar.layer.cornerRadius = 1.75;
		_earBar.userInteractionEnabled = NO;
		[_edgeEarView addSubview:_earBar];

		_earDot = [[UIView alloc] initWithFrame:CGRectZero];
		_earDot.backgroundColor = [UIColor colorWithRed:0.18 green:0.78 blue:0.44 alpha:1.0];
		_earDot.layer.cornerRadius = 3.0;
		_earDot.userInteractionEnabled = NO;
		[_edgeEarView addSubview:_earDot];

		UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleEdgeEarTap)];
		[_edgeEarView addGestureRecognizer:tap];
		UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEdgeEarPan:)];
		[_edgeEarView addGestureRecognizer:pan];
		UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleHangingLongPress:)];
		lp.minimumPressDuration = 0.55;
		[_edgeEarView addGestureRecognizer:lp];
		[_hostWin.rootViewController.view addSubview:_edgeEarView];
	}
	_edgeEarView.onRight = right;
	_edgeEarView.frame = earFrame;
	CGFloat barX = right ? 7.0 : (earFrame.size.width - 10.5);
	_earBar.frame = CGRectMake(barX, (earFrame.size.height - 26.0) * 0.5, 3.5, 26.0);
	_earDot.frame = CGRectMake(barX - 1.25, 10.0, 6.0, 6.0);
}

- (void)enterHangingOnRight:(BOOL)right atYRatio:(CGFloat)yRatio
{
	if (!_cardShadow || !_hostWin) return;
	if (_skipNextHangSnapshot) {
		_skipNextHangSnapshot = NO;
	} else if ([self canSnapshotNormalCardFrame]) {
		_savedCardFrame = [self clampNormalCardFrame:_cardShadow.frame screen:UIScreen.mainScreen.bounds.size];
		_baseCardFrame = _savedCardFrame;
	}
	[self cancelCardAnimations];
	HKFFWindowMode oldMode = _mode;
	BOOL fromHidden = (oldMode == HKFFWindowModeEdgeHidden);
	_suspendGen++; /* cancel any pending deep-background timer */
	_mode = HKFFWindowModeHanging;
	_dockOnRight = right;
	_hangYRatio = MIN(MAX(yRatio, 0.12), 0.72);
	_hostWin.swallowOutsideTouch = NO;
	_hostWin.allowKeyWindow = NO;
	if (_hostWin.isKeyWindow) [_hostWin resignKeyWindow];
	[self updateOutsideBackdrop];
	[_session dismissKeyboardForScene];
	_kbFromNotification = NO;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	_preHangKbTop = (_kbTop < scr.height - 10.0) ? _kbTop : scr.height;
	if (_kbTop < scr.height - 10.0) {
		__weak HKFreeformWindowController *meKb = self;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			HKFreeformWindowController *s = meKb;
			if (s && s->_mode != HKFFWindowModeNormal) {
				s->_kbFromNotification = NO;
				[s applyKeyboardTop:[s detectKeyboardTopForScreen:UIScreen.mainScreen.bounds.size]];
			}
		});
	}
	CGRect dst = [self hangingFrameForRight:right yRatio:_hangYRatio screen:scr];
	if ([self.delegate respondsToSelector:@selector(freeformWindowController:suggestedHangingFrameForRight:yRatio:cardSize:)]) {
		CGRect sug = [self.delegate freeformWindowController:self suggestedHangingFrameForRight:right yRatio:_hangYRatio cardSize:dst.size];
		if (sug.size.width > 40.0) {
			dst = sug;
			_hangYRatio = MIN(MAX(CGRectGetMidY(dst) / MAX(scr.height, 1.0), 0.12), 0.72);
		}
	}
	BOOL canLive = ![self.delegate respondsToSelector:@selector(freeformWindowControllerCanLiveRender:)] ||
	    [self.delegate freeformWindowControllerCanLiveRender:self];
	if (fromHidden) {
		if (canLive) {
			_snapshotFrozen = NO;
			[_session setSceneSuspended:NO deepBackground:NO];
		} else {
			_snapshotFrozen = YES;
			[_session setSceneSuspended:YES deepBackground:NO];
		}
	} else if (!canLive) {
		[self setHangingSnapshotFrozen:YES];
	}
	[self publishEdgeBackExclusionForEar:NO right:right frame:CGRectZero screen:scr];
	[self notifyModeChangedFrom:oldMode to:HKFFWindowModeHanging];

	_cardShadow.hidden = NO;
	_cardShadow.transform = CGAffineTransformIdentity;
	_topBar.hidden = YES;
	_bottomBar.hidden = YES;
	_resizeBL.hidden = YES;
	_resizeBR.hidden = YES;
	[self ensureHangingOverlay];
	_hostWin.activeHitView = _cardShadow;

	[UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.25
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		if (self->_edgeEarView) self->_edgeEarView.alpha = 0.0;
		self->_cardShadow.bounds = CGRectMake(0.0, 0.0, dst.size.width, dst.size.height);
		self->_cardShadow.center = CGPointMake(CGRectGetMidX(dst), CGRectGetMidY(dst));
		self->_cardShadow.alpha = 1.0;
		self->_cardShadow.layer.shadowOpacity = 0.28f;
		self->_cardShadow.layer.shadowRadius = 16.0;
		[self layoutPresentationView];
	} completion:^(BOOL finished) {
		(void)finished;
		if (self->_mode == HKFFWindowModeHanging) {
			if (self->_edgeEarView) self->_edgeEarView.hidden = YES;
			if (self->_dockSnapView) { [self->_dockSnapView removeFromSuperview]; self->_dockSnapView = nil; }
			if (self->_kbTop < scr.height - 10.0) {
				[self applyKeyboardTop:self->_kbTop];
			}
		}
	}];
	hk_freeform_log(@"enter hanging right=%d dst=%.0f,%.0f %.0fx%.0f",
	    right ? 1 : 0, dst.origin.x, dst.origin.y, dst.size.width, dst.size.height);
}

- (void)enterEdgeHiddenOnRight:(BOOL)right atYRatio:(CGFloat)yRatio
{
	if (!_cardShadow || !_hostWin || _mode == HKFFWindowModeEdgeHidden) return;
	if ([self canSnapshotNormalCardFrame]) {
		_savedCardFrame = [self clampNormalCardFrame:_cardShadow.frame screen:UIScreen.mainScreen.bounds.size];
		_baseCardFrame = _savedCardFrame;
	}
	CGSize scr = UIScreen.mainScreen.bounds.size;
	[self cancelCardAnimations];
	HKFFWindowMode oldMode = _mode;
	_mode = HKFFWindowModeEdgeHidden;
	_dockOnRight = right;
	_dockYRatio = MIN(MAX(yRatio, 0.14), 0.80);
	_hostWin.swallowOutsideTouch = NO;
	_hostWin.allowKeyWindow = NO;
	if (_hostWin.isKeyWindow) [_hostWin resignKeyWindow];
	[self updateOutsideBackdrop];
	[_session dismissKeyboardForScene];
	_kbFromNotification = NO;
	if (_kbTop < scr.height - 10.0) {
		__weak HKFreeformWindowController *meKb = self;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			HKFreeformWindowController *s = meKb;
			if (s && s->_mode != HKFFWindowModeNormal) {
				s->_kbFromNotification = NO;
				[s applyKeyboardTop:[s detectKeyboardTopForScreen:UIScreen.mainScreen.bounds.size]];
			}
		});
	}

	/* Capture a lightweight snapshot for instant animation before suspending live scene */
	if (_dockSnapView) { [_dockSnapView removeFromSuperview]; _dockSnapView = nil; }
	if (_contentHost && _contentHost.bounds.size.width > 20) {
		_dockSnapView = [_contentHost snapshotViewAfterScreenUpdates:NO];
		if (_dockSnapView) {
			_dockSnapView.frame = _contentHost.bounds;
			_dockSnapView.contentMode = UIViewContentModeScaleAspectFill;
			_dockSnapView.clipsToBounds = YES;
			_dockSnapView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
			_dockSnapView.userInteractionEnabled = NO;
			[_contentHost addSubview:_dockSnapView];
		}
	}

	CGRect earFrame = [self edgeEarFrameForRight:right yRatio:_dockYRatio screen:scr];
	if (!_managedMultiMode) {
		[self ensureEdgeEarViewOnRight:right frame:earFrame];
		_edgeEarView.alpha = 0.0;
		_edgeEarView.hidden = NO;
		_hostWin.activeHitView = _edgeEarView;
		[self publishEdgeBackExclusionForEar:YES right:right frame:earFrame screen:scr];
	} else {
		_hostWin.activeHitView = nil;
	}
	[self notifyModeChangedFrom:oldMode to:HKFFWindowModeEdgeHidden];

	/* Immediately occlude + deactivate presenter + release keep-alive (zero idle GPU burn!) */
	[_session setSceneSuspended:YES deepBackground:NO];
	NSUInteger gen = ++_suspendGen;
	__weak HKFreeformWindowController *me = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		HKFreeformWindowController *s = me;
		if (s && s->_suspendGen == gen && s->_mode == HKFFWindowModeEdgeHidden && s->_session) {
			[s->_session setSceneSuspended:YES deepBackground:YES];
		}
	});

	[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0.25
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_cardShadow.center = CGPointMake(right ? (scr.width + 20.0) : -20.0, CGRectGetMidY(earFrame));
		self->_cardShadow.transform = CGAffineTransformMakeScale(0.18, 0.30);
		self->_cardShadow.alpha = 0.0;
		self->_edgeEarView.alpha = 1.0;
	} completion:^(BOOL finished) {
		(void)finished;
		if (self->_mode == HKFFWindowModeEdgeHidden) {
			self->_cardShadow.hidden = YES;
			self->_cardShadow.transform = CGAffineTransformIdentity;
		}
	}];
	hk_freeform_log(@"enter edge-hidden right=%d ear=%.0f,%.0f %.0fx%.0f",
	    right ? 1 : 0, earFrame.origin.x, earFrame.origin.y, earFrame.size.width, earFrame.size.height);
}

- (void)restoreFromHangingToNormal
{
	if (!_cardShadow || !_hostWin || _mode == HKFFWindowModeNormal) return;
	HKFFWindowMode oldMode = _mode;
	BOOL fromHidden = (oldMode == HKFFWindowModeEdgeHidden);
	_suspendGen++;
	_mode = HKFFWindowModeNormal;
	_snapshotFrozen = NO;
	_lastFocusedAt = CFAbsoluteTimeGetCurrent();
	_lastRestoreAt = _lastFocusedAt;
	_hostWin.swallowOutsideTouch = _managedMultiMode ? NO : [_prefs[@"tapOutsideCloses"] boolValue];
	[self updateOutsideBackdrop];
	[self.delegate freeformFireHapticSelection:NO];
	[self publishEdgeBackExclusionForEar:NO right:_dockOnRight frame:CGRectZero screen:UIScreen.mainScreen.bounds.size];

	if (fromHidden || _session.isSuspended) {
		[_session setSceneSuspended:NO deepBackground:NO];
	} else {
		[_session ensureLiveAndActive];
	}
	[self notifyModeChangedFrom:oldMode to:HKFFWindowModeNormal];
	if (_hangingOverlay) _hangingOverlay.hidden = YES;
	_topBar.hidden = NO;
	_bottomBar.hidden = NO;
	_resizeBL.hidden = NO;
	_resizeBR.hidden = NO;
	_hostWin.hidden = NO;
	_hostWin.userInteractionEnabled = YES;
	_cardShadow.hidden = NO;
	_cardShadow.userInteractionEnabled = YES;
	_cardShadow.alpha = 1.0;
	_hostWin.activeHitView = _cardShadow;
	[self cancelCardAnimations];
	CGSize scrNow = UIScreen.mainScreen.bounds.size;
	CGRect rawDst = (_savedCardFrame.size.width > 80.0) ? _savedCardFrame : _baseCardFrame;
	CGRect dst = [self clampNormalCardFrame:rawDst screen:scrNow];
	_cardShadow.transform = CGAffineTransformIdentity;

	[UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.3
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		if (self->_edgeEarView) self->_edgeEarView.alpha = 0.0;
		if (self->_dockSnapView) self->_dockSnapView.alpha = 0.0;
		self->_cardShadow.bounds = CGRectMake(0.0, 0.0, dst.size.width, dst.size.height);
		self->_cardShadow.center = CGPointMake(CGRectGetMidX(dst), CGRectGetMidY(dst));
		self->_cardShadow.alpha = 1.0;
		self->_cardShadow.layer.shadowOpacity = 0.30f;
		self->_cardShadow.layer.shadowRadius = 24.0;
		[self->_cardShadow layoutIfNeeded];
		[self layoutPresentationView];
	} completion:^(BOOL finished) {
		(void)finished;
		if (self->_dockSnapView) { [self->_dockSnapView removeFromSuperview]; self->_dockSnapView = nil; }
		if (self->_mode == HKFFWindowModeNormal) {
			if (self->_edgeEarView) self->_edgeEarView.hidden = YES;
			self->_savedCardFrame = dst;
			self->_baseCardFrame = dst;
			[self handleWindowFocused:YES];
			[self applyKeyboardTop:self->_kbTop];
		}
	}];
	hk_freeform_log(@"restored to normal (fromHidden=%d preKb=%.0f)", fromHidden ? 1 : 0, _preHangKbTop);
}

- (void)handleHangingPan:(UIPanGestureRecognizer *)gr
{
	if (!_cardShadow || _mode != HKFFWindowModeHanging) return;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	UIView *root = _hostWin.rootViewController.view;
	if (gr.state == UIGestureRecognizerStateBegan) {
		_isInteracting = YES;
		_hangDragStartCenter = _cardShadow.center;
		return;
	}
	CGPoint t = [gr translationInView:root];
	CGPoint v = [gr velocityInView:root];
	if (gr.state == UIGestureRecognizerStateChanged) {
		CGPoint c = CGPointMake(_hangDragStartCenter.x + t.x, _hangDragStartCenter.y + t.y);
		_cardShadow.center = c;
		BOOL nearRight = (c.x > scr.width - 42.0);
		BOOL nearLeft = (c.x < 42.0);
		if (c.y < 92.0) {
			_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.95 green:0.26 blue:0.24 alpha:0.18].CGColor;
			_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.95 green:0.26 blue:0.24 alpha:0.85].CGColor;
			_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectMake((scr.width - 140) / 2, 56, 140, 38) cornerRadius:19].CGPath;
			_zonePreviewLayer.opacity = 1.0;
			_zoneHintBadge.text = ffw_zh() ? @"松手关闭小窗" : @"Release to Close";
			[_zoneHintBadge sizeToFit];
			CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
			_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, 104.0, bw, 30.0);
			_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */
		} else if (nearRight || nearLeft) {
			CGRect earR = [self edgeEarFrameForRight:nearRight yRatio:MIN(MAX(c.y / MAX(scr.height, 1.0), 0.14), 0.80) screen:scr];
			_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.18].CGColor;
			_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.85].CGColor;
			_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:earR cornerRadius:12].CGPath;
			_zonePreviewLayer.opacity = 1.0;
			_zoneHintBadge.text = ffw_zh() ? @"松手贴边隐藏" : @"Release to Hide at Edge";
			[_zoneHintBadge sizeToFit];
			CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
			_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, scr.height - 110.0, bw, 30.0);
			_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */
		} else {
			_zonePreviewLayer.opacity = 0.0;
			_zoneHintBadge.alpha = 0.0;
		}
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		_isInteracting = NO;
		_zonePreviewLayer.opacity = 0.0;
		_zoneHintBadge.alpha = 0.0;
		CGPoint c = _cardShadow.center;
		if (gr.state == UIGestureRecognizerStateEnded && c.y < 92.0) {
			[self.delegate freeformFireHapticSelection:YES];
			[self dismissAnimated:YES upwardClose:YES velocityY:v.y];
			return;
		}
		BOOL hideRight = (c.x > scr.width - 26.0) || (c.x > scr.width - 80.0 && v.x > 550.0);
		BOOL hideLeft  = (c.x < 26.0) || (c.x < 80.0 && v.x < -550.0);
		if (gr.state == UIGestureRecognizerStateEnded && (hideRight || hideLeft)) {
			[self.delegate freeformFireHapticSelection:YES];
			[self enterEdgeHiddenOnRight:hideRight atYRatio:(c.y / MAX(scr.height, 1.0))];
			return;
		}
		BOOL snapRight = (c.x >= scr.width * 0.5);
		_dockOnRight = snapRight;
		_hangYRatio = MIN(MAX(c.y / MAX(scr.height, 1.0), 0.12), 0.72);
		CGRect dst = [self hangingFrameForRight:snapRight yRatio:_hangYRatio screen:scr];
		[UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0.2
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			self->_cardShadow.frame = dst;
		} completion:nil];
	}
}

- (void)handleHangingLongPress:(UILongPressGestureRecognizer *)gr
{
	if (gr.state == UIGestureRecognizerStateBegan) {
		[self.delegate freeformFireHapticSelection:YES];
		NSUInteger total = [self.delegate respondsToSelector:@selector(freeformWindowControllerTotalCount)]
		    ? [self.delegate freeformWindowControllerTotalCount] : 1;
		if (total >= 2 && [self.delegate respondsToSelector:@selector(freeformWindowControllerDidRequestCloseAll:)] && _hostWin.rootViewController) {
			UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
			__weak HKFreeformWindowController *me = self;
			[ac addAction:[UIAlertAction actionWithTitle:(ffw_zh() ? @"关闭当前小窗" : @"Close This Window") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
				(void)a;
				[me dismissAnimated:YES];
			}]];
			[ac addAction:[UIAlertAction actionWithTitle:(ffw_zh() ? @"全部关闭" : @"Close All") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
				(void)a;
				[me.delegate freeformWindowControllerDidRequestCloseAll:me];
			}]];
			[ac addAction:[UIAlertAction actionWithTitle:(ffw_zh() ? @"取消" : @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
			[_hostWin.rootViewController presentViewController:ac animated:YES completion:nil];
			return;
		}
		[self dismissAnimated:YES];
	}
}

- (void)handleEdgeEarTap
{
	[self restoreFromHangingToNormal];
}

- (void)handleEdgeEarPan:(UIPanGestureRecognizer *)gr
{
	if (!_edgeEarView || _mode != HKFFWindowModeEdgeHidden) return;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	UIView *root = _hostWin.rootViewController.view;
	if (gr.state == UIGestureRecognizerStateBegan) {
		_isInteracting = YES;
		_earDragStartCenter = _edgeEarView.center;
		return;
	}
	CGPoint loc = [gr locationInView:root];
	CGPoint t = [gr translationInView:root];
	CGPoint v = [gr velocityInView:root];
	CGFloat inward = _dockOnRight ? -t.x : t.x;
	CGFloat vIn = _dockOnRight ? -v.x : v.x;
	if (gr.state == UIGestureRecognizerStateChanged) {
		if (inward > 24.0) {
			CGRect rawPreview = (_savedCardFrame.size.width > 80.0) ? _savedCardFrame : _baseCardFrame;
			CGRect preview = [self clampNormalCardFrame:rawPreview screen:scr];
			_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.14].CGColor;
			_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.80].CGColor;
			_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:preview cornerRadius:18].CGPath;
			_zonePreviewLayer.opacity = 1.0;
			_zoneHintBadge.text = ffw_zh() ? @"松手恢复原小窗" : @"Release to Restore Window";
			[_zoneHintBadge sizeToFit];
			CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
			_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, scr.height - 110.0, bw, 30.0);
			_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */
		} else {
			CGFloat ny = MIN(MAX(loc.y, 128.0), scr.height - 142.0);
			_edgeEarView.center = CGPointMake(_earDragStartCenter.x, ny);
			_dockYRatio = ny / MAX(scr.height, 1.0);
			_zonePreviewLayer.opacity = 0.0;
			_zoneHintBadge.alpha = 0.0;
		}
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		_isInteracting = NO;
		_zonePreviewLayer.opacity = 0.0;
		_zoneHintBadge.alpha = 0.0;
		if (gr.state == UIGestureRecognizerStateEnded && (inward >= 24.0 || vIn > 650.0)) {
			[self restoreFromHangingToNormal];
			return;
		}
		/* Reposition along edge (or cross to opposite edge) */
		BOOL nowRight = (loc.x >= scr.width * 0.5);
		_dockOnRight = nowRight;
		_dockYRatio = MIN(MAX(loc.y / MAX(scr.height, 1.0), 0.14), 0.80);
		CGRect dst = [self edgeEarFrameForRight:nowRight yRatio:_dockYRatio screen:scr];
		_edgeEarView.onRight = nowRight;
		[self publishEdgeBackExclusionForEar:YES right:nowRight frame:dst screen:scr];
		[UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0.2
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			self->_edgeEarView.frame = dst;
			CGFloat barX = nowRight ? 7.0 : (dst.size.width - 10.5);
			self->_earBar.frame = CGRectMake(barX, (dst.size.height - 26.0) * 0.5, 3.5, 26.0);
			self->_earDot.frame = CGRectMake(barX - 1.25, 10.0, 6.0, 6.0);
		} completion:nil];
	}
}

/* ---------- Focus, Keyboard Avoidance & Teardown ---------- */

- (void)handleUnfocusedShieldTap
{
	hk_freeform_log(@"shield tap -> raise %@", _session.bundleID ?: @"?");
	[self handleWindowFocused:YES];
}

- (void)handleWindowFocused:(BOOL)focused
{
	if (_managedMultiMode && focused) {
		_lastFocusedAt = CFAbsoluteTimeGetCurrent();
		if ([self.delegate respondsToSelector:@selector(freeformWindowControllerDidRequestFocus:)]) {
			[self.delegate freeformWindowControllerDidRequestFocus:self];
			return;
		}
	}
	if (_focused == focused) return;
	_focused = focused;
	if (focused && _mode == HKFFWindowModeNormal) {
		[_session acquireKeyboardFocus];
	} else {
		[_session releaseKeyboardFocus];
	}
	[self updateFocusAppearance];
}

- (void)updateFocusAppearance
{
	if (!_cardShadow || _mode != HKFFWindowModeNormal) return;
	/* r100: dimWhenUnfocused removed (single-active default + CALayerHost dimming degrades contrast). */
	if (_cardShadow.alpha < 0.99) {
		[UIView animateWithDuration:0.18 animations:^{
			self->_cardShadow.alpha = 1.0;
		}];
	}
}

- (void)keyboardWillChange:(NSNotification *)note
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	if ([note.name isEqualToString:UIKeyboardWillHideNotification]) {
		_kbFromNotification = NO;
		_kbMissTicks = 0;
		[self applyKeyboardTop:scr.height];
		return;
	}
	CGRect kbEnd = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
	/* r116: ignore transient full-screen host frames (y=0, h>=65% screen); these are
	 * handed out during the app-switch/fullscreen transition, not real keyboards. */
	if (isfinite(kbEnd.origin.y) && kbEnd.origin.y < 120.0 &&
	    isfinite(kbEnd.size.height) && kbEnd.size.height >= scr.height * 0.65) {
		return;
	}
	BOOL kbVisible = isfinite(kbEnd.origin.y) && isfinite(kbEnd.size.height) &&
	    kbEnd.origin.y >= 120.0 && kbEnd.origin.y < scr.height - 10.0 &&
	    kbEnd.size.height > 60.0 && kbEnd.size.height < scr.height * 0.65;
	_kbFromNotification = kbVisible;
	_kbMissTicks = 0;
	[self applyKeyboardTop:(kbVisible ? kbEnd.origin.y : scr.height)];
}

/* r91: keyboard avoidance for the floating window. The keyboard may belong to the hosted app
 * (another process), so SpringBoard might not always post the notifications; a light 0.25 s
 * scan of SpringBoard's own keyboard windows while the card is visible covers that case. */
- (void)startKeyboardMonitor
{
	[_kbTimer invalidate];
	__weak HKFreeformWindowController *me = self;
	_kbTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
		(void)t;
		[me kbTick];
	}];
	[NSRunLoop.mainRunLoop addTimer:_kbTimer forMode:NSRunLoopCommonModes];
}

- (CGFloat)detectKeyboardTopForScreen:(CGSize)scr
{
	CGFloat top = scr.height;
	for (UIWindow *w in UIApplication.sharedApplication.windows) {
		if (!w || w.hidden || w.alpha < 0.02) continue;
		NSString *cn = NSStringFromClass(w.class);
		BOOL isKeyboard = [cn containsString:@"Keyboard"] || [cn containsString:@"TextEffects"];
		if (!isKeyboard) continue;
		CGRect f = w.frame;
		if (f.size.height < 120.0 || f.size.height > scr.height * 0.65) continue;
		if (f.size.width < scr.width * 0.85) continue;
		if (f.origin.y < top) top = f.origin.y;
	}
	return top;
}

- (void)kbTick
{
	if (!_cardShadow || _mode == HKFFWindowModeClosed || _mode == HKFFWindowModeEdgeHidden || _isInteracting) return;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat detected = [self detectKeyboardTopForScreen:scr];
	if (detected < scr.height - 10.0) {
		_kbMissTicks = 0;
		if (detected < _kbTop - 1.0) {
			[self applyKeyboardTop:detected];
		}
		return;
	}
	/* r95: when the keyboard height came from a SpringBoard notification, do NOT snap the card
	 * back down just because UIRemoteKeyboardWindow is full-screen or absent from SB windows. */
	if (_kbFromNotification) {
		_kbMissTicks = 0;
		return;
	}
	if (_kbTop < scr.height - 10.0) {
		if (++_kbMissTicks >= 2) {
			_kbMissTicks = 0;
			[self applyKeyboardTop:scr.height];
		}
	} else {
		_kbMissTicks = 0;
	}
}

- (void)applyExternalKeyboardTop:(CGFloat)top isFocusedNormal:(BOOL)isFocusedNormal
{
	if (_mode == HKFFWindowModeClosed || _mode == HKFFWindowModeEdgeHidden || _isInteracting) return;
	if (_mode == HKFFWindowModeNormal && !isFocusedNormal) {
		/* Non-focused Normal window: softly dim & avoid keyboard top instead of fighting focus */
		CGSize scr = UIScreen.mainScreen.bounds.size;
		if (top < scr.height - 10.0 && _cardShadow && CGRectGetMaxY(_cardShadow.frame) > top - 8.0) {
			CGRect t = _cardShadow.frame;
			CGFloat wantY = MAX(58.0, top - 8.0 - t.size.height);
			t.origin.y = MIN(t.origin.y, wantY); /* r116: never move a card downward */
			[UIView animateWithDuration:0.22 animations:^{
				self->_cardShadow.frame = t;
				self->_cardShadow.alpha = 0.78;
			}];
		}
		return;
	}
	[self applyKeyboardTop:top];
}

- (void)applyKeyboardTop:(CGFloat)top
{
	CGSize scr0 = UIScreen.mainScreen.bounds.size;
	top = MIN(MAX(top, 0.0), scr0.height);
	if (_hostWin) {
		_hostWin.keyboardTop = (top < scr0.height - 10.0) ? top : CGFLOAT_MAX;
	}
	[self updateOutsideBackdrop];
	if (!_cardShadow || !_cardClip || _mode == HKFFWindowModeClosed || _mode == HKFFWindowModeEdgeHidden) return;
	CGSize scr = scr0;
	BOOL bothVisible = (top < scr.height - 10.0 && _kbTop < scr.height - 10.0);
	/* r111: ignore tiny candidate-bar oscillations (e.g. CoolApk 591 <-> 608 = 17pt) so the card
	 * doesn't bounce & flash while typing. */
	if (fabs(top - _kbTop) < (bothVisible ? 24.0 : 1.0)) return;
	_kbTop = top;
	if (_mode == HKFFWindowModeHanging) {
		CGRect baseHang = [self hangingFrameForRight:_dockOnRight yRatio:_hangYRatio screen:scr];
		CGRect tgt = baseHang;
		if (top < scr.height - 10.0 && CGRectGetMaxY(baseHang) > top - 8.0) {
			tgt.origin.y = MAX(68.0, top - 8.0 - baseHang.size.height);
		}
		[UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
			self->_cardShadow.frame = tgt;
		} completion:nil];
		return;
	}
	CGRect base = _baseCardFrame;
	if (base.size.width < 50.0) {
		base = _savedCardFrame;
	}
	if (base.size.width < 50.0) return;

	CGRect target = base;
	CGFloat gap = 8.0;
	CGFloat minY = 58.0; /* r95/r116: pin top edge under Dynamic Island, never shift down */
	/* r116: Top-Anchor No-Resize mode (default on; plist "keyboardOverlapMode"=0 = old shrink).
	 * r115's 2A "drop card to screen bottom" (y = scr.height - base.height = 336) moved the
	 * whole window 270pt DOWN every time the IME appeared, which the user rejected. The four
	 * r115 anti-flash mechanisms (constant size, continuous corner clip, immediate show
	 * animation, keyboard-band hitTest pass-through) never required that downward shift.
	 * Now: keep width/height 100% constant, and slide UP ONLY toward minY=58 when needed. */
	BOOL topAnchorMode = YES;
	id ov = _prefs[@"keyboardOverlapMode"];
	if ([ov isKindOfClass:[NSNumber class]]) topAnchorMode = [(NSNumber *)ov boolValue];
	if (top < scr.height - 10.0 && topAnchorMode) {
		if (CGRectGetMaxY(base) > top - gap) {
			CGFloat wantY = MAX(minY, top - gap - base.size.height);
			target.origin.y = MIN(base.origin.y, wantY);
		}
	} else if (top < scr.height - 10.0) {
		CGFloat availH = MAX(top - gap - minY, 200.0);
		if (base.size.height <= availH) {
			/* Card fits above the keyboard: slide it up just enough. */
			CGFloat maxY = top - gap - base.size.height;
			target.origin.y = MIN(MAX(base.origin.y, minY), MAX(maxY, minY));
		} else {
			/* Taller than the free space: scale the whole card down proportionally so the
			 * keyboard never covers the floating app content. */
			CGFloat k = availH / base.size.height;
			CGFloat nw = round(base.size.width * k);
			CGFloat nh = round(base.size.height * k);
			CGFloat nx = MIN(MAX(round(CGRectGetMidX(base) - nw / 2.0), 8.0), scr.width - nw - 8.0);
			target = CGRectMake(nx, minY, nw, nh);
		}
	}
	/* r104: debounce rapid IME candidate-bar height double-jumps (e.g. 591 -> 608 -> 956),
	 * force layoutIfNeeded before reading _contentHost.bounds in layoutPresentationView so
	 * content scales proportionally instead of clipping, and stop reallocating FBScene IOSurfaces
	 * on completion (eliminates CoolMarket IME flash!). */
	/* r111: slightly longer debounce (120ms) absorbs rapid IME bar flicker (591 -> 608 -> 956).
	 * r114: right after restoring from hanging (<0.65s), merge immediately with BeginFromCurrentState
	 * so CoolApk search doesn't finish expanding to 414x620 and then snap back to 351x525. */
	uint64_t gen = ++_kbApplyGen;
	CGRect finalTarget = target;
	CFAbsoluteTime sinceRestore = CFAbsoluteTimeGetCurrent() - _lastRestoreAt;
	BOOL restoreSync = (sinceRestore >= 0.0 && sinceRestore < 0.65 && top < scr.height - 10.0);
	__weak HKFreeformWindowController *me = self;
	void (^applyBlock)(void) = ^{
		HKFreeformWindowController *s = me;
		if (!s || s->_kbApplyGen != gen || !s->_cardShadow || s->_mode != HKFFWindowModeNormal) return;
		CGRect curF = s->_cardShadow.frame;
		BOOL sameSize = (fabs(curF.size.width - finalTarget.size.width) < 0.5 &&
		                 fabs(curF.size.height - finalTarget.size.height) < 0.5);
		BOOL sameRect = sameSize &&
		                (fabs(curF.origin.x - finalTarget.origin.x) < 0.5 &&
		                 fabs(curF.origin.y - finalTarget.origin.y) < 0.5);
		hk_freeform_log(@"keyboard top=%.0f -> card %.0fx%.0f at %.0f,%.0f (base %.0fx%.0f%s%s)",
		    top, finalTarget.size.width, finalTarget.size.height, finalTarget.origin.x, finalTarget.origin.y,
		    base.size.width, base.size.height,
		    topAnchorMode ? ", r116-kb-top-anchor" : "",
		    restoreSync ? ", restore-kb-sync" : "");
		/* r116: pure translation must not rebuild shadowPath / CALayerHost transform. */
		if (sameRect) return;
		[UIView animateWithDuration:0.22 delay:0
		                    options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
		                 animations:^{
			s->_cardShadow.frame = finalTarget;
			if (!sameSize) {
				[s->_cardShadow layoutIfNeeded];
				[s layoutPresentationView];
			}
		} completion:nil];
	};
	/* r115: only the keyboard-HIDE path keeps the 120ms debounce (absorbs the
	 * 591 -> 956 IME flicker at L9103->L9104). Showing the keyboard must start the
	 * card animation immediately with BeginFromCurrentState, otherwise the card
	 * lags 120ms behind the system keyboard and produces a visible two-step flash. */
	BOOL hiding = (top >= scr.height - 10.0);
	if (restoreSync || !hiding) {
		applyBlock();
	} else {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), applyBlock);
	}
}

/* r97: bottom Home indicator 4-layer anti-misread gestures:
 *   - Straight UP (angleFromUp <= 30 deg, fast flick <= 33 deg) -> Close
 *   - Diagonal UP-LEFT / UP-RIGHT (32..74 deg, dist >= 58, |dx| >= 42, 8 deg hysteresis,
 *     or dragging into top-left/right corner) -> Hanging mini-window
 *   - Swipe DOWN -> Fullscreen expand
 * Redundant pure-horizontal bottom swipe removed to avoid fighting app sliders. */
- (void)handleBottomPan:(UIPanGestureRecognizer *)gr
{
	if (!_cardShadow || _mode != HKFFWindowModeNormal) return;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	UIView *root = _hostWin.rootViewController.view;
	if (gr.state == UIGestureRecognizerStateBegan) {
		_isInteracting = YES;
		[self cancelCardAnimations];
		_cardShadow.transform = CGAffineTransformIdentity;
		_bottomStartFrame = [self clampNormalCardFrame:[self currentCardFrame] screen:scr];
		[self setCardFrameClean:_bottomStartFrame];
		_dragFullProgress = 0.0;
		_dragCloseProgress = 0.0;
		_bottomCloseArmed = NO;
		_bottomFullArmed = NO;
		_bottomIntent = 0;
		[self.delegate freeformFireHapticSelection:NO];
		[UIView animateWithDuration:0.12 animations:^{ self->_bottomGrabber.transform = CGAffineTransformMakeScale(1.25, 1.25); }];
		return;
	}
	CGPoint t = [gr translationInView:root];
	CGPoint v = [gr velocityInView:root];
	CGPoint loc = [gr locationInView:root];
	CGFloat baseR = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), _bottomStartFrame.size.width, scr.width);
	CGFloat devR = ffw_device_corner_radius(scr);
	if (gr.state == UIGestureRecognizerStateChanged) {
		if (t.y < -10.0) {
			CGFloat dist = hypot(t.x, t.y);
			double angleFromUp = atan2(fabs(t.x), MAX(-t.y, 0.001)) * (180.0 / M_PI);
			BOOL cornerHangLeft = (t.y < -30.0 && loc.y < scr.height * 0.55 && loc.x < scr.width * 0.32);
			BOOL cornerHangRight = (t.y < -30.0 && loc.y < scr.height * 0.55 && loc.x > scr.width * 0.68);
			BOOL diagHang = (t.y < -16.0 && angleFromUp >= 22.0 && angleFromUp <= 78.0 && dist >= 36.0 && fabs(t.x) >= 22.0);
			NSInteger nextIntent = _bottomIntent;
			if (_bottomIntent == 2 || _bottomIntent == 3) {
				/* Asymmetric hysteresis: stay in Hang unless user clearly straightens upward */
				if (angleFromUp <= 15.0 && fabs(t.x) < 16.0 && !cornerHangLeft && !cornerHangRight) {
					nextIntent = 1;
				} else if (cornerHangLeft || (diagHang && t.x < 0.0)) {
					nextIntent = 2;
				} else if (cornerHangRight || (diagHang && t.x > 0.0)) {
					nextIntent = 3;
				}
			} else {
				/* Always allow upgrading from Close -> Hang as soon as finger curves diagonally */
				if (cornerHangLeft) nextIntent = 2;
				else if (cornerHangRight) nextIntent = 3;
				else if (diagHang) nextIntent = (t.x > 0.0) ? 3 : 2;
				else if (angleFromUp <= 20.0) nextIntent = 1;
			}
			if (nextIntent != _bottomIntent) {
				_bottomIntent = nextIntent;
				if (nextIntent == 2 || nextIntent == 3) {
					[self.delegate freeformFireHapticSelection:NO];
				}
			}

			if (_bottomIntent == 2 || _bottomIntent == 3) {
				/* Diagonal UP -> Hanging mini-window preview */
				BOOL hangRight = (_bottomIntent == 3);
				_dragFullProgress = 0.0;
				_dragCloseProgress = 0.0;
				_bottomCloseArmed = NO;
				_bottomFullArmed = NO;
				/* r99: NEVER write .frame while transform != Identity (prevents 1/0.78 per-frame bounds blowup + jitter). */
				_cardShadow.bounds = CGRectMake(0.0, 0.0, _bottomStartFrame.size.width, _bottomStartFrame.size.height);
				_cardShadow.center = CGPointMake(CGRectGetMidX(_bottomStartFrame), CGRectGetMidY(_bottomStartFrame));
				_cardShadow.transform = CGAffineTransformConcat(
				    CGAffineTransformMakeScale(0.78, 0.78),
				    CGAffineTransformMakeTranslation(t.x * 0.32, t.y * 0.28));
				_cardShadow.alpha = 0.96;
				_cardClip.layer.cornerRadius = baseR;
				_cardShadow.layer.shadowOpacity = 0.30f;

				CGRect hangRect = [self hangingFrameForRight:hangRight yRatio:0.16 screen:scr];
				_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.16].CGColor;
				_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.86].CGColor;
				_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:hangRect cornerRadius:18.0].CGPath;
				_zonePreviewLayer.opacity = 1.0;

				_zoneHintBadge.backgroundColor = [UIColor colorWithRed:0.12 green:0.42 blue:0.85 alpha:0.90];
				_zoneHintBadge.text = hangRight
				    ? (ffw_zh() ? @"松手挂起至右上角" : @"Release to Hang Top-Right")
				    : (ffw_zh() ? @"松手挂起至左上角" : @"Release to Hang Top-Left");
				[_zoneHintBadge sizeToFit];
				CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
				_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, scr.height - 110.0, bw, 30.0);
				_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */
				return;
			}

			/* Straight UP -> Close preview (strict ±20° cone, release-only!) */
			_dragFullProgress = 0.0;
			_bottomFullArmed = NO;
			CGFloat prog = MIN(MAX(-t.y / 100.0, 0.0), 1.0);
			_dragCloseProgress = prog;
			BOOL armed = (prog >= 0.56);
			if (armed != _bottomCloseArmed) {
				_bottomCloseArmed = armed;
				[self.delegate freeformFireHapticSelection:armed];
			}
			/* r99: set bounds/center + transform only; never write .frame while scaled. */
			_cardShadow.bounds = CGRectMake(0.0, 0.0, _bottomStartFrame.size.width, _bottomStartFrame.size.height);
			_cardShadow.center = CGPointMake(CGRectGetMidX(_bottomStartFrame), CGRectGetMidY(_bottomStartFrame));
			CGFloat sc = 1.0 - 0.16 * prog;
			_cardShadow.transform = CGAffineTransformConcat(
			    CGAffineTransformMakeScale(sc, sc),
			    CGAffineTransformMakeTranslation(0.0, t.y * 0.85));
			_cardShadow.alpha = 1.0 - 0.32 * prog;
			_cardClip.layer.cornerRadius = baseR;
			_cardShadow.layer.shadowOpacity = 0.30f;
			_zonePreviewLayer.opacity = 0.0;
			_zoneHintBadge.backgroundColor = armed
			    ? [UIColor colorWithRed:0.85 green:0.18 blue:0.16 alpha:0.90]
			    : [UIColor colorWithWhite:0.10 alpha:0.84];
			_zoneHintBadge.text = armed
			    ? (ffw_zh() ? @"松手关闭小窗" : @"Release to Close")
			    : (ffw_zh() ? @"直上关闭 · 斜上左右挂起" : @"Up: Close · Diagonal: Hang");
			[_zoneHintBadge sizeToFit];
			CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
			_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, armed ? 104.0 : (scr.height - 110.0), bw, 30.0);
			_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */
			return;
		}
		if (t.y > 4.0 && fabs(t.y) >= fabs(t.x)) {
			/* Swipe DOWN -> fullscreen expand preview */
			_bottomIntent = 4;
			_dragCloseProgress = 0.0;
			_bottomCloseArmed = NO;
			_cardShadow.transform = CGAffineTransformIdentity;
			_cardShadow.alpha = 1.0;
			CGFloat prog = MIN(MAX(t.y / 110.0, 0.0), 1.0);
			_dragFullProgress = prog;
			BOOL armed = (prog >= 0.45);
			if (armed != _bottomFullArmed) {
				_bottomFullArmed = armed;
				[self.delegate freeformFireHapticSelection:armed];
			}
			CGRect full = CGRectInset((CGRect){ CGPointZero, scr }, 4.0, 4.0);
			CGRect f = CGRectMake(
			    _bottomStartFrame.origin.x + (full.origin.x - _bottomStartFrame.origin.x) * prog,
			    _bottomStartFrame.origin.y + (full.origin.y - _bottomStartFrame.origin.y) * prog,
			    _bottomStartFrame.size.width + (full.size.width - _bottomStartFrame.size.width) * prog,
			    _bottomStartFrame.size.height + (full.size.height - _bottomStartFrame.size.height) * prog);
			_cardShadow.bounds = CGRectMake(0.0, 0.0, f.size.width, f.size.height);
			_cardShadow.center = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
			_cardClip.layer.cornerRadius = baseR + (devR - baseR) * prog;
			_cardShadow.layer.shadowOpacity = 0.30f * (1.0f - (float)prog);
			[self layoutPresentationView];
			_zoneHintBadge.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.84];
			_zoneHintBadge.text = armed
			    ? (ffw_zh() ? @"松手全屏显示" : @"Release for Fullscreen")
			    : (ffw_zh() ? @"继续下滑展开全屏" : @"Slide down for Fullscreen");
			[_zoneHintBadge sizeToFit];
			CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
			CGFloat by = armed ? 104.0 : (scr.height - 110.0);
			_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, by, bw, 30.0);
			_zoneHintBadge.alpha = 0.0; /* r115: runtime hint pills removed per user request */
			_zonePreviewLayer.opacity = 0.0;
			return;
		}
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		_isInteracting = NO;
		_zonePreviewLayer.opacity = 0.0;
		[UIView animateWithDuration:0.15 animations:^{
			self->_bottomGrabber.transform = CGAffineTransformIdentity;
			self->_zoneHintBadge.alpha = 0.0;
		}];
		NSInteger intent = _bottomIntent;
		CGFloat distEnd = hypot(t.x, t.y);
		BOOL fastHangFlick = (t.y < -26.0 && distEnd >= 32.0 && v.y < -420.0 && fabs(v.x) >= fabs(v.y) * 0.42);
		BOOL fastCloseFlick = (!fastHangFlick && t.y < -42.0 && v.y < -820.0 && fabs(v.x) < fabs(v.y) * 0.40);
		BOOL closeArmed = ((intent != 2 && intent != 3) && !fastHangFlick && (_dragCloseProgress >= 0.56 || fastCloseFlick));
		BOOL hangArmed = (intent == 2 || intent == 3 || fastHangFlick);
		if (hangArmed && intent != 2 && intent != 3) {
			intent = (t.x >= 0.0 || v.x > 0.0) ? 3 : 2;
		}
		BOOL fullArmed = (_dragFullProgress >= 0.45 || (t.y > 28.0 && v.y > 600.0));
		_bottomIntent = 0;
		_bottomCloseArmed = NO;
		_bottomFullArmed = NO;
		_dragCloseProgress = 0.0;
		_dragFullProgress = 0.0;
		_zoneHintBadge.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.84];
		if (gr.state == UIGestureRecognizerStateCancelled) {
			[self cancelCardAnimations];
			[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.2
			                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
				[self setCardFrameClean:self->_bottomStartFrame];
				self->_cardShadow.alpha = 1.0;
				self->_cardClip.layer.cornerRadius = baseR;
				self->_cardShadow.layer.shadowOpacity = 0.30f;
				[self layoutPresentationView];
			} completion:nil];
			return;
		}
		if (closeArmed) {
			hk_freeform_log(@"bottom swipe up -> close %@", _session.bundleID ?: @"?");
			[self.delegate freeformFireHapticSelection:YES];
			[self dismissAnimated:YES upwardClose:YES velocityY:v.y];
			return;
		}
		if (hangArmed) {
			BOOL hangRight = (intent == 3);
			hk_freeform_log(@"bottom diagonal swipe -> hang right=%d %@", hangRight ? 1 : 0, _session.bundleID ?: @"?");
			[self.delegate freeformFireHapticSelection:YES];
			[self cancelCardAnimations];
			[self setCardFrameClean:_bottomStartFrame];
			_savedCardFrame = _bottomStartFrame;
			_baseCardFrame = _bottomStartFrame;
			[self enterHangingOnRight:hangRight atYRatio:0.16];
			return;
		}
		if (fullArmed) {
			hk_freeform_log(@"bottom swipe down -> fullscreen %@", _session.bundleID ?: @"?");
			[self.delegate freeformFireHapticSelection:YES];
			[self expandToFullscreen];
			return;
		}
		[self cancelCardAnimations];
		[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.2
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			[self setCardFrameClean:self->_bottomStartFrame];
			self->_cardShadow.alpha = 1.0;
			self->_cardClip.layer.cornerRadius = baseR;
			self->_cardShadow.layer.shadowOpacity = 0.30f;
			[self layoutPresentationView];
		} completion:nil];
	}
}

- (void)handleOutsideTouch
{
	if (!_hostWin || _mode != HKFFWindowModeNormal || _isInteracting) return;
	NSInteger mode = [_prefs[@"tapOutsideMode"] integerValue];
	if (mode == HKFreeformTapOutsideHang) {
		hk_freeform_log(@"outside tap -> hang %@", _session.bundleID ?: @"?");
		[self.delegate freeformFireHapticSelection:NO];
		[self enterHangingOnRight:_dockOnRight atYRatio:_hangYRatio];
		return;
	}
	if (mode == HKFreeformTapOutsideClose) {
		[self dismissFromOutsideTap];
	} else {
		[self handleWindowFocused:NO];
	}
}

- (void)dismissFromOutsideTap
{
	if (!_hostWin || _mode != HKFFWindowModeNormal) return;
	HKFreeformWindowController *strongSelf = self;
	if (!strongSelf) return;
	hk_freeform_log(@"outside tap -> dismiss %@", _session.bundleID ?: @"?");
	[self.delegate freeformFireHapticSelection:NO];
	[self dismissAnimated:YES];
}

- (void)expandToFullscreen
{
	HKFreeformSceneSession *sess = _session;
	HKFreeformPassThroughWindow *w = _hostWin;
	UIView *card = _cardShadow;
	UIView *clip = _cardClip;
	UIView *ch = _contentHost;
	if (!w || !card || !clip || !sess) {
		[self detachHostedChildVC];
		_session = nil;
		[self dismissWindowOnlyAnimated:YES];
		[sess promoteToFullscreen];
		[self notifyDismissed];
		return;
	}
	/* r106 Scheme 2+ (agreed with Gemini):
	 *   1. Freeze snapshot at t=0 over an opaque themed backdrop + soft blur veil.
	 *   2. Pre-trigger prepareFullscreenHandoff at t=20ms so the real app renders 440x956 hidden behind veil.
	 *   3. Expand card geometry smoothly (0.26s, damping 0.94) while scaling snapshot by WIDTH RATIO ONLY
	 *      (fixes 1.75x zoom/crop distortion!) and fading snapshot alpha 1.0 -> 0.0 over 0.18s.
	 *   4. Gate overlay fade-out on HKFreeformFrontmostChangedNotification (+100ms / +160ms for uishost)
	 *      clamped to [180ms, 450ms] to eliminate port-0 black frames. */
	NSString *targetBid = [sess.bundleID copy];
	BOOL isHostFallback = sess.isSceneHostingFallback;
	UIView *snap = nil;
	if (ch && ch.bounds.size.width > 20.0 && ch.bounds.size.height > 20.0) {
		snap = [ch snapshotViewAfterScreenUpdates:NO];
	}
	UIView *pv = sess.presentationView;
	CGSize logical = sess.targetLogicalSize;
	if (!isfinite(logical.width) || !isfinite(logical.height) || logical.width < 50.0 || logical.height < 50.0) {
		logical = ch ? ch.bounds.size : card.bounds.size;
	}
	[self detachHostedChildVC];
	_session = nil;
	_hostWin = nil;
	_outsideTapBackdrop = nil;
	_cardShadow = nil;
	_cardClip = nil;
	_topBar = nil;
	_barTitle = nil;
	_contentHost = nil;
	_placeholderView = nil;
	_statusLabel = nil;
	_resizeBL = nil;
	_resizeBR = nil;
	_bottomBar = nil;
	_bottomGrabber = nil;
	_zonePreviewLayer = nil;
	_zoneHintBadge = nil;
	_hangingOverlay = nil;
	_edgeEarView = nil;
	_earTabVisual = nil;
	_earBar = nil;
	_earDot = nil;
	_dockSnapView = nil;
	_mode = HKFFWindowModeClosed;
	_bottomIntent = 0;
	_suspendGen++;
	[self publishEdgeBackExclusionForEar:NO right:_dockOnRight frame:CGRectZero screen:UIScreen.mainScreen.bounds.size];
	_activeDragHint = HKFFDragHintNone;
	_kbFromNotification = NO;
	_kbShiftY = 0;
	_kbTop = UIScreen.mainScreen.bounds.size.height;
	[_kbTimer invalidate];
	_kbTimer = nil;

	CGSize scr = UIScreen.mainScreen.bounds.size;
	w.userInteractionEnabled = NO;
	w.allowKeyWindow = NO;
	if (w.isKeyWindow) [w resignKeyWindow];

	/* r116: pure cross-fade (no zoom/scale transform). A subtle themed full-screen veil
	 * bridges the 440x956 handoff so the fullscreen app fades in cleanly. */
	UIView *fullVeil = [[UIView alloc] initWithFrame:(CGRect){ CGPointZero, scr }];
	fullVeil.backgroundColor = ffw_dyn(UIColor.systemBackgroundColor, [UIColor colorWithWhite:0.08 alpha:1.0]);
	fullVeil.alpha = 0.0;
	UIView *cardParent = card.superview ?: w.rootViewController.view ?: w;
	[cardParent insertSubview:fullVeil belowSubview:card];

	UIView *veilBase = [[UIView alloc] initWithFrame:clip.bounds];
	veilBase.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	veilBase.backgroundColor = fullVeil.backgroundColor;
	[clip addSubview:veilBase];

	if (snap) {
		snap.frame = clip.bounds;
		snap.contentMode = UIViewContentModeScaleAspectFill;
		snap.clipsToBounds = YES;
		snap.alpha = 1.0;
		[clip addSubview:snap];
	} else if (pv && pv.superview == ch) {
		ch.frame = clip.bounds;
		ch.alpha = 1.0;
		[clip addSubview:ch];
	}

	card.layer.shadowOpacity = 0.0f;
	card.layer.shadowPath = NULL;
	for (UIView *sub in card.subviews) {
		if (sub != clip) sub.alpha = 0.0;
	}
	for (UIView *sub in clip.subviews) {
		if (sub != veilBase && sub != snap && sub != ch) sub.alpha = 0.0;
	}

	__block BOOL fadedOut = NO;
	__block BOOL fadeInDone = NO;
	__block BOOL frontSeen = NO;
	__block id frontObs = nil;
	CFAbsoluteTime startTS = CFAbsoluteTimeGetCurrent();
	NSTimeInterval settleSec = isHostFallback ? 0.09 : 0.04;

	void (^doFadeOut)(const char *) = ^(const char *reason) {
		if (fadedOut) return;
		fadedOut = YES;
		if (frontObs) {
			[NSNotificationCenter.defaultCenter removeObserver:frontObs];
			frontObs = nil;
		}
		hk_freeform_log(@"r116-fullscreen-crossfade fade-out (%s, %.0fms) for %@",
		    reason, (CFAbsoluteTimeGetCurrent() - startTS) * 1000.0, targetBid ?: @"?");
		[UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
			w.alpha = 0.0;
		} completion:^(BOOL done) {
			(void)done;
			w.hidden = YES;
			[sess invalidateBackgrounding:NO];
		}];
	};

	frontObs = [NSNotificationCenter.defaultCenter addObserverForName:@"HKFreeformFrontmostChangedNotification"
	                                                           object:nil
	                                                            queue:NSOperationQueue.mainQueue
	                                                       usingBlock:^(NSNotification *note) {
		NSString *nbid = note.userInfo[@"bundleID"];
		if (targetBid.length > 0 && [nbid isEqualToString:targetBid]) {
			frontSeen = YES;
			if (fadeInDone) {
				dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(settleSec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
					doFadeOut("frontmost-settled");
				});
			}
		}
	}];

	[card.layer removeAllAnimations];
	[sess prepareFullscreenHandoff];
	[UIView animateWithDuration:0.16 delay:0
	                    options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
		card.alpha = 0.0;
		fullVeil.alpha = 1.0;
	} completion:^(BOOL finished) {
		(void)finished;
		fadeInDone = YES;
		if (frontSeen) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(settleSec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
				doFadeOut("post-fade-front");
			});
		}
	}];

	/* Hard upper bound so the veil can never get stuck */
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		doFadeOut("max-timeout");
	});
	(void)logical;

	[self notifyDismissed];
}

- (void)dismissWindowOnlyAnimated:(BOOL)animated
{
	[self detachHostedChildVC];
	HKFreeformPassThroughWindow *w = _hostWin;
	if (w) {
		w.allowKeyWindow = NO;
		if (w.isKeyWindow) [w resignKeyWindow];
	}
	_hostWin = nil;
	_outsideTapBackdrop = nil;
	_cardShadow = nil;
	_cardClip = nil;
	_topBar = nil;
	_barTitle = nil;
	_contentHost = nil;
	_placeholderView = nil;
	_statusLabel = nil;
	_resizeBL = nil;
	_resizeBR = nil;
	_bottomBar = nil;
	_bottomGrabber = nil;
	_zonePreviewLayer = nil;
	_zoneHintBadge = nil;
	_hangingOverlay = nil;
	_edgeEarView = nil;
	_earTabVisual = nil;
	_earBar = nil;
	_earDot = nil;
	_dockSnapView = nil;
	_mode = HKFFWindowModeClosed;
	_bottomIntent = 0;
	_suspendGen++;
	[self publishEdgeBackExclusionForEar:NO right:_dockOnRight frame:CGRectZero screen:UIScreen.mainScreen.bounds.size];
	_activeDragHint = HKFFDragHintNone;
	_kbShiftY = 0;
	_kbTop = UIScreen.mainScreen.bounds.size.height;
	_resizeDockArmed = NO;
	_resizeFullArmed = NO;
	_dragFullProgress = 0.0;
	[_kbTimer invalidate];
	_kbTimer = nil;

	if (!w) return;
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

- (void)dismissAnimated:(BOOL)animated upwardClose:(BOOL)upward velocityY:(CGFloat)velY
{
	/* r96: defer session invalidation until the close animation completes so the card never flashes black
	 * on frame 0; use combined shrink + shift + shadow/backdrop fade matching the spring entrance. */
	[self detachHostedChildVC];
	HKFreeformSceneSession *sess = _session;
	_session = nil;
	HKFreeformPassThroughWindow *w = _hostWin;
	if (w) {
		w.allowKeyWindow = NO;
		if (w.isKeyWindow) [w resignKeyWindow];
	}
	UIView *card = _cardShadow;
	UIView *bg = _outsideTapBackdrop;
	_hostWin = nil;
	_outsideTapBackdrop = nil;
	_cardShadow = nil;
	_cardClip = nil;
	_topBar = nil;
	_barTitle = nil;
	_contentHost = nil;
	_placeholderView = nil;
	_statusLabel = nil;
	_resizeBL = nil;
	_resizeBR = nil;
	_bottomBar = nil;
	_bottomGrabber = nil;
	_zonePreviewLayer = nil;
	_zoneHintBadge = nil;
	_hangingOverlay = nil;
	_edgeEarView = nil;
	_earTabVisual = nil;
	_earBar = nil;
	_earDot = nil;
	_dockSnapView = nil;
	_mode = HKFFWindowModeClosed;
	_bottomIntent = 0;
	_suspendGen++;
	[self publishEdgeBackExclusionForEar:NO right:_dockOnRight frame:CGRectZero screen:UIScreen.mainScreen.bounds.size];
	_activeDragHint = HKFFDragHintNone;
	_kbFromNotification = NO;
	_kbShiftY = 0;
	_kbTop = UIScreen.mainScreen.bounds.size.height;
	_resizeDockArmed = NO;
	_resizeFullArmed = NO;
	_bottomCloseArmed = NO;
	_bottomFullArmed = NO;
	_dragFullProgress = 0.0;
	_dragCloseProgress = 0.0;
	[_kbTimer invalidate];
	_kbTimer = nil;

	if (!w || !animated || !card) {
		if (w) w.hidden = YES;
		[sess invalidate];
		[self notifyDismissed];
		return;
	}
	w.userInteractionEnabled = NO;
	if (upward) {
		CGFloat speed = MIN(MAX(fabs(velY) / 420.0, 0.4), 2.2);
		CGAffineTransform endT = CGAffineTransformConcat(
		    CGAffineTransformMakeScale(0.76, 0.76),
		    CGAffineTransformMakeTranslation(0.0, card.transform.ty - 150.0));
		[UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.92 initialSpringVelocity:speed
		                    options:UIViewAnimationOptionCurveEaseIn animations:^{
			card.transform = endT;
			card.alpha = 0.0;
			card.layer.shadowOpacity = 0.0f;
			if (bg) bg.alpha = 0.0;
		} completion:^(BOOL finished) {
			(void)finished;
			w.hidden = YES;
			[sess invalidate];
		}];
	} else {
		/* r102: "return where it came from" — mirror the entrance back to origin corner / top banner / edge. */
		CGSize scr = UIScreen.mainScreen.bounds.size;
		CGPoint dstPt;
		if (_originType == HKFFOriginTop) {
			dstPt = CGPointMake(scr.width * 0.5, 48.0);
		} else if (_originType == HKFFOriginEdge) {
			dstPt = CGPointMake(_dockOnRight ? scr.width - 18.0 : 18.0, scr.height * _dockYRatio);
		} else {
			dstPt = CGPointMake(_originRight ? scr.width - 30.0 : 30.0, scr.height - 30.0);
		}
		[UIView animateWithDuration:0.26 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
			card.center = dstPt;
			card.transform = CGAffineTransformMakeScale(0.22, 0.22);
			card.alpha = 0.0;
			card.layer.shadowOpacity = 0.0f;
			if (bg) bg.alpha = 0.0;
		} completion:^(BOOL finished) {
			(void)finished;
			w.hidden = YES;
			[sess invalidate];
		}];
	}
	[self notifyDismissed];
}

- (void)dismissAnimated:(BOOL)animated
{
	[self dismissAnimated:animated upwardClose:NO velocityY:0.0];
}
@end
