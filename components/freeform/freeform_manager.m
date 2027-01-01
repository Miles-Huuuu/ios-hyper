/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_manager.m -- Multi-window coordinator & unified EdgeHidden capsule/drawer (r97 Phase 1).
 */
#import "freeform_manager.h"
#import "freeform_scene.h"
#import "freeform_shared.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <notify.h>
#include <dispatch/dispatch.h>
#include <math.h>

static BOOL
ffm_zh(void)
{
	return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
}

static UIColor *
ffm_dyn(UIColor *light, UIColor *dark)
{
	return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
		return t.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
	}];
}

static UIImage *
ffm_app_icon(NSString *bid)
{
	SEL s = sel_registerName("_applicationIconImageForBundleIdentifier:format:scale:");
	if ([UIImage respondsToSelector:s]) {
		return ((UIImage *(*)(id, SEL, NSString *, int, CGFloat))objc_msgSend)(
		    UIImage.class, s, bid, 1, UIScreen.mainScreen.scale);
	}
	return nil;
}

/* ---------- Overlay Window Helpers ---------- */

@interface HKMgrBackdropWindow : UIWindow
@property (nonatomic, copy) BOOL (^pointInsideAnyCard)(CGPoint pt);
@end
@implementation HKMgrBackdropWindow
+ (BOOL)_isSecure { return NO; }
- (BOOL)canBecomeKeyWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
	CGSize bsz = self.bounds.size;
	/* r100: never swallow bottom-center system Home Bar swipe-up touches. */
	if (point.y >= bsz.height - 34.0 && point.x >= 64.0 && point.x <= bsz.width - 64.0) {
		return nil;
	}
	/* r111: NEVER swallow or trigger outside-tap inside any Normal floating window card!
	 * Prevents tap-anywhere-hangs if z-order flips or presenter returns nil hitTest. */
	if (self.pointInsideAnyCard && self.pointInsideAnyCard(point)) {
		return nil;
	}
	return [super hitTest:point withEvent:event];
}
@end

@interface HKMgrEdgeWindow : UIWindow
@property (nonatomic, weak) UIView *hitTarget;
@property (nonatomic, assign) BOOL drawerOpen;
@end
@implementation HKMgrEdgeWindow
+ (BOOL)_isSecure { return NO; }
- (BOOL)canBecomeKeyWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
	if (self.drawerOpen) {
		UIView *v = [super hitTest:point withEvent:event];
		return (v == self) ? nil : v;
	}
	UIView *t = self.hitTarget;
	if (!t || t.hidden || t.alpha < 0.02) return nil;
	CGPoint local = [t convertPoint:point fromView:self];
	return [t pointInside:local withEvent:event] ? [super hitTest:point withEvent:event] : nil;
}
@end

@interface HKMgrEarButton : UIView
@property (nonatomic, assign) BOOL onRight;
@end
@implementation HKMgrEarButton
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

@interface HKMgrRootVC : UIViewController
@end
@implementation HKMgrRootVC
- (BOOL)shouldAutorotate { return NO; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }
@end

/* ---------- Main Multi-Window Manager ---------- */

@implementation HKFreeformWindowManager {
	NSDictionary *_prefs;
	NSMutableArray<HKFreeformWindowController *> *_controllers;
	NSMutableDictionary<NSString *, HKFreeformWindowController *> *_byBundleID;
	__weak HKFreeformWindowController *_focusedCtrl;

	/* Shared backdrop strictly BELOW all floating windows */
	HKMgrBackdropWindow *_backdropWin;
	UIControl *_backdropControl;

	/* Unified EdgeHidden capsule + expandable mini-card drawer (strictly 1 EdgeBack zone slot) */
	HKMgrEdgeWindow *_edgeWin;
	HKMgrEarButton *_earView;
	UIVisualEffectView *_earBlur;
	UIView *_earBar;
	UIView *_earDot;
	UILabel *_earBadge;
	BOOL _edgeOnRight;
	CGFloat _edgeYRatio;
	CGPoint _earDragStart;
	BOOL _drawerOpen;
	UIControl *_drawerBackdrop;
	UIView *_drawerPanel;
	int _edgeZoneToken;

	/* Single keyboard monitor (only runs while >=1 Normal/Hanging window exists) */
	NSTimer *_kbTimer;
	CGFloat _kbTop;
	BOOL _kbFromNotification;
	int _kbMissTicks;

	/* System / thermal state */
	BOOL _systemLockedOrBlank;
	BOOL _ccHidden;
	BOOL _landscapeHidden;
	CFAbsoluteTime _lastRestoreAt;
	NSProcessInfoThermalState _thermalState;
	dispatch_source_t _memSource;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_prefs = hk_freeform_load_prefs();
		_controllers = [NSMutableArray array];
		_byBundleID = [NSMutableDictionary dictionary];
		_edgeOnRight = YES;
		_edgeYRatio = 0.36;
		_kbTop = UIScreen.mainScreen.bounds.size.height;
		_edgeZoneToken = -1;
		_thermalState = NSProcessInfo.processInfo.thermalState;
		(void)notify_register_check(HK_FREEFORM_NOTIFY_EDGEZONE, &_edgeZoneToken);

		NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
		[nc addObserver:self selector:@selector(keyboardWillChange:) name:UIKeyboardWillChangeFrameNotification object:nil];
		[nc addObserver:self selector:@selector(keyboardWillChange:) name:UIKeyboardWillShowNotification object:nil];
		[nc addObserver:self selector:@selector(keyboardWillChange:) name:UIKeyboardWillHideNotification object:nil];
		[nc addObserver:self selector:@selector(thermalStateChanged:) name:NSProcessInfoThermalStateDidChangeNotification object:nil];

		__weak HKFreeformWindowManager *me = self;
		_memSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
		    DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_main_queue());
		if (_memSource) {
			dispatch_source_set_event_handler(_memSource, ^{
				HKFreeformWindowManager *s = me;
				if (!s) return;
				uintptr_t data = dispatch_source_get_data(s->_memSource);
				[s handleMemoryPressure:(data & DISPATCH_MEMORYPRESSURE_CRITICAL) != 0];
			});
			dispatch_resume(_memSource);
		}
	}
	return self;
}

- (void)dealloc
{
	[NSNotificationCenter.defaultCenter removeObserver:self];
	if (_memSource) {
		dispatch_source_cancel(_memSource);
		_memSource = nil;
	}
	[self teardown];
}

- (NSUInteger)windowCount
{
	return _controllers.count;
}

- (NSInteger)maxNormalWindows
{
	NSInteger v = [_prefs[@"maxNormalWindows"] integerValue];
	return (v >= 2) ? 2 : 1;
}

- (NSInteger)maxTotalPool
{
	return ([self maxNormalWindows] >= 2) ? 6 : 5;
}

