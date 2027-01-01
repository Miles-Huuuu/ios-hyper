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
static const CGFloat kFFBottomHomeH = 24.0;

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

/* ---------- Pass-Through Host Window ---------- */

@interface HKFreeformPassThroughWindow : UIWindow
@property (nonatomic, weak) UIView *activeHitView;
@property (nonatomic, copy) void (^onTouchInside)(void);
@property (nonatomic, copy) void (^onTouchOutside)(void);
/* r91 (review P0-2): only swallow outside touches when the "tap outside to close" pref is on AND the
 * card is not docked; touches in the keyboard region always fall through to the keyboard. */
@property (nonatomic, assign) BOOL swallowOutsideTouch;
@property (nonatomic, assign) CGFloat keyboardTop;
@end

@implementation HKFreeformPassThroughWindow {
	NSTimeInterval _lastEventTS;
	int _lastEventInside; /* -1 unknown, 0 outside, 1 inside */
}

+ (BOOL)_isSecure { return NO; }
- (BOOL)canBecomeKeyWindow { return NO; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
	UIView *target = self.activeHitView;
	if (!target || target.hidden || target.alpha < 0.02) {
		return nil;
	}
	CGPoint local = [target convertPoint:point fromView:self];
	BOOL inside = CGRectContainsPoint(target.bounds, local);
	BOOL inKeyboard = (!inside && self.keyboardTop < self.bounds.size.height - 10.0 &&
	    point.y >= self.keyboardTop - 1.0);

	if (event != nil && event.type == UIEventTypeTouches && !inKeyboard) {
		NSTimeInterval ts = event.timestamp;
		int cur = inside ? 1 : 0;
		if (fabs(ts - _lastEventTS) > 0.0005 || cur != _lastEventInside) {
			_lastEventTS = ts;
			_lastEventInside = cur;
			if (inside) {
				if (self.onTouchInside) self.onTouchInside();
			} else {
				if (self.onTouchOutside) self.onTouchOutside();
			}
		}
	}

	if (!inside) {
		/* r94: outside taps are now caught cleanly by _outsideTapBackdrop (alpha 0.004 +
		 * hitTestsAsOpaque:YES, cropped above keyboardTop) instead of re-entering from hitTest:. */
		return nil;
	}
	return [super hitTest:point withEvent:event];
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

	/* Floating card hierarchy */
	UIControl *_outsideTapBackdrop;
	UIView *_cardShadow;
	UIView *_cardClip;
	UIView *_topBar;
	UILabel *_barTitle;
	UIView *_contentHost;
	UIView *_placeholderView;
	UILabel *_statusLabel;
	UIView *_resizeBL;
	UIView *_resizeBR;
	UIView *_bottomBar;
	UIView *_bottomGrabber;

	/* Live drag-zone preview overlay */
	CAShapeLayer *_zonePreviewLayer;
	UILabel *_zoneHintBadge;
	HKFFDragHint _activeDragHint;

	/* Edge Mini-Dock pill */
	UIView *_dockPill;
	BOOL _isDocked;
	BOOL _dockOnRight;
	CGFloat _dockYRatio;
	CGRect _savedCardFrame;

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
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_prefs = hk_freeform_load_prefs();
		_dockYRatio = 0.34;
		_dockOnRight = YES;
		_kbTop = UIScreen.mainScreen.bounds.size.height;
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

- (BOOL)isVisible
{
	return (_hostWin != nil && !_hostWin.hidden);
}

- (void)updateOutsideBackdrop
{
	if (!_outsideTapBackdrop || !_hostWin) return;
	CGSize scr = _hostWin.bounds.size;
	BOOL active = (!_isDocked && [_prefs[@"tapOutsideCloses"] boolValue]);
	_outsideTapBackdrop.hidden = !active;
	CGFloat h = MIN(scr.height, _kbTop > 10.0 ? _kbTop : scr.height);
	_outsideTapBackdrop.frame = CGRectMake(0, 0, scr.width, MAX(h, 0.0));
}

- (void)applyPrefs:(NSDictionary *)prefs
{
	_prefs = [prefs copy] ?: hk_freeform_load_prefs();
	if (_hostWin && !_isDocked) {
		_hostWin.swallowOutsideTouch = [_prefs[@"tapOutsideCloses"] boolValue];
	}
	[self updateOutsideBackdrop];
	[self updateFocusAppearance];
}

- (void)setTemporarilyHidden:(BOOL)hidden
{
	_tempHidden = hidden;
	if (_hostWin) {
		_hostWin.hidden = hidden;
	}
}

/* ---------- Persisted Geometry State ---------- */

- (CGRect)initialCardFrameForScreen:(CGSize)scr
{
	CGFloat barH = kFFBarH + kFFBottomBarH;
	/* H2: only reuse saved geometry when it was written by the r91 schema AND still matches the
	 * selected scale/aspect presets; r89/r90 frames fall through. */
	NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:HK_FREEFORM_STATE_PATH];
	NSInteger scalePreset = [_prefs[@"defaultScale"] integerValue];
	NSInteger aspectPreset = [_prefs[@"contentAspectMode"] integerValue];
	BOOL stateValid = [st isKindOfClass:[NSDictionary class]] &&
	    [st[@"schemaVer"] integerValue] == 4 &&
	    [st[@"scalePreset"] integerValue] == scalePreset &&
	    [st[@"aspectPreset"] integerValue] == aspectPreset;
	if (stateValid &&
	    [st[@"w"] isKindOfClass:[NSNumber class]] &&
	    [st[@"h"] isKindOfClass:[NSNumber class]] &&
	    [st[@"cx"] isKindOfClass:[NSNumber class]] &&
	    [st[@"cy"] isKindOfClass:[NSNumber class]]) {
		CGFloat w = MIN(MAX([st[@"w"] doubleValue], scr.width * 0.34), scr.width * 0.92);
		CGFloat h = MIN(MAX([st[@"h"] doubleValue], 220.0), scr.height * 0.86);
		CGFloat cx = MIN(MAX([st[@"cx"] doubleValue], w / 2.0 + 8.0), scr.width - w / 2.0 - 8.0);
		CGFloat cy = MIN(MAX([st[@"cy"] doubleValue], h / 2.0 + 56.0), scr.height - h / 2.0 - 36.0);
		return CGRectMake(round(cx - w / 2.0), round(cy - h / 2.0), round(w), round(h));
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
		@"schemaVer": @4,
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

- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight
{
	if (bundleID.length == 0) {
		return;
	}
	if (_hostWin != nil || _session != nil) {
		[self dismissAnimated:NO];
	}

	UIWindowScene *scene = [self.delegate freeformActiveWindowScene];
	if (scene == nil) {
		hk_freeform_log(@"openBundleID(%@): no active UIWindowScene", bundleID);
		return;
	}

	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGRect cardFrame = [self initialCardFrameForScreen:scr];
	CGFloat cardW = cardFrame.size.width;
	CGFloat cardH = cardFrame.size.height;
	_kbTop = scr.height;
	_kbShiftY = 0;
	_baseCardFrame = cardFrame;

	_hostWin = [[HKFreeformPassThroughWindow alloc] initWithWindowScene:scene];
	_hostWin.rootViewController = [HKFreeformRootVC new];
	_hostWin.frame = (CGRect){ CGPointZero, scr };
	_hostWin.windowLevel = 1000000 - 14;
	_hostWin.backgroundColor = UIColor.clearColor;
	_hostWin.opaque = NO;
	_hostWin.swallowOutsideTouch = [_prefs[@"tapOutsideCloses"] boolValue];
	_hostWin.keyboardTop = CGFLOAT_MAX;
	_hostWin.rootViewController.view.backgroundColor = UIColor.clearColor;

	__weak HKFreeformWindowController *me = self;
	_hostWin.onTouchInside = ^{ [me handleWindowFocused:YES]; };
	/* r91: one handler decides from the live pref/dock state whether an outside touch dismisses
	 * (tapOutsideCloses) or just dims focus; swallowing is controlled by swallowOutsideTouch. */
	_hostWin.onTouchOutside = ^{ [me handleOutsideTouch]; };

	UIView *root = _hostWin.rootViewController.view;

	/* r94: real hit-testable transparent backdrop behind the card so backboardd routes
	 * outside taps to SpringBoard instead of culling clearColor and passing them through. */
	_outsideTapBackdrop = [[UIControl alloc] initWithFrame:root.bounds];
	_outsideTapBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.004];
	SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
	if ([_outsideTapBackdrop.layer respondsToSelector:hitSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(_outsideTapBackdrop.layer, hitSel, YES);
	}
	[_outsideTapBackdrop addTarget:self action:@selector(handleOutsideTouch) forControlEvents:UIControlEventTouchDown];
	[root addSubview:_outsideTapBackdrop];
	[self updateOutsideBackdrop];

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

	/* Outer shadow container */
	_cardShadow = [[UIView alloc] initWithFrame:cardFrame];
	_cardShadow.backgroundColor = UIColor.clearColor;
	_cardShadow.layer.shadowColor = UIColor.blackColor.CGColor;
	_cardShadow.layer.shadowOpacity = 0.30f;
	_cardShadow.layer.shadowRadius = 24.0;
	_cardShadow.layer.shadowOffset = CGSizeMake(0, 10.0);
	[root addSubview:_cardShadow];

	/* Clipped rounded Flyme window surface; r91 corner radius = device body ratio */
	_cardClip = [[UIView alloc] initWithFrame:_cardShadow.bounds];
	_cardClip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_cardClip.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.97 alpha:1], [UIColor colorWithWhite:0.12 alpha:1]);
	_cardClip.layer.cornerRadius = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), cardW, scr.width);
	_cardClip.layer.cornerCurve = kCACornerCurveContinuous;
	_cardClip.layer.borderWidth = 0.8;
	_cardClip.layer.borderColor = ffw_dyn([UIColor colorWithWhite:0 alpha:0.12], [UIColor colorWithWhite:1 alpha:0.18]).CGColor;
	_cardClip.clipsToBounds = YES;
	[_cardShadow addSubview:_cardClip];

	/* r93: full-bleed content viewport (zero solid top/bottom bars) */
	_contentHost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardW, cardH)];
	_contentHost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_contentHost.backgroundColor = ffw_dyn(UIColor.systemBackgroundColor, [UIColor colorWithWhite:0.08 alpha:1]);
	_contentHost.clipsToBounds = YES;
	[_cardClip addSubview:_contentHost];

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

	/* r93: transparent embedded Home Indicator overlaid inside the bottom edge (drag up/down for fullscreen, sideways to dock) */
	CGFloat homeW = MIN(MAX(cardW * 0.60, 96.0), 156.0);
	_bottomBar = [[UIView alloc] initWithFrame:CGRectMake((cardW - homeW) / 2.0, cardH - kFFBottomHomeH, homeW, kFFBottomHomeH)];
	_bottomBar.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
	_bottomBar.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.015];
	if ([_bottomBar.layer respondsToSelector:hitSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(_bottomBar.layer, hitSel, YES);
	}
	[_cardClip addSubview:_bottomBar];
	CGFloat gw = MIN(MAX(cardW * 0.34, 80.0), 116.0);
	_bottomGrabber = [[UIView alloc] initWithFrame:CGRectMake((homeW - gw) / 2.0, kFFBottomHomeH - 11.0, gw, 4.0)];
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
	_isDocked = NO;
	_focused = YES;
	_activeDragHint = HKFFDragHintNone;
	_savedCardFrame = cardFrame;

	/* Spring entrance from active bottom corner */
	CGPoint cornerOrigin = CGPointMake(fromRight ? scr.width - 30.0 : 30.0, scr.height - 30.0);
	CGPoint targetCenter = _cardShadow.center;
	_cardShadow.center = cornerOrigin;
	_cardShadow.transform = CGAffineTransformMakeScale(0.22, 0.22);
	_cardShadow.alpha = 0.0;
	_hostWin.hidden = _tempHidden;

	[UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.35
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_cardShadow.center = targetCenter;
		self->_cardShadow.transform = CGAffineTransformIdentity;
		self->_cardShadow.alpha = 1.0;
	} completion:nil];

	/* Attach live FBScene presenter */
	[self startKeyboardMonitor];

	CGSize logicalSize = [self logicalSceneSizeForViewport:_contentHost.bounds.size];
	[_session attachWithLogicalSize:logicalSize completion:^(BOOL live, NSString *status) {
		HKFreeformWindowController *s = me;
		if (!s || !s->_session) return;
		if (live && s->_session.presentationView) {
			[s mountPresentationView:s->_session.presentationView];
			[s->_session acquireKeyboardFocus];
		} else {
			s->_statusLabel.text = [NSString stringWithFormat:@"%@\n%@",
			    ffw_zh() ? @"未绑定实时 FBScene（可在设置 > 小米 > 小窗查看探针）"
			             : @"Live FBScene unavailable (check probe log in Settings)",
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

- (void)mountPresentationView:(UIView *)pv
{
	[_placeholderView removeFromSuperview];
	_placeholderView = nil;

	pv.translatesAutoresizingMaskIntoConstraints = YES;
	[_contentHost addSubview:pv];
	[self layoutPresentationView];
	[_cardClip bringSubviewToFront:_topBar];
	[_cardClip bringSubviewToFront:_bottomBar];
	[_cardShadow bringSubviewToFront:_resizeBL];
	[_cardShadow bringSubviewToFront:_resizeBR];
}

- (void)layoutPresentationView
{
	CGSize scrNow = UIScreen.mainScreen.bounds.size;
	if (_cardShadow && _cardClip) {
		_cardClip.layer.cornerRadius = hk_freeform_card_corner_radius(
		    ffw_device_corner_radius(scrNow), _cardShadow.bounds.size.width, scrNow.width);
	}
	UIView *pv = _session.presentationView;
	if (!pv || pv.superview != _contentHost) {
		return;
	}
	CGSize vp = _contentHost.bounds.size;
	CGSize logical = [self logicalSceneSizeForViewport:vp];
	CGFloat scale = vp.width / MAX(logical.width, 1.0);
	pv.transform = CGAffineTransformIdentity;
	pv.bounds = CGRectMake(0, 0, logical.width, logical.height);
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
	/* r95: 52x52 hit zone mounted on _cardShadow (protruding 6pt outside _cardClip corner)
	 * with alpha 0.015 + hitTestsAsOpaque:YES so touches reliably grab the handle over CALayerHost. */
	CGFloat hit = 52.0;
	CGFloat out = 6.0;
	UIView *v = [[UIView alloc] initWithFrame:CGRectMake(right ? (sz.width - hit + out) : -out,
	    sz.height - hit + out, hit, hit)];
	v.autoresizingMask = (right ? UIViewAutoresizingFlexibleLeftMargin : UIViewAutoresizingFlexibleRightMargin)
	    | UIViewAutoresizingFlexibleTopMargin;
	v.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.015];
	SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
	if ([v.layer respondsToSelector:hitSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(v.layer, hitSel, YES);
	}
	v.tag = right ? 1 : 0;

	CAShapeLayer *arc = [CAShapeLayer layer];
	arc.fillColor = UIColor.clearColor.CGColor;
	arc.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.82].CGColor;
	arc.lineWidth = 3.2;
	arc.lineCap = kCALineCapRound;
	arc.shadowColor = UIColor.blackColor.CGColor;
	arc.shadowOpacity = 0.48f;
	arc.shadowRadius = 2.0;
	arc.shadowOffset = CGSizeZero;
	UIBezierPath *p = [UIBezierPath bezierPath];
	if (right) {
		[p addArcWithCenter:CGPointMake(hit - out - 20, hit - out - 20) radius:15 startAngle:0.10 endAngle:(CGFloat)(M_PI_2 - 0.10) clockwise:YES];
	} else {
		[p addArcWithCenter:CGPointMake(out + 20, hit - out - 20) radius:15 startAngle:(CGFloat)(M_PI_2 + 0.10) endAngle:(CGFloat)(M_PI - 0.10) clockwise:YES];
	}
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
		CGFloat maxW = scr.width * 0.90;
		CGFloat fullW = scr.width * 0.86;
		CGFloat maxCardH = scr.height * 0.86;
		CGFloat rawW = startW + diagDelta;
		CGFloat newW = MIN(MAX(rawW, minW), maxW);
		/* r93: outward drag past 86% + 18 pt arms fullscreen; inward push 14 pt past minW arms edge mini-dock. */
		BOOL armFull = (rawW >= fullW + 18.0) || (vx > 650.0 && newW >= scr.width * 0.80);
		BOOL armDock = !armFull && [_prefs[@"edgeDockEnabled"] boolValue] &&
		    ((rawW <= minW - 14.0) || (vx < -650.0 && newW <= minW + 24.0));
		CGFloat newH = newW * contentAspect;
		if (newH > maxCardH) {
			newH = maxCardH;
			newW = MIN(MAX(newH / contentAspect, minW), maxW);
			newH = MIN(newW * contentAspect, maxCardH);
		}
		CGFloat maxBottomH = scr.height - _resizeStartFrame.origin.y - 8.0;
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
			CGFloat py = MIN(MAX(CGRectGetMidY(_cardShadow.frame) - 34.0, 76.0), scr.height - 144.0);
			CGRect dockRect = CGRectMake(_resizeDockRight ? (scr.width - 42.0) : -4.0, py, 46.0, 68.0);
			_zonePreviewLayer.fillColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.16].CGColor;
			_zonePreviewLayer.strokeColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.82].CGColor;
			_zonePreviewLayer.path = [UIBezierPath bezierPathWithRoundedRect:dockRect cornerRadius:16.0].CGPath;
			_zonePreviewLayer.opacity = 1.0;
			_zoneHintBadge.text = ffw_zh() ? @"松手贴边挂起" : @"Release to Mini-Dock";
		} else {
			_zonePreviewLayer.opacity = 0.0;
			_zoneHintBadge.text = ffw_zh() ? @"外拉全屏 · 内推挂起" : @"Pull out: Full · Push in: Dock";
		}
		[_zoneHintBadge sizeToFit];
		CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
		_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, scr.height - 110.0, bw, 30.0);
		_zoneHintBadge.alpha = 1.0;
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
			_dockYRatio = MIN(MAX(CGRectGetMidY(_cardShadow.frame) / MAX(scr.height, 1.0), 0.16), 0.80);
			hk_freeform_log(@"resize inward dock -> right=%d (handle=%d)", _resizeDockRight ? 1 : 0, right ? 1 : 0);
			[self.delegate freeformFireHapticSelection:YES];
			[self collapseToEdgeDockOnRight:_resizeDockRight];
			return;
		}
		_savedCardFrame = _cardShadow.frame;
		_baseCardFrame = _savedCardFrame;
		[self persistCardFrame:_savedCardFrame];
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
		CGFloat py = MIN(MAX(c.y - 34.0, 76.0), scr.height - 144.0);
		rect = CGRectMake(hint == HKFFDragHintDockRight ? (scr.width - 42.0) : -4.0, py, 46.0, 68.0);
		radius = 16.0;
		text = ffw_zh() ? @"松手贴边挂起" : @"Release to Mini-Dock";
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
	[UIView animateWithDuration:0.14 animations:^{ self->_zoneHintBadge.alpha = 1.0; }];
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
			_dockYRatio = MIN(MAX(c.y / MAX(scr.height, 1.0), 0.16), 0.80);
			[self.delegate freeformFireHapticSelection:YES];
			[self collapseToEdgeDockOnRight:(chosen == HKFFDragHintDockRight)];
			return;
		}

		/* Clamp smoothly within safe screen bounds */
		CGFloat hw = _cardShadow.bounds.size.width / 2.0;
		CGFloat hh = _cardShadow.bounds.size.height / 2.0;
		CGFloat cx = MIN(MAX(c.x, hw + 8.0), scr.width - hw - 8.0);
		CGFloat cy = MIN(MAX(c.y, hh + 56.0), scr.height - hh - 36.0);
		[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.2
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			self->_cardShadow.center = CGPointMake(cx, cy);
		} completion:^(BOOL finished) {
			(void)finished;
			self->_savedCardFrame = self->_cardShadow.frame;
			self->_baseCardFrame = self->_savedCardFrame;
			[self persistCardFrame:self->_savedCardFrame];
		}];
	}
}

