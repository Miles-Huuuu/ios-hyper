/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_main.m -- SpringBoard entrypoint for libhakios-freeform.dylib.
 *
 * Orchestrates:
 *   - Phase 0: iOS 27 runtime probe (com.hakios.freeform/probe)
 *   - Phase 2: Flyme bottom-corner swipe trigger + radial Fan Dock
 *   - Phase 3: Flyme floating window container + FrontBoard FBScene host
 *   - Context awareness: queries live LockScreen / Backlight / ControlCenter / Orientation
 *     state (including initial boot state) so overlays never leak over Lock Screen or CC.
 *
 * Safety:
 *   - Loaded ONLY inside SpringBoard (getprogname() check).
 *   - Respects /var/jb/.freeform_disabled and /var/jb/.tweaks_disabled kill switches.
 *   - Zero PrivateFrameworks static linkage; zero idle timers.
 */
#import "freeform_shared.h"
#import "freeform_probe.h"
#import "freeform_corner.h"
#import "freeform_scene.h"
#import "freeform_window.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#include <notify.h>
#include <string.h>
#include <unistd.h>

static id
ffm_shared(const char *clsName)
{
	Class cls = objc_getClass(clsName);
	if (!cls) return nil;
	SEL s1 = sel_registerName("sharedInstanceIfExists");
	if ([cls respondsToSelector:s1]) {
		return ((id (*)(id, SEL))objc_msgSend)(cls, s1);
	}
	SEL s2 = sel_registerName("sharedInstance");
	if ([cls respondsToSelector:s2]) {
		return ((id (*)(id, SEL))objc_msgSend)(cls, s2);
	}
	return nil;
}

static BOOL
ffm_bool(id obj, const char *selName)
{
	if (!obj) return NO;
	SEL s = sel_registerName(selName);
	return [obj respondsToSelector:s] && ((BOOL (*)(id, SEL))objc_msgSend)(obj, s);
}

@interface HKFreeformCoordinator : NSObject <HKFreeformCornerDelegate, HKFreeformWindowHostDelegate>
+ (instancetype)shared;
- (void)start;
@end

@implementation HKFreeformCoordinator {
	NSDictionary *_prefs;
	HKFreeformCornerManager *_cornerMgr;
	HKFreeformWindowController *_winCtrl;
	BOOL _screenBlank;
	BOOL _deviceLocked;
	int _reloadToken;
	int _probeToken;
	int _demoToken;
	int _resetToken;
	int _previewOnToken;
	int _previewOffToken;
	int _blankToken;
	int _lockToken;
	BOOL _started;
}

+ (instancetype)shared
{
	static HKFreeformCoordinator *inst;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ inst = [HKFreeformCoordinator new]; });
	return inst;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_reloadToken = _probeToken = _demoToken = _resetToken = _previewOnToken = _previewOffToken = _blankToken = _lockToken = -1;
	}
	return self;
}

- (UIWindowScene *)freeformActiveWindowScene
{
	UIApplication *app = [UIApplication sharedApplication];
	if (!app) return nil;
	UIScreen *mainScr = UIScreen.mainScreen;
	UIWindowScene *mainFallback = nil;
	UIWindowScene *anyFallback = nil;
	for (UIScene *sc in app.connectedScenes) {
		if (![sc isKindOfClass:[UIWindowScene class]]) continue;
		UIWindowScene *ws = (UIWindowScene *)sc;
		if (ws.screen == mainScr && ws.activationState == UISceneActivationStateForegroundActive) {
			return ws;
		}
		if (ws.screen == mainScr && !mainFallback) mainFallback = ws;
		if (!anyFallback) anyFallback = ws;
	}
	return mainFallback ?: anyFallback;
}

- (BOOL)isLandscapeNow
{
	UIApplication *app = [UIApplication sharedApplication];
	SEL actSel = sel_registerName("activeInterfaceOrientation");
	if (app && [app respondsToSelector:actSel]) {
		UIInterfaceOrientation ori = (UIInterfaceOrientation)((long (*)(id, SEL))objc_msgSend)(app, actSel);
		return (ori == UIInterfaceOrientationLandscapeLeft || ori == UIInterfaceOrientationLandscapeRight);
	}
	CGSize sz = UIScreen.mainScreen.bounds.size;
	return sz.width > sz.height;
}