- (NSInteger)maxLiveRenderScenes
{
	if (_thermalState == NSProcessInfoThermalStateCritical) return 1;
	if (_thermalState == NSProcessInfoThermalStateSerious) return 1;
	return ([self maxNormalWindows] >= 2) ? 2 : 2;
}

- (void)applyPrefs:(NSDictionary *)prefs
{
	_prefs = [prefs copy] ?: hk_freeform_load_prefs();
	for (HKFreeformWindowController *c in [_controllers copy]) {
		[c applyPrefs:_prefs];
	}
	[self enforceWindowBudgets];
	[self syncBackdropAndZOrder];
}

/* ---------- Opening / Deduplication / Lifecycle ---------- */

- (NSArray<HKFreeformWindowController *> *)controllersInMode:(HKFFWindowMode)mode
{
	NSMutableArray *out = [NSMutableArray array];
	for (HKFreeformWindowController *c in _controllers) {
		if (c.mode == mode) [out addObject:c];
	}
	return out;
}

- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight
{
	[self openBundleID:bundleID originType:HKFFOriginCorner fromRightCorner:fromRight];
}

- (void)openBundleID:(NSString *)bundleID fromTopBanner:(BOOL)fromBanner
{
	[self openBundleID:bundleID originType:(fromBanner ? HKFFOriginTop : HKFFOriginCorner) fromRightCorner:YES];
}

- (void)openBundleID:(NSString *)bundleID originType:(HKFFOriginType)origin fromRightCorner:(BOOL)fromRight
{
	if (bundleID.length == 0) return;
	/* r116: tell the coordinator about a newly opened floating app so it can
	 * register the app in the system recent-app-layouts model (App Switcher card).
	 * Broadcast here, the single funnel for corner / banner / demo openings. */
	[NSNotificationCenter.defaultCenter postNotificationName:@"HKFreeformWindowOpenedNotification"
	                                                  object:nil
	                                                userInfo:@{ @"bundleID": bundleID }];

	/* Deduplication: reuse existing live window for single-scene iOS apps (purge any closed zombie) */
	HKFreeformWindowController *existing = _byBundleID[bundleID];
	if (existing && (existing.mode == HKFFWindowModeClosed || !existing.activeBundleID)) {
		hk_freeform_log(@"manager purging stale closed entry for %@", bundleID);
		[_byBundleID removeObjectForKey:bundleID];
		[_controllers removeObject:existing];
		existing = nil;
	}
	if (existing) {
		[self closeDrawerAnimated:NO];
		if (existing.mode == HKFFWindowModeNormal) {
			[self focusController:existing];
			[existing pulseFocusHighlight];
			hk_freeform_log(@"manager dedup focus existing normal %@", bundleID);
		} else {
			[self makeRoomForNormalExcluding:existing];
			[existing restoreFromHangingToNormal];
			[self focusController:existing];
			hk_freeform_log(@"manager dedup restored %@ to normal", bundleID);
		}
		[self refreshAll];
		return;
	}

	[self closeDrawerAnimated:NO];

	/* Enforce total pool cap (evict oldest EdgeHidden first) */
	while ((NSInteger)_controllers.count >= [self maxTotalPool]) {
		HKFreeformWindowController *victim = [self oldestControllerInMode:HKFFWindowModeEdgeHidden]
		    ?: [self oldestControllerInMode:HKFFWindowModeHanging];
		if (!victim) break;
		hk_freeform_log(@"manager pool cap -> evicting %@", victim.activeBundleID ?: @"?");
		for (NSString *k in [_byBundleID allKeysForObject:victim]) [_byBundleID removeObjectForKey:k];
		[victim dismissAnimated:NO];
		[_controllers removeObject:victim];
	}

	[self makeRoomForNormalExcluding:nil];

	CGSize scr = UIScreen.mainScreen.bounds.size;
	HKFreeformWindowController *ctrl = [[HKFreeformWindowController alloc] initManaged];
	ctrl.delegate = self;
	[ctrl applyPrefs:_prefs];
	CGRect initFrame = [self initialFrameForNewNormalWindow:ctrl screen:scr];
	[_controllers addObject:ctrl];
	_byBundleID[bundleID] = ctrl;

	[ctrl openBundleID:bundleID originType:origin fromRightCorner:fromRight initialFrame:initFrame];
	if (_systemLockedOrBlank || _ccHidden || _landscapeHidden) {
		[ctrl setExternalHidden:YES suspendScene:_systemLockedOrBlank];
	}
	[self focusController:ctrl];
	[self refreshAll];
	hk_freeform_log(@"manager opened %@ (total=%lu, maxNormal=%ld)",
	    bundleID, (unsigned long)_controllers.count, (long)[self maxNormalWindows]);
}

- (CGRect)initialFrameForNewNormalWindow:(HKFreeformWindowController *)ctrl screen:(CGSize)scr
{
	CGRect base = [ctrl defaultCardFrameForScreen:scr];
	NSArray<HKFreeformWindowController *> *normals = [self controllersInMode:HKFFWindowModeNormal];
	if (normals.count == 0 || [self maxNormalWindows] < 2) {
		return base;
	}
	/* Diagonal top-left / bottom-right stagger for dual-Normal parallel mode */
	HKFreeformWindowController *other = normals.firstObject;
	CGRect oFr = other.currentCardFrame;
	BOOL otherIsUpper = (CGRectGetMidY(oFr) < scr.height * 0.48);
	CGFloat nx = otherIsUpper ? (scr.width - base.size.width - 14.0) : 14.0;
	CGFloat ny = otherIsUpper ? MAX(76.0, scr.height - base.size.height - 96.0) : 76.0;
	CGRect stagger = CGRectMake(round(nx), round(ny), base.size.width, base.size.height);
	if (hypot(CGRectGetMidX(stagger) - CGRectGetMidX(oFr), CGRectGetMidY(stagger) - CGRectGetMidY(oFr)) < 28.0) {
		stagger.origin.x = MIN(MAX(stagger.origin.x + 26.0, 10.0), scr.width - stagger.size.width - 10.0);
		stagger.origin.y = MIN(MAX(stagger.origin.y + 44.0, 68.0), scr.height - stagger.size.height - 56.0);
	}
	return stagger;
}

- (HKFreeformWindowController *)oldestControllerInMode:(HKFFWindowMode)mode
{
	HKFreeformWindowController *oldest = nil;
	for (HKFreeformWindowController *c in _controllers) {
		if (c.mode != mode) continue;
		if (!oldest || c.lastFocusedAt < oldest.lastFocusedAt) {
			oldest = c;
		}
	}
	return oldest;
}