/* ---------- Flyme Edge Mini-Dock ---------- */

- (void)collapseToEdgeDockOnRight:(BOOL)right
{
	if (_isDocked || !_cardShadow) return;
	_isDocked = YES;
	_dockOnRight = right;
	_savedCardFrame = _cardShadow.frame;
	_hostWin.swallowOutsideTouch = NO; /* docked pill must never swallow the rest of the screen */
	[self updateOutsideBackdrop];
	[_session releaseKeyboardFocus];

	/* r91: mini-dock pill = frozen snapshot of the floating app (falls back to the app icon),
	 * 52 x 68 pt, tap to restore, drag to move, long-press to close. */
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat pw = 52.0, ph = 68.0;
	CGFloat py = round(_dockYRatio * scr.height - ph / 2.0);
	py = MIN(MAX(py, 76.0), scr.height - ph - 76.0);
	CGRect pillFrame = CGRectMake(right ? (scr.width - pw + 10.0) : -10.0, py, pw, ph);

	if (_dockPill == nil) {
		_dockPill = [[UIView alloc] initWithFrame:pillFrame];
		_dockPill.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.97 alpha:0.94], [UIColor colorWithWhite:0.16 alpha:0.94]);
		_dockPill.layer.cornerRadius = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), pw, scr.width);
		_dockPill.layer.cornerCurve = kCACornerCurveContinuous;
		_dockPill.layer.shadowColor = UIColor.blackColor.CGColor;
		_dockPill.layer.shadowOpacity = 0.24f;
		_dockPill.layer.shadowRadius = 10.0;
		_dockPill.layer.shadowOffset = CGSizeMake(0, 3.0);
		_dockPill.clipsToBounds = NO; /* keep the layer shadow; icon/snapshot clip themselves */

		UIImageView *iv = [[UIImageView alloc] initWithImage:ffw_app_icon(_session.bundleID)];
		iv.tag = 101;
		iv.frame = CGRectMake(8, 10, 36, 36);
		iv.layer.cornerRadius = 9.0;
		iv.layer.cornerCurve = kCACornerCurveContinuous;
		iv.clipsToBounds = YES;
		[_dockPill addSubview:iv];

		/* Live active status dot under icon */
		UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(pw / 2.0 - 3.0, ph - 11.0, 6, 6)];
		dot.tag = 102;
		dot.backgroundColor = [UIColor colorWithRed:0.18 green:0.78 blue:0.44 alpha:1.0];
		dot.layer.cornerRadius = 3.0;
		[_dockPill addSubview:dot];

		UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(restoreFromEdgeDock)];
		[_dockPill addGestureRecognizer:tap];
		UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDockPillPan:)];
		[_dockPill addGestureRecognizer:pan];
		UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleDockPillLongPress:)];
		lp.minimumPressDuration = 0.55;
		[_dockPill addGestureRecognizer:lp];
		[_hostWin.rootViewController.view addSubview:_dockPill];
	} else {
		_dockPill.frame = pillFrame;
		UIView *iv = [_dockPill viewWithTag:101];
		UIView *dot = [_dockPill viewWithTag:102];
		if (iv) iv.frame = CGRectMake(8, 10, 36, 36);
		if (dot) dot.frame = CGRectMake(pw / 2.0 - 3.0, ph - 11.0, 6, 6);
	}
	/* Refresh the frozen preview snapshot */
	UIView *oldSnap = [_dockPill viewWithTag:103];
	if (oldSnap) [oldSnap removeFromSuperview];
	if (_contentHost && _contentHost.bounds.size.width > 20) {
		UIView *snap = [_contentHost snapshotViewAfterScreenUpdates:NO];
		if (snap) {
			snap.tag = 103;
			snap.frame = CGRectMake(5, 5, pw - 10, ph - 16);
			snap.layer.cornerRadius = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), pw - 10, scr.width);
			snap.layer.cornerCurve = kCACornerCurveContinuous;
			snap.clipsToBounds = YES;
			snap.userInteractionEnabled = NO;
			[_dockPill addSubview:snap];
			UIView *dotV = [_dockPill viewWithTag:102];
			if (dotV) [_dockPill bringSubviewToFront:dotV];
		}
	}
	_dockPill.layer.cornerRadius = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), pw, scr.width);

	_dockPill.alpha = 0.0;
	_dockPill.hidden = NO;
	_hostWin.activeHitView = _dockPill;

	[UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.2
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_cardShadow.center = self->_dockPill.center;
		self->_cardShadow.transform = CGAffineTransformMakeScale(0.15, 0.15);
		self->_cardShadow.alpha = 0.0;
		self->_dockPill.alpha = 1.0;
	} completion:^(BOOL finished) {
		(void)finished;
		self->_cardShadow.hidden = YES;
	}];
}

