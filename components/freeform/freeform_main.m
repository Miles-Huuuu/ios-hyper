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
#import "freeform_manager.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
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

@interface HKFreeformCoordinator : NSObject <HKFreeformCornerDelegate, HKFreeformManagerDelegate>
+ (instancetype)shared;
- (void)start;
- (void)handleSystemHomeBarInterrupt;
- (BOOL)tryOpenBannerRequestInFreeform:(id)request action:(id)action;
- (void)noteControlCenterPresented:(BOOL)presented;
- (void)syncControlCenterState;
- (void)syncCCReconcileTimerNeeded:(BOOL)needed;
- (void)installSwitcherRegistrationObserver;              /* r116 */
- (void)registerFloatingAppInSwitcher:(NSString *)bid;    /* r116 */
@end

@implementation HKFreeformCoordinator {
	NSDictionary *_prefs;
	HKFreeformCornerManager *_cornerMgr;
	HKFreeformWindowManager *_winMgr;
	BOOL _screenBlank;
	BOOL _deviceLocked;
	BOOL _ccPresentedEvent;
	BOOL _ccHiddenApplied;
	BOOL _loggedCCWindowLevel;
	CFAbsoluteTime _ccEventAt;
	NSTimer *_ccReconcileTimer;
	int _reloadToken;
	int _probeToken;
	int _demoToken;
	int _resetToken;
	int _previewOnToken;
	int _previewOffToken;
	int _blankToken;
	int _lockToken;
	BOOL _started;
	id _layoutMonitor;
	NSString *_lastLayoutFrontBid;
	CFAbsoluteTime _suppressHomeInterruptUntil;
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
		if (ffm_bool(cc, "isVisible") || ffm_bool(cc, "isPresented")) {
			return YES;
		}
		/* r104: iOS 27 SBControlCenterController returns NO even while SBControlCenterWindow is
		 * visibly presented (winlevel: hidden=0 alpha=1.00), causing the 0.5s reconcile timer
		 * to falsely clear _ccPresentedEvent. Check the live CC window directly as well. */
		for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
			if (![sc isKindOfClass:[UIWindowScene class]]) continue;
			for (UIWindow *w in ((UIWindowScene *)sc).windows) {
				if ([NSStringFromClass(w.class) isEqualToString:@"SBControlCenterWindow"] &&
				    !w.hidden && w.alpha > 0.05) {
					return YES;
				}
			}
		}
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
	if (_ccHiddenApplied && !cc && (CFAbsoluteTimeGetCurrent() - _ccEventAt >= 0.4)) {
		[self syncControlCenterState];
	}
	BOOL landscapeBlocked = [_prefs[@"avoidLandscape"] boolValue] && [self isLandscapeNow];
	if (lockedOrBlank || cc || landscapeBlocked) {
		hk_freeform_log(@"corner touch ignored (locked=%d cc=%d landscape=%d)",
		    lockedOrBlank ? 1 : 0, cc ? 1 : 0, landscapeBlocked ? 1 : 0);
		return NO;
	}
	return YES;
}

- (NSString *)frontmostBundleIDWithSource:(const char **)srcOut
{
	/* r101: prefer FBSceneManager foreground non-SpringBoard app scene (accurate even when
	 * _accessibilityFrontMostApplication returns nil on iOS 27). */
	@try {
		id sm = ffm_shared("FBSceneManager");
		SEL scenesSel = sel_registerName("scenes");
		if (sm && [sm respondsToSelector:scenesSel]) {
			NSSet *scenes = ((id (*)(id, SEL))objc_msgSend)(sm, scenesSel);
			for (id sc in scenes) {
				id settings = [sc respondsToSelector:sel_registerName("settings")]
				    ? ((id (*)(id, SEL))objc_msgSend)(sc, sel_registerName("settings")) : nil;
				BOOL fg = settings && [settings respondsToSelector:sel_registerName("isForeground")]
				    && ((BOOL (*)(id, SEL))objc_msgSend)(settings, sel_registerName("isForeground"));
				if (!fg) continue;
				id proc = [sc respondsToSelector:sel_registerName("clientProcess")]
				    ? ((id (*)(id, SEL))objc_msgSend)(sc, sel_registerName("clientProcess")) : nil;
				NSString *bid = (proc && [proc respondsToSelector:sel_registerName("bundleIdentifier")])
				    ? ((id (*)(id, SEL))objc_msgSend)(proc, sel_registerName("bundleIdentifier")) : nil;
				if (![bid isKindOfClass:[NSString class]] || bid.length == 0) {
					id handle = [sc respondsToSelector:sel_registerName("clientHandle")]
					    ? ((id (*)(id, SEL))objc_msgSend)(sc, sel_registerName("clientHandle")) : nil;
					if (handle && [handle respondsToSelector:sel_registerName("bundleIdentifier")]) {
						bid = ((id (*)(id, SEL))objc_msgSend)(handle, sel_registerName("bundleIdentifier"));
					}
				}
				if (![bid isKindOfClass:[NSString class]] || bid.length == 0 ||
				    [bid isEqualToString:@"com.apple.springboard"]) continue;
				CGRect fr = CGRectZero;
				if (settings && [settings respondsToSelector:sel_registerName("frame")]) {
					fr = ((CGRect (*)(id, SEL))objc_msgSend)(settings, sel_registerName("frame"));
				}
				CGSize scr = UIScreen.mainScreen.bounds.size;
				if (fr.size.width >= scr.width * 0.90 && fr.size.height >= scr.height * 0.90) {
					if (srcOut) *srcOut = "fbs";
					return bid;
				}
			}
		}
	} @catch (NSException *ex) {
		(void)ex;
	}
	/* r104: FBSDisplayLayoutMonitor reliably reports the foreground bundleID on iOS 27
	 * (confirmed 100% by rear-cc in r103 logs where FBSceneManager.scenes yielded nil 22/22). */
	if ([_lastLayoutFrontBid isKindOfClass:[NSString class]] && _lastLayoutFrontBid.length > 0 &&
	    ![_lastLayoutFrontBid isEqualToString:@"com.apple.springboard"]) {
		if (srcOut) *srcOut = "layout";
		return _lastLayoutFrontBid;
	}
	UIApplication *app = [UIApplication sharedApplication];
	SEL frontSel = sel_registerName("_accessibilityFrontMostApplication");
	id frontApp = (app && [app respondsToSelector:frontSel])
	    ? ((id (*)(id, SEL))objc_msgSend)(app, frontSel) : nil;
	NSString *bid = (frontApp && [frontApp respondsToSelector:sel_registerName("bundleIdentifier")])
	    ? ((id (*)(id, SEL))objc_msgSend)(frontApp, sel_registerName("bundleIdentifier")) : nil;
	if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
		if (srcOut) *srcOut = "ax";
		return bid;
	}
	if (srcOut) *srcOut = "nil";
	return nil;
}