- (void)makeRoomForNormalExcluding:(HKFreeformWindowController *)keep
{
	NSInteger limit = [self maxNormalWindows];
	NSMutableArray<HKFreeformWindowController *> *normals = [NSMutableArray array];
	for (HKFreeformWindowController *c in _controllers) {
		if (c != keep && c.mode == HKFFWindowModeNormal) {
			[normals addObject:c];
		}
	}
	[normals sortUsingComparator:^NSComparisonResult(HKFreeformWindowController *a, HKFreeformWindowController *b) {
		if (a.lastFocusedAt < b.lastFocusedAt) return NSOrderedAscending;
		if (a.lastFocusedAt > b.lastFocusedAt) return NSOrderedDescending;
		return NSOrderedSame;
	}];
	while ((NSInteger)normals.count >= limit) {
		HKFreeformWindowController *old = normals.firstObject;
		[normals removeObjectAtIndex:0];
		hk_freeform_log(@"manager demoting normal -> hanging: %@", old.activeBundleID ?: @"?");
		[old enterHangingOnRight:old.dockOnRight atYRatio:old.hangYRatio];
	}
}

/* ---------- Z-Band, Backdrop & Focus Arbitration ---------- */

- (void)focusController:(HKFreeformWindowController *)ctrl
{
	HKFreeformWindowController *prev = _focusedCtrl;
	if (prev == ctrl) {
		if (ctrl && ctrl.mode == HKFFWindowModeNormal) {
			[ctrl setManagedFocused:YES];
		}
		[self syncBackdropAndZOrder];
		return;
	}
	/* Strictly release old focus before acquiring new focus */
	if (prev) {
		[prev setManagedFocused:NO];
	}
	_focusedCtrl = (ctrl && ctrl.mode == HKFFWindowModeNormal) ? ctrl : nil;
	if (_focusedCtrl) {
		_focusedCtrl.lastFocusedAt = CFAbsoluteTimeGetCurrent();
		[_focusedCtrl setManagedFocused:YES];
	}
	[self syncBackdropAndZOrder];
}

- (void)syncBackdropAndZOrder
{
	NSArray<HKFreeformWindowController *> *normals = [self controllersInMode:HKFFWindowModeNormal];
	NSArray<HKFreeformWindowController *> *hangings = [self controllersInMode:HKFFWindowModeHanging];

	/* r102+: Z bands 810..848 stay strictly below UIWindowLevelStatusBar (1000) so Control Center,
	 * Notification Banners, LockScreen/CoverSheet, Dynamic Island, Alerts and Keyboard always stay on top. */
	CGFloat nLevel = 815;
	NSArray *sortedNormals = [normals sortedArrayUsingComparator:^NSComparisonResult(HKFreeformWindowController *a, HKFreeformWindowController *b) {
		if (a == self->_focusedCtrl) return NSOrderedDescending;
		if (b == self->_focusedCtrl) return NSOrderedAscending;
		if (a.lastFocusedAt < b.lastFocusedAt) return NSOrderedAscending;
		if (a.lastFocusedAt > b.lastFocusedAt) return NSOrderedDescending;
		return NSOrderedSame;
	}];
	for (HKFreeformWindowController *c in sortedNormals) {
		[c setWindowLevel:nLevel];
		if (c == _focusedCtrl) {
			[c orderWindowFrontWithoutMakingKey];
			if (normals.count >= 2) {
				hk_freeform_log(@"focus raise -> %@ (level=%.0f)", c.activeBundleID ?: @"?", nLevel);
			}
		}
		nLevel = MIN(nLevel + 1.0, 820);
	}
	CGFloat hLevel = 825;
	for (HKFreeformWindowController *c in hangings) {
		[c setWindowLevel:hLevel];
		hLevel = MIN(hLevel + 0.5, 830);
	}

	/* Single shared outside-tap backdrop strictly below all Normal windows */
	NSInteger outsideMode = [_prefs[@"tapOutsideMode"] integerValue];
	BOOL wantBackdrop = (!_systemLockedOrBlank && !_ccHidden && !_landscapeHidden &&
	    normals.count > 0 && outsideMode != HKFreeformTapOutsideIgnore);
	if (wantBackdrop) {
		UIWindowScene *scene = [self.delegate freeformActiveWindowScene];
		if (!_backdropWin && scene) {
			CGSize scr = UIScreen.mainScreen.bounds.size;
			_backdropWin = [[HKMgrBackdropWindow alloc] initWithWindowScene:scene];
			_backdropWin.rootViewController = [HKMgrRootVC new];
			_backdropWin.frame = (CGRect){ CGPointZero, scr };
			_backdropWin.windowLevel = 810;
			_backdropWin.layer.zPosition = 810;
			_backdropWin.backgroundColor = UIColor.clearColor;
			_backdropWin.opaque = NO;
			__weak HKFreeformWindowManager *me = self;
			_backdropWin.pointInsideAnyCard = ^BOOL(CGPoint pt) {
				HKFreeformWindowManager *s = me;
				if (!s) return NO;
				for (HKFreeformWindowController *ctrl in [s controllersInMode:HKFFWindowModeNormal]) {
					CGRect f = ctrl.currentCardFrame;
					if (f.size.width > 20.0 && f.size.height > 20.0 &&
					    CGRectContainsPoint(CGRectInset(f, -16.0, -16.0), pt)) {
						return YES;
					}
				}
				return NO;
			};
			_backdropControl = [[UIControl alloc] initWithFrame:_backdropWin.bounds];
			_backdropControl.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.001];
			SEL hitSel = sel_registerName("setHitTestsAsOpaque:");
			if ([_backdropControl.layer respondsToSelector:hitSel]) {
				((void (*)(id, SEL, BOOL))objc_msgSend)(_backdropControl.layer, hitSel, YES);
			}
			UITapGestureRecognizer *bdTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(sharedBackdropTapped:)];
			bdTap.cancelsTouchesInView = NO;
			[_backdropControl addGestureRecognizer:bdTap];
			[_backdropWin.rootViewController.view addSubview:_backdropControl];
		}
		if (_backdropWin) {
			_backdropWin.windowLevel = 810;
			_backdropWin.layer.zPosition = 810;
			CGSize scr = _backdropWin.bounds.size;
			CGFloat maxH = MAX(scr.height - 36.0, 0.0);
			CGFloat h = MIN(maxH, (_kbTop > 10.0) ? _kbTop : maxH);
			_backdropControl.frame = CGRectMake(0, 0, scr.width, MAX(h, 0.0));
			_backdropWin.hidden = NO;
		}
		/* r111: re-order all Normal windows in front AFTER showing _backdropWin so z-order never inverts. */
		for (HKFreeformWindowController *c in sortedNormals) {
			[c orderWindowFrontWithoutMakingKey];
		}
	} else if (_backdropWin) {
		_backdropWin.hidden = YES;
	}
}