- (BOOL)isSystemLockedOrBlank
{
	if (_screenBlank || _deviceLocked) {
		return YES;
	}
	@try {
		id bl = ffm_shared("SBBacklightController");
		SEL onSel = sel_registerName("screenIsOn");
		if (bl && [bl respondsToSelector:onSel] && !((BOOL (*)(id, SEL))objc_msgSend)(bl, onSel)) {
			return YES;
		}
		id lsm = ffm_shared("SBLockScreenManager");
		if (ffm_bool(lsm, "isUILocked") || ffm_bool(lsm, "isLockScreenVisible")) {
			return YES;
		}
	} @catch (NSException *ex) {
		(void)ex;
	}
	return NO;
}

- (BOOL)isControlCenterVisible
{
	@try {
		id cc = ffm_shared("SBControlCenterController");
		return ffm_bool(cc, "isVisible") || ffm_bool(cc, "isPresented");
	} @catch (NSException *ex) {
		(void)ex;
	}
	return NO;
}

- (BOOL)shouldHideTriggers
{
	/* r90: Control Center no longer tears down the trigger windows (they were never re-added when
	 * CC was open during a refresh). CC is checked live at touch-down through the delegate below. */
	if ([self isSystemLockedOrBlank]) {
		return YES;
	}
	if ([_prefs[@"avoidLandscape"] boolValue] && [self isLandscapeNow]) {
		return YES;
	}
	return NO;
}

- (BOOL)freeformCornerShouldAcceptTouch
{
	BOOL lockedOrBlank = [self isSystemLockedOrBlank];
	BOOL cc = [self isControlCenterVisible];
	BOOL landscapeBlocked = [_prefs[@"avoidLandscape"] boolValue] && [self isLandscapeNow];
	if (lockedOrBlank || cc || landscapeBlocked) {
		hk_freeform_log(@"corner touch ignored (locked=%d cc=%d landscape=%d)",
		    lockedOrBlank ? 1 : 0, cc ? 1 : 0, landscapeBlocked ? 1 : 0);
		return NO;
	}
	return YES;
}

- (NSString *)frontmostBundleID
{
	UIApplication *app = [UIApplication sharedApplication];
	SEL frontSel = sel_registerName("_accessibilityFrontMostApplication");
	id frontApp = (app && [app respondsToSelector:frontSel])
	    ? ((id (*)(id, SEL))objc_msgSend)(app, frontSel) : nil;
	NSString *bid = (frontApp && [frontApp respondsToSelector:sel_registerName("bundleIdentifier")])
	    ? ((id (*)(id, SEL))objc_msgSend)(frontApp, sel_registerName("bundleIdentifier")) : nil;
	return [bid isKindOfClass:[NSString class]] ? bid : nil;
}

- (void)refreshState
{
	_prefs = hk_freeform_load_prefs();
	BOOL lockedOrBlank = [self isSystemLockedOrBlank];
	BOOL hideTriggers = [self shouldHideTriggers];
	/* r95: never let corner preview stay stuck on after leaving Settings > 小窗. */
	NSString *frontBid = [self frontmostBundleID];
	if (lockedOrBlank || (frontBid != nil && ![frontBid isEqualToString:@"com.apple.Preferences"])) {
		[_cornerMgr setPreviewVisible:NO];
	}
	hk_freeform_log(@"config reload: enabled=%d right=%d left=%d mode=%ld corner=%ld scale=%ld aspect=%ld hidden=%d",
	    [_prefs[@"enabled"] boolValue] ? 1 : 0,
	    [_prefs[@"bottomRightTrigger"] boolValue] ? 1 : 0,
	    [_prefs[@"bottomLeftTrigger"] boolValue] ? 1 : 0,
	    (long)[_prefs[@"triggerMode"] integerValue],
	    (long)[_prefs[@"cornerSizePt"] integerValue],
	    (long)[_prefs[@"defaultScale"] integerValue],
	    (long)[_prefs[@"contentAspectMode"] integerValue],
	    hideTriggers ? 1 : 0);
	[_cornerMgr applyPrefs:_prefs hidden:hideTriggers];
	[_winCtrl applyPrefs:_prefs];
	[_winCtrl setTemporarilyHidden:lockedOrBlank];
}