- (NSString *)frontmostBundleID
{
	return [self frontmostBundleIDWithSource:NULL];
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
	hk_freeform_log(@"config reload: enabled=%d right=%d left=%d mode=%ld cornerStyle=%ld corner=%ld scale=%ld aspect=%ld hidden=%d",
	    [_prefs[@"enabled"] boolValue] ? 1 : 0,
	    [_prefs[@"bottomRightTrigger"] boolValue] ? 1 : 0,
	    [_prefs[@"bottomLeftTrigger"] boolValue] ? 1 : 0,
	    (long)[_prefs[@"triggerMode"] integerValue],
	    (long)[_prefs[@"cornerRegionStyle"] integerValue],
	    (long)[_prefs[@"cornerSizePt"] integerValue],
	    (long)[_prefs[@"defaultScale"] integerValue],
	    (long)[_prefs[@"contentAspectMode"] integerValue],
	    hideTriggers ? 1 : 0);
	BOOL ccVis = [self isControlCenterVisible];
	BOOL effectiveCC = _ccPresentedEvent || ccVis;
	_ccHiddenApplied = effectiveCC;
	[_cornerMgr applyPrefs:_prefs hidden:hideTriggers];
	[_cornerMgr updateKernelContextBlocked:(lockedOrBlank || effectiveCC || ([_prefs[@"avoidLandscape"] boolValue] && [self isLandscapeNow]))];
	[_winMgr applyPrefs:_prefs];
	[_winMgr setSystemLockedOrBlank:lockedOrBlank];
	[_winMgr setControlCenterHidden:effectiveCC];
	[_winMgr setLandscapeHidden:([_prefs[@"avoidLandscape"] boolValue] && [self isLandscapeNow])];
	[self syncCCReconcileTimerNeeded:effectiveCC];
	if (frontBid != nil && ![frontBid isEqualToString:@"com.apple.springboard"]) {
		[_winMgr handleFrontmostAppChanged:frontBid];
	}
}

- (void)start
{
	if (_started) return;
	_started = YES;

	_cornerMgr = [HKFreeformCornerManager new];
	_cornerMgr.delegate = self;
	_winMgr = [HKFreeformWindowManager new];
	_winMgr.delegate = self;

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
		/* r115 cross-review: a shortcut slot is a URL prefix, not a bundle ID — skip it
		 * or the Demo would try to create an FBScene for an illegal identifier. */
		NSString *demoBid = nil;
		if ([apps isKindOfClass:[NSArray class]]) {
			for (id cand in apps) {
				if ([cand isKindOfClass:[NSString class]] &&
				    ![(NSString *)cand hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]) { demoBid = cand; break; }
			}
		}
		if (demoBid == nil) demoBid = @"com.apple.mobilenotes";
		hk_freeform_log(@"Demo floating window requested -> %@", demoBid);
		[s->_cornerMgr setPreviewVisible:NO];
		[s->_winMgr openBundleID:demoBid fromRightCorner:YES];
	});

	notify_register_dispatch(HK_FREEFORM_NOTIFY_RESET, &_resetToken, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		HKFreeformCoordinator *s = me;
		if (!s) return;
		hk_freeform_log(@"Reset notification received -> dismissing all freeform overlays & clearing saved geometry");
		unlink(HK_FREEFORM_STATE_PATH.UTF8String);
		[s->_cornerMgr dismissFanDockAnimated:YES];
		[s->_winMgr dismissAllAnimated:YES];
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

	[self installHomeBarInterruptHook];
	[self installBannerFreeformHook];
	[self installControlCenterHook];
	[self probeSwitcherSelectorsOnce];
	[self installSwitcherRegistrationObserver];
	[self startDisplayLayoutMonitorFallback];
	[self attachWhenSceneReadyAttempt:0];
}

- (void)probeSwitcherSelectorsOnce
{
	/* r116: runs on every boot, prints real iOS 27 signatures WITH type encodings
	 * into the syslog (hk_freeform_probe.m's Phase 0 writes a file only, which is why
	 * "3b. Switcher" never appeared in the boot log). Instance AND class methods. */
	static const char *classes[] = {
		"SBFluidSwitcherGestureManager", "SBMainSwitcherControllerCoordinator",
		"SBMainWorkspace", "SBRecentAppLayouts", "SBAppLayout", "SBDisplayItem",
	};
	for (size_t ci = 0; ci < sizeof(classes) / sizeof(classes[0]); ci++) {
		Class cls = objc_getClass(classes[ci]);
		if (!cls) continue;
		for (int meta = 0; meta < 2; meta++) {
			Class scan = meta ? object_getClass((id)cls) : cls;
			unsigned int cnt = 0, printed = 0;
			Method *ms = class_copyMethodList(scan, &cnt);
			if (!ms) continue;
			NSMutableArray<NSString *> *hits = [NSMutableArray array];
			for (unsigned int i = 0; i < cnt && printed < 15; i++) {
				const char *sn = sel_getName(method_getName(ms[i]));
				if (!sn) continue;
				NSString *low = [@(sn) lowercaseString];
				if (![low containsString:@"recent"] && ![low containsString:@"layout"] &&
				    ![low containsString:@"add"] && ![low containsString:@"insert"] &&
				    ![low containsString:@"front"] && ![low containsString:@"displayitem"] &&
				    ![low containsString:@"bundle"] && ![low containsString:@"switcher"]) continue;
				const char *enc = method_getTypeEncoding(ms[i]);
				[hits addObject:[NSString stringWithFormat:@"%c%s[%s]",
				    meta ? '+' : '-', sn, enc ? enc : "?"]];
				printed++;
			}
			free(ms);
			if (hits.count > 0) {
				hk_freeform_log(@"switcher-probe-r116: %s %c: %@",
				    classes[ci], meta ? '+' : '-', [hits componentsJoinedByString:@", "]);
			}
		}
	}
}

/* ---------- r116: App Switcher (recent app layouts) registration ----------
 * Root cause of "no card in the background": freeform_scene.m launches floating
 * apps headlessly with RBSLaunchRequest (see its header lines 6-7 and
 * -launchHeadlessProcessForBundleID:), so SpringBoard's recent-app-layouts model
 * never learns the app exists. iOS 27 ships no public header for SBRecentAppLayouts
 * / SBAppLayout, and this exact path has a documented respring-recursion history
 * (CHANGELOG.md:669-670, inject_tweaks.c:468,549). Therefore: resolve every class,
 * selector and signature at runtime, verify argument/return types, guard with
 * @try/@catch, register once per bundle ID, and no-op (with a diagnostic log) when
 * anything is uncertain. Never a blind private call. */

/* r116: read-only ivar walk to find a live instance of a target class. */
static id
ffm_find_obj_of_class_in_ivars(id owner, Class targetCls)
{
	if (!owner || !targetCls) return nil;
	for (Class c = object_getClass(owner); c && c != [NSObject class]; c = class_getSuperclass(c)) {
		unsigned int cnt = 0;
		Ivar *ivs = class_copyIvarList(c, &cnt);
		if (!ivs) continue;
		for (unsigned int i = 0; i < cnt; i++) {
			const char *enc = ivar_getTypeEncoding(ivs[i]);
			if (!enc || enc[0] != '@') continue;
			id val = object_getIvar(owner, ivs[i]);
			if (val && [val isKindOfClass:targetCls]) {
				free(ivs);
				return val;
			}
		}
		free(ivs);
	}
	return nil;
}