- (void)handleHomeBarInterrupt
{
	static CFAbsoluteTime lastInterruptAt = 0.0;
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - lastInterruptAt < 0.50) return;
	NSArray<HKFreeformWindowController *> *normals = [self controllersInMode:HKFFWindowModeNormal];
	if (normals.count == 0) return;
	lastInterruptAt = now;
	NSInteger mode = [_prefs[@"homeBarInterruptMode"] integerValue];
	hk_freeform_log(@"Home Bar interrupt mode=%ld count=%lu", (long)mode, (unsigned long)normals.count);
	for (HKFreeformWindowController *c in normals) {
		if (mode == HKFreeformHomeInterruptClose) {
			[c dismissAnimated:YES];
		} else if (mode == HKFreeformHomeInterruptHang) {
			[c enterHangingOnRight:_edgeOnRight atYRatio:c.hangYRatio];
		} else {
			[c enterEdgeHiddenOnRight:_edgeOnRight atYRatio:_edgeYRatio];
		}
	}
	[self refreshAll];
}

- (void)reassertNormalForegroundForBundleID:(NSString *)bundleID
{
	if (bundleID.length == 0) return;
	HKFreeformWindowController *c = _byBundleID[bundleID];
	if (!c || c.mode != HKFFWindowModeNormal) return;
	[self focusController:c];
	[self refreshAll];
}

- (void)sharedBackdropTapped:(UITapGestureRecognizer *)gr
{
	if (CFAbsoluteTimeGetCurrent() - _lastRestoreAt < 0.35) {
		hk_freeform_log(@"shared backdrop tap IGNORED (restore cooldown)");
		return;
	}
	HKFreeformWindowController *target = _focusedCtrl ?: [self controllersInMode:HKFFWindowModeNormal].lastObject;
	if (!target) {
		if (_backdropWin) _backdropWin.hidden = YES;
		return;
	}
	if (gr && _backdropWin) {
		CGPoint pt = [gr locationInView:_backdropWin];
		for (HKFreeformWindowController *ctrl in [self controllersInMode:HKFFWindowModeNormal]) {
			CGRect f = ctrl.currentCardFrame;
			if (f.size.width > 20.0 && f.size.height > 20.0 &&
			    CGRectContainsPoint(CGRectInset(f, -16.0, -16.0), pt)) {
				hk_freeform_log(@"shared backdrop tap IGNORED inside card %.0f,%.0f in %@",
				    pt.x, pt.y, NSStringFromCGRect(f));
				[self focusController:ctrl];
				return;
			}
		}
	}
	NSInteger outsideMode = [_prefs[@"tapOutsideMode"] integerValue];
	if (outsideMode == HKFreeformTapOutsideHang) {
		hk_freeform_log(@"shared backdrop tap -> hang %@", target.activeBundleID ?: @"?");
		[self.delegate freeformFireHapticSelection:NO];
		[target enterHangingOnRight:target.dockOnRight atYRatio:target.hangYRatio];
		[self refreshAll];
		return;
	}
	if (outsideMode == HKFreeformTapOutsideClose) {
		hk_freeform_log(@"shared backdrop tap -> dismiss %@", target.activeBundleID ?: @"?");
		[self.delegate freeformFireHapticSelection:NO];
		[target dismissAnimated:YES];
		return;
	}
}

/* ---------- Thermal & Memory Budgets ---------- */

- (void)enforceWindowBudgets
{
	NSInteger budget = [self maxLiveRenderScenes];
	NSArray<HKFreeformWindowController *> *normals = [self controllersInMode:HKFFWindowModeNormal];
	NSInteger used = (NSInteger)normals.count;

	NSMutableArray<HKFreeformWindowController *> *hangings = [[self controllersInMode:HKFFWindowModeHanging] mutableCopy];
	[hangings sortUsingComparator:^NSComparisonResult(HKFreeformWindowController *a, HKFreeformWindowController *b) {
		if (a.lastFocusedAt > b.lastFocusedAt) return NSOrderedAscending;
		if (a.lastFocusedAt < b.lastFocusedAt) return NSOrderedDescending;
		return NSOrderedSame;
	}];
	for (HKFreeformWindowController *h in hangings) {
		if (used < budget) {
			[h setHangingSnapshotFrozen:NO];
			used++;
		} else {
			[h setHangingSnapshotFrozen:YES];
		}
	}
}

- (void)thermalStateChanged:(NSNotification *)note
{
	(void)note;
	_thermalState = NSProcessInfo.processInfo.thermalState;
	hk_freeform_log(@"thermal state changed -> %ld", (long)_thermalState);
	if (_thermalState == NSProcessInfoThermalStateCritical) {
		for (HKFreeformWindowController *c in [_controllers copy]) {
			if (c != _focusedCtrl && c.mode == HKFFWindowModeHanging) {
				[c enterEdgeHiddenOnRight:c.dockOnRight atYRatio:_edgeYRatio];
			}
		}
	}
	[self enforceWindowBudgets];
}

- (void)handleMemoryPressure:(BOOL)critical
{
	hk_freeform_log(@"memory pressure critical=%d (windows=%lu)", critical ? 1 : 0, (unsigned long)_controllers.count);
	if (critical) {
		HKFreeformWindowController *victim = [self oldestControllerInMode:HKFFWindowModeEdgeHidden];
		if (victim) {
			hk_freeform_log(@"memory pressure -> evicting %@", victim.activeBundleID ?: @"?");
			for (NSString *k in [_byBundleID allKeysForObject:victim]) [_byBundleID removeObjectForKey:k];
			[victim dismissAnimated:NO];
			[_controllers removeObject:victim];
			[self refreshAll];
		}
	}
}

/* ---------- Unified EdgeHidden Ear / Capsule + Expandable Drawer ---------- */

- (void)publishEdgeBackZoneActive:(BOOL)active frame:(CGRect)fr screen:(CGSize)scr
{
	uint64_t val = 0;
	if (active && scr.height > 1.0) {
		CGFloat y0 = MAX(fr.origin.y - 16.0, 0.0);
		CGFloat y1 = MIN(CGRectGetMaxY(fr) + 16.0, scr.height);
		uint32_t a = (uint32_t)MIN(MAX(y0 * 1000.0 / scr.height, 0.0), 1000.0);
		uint32_t b = (uint32_t)MIN(MAX(y1 * 1000.0 / scr.height, 0.0), 1000.0);
		val = (uint64_t)(0x8000u | (_edgeOnRight ? 0x4000u : 0u) | ((a * 127u / 1000u) << 7) | (b * 127u / 1000u));
	}
	if (_edgeZoneToken < 0) {
		(void)notify_register_check(HK_FREEFORM_NOTIFY_EDGEZONE, &_edgeZoneToken);
	}
	if (_edgeZoneToken >= 0) {
		(void)notify_set_state(_edgeZoneToken, val);
	}
	notify_post("com.redwood.edgeback/reload");
}