- (void)restoreFromEdgeDock
{
	if (!_isDocked || !_cardShadow) return;
	_isDocked = NO;
	_hostWin.swallowOutsideTouch = [_prefs[@"tapOutsideCloses"] boolValue];
	[self updateOutsideBackdrop];
	[self.delegate freeformFireHapticSelection:NO];

	_cardShadow.hidden = NO;
	_hostWin.activeHitView = _cardShadow;
	CGRect dst = _savedCardFrame;

	[UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.3
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_dockPill.alpha = 0.0;
		self->_cardShadow.transform = CGAffineTransformIdentity;
		self->_cardShadow.frame = dst;
		self->_cardShadow.alpha = 1.0;
	} completion:^(BOOL finished) {
		(void)finished;
		self->_dockPill.hidden = YES;
		self->_savedCardFrame = dst;
		self->_baseCardFrame = dst;
		[self handleWindowFocused:YES];
		[self applyKeyboardTop:self->_kbTop];
	}];
}

- (void)handleDockPillPan:(UIPanGestureRecognizer *)gr
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGPoint loc = [gr locationInView:_hostWin.rootViewController.view];
	if (gr.state == UIGestureRecognizerStateChanged) {
		CGFloat ny = MIN(MAX(loc.y, 90.0), scr.height - 90.0);
		_dockPill.center = CGPointMake(loc.x, ny);
		_dockYRatio = ny / MAX(scr.height, 1.0);
	} else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		CGFloat inward = _dockOnRight ? (scr.width - loc.x) : loc.x;
		/* Pulled cleanly inward -> restore floating window */
		if (inward > 64.0 && inward < scr.width - 64.0) {
			[self restoreFromEdgeDock];
			return;
		}
		/* Snap to nearest left/right edge */
		BOOL nowRight = (loc.x >= scr.width * 0.5);
		_dockOnRight = nowRight;
		CGFloat pw = _dockPill.bounds.size.width;
		CGFloat targetX = nowRight ? (scr.width - pw / 2.0 + 6.0) : (pw / 2.0 - 6.0);
		UIView *iv = [_dockPill viewWithTag:101];
		UIView *dot = [_dockPill viewWithTag:102];
		[UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.2
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			self->_dockPill.center = CGPointMake(targetX, self->_dockPill.center.y);
			if (iv) iv.frame = CGRectMake(8, 10, 36, 36);
			if (dot) dot.frame = CGRectMake(23, 57, 6, 6);
			UIView *snap = [self->_dockPill viewWithTag:103];
			if (snap) snap.frame = CGRectMake(5, 5, 42, 52);
		} completion:nil];
	}
}