/* r116: resolve the live SBRecentAppLayouts through SpringBoard's real ownership
 * chain. SBAppSwitcherModel is gone and SBRecentAppLayouts is not a singleton.
 * Only read-only property getters / typed @ ivars are touched, never mutators. */
static id
ffm_resolve_recent_app_layouts(const char **viaOut)
{
	Class recentCls = objc_getClass("SBRecentAppLayouts");
	static const char *roots[] = {
		"SBMainSwitcherControllerCoordinator", "SBMainWorkspace", "SBMainSwitcherViewController",
	};
	static const char *props[] = { "recentAppLayouts", "_recentAppLayouts", "appSwitcherModel" };
	static const char *hops[] = {
		"mainSwitcherControllerCoordinator", "switcherController", "appSwitcherController",
	};
	for (size_t ri = 0; ri < 3; ri++) {
		id root = ffm_shared(roots[ri]);
		if (!root) continue;
		for (size_t pi = 0; pi < 3; pi++) {
			SEL s = sel_registerName(props[pi]);
			if (![root respondsToSelector:s]) continue;
			id m = ((id (*)(id, SEL))objc_msgSend)(root, s);
			if (m && (!recentCls || [m isKindOfClass:recentCls])) {
				if (viaOut) *viaOut = roots[ri];
				return m;
			}
		}
		for (size_t hi = 0; hi < 3; hi++) {
			SEL hs = sel_registerName(hops[hi]);
			if (![root respondsToSelector:hs]) continue;
			id sub = ((id (*)(id, SEL))objc_msgSend)(root, hs);
			if (!sub) continue;
			SEL rs = sel_registerName("recentAppLayouts");
			if ([sub respondsToSelector:rs]) {
				id m = ((id (*)(id, SEL))objc_msgSend)(sub, rs);
				if (m) { if (viaOut) *viaOut = hops[hi]; return m; }
			}
			id iv = recentCls ? ffm_find_obj_of_class_in_ivars(sub, recentCls) : nil;
			if (iv) { if (viaOut) *viaOut = hops[hi]; return iv; }
		}
		id iv = recentCls ? ffm_find_obj_of_class_in_ivars(root, recentCls) : nil;
		if (iv) { if (viaOut) *viaOut = roots[ri]; return iv; }
	}
	id direct = ffm_shared("SBRecentAppLayouts");
	if (direct) { if (viaOut) *viaOut = "SBRecentAppLayouts"; return direct; }
	return nil;
}

static NSMutableSet<NSString *> *ffm_switcher_registered;
static dispatch_once_t ffm_switcher_once;

- (void)installSwitcherRegistrationObserver
{
	__weak HKFreeformCoordinator *me = self;
	[NSNotificationCenter.defaultCenter addObserverForName:@"HKFreeformWindowOpenedNotification"
	                                                object:nil
	                                                 queue:NSOperationQueue.mainQueue
	                                            usingBlock:^(NSNotification *n) {
		NSString *bid = [n.userInfo[@"bundleID"] isKindOfClass:[NSString class]] ? n.userInfo[@"bundleID"] : nil;
		if (bid.length == 0) return;
		HKFreeformCoordinator *s = me;
		if (!s) return;
		/* Let the headless scene settle before touching the switcher model. */
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			[s registerFloatingAppInSwitcher:bid];
		});
	}];
}