- (void)refreshUnifiedEdgeUI
{
	NSArray<HKFreeformWindowController *> *hidden = [self controllersInMode:HKFFWindowModeEdgeHidden];
	CGSize scr = UIScreen.mainScreen.bounds.size;
	if (hidden.count == 0 || _systemLockedOrBlank || _ccHidden) {
		[self closeDrawerAnimated:NO];
		if (_edgeWin) _edgeWin.hidden = YES;
		[self publishEdgeBackZoneActive:NO frame:CGRectZero screen:scr];
		return;
	}

	UIWindowScene *scene = [self.delegate freeformActiveWindowScene];
	if (!_edgeWin && scene) {
		_edgeWin = [[HKMgrEdgeWindow alloc] initWithWindowScene:scene];
		_edgeWin.rootViewController = [HKMgrRootVC new];
		_edgeWin.frame = (CGRect){ CGPointZero, scr };
		_edgeWin.windowLevel = 835;
		_edgeWin.backgroundColor = UIColor.clearColor;
		_edgeWin.opaque = NO;
		_edgeWin.rootViewController.view.backgroundColor = UIColor.clearColor;

		_earView = [[HKMgrEarButton alloc] initWithFrame:CGRectZero];
		_earBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
		_earBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		_earBlur.layer.cornerRadius = 12.0;
		_earBlur.layer.cornerCurve = kCACornerCurveContinuous;
		_earBlur.layer.borderWidth = 0.5;
		_earBlur.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.42].CGColor;
		_earBlur.clipsToBounds = YES;
		_earBlur.userInteractionEnabled = NO;
		[_earView addSubview:_earBlur];

		_earBar = [UIView new];
		_earBar.backgroundColor = ffm_dyn([UIColor colorWithWhite:0.18 alpha:0.65], [UIColor colorWithWhite:1.0 alpha:0.84]);
		_earBar.layer.cornerRadius = 1.75;
		_earBar.userInteractionEnabled = NO;
		[_earView addSubview:_earBar];

		_earDot = [UIView new];
		_earDot.backgroundColor = [UIColor colorWithRed:0.18 green:0.78 blue:0.44 alpha:1.0];
		_earDot.layer.cornerRadius = 3.0;
		_earDot.userInteractionEnabled = NO;
		[_earView addSubview:_earDot];

		_earBadge = [UILabel new];
		_earBadge.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
		_earBadge.textAlignment = NSTextAlignmentCenter;
		_earBadge.textColor = UIColor.whiteColor;
		_earBadge.backgroundColor = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:0.95];
		_earBadge.layer.cornerRadius = 8.0;
		_earBadge.clipsToBounds = YES;
		_earBadge.userInteractionEnabled = NO;
		[_earView addSubview:_earBadge];

		UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleEarTap)];
		[_earView addGestureRecognizer:tap];
		UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEarPan:)];
		[_earView addGestureRecognizer:pan];
		UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleEarLongPress:)];
		lp.minimumPressDuration = 0.55;
		[_earView addGestureRecognizer:lp];

		[_edgeWin.rootViewController.view addSubview:_earView];
		_edgeWin.hitTarget = _earView;
	}
	if (!_edgeWin) return;

	BOOL multi = (hidden.count >= 2);
	CGFloat ew = multi ? 32.0 : 28.0;
	CGFloat eh = multi ? 76.0 : 64.0;
	CGFloat x = _edgeOnRight ? (scr.width - ew + 10.0) : -10.0;
	CGFloat y = round(_edgeYRatio * scr.height - eh * 0.5);
	y = MIN(MAX(y, 96.0), scr.height - eh - 110.0);
	CGRect fr = CGRectMake(x, y, ew, eh);
	_earView.onRight = _edgeOnRight;
	_earView.frame = fr;
	_earBlur.frame = _earView.bounds;

	CGFloat barX = _edgeOnRight ? 7.0 : (ew - 10.5);
	_earBar.frame = CGRectMake(barX, multi ? 30.0 : (eh - 26.0) * 0.5, 3.5, multi ? 32.0 : 26.0);
	_earDot.hidden = multi;
	_earDot.frame = CGRectMake(barX - 1.25, 10.0, 6.0, 6.0);
	_earBadge.hidden = !multi;
	if (multi) {
		_earBadge.text = [NSString stringWithFormat:@"%lu", (unsigned long)hidden.count];
		_earBadge.frame = CGRectMake(_edgeOnRight ? 3.0 : (ew - 19.0), 8.0, 16.0, 16.0);
	}

	_edgeWin.hidden = NO;
	[self publishEdgeBackZoneActive:YES frame:fr screen:scr];
	if (_drawerOpen) {
		[self rebuildDrawerContentForHidden:hidden];
	}
}

- (void)handleEarTap
{
	NSArray<HKFreeformWindowController *> *hidden = [self controllersInMode:HKFFWindowModeEdgeHidden];
	if (hidden.count == 0) return;
	if (hidden.count == 1) {
		HKFreeformWindowController *c = hidden.firstObject;
		[self makeRoomForNormalExcluding:c];
		[c restoreFromHangingToNormal];
		[self focusController:c];
		[self refreshAll];
		return;
	}
	if (_drawerOpen) {
		[self closeDrawerAnimated:YES];
	} else {
		[self openDrawerForHidden:hidden];
	}
}

- (void)handleEarPan:(UIPanGestureRecognizer *)gr
{
	NSArray<HKFreeformWindowController *> *hidden = [self controllersInMode:HKFFWindowModeEdgeHidden];
	if (hidden.count == 0 || !_edgeWin || !_earView) return;
	CGSize scr = UIScreen.mainScreen.bounds.size;
	UIView *root = _edgeWin.rootViewController.view;
	if (gr.state == UIGestureRecognizerStateBegan) {
		_earDragStart = _earView.center;
		return;
	}
	CGPoint loc = [gr locationInView:root];
	CGPoint t = [gr translationInView:root];
	CGPoint v = [gr velocityInView:root];
	CGFloat inward = _edgeOnRight ? -t.x : t.x;
	CGFloat vIn = _edgeOnRight ? -v.x : v.x;
	if (gr.state == UIGestureRecognizerStateChanged) {
		if (inward <= 24.0) {
			CGFloat ny = MIN(MAX(loc.y, 128.0), scr.height - 142.0);
			_earView.center = CGPointMake(_earDragStart.x, ny);
			_edgeYRatio = ny / MAX(scr.height, 1.0);
		}
		return;
	}
	if (gr.state == UIGestureRecognizerStateEnded) {
		if (inward >= 24.0 || vIn > 650.0) {
			if (hidden.count == 1) {
				HKFreeformWindowController *c = hidden.firstObject;
				[self makeRoomForNormalExcluding:c];
				[c restoreFromHangingToNormal];
				[self focusController:c];
				[self refreshAll];
			} else {
				[self openDrawerForHidden:hidden];
			}
			return;
		}
		_edgeOnRight = (loc.x >= scr.width * 0.5);
		_edgeYRatio = MIN(MAX(loc.y / MAX(scr.height, 1.0), 0.14), 0.80);
		[self refreshUnifiedEdgeUI];
	}
}