- (void)handleDockPillLongPress:(UILongPressGestureRecognizer *)gr
{
	if (gr.state == UIGestureRecognizerStateBegan) {
		[self.delegate freeformFireHapticSelection:YES];
		[self dismissAnimated:YES];
	}
}

/* ---------- Focus, Keyboard Avoidance & Teardown ---------- */

- (void)handleWindowFocused:(BOOL)focused
{
	if (_focused == focused) return;
	_focused = focused;
	if (focused && !_isDocked) {
		[_session acquireKeyboardFocus];
	} else {
		[_session releaseKeyboardFocus];
	}
	[self updateFocusAppearance];
}

- (void)updateFocusAppearance
{
	if (!_cardShadow || _isDocked) return;
	BOOL dim = [_prefs[@"dimWhenUnfocused"] boolValue];
	CGFloat targetAlpha = (!_focused && dim) ? 0.78 : 1.0;
	[UIView animateWithDuration:0.18 animations:^{
		self->_cardShadow.alpha = targetAlpha;
	}];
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
	BOOL kbVisible = (kbEnd.origin.y < scr.height - 10.0) && (kbEnd.size.height > 60.0);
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
	if (!_cardShadow || _isDocked || _isInteracting) return;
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

- (void)applyKeyboardTop:(CGFloat)top
{
	CGSize scr0 = UIScreen.mainScreen.bounds.size;
	top = MIN(MAX(top, 0.0), scr0.height);
	if (_hostWin) {
		_hostWin.keyboardTop = (top < scr0.height - 10.0) ? top : CGFLOAT_MAX;
	}
	[self updateOutsideBackdrop];
	if (!_cardShadow || !_cardClip || _isDocked) return;
	CGSize scr = scr0;
	if (fabs(top - _kbTop) < 1.0) return;
	_kbTop = top;
	CGRect base = _baseCardFrame;
	if (base.size.width < 50.0) {
		base = _savedCardFrame;
	}
	if (base.size.width < 50.0) return;

	CGRect target = base;
	CGFloat gap = 8.0;
	CGFloat minY = 58.0; /* r95: keep top drag strip clear of Dynamic Island */
	if (top < scr.height - 10.0) {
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
	hk_freeform_log(@"keyboard top=%.0f -> card %.0fx%.0f at %.0f,%.0f (base %.0fx%.0f)",
	    top, target.size.width, target.size.height, target.origin.x, target.origin.y,
	    base.size.width, base.size.height);
	[UIView animateWithDuration:0.24 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_cardShadow.frame = target;
		[self layoutPresentationView];
	} completion:^(BOOL finished) {
		(void)finished;
		if (self->_session && self->_contentHost) {
			[self->_session updateLogicalSize:[self logicalSceneSizeForViewport:self->_contentHost.bounds.size]];
		}
	}];
}

/* r96: bottom Home indicator gestures:
 *   - Swipe UP   -> interactive shrink/fade + smooth close
 *   - Swipe DOWN -> interactive expand + smooth fullscreen open
 *   - Swipe LEFT/RIGHT -> dock to that edge */
- (void)handleBottomPan:(UIPanGestureRecognizer *)gr
{
	if (!_cardShadow || _isDocked) return;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	UIView *root = _hostWin.rootViewController.view;
	if (gr.state == UIGestureRecognizerStateBegan) {
		_isInteracting = YES;
		_bottomStartFrame = _cardShadow.frame;
		_dragFullProgress = 0.0;
		_dragCloseProgress = 0.0;
		_bottomCloseArmed = NO;
		_bottomFullArmed = NO;
		[self.delegate freeformFireHapticSelection:NO];
		[UIView animateWithDuration:0.12 animations:^{ self->_bottomGrabber.transform = CGAffineTransformMakeScale(1.25, 1.25); }];
		return;
	}
	CGPoint t = [gr translationInView:root];
	CGPoint v = [gr velocityInView:root];
	CGFloat baseR = hk_freeform_card_corner_radius(ffw_device_corner_radius(scr), _bottomStartFrame.size.width, scr.width);
	CGFloat devR = ffw_device_corner_radius(scr);
	if (gr.state == UIGestureRecognizerStateChanged) {
		if (t.y < -4.0 && fabs(t.y) >= fabs(t.x)) {
			/* Swipe UP -> close preview */
			_dragFullProgress = 0.0;
			_bottomFullArmed = NO;
			CGFloat prog = MIN(MAX(-t.y / 95.0, 0.0), 1.0);
			_dragCloseProgress = prog;
			BOOL armed = (prog >= 0.48);
			if (armed != _bottomCloseArmed) {
				_bottomCloseArmed = armed;
				[self.delegate freeformFireHapticSelection:armed];
			}
			_cardShadow.frame = _bottomStartFrame;
			CGFloat sc = 1.0 - 0.14 * prog;
			_cardShadow.transform = CGAffineTransformConcat(
			    CGAffineTransformMakeScale(sc, sc),
			    CGAffineTransformMakeTranslation(0.0, t.y * 0.85));
			_cardShadow.alpha = 1.0 - 0.28 * prog;
			_cardClip.layer.cornerRadius = baseR;
			_cardShadow.layer.shadowOpacity = 0.30f;
			_zonePreviewLayer.opacity = 0.0;
			_zoneHintBadge.text = armed
			    ? (ffw_zh() ? @"松手关闭小窗" : @"Release to Close")
			    : (ffw_zh() ? @"继续上滑关闭" : @"Swipe up to close");
			[_zoneHintBadge sizeToFit];
			CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
			_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, armed ? 104.0 : (scr.height - 110.0), bw, 30.0);
			_zoneHintBadge.alpha = 1.0;
			return;
		}
		if (t.y > 4.0 && fabs(t.y) >= fabs(t.x)) {
			/* Swipe DOWN -> fullscreen expand preview */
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
			_cardShadow.frame = f;
			_cardClip.layer.cornerRadius = baseR + (devR - baseR) * prog;
			_cardShadow.layer.shadowOpacity = 0.30f * (1.0f - (float)prog);
			[self layoutPresentationView];
			_zoneHintBadge.text = armed
			    ? (ffw_zh() ? @"松手全屏显示" : @"Release for Fullscreen")
			    : (ffw_zh() ? @"继续下滑展开全屏" : @"Slide down for Fullscreen");
			[_zoneHintBadge sizeToFit];
			CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
			CGFloat by = armed ? 104.0 : (scr.height - 110.0);
			_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, by, bw, 30.0);
			_zoneHintBadge.alpha = 1.0;
			_zonePreviewLayer.opacity = 0.0;
			return;
		}
		if (fabs(t.x) > 12.0 && fabs(t.x) > fabs(t.y)) {
			/* Sideways drag: slide the card toward the chosen edge as a dock preview */
			_dragFullProgress = 0.0;
			_dragCloseProgress = 0.0;
			_bottomCloseArmed = NO;
			_bottomFullArmed = NO;
			_cardShadow.transform = CGAffineTransformIdentity;
			_cardShadow.alpha = 1.0;
			CGFloat nx = MIN(MAX(_bottomStartFrame.origin.x + t.x, 8.0), scr.width - _bottomStartFrame.size.width - 8.0);
			_cardShadow.frame = CGRectMake(nx, _bottomStartFrame.origin.y,
			    _bottomStartFrame.size.width, _bottomStartFrame.size.height);
			_cardClip.layer.cornerRadius = baseR;
			_cardShadow.layer.shadowOpacity = 0.30f;
			BOOL dockRight = t.x > 0;
			HKFFDragHint hint = [_prefs[@"edgeDockEnabled"] boolValue]
			    ? (dockRight ? HKFFDragHintDockRight : HKFFDragHintDockLeft) : HKFFDragHintNone;
			if (hint != HKFFDragHintNone) {
				_zoneHintBadge.text = ffw_zh() ? @"松手贴边挂起" : @"Release to Mini-Dock";
				[_zoneHintBadge sizeToFit];
				CGFloat bw = _zoneHintBadge.bounds.size.width + 26.0;
				_zoneHintBadge.frame = CGRectMake((scr.width - bw) / 2.0, scr.height - 110.0, bw, 30.0);
				_zoneHintBadge.alpha = 1.0;
			} else {
				_zoneHintBadge.alpha = 0.0;
			}
		}
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		_isInteracting = NO;
		[UIView animateWithDuration:0.15 animations:^{
			self->_bottomGrabber.transform = CGAffineTransformIdentity;
			self->_zoneHintBadge.alpha = 0.0;
		}];
		BOOL closeArmed = (_dragCloseProgress >= 0.48 || (t.y < -28.0 && v.y < -600.0));
		BOOL fullArmed = (_dragFullProgress >= 0.45 || (t.y > 28.0 && v.y > 600.0));
		_bottomCloseArmed = NO;
		_bottomFullArmed = NO;
		_dragCloseProgress = 0.0;
		_dragFullProgress = 0.0;
		if (gr.state == UIGestureRecognizerStateCancelled) {
			[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.2
			                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
				self->_cardShadow.transform = CGAffineTransformIdentity;
				self->_cardShadow.alpha = 1.0;
				self->_cardShadow.frame = self->_bottomStartFrame;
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
		if (fullArmed) {
			hk_freeform_log(@"bottom swipe down -> fullscreen %@", _session.bundleID ?: @"?");
			[self.delegate freeformFireHapticSelection:YES];
			[self expandToFullscreen];
			return;
		}
		if (fabs(t.x) > 60.0 && fabs(t.x) > fabs(t.y) && [_prefs[@"edgeDockEnabled"] boolValue]) {
			_dockYRatio = MIN(MAX(CGRectGetMidY(_bottomStartFrame) / MAX(scr.height, 1.0), 0.16), 0.80);
			_cardShadow.transform = CGAffineTransformIdentity;
			_cardShadow.alpha = 1.0;
			_cardShadow.frame = _bottomStartFrame;
			_cardClip.layer.cornerRadius = baseR;
			_cardShadow.layer.shadowOpacity = 0.30f;
			[self.delegate freeformFireHapticSelection:YES];
			[self collapseToEdgeDockOnRight:(t.x > 0)];
			return;
		}
		[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.2
		                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
			self->_cardShadow.transform = CGAffineTransformIdentity;
			self->_cardShadow.alpha = 1.0;
			self->_cardShadow.frame = self->_bottomStartFrame;
			self->_cardClip.layer.cornerRadius = baseR;
			self->_cardShadow.layer.shadowOpacity = 0.30f;
			[self layoutPresentationView];
		} completion:nil];
	}
}