- (void)registerFloatingAppInSwitcher:(NSString *)bid
{
	if (bid.length == 0 || ![_prefs[@"registerInSwitcher"] boolValue]) return;
	dispatch_once(&ffm_switcher_once, ^{ ffm_switcher_registered = [NSMutableSet set]; });
	@synchronized (ffm_switcher_registered) {
		if ([ffm_switcher_registered containsObject:bid]) return;
	}

	/* 1. r116: resolve the LIVE recent-app-layouts model through SpringBoard's
	 * ownership chain. The old "shared instance of 3 class names" check failed
	 * 12/12 times on the real device (no shared instance ...) and is now replaced. */
	const char *via = NULL;
	id model = ffm_resolve_recent_app_layouts(&via);
	Class modelCls = model ? object_getClass(model) : NULL;
	const char *used = via ?: (modelCls ? class_getName(modelCls) : "?");
	if (!model || !modelCls) {
		hk_freeform_log(@"switcher-reg: no recent app layouts model, skip (switcher-probe-r116 has signatures)");
		return;
	}
	hk_freeform_log(@"switcher-reg: resolved model %s via %s", class_getName(modelCls), via ?: "?");

	/* 2. r115 cross-review: only an EXACT, known-safe single-object add selector may be
	 * called. Blind-matching the first "add"/"insert" + "Layout" method can hit
	 * addRecentAppLayoutsObserver: or an assertion registrar -> SpringBoard respring,
	 * and @try/@catch cannot stop EXC_BAD_ACCESS / SIGABRT / Swift traps. */
	static const char *kSafeAddSels[] = {
		"addAppLayout:", "insertAppLayout:", "addRecentAppLayout:", "addToFront:", /* r116 */
	};
	unsigned int cnt = 0;
	Method *ms = class_copyMethodList(modelCls, &cnt);
	SEL addSel = NULL;
	NSMutableArray<NSString *> *cands = [NSMutableArray array];
	for (unsigned int i = 0; i < cnt; i++) {
		const char *sn = sel_getName(method_getName(ms[i]));
		if (!sn) continue;
		if (strstr(sn, "Layout") || strstr(sn, "layout")) [cands addObject:@(sn)];
		if (addSel) continue;
		if (strstr(sn, "Observer") || strstr(sn, "observer") ||
		    strstr(sn, "Assertion") || strstr(sn, "assertion")) continue;
		if (method_getNumberOfArguments(ms[i]) != 3) continue;
		char at[32] = { 0 }, rt[32] = { 0 };
		method_getArgumentType(ms[i], 2, at, sizeof(at));
		method_getReturnType(ms[i], rt, sizeof(rt));
		if (at[0] != '@' || (rt[0] != 'v' && rt[0] != 'B')) continue;
		BOOL known = NO;
		for (size_t k = 0; k < sizeof(kSafeAddSels) / sizeof(kSafeAddSels[0]); k++) {
			if (strcmp(sn, kSafeAddSels[k]) == 0) { known = YES; break; }
		}
		if (!known) continue;
		addSel = method_getName(ms[i]);
	}
	free(ms);
	hk_freeform_log(@"switcher-reg: %s layout-methods=[%@]", used, [cands componentsJoinedByString:@", "]);
	if (!addSel) {
		hk_freeform_log(@"switcher-reg: no exact safe add selector, skip (probe log has the full list)");
		return;
	}

	/* 3. r115 cross-review: NEVER pass NSString *bid into an arbitrary "Layout" class
	 * factory (it may expect SBDisplayItem * / NSDictionary * / NSData * -> crash).
	 * Only the exact bundle-identifier factory is allowed; wait for the Phase 0 / 3b
	 * probe for the real SBDisplayItem signature before adding anything else. */
	Class layoutCls = objc_getClass("SBAppLayout");
	id layout = nil;
	if (layoutCls) {
		static const char *kSafeFactory = "appLayoutWithBundleIdentifier:";
		unsigned int ccnt = 0;
		Method *cms = class_copyMethodList(object_getClass((id)layoutCls), &ccnt);
		NSMutableArray<NSString *> *factoryCands = [NSMutableArray array];
		for (unsigned int i = 0; i < ccnt; i++) {
			const char *sn = sel_getName(method_getName(cms[i]));
			if (!sn) continue;
			if (strstr(sn, "Layout") || strstr(sn, "layout")) {
				[factoryCands addObject:[NSString stringWithFormat:@"+%s", sn]];
			}
			if (layout || strcmp(sn, kSafeFactory) != 0) continue;
			if (method_getNumberOfArguments(cms[i]) != 3) continue;
			char rt[32] = { 0 }, at[32] = { 0 };
			method_getReturnType(cms[i], rt, sizeof(rt));
			method_getArgumentType(cms[i], 2, at, sizeof(at));
			if (rt[0] != '@' || at[0] != '@') continue;
			@try {
				id made = ((id (*)(id, SEL, id))objc_msgSend)((id)layoutCls, method_getName(cms[i]), bid);
				if ([made isKindOfClass:layoutCls]) { layout = made; break; }
			} @catch (NSException *ex) {
				hk_freeform_log(@"switcher-reg: factory %s threw %@", sn, ex.reason);
			}
		}
		free(cms);
		hk_freeform_log(@"switcher-reg: SBAppLayout factories=[%@]", [factoryCands componentsJoinedByString:@", "]);
	}
	/* r116: if the bundle-identifier factory is absent, try the strictly verified
	 * SBDisplayItem -> SBAppLayout chain. Every argument/return type must match. */
	if (!layout && layoutCls) {
		Class itemCls = objc_getClass("SBDisplayItem");
		SEL itemSel = sel_registerName("displayItemWithType:bundleIdentifier:uniqueIdentifier:");
		SEL layoutSel = sel_registerName("appLayoutWithDisplayItem:");
		Method im = itemCls ? class_getClassMethod(itemCls, itemSel) : NULL;
		Method lm = class_getClassMethod(layoutCls, layoutSel);
		if (im && lm && method_getNumberOfArguments(im) == 5 && method_getNumberOfArguments(lm) == 3) {
			char ia2[32] = { 0 }, ia3[32] = { 0 }, ia4[32] = { 0 }, irt[32] = { 0 };
			char la2[32] = { 0 }, lrt[32] = { 0 };
			method_getReturnType(im, irt, sizeof(irt));
			method_getArgumentType(im, 2, ia2, sizeof(ia2));
			method_getArgumentType(im, 3, ia3, sizeof(ia3));
			method_getArgumentType(im, 4, ia4, sizeof(ia4));
			method_getReturnType(lm, lrt, sizeof(lrt));
			method_getArgumentType(lm, 2, la2, sizeof(la2));
			BOOL iok = irt[0] == '@' && (ia2[0] == 'q' || ia2[0] == 'Q' || ia2[0] == 'i' || ia2[0] == 'l') &&
			           ia3[0] == '@' && ia4[0] == '@';
			BOOL lok = lrt[0] == '@' && la2[0] == '@';
			if (iok && lok) {
				@try {
					NSString *uid = [NSString stringWithFormat:@"sceneID:%@-default", bid];
					id item = ((id (*)(id, SEL, NSInteger, id, id))objc_msgSend)((id)itemCls, itemSel, 0, bid, uid);
					if ([item isKindOfClass:itemCls]) {
						id made = ((id (*)(id, SEL, id))objc_msgSend)((id)layoutCls, layoutSel, item);
						if ([made isKindOfClass:layoutCls]) layout = made;
					}
				} @catch (NSException *ex) {
					hk_freeform_log(@"switcher-reg: displayitem chain threw %@", ex.reason);
				}
			}
		}
		hk_freeform_log(@"switcher-reg: displayitem chain %@ (item=%s layout=%s)",
		    layout ? @"OK" : @"unavailable", im ? "yes" : "no", lm ? "yes" : "no");
	}
	if (!layout) {
		hk_freeform_log(@"switcher-reg: could not build SBAppLayout for %@, skip (no blind private call)", bid);
		return;
	}

	/* 4. One guarded, idempotent registration. */
	@try {
		((void (*)(id, SEL, id))objc_msgSend)(model, addSel, layout);
		@synchronized (ffm_switcher_registered) { [ffm_switcher_registered addObject:bid]; }
		hk_freeform_log(@"switcher-reg: registered %@ via -[%s %s]", bid, used, sel_getName(addSel));
	} @catch (NSException *ex) {
		hk_freeform_log(@"switcher-reg: add threw %@ (leaving unregistered)", ex.reason);
	}
}

- (void)startDisplayLayoutMonitorFallback
{
	/* r101: zero-private-selector Home Bar / AppSwitcher interrupt fallback via FBSDisplayLayoutMonitor. */
	Class monCls = objc_getClass("FBSDisplayLayoutMonitor");
	Class cfgCls = objc_getClass("FBSDisplayLayoutMonitorConfiguration");
	if (!monCls || !cfgCls) return;
	@try {
		SEL cfgSel = sel_registerName("configurationForDefaultMainDisplayMonitor");
		SEL monSel = sel_registerName("monitorWithConfiguration:");
		SEL setH = sel_registerName("setTransitionHandler:");
		if (![cfgCls respondsToSelector:cfgSel] || ![monCls respondsToSelector:monSel]) return;
		id cfg = ((id (*)(id, SEL))objc_msgSend)(cfgCls, cfgSel);
		if (!cfg || ![cfg respondsToSelector:setH]) return;
		__weak HKFreeformCoordinator *me = self;
		void (^handler)(id, id, id) = ^(id monitor, id layout, id ctx) {
			(void)monitor; (void)ctx;
			if (!layout || ![layout respondsToSelector:sel_registerName("elements")]) return;
			NSArray *elems = ((id (*)(id, SEL))objc_msgSend)(layout, sel_registerName("elements"));
			BOOL sawSwitcher = NO;
			NSString *topBid = nil;
			for (id el in elems) {
				NSString *ident = [el respondsToSelector:sel_registerName("identifier")]
				    ? ((id (*)(id, SEL))objc_msgSend)(el, sel_registerName("identifier")) : nil;
				NSString *bid = [el respondsToSelector:sel_registerName("bundleIdentifier")]
				    ? ((id (*)(id, SEL))objc_msgSend)(el, sel_registerName("bundleIdentifier")) : nil;
				if (ident && [ident rangeOfString:@"Switcher" options:NSCaseInsensitiveSearch].location != NSNotFound) {
					sawSwitcher = YES;
				}
				if ([bid isKindOfClass:[NSString class]] && bid.length > 0 && ![bid isEqualToString:@"com.apple.springboard"]) {
					topBid = bid;
				}
			}
			dispatch_async(dispatch_get_main_queue(), ^{
				HKFreeformCoordinator *s = me;
				if (!s) return;
				[s syncControlCenterState];
				NSString *prev = s->_lastLayoutFrontBid;
				s->_lastLayoutFrontBid = topBid;
				if (topBid != nil && ![topBid isEqualToString:prev]) {
					[NSNotificationCenter.defaultCenter postNotificationName:@"HKFreeformFrontmostChangedNotification"
					                                                  object:nil
					                                                userInfo:@{ @"bundleID": topBid }];
				}
				if (sawSwitcher || (prev != nil && topBid == nil)) {
					[s handleSystemHomeBarInterrupt];
				}
			});
		};
		((void (*)(id, SEL, id))objc_msgSend)(cfg, setH, handler);
		_layoutMonitor = ((id (*)(id, SEL, id))objc_msgSend)(monCls, monSel, cfg);
		hk_freeform_log(@"Home Bar fallback monitor started: FBSDisplayLayoutMonitor=%@", _layoutMonitor ? @"ok" : @"nil");
	} @catch (NSException *ex) {
		hk_freeform_log(@"FBSDisplayLayoutMonitor exception: %@", ex.reason);
	}
}