- (void)handleEarLongPress:(UILongPressGestureRecognizer *)gr
{
	if (gr.state != UIGestureRecognizerStateBegan) return;
	[self.delegate freeformFireHapticSelection:YES];
	NSArray<HKFreeformWindowController *> *hidden = [self controllersInMode:HKFFWindowModeEdgeHidden];
	if (hidden.count == 1) {
		[hidden.firstObject dismissAnimated:YES];
	} else if (hidden.count >= 2 && _edgeWin.rootViewController) {
		UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil message:nil preferredStyle:UIAlertControllerStyleActionSheet];
		__weak HKFreeformWindowManager *me = self;
		[ac addAction:[UIAlertAction actionWithTitle:(ffm_zh() ? @"关闭全部隐藏小窗" : @"Close All Hidden") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
			(void)a;
			HKFreeformWindowManager *s = me;
			if (!s) return;
			for (HKFreeformWindowController *c in [s controllersInMode:HKFFWindowModeEdgeHidden]) {
				[c dismissAnimated:YES];
			}
		}]];
		[ac addAction:[UIAlertAction actionWithTitle:(ffm_zh() ? @"关闭全部小窗" : @"Close All Windows") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
			(void)a;
			[me dismissAllAnimated:YES];
		}]];
		[ac addAction:[UIAlertAction actionWithTitle:(ffm_zh() ? @"取消" : @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
		[_edgeWin.rootViewController presentViewController:ac animated:YES completion:nil];
	}
}

- (void)openDrawerForHidden:(NSArray<HKFreeformWindowController *> *)hidden
{
	if (!_edgeWin || hidden.count == 0) return;
	_drawerOpen = YES;
	_edgeWin.drawerOpen = YES;
	UIView *root = _edgeWin.rootViewController.view;
	if (!_drawerBackdrop) {
		_drawerBackdrop = [[UIControl alloc] initWithFrame:root.bounds];
		_drawerBackdrop.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.18];
		[_drawerBackdrop addTarget:self action:@selector(drawerBackdropTapped) forControlEvents:UIControlEventTouchDown];
		[root insertSubview:_drawerBackdrop belowSubview:_earView];
	}
	if (!_drawerPanel) {
		_drawerPanel = [[UIView alloc] initWithFrame:CGRectZero];
		_drawerPanel.layer.cornerRadius = 18.0;
		_drawerPanel.layer.cornerCurve = kCACornerCurveContinuous;
		_drawerPanel.layer.shadowColor = UIColor.blackColor.CGColor;
		_drawerPanel.layer.shadowOpacity = 0.25f;
		_drawerPanel.layer.shadowRadius = 18.0;
		_drawerPanel.layer.shadowOffset = CGSizeMake(0, 6);
		_drawerPanel.clipsToBounds = NO;
		UIVisualEffectView *bg = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterial]];
		bg.tag = 900;
		bg.layer.cornerRadius = 18.0;
		bg.layer.cornerCurve = kCACornerCurveContinuous;
		bg.clipsToBounds = YES;
		[_drawerPanel addSubview:bg];
		[root addSubview:_drawerPanel];
	}
	[self rebuildDrawerContentForHidden:hidden];
	_drawerBackdrop.alpha = 0.0;
	_drawerBackdrop.hidden = NO;
	_drawerPanel.alpha = 0.0;
	_drawerPanel.hidden = NO;
	_drawerPanel.transform = CGAffineTransformMakeScale(0.90, 0.90);
	[UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.84 initialSpringVelocity:0.3
	                    options:UIViewAnimationOptionAllowUserInteraction animations:^{
		self->_drawerBackdrop.alpha = 1.0;
		self->_drawerPanel.alpha = 1.0;
		self->_drawerPanel.transform = CGAffineTransformIdentity;
	} completion:nil];
}

- (void)rebuildDrawerContentForHidden:(NSArray<HKFreeformWindowController *> *)hidden
{
	if (!_drawerPanel) return;
	for (UIView *sub in [_drawerPanel.subviews copy]) {
		if (sub.tag != 900) [sub removeFromSuperview];
	}
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat rowH = 54.0, pw = 178.0, footerH = 40.0, pad = 8.0;
	CGFloat ph = pad + hidden.count * rowH + footerH + pad;
	CGFloat px = _edgeOnRight ? (scr.width - pw - 16.0) : 16.0;
	CGFloat py = MIN(MAX(round(_edgeYRatio * scr.height - ph * 0.5), 78.0), scr.height - ph - 96.0);
	_drawerPanel.frame = CGRectMake(px, py, pw, ph);
	UIView *bg = [_drawerPanel viewWithTag:900];
	if (bg) bg.frame = _drawerPanel.bounds;

	__weak HKFreeformWindowManager *me = self;
	for (NSUInteger i = 0; i < hidden.count; i++) {
		HKFreeformWindowController *c = hidden[i];
		CGFloat ry = pad + i * rowH;
		UIButton *row = [UIButton buttonWithType:UIButtonTypeCustom];
		row.frame = CGRectMake(pad, ry, pw - pad * 2, rowH - 6.0);
		row.backgroundColor = ffm_dyn([UIColor colorWithWhite:1.0 alpha:0.55], [UIColor colorWithWhite:1.0 alpha:0.10]);
		row.layer.cornerRadius = 12.0;
		row.clipsToBounds = YES;

		UIImageView *iv = [[UIImageView alloc] initWithImage:ffm_app_icon(c.activeBundleID)];
		iv.frame = CGRectMake(8, 8, 32, 32);
		iv.layer.cornerRadius = 7.5;
		iv.clipsToBounds = YES;
		[row addSubview:iv];

		UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(46, 0, row.bounds.size.width - 78, row.bounds.size.height)];
		lbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
		lbl.textColor = UIColor.labelColor;
		lbl.text = c.displayName;
		lbl.lineBreakMode = NSLineBreakByTruncatingTail;
		[row addSubview:lbl];

		__weak HKFreeformWindowController *wc = c;
		[row addAction:[UIAction actionWithHandler:^(UIAction *a) {
			(void)a;
			HKFreeformWindowManager *s = me;
			HKFreeformWindowController *target = wc;
			if (!s || !target) return;
			[s closeDrawerAnimated:YES];
			[s makeRoomForNormalExcluding:target];
			[target restoreFromHangingToNormal];
			[s focusController:target];
			[s refreshAll];
		}] forControlEvents:UIControlEventTouchUpInside];

		UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
		closeBtn.frame = CGRectMake(row.bounds.size.width - 30, 9, 28, 30);
		[closeBtn setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
		closeBtn.tintColor = UIColor.secondaryLabelColor;
		[closeBtn addAction:[UIAction actionWithHandler:^(UIAction *a) {
			(void)a;
			[wc dismissAnimated:YES];
		}] forControlEvents:UIControlEventTouchUpInside];
		[row addSubview:closeBtn];
		[_drawerPanel addSubview:row];
	}

	UIButton *allBtn = [UIButton buttonWithType:UIButtonTypeSystem];
	allBtn.frame = CGRectMake(pad, ph - footerH - 2, pw - pad * 2, footerH - 6);
	allBtn.backgroundColor = [UIColor colorWithRed:0.92 green:0.26 blue:0.24 alpha:0.16];
	allBtn.layer.cornerRadius = 10.0;
	[allBtn setTitle:(ffm_zh() ? @"全部关闭" : @"Close All") forState:UIControlStateNormal];
	[allBtn setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal];
	allBtn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
	[allBtn addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		[me dismissAllAnimated:YES];
	}] forControlEvents:UIControlEventTouchUpInside];
	[_drawerPanel addSubview:allBtn];
}