- (void)start
{
	if (_started) return;
	_started = YES;

	_cornerMgr = [HKFreeformCornerManager new];
	_cornerMgr.delegate = self;
	_winCtrl = [HKFreeformWindowController new];
	_winCtrl.delegate = self;

	__weak HKFreeformCoordinator *me = self;

	notify_register_dispatch(HK_FREEFORM_NOTIFY_RELOAD, &_reloadToken, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		hk_freeform_log(@"Reload prefs notification received");
		[me refreshState];
	});

	notify_register_dispatch(HK_FREEFORM_NOTIFY_PROBE, &_probeToken, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		hk_freeform_log(@"Running Phase 0 iOS 27 runtime probe...");
		(void)hk_freeform_run_runtime_probe();
		hk_freeform_log(@"probe finished -> %@", HK_FREEFORM_PROBE_LOG);
	});

	notify_register_dispatch(HK_FREEFORM_NOTIFY_DEMO, &_demoToken, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		HKFreeformCoordinator *s = me;
		if (!s) return;
		NSArray *apps = s->_prefs[@"fanApps"];
		NSString *demoBid = ([apps isKindOfClass:[NSArray class]] && apps.count > 0)
		    ? apps.firstObject : @"com.apple.mobilenotes";
		hk_freeform_log(@"Demo floating window requested -> %@", demoBid);
		[s->_cornerMgr setPreviewVisible:NO];
		[s->_winCtrl openBundleID:demoBid fromRightCorner:YES];
	});

	notify_register_dispatch(HK_FREEFORM_NOTIFY_RESET, &_resetToken, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		HKFreeformCoordinator *s = me;
		if (!s) return;
		hk_freeform_log(@"Reset notification received -> dismissing all freeform overlays & clearing saved geometry");
		unlink(HK_FREEFORM_STATE_PATH.UTF8String);
		[s->_cornerMgr dismissFanDockAnimated:YES];
		[s->_winCtrl dismissAnimated:YES];
	});

	notify_register_dispatch(HK_FREEFORM_NOTIFY_PREVIEW_ON, &_previewOnToken, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		HKFreeformCoordinator *s = me;
		if (s) [s->_cornerMgr setPreviewVisible:YES];
	});

	notify_register_dispatch(HK_FREEFORM_NOTIFY_PREVIEW_OFF, &_previewOffToken, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		HKFreeformCoordinator *s = me;
		if (s) [s->_cornerMgr setPreviewVisible:NO];
	});

	notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &_blankToken, dispatch_get_main_queue(), ^(int t) {
		uint64_t state = 0;
		notify_get_state(t, &state);
		HKFreeformCoordinator *s = me;
		if (s) {
			s->_screenBlank = (state != 0);
			[s refreshState];
		}
	});
	if (_blankToken >= 0) {
		uint64_t state = 0;
		notify_get_state(_blankToken, &state);
		_screenBlank = (state != 0);
	}

	notify_register_dispatch("com.apple.springboard.lockstate", &_lockToken, dispatch_get_main_queue(), ^(int t) {
		uint64_t state = 0;
		notify_get_state(t, &state);
		HKFreeformCoordinator *s = me;
		if (s) {
			s->_deviceLocked = (state != 0);
			[s refreshState];
		}
	});
	if (_lockToken >= 0) {
		uint64_t state = 0;
		notify_get_state(_lockToken, &state);
		_deviceLocked = (state != 0);
	}

	[NSNotificationCenter.defaultCenter addObserver:self
	                                       selector:@selector(orientationChanged:)
	                                           name:UIDeviceOrientationDidChangeNotification
	                                         object:nil];

	[self attachWhenSceneReadyAttempt:0];
}