static IMP orig_sw_gesture_began;
static void
my_sw_gesture_began(id self, SEL cmd, id arg1)
{
	if (orig_sw_gesture_began) {
		((void (*)(id, SEL, id))orig_sw_gesture_began)(self, cmd, arg1);
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		[[HKFreeformCoordinator shared] handleSystemHomeBarInterrupt];
	});
}

static IMP orig_sw_activate;
static void
my_sw_activate(id self, SEL cmd, long long env, long long mode, BOOL animated, id completion)
{
	if (orig_sw_activate) {
		((void (*)(id, SEL, long long, long long, BOOL, id))orig_sw_activate)(self, cmd, env, mode, animated, completion);
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		[[HKFreeformCoordinator shared] handleSystemHomeBarInterrupt];
	});
}

- (void)installHomeBarInterruptHook
{
	/* r100: listen to SpringBoard switcher/Home gestures so swiping the system Home Bar
	 * always interrupts Normal floating windows (edge-hide or close per user pref). */
	Class gm = objc_getClass("SBFluidSwitcherGestureManager");
	if (gm) {
		SEL s = sel_registerName("fluidSwitcherGestureTransactionBegan:");
		Method m = class_getInstanceMethod(gm, s);
		if (m && !orig_sw_gesture_began) {
			orig_sw_gesture_began = method_getImplementation(m);
			method_setImplementation(m, (IMP)my_sw_gesture_began);
			hk_freeform_log(@"Home Bar hook installed: SBFluidSwitcherGestureManager.fluidSwitcherGestureTransactionBegan:");
		}
	}
	Class sc = objc_getClass("SBMainSwitcherControllerCoordinator");
	if (sc) {
		SEL s = sel_registerName("_activateSwitcherFromMode:inDisplayMode:animated:completion:");
		Method m = class_getInstanceMethod(sc, s);
		if (m && !orig_sw_activate) {
			orig_sw_activate = method_getImplementation(m);
			method_setImplementation(m, (IMP)my_sw_activate);
			hk_freeform_log(@"Home Bar hook installed: SBMainSwitcherControllerCoordinator._activateSwitcher");
		}
	}
}