- (void)drawerBackdropTapped
{
	[self closeDrawerAnimated:YES];
}

- (void)closeDrawerAnimated:(BOOL)animated
{
	_drawerOpen = NO;
	if (_edgeWin) _edgeWin.drawerOpen = NO;
	if (!_drawerPanel || _drawerPanel.hidden) return;
	if (!animated) {
		_drawerPanel.hidden = YES;
		_drawerBackdrop.hidden = YES;
		return;
	}
	[UIView animateWithDuration:0.16 animations:^{
		self->_drawerPanel.alpha = 0.0;
		self->_drawerBackdrop.alpha = 0.0;
	} completion:^(BOOL finished) {
		(void)finished;
		if (!self->_drawerOpen) {
			self->_drawerPanel.hidden = YES;
			self->_drawerBackdrop.hidden = YES;
		}
	}];
}

/* ---------- Single Keyboard Monitor ---------- */

- (void)syncKeyboardTimer
{
	BOOL need = ([self controllersInMode:HKFFWindowModeNormal].count > 0 ||
	             [self controllersInMode:HKFFWindowModeHanging].count > 0) &&
	            !_systemLockedOrBlank && !_ccHidden && !_landscapeHidden;
	if (need && !_kbTimer) {
		__weak HKFreeformWindowManager *me = self;
		_kbTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
			(void)t;
			[me kbTick];
		}];
		[NSRunLoop.mainRunLoop addTimer:_kbTimer forMode:NSRunLoopCommonModes];
	} else if (!need && _kbTimer) {
		[_kbTimer invalidate];
		_kbTimer = nil;
		_kbTop = UIScreen.mainScreen.bounds.size.height;
		_kbFromNotification = NO;
		_kbMissTicks = 0;
	}
}

- (void)keyboardWillChange:(NSNotification *)note
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	if ([note.name isEqualToString:UIKeyboardWillHideNotification]) {
		_kbFromNotification = NO;
		_kbMissTicks = 0;
		[self broadcastKeyboardTop:scr.height];
		return;
	}
	CGRect kbEnd = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
	/* r116: same transient full-screen host frame filter as freeform_window.m. */
	if (isfinite(kbEnd.origin.y) && kbEnd.origin.y < 120.0 &&
	    isfinite(kbEnd.size.height) && kbEnd.size.height >= scr.height * 0.65) {
		return;
	}
	BOOL vis = isfinite(kbEnd.origin.y) && isfinite(kbEnd.size.height) &&
	    kbEnd.origin.y >= 120.0 && kbEnd.origin.y < scr.height - 10.0 &&
	    kbEnd.size.height > 60.0 && kbEnd.size.height < scr.height * 0.65;
	_kbFromNotification = vis;
	_kbMissTicks = 0;
	[self broadcastKeyboardTop:(vis ? kbEnd.origin.y : scr.height)];
}

- (void)kbTick
{
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat top = scr.height;
	for (UIWindow *w in UIApplication.sharedApplication.windows) {
		if (!w || w.hidden || w.alpha < 0.02) continue;
		NSString *cn = NSStringFromClass(w.class);
		if (![cn containsString:@"Keyboard"] && ![cn containsString:@"TextEffects"]) continue;
		CGRect f = w.frame;
		if (f.size.height < 120.0 || f.size.height > scr.height * 0.65 || f.size.width < scr.width * 0.85) continue;
		if (f.origin.y < top) top = f.origin.y;
	}
	if (top < scr.height - 10.0) {
		_kbMissTicks = 0;
		if (top < _kbTop - 1.0) [self broadcastKeyboardTop:top];
		return;
	}
	if (_kbFromNotification) {
		_kbMissTicks = 0;
		return;
	}
	if (_kbTop < scr.height - 10.0 && ++_kbMissTicks >= 2) {
		_kbMissTicks = 0;
		[self broadcastKeyboardTop:scr.height];
	}
}

- (void)broadcastKeyboardTop:(CGFloat)top
{
	if (fabs(top - _kbTop) < 1.0) return;
	_kbTop = top;
	for (HKFreeformWindowController *c in _controllers) {
		[c applyExternalKeyboardTop:top isFocusedNormal:(c == _focusedCtrl)];
	}
	[self syncBackdropAndZOrder];
}

/* ---------- External System Lifecycle ---------- */

- (void)setSystemLockedOrBlank:(BOOL)locked
{
	if (_systemLockedOrBlank == locked) return;
	_systemLockedOrBlank = locked;
	for (HKFreeformWindowController *c in [_controllers copy]) {
		[c setExternalHidden:locked suspendScene:YES];
	}
	[self refreshAll];
}

- (void)setControlCenterHidden:(BOOL)hidden
{
	if (_ccHidden == hidden) return;
	_ccHidden = hidden;
	BOOL hide = (_systemLockedOrBlank || _ccHidden || _landscapeHidden);
	for (HKFreeformWindowController *c in [_controllers copy]) {
		[c setExternalHidden:hide suspendScene:_systemLockedOrBlank];
	}
	[self refreshAll];
}

- (void)setLandscapeHidden:(BOOL)hidden
{
	if (_landscapeHidden == hidden) return;
	_landscapeHidden = hidden;
	BOOL hide = (_systemLockedOrBlank || _ccHidden || _landscapeHidden);
	for (HKFreeformWindowController *c in [_controllers copy]) {
		[c setExternalHidden:hide suspendScene:_systemLockedOrBlank];
	}
	[self refreshAll];
}

- (void)handleFrontmostAppChanged:(NSString *)frontBid
{
	if (frontBid.length == 0 || [frontBid isEqualToString:@"com.apple.springboard"]) return;
	HKFreeformWindowController *match = _byBundleID[frontBid];
	if (match && match.mode != HKFFWindowModeClosed) {
		hk_freeform_log(@"foreground takeover detected for %@ -> detaching floating shell", frontBid);
		[match detachForFullscreenTakeover];
	}
}