- (void)handleOutsideTouch
{
	if (!_hostWin || _isDocked) return;
	if ([_prefs[@"tapOutsideCloses"] boolValue]) {
		[self dismissFromOutsideTap];
	} else {
		[self handleWindowFocused:NO];
	}
}

- (void)dismissFromOutsideTap
{
	if (!_hostWin || _isDocked) return;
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
		_session = nil;
		[self dismissWindowOnlyAnimated:YES];
		[sess promoteToFullscreen];
		[self.delegate freeformWindowDidDismiss];
		return;
	}
	/* r95: seamless spring expand to fullscreen while launching the real app underneath,
	 * then short 0.10s fade-out + invalidateBackgrounding:NO so there is no jarring flash. */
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
	_dockPill = nil;
	_isDocked = NO;
	_activeDragHint = HKFFDragHintNone;
	_kbFromNotification = NO;
	_kbShiftY = 0;
	_kbTop = UIScreen.mainScreen.bounds.size.height;
	[_kbTimer invalidate];
	_kbTimer = nil;

	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat devR = ffw_device_corner_radius(scr);
	w.userInteractionEnabled = NO;
	[sess prepareFullscreenHandoff];

	[UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:0.35
	                    options:UIViewAnimationOptionCurveEaseOut animations:^{
		card.frame = (CGRect){ CGPointZero, scr };
		card.layer.shadowOpacity = 0.0f;
		clip.layer.cornerRadius = devR;
		clip.layer.borderWidth = 0.0;
		for (UIView *sub in card.subviews) {
			if (sub != clip) sub.alpha = 0.0;
		}
		for (UIView *sub in clip.subviews) {
			if (sub != ch && sub != sess.presentationView) {
				sub.alpha = 0.0;
			}
		}
	} completion:^(BOOL finished) {
		(void)finished;
		[UIView animateWithDuration:0.10 animations:^{
			w.alpha = 0.0;
		} completion:^(BOOL done) {
			(void)done;
			w.hidden = YES;
			[sess invalidateBackgrounding:NO];
		}];
	}];
	[self.delegate freeformWindowDidDismiss];
}

- (void)dismissWindowOnlyAnimated:(BOOL)animated
{
	HKFreeformPassThroughWindow *w = _hostWin;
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
	_dockPill = nil;
	_isDocked = NO;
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
	HKFreeformSceneSession *sess = _session;
	_session = nil;
	HKFreeformPassThroughWindow *w = _hostWin;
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
	_dockPill = nil;
	_isDocked = NO;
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
		[self.delegate freeformWindowDidDismiss];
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
		CGAffineTransform endT = CGAffineTransformConcat(
		    CGAffineTransformMakeScale(0.86, 0.86),
		    CGAffineTransformMakeTranslation(0.0, 22.0));
		[UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
			card.transform = endT;
			card.alpha = 0.0;
			card.layer.shadowOpacity = 0.0f;
			if (bg) bg.alpha = 0.0;
		} completion:^(BOOL finished) {
			(void)finished;
			w.hidden = YES;
			[sess invalidate];
		}];
	}
	[self.delegate freeformWindowDidDismiss];
}

- (void)dismissAnimated:(BOOL)animated
{
	[self dismissAnimated:animated upwardClose:NO velocityY:0.0];
}
@end