- (void)handleSystemHomeBarInterrupt
{
	if ([self isSystemLockedOrBlank]) return;
	if (CFAbsoluteTimeGetCurrent() < _suppressHomeInterruptUntil) {
		return;
	}
	[_winMgr handleHomeBarInterrupt];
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
	/* r107: iOS 27 SBMainWorkspace uses the 4-arg selector
	 * requestTransitionWithOptions:displayConfiguration:builder:validator: (confirmed by freeform_probe.m).
	 * Also log every branch explicitly so a silent no-op can never hide behind homeReady=0. */
	@try {
		id ws = ffm_shared("SBMainWorkspace");
		Class homeEntCls = objc_getClass("SBHomeScreenEntity");
		Class dispMgrCls = objc_getClass("FBDisplayManager");
		id dispCfg = (dispMgrCls && [dispMgrCls respondsToSelector:sel_registerName("mainConfiguration")])
		    ? ((id (*)(id, SEL))objc_msgSend)(dispMgrCls, sel_registerName("mainConfiguration")) : nil;
		SEL entSel = sel_registerName("entity");
		SEL tx4Sel = sel_registerName("requestTransitionWithOptions:displayConfiguration:builder:validator:");
		SEL tx2Sel = sel_registerName("requestTransitionWithOptions:builder:");
		BOOL hasEnt = (homeEntCls && [homeEntCls respondsToSelector:entSel]);
		BOOL hasTx4 = (ws && [ws respondsToSelector:tx4Sel]);
		BOOL hasTx2 = (ws && [ws respondsToSelector:tx2Sel]);
		if (ws && hasEnt && (hasTx4 || hasTx2)) {
			id homeEnt = ((id (*)(id, SEL))objc_msgSend)(homeEntCls, entSel);
			if (homeEnt) {
				void (^builder)(id) = ^(id req) {
					SEL setReason = sel_registerName("setEventLabel:");
					if ([req respondsToSelector:setReason]) {
						((void (*)(id, SEL, id))objc_msgSend)(req, setReason, @"HyperIOS-FreeformReturnHome");
					}
					SEL modApp = sel_registerName("modifyApplicationContext:");
					if ([req respondsToSelector:modApp]) {
						void (^ctxBlk)(id) = ^(id ctx) {
							SEL setEnt = sel_registerName("setActivatingEntity:");
							if ([ctx respondsToSelector:setEnt]) {
								((void (*)(id, SEL, id))objc_msgSend)(ctx, setEnt, homeEnt);
							}
							SEL setAnimDis = sel_registerName("setAnimationDisabled:");
							if ([ctx respondsToSelector:setAnimDis]) {
								((void (*)(id, SEL, BOOL))objc_msgSend)(ctx, setAnimDis, YES);
							}
						};
						((void (*)(id, SEL, id))objc_msgSend)(req, modApp, ctxBlk);
					}
				};
				BOOL ok = NO;
				if (hasTx4) {
					BOOL (^validator)(id) = ^BOOL(id req) { (void)req; return YES; };
					ok = ((BOOL (*)(id, SEL, NSUInteger, id, id, id))objc_msgSend)(ws, tx4Sel, 0, dispCfg, builder, validator);
					hk_freeform_log(@"returnMainWorkspaceToHome: SBMainWorkspace 4-arg tx requested ok=%d dispCfg=%d",
					    ok ? 1 : 0, dispCfg ? 1 : 0);
				} else {
					((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(ws, tx2Sel, 0, builder);
					ok = YES;
					hk_freeform_log(@"returnMainWorkspaceToHome: SBMainWorkspace 2-arg tx requested");
				}
				if (ok) {
					return;
				}
			} else {
				hk_freeform_log(@"returnMainWorkspaceToHome: SBHomeScreenEntity.entity returned nil");
			}
		} else {
			hk_freeform_log(@"returnMainWorkspaceToHome: ws=%s ent=%d tx4=%d tx2=%d",
			    ws ? object_getClassName(ws) : "nil", hasEnt ? 1 : 0, hasTx4 ? 1 : 0, hasTx2 ? 1 : 0);
		}
	} @catch (NSException *ex) {
		hk_freeform_log(@"returnMainWorkspaceToHome workspace exception: %@", ex.reason);
	}
	@try {
		id uic = ffm_shared("SBUIController");
		SEL homeSel = sel_registerName("handleHomeButtonSinglePressUp");
		SEL menuSel = sel_registerName("clickedMenuButton");
		BOOL hasHome = (uic && [uic respondsToSelector:homeSel]);
		BOOL hasMenu = (uic && [uic respondsToSelector:menuSel]);
		if (hasHome) {
			((void (*)(id, SEL))objc_msgSend)(uic, homeSel);
			hk_freeform_log(@"returnMainWorkspaceToHome: SBUIController handleHomeButtonSinglePressUp");
		} else if (hasMenu) {
			((void (*)(id, SEL))objc_msgSend)(uic, menuSel);
			hk_freeform_log(@"returnMainWorkspaceToHome: SBUIController clickedMenuButton");
		} else {
			hk_freeform_log(@"returnMainWorkspaceToHome: SBUIController fallback unavailable (uic=%s)",
			    uic ? object_getClassName(uic) : "nil");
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

- (NSString *)freeformFrontmostBundleID
{
	return [self frontmostBundleID];
}

- (void)freeformCornerDidSelectBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight
{
	[_cornerMgr setPreviewVisible:NO];
	hk_freeform_log(@"Corner Fan Dock selected %@ (right=%d)", bundleID, fromRight ? 1 : 0);
	/* r115: shortcut entries open their URL scheme instead of floating an app. */
	if ([bundleID hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]) {
		NSDictionary *item = hk_freeform_shortcut_items()[bundleID];
		NSString *raw = item[@"url"];
		NSURL *u = (raw.length > 0) ? [NSURL URLWithString:raw] : nil;
		if (!u) {
			hk_freeform_log(@"Fan Dock shortcut unknown id %@", bundleID);
			return;
		}
		hk_freeform_log(@"Fan Dock shortcut -> %@", raw);
		[UIApplication.sharedApplication openURL:u options:@{} completionHandler:^(BOOL ok) {
			hk_freeform_log(@"Fan Dock shortcut openURL result=%d", ok ? 1 : 0);
		}];
		return;
	}
	[_winMgr openBundleID:bundleID fromRightCorner:fromRight];
}

- (void)openCurrentAppAfterHomeReady:(NSString *)bid fromRight:(BOOL)fromRight attempt:(int)attempt
{
	/* r109: r108 log proved SBMainWorkspace 4-arg tx ok=1 genuinely returns Home, but
	 * FBSDisplayLayoutMonitor took >540ms (L8017->L8055, L9093->L9121). Wait up to 1.2s
	 * (20 x 60ms) while still opening immediately once homeReady turns true. */
	BOOL homeReady = (_lastLayoutFrontBid == nil || [_lastLayoutFrontBid isEqualToString:@"com.apple.springboard"]);
	if ((attempt >= 2 && homeReady) || attempt >= 20) {
		hk_freeform_log(@"Current-app float opening %@ (homeReady=%d attempt=%d)", bid, homeReady ? 1 : 0, attempt);
		[_winMgr openBundleID:bid fromRightCorner:fromRight];
		__weak HKFreeformCoordinator *me = self;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			HKFreeformCoordinator *s2 = me;
			if (s2) [s2->_winMgr reassertNormalForegroundForBundleID:bid];
		});
		return;
	}
	__weak HKFreeformCoordinator *me = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[me openCurrentAppAfterHomeReady:bid fromRight:fromRight attempt:attempt + 1];
	});
}

- (void)freeformCornerDidRequestFloatCurrentAppFromRightCorner:(BOOL)fromRight
{
	/* r100: use the bundleID snapshotted at ffedge BEGIN (before Fan Dock appeared),
	 * return main workspace to Home FIRST, then open floating window so it is the Last Writer. */
	NSString *bid = _cornerMgr.capturedFrontBundleID;
	if (![bid isKindOfClass:[NSString class]] || bid.length == 0 || [bid isEqualToString:@"com.apple.springboard"]) {
		bid = [self frontmostBundleID];
	}
	if (![bid isKindOfClass:[NSString class]] || bid.length == 0 || [bid isEqualToString:@"com.apple.springboard"]) {
		bid = _lastLayoutFrontBid;
	}
	if (![bid isKindOfClass:[NSString class]] || bid.length == 0 || [bid isEqualToString:@"com.apple.springboard"]) {
		hk_freeform_log(@"Float current app requested on Home Screen -> ignoring");
		return;
	}
	hk_freeform_log(@"Floating current foreground app (Home-first): %@", bid);
	_suppressHomeInterruptUntil = CFAbsoluteTimeGetCurrent() + 1.10;
	[self returnMainWorkspaceToHome];
	[self openCurrentAppAfterHomeReady:bid fromRight:fromRight attempt:0];
}

- (void)freeformCornerDidDetectHomeBarSwipe
{
	/* r102: 0 ms kernel bottom-center swipe-up interrupt — zero wait for FBSDisplayLayoutMonitor! */
	[self handleSystemHomeBarInterrupt];
}

- (BOOL)tryOpenBannerRequestInFreeform:(id)request action:(id)action
{
	if (!request || ![_prefs[@"enabled"] boolValue] || ![_prefs[@"bannerOpensFreeform"] boolValue]) {
		return NO;
	}
	if ([self isSystemLockedOrBlank]) {
		return NO;
	}
	/* Only intercept default banner tap (ignore inline reply / custom buttons). */
	NSString *actId = [action respondsToSelector:sel_registerName("identifier")]
	    ? ((id (*)(id, SEL))objc_msgSend)(action, sel_registerName("identifier")) : nil;
	if ([actId isKindOfClass:[NSString class]] && actId.length > 0 &&
	    ![actId isEqualToString:@"com.apple.UNNotificationDefaultActionIdentifier"] &&
	    ![actId isEqualToString:@"UNNotificationDefaultActionIdentifier"]) {
		return NO;
	}
	NSString *bid = nil;
	for (NSString *selName in @[ @"topLevelSectionIdentifier", @"sectionIdentifier" ]) {
		SEL s = sel_registerName(selName.UTF8String);
		if ([request respondsToSelector:s]) {
			id v = ((id (*)(id, SEL))objc_msgSend)(request, s);
			if ([v isKindOfClass:[NSString class]] && ((NSString *)v).length > 0) {
				bid = v;
				break;
			}
		}
	}
	if (bid.length == 0 && [action respondsToSelector:sel_registerName("launchBundleID")]) {
		id v = ((id (*)(id, SEL))objc_msgSend)(action, sel_registerName("launchBundleID"));
		if ([v isKindOfClass:[NSString class]] && ((NSString *)v).length > 0) bid = v;
	}
	if (bid.length == 0 || [bid isEqualToString:@"com.apple.springboard"]) {
		return NO;
	}
	NSArray *excl = _prefs[@"bannerExcludeApps"];
	if ([excl isKindOfClass:[NSArray class]] && [excl containsObject:bid]) {
		return NO;
	}
	hk_freeform_log(@"banner tap -> open floating window: %@ (action=%@)", bid, actId ?: @"default");
	dispatch_async(dispatch_get_main_queue(), ^{
		[self->_winMgr openBundleID:bid fromTopBanner:YES];
	});
	return YES;
}

static IMP orig_banner_exec;
static void
my_banner_exec(id self, SEL cmd, id action, id request, id params, id completion)
{
	if ([[HKFreeformCoordinator shared] tryOpenBannerRequestInFreeform:request action:action]) {
		SEL disSel = sel_registerName("_dismissPresentedBannerAnimated:reason:forceIfSticky:");
		if ([self respondsToSelector:disSel]) {
			((void (*)(id, SEL, BOOL, id, BOOL))objc_msgSend)(self, disSel, YES, @"hk-freeform", YES);
		}
		if (completion) {
			((void (^)(BOOL))completion)(YES);
		}
		return;
	}
	if (orig_banner_exec) {
		((void (*)(id, SEL, id, id, id, id))orig_banner_exec)(self, cmd, action, request, params, completion);
	}
}

static IMP orig_banner_exec5;
static void
my_banner_exec5(id self, SEL cmd, id action, id request, id runner, id params, id completion)
{
	if ([[HKFreeformCoordinator shared] tryOpenBannerRequestInFreeform:request action:action]) {
		SEL disSel = sel_registerName("_dismissPresentedBannerAnimated:reason:forceIfSticky:");
		if ([self respondsToSelector:disSel]) {
			((void (*)(id, SEL, BOOL, id, BOOL))objc_msgSend)(self, disSel, YES, @"hk-freeform", YES);
		}
		if (completion) {
			((void (^)(BOOL))completion)(YES);
		}
		return;
	}
	if (orig_banner_exec5) {
		((void (*)(id, SEL, id, id, id, id, id))orig_banner_exec5)(self, cmd, action, request, runner, params, completion);
	}
}

/* r105: iOS 27 SBNotificationBannerDestination replaced executeAction:forNotificationRequest:...
 * with notificationRequestPresenter:executeAction:withParameters:completion: (verified R104 L5165). */
static IMP orig_banner_req_exec;
static id
ff_extract_request_from_obj(id obj)
{
	if (!obj) return nil;
	for (NSString *selName in @[ @"notificationRequest", @"request", @"presentedNotificationRequest" ]) {
		SEL s = sel_registerName(selName.UTF8String);
		if ([obj respondsToSelector:s]) {
			id v = ((id (*)(id, SEL))objc_msgSend)(obj, s);
			if (v) return v;
		}
	}
	@try {
		id v = [obj valueForKey:@"_notificationRequest"];
		if (v) return v;
	} @catch (NSException *ex) { (void)ex; }
	@try {
		id v = [obj valueForKey:@"notificationRequest"];
		if (v) return v;
	} @catch (NSException *ex) { (void)ex; }
	return nil;
}

static void
my_banner_req_exec(id self, SEL cmd, id presenter, id action, id params, id completion)
{
	id request = ff_extract_request_from_obj(presenter);
	if (!request) request = ff_extract_request_from_obj(action);
	static int sLogged;
	if (sLogged < 6) {
		sLogged++;
		hk_freeform_log(@"banner req_exec hit: presenter=%s action=%s req=%s",
		    presenter ? object_getClassName(presenter) : "nil",
		    action ? object_getClassName(action) : "nil",
		    request ? object_getClassName(request) : "nil");
	}
	if (request && [[HKFreeformCoordinator shared] tryOpenBannerRequestInFreeform:request action:action]) {
		SEL disSel = sel_registerName("_dismissPresentedBannerAnimated:reason:forceIfSticky:");
		if ([self respondsToSelector:disSel]) {
			((void (*)(id, SEL, BOOL, id, BOOL))objc_msgSend)(self, disSel, YES, @"hk-freeform", YES);
		}
		if (completion) {
			((void (^)(BOOL))completion)(YES);
		}
		return;
	}
	if (orig_banner_req_exec) {
		((void (*)(id, SEL, id, id, id, id))orig_banner_req_exec)(self, cmd, presenter, action, params, completion);
	}
}

static void
log_banner_selectors(const char *clsName)
{
	Class cls = objc_getClass(clsName);
	if (!cls) {
		hk_freeform_log(@"banner probe: class %s not found", clsName);
		return;
	}
	unsigned int cnt = 0, shown = 0;
	Method *ms = class_copyMethodList(cls, &cnt);
	if (!ms) return;
	NSMutableArray<NSString *> *hits = [NSMutableArray array];
	for (unsigned int i = 0; i < cnt && shown < 20; i++) {
		const char *sn = sel_getName(method_getName(ms[i]));
		if (sn && (strstr(sn, "executeAction") || strstr(sn, "forNotificationRequest") ||
		    strstr(sn, "defaultAction") || strstr(sn, "DefaultAction") || strstr(sn, "handleAction"))) {
			[hits addObject:@(sn)];
			shown++;
		}
	}
	free(ms);
	hk_freeform_log(@"banner probe %s: %@", clsName, hits.count ? [hits componentsJoinedByString:@", "] : @"(none)");
}

static void
install_banner_hook_on(Class cls)
{
	if (!cls || orig_banner_exec || orig_banner_exec5 || orig_banner_req_exec) return;
	SEL sr = sel_registerName("notificationRequestPresenter:executeAction:withParameters:completion:");
	Method mr = class_getInstanceMethod(cls, sr);
	if (mr) {
		const char *enc = method_getTypeEncoding(mr);
		if (enc && enc[0] == 'v') {
			orig_banner_req_exec = method_getImplementation(mr);
			method_setImplementation(mr, (IMP)my_banner_req_exec);
			hk_freeform_log(@"banner hook installed on %s#req (%s)", class_getName(cls), enc);
			return;
		}
		hk_freeform_log(@"banner hook#req skipped on %s: unexpected encoding %s", class_getName(cls), enc ?: "null");
	}
	SEL s4 = sel_registerName("executeAction:forNotificationRequest:withParameters:completion:");
	Method m4 = class_getInstanceMethod(cls, s4);
	if (m4) {
		const char *enc = method_getTypeEncoding(m4);
		if (enc && enc[0] == 'v') {
			orig_banner_exec = method_getImplementation(m4);
			method_setImplementation(m4, (IMP)my_banner_exec);
			hk_freeform_log(@"banner hook installed on %s#4 (%s)", class_getName(cls), enc);
			return;
		}
		hk_freeform_log(@"banner hook#4 skipped on %s: unexpected encoding %s", class_getName(cls), enc ?: "null");
	}
	SEL s5 = sel_registerName("executeAction:forNotificationRequest:actionRunner:withParameters:completion:");
	Method m5 = class_getInstanceMethod(cls, s5);
	if (m5) {
		const char *enc = method_getTypeEncoding(m5);
		if (enc && enc[0] == 'v') {
			orig_banner_exec5 = method_getImplementation(m5);
			method_setImplementation(m5, (IMP)my_banner_exec5);
			hk_freeform_log(@"banner hook installed on %s#5 (%s)", class_getName(cls), enc);
			return;
		}
		hk_freeform_log(@"banner hook#5 skipped on %s: unexpected encoding %s", class_getName(cls), enc ?: "null");
	}
}

- (void)installBannerFreeformHook
{
	const char *candidates[] = {
		"SBNotificationBannerDestination",
		"NCNotificationShortLookViewController",
		"SBBannerManager",
		"SBNotificationPresenter"
	};
	for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
		Class c = objc_getClass(candidates[i]);
		if (c) install_banner_hook_on(c);
	}
	if (!orig_banner_exec && !orig_banner_exec5 && !orig_banner_req_exec) {
		hk_freeform_log(@"banner hook NOT installed (iOS 27 selector changed) - probing candidates");
		for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
			log_banner_selectors(candidates[i]);
		}
	}
}