- (void)attachWhenSceneReadyAttempt:(int)attempt
{
	if ([self freeformActiveWindowScene] != nil) {
		hk_freeform_log(@"SpringBoard UIWindowScene ready (attempt=%d, locked=%d)", attempt, _deviceLocked ? 1 : 0);
		[self refreshState];
		return;
	}
	if (attempt >= 30) {
		hk_freeform_log(@"Gave up waiting for SpringBoard UIWindowScene");
		return;
	}
	__weak HKFreeformCoordinator *me = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[me attachWhenSceneReadyAttempt:attempt + 1];
	});
}

- (void)orientationChanged:(NSNotification *)note
{
	(void)note;
	[self refreshState];
}

- (void)returnMainWorkspaceToHome
{
	@try {
		id uic = ffm_shared("SBUIController");
		SEL menuSel = sel_registerName("clickedMenuButton");
		SEL homeSel = sel_registerName("handleHomeButtonSinglePressUp");
		if (uic && [uic respondsToSelector:menuSel]) {
			((void (*)(id, SEL))objc_msgSend)(uic, menuSel);
		} else if (uic && [uic respondsToSelector:homeSel]) {
			((void (*)(id, SEL))objc_msgSend)(uic, homeSel);
		}
	} @catch (NSException *ex) {
		hk_freeform_log(@"returnMainWorkspaceToHome exception: %@", ex.reason);
	}
}

/* ---------- Delegates ---------- */

- (void)freeformFireHapticSelection:(BOOL)strong
{
	NSInteger level = [_prefs[@"hapticStrength"] integerValue];
	if (level == HKFreeformHapticOff) return;
	UIImpactFeedbackStyle style = UIImpactFeedbackStyleLight;
	if (level == HKFreeformHapticCrisp) {
		style = strong ? UIImpactFeedbackStyleRigid : UIImpactFeedbackStyleMedium;
	} else if (level == HKFreeformHapticMedium) {
		style = strong ? UIImpactFeedbackStyleMedium : UIImpactFeedbackStyleLight;
	} else {
		style = strong ? UIImpactFeedbackStyleLight : UIImpactFeedbackStyleSoft;
	}
	UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
	[gen prepare];
	[gen impactOccurred];
}

- (void)freeformCornerDidSelectBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight
{
	[_cornerMgr setPreviewVisible:NO];
	hk_freeform_log(@"Corner Fan Dock selected %@ (right=%d)", bundleID, fromRight ? 1 : 0);
	[_winCtrl openBundleID:bundleID fromRightCorner:fromRight];
}

- (void)freeformCornerDidRequestFloatCurrentAppFromRightCorner:(BOOL)fromRight
{
	UIApplication *app = [UIApplication sharedApplication];
	SEL frontSel = sel_registerName("_accessibilityFrontMostApplication");
	id frontApp = (app && [app respondsToSelector:frontSel])
	    ? ((id (*)(id, SEL))objc_msgSend)(app, frontSel) : nil;
	NSString *bid = (frontApp && [frontApp respondsToSelector:sel_registerName("bundleIdentifier")])
	    ? ((id (*)(id, SEL))objc_msgSend)(frontApp, sel_registerName("bundleIdentifier")) : nil;

	if (![bid isKindOfClass:[NSString class]] || bid.length == 0 || [bid isEqualToString:@"com.apple.springboard"]) {
		hk_freeform_log(@"Float current app requested on Home Screen -> ignoring");
		return;
	}
	hk_freeform_log(@"Floating current foreground app: %@", bid);
	[_winCtrl openBundleID:bid fromRightCorner:fromRight];

	/* Gently return underlying workspace to Home so the floated app sits cleanly above SpringBoard */
	__weak HKFreeformCoordinator *me = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.14 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[me returnMainWorkspaceToHome];
	});
}

- (void)freeformWindowDidDismiss
{
	[self refreshState];
}
@end

__attribute__((constructor))
static void
hk_freeform_init(void)
{
	const char *prog = getprogname();
	if (prog == NULL || strcmp(prog, "SpringBoard") != 0) {
		return;
	}
	if (access(HK_FREEFORM_DISABLE_FLAG, F_OK) == 0 || access(HK_FREEFORM_TWEAKS_DISABLE, F_OK) == 0) {
		return;
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		[[HKFreeformCoordinator shared] start];
	});
}
