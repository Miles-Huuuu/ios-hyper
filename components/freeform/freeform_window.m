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

	if (event != nil && event.type == UIEventTypeTouches) {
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
		return nil; /* Pass touch straight through to underlying fullscreen app */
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
	UIView *_cardShadow;
	UIView *_cardClip;
	UIView *_topBar;
	UILabel *_barTitle;
	UIView *_contentHost;
	UIView *_placeholderView;
	UILabel *_statusLabel;
	UIView *_resizeBL;
	UIView *_resizeBR;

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
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_prefs = hk_freeform_load_prefs();
		_dockYRatio = 0.34;
		_dockOnRight = YES;
		[NSNotificationCenter.defaultCenter addObserver:self
		                                       selector:@selector(keyboardWillChange:)
		                                           name:UIKeyboardWillChangeFrameNotification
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

- (void)applyPrefs:(NSDictionary *)prefs
{
	_prefs = [prefs copy] ?: hk_freeform_load_prefs();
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
	CGFloat barH = 28.0;
	/* H2: only reuse saved geometry when it was written by the r90 schema AND still matches the
	 * selected scale/aspect presets; r89 squashed frames or stale preset frames fall through. */
	NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:HK_FREEFORM_STATE_PATH];
	NSInteger scalePreset = [_prefs[@"defaultScale"] integerValue];
	NSInteger aspectPreset = [_prefs[@"contentAspectMode"] integerValue];
	BOOL stateValid = [st isKindOfClass:[NSDictionary class]] &&
	    [st[@"schemaVer"] integerValue] == 2 &&
	    [st[@"scalePreset"] integerValue] == scalePreset &&
	    [st[@"aspectPreset"] integerValue] == aspectPreset;
	if (stateValid &&
	    [st[@"w"] isKindOfClass:[NSNumber class]] &&
	    [st[@"h"] isKindOfClass:[NSNumber class]] &&
	    [st[@"cx"] isKindOfClass:[NSNumber class]] &&
	    [st[@"cy"] isKindOfClass:[NSNumber class]]) {
		CGFloat w = MIN(MAX([st[@"w"] doubleValue], scr.width * 0.48), scr.width * 0.92);
		CGFloat h = MIN(MAX([st[@"h"] doubleValue], 280.0), scr.height * 0.86);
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
		@"schemaVer": @2,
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
	[self dismissAnimated:NO];

	UIWindowScene *scene = [self.delegate freeformActiveWindowScene];
	if (scene == nil) {
		hk_freeform_log(@"openBundleID(%@): no active UIWindowScene", bundleID);
		return;
	}

	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat barH = 28.0;
	CGRect cardFrame = [self initialCardFrameForScreen:scr];
	CGFloat cardW = cardFrame.size.width;
	CGFloat cardH = cardFrame.size.height;

	_hostWin = [[HKFreeformPassThroughWindow alloc] initWithWindowScene:scene];
	_hostWin.rootViewController = [HKFreeformRootVC new];
	_hostWin.frame = (CGRect){ CGPointZero, scr };
	_hostWin.windowLevel = 1000000 - 14;
	_hostWin.backgroundColor = UIColor.clearColor;
	_hostWin.opaque = NO;
	_hostWin.rootViewController.view.backgroundColor = UIColor.clearColor;

	__weak HKFreeformWindowController *me = self;
	_hostWin.onTouchInside = ^{ [me handleWindowFocused:YES]; };
	_hostWin.onTouchOutside = ^{ [me handleWindowFocused:NO]; };

	UIView *root = _hostWin.rootViewController.view;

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

	/* Clipped rounded Flyme window surface */
	_cardClip = [[UIView alloc] initWithFrame:_cardShadow.bounds];
	_cardClip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_cardClip.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.97 alpha:1], [UIColor colorWithWhite:0.12 alpha:1]);
	_cardClip.layer.cornerRadius = 22.0;
	_cardClip.layer.cornerCurve = kCACornerCurveContinuous;
	_cardClip.layer.borderWidth = 0.8;
	_cardClip.layer.borderColor = ffw_dyn([UIColor colorWithWhite:0 alpha:0.12], [UIColor colorWithWhite:1 alpha:0.18]).CGColor;
	_cardClip.clipsToBounds = YES;
	[_cardShadow addSubview:_cardClip];

	/* Top Flyme minimalist handle bar */
	_topBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, cardW, barH)];
	_topBar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
	_topBar.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.95 alpha:0.96], [UIColor colorWithWhite:0.16 alpha:0.96]);
	[_cardClip addSubview:_topBar];

	/* Center capsule indicator */
	UIView *pill = [[UIView alloc] initWithFrame:CGRectMake((cardW - 38) / 2, 11.5, 38, 4.5)];
	pill.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
	pill.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.70 alpha:1], [UIColor colorWithWhite:0.48 alpha:1]);
	pill.layer.cornerRadius = 2.25;
	pill.userInteractionEnabled = NO;
	[_topBar addSubview:pill];

	UIImageSymbolConfiguration *btnCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightSemibold];

	/* Top-left: Edge Mini-Dock button */
	UIButton *dockBtn = [UIButton buttonWithType:UIButtonTypeSystem];
	dockBtn.frame = CGRectMake(8, 2, 28, 24);
	dockBtn.tintColor = UIColor.secondaryLabelColor;
	[dockBtn setImage:[UIImage systemImageNamed:@"minus.rectangle" withConfiguration:btnCfg] forState:UIControlStateNormal];
	[dockBtn addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		[me collapseToEdgeDockOnRight:fromRight];
	}] forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:dockBtn];

	/* Subtle app name next to dock button (fades cleanly when narrow) */
	_barTitle = [[UILabel alloc] initWithFrame:CGRectMake(38, 4, MAX(cardW - 108, 40), 20)];
	_barTitle.autoresizingMask = UIViewAutoresizingFlexibleWidth;
	_barTitle.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
	_barTitle.textColor = UIColor.tertiaryLabelColor;
	_barTitle.lineBreakMode = NSLineBreakByTruncatingTail;
	_barTitle.alpha = 0.0;
	_barTitle.userInteractionEnabled = NO;
	[_topBar addSubview:_barTitle];

	/* Top-right: Fullscreen & Close buttons */
	UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
	closeBtn.frame = CGRectMake(cardW - 34, 2, 26, 24);
	closeBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
	closeBtn.tintColor = UIColor.secondaryLabelColor;
	[closeBtn setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:btnCfg] forState:UIControlStateNormal];
	[closeBtn addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		[me dismissAnimated:YES];
	}] forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:closeBtn];

	UIButton *fullBtn = [UIButton buttonWithType:UIButtonTypeSystem];
	fullBtn.frame = CGRectMake(cardW - 62, 2, 26, 24);
	fullBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
	fullBtn.tintColor = UIColor.secondaryLabelColor;
	[fullBtn setImage:[UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right" withConfiguration:btnCfg] forState:UIControlStateNormal];
	[fullBtn addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		[me expandToFullscreen];
	}] forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:fullBtn];

	/* Top bar pan (move / dock / dismiss / expand) & double-tap (fullscreen) */
	UIPanGestureRecognizer *movePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleMovePan:)];
	[_topBar addGestureRecognizer:movePan];
	UITapGestureRecognizer *dblTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(expandToFullscreen)];
	dblTap.numberOfTapsRequired = 2;
	[_topBar addGestureRecognizer:dblTap];

	/* Content viewport */
	_contentHost = [[UIView alloc] initWithFrame:CGRectMake(0, barH, cardW, cardH - barH)];
	_contentHost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_contentHost.backgroundColor = ffw_dyn(UIColor.systemBackgroundColor, [UIColor colorWithWhite:0.08 alpha:1]);
	_contentHost.clipsToBounds = YES;
	[_cardClip addSubview:_contentHost];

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

	/* Bottom-left & bottom-right corner resize handles */
	_resizeBL = [self makeResizeCornerOnRight:NO inCardSize:cardFrame.size];
	_resizeBR = [self makeResizeCornerOnRight:YES inCardSize:cardFrame.size];
	[_cardClip addSubview:_resizeBL];
	[_cardClip addSubview:_resizeBR];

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
	[_cardClip bringSubviewToFront:_resizeBL];
	[_cardClip bringSubviewToFront:_resizeBR];
}