/* ---------- Live Control Center Yield Hook (paired, chain-safe) ---------- */

static BOOL g_cc_hook_pres = NO;
static BOOL g_cc_hook_dism = NO;
static void (*orig_cc_will_present)(id, SEL, id, id) = NULL;
static void (*orig_cc_did_dismiss)(id, SEL, id, id) = NULL;

static void
ffm_cc_will_present(id self, SEL _cmd, id cc, id scene)
{
	if (orig_cc_will_present) {
		orig_cc_will_present(self, _cmd, cc, scene);
	}
	if (!g_cc_hook_pres || !g_cc_hook_dism) return;
	dispatch_async(dispatch_get_main_queue(), ^{
		[[HKFreeformCoordinator shared] noteControlCenterPresented:YES];
	});
}

static void
ffm_cc_did_dismiss(id self, SEL _cmd, id cc, id scene)
{
	if (orig_cc_did_dismiss) {
		orig_cc_did_dismiss(self, _cmd, cc, scene);
	}
	if (!g_cc_hook_pres || !g_cc_hook_dism) return;
	dispatch_async(dispatch_get_main_queue(), ^{
		[[HKFreeformCoordinator shared] noteControlCenterPresented:NO];
	});
}

- (void)installControlCenterHook
{
	Class volCls = objc_getClass("SBVolumeControl");
	if (!volCls) {
		hk_freeform_log(@"CC hook skipped: SBVolumeControl not found");
		return;
	}
	Method mPres = class_getInstanceMethod(volCls, sel_registerName("controlCenter:willPresentOnWindowScene:"));
	Method mDism = class_getInstanceMethod(volCls, sel_registerName("controlCenter:didDismissOnWindowScene:"));
	if (!mPres || !mDism) {
		hk_freeform_log(@"CC hook skipped: selectors missing (pres=%d dism=%d)", mPres ? 1 : 0, mDism ? 1 : 0);
		return;
	}
	orig_cc_will_present = (void (*)(id, SEL, id, id))method_setImplementation(mPres, (IMP)ffm_cc_will_present);
	orig_cc_did_dismiss = (void (*)(id, SEL, id, id))method_setImplementation(mDism, (IMP)ffm_cc_did_dismiss);
	g_cc_hook_pres = YES;
	g_cc_hook_dism = YES;
	hk_freeform_log(@"CC hook installed on SBVolumeControl (paired willPresent/didDismiss)");
}