- (void)dismissAllAnimated:(BOOL)animated
{
	[self closeDrawerAnimated:NO];
	NSArray *copy = [_controllers copy];
	for (HKFreeformWindowController *c in copy) {
		[c dismissAnimated:animated];
	}
	if (!animated) {
		[_controllers removeAllObjects];
		[_byBundleID removeAllObjects];
		_focusedCtrl = nil;
		[self refreshAll];
	}
}

- (void)teardown
{
	[self dismissAllAnimated:NO];
	if (_kbTimer) { [_kbTimer invalidate]; _kbTimer = nil; }
	if (_backdropWin) { _backdropWin.hidden = YES; _backdropWin = nil; }
	if (_edgeWin) { _edgeWin.hidden = YES; _edgeWin = nil; }
	[self publishEdgeBackZoneActive:NO frame:CGRectZero screen:UIScreen.mainScreen.bounds.size];
}

- (void)refreshAll
{
	[self enforceWindowBudgets];
	[self syncBackdropAndZOrder];
	[self refreshUnifiedEdgeUI];
	[self syncKeyboardTimer];
}

/* ---------- HKFreeformWindowHostDelegate ---------- */

- (UIWindowScene *)freeformActiveWindowScene
{
	return [self.delegate freeformActiveWindowScene];
}

- (void)freeformFireHapticSelection:(BOOL)strong
{
	[self.delegate freeformFireHapticSelection:strong];
}

- (void)freeformWindowDidDismiss
{
	[self refreshAll];
}

- (void)freeformWindowControllerDidDismiss:(HKFreeformWindowController *)ctrl
{
	if (ctrl) {
		for (NSString *k in [_byBundleID allKeysForObject:ctrl]) {
			[_byBundleID removeObjectForKey:k];
		}
		[_controllers removeObject:ctrl];
		if (_focusedCtrl == ctrl) {
			_focusedCtrl = nil;
			HKFreeformWindowController *fallback = [self controllersInMode:HKFFWindowModeNormal].lastObject;
			if (fallback) [self focusController:fallback];
		}
	}
	[self refreshAll];
}

- (void)freeformWindowController:(HKFreeformWindowController *)ctrl didChangeMode:(HKFFWindowMode)newMode fromMode:(HKFFWindowMode)oldMode
{
	(void)oldMode;
	if (newMode == HKFFWindowModeEdgeHidden) {
		_edgeOnRight = ctrl.dockOnRight;
		_edgeYRatio = ctrl.dockYRatio;
		if (_focusedCtrl == ctrl) {
			_focusedCtrl = nil;
			HKFreeformWindowController *next = [self controllersInMode:HKFFWindowModeNormal].lastObject;
			if (next) [self focusController:next];
		}
	} else if (newMode == HKFFWindowModeHanging) {
		if (_focusedCtrl == ctrl) {
			_focusedCtrl = nil;
			HKFreeformWindowController *next = [self controllersInMode:HKFFWindowModeNormal].lastObject;
			if (next) [self focusController:next];
		}
	} else if (newMode == HKFFWindowModeNormal) {
		_lastRestoreAt = CFAbsoluteTimeGetCurrent();
		[self makeRoomForNormalExcluding:ctrl];
		[self focusController:ctrl];
	}
	[self refreshAll];
}

- (void)freeformWindowControllerDidRequestFocus:(HKFreeformWindowController *)ctrl
{
	[self focusController:ctrl];
}

- (void)freeformWindowControllerDidRequestCloseAll:(HKFreeformWindowController *)ctrl
{
	(void)ctrl;
	[self dismissAllAnimated:YES];
}

- (void)freeformWindowController:(HKFreeformWindowController *)ctrl didStartInteracting:(BOOL)interacting
{
	(void)ctrl;
	(void)interacting;
}

- (void)freeformWindowController:(HKFreeformWindowController *)ctrl didUpdateEdgePosition:(BOOL)right yRatio:(CGFloat)yRatio
{
	(void)ctrl;
	_edgeOnRight = right;
	_edgeYRatio = yRatio;
	[self refreshUnifiedEdgeUI];
}

- (CGRect)freeformWindowController:(HKFreeformWindowController *)ctrl suggestedHangingFrameForRight:(BOOL)right yRatio:(CGFloat)yRatio cardSize:(CGSize)sz
{
	/* 3 zero-overlap vertical slots per side on 440x956 */
	CGSize scr = UIScreen.mainScreen.bounds.size;
	CGFloat margin = 10.0;
	CGFloat slotCenters[3] = { 172.0, 376.0, 580.0 };
	CGFloat scaleY = scr.height / 956.0;
	NSArray<HKFreeformWindowController *> *hangs = [self controllersInMode:HKFFWindowModeHanging];

	CGFloat bestDist = 1e9;
	CGRect best = CGRectZero;
	for (int sideTry = 0; sideTry < 2; sideTry++) {
		BOOL useRight = (sideTry == 0) ? right : !right;
		CGFloat x = useRight ? (scr.width - sz.width - margin) : margin;
		for (int i = 0; i < 3; i++) {
			CGFloat cy = round(slotCenters[i] * scaleY);
			CGFloat y = MIN(MAX(round(cy - sz.height * 0.5), 68.0), MAX(scr.height - sz.height - 96.0, 68.0));
			CGRect cand = CGRectMake(x, y, sz.width, sz.height);
			BOOL occupied = NO;
			for (HKFreeformWindowController *other in hangs) {
				if (other == ctrl) continue;
				if (CGRectIntersectsRect(CGRectInset(cand, 4, 4), CGRectInset(other.currentCardFrame, 4, 4))) {
					occupied = YES;
					break;
				}
			}
			if (occupied) continue;
			CGFloat wantY = yRatio * scr.height;
			CGFloat d = fabs(cy - wantY) + (sideTry == 1 ? 500.0 : 0.0);
			if (d < bestDist) {
				bestDist = d;
				best = cand;
			}
		}
	}
	if (best.size.width > 10.0) return best;
	return CGRectMake(right ? (scr.width - sz.width - margin) : margin,
	    MIN(MAX(round(yRatio * scr.height - sz.height * 0.5), 68.0), MAX(scr.height - sz.height - 96.0, 68.0)),
	    sz.width, sz.height);
}

- (BOOL)freeformWindowControllerCanLiveRender:(HKFreeformWindowController *)ctrl
{
	if (_thermalState == NSProcessInfoThermalStateCritical) return NO;
	if (_thermalState == NSProcessInfoThermalStateSerious) return (ctrl.mode == HKFFWindowModeNormal);
	NSInteger liveCount = 0;
	for (HKFreeformWindowController *c in _controllers) {
		if (c == ctrl) continue;
		if (c.mode == HKFFWindowModeNormal) liveCount++;
		else if (c.mode == HKFFWindowModeHanging && !c.isSnapshotFrozen) liveCount++;
	}
	return liveCount < [self maxLiveRenderScenes];
}

- (NSUInteger)freeformWindowControllerTotalCount
{
	return _controllers.count;
}
@end