- (void)layoutPresentationView
{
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
	CGFloat hit = 28.0;
	UIView *v = [[UIView alloc] initWithFrame:CGRectMake(right ? (sz.width - hit) : 0, sz.height - hit, hit, hit)];
	v.autoresizingMask = (right ? UIViewAutoresizingFlexibleLeftMargin : UIViewAutoresizingFlexibleRightMargin)
	    | UIViewAutoresizingFlexibleTopMargin;
	v.backgroundColor = UIColor.clearColor;
	v.tag = right ? 1 : 0;

	CAShapeLayer *arc = [CAShapeLayer layer];
	arc.fillColor = UIColor.clearColor.CGColor;
	arc.strokeColor = [UIColor colorWithWhite:0.55 alpha:0.65].CGColor;
	arc.lineWidth = 3.0;
	arc.lineCap = kCALineCapRound;
	UIBezierPath *p = [UIBezierPath bezierPath];
	if (right) {
		[p addArcWithCenter:CGPointMake(hit - 16, hit - 16) radius:10 startAngle:0.15 endAngle:(CGFloat)(M_PI_2 - 0.15) clockwise:YES];
	} else {
		[p addArcWithCenter:CGPointMake(16, hit - 16) radius:10 startAngle:(CGFloat)(M_PI_2 + 0.15) endAngle:(CGFloat)(M_PI - 0.15) clockwise:YES];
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
		_resizeStartFrame = _cardShadow.frame;
		[self.delegate freeformFireHapticSelection:NO];
		[UIView animateWithDuration:0.14 animations:^{ self->_barTitle.alpha = 1.0; }];
		return;
	}
	if (gr.state == UIGestureRecognizerStateChanged) {
		/* r90: lock the CONTENT aspect (card minus the 28 pt bar) and back-calculate width when
		 * the height cap is hit, so the card can never be stretched out of proportion. */
		CGFloat barH = 28.0;
		CGPoint t = [gr translationInView:_hostWin.rootViewController.view];
		CGFloat dx = right ? t.x : -t.x;
		CGFloat startW = MAX(_resizeStartFrame.size.width, 1.0);
		CGFloat startContentH = MAX(_resizeStartFrame.size.height - barH, 100.0);
		CGFloat contentAspect = startContentH / startW;
		CGFloat minW = scr.width * 0.48;
		CGFloat maxW = scr.width * 0.92;
		CGFloat maxCardH = scr.height * 0.86;
		CGFloat newW = MIN(MAX(startW + dx, minW), maxW);
		CGFloat newH = newW * contentAspect + barH;
		if (newH > maxCardH) {
			newH = maxCardH;
			newW = MIN(MAX((newH - barH) / contentAspect, minW), maxW);
			newH = MIN(newW * contentAspect + barH, maxCardH);
		}
		/* L2: never push the card's bottom past the screen while dragging down */
		CGFloat maxBottomH = scr.height - _resizeStartFrame.origin.y - 8.0;
		if (newH > maxBottomH) {
			newH = MAX(maxBottomH, 280.0);
			newW = MIN(MAX((newH - barH) / contentAspect, minW), maxW);
			newH = MIN(newW * contentAspect + barH, MAX(maxBottomH, 280.0));
		}
		if (newH < 280.0) {
			newH = 280.0;
			newW = MIN(MAX((newH - barH) / contentAspect, minW), maxW);
		}
		CGFloat newX = right ? _resizeStartFrame.origin.x : (CGRectGetMaxX(_resizeStartFrame) - newW);
		newX = MIN(MAX(newX, 8.0), scr.width - newW - 8.0);
		_cardShadow.frame = CGRectMake(newX, _resizeStartFrame.origin.y, newW, newH);
		[self layoutPresentationView];
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
		_savedCardFrame = _cardShadow.frame;
		[self persistCardFrame:_savedCardFrame];
		[_session updateLogicalSize:[self logicalSceneSizeForViewport:_contentHost.bounds.size]];
		[UIView animateWithDuration:0.22 animations:^{ self->_barTitle.alpha = 0.0; }];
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
	[_session releaseKeyboardFocus];

	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat pw = 46.0, ph = 62.0;
	CGFloat py = round(_dockYRatio * scr.height - ph / 2.0);
	py = MIN(MAX(py, 76.0), scr.height - ph - 76.0);
	CGRect pillFrame = CGRectMake(right ? (scr.width - pw + 6.0) : -6.0, py, pw, ph);

	if (_dockPill == nil) {
		_dockPill = [[UIView alloc] initWithFrame:pillFrame];
		_dockPill.backgroundColor = ffw_dyn([UIColor colorWithWhite:0.97 alpha:0.94], [UIColor colorWithWhite:0.16 alpha:0.94]);
		_dockPill.layer.cornerRadius = 16.0;
		_dockPill.layer.cornerCurve = kCACornerCurveContinuous;
		_dockPill.layer.shadowColor = UIColor.blackColor.CGColor;
		_dockPill.layer.shadowOpacity = 0.24f;
		_dockPill.layer.shadowRadius = 10.0;
		_dockPill.layer.shadowOffset = CGSizeMake(0, 3.0);

		UIImageView *iv = [[UIImageView alloc] initWithImage:ffw_app_icon(_session.bundleID)];
		iv.tag = 101;
		iv.frame = CGRectMake(right ? 6 : 10, 12, 30, 30);
		iv.layer.cornerRadius = 7.5;
		iv.layer.cornerCurve = kCACornerCurveContinuous;
		iv.clipsToBounds = YES;
		[_dockPill addSubview:iv];

		/* Live active status dot under icon */
		UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(right ? 18 : 22, 48, 6, 6)];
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
		if (iv) iv.frame = CGRectMake(right ? 6 : 10, 12, 30, 30);
		if (dot) dot.frame = CGRectMake(right ? 18 : 22, 48, 6, 6);
	}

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
		[self handleWindowFocused:YES];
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
			if (iv) iv.frame = CGRectMake(nowRight ? 6 : 10, 12, 30, 30);
			if (dot) dot.frame = CGRectMake(nowRight ? 18 : 22, 48, 6, 6);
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
	if (!_cardShadow || _isDocked || !_focused) return;
	CGRect kbEnd = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
	CGSize scr = UIScreen.mainScreen.bounds.size;
	BOOL kbVisible = (kbEnd.origin.y < scr.height - 10.0);
	CGFloat overlap = kbVisible ? (CGRectGetMaxY(_savedCardFrame) - (kbEnd.origin.y - 12.0)) : 0.0;
	CGFloat shift = (overlap > 0) ? MIN(overlap, _savedCardFrame.origin.y - 54.0) : 0.0;
	if (fabs(shift - _kbShiftY) < 1.0) return;
	_kbShiftY = shift;
	CGRect shifted = _savedCardFrame;
	shifted.origin.y -= shift;
	[UIView animateWithDuration:0.25 animations:^{
		self->_cardShadow.frame = shifted;
	}];
}

- (void)expandToFullscreen
{
	HKFreeformSceneSession *sess = _session;
	_session = nil;
	[self dismissWindowOnlyAnimated:YES];
	[sess promoteToFullscreen];
	[self.delegate freeformWindowDidDismiss];
}

- (void)dismissWindowOnlyAnimated:(BOOL)animated
{
	HKFreeformPassThroughWindow *w = _hostWin;
	_hostWin = nil;
	_cardShadow = nil;
	_cardClip = nil;
	_topBar = nil;
	_barTitle = nil;
	_contentHost = nil;
	_placeholderView = nil;
	_statusLabel = nil;
	_resizeBL = nil;
	_resizeBR = nil;
	_zonePreviewLayer = nil;
	_zoneHintBadge = nil;
	_dockPill = nil;
	_isDocked = NO;
	_activeDragHint = HKFFDragHintNone;
	_kbShiftY = 0;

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

- (void)dismissAnimated:(BOOL)animated
{
	[_session invalidate];
	_session = nil;
	[self dismissWindowOnlyAnimated:animated];
	[self.delegate freeformWindowDidDismiss];
}
@end