- (void)logWindowLevelsOnceForCC
{
	if (_loggedCCWindowLevel) return;
	_loggedCCWindowLevel = YES;
	@try {
		for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
			if (![sc isKindOfClass:[UIWindowScene class]]) continue;
			UIWindowScene *ws = (UIWindowScene *)sc;
			for (UIWindow *w in ws.windows) {
				NSString *cn = NSStringFromClass(w.class);
				if ([cn containsString:@"ControlCenter"] || [cn containsString:@"CoverSheet"] ||
				    [cn containsString:@"Banner"] || [cn containsString:@"StatusBar"] ||
				    [cn containsString:@"SystemAperture"] || [cn containsString:@"HK"]) {
					hk_freeform_log(@"winlevel: %@ lvl=%.1f z=%.1f hidden=%d alpha=%.2f",
					    cn, (double)w.windowLevel, (double)w.layer.zPosition,
					    w.hidden ? 1 : 0, (double)w.alpha);
				}
			}
		}
	} @catch (NSException *ex) {
		(void)ex;
	}
}

- (void)syncCCReconcileTimerNeeded:(BOOL)needed
{
	if (needed && !_ccReconcileTimer) {
		__weak HKFreeformCoordinator *me = self;
		_ccReconcileTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
			(void)t;
			[me syncControlCenterState];
		}];
		[NSRunLoop.mainRunLoop addTimer:_ccReconcileTimer forMode:NSRunLoopCommonModes];
	} else if (!needed && _ccReconcileTimer) {
		[_ccReconcileTimer invalidate];
		_ccReconcileTimer = nil;
	}
}

- (void)noteControlCenterPresented:(BOOL)presented
{
	_ccPresentedEvent = presented;
	_ccEventAt = CFAbsoluteTimeGetCurrent();
	BOOL effective = presented || [self isControlCenterVisible];
	_ccHiddenApplied = effective;
	hk_freeform_log(@"CC event presented=%d -> hide=%d", presented ? 1 : 0, effective ? 1 : 0);
	if (presented && !_loggedCCWindowLevel) {
		__weak HKFreeformCoordinator *me = self;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			[me logWindowLevelsOnceForCC];
		});
	}
	[_cornerMgr updateKernelContextBlocked:([self isSystemLockedOrBlank] || effective || ([_prefs[@"avoidLandscape"] boolValue] && [self isLandscapeNow]))];
	[_winMgr setControlCenterHidden:effective];
	[self syncCCReconcileTimerNeeded:effective];
}

- (void)syncControlCenterState
{
	BOOL ccVis = [self isControlCenterVisible];
	/* Give willPresent animation 0.5s before treating isVisible==NO as cancelled/dismissed. */
	if (_ccPresentedEvent && !ccVis && (CFAbsoluteTimeGetCurrent() - _ccEventAt >= 0.5)) {
		hk_freeform_log(@"CC reconcile: clearing stale _ccPresentedEvent (cancelled pull-down?)");
		_ccPresentedEvent = NO;
	}
	BOOL effective = _ccPresentedEvent || ccVis;
	if (effective != _ccHiddenApplied) {
		_ccHiddenApplied = effective;
		hk_freeform_log(@"CC sync -> hide=%d (vis=%d ev=%d)", effective ? 1 : 0, ccVis ? 1 : 0, _ccPresentedEvent ? 1 : 0);
		[_cornerMgr updateKernelContextBlocked:([self isSystemLockedOrBlank] || effective || ([_prefs[@"avoidLandscape"] boolValue] && [self isLandscapeNow]))];
		[_winMgr setControlCenterHidden:effective];
	}
	[self syncCCReconcileTimerNeeded:effective];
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
