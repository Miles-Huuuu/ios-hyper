/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_scene.m -- Clean-room FrontBoard FBScene / UIScenePresenter host engine for iOS 27.
 *
 * Key design features:
 *   - Headless app launch via RBSLaunchRequest (avoids hijacking the user's fullscreen app
 *     when launching a floating app from the bottom-right Fan Dock).
 *   - Compact floating-window safe area insets (removes 59pt Dynamic Island top gap inside
 *     the floating window) and explicit setOccluded:NO (avoids iOS 26/27 live-content black
 *     screen occlusion).
 *   - FBSceneObserver keep-foreground guard with loop breaker: if SpringBoard tries to
 *     background or resize our hosted scene while floating, re-asserts foreground + logical
 *     frame cleanly without spinning CPU.
 *   - Zero PrivateFrameworks static linkage (NSClassFromString + objc_msgSend only).
 */
#import "freeform_scene.h"
#import "freeform_shared.h"
#import "freeform_probe.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
#include <fcntl.h>
#include <os/lock.h>
#include <math.h>
#include <stdarg.h>
#include <sys/stat.h>
#include <unistd.h>

void
hk_freeform_log(NSString *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
	va_end(ap);

	NSDateFormatter *df = [NSDateFormatter new];
	df.dateFormat = @"HH:mm:ss.SSS";
	NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
	NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];

	mkdir("/var/mobile/tmp", 0755);
	struct stat st;
	int flags = O_WRONLY | O_CREAT | O_NOCTTY |
	    ((stat(HK_FREEFORM_RUNTIME_LOG.UTF8String, &st) == 0 && st.st_size > 65536) ? O_TRUNC : O_APPEND);
	int fd = open(HK_FREEFORM_RUNTIME_LOG.UTF8String, flags, 0644);
	if (fd >= 0) {
		if (data.length > 0) {
			(void)write(fd, data.bytes, data.length);
		}
		close(fd);
	}

	/* r90: mirror to /dev/console so full boot logs (kern.hakios.boot_log) show freeform activity.
	 * Throttled to 6 lines per 1 s burst so a gesture-scroll cannot flood the kernel log. */
	static os_unfair_lock console_lock = OS_UNFAIR_LOCK_INIT;
	static CFTimeInterval last_console = 0.0;
	static int console_burst = 0;
	CFTimeInterval now = CACurrentMediaTime();
	BOOL allow_console = NO;
	os_unfair_lock_lock(&console_lock);
	if (now - last_console > 1.0) {
		last_console = now;
		console_burst = 0;
	}
	if (console_burst < 18) {
		console_burst++;
		allow_console = YES;
	}
	os_unfair_lock_unlock(&console_lock);
	if (allow_console) {
		NSString *cline = [NSString stringWithFormat:@"hakios-freeform: %@\n", msg];
		NSData *cdata = [cline dataUsingEncoding:NSUTF8StringEncoding];
		int cfd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
		if (cfd >= 0) {
			if (cdata.length > 0) {
				(void)write(cfd, cdata.bytes, cdata.length);
			}
			close(cfd);
		}
	}
}

static id
ff_msg0(id target, const char *selName)
{
	if (!target) return nil;
	SEL s = sel_registerName(selName);
	return [target respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(target, s) : nil;
}

static id
ff_msg1(id target, const char *selName, id a1)
{
	if (!target) return nil;
	SEL s = sel_registerName(selName);
	return [target respondsToSelector:s] ? ((id (*)(id, SEL, id))objc_msgSend)(target, s, a1) : nil;
}

static void
ff_msg1_void(id target, const char *selName, id a1)
{
	if (!target) return;
	SEL s = sel_registerName(selName);
	if ([target respondsToSelector:s]) {
		((void (*)(id, SEL, id))objc_msgSend)(target, s, a1);
	}
}

static NSString *
ff_resolve_display_name(NSString *bid)
{
	Class ctrlCls = objc_getClass("SBApplicationController");
	id ctrl = ff_msg0(ctrlCls, "sharedInstance");
	id app = ff_msg1(ctrl, "applicationWithBundleIdentifier:", bid);
	NSString *name = ff_msg0(app, "displayName");
	if ([name isKindOfClass:[NSString class]] && name.length > 0) {
		return name;
	}
	return bid.pathExtension.length > 0 ? bid.pathExtension : bid;
}

@implementation HKFreeformSceneSession {
	id _scene;
	id _presenter;
	id _hostingController;
	UIViewController *_hostedVC;
	id _keepAliveAssertion;
	id _launchAssertion;
	id _kbDeferRule;
	id _sbFocusAssertion;
	CGRect _savedOriginalFrame;
	UIEdgeInsets _savedOriginalSafeArea;
	UIEdgeInsets _savedOriginalPeriphery;
	CGRect _savedOriginalAvoidance;
	BOOL _savedOriginalStatusBarDisabled;
	BOOL _hadOriginalFrame;
	BOOL _hadOriginalSafeArea;
	BOOL _hadOriginalPeriphery;
	BOOL _hadOriginalAvoidance;
	BOOL _hadOriginalStatusBarDisabled;
	BOOL _createdOwnScene;
	BOOL _observerAttached;
	BOOL _applyingSettings;
	BOOL _suspended;
	BOOL _deepBackgrounded;
	BOOL _invalidated;
	BOOL _reassertRetryScheduled;
	CGSize _targetLogicalSize;
	NSUInteger _reassertBurstCount;
	CFAbsoluteTime _reassertWindowStart;
	NSString *_presenterID;
}

- (instancetype)initWithBundleID:(NSString *)bundleID
{
	self = [super init];
	if (self) {
		_bundleID = [bundleID copy];
		_displayName = [ff_resolve_display_name(bundleID) copy];
		_presenterID = [NSString stringWithFormat:@"com.hakios.freeform.%@.%u",
		    bundleID, arc4random_uniform(99999)];
		_statusText = @"Initializing...";
	}
	return self;
}

- (void)dealloc
{
	[self invalidate];
}

/* ---------- Scene Lookup & Headless Launch ---------- */

/* r115: AMapiPhone's stale "sceneID:<bid>-default" survives after the first floating window
 * is dismissed. Re-binding it (owned=0) yields a zero-port / blank surface and a white,
 * untouchable card (224543.txt:L9709-9768, L9806). Only skip when we can PROVE the scene
 * has no renderable content; if the private keys are unavailable we let it through so the
 * normal "float current app" reuse path is untouched. */
static BOOL
ff_scene_is_zombie(id sc)
{
	if (!sc) return NO;
	@try {
		SEL validSel = sel_registerName("isValid");
		if ([sc respondsToSelector:validSel] && !((BOOL (*)(id, SEL))objc_msgSend)(sc, validSel)) {
			hk_freeform_log(@"ff_scene_is_zombie valid=0 zombie=1");
			return YES;
		}
		id cp = ff_msg0(sc, "clientProcess");
		SEL runSel = sel_registerName("isRunning");
		BOOL running = (cp != nil) &&
		    (![cp respondsToSelector:runSel] || ((BOOL (*)(id, SEL))objc_msgSend)(cp, runSel));
		id cs = [sc valueForKey:@"contentState"];
		id lm = [sc valueForKey:@"layerManager"];
		id layers = lm ? [lm valueForKey:@"layers"] : nil;
		NSInteger nLayers = -1;
		/* r116: iOS 27 FBSceneLayerManager.layers is an NSOrderedSet, not NSArray/NSSet.
		 * The old type check left nLayers=-1 on every call. */
		if (layers && [layers respondsToSelector:@selector(count)]) {
			nLayers = (NSInteger)[(id)layers count];
		}
		id st = ff_msg0(sc, "settings");
		SEL fgSel = sel_registerName("isForeground");
		BOOL fg = (st && [st respondsToSelector:fgSel])
		    ? ((BOOL (*)(id, SEL))objc_msgSend)(st, fgSel) : NO;
		NSInteger state = [cs isKindOfClass:[NSNumber class]] ? [cs integerValue] : -1;
		/* r116: a backgrounded -default scene of a RUNNING process naturally has
		 * contentState==0. Skipping it created a conflicting 2nd -freeform scene and
		 * caused the black screen on the 2nd fullscreen handoff. Only mark zombie
		 * when the process is dead, or a foreground scene is stuck with 0 layers. */
		BOOL zombie = (!running) || (fg && state == 0 && nLayers == 0);
		hk_freeform_log(@"ff_scene_is_zombie running=%d fg=%d cs=%ld layers=%ld zombie=%d",
		    running ? 1 : 0, fg ? 1 : 0, (long)state, (long)nLayers, zombie ? 1 : 0);
		return zombie;
	} @catch (NSException *ex) {
		(void)ex;
	}
	return NO;
}

- (id)findExistingSceneForBundleID:(NSString *)bid
{
	Class mgrCls = objc_getClass("FBSceneManager");
	id mgr = ff_msg0(mgrCls, "sharedInstance");
	/* r94: iOS 27 FBSceneManager may drop -scenes; try direct sceneWithIdentifier: first. */
	NSArray<NSString *> *directIds = @[
		[NSString stringWithFormat:@"sceneID:%@-default", bid],
		[NSString stringWithFormat:@"sceneID:%@-freeform", bid],
		bid,
	];
	for (NSString *cand in directIds) {
		id sc = ff_msg1(mgr, "sceneWithIdentifier:", cand);
		if (sc) {
			if ([cand hasSuffix:@"-default"] && ff_scene_is_zombie(sc)) {
				hk_freeform_log(@"findExistingScene skipped zombie -default id=%@", cand);
				continue;
			}
			hk_freeform_log(@"findExistingScene hit direct id=%@", cand);
			return sc;
		}
	}
	NSSet *scenes = ff_msg0(mgr, "scenes");
	if (![scenes isKindOfClass:[NSSet class]]) {
		scenes = ff_msg0(mgr, "allScenes");
	}
	if (![scenes isKindOfClass:[NSSet class]]) {
		SEL passSel = sel_registerName("scenesPassingTest:");
		if (mgr && [mgr respondsToSelector:passSel]) {
			BOOL (^pred)(id) = ^BOOL(id sc) {
				NSString *ident = ff_msg0(sc, "identifier");
				id cp = ff_msg0(sc, "clientProcess");
				NSString *pbid = ff_msg0(cp, "bundleIdentifier");
				return ([pbid isKindOfClass:[NSString class]] && [pbid isEqualToString:bid]) ||
				    ([ident isKindOfClass:[NSString class]] && [ident containsString:bid]);
			};
			scenes = ((id (*)(id, SEL, id))objc_msgSend)(mgr, passSel, pred);
		}
	}
	if (![scenes isKindOfClass:[NSSet class]]) {
		return nil;
	}
	id fallback = nil;
	for (id sc in scenes) {
		NSString *ident = ff_msg0(sc, "identifier");
		id clientProc = ff_msg0(sc, "clientProcess");
		NSString *procBid = ff_msg0(clientProc, "bundleIdentifier");
		BOOL bidMatch = ([procBid isKindOfClass:[NSString class]] && [procBid isEqualToString:bid])
		    || ([ident isKindOfClass:[NSString class]] && [ident containsString:bid]);
		if (!bidMatch) {
			continue;
		}
		/* r115 cross-review: the direct-id loop above skips zombie -default scenes; without
		 * the same check here the fallback enumeration would hand back that very same
		 * zombie (and the "fallback" slot keeps it alive too). */
		if ([ident isKindOfClass:[NSString class]] && [ident containsString:@"-default"] && ff_scene_is_zombie(sc)) {
			hk_freeform_log(@"findExistingScene(all) skipped zombie -default id=%@", ident);
			continue;
		}
		if ([ident isKindOfClass:[NSString class]] &&
		    ([ident containsString:@"sceneID:"] || [ident hasSuffix:bid] || [ident containsString:@"-default"])) {
			return sc;
		}
		if (fallback == nil) {
			fallback = sc;
		}
	}
	return fallback;
}

- (BOOL)isProcessRunningForBundleID:(NSString *)bid
{
	Class pmCls = objc_getClass("FBProcessManager");
	id pm = ff_msg0(pmCls, "sharedInstance");
	NSArray *procs = ff_msg1(pm, "applicationProcessesForBundleIdentifier:", bid)
	    ?: ff_msg1(pm, "processesForBundleIdentifier:", bid);
	return ([procs isKindOfClass:[NSArray class]] && procs.count > 0);
}

/* Launches target app process headlessly without disturbing the current fullscreen app */
- (BOOL)launchHeadlessProcessForBundleID:(NSString *)bid
{
	if ([self isProcessRunningForBundleID:bid]) {
		return YES;
	}
	@try {
		Class rbsIdCls = objc_getClass("RBSProcessIdentity");
		Class ctxCls   = objc_getClass("RBSLaunchContext");
		Class reqCls   = objc_getClass("RBSLaunchRequest");
		if (rbsIdCls && ctxCls && reqCls) {
			id ident = ff_msg1(rbsIdCls, "identityForEmbeddedApplicationIdentifier:", bid);
			id ctx = ident ? ff_msg1(ctxCls, "contextWithIdentity:", ident) : nil;
			if (ctx) {
				ff_msg1_void(ctx, "setExplanation:", @"HyperIOS-FreeformHeadlessLaunch");
				id req = [reqCls alloc];
				SEL initSel = sel_registerName("initWithContext:");
				if ([req respondsToSelector:initSel]) {
					req = ((id (*)(id, SEL, id))objc_msgSend)(req, initSel, ctx);
					SEL execSel = sel_registerName("execute:assertion:error:");
					if (req && [req respondsToSelector:execSel]) {
						id outProc = nil;
						id outAssertion = nil;
						NSError *err = nil;
						BOOL ok = ((BOOL (*)(id, SEL, id *, id *, NSError **))objc_msgSend)(
						    req, execSel, &outProc, &outAssertion, &err);
						if (ok) {
							_launchAssertion = outAssertion;
							hk_freeform_log(@"Headless RBSLaunchRequest succeeded for %@", bid);
							return YES;
						}
						hk_freeform_log(@"Headless RBSLaunchRequest failed for %@: %@",
						    bid, err.localizedDescription ?: @"unknown");
					}
				}
			}
		}

		/* Fallback: FBProcessManager createApplicationProcessForBundleID: */
		Class pmCls = objc_getClass("FBProcessManager");
		id pm = ff_msg0(pmCls, "sharedInstance");
		SEL createProcSel = sel_registerName("createApplicationProcessForBundleID:");
		if (pm && [pm respondsToSelector:createProcSel]) {
			id proc = ((id (*)(id, SEL, id))objc_msgSend)(pm, createProcSel, bid);
			if (proc) {
				hk_freeform_log(@"FBProcessManager created process for %@", bid);
				return YES;
			}
		}
	} @catch (NSException *ex) {
		hk_freeform_log(@"launchHeadlessProcess exception for %@: %@", bid, ex.reason);
	}
	return NO;
}

- (void)openAppViaWorkspace:(NSString *)bid
{
	Class wsCls = objc_getClass("LSApplicationWorkspace");
	id ws = ff_msg0(wsCls, "defaultWorkspace");
	SEL openSel = sel_registerName("openApplicationWithBundleID:");
	if (ws && [ws respondsToSelector:openSel]) {
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			((BOOL (*)(id, SEL, id))objc_msgSend)(ws, openSel, bid);
		});
	}
}

- (id)tryCreateSceneForBundleID:(NSString *)bid logicalSize:(CGSize)logicalSize
{
	@try {
		Class mgrCls = objc_getClass("FBSceneManager");
		Class defCls = objc_getClass("FBSMutableSceneDefinition");
		Class idCls  = objc_getClass("FBSSceneIdentity");
		Class cliCls = objc_getClass("FBSSceneClientIdentity");
		Class specCls = objc_getClass("UIApplicationSceneSpecification");
		Class paramCls = objc_getClass("FBSSceneParameters");
		Class rbsIdCls = objc_getClass("RBSProcessIdentity");

		id mgr = ff_msg0(mgrCls, "sharedInstance");
		SEL createSel = sel_registerName("createSceneWithDefinition:initialParameters:");
		/* r91 review P1-1: do not bail out when createSceneWithDefinition is not exported — the 4-arg
		 * createSceneWithIdentifier:... path below may still work on iOS 27. */
		if (!mgr || !defCls || !idCls || !cliCls || !specCls || !paramCls) {
			hk_freeform_log(@"tryCreateScene: missing classes for %@ (mgr=%d def=%d id=%d cli=%d spec=%d param=%d)",
			    bid, mgr ? 1 : 0, defCls ? 1 : 0, idCls ? 1 : 0, cliCls ? 1 : 0, specCls ? 1 : 0, paramCls ? 1 : 0);
			return nil;
		}

		NSString *sceneIdStr = [NSString stringWithFormat:@"sceneID:%@-freeform", bid];
		/* r91: prefer identityForIdentifier:workspaceIdentifier: with the workspace id seen on an existing
		 * app scene (the SpringBoard workspace that hosts app scenes); fall back to the single-arg identity. */
		NSString *wsId = nil;
		@try {
			NSSet *allScenes = ff_msg0(mgr, "scenes");
			if ([allScenes isKindOfClass:[NSSet class]]) {
				for (id sc in allScenes) {
					id idn = ff_msg0(sc, "identity");
					NSString *wid = ff_msg0(idn, "workspaceIdentifier");
					NSString *sid = ff_msg0(idn, "identifier");
					if ([wid isKindOfClass:[NSString class]] && wid.length > 0 &&
					    [sid isKindOfClass:[NSString class]] && [sid containsString:@"sceneID:"]) {
						wsId = wid;
						break;
					}
				}
			}
		} @catch (NSException *ex) {
			(void)ex;
		}
		id identity = nil;
		if (wsId != nil && [idCls respondsToSelector:sel_registerName("identityForIdentifier:workspaceIdentifier:")]) {
			identity = ((id (*)(id, SEL, id, id))objc_msgSend)(
			    idCls, sel_registerName("identityForIdentifier:workspaceIdentifier:"), sceneIdStr, wsId);
			if (identity) {
				hk_freeform_log(@"scene identity %@ with workspace %@", sceneIdStr, wsId);
			}
		}
		if (!identity) {
			identity = ff_msg1(idCls, "identityForIdentifier:", sceneIdStr);
		}
		id clientId = nil;
		if (rbsIdCls && [rbsIdCls respondsToSelector:sel_registerName("identityForEmbeddedApplicationIdentifier:")]) {
			id rbsId = ff_msg1(rbsIdCls, "identityForEmbeddedApplicationIdentifier:", bid);
			if (rbsId && [cliCls respondsToSelector:sel_registerName("identityForProcessIdentity:")]) {
				clientId = ff_msg1(cliCls, "identityForProcessIdentity:", rbsId);
			}
		}
		if (!clientId && [cliCls respondsToSelector:sel_registerName("identityForBundleID:")]) {
			clientId = ff_msg1(cliCls, "identityForBundleID:", bid);
		}
		id spec = ff_msg0(specCls, "specification");
		if (!identity || !clientId || !spec) {
			hk_freeform_log(@"scene def inputs missing for %@: identity=%d client=%d spec=%d", bid,
			    identity ? 1 : 0, clientId ? 1 : 0, spec ? 1 : 0);
			return nil;
		}

		id def = ff_msg0(defCls, "definition");
		if (!def) def = [defCls new];
		ff_msg1_void(def, "setIdentity:", identity);
		ff_msg1_void(def, "setClientIdentity:", clientId);
		ff_msg1_void(def, "setSpecification:", spec);

		id params = ff_msg1(paramCls, "parametersForSpecification:", spec);
		if (!params) {
			return nil;
		}
		SEL updSel = sel_registerName("updateSettingsWithBlock:");
		if ([params respondsToSelector:updSel]) {
			void (^blk)(id) = ^(id s) {
				[self configureMutableSettings:s logicalSize:logicalSize restoreMode:NO];
			};
			((void (*)(id, SEL, id))objc_msgSend)(params, updSel, blk);
		}

		id scene = nil;
		if ([mgr respondsToSelector:createSel]) {
			scene = ((id (*)(id, SEL, id, id))objc_msgSend)(mgr, createSel, def, params);
			hk_freeform_log(@"createSceneWithDefinition(%@) -> %@", sceneIdStr, scene ? @"OK" : @"nil");
		} else {
			hk_freeform_log(@"createSceneWithDefinition:initialParameters: not exported");
		}
		if (scene) {
			return scene;
		}

		/* r91: iOS 27 path — createSceneWithIdentifier:parameters:clientProvider:transitionContext: with the
		 * headless app's FBApplicationProcess as the provider (createSceneWithDefinition ignores the binding). */
		SEL csel = sel_registerName("createSceneWithIdentifier:parameters:clientProvider:transitionContext:");
		if ([mgr respondsToSelector:csel]) {
			id proc = nil;
			Class pmCls = objc_getClass("FBProcessManager");
			id pm = ff_msg0(pmCls, "sharedInstance");
			id procs = ff_msg1(pm, "applicationProcessesForBundleIdentifier:", bid);
			if ([procs isKindOfClass:[NSArray class]] && [(NSArray *)procs count] > 0) {
				proc = [(NSArray *)procs firstObject];
			}
			/* r91 review P1-2: never call the 4-arg create with a nil clientProvider */
			if (!proc) {
				hk_freeform_log(@"createSceneWithIdentifier(%@): no FBApplicationProcess yet -> skip", sceneIdStr);
			} else {
				id scene2 = ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(mgr, csel, sceneIdStr, params, proc, nil);
				hk_freeform_log(@"createSceneWithIdentifier(%@) proc=%s -> %@", sceneIdStr,
				    object_getClassName(proc), scene2 ? @"OK" : @"nil");
				if (scene2) {
					return scene2;
				}
			}
		} else {
			hk_freeform_log(@"createSceneWithIdentifier:parameters:clientProvider:transitionContext: not exported");
		}
		return nil;
	} @catch (NSException *ex) {
		hk_freeform_log(@"tryCreateScene exception for %@: %@", bid, ex.reason);
		return nil;
	}
}

/* r91: native SpringBoard route for iOS 27 (from the 2027-01-01 analysis): SBApplicationController -> SBApplication ->
 * SBApplicationSceneHandleRequest -> SBSceneManagerCoordinator's main display scene manager ->
 * fetchOrCreateApplicationSceneHandleForRequest: -> SBDeviceApplicationSceneHandle -> scene. Every step is probed
 * and logged; any failure returns nil and the caller falls back to the old paths. */
- (id)tryCreateSceneViaSpringBoardForBundleID:(NSString *)bid logicalSize:(CGSize)logicalSize
{
	(void)logicalSize;
	@try {
		Class ctrlCls = objc_getClass("SBApplicationController");
		id ctrl = ff_msg0(ctrlCls, "sharedInstance");
		id app = ff_msg1(ctrl, "applicationWithBundleIdentifier:", bid);
		if (!app) {
			hk_freeform_log(@"sb-scene: no SBApplication for %@", bid);
			return nil;
		}
		Class reqCls = objc_getClass("SBApplicationSceneHandleRequest");
		Class dispCls = objc_getClass("FBDisplayManager");
		id display = ff_msg0(dispCls, "mainIdentity");
		/* r91 review P1-3: never pass a nil sceneIdentity into SpringBoard's request factory (asserts inside). */
		Class ffIdCls = objc_getClass("FBSSceneIdentity");
		NSString *sceneIdStr = [NSString stringWithFormat:@"sceneID:%@-default", bid];
		id sceneIdentity = ff_msg1(ffIdCls, "identityForIdentifier:", sceneIdStr);
		SEL reqSel = sel_registerName("defaultRequestForApplication:sceneIdentity:displayIdentity:");
		id req = nil;
		if (reqCls && sceneIdentity && [reqCls respondsToSelector:reqSel]) {
			req = ((id (*)(id, SEL, id, id, id))objc_msgSend)(reqCls, reqSel, app, sceneIdentity, display);
		}
		hk_freeform_log(@"sb-scene: app=%s reqClass=%d sceneId=%d req=%d display=%d", object_getClassName(app),
		    reqCls ? 1 : 0, sceneIdentity ? 1 : 0, req ? 1 : 0, display ? 1 : 0);
		if (!req) {
			return nil;
		}
		Class coordCls = objc_getClass("SBSceneManagerCoordinator");
		id coord = ff_msg0(coordCls, "sharedInstanceIfExists") ?: ff_msg0(coordCls, "sharedInstance");
		id sceneMgr = ff_msg0(coord, "mainDisplaySceneManager");
		if (!sceneMgr && coord && display) {
			sceneMgr = ff_msg1(coord, "sceneManagerForDisplayIdentity:", display);
		}
		if (!sceneMgr) {
			Class mdCls = objc_getClass("SBMainDisplaySceneManager");
			sceneMgr = ff_msg0(mdCls, "sharedInstanceIfExists") ?: ff_msg0(mdCls, "sharedInstance");
		}
		if (!sceneMgr) {
			Class wsCls = objc_getClass("SBMainWorkspace");
			id ws = ff_msg0(wsCls, "sharedInstanceIfExists") ?: ff_msg0(wsCls, "sharedInstance");
			sceneMgr = ff_msg0(ws, "mainDisplaySceneManager") ?: ff_msg0(ws, "sceneManager");
		}
		if (!sceneMgr) {
			sceneMgr = ff_msg0(coordCls, "mainDisplaySceneManager");
		}
		SEL fetchSel = sel_registerName("fetchOrCreateApplicationSceneHandleForRequest:");
		if (!sceneMgr || ![sceneMgr respondsToSelector:fetchSel]) {
			hk_freeform_log(@"sb-scene: manager=%s fetch=%d", sceneMgr ? object_getClassName(sceneMgr) : "nil",
			    sceneMgr && [sceneMgr respondsToSelector:fetchSel] ? 1 : 0);
			return nil;
		}
		id handle = ((id (*)(id, SEL, id))objc_msgSend)(sceneMgr, fetchSel, req);
		hk_freeform_log(@"sb-scene: handle=%s", handle ? object_getClassName(handle) : "nil");
		if (!handle) {
			return nil;
		}
		id scene = ff_msg0(handle, "scene");
		if (!scene) {
			scene = ff_msg0(handle, "sceneIfExists");
		}
		hk_freeform_log(@"sb-scene: scene=%s id=%@", scene ? object_getClassName(scene) : "nil",
		    scene ? ff_msg0(scene, "identifier") : @"nil");
		return scene;
	} @catch (NSException *ex) {
		hk_freeform_log(@"sb-scene exception for %@: %@", bid, ex.reason);
		return nil;
	}
}

/* ---------- Settings Mutation & Safe Area Adaptation ---------- */

- (void)configureMutableSettings:(id)s logicalSize:(CGSize)logicalSize restoreMode:(BOOL)restore
{
	if (!s) return;
	Class dispMgr = objc_getClass("FBDisplayManager");
	id dispCfg = ff_msg0(dispMgr, "mainConfiguration");
	if (dispCfg && [s respondsToSelector:sel_registerName("setDisplayConfiguration:")]) {
		ff_msg1_void(s, "setDisplayConfiguration:", dispCfg);
	}
	SEL frameSel = sel_registerName("setFrame:");
	if ([s respondsToSelector:frameSel]) {
		((void (*)(id, SEL, CGRect))objc_msgSend)(s, frameSel, CGRectMake(0, 0, logicalSize.width, logicalSize.height));
	}
	SEL fgSel = sel_registerName("setForeground:");
	if ([s respondsToSelector:fgSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(s, fgSel, YES);
	}
	SEL occSel = sel_registerName("setOccluded:");
	if ([s respondsToSelector:occSel]) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(s, occSel, NO);
	}
	SEL orientSel = sel_registerName("setInterfaceOrientation:");
	if ([s respondsToSelector:orientSel]) {
		((void (*)(id, SEL, NSInteger))objc_msgSend)(s, orientSel, 1); /* Portrait */
	}
	SEL devOrientSel = sel_registerName("setDeviceOrientation:");
	if ([s respondsToSelector:devOrientSel]) {
		((void (*)(id, SEL, NSInteger))objc_msgSend)(s, devOrientSel, 1);
	}
	SEL deactSel = sel_registerName("setDeactivationReasons:");
	if ([s respondsToSelector:deactSel]) {
		((void (*)(id, SEL, NSUInteger))objc_msgSend)(s, deactSel, 0);
	}
	SEL lvlSel = sel_registerName("setLevel:");
	if ([s respondsToSelector:lvlSel]) {
		((void (*)(id, SEL, CGFloat))objc_msgSend)(s, lvlSel, 1.0);
	}
	/* r113: hide status bar & zero periphery/avoidance so apps don't reserve a 54-59pt Dynamic Island
	 * blank bar inside the compact floating window, and enable enhanced windowing so UIKit computes
	 * real 0pt keyboard overlap instead of pushing reply bars up with a blank placeholder. */
	SEL sbDisSel = sel_registerName("setStatusBarDisabled:");
	BOOL hasSbDis = [s respondsToSelector:sbDisSel];
	if (hasSbDis) {
		BOOL dis = (restore && _hadOriginalStatusBarDisabled) ? _savedOriginalStatusBarDisabled : !restore;
		((void (*)(id, SEL, BOOL))objc_msgSend)(s, sbDisSel, dis);
	}
	SEL sbPartsSel = sel_registerName("setStatusBarParts:");
	BOOL hasSbParts = [s respondsToSelector:sbPartsSel];
	if (!restore && hasSbParts) {
		((void (*)(id, SEL, NSInteger))objc_msgSend)(s, sbPartsSel, 0);
	}
	SEL defHSel = sel_registerName("setDefaultStatusBarHeight:forOrientation:");
	BOOL hasDefH = [s respondsToSelector:defHSel];
	if (!restore && hasDefH) {
		((void (*)(id, SEL, CGFloat, NSInteger))objc_msgSend)(s, defHSel, 0.0, 1);
	}
	SEL enhWinSel = sel_registerName("setEnhancedWindowingEnabled:");
	BOOL hasEnhWin = [s respondsToSelector:enhWinSel];
	if (hasEnhWin) {
		((void (*)(id, SEL, BOOL))objc_msgSend)(s, enhWinSel, !restore);
	}
	/* Compact safe-area insets inside floating window (avoids giant 59pt Dynamic Island top gap) */
	SEL safeSel = sel_registerName("setSafeAreaInsetsPortrait:");
	if ([s respondsToSelector:safeSel]) {
		UIEdgeInsets insets = restore && _hadOriginalSafeArea
		    ? _savedOriginalSafeArea
		    : UIEdgeInsetsMake(4.0, 0.0, 4.0, 0.0);
		((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(s, safeSel, insets);
	}
	SEL periphSel = sel_registerName("setPeripheryInsets:");
	BOOL hasPeriph = [s respondsToSelector:periphSel];
	if (hasPeriph) {
		UIEdgeInsets pinsets = (restore && _hadOriginalPeriphery) ? _savedOriginalPeriphery : UIEdgeInsetsZero;
		((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(s, periphSel, pinsets);
	}
	SEL avoidSel = sel_registerName("setStatusBarAvoidanceFrame:");
	if ([s respondsToSelector:avoidSel]) {
		CGRect avoid = (restore && _hadOriginalAvoidance) ? _savedOriginalAvoidance : CGRectZero;
		((void (*)(id, SEL, CGRect))objc_msgSend)(s, avoidSel, avoid);
	}
	static BOOL sLoggedSettingsCaps;
	if (!sLoggedSettingsCaps) {
		sLoggedSettingsCaps = YES;
		hk_freeform_log(@"settings caps: sbDis=%d sbParts=%d periph=%d defH=%d enhWin=%d",
		    hasSbDis ? 1 : 0, hasSbParts ? 1 : 0, hasPeriph ? 1 : 0, hasDefH ? 1 : 0, hasEnhWin ? 1 : 0);
	}
}

- (void)applySceneFrame:(CGSize)logicalSize restoreMode:(BOOL)restore
{
	if (!_scene) return;
	_targetLogicalSize = logicalSize;
	_applyingSettings = YES;
	@try {
		SEL updSel = sel_registerName("updateSettingsWithBlock:");
		SEL perfSel = sel_registerName("performUpdate:");
		if ([_scene respondsToSelector:updSel]) {
			void (^blk)(id) = ^(id s) {
				[self configureMutableSettings:s logicalSize:logicalSize restoreMode:restore];
			};
			((void (*)(id, SEL, id))objc_msgSend)(_scene, updSel, blk);
		} else if ([_scene respondsToSelector:perfSel]) {
			void (^blk)(id, id) = ^(id s, id ctx) {
				(void)ctx;
				[self configureMutableSettings:s logicalSize:logicalSize restoreMode:restore];
			};
			((void (*)(id, SEL, id))objc_msgSend)(_scene, perfSel, blk);
		}
	} @catch (NSException *ex) {
		hk_freeform_log(@"applySceneFrame exception: %@", ex.reason);
	}
	_applyingSettings = NO;
}

/* ---------- FBSceneObserver: Keep-Foreground Guard + Crash Recovery ---------- */

- (void)attachSceneObserver:(id)scene
{
	if (_observerAttached || !scene) return;
	SEL addSel = sel_registerName("addObserver:");
	if ([scene respondsToSelector:addSel]) {
		@try {
			((void (*)(id, SEL, id))objc_msgSend)(scene, addSel, self);
			_observerAttached = YES;
		} @catch (NSException *ex) {
			hk_freeform_log(@"addObserver exception: %@", ex.reason);
		}
	}
}

- (void)detachSceneObserver
{
	if (!_observerAttached || !_scene) return;
	SEL remSel = sel_registerName("removeObserver:");
	if ([_scene respondsToSelector:remSel]) {
		@try {
			((void (*)(id, SEL, id))objc_msgSend)(_scene, remSel, self);
		} @catch (NSException *ex) {
			(void)ex;
		}
	}
	_observerAttached = NO;
}

/* Informal FBSceneObserver callbacks (invoked by FrontBoard on main queue) */
- (void)scene:(id)scene didUpdateSettings:(id)update
{
	(void)update;
	if (_invalidated || _applyingSettings || _suspended || scene != _scene) {
		return;
	}
	id settings = ff_msg0(scene, "settings");
	if (!settings) return;

	BOOL isFg = [settings respondsToSelector:sel_registerName("isForeground")]
	    ? ((BOOL (*)(id, SEL))objc_msgSend)(settings, sel_registerName("isForeground")) : YES;
	BOOL isOcc = [settings respondsToSelector:sel_registerName("isOccluded")]
	    ? ((BOOL (*)(id, SEL))objc_msgSend)(settings, sel_registerName("isOccluded")) : NO;
	NSUInteger deact = [settings respondsToSelector:sel_registerName("deactivationReasons")]
	    ? ((NSUInteger (*)(id, SEL))objc_msgSend)(settings, sel_registerName("deactivationReasons")) : 0;
	CGRect curFrame = [settings respondsToSelector:sel_registerName("frame")]
	    ? ((CGRect (*)(id, SEL))objc_msgSend)(settings, sel_registerName("frame")) : CGRectZero;
	BOOL sizeDrifted = (_targetLogicalSize.width > 50 &&
	    (fabs(curFrame.size.width - _targetLogicalSize.width) > 4.0 ||
	     fabs(curFrame.size.height - _targetLogicalSize.height) > 4.0));

	if (isFg && !isOcc && deact == 0 && !sizeDrifted) {
		return;
	}

	/* Loop breaker: allow at most 6 re-assertions per 2-second window, plus ONE delayed retry */
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - _reassertWindowStart > 2.0) {
		_reassertWindowStart = now;
		_reassertBurstCount = 0;
	}
	if (++_reassertBurstCount > 6) {
		hk_freeform_log(@"Keep-foreground guard throttled for %@ (fg=%d occ=%d deact=0x%lx frame=%.0fx%.0f)",
		    _bundleID, isFg ? 1 : 0, isOcc ? 1 : 0, (unsigned long)deact, curFrame.size.width, curFrame.size.height);
		if (!_reassertRetryScheduled) {
			_reassertRetryScheduled = YES;
			__weak HKFreeformSceneSession *me = self;
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.60 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
				HKFreeformSceneSession *s = me;
				if (!s) return;
				s->_reassertRetryScheduled = NO;
				if (!s->_invalidated && !s->_suspended && s->_scene) {
					[s applySceneFrame:s->_targetLogicalSize restoreMode:NO];
				}
			});
		}
		return;
	}
	if (_reassertBurstCount <= 2) {
		hk_freeform_log(@"reassert %@ (fg=%d occ=%d deact=0x%lx frame=%.0fx%.0f)",
		    _bundleID, isFg ? 1 : 0, isOcc ? 1 : 0, (unsigned long)deact, curFrame.size.width, curFrame.size.height);
	}

	__weak HKFreeformSceneSession *me = self;
	dispatch_async(dispatch_get_main_queue(), ^{
		HKFreeformSceneSession *s = me;
		if (s && !s->_invalidated && !s->_suspended && s->_scene) {
			[s applySceneFrame:s->_targetLogicalSize restoreMode:NO];
		}
	});
}

- (void)sceneDidInvalidate:(id)scene
{
	if (_invalidated || scene != _scene) {
		return;
	}
	hk_freeform_log(@"Hosted FBScene invalidated externally for %@", _bundleID);
	void (^cb)(void) = self.onSceneInvalidated;
	[self invalidate];
	if (cb) {
		dispatch_async(dispatch_get_main_queue(), cb);
	}
}

/* ---------- RunningBoard Keep-Alive Assertion ---------- */

- (void)acquireKeepAliveForScene:(id)scene
{
	@try {
		Class targetCls = objc_getClass("RBSTarget");
		Class attrCls   = objc_getClass("RBSDomainAttribute");
		Class assertCls = objc_getClass("RBSAssertion");
		if (!targetCls || !attrCls || !assertCls) return;

		id target = nil;
		id proc = ff_msg0(scene, "clientProcess");
		SEL pidSel = sel_registerName("pid");
		if (proc && [proc respondsToSelector:pidSel]) {
			pid_t pid = ((pid_t (*)(id, SEL))objc_msgSend)(proc, pidSel);
			if (pid > 0 && [targetCls respondsToSelector:sel_registerName("targetWithPid:")]) {
				target = ((id (*)(id, SEL, pid_t))objc_msgSend)(targetCls, sel_registerName("targetWithPid:"), pid);
			}
		}
		if (!target) {
			Class rbsIdCls = objc_getClass("RBSProcessIdentity");
			id rbsId = ff_msg1(rbsIdCls, "identityForEmbeddedApplicationIdentifier:", _bundleID);
			if (rbsId && [targetCls respondsToSelector:sel_registerName("targetWithProcessIdentity:")]) {
				target = ff_msg1(targetCls, "targetWithProcessIdentity:", rbsId);
			}
		}
		if (!target) return;

		SEL attrSel = sel_registerName("attributeWithDomain:name:");
		if (![attrCls respondsToSelector:attrSel]) return;

		NSArray<NSArray<NSString *> *> *candidates = @[
			@[ @"com.apple.frontboard", @"Visibility" ],
			@[ @"com.apple.frontboard", @"Workspace-Foreground" ],
			@[ @"com.apple.common", @"Basic" ],
			@[ @"com.apple.runningboard", @"Active" ],
		];
		static NSMutableSet<NSString *> *sFailedPairs;
		if (!sFailedPairs) sFailedPairs = [NSMutableSet set];
		for (NSArray<NSString *> *pair in candidates) {
			NSString *key = [NSString stringWithFormat:@"%@/%@", pair[0], pair[1]];
			id attr = ((id (*)(id, SEL, id, id))objc_msgSend)(attrCls, attrSel, pair[0], pair[1]);
			if (!attr) continue;
			id assertion = [assertCls alloc];
			SEL initSel = sel_registerName("initWithExplanation:target:attributes:");
			if (![assertion respondsToSelector:initSel]) break;
			assertion = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
			    assertion, initSel, @"HyperIOS-FreeformKeepAlive", target, @[ attr ]);
			NSError *err = nil;
			SEL acqSel = sel_registerName("acquireWithError:");
			BOOL ok = [assertion respondsToSelector:acqSel] &&
			    ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(assertion, acqSel, &err);
			if (ok) {
				_keepAliveAssertion = assertion;
				hk_freeform_log(@"RBSAssertion acquired (%@) for %@", key, _bundleID);
				return;
			}
			if (![sFailedPairs containsObject:key]) {
				[sFailedPairs addObject:key];
				hk_freeform_log(@"RBSAssertion %@ failed: %@ (%ld)", key, err.domain ?: @"?", (long)err.code);
			}
		}
	} @catch (NSException *ex) {
		hk_freeform_log(@"RBSAssertion exception: %@", ex.reason);
	}
}

/* ---------- Presentation Binding ---------- */

- (BOOL)bindPresenterForScene:(id)scene logicalSize:(CGSize)logicalSize ownedScene:(BOOL)owned errorOut:(NSString **)errOut
{
	@try {
		id curSettings = ff_msg0(scene, "settings");
		if (curSettings) {
			CGSize scr = UIScreen.mainScreen.bounds.size;
			CGRect cf = [curSettings respondsToSelector:sel_registerName("frame")]
			    ? ((CGRect (*)(id, SEL))objc_msgSend)(curSettings, sel_registerName("frame")) : CGRectZero;
			BOOL isFullscreenOrigin = (cf.size.width >= scr.width - 4.0 && cf.size.height >= scr.height - 4.0);
			if (isFullscreenOrigin) {
				_savedOriginalFrame = cf;
				_hadOriginalFrame = YES;
				if ([curSettings respondsToSelector:sel_registerName("safeAreaInsetsPortrait")]) {
					_savedOriginalSafeArea = ((UIEdgeInsets (*)(id, SEL))objc_msgSend)(
					    curSettings, sel_registerName("safeAreaInsetsPortrait"));
					_hadOriginalSafeArea = YES;
				}
				if ([curSettings respondsToSelector:sel_registerName("peripheryInsets")]) {
					_savedOriginalPeriphery = ((UIEdgeInsets (*)(id, SEL))objc_msgSend)(
					    curSettings, sel_registerName("peripheryInsets"));
					_hadOriginalPeriphery = YES;
				}
				if ([curSettings respondsToSelector:sel_registerName("statusBarAvoidanceFrame")]) {
					_savedOriginalAvoidance = ((CGRect (*)(id, SEL))objc_msgSend)(
					    curSettings, sel_registerName("statusBarAvoidanceFrame"));
					_hadOriginalAvoidance = YES;
				}
				if ([curSettings respondsToSelector:sel_registerName("statusBarDisabled")]) {
					_savedOriginalStatusBarDisabled = ((BOOL (*)(id, SEL))objc_msgSend)(
					    curSettings, sel_registerName("statusBarDisabled"));
					_hadOriginalStatusBarDisabled = YES;
				}
			}
		}

		_scene = scene;
		_createdOwnScene = owned;
		[self applySceneFrame:logicalSize restoreMode:NO];

		id pm = ff_msg0(scene, "uiPresentationManager");
		if (!pm) {
			if (errOut) *errOut = @"FBScene.uiPresentationManager is nil";
			return NO;
		}

		id presenter = nil;
		SEL prioSel = sel_registerName("createPresenterWithIdentifier:priority:");
		SEL baseSel = sel_registerName("createPresenterWithIdentifier:");
		if ([pm respondsToSelector:prioSel]) {
			presenter = ((id (*)(id, SEL, id, NSInteger))objc_msgSend)(pm, prioSel, _presenterID, 1000);
		} else if ([pm respondsToSelector:baseSel]) {
			presenter = ((id (*)(id, SEL, id))objc_msgSend)(pm, baseSel, _presenterID);
		}
		if (!presenter) {
			if (errOut) *errOut = @"createPresenterWithIdentifier returned nil";
			return NO;
		}

		SEL modSel = sel_registerName("modifyPresentationContext:");
		if ([presenter respondsToSelector:modSel]) {
			void (^ctxBlk)(id) = ^(id ctx) {
				SEL styleSel = sel_registerName("setAppearanceStyle:");
				if ([ctx respondsToSelector:styleSel]) {
					((void (*)(id, SEL, NSUInteger))objc_msgSend)(ctx, styleSel, 2); /* Live */
				}
				SEL clipSel = sel_registerName("setClippingDisabled:");
				if ([ctx respondsToSelector:clipSel]) {
					((void (*)(id, SEL, BOOL))objc_msgSend)(ctx, clipSel, NO);
				}
				SEL bgSel = sel_registerName("setBackgroundColorWhileHosting:");
				if ([ctx respondsToSelector:bgSel]) {
					((void (*)(id, SEL, id))objc_msgSend)(ctx, bgSel, UIColor.clearColor);
				}
			};
			((void (*)(id, SEL, id))objc_msgSend)(presenter, modSel, ctxBlk);
		}

		SEL actSel = sel_registerName("activate");
		if ([presenter respondsToSelector:actSel]) {
			((void (*)(id, SEL))objc_msgSend)(presenter, actSel);
		}

		UIView *pv = ff_msg0(presenter, "presentationView");
		if (![pv isKindOfClass:[UIView class]]) {
			if (errOut) *errOut = @"UIScenePresenter.presentationView unavailable";
			return NO;
		}

		_presenter = presenter;
		_presentationView = pv;
		_isHostingLiveScene = YES;
		[self attachSceneObserver:scene];
		[self acquireKeepAliveForScene:scene];
		hk_freeform_log(@"Bound live FBScene presenter for %@ (owned=%d, %.0fx%.0f)",
		    _bundleID, owned ? 1 : 0, logicalSize.width, logicalSize.height);
		return YES;
	} @catch (NSException *ex) {
		if (errOut) *errOut = [NSString stringWithFormat:@"Exception: %@", ex.reason];
		hk_freeform_log(@"bindPresenter exception for %@: %@", _bundleID, ex.reason);
		return NO;
	}
}

- (BOOL)tryAttachViaSceneHostingControllerForBundleID:(NSString *)bid logicalSize:(CGSize)logicalSize
{
	/* r94: iOS 27 probe confirmed _UISceneHostingController (initWithProcessIdentity:sceneSpecification:
	 * + sceneViewController) is available even when FBSceneManager/-scenes and SBSceneManagerCoordinator
	 * are unavailable. Use it to host headless apps so they render instead of showing a white placeholder. */
	@try {
		Class hostCls = objc_getClass("_UISceneHostingController");
		Class rbsIdCls = objc_getClass("RBSProcessIdentity");
		Class specCls = objc_getClass("UIApplicationSceneSpecification");
		SEL initSel = sel_registerName("initWithProcessIdentity:sceneSpecification:");
		if (!hostCls || !rbsIdCls || !specCls) {
			hk_freeform_log(@"uishost: missing classes (host=%d rbs=%d spec=%d)",
			    hostCls ? 1 : 0, rbsIdCls ? 1 : 0, specCls ? 1 : 0);
			return NO;
		}
		id procId = ff_msg1(rbsIdCls, "identityForEmbeddedApplicationIdentifier:", bid);
		id spec = ff_msg0(specCls, "specification");
		if (!procId || !spec) {
			hk_freeform_log(@"uishost: missing inputs (procId=%d spec=%d)", procId ? 1 : 0, spec ? 1 : 0);
			return NO;
		}
		id raw = [hostCls alloc];
		if (!raw || ![raw respondsToSelector:initSel]) {
			hk_freeform_log(@"uishost: initWithProcessIdentity:sceneSpecification: missing");
			return NO;
		}
		id hc = ((id (*)(id, SEL, id, id))objc_msgSend)(raw, initSel, procId, spec);
		if (!hc) {
			hk_freeform_log(@"uishost: init returned nil for %@", bid);
			return NO;
		}
		UIViewController *svc = ff_msg0(hc, "sceneViewController");
		UIView *v = ([svc isKindOfClass:[UIViewController class]]) ? svc.view : nil;
		if (![v isKindOfClass:[UIView class]]) {
			hk_freeform_log(@"uishost: sceneViewController.view nil for %@ (svc=%s)",
			    bid, svc ? object_getClassName(svc) : "nil");
			return NO;
		}
		v.frame = CGRectMake(0, 0, logicalSize.width, logicalSize.height);
		_targetLogicalSize = logicalSize;
		_hostingController = hc;
		_hostedVC = svc;
		_presentationView = v;
		_isHostingLiveScene = YES;
		_statusText = @"Live _UISceneHostingController";
		/* r106: activate _UISceneHostingController immediately so it creates & foregrounds its hosted scene. */
		SEL actSel = sel_registerName("setActivationState:");
		if ([hc respondsToSelector:actSel]) {
			((void (*)(id, SEL, NSInteger))objc_msgSend)(hc, actSel, 2);
		}
		SEL actSel2 = sel_registerName("activate");
		if ([hc respondsToSelector:actSel2]) {
			((void (*)(id, SEL))objc_msgSend)(hc, actSel2);
		}
		hk_freeform_log(@"uishost: bound _UISceneHostingController for %@ (%.0fx%.0f, scene=%s)",
		    bid, logicalSize.width, logicalSize.height,
		    [self effectiveScene] ? object_getClassName([self effectiveScene]) : "nil");
		id hcSc = [self effectiveScene];
		if (hcSc) {
			_applyingSettings = YES;
			@try {
				SEL updSel = sel_registerName("updateSettingsWithBlock:");
				if ([hcSc respondsToSelector:updSel]) {
					void (^blk)(id) = ^(id s) {
						[self configureMutableSettings:s logicalSize:logicalSize restoreMode:NO];
					};
					((void (*)(id, SEL, id))objc_msgSend)(hcSc, updSel, blk);
				}
			} @catch (NSException *ex) { (void)ex; }
			_applyingSettings = NO;
		}
		return YES;
	} @catch (NSException *ex) {
		hk_freeform_log(@"uishost exception for %@: %@", bid, ex.reason);
		return NO;
	}
}

- (void)attachWithLogicalSize:(CGSize)logicalSize completion:(void (^)(BOOL live, NSString *status))completion
{
	if (_invalidated) {
		if (completion) completion(NO, @"Session invalidated");
		return;
	}
	hk_freeform_log(@"attachWithLogicalSize: %@ (%.0fx%.0f)", _bundleID, logicalSize.width, logicalSize.height);
	_targetLogicalSize = logicalSize;

	/* Strategy 1: Attach to already-existing FBScene */
	id sc = [self findExistingSceneForBundleID:_bundleID];
	if (sc) {
		NSString *err = nil;
		if ([self bindPresenterForScene:sc logicalSize:logicalSize ownedScene:NO errorOut:&err]) {
			_statusText = @"Live FBScene (existing)";
			if (completion) completion(YES, _statusText);
			return;
		}
		hk_freeform_log(@"Existing scene bind failed for %@: %@", _bundleID, err);
	}

	/* Strategy 2: Headless process launch + dedicated FBScene creation (no fullscreen hijack!) */
	BOOL headlessOK = [self launchHeadlessProcessForBundleID:_bundleID];
	if (headlessOK) {
		id created = [self tryCreateSceneForBundleID:_bundleID logicalSize:logicalSize];
		BOOL owned = (created != nil);
		if (!created) {
			created = [self tryCreateSceneViaSpringBoardForBundleID:_bundleID logicalSize:logicalSize];
		}
		if (created) {
			NSString *err = nil;
			if ([self bindPresenterForScene:created logicalSize:logicalSize ownedScene:owned errorOut:&err]) {
				_statusText = owned ? @"Live FBScene (headless)" : @"Live FBScene (SB handle)";
				if (completion) completion(YES, _statusText);
				return;
			}
			hk_freeform_log(@"bind after create failed for %@: %@", _bundleID, err);
		}
		if ([self tryAttachViaSceneHostingControllerForBundleID:_bundleID logicalSize:logicalSize]) {
			if (completion) completion(YES, _statusText);
			return;
		}
	}

	/* Strategy 3: Retry locating/creating scene after brief process startup settle (0.40s) */
	__weak HKFreeformSceneSession *me = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		HKFreeformSceneSession *s = me;
		if (!s || s->_invalidated) return;
		id sc2 = [s findExistingSceneForBundleID:s->_bundleID];
		BOOL owned = NO;
		if (!sc2) {
			sc2 = [s tryCreateSceneForBundleID:s->_bundleID logicalSize:logicalSize];
			owned = (sc2 != nil);
		}
		if (!sc2) {
			sc2 = [s tryCreateSceneViaSpringBoardForBundleID:s->_bundleID logicalSize:logicalSize];
		}
		NSString *err = nil;
		if (sc2 && [s bindPresenterForScene:sc2 logicalSize:logicalSize ownedScene:owned errorOut:&err]) {
			s->_statusText = owned ? @"Live FBScene (headless-delayed)" : @"Live FBScene (settled)";
			if (completion) completion(YES, s->_statusText);
			return;
		}
		if ([s tryAttachViaSceneHostingControllerForBundleID:s->_bundleID logicalSize:logicalSize]) {
			if (completion) completion(YES, s->_statusText);
			return;
		}
		s->_statusText = err ?: @"No FBScene found (inspect Phase 0 Probe Log)";
		hk_freeform_log(@"Attach fallback for %@: %@", s->_bundleID, s->_statusText);
		/* r91: no scene could be created — run the Phase 0 runtime probe once automatically so the next
		 * device log carries FBSceneManager / SpringBoard method lists and live scene identifiers. */
		static BOOL probeRan;
		if (!probeRan) {
			probeRan = YES;
			hk_freeform_log(@"running Phase 0 runtime probe automatically after scene failure");
			(void)hk_freeform_run_runtime_probe();
			hk_freeform_log(@"probe finished -> %@", HK_FREEFORM_PROBE_LOG);
		}
		if (completion) completion(NO, s->_statusText);
	});
}

- (UIViewController *)hostedViewController
{
	return _hostedVC;
}

- (BOOL)isSceneHostingFallback
{
	return (_hostingController != nil && _scene == nil);
}

- (void)dumpHostingControllerOnce:(id)hc
{
	static BOOL sDumped;
	if (sDumped || !hc) return;
	sDumped = YES;
	Class cls = [hc class];
	unsigned int mc = 0;
	Method *ms = class_copyMethodList(cls, &mc);
	NSMutableArray<NSString *> *mHits = [NSMutableArray array];
	for (unsigned int i = 0; i < mc && mHits.count < 24; i++) {
		const char *sn = sel_getName(method_getName(ms[i]));
		if (sn && (strcasestr(sn, "scene") || strcasestr(sn, "host") || strcasestr(sn, "activ") ||
		           strcasestr(sn, "focus") || strcasestr(sn, "keyb") || strcasestr(sn, "client"))) {
			[mHits addObject:@(sn)];
		}
	}
	free(ms);
	unsigned int ic = 0;
	Ivar *ivs = class_copyIvarList(cls, &ic);
	NSMutableArray<NSString *> *iHits = [NSMutableArray array];
	for (unsigned int i = 0; i < ic && iHits.count < 16; i++) {
		const char *in = ivar_getName(ivs[i]);
		if (in && (strcasestr(in, "scene") || strcasestr(in, "host") || strcasestr(in, "client") || strcasestr(in, "ctrl"))) {
			[iHits addObject:@(in)];
		}
	}
	free(ivs);
	hk_freeform_log(@"uishost probe %s methods: %@", class_getName(cls), [mHits componentsJoinedByString:@", "]);
	hk_freeform_log(@"uishost probe %s ivars: %@", class_getName(cls), [iHits componentsJoinedByString:@", "]);
}

- (void)probeKeyboardFocusClassesOnce
{
	static BOOL sProbed;
	if (sProbed) return;
	sProbed = YES;
	const char *classes[] = { "SBKeyboardFocusCoordinator", "SBWorkspaceKeyboardFocusController", "_UIKeyboardArbiter" };
	for (size_t ci = 0; ci < sizeof(classes) / sizeof(classes[0]); ci++) {
		Class cls = objc_getClass(classes[ci]);
		if (!cls) continue;
		unsigned int mc = 0;
		Method *ms = class_copyMethodList(cls, &mc);
		NSMutableArray<NSString *> *hits = [NSMutableArray array];
		for (unsigned int i = 0; i < mc && hits.count < 18; i++) {
			const char *sn = sel_getName(method_getName(ms[i]));
			if (sn && (strcasestr(sn, "focus") || strcasestr(sn, "scene") || strcasestr(sn, "arbitr") || strcasestr(sn, "lock"))) {
				[hits addObject:@(sn)];
			}
		}
		free(ms);
		hk_freeform_log(@"kbfocus probe %s: %@", classes[ci], [hits componentsJoinedByString:@", "]);
	}
}

- (id)effectiveScene
{
	if (_scene) return _scene;
	if (_hostingController) {
		for (NSString *selName in @[ @"scene", @"hostedScene", @"_scene", @"_hostedScene", @"_clientScene" ]) {
			id sc = ff_msg0(_hostingController, selName.UTF8String);
			if (sc && [sc respondsToSelector:sel_registerName("identityToken")]) {
				return sc;
			}
		}
		for (NSString *ivarKey in @[ @"_fbScene", @"_scene", @"_hostedScene", @"_sceneHostingController", @"_clientScene" ]) {
			@try {
				id v = [_hostingController valueForKey:ivarKey];
				if (v && [v respondsToSelector:sel_registerName("identityToken")]) {
					return v;
				}
				if (v && [v respondsToSelector:sel_registerName("scene")]) {
					id nested = ff_msg0(v, "scene");
					if (nested && [nested respondsToSelector:sel_registerName("identityToken")]) {
						return nested;
					}
				}
			} @catch (NSException *ex) { (void)ex; }
		}
		if (_hostedVC) {
			@try {
				id v = ff_msg0(_hostedVC, "scene") ?: [_hostedVC valueForKey:@"_scene"];
				if (v && [v respondsToSelector:sel_registerName("identityToken")]) {
					return v;
				}
			} @catch (NSException *ex) { (void)ex; }
		}
		/* Last resort: find matching scene in FBSceneManager created by _UISceneHostingController */
		id found = [self findExistingSceneForBundleID:_bundleID];
		if (found) return found;
	}
	return nil;
}

- (pid_t)resolveTargetPidForScene:(id)targetScene
{
	if (targetScene) {
		id proc = ff_msg0(targetScene, "clientProcess");
		SEL pidSel = sel_registerName("pid");
		if (proc && [proc respondsToSelector:pidSel]) {
			pid_t pid = ((pid_t (*)(id, SEL))objc_msgSend)(proc, pidSel);
			if (pid > 0) return pid;
		}
	}
	@try {
		Class pmCls = objc_getClass("FBProcessManager");
		id pm = ff_msg0(pmCls, "sharedInstance");
		NSArray *procs = ff_msg1(pm, "applicationProcessesForBundleIdentifier:", _bundleID)
		    ?: ff_msg1(pm, "processesForBundleIdentifier:", _bundleID);
		if ([procs isKindOfClass:[NSArray class]]) {
			for (id p in procs) {
				SEL pidSel = sel_registerName("pid");
				if ([p respondsToSelector:pidSel]) {
					pid_t pid = ((pid_t (*)(id, SEL))objc_msgSend)(p, pidSel);
					if (pid > 0) return pid;
				}
			}
		}
	} @catch (NSException *ex) { (void)ex; }
	return 0;
}

- (id)resolveKeyboardFocusCoordinator
{
	Class kfcCls = objc_getClass("SBKeyboardFocusCoordinator");
	id kfc = ff_msg0(kfcCls, "sharedInstanceIfExists") ?: ff_msg0(kfcCls, "sharedInstance");
	if (kfc) return kfc;

	Class wsCls = objc_getClass("SBMainWorkspace");
	id ws = ff_msg0(wsCls, "sharedInstanceIfExists") ?: ff_msg0(wsCls, "sharedInstance");
	if (ws) {
		for (NSString *selName in @[ @"keyboardFocusCoordinator", @"keyboardFocusController",
		                             @"_keyboardFocusCoordinator", @"focusCoordinator",
		                             @"windowSceneManager" ]) {
			id v = ff_msg0(ws, selName.UTF8String);
			if (v && kfcCls && [v isKindOfClass:kfcCls]) {
				static BOOL sLoggedWsSel;
				if (!sLoggedWsSel) {
					sLoggedWsSel = YES;
					hk_freeform_log(@"kbfocus: resolved kfc via SBMainWorkspace.%@", selName);
				}
				return v;
			}
		}
		/* Scan SBMainWorkspace ivars once for an SBKeyboardFocusCoordinator instance. */
		static NSString *sWsIvarName;
		static BOOL sWsIvarScanned;
		if (!sWsIvarScanned) {
			sWsIvarScanned = YES;
			unsigned int ic = 0;
			Ivar *ivs = class_copyIvarList(object_getClass(ws), &ic);
			NSMutableArray<NSString *> *focusIvars = [NSMutableArray array];
			for (unsigned int i = 0; i < ic; i++) {
				const char *nm = ivar_getName(ivs[i]);
				const char *tp = ivar_getTypeEncoding(ivs[i]);
				if (nm && ((tp && strstr(tp, "KeyboardFocus")) || strcasestr(nm, "focus") || strcasestr(nm, "keyboard"))) {
					[focusIvars addObject:[NSString stringWithFormat:@"%s(%s)", nm, tp ?: "?"]];
					if (!sWsIvarName && tp && tp[0] == '@') {
						@try {
							id obj = object_getIvar(ws, ivs[i]);
							if (obj && kfcCls && [obj isKindOfClass:kfcCls]) {
								sWsIvarName = @(nm);
							}
						} @catch (NSException *ex) { (void)ex; }
					}
				}
			}
			free(ivs);
			hk_freeform_log(@"kbfocus: SBMainWorkspace ivars=[%@] matched=%@",
			    [focusIvars componentsJoinedByString:@", "], sWsIvarName ?: @"nil");
		}
		if (sWsIvarName) {
			@try {
				id v = [ws valueForKey:sWsIvarName];
				if (v) return v;
			} @catch (NSException *ex) { (void)ex; }
		}
	}

	/* Try SpringBoard application singleton as well (some iOS 27 builds hang it off SpringBoard). */
	id app = [UIApplication sharedApplication];
	if (app) {
		for (NSString *selName in @[ @"keyboardFocusCoordinator", @"keyboardFocusController", @"_keyboardFocusCoordinator" ]) {
			id v = ff_msg0(app, selName.UTF8String);
			if (v && (!kfcCls || [v isKindOfClass:kfcCls])) {
				static BOOL sLoggedAppSel;
				if (!sLoggedAppSel) {
					sLoggedAppSel = YES;
					hk_freeform_log(@"kbfocus: resolved kfc via SpringBoard.%@", selName);
				}
				return v;
			}
		}
	}

	/* Last resort: check SBMainWorkspace keyboardFocusController even if different class. */
	if (ws) {
		id legacy = ff_msg0(ws, "keyboardFocusController");
		if (legacy) return legacy;
	}
	static BOOL sLoggedNil;
	if (!sLoggedNil) {
		sLoggedNil = YES;
		hk_freeform_log(@"kbfocus: coordinator=nil (kfcCls=%d ws=%d)", kfcCls ? 1 : 0, ws ? 1 : 0);
	}
	return nil;
}

- (void)requestSpringBoardKeyboardFocusForScene:(id)targetScene
{
	if (!targetScene) return;
	[self probeKeyboardFocusClassesOnce];
	@try {
		id kfc = [self resolveKeyboardFocusCoordinator];
		if (kfc) {
			/* r111/r112: try real iOS 27 SBKeyboardFocusCoordinator selectors probed at L6930. */
			SEL defReqSel = sel_registerName("_deferringGraph_userFocusRequestForScene:reason:completion:");
			if ([kfc respondsToSelector:defReqSel]) {
				NSString *bid = _bundleID;
				((void (*)(id, SEL, id, id, void (^)(BOOL)))objc_msgSend)(
				    kfc, defReqSel, targetScene, @"HyperIOS-FreeformFocus", ^(BOOL ok) {
					hk_freeform_log(@"kbfocus: _deferringGraph completion ok=%d for %@", ok ? 1 : 0, bid);
				});
				hk_freeform_log(@"kbfocus: _deferringGraph_userFocusRequestForScene OK for %@", _bundleID);
				SEL extFocusSel = sel_registerName("setExternalSceneWithFocus:");
				if ([kfc respondsToSelector:extFocusSel]) {
					((void (*)(id, SEL, id))objc_msgSend)(kfc, extFocusSel, targetScene);
				}
				SEL arbSel = sel_registerName("requestArbitrationForReason:");
				if ([kfc respondsToSelector:arbSel]) {
					((void (*)(id, SEL, id))objc_msgSend)(kfc, arbSel, @"HyperIOS-FreeformFocus");
				}
				return;
			}
			SEL extOnlySel = sel_registerName("setExternalSceneWithFocus:");
			if ([kfc respondsToSelector:extOnlySel]) {
				((void (*)(id, SEL, id))objc_msgSend)(kfc, extOnlySel, targetScene);
				hk_freeform_log(@"kbfocus: setExternalSceneWithFocus OK for %@", _bundleID);
			}
			SEL reqSel = sel_registerName("userFocusRequestForScene:reason:");
			if ([kfc respondsToSelector:reqSel]) {
				((void (*)(id, SEL, id, id))objc_msgSend)(kfc, reqSel, targetScene, @"HyperIOS-FreeformFocus");
				hk_freeform_log(@"kbfocus: userFocusRequestForScene OK for %@", _bundleID);
				return;
			}
			SEL arbSel = sel_registerName("requestArbitrationForReason:");
			if ([kfc respondsToSelector:arbSel]) {
				((void (*)(id, SEL, id))objc_msgSend)(kfc, arbSel, @"HyperIOS-FreeformFocus");
			}
			SEL focusSel = sel_registerName("setFocusTarget:forReason:");
			if ([kfc respondsToSelector:focusSel]) {
				((void (*)(id, SEL, id, id))objc_msgSend)(kfc, focusSel, targetScene, @"HyperIOS-FreeformFocus");
				hk_freeform_log(@"kbfocus: setFocusTarget OK for %@", _bundleID);
				return;
			}
			SEL lockSel = sel_registerName("acquireLockForReason:scene:");
			if ([kfc respondsToSelector:lockSel]) {
				_sbFocusAssertion = ((id (*)(id, SEL, id, id))objc_msgSend)(kfc, lockSel, @"HyperIOS-FreeformFocus", targetScene);
				hk_freeform_log(@"kbfocus: acquireLockForReason=%@", _sbFocusAssertion ? @"OK" : @"nil");
				return;
			}
		}
		/* Try SBMainDisplaySceneManager / scene focus request */
		SEL makeKeySel = sel_registerName("setUserFocusRequested:forReason:");
		if ([targetScene respondsToSelector:makeKeySel]) {
			((void (*)(id, SEL, BOOL, id))objc_msgSend)(targetScene, makeKeySel, YES, @"HyperIOS-FreeformFocus");
		}
	} @catch (NSException *ex) {
		hk_freeform_log(@"kbfocus request exception: %@", ex.reason);
	}
}

- (void)updateLogicalSize:(CGSize)logicalSize
{
	if (!_invalidated && [self effectiveScene]) {
		[self applySceneFrame:logicalSize restoreMode:NO];
	}
}

/* ---------- Keyboard Focus Routing ---------- */

- (void)acquireKeyboardFocus
{
	if (_invalidated) return;
	/* r106: resolve hosted scene from _UISceneHostingController (multiple iOS 27 accessors + FBSceneManager)
	 * AND fall back to FBProcessManager pid; attach builtinDisplay + SpringBoard keyboard focus request. */
	id targetScene = [self effectiveScene];
	if (_hostingController) {
		SEL actSel = sel_registerName("setActivationState:");
		if ([_hostingController respondsToSelector:actSel]) {
			((void (*)(id, SEL, NSInteger))objc_msgSend)(_hostingController, actSel, 2);
		}
		if (!targetScene) {
			[self dumpHostingControllerOnce:_hostingController];
		}
	}
	pid_t pid = [self resolveTargetPidForScene:targetScene];
	if (!targetScene && pid <= 0) {
		hk_freeform_log(@"Keyboard defer skipped for %@: no effectiveScene & no pid (hc=%s)",
		    _bundleID, _hostingController ? object_getClassName(_hostingController) : "nil");
		return;
	}
	[self releaseKeyboardFocus];

	@try {
		Class mgrCls  = objc_getClass("BKSHIDEventDeliveryManager");
		/* r92: on iOS 27 BackBoardServices, immutable BKSHIDEventDeferringPredicate/Target trap
		 * with brk #0 inside -init/+new (uncatchable SIGTRAP -> SpringBoard respring in r91).
		 * Only use the mutable subclasses, and verify setters before invoking them. */
		Class predCls = objc_getClass("BKSMutableHIDEventDeferringPredicate");
		Class tgtCls  = objc_getClass("BKSMutableHIDEventDeferringTarget");
		Class envCls  = objc_getClass("BKSHIDEventDeferringEnvironment");
		Class tokCls  = objc_getClass("BKSHIDEventDeferringToken");
		Class dspCls  = objc_getClass("BKSHIDEventDisplay");
		if (!mgrCls || !predCls || !tgtCls || !envCls) {
			hk_freeform_log(@"Keyboard defer skipped: mutable BKS classes missing (pred=%d tgt=%d env=%d)",
			    predCls ? 1 : 0, tgtCls ? 1 : 0, envCls ? 1 : 0);
			return;
		}

		id mgr = ff_msg0(mgrCls, "sharedInstance");
		SEL deferSel = sel_registerName("deferEventsMatchingPredicate:toTarget:withReason:");
		if (!mgr || ![mgr respondsToSelector:deferSel] || pid <= 0) return;

		id env = ff_msg0(envCls, "keyboardFocusEnvironment");
		if (!env) return;

		id pred = [predCls new];
		SEL setEnvSel = sel_registerName("setEnvironment:");
		if (!pred || ![pred respondsToSelector:setEnvSel]) {
			hk_freeform_log(@"Keyboard defer skipped: predicate missing setEnvironment:");
			return;
		}
		ff_msg1_void(pred, "setEnvironment:", env);
		/* r106: scope predicate to builtinDisplay so BackBoard routes IME/keyboard events cleanly. */
		id disp = ff_msg0(dspCls, "builtinDisplay") ?: ff_msg0(dspCls, "mainDisplay");
		if (disp && [pred respondsToSelector:sel_registerName("setDisplay:")]) {
			ff_msg1_void(pred, "setDisplay:", disp);
		}

		id target = [tgtCls new];
		SEL setPidSel = sel_registerName("setPid:");
		if (!target || ![target respondsToSelector:setPidSel]) {
			hk_freeform_log(@"Keyboard defer skipped: target missing setPid:");
			return;
		}
		((void (*)(id, SEL, pid_t))objc_msgSend)(target, setPidSel, pid);
		BOOL hasTok = NO;
		if (targetScene) {
			id sceneToken = ff_msg0(targetScene, "identityToken");
			NSString *tokenStr = ff_msg0(sceneToken, "stringRepresentation");
			if (tokCls && tokenStr.length > 0 && [tokCls respondsToSelector:sel_registerName("tokenForString:")]) {
				id bksTok = ff_msg1(tokCls, "tokenForString:", tokenStr);
				if (bksTok) {
					ff_msg1_void(target, "setToken:", bksTok);
					hasTok = YES;
				}
			}
		}

		_kbDeferRule = ((id (*)(id, SEL, id, id, id))objc_msgSend)(
		    mgr, deferSel, pred, target, @"HyperIOS-FreeformKeyboardFocus");
		if (targetScene) {
			[self requestSpringBoardKeyboardFocusForScene:targetScene];
		}
		hk_freeform_log(@"Keyboard defer acquired for %@ (pid=%d, src=%s, dsp=%d, tok=%d): %@",
		    _bundleID, (int)pid, _scene ? "scene" : (targetScene ? "uishost-scene" : "uishost-pid"),
		    disp ? 1 : 0, hasTok ? 1 : 0, _kbDeferRule ? @"OK" : @"nil");
	} @catch (NSException *ex) {
		hk_freeform_log(@"acquireKeyboardFocus exception: %@", ex.reason);
	}
}

- (BOOL)hasKeyboardFocus
{
	return (_kbDeferRule != nil);
}

- (void)releaseKeyboardFocus
{
	if (_sbFocusAssertion) {
		@try {
			SEL invSel = sel_registerName("invalidate");
			if ([_sbFocusAssertion respondsToSelector:invSel]) {
				((void (*)(id, SEL))objc_msgSend)(_sbFocusAssertion, invSel);
			}
		} @catch (NSException *ex) { (void)ex; }
		_sbFocusAssertion = nil;
	}
	if (_kbDeferRule) {
		@try {
			SEL invSel = sel_registerName("invalidate");
			if ([_kbDeferRule respondsToSelector:invSel]) {
				((void (*)(id, SEL))objc_msgSend)(_kbDeferRule, invSel);
			}
		} @catch (NSException *ex) {
			(void)ex;
		}
		_kbDeferRule = nil;
	}
}

/* r112: actively revoke SpringBoard & arbiter keyboard focus when hanging/edge-hiding so the
 * IME dismisses reliably even when the underlying screen is the Home Screen (no foreground app). */
- (void)dismissKeyboardForScene
{
	[self releaseKeyboardFocus];
	id targetScene = [self effectiveScene];
	@try {
		id kfc = [self resolveKeyboardFocusCoordinator];
		if (kfc) {
			SEL rmSel = sel_registerName("removeKeyboardFocusFromScene:");
			if (targetScene && [kfc respondsToSelector:rmSel]) {
				((void (*)(id, SEL, id))objc_msgSend)(kfc, rmSel, targetScene);
				hk_freeform_log(@"kbfocus-dismiss: removeKeyboardFocusFromScene OK for %@", _bundleID);
			}
			SEL extSel = sel_registerName("setExternalSceneWithFocus:");
			if ([kfc respondsToSelector:extSel]) {
				((void (*)(id, SEL, id))objc_msgSend)(kfc, extSel, nil);
			}
			SEL arbSel = sel_registerName("requestArbitrationForReason:");
			if ([kfc respondsToSelector:arbSel]) {
				((void (*)(id, SEL, id))objc_msgSend)(kfc, arbSel, @"HyperIOS-FreeformHang");
			}
		}
		if (targetScene) {
			SEL reqSel = sel_registerName("setUserFocusRequested:forReason:");
			if ([targetScene respondsToSelector:reqSel]) {
				((void (*)(id, SEL, BOOL, id))objc_msgSend)(targetScene, reqSel, NO, @"HyperIOS-FreeformHang");
			}
		}
		/* Clear focus in UIKeyboardArbiter if reachable (probed at r111 L6931). */
		Class arbCls = objc_getClass("_UIKeyboardArbiter");
		id arb = ff_msg0(arbCls, "sharedKeyboardArbiter") ?: ff_msg0(arbCls, "sharedInstance");
		if (arb) {
			SEL invSel = sel_registerName("_invalidateFocus");
			if ([arb respondsToSelector:invSel]) {
				((void (*)(id, SEL))objc_msgSend)(arb, invSel);
				hk_freeform_log(@"kbfocus-dismiss: _UIKeyboardArbiter._invalidateFocus OK for %@", _bundleID);
			}
		}
		/* Also ask SpringBoard UI to resign any first responder & re-assert SpringBoard focus. */
		[[UIApplication sharedApplication] sendAction:@selector(resignFirstResponder) to:nil from:nil forEvent:nil];
	} @catch (NSException *ex) {
		hk_freeform_log(@"dismissKeyboardForScene exception: %@", ex.reason);
	}
}

/* ---------- Fullscreen Handoff & Teardown ---------- */

- (void)prepareFullscreenHandoff
{
	NSString *bid = [_bundleID copy];
	BOOL wasSecondary = (_createdOwnScene || _hostingController != nil);
	CGRect restore = _hadOriginalFrame ? _savedOriginalFrame : UIScreen.mainScreen.bounds;
	[self detachSceneObserver];
	[self releaseKeyboardFocus];
	__weak HKFreeformSceneSession *me = self;
	if (wasSecondary) {
		/* r116: MUST destroy the secondary -freeform scene / hosting controller BEFORE
		 * openAppViaWorkspace: activates -default. Destroying it 200ms later tore down the
		 * single-window app's active surface (black screen on the 2nd fullscreen). */
		[self invalidateBackgrounding:NO];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			[me openAppViaWorkspace:bid];
		});
	} else {
		if (_keepAliveAssertion) {
			@try {
				SEL invSel = sel_registerName("invalidate");
				if ([_keepAliveAssertion respondsToSelector:invSel]) {
					((void (*)(id, SEL))objc_msgSend)(_keepAliveAssertion, invSel);
				}
			} @catch (NSException *ex) { (void)ex; }
			_keepAliveAssertion = nil;
		}
		if (_scene) {
			[self applySceneFrame:restore.size restoreMode:YES];
		}
		if (_presenter) {
			@try {
				SEL deactSel = sel_registerName("deactivate");
				if ([_presenter respondsToSelector:deactSel]) {
					((void (*)(id, SEL))objc_msgSend)(_presenter, deactSel);
				}
			} @catch (NSException *ex) { (void)ex; }
		}
		[self openAppViaWorkspace:bid];
	}
	hk_freeform_log(@"Prepared fullscreen handoff for %@ (%.0fx%.0f, hc=%d, sec=%d)",
	    bid, restore.size.width, restore.size.height,
	    [self isSceneHostingFallback] ? 1 : 0, wasSecondary ? 1 : 0);
}

- (void)promoteToFullscreen
{
	NSString *bid = [_bundleID copy];
	CGRect restore = _hadOriginalFrame ? _savedOriginalFrame : UIScreen.mainScreen.bounds;
	[self detachSceneObserver];
	if (_scene && !_createdOwnScene) {
		[self applySceneFrame:restore.size restoreMode:YES];
	}
	[self invalidateBackgrounding:NO];
	[self openAppViaWorkspace:bid];
	hk_freeform_log(@"Promoted %@ back to fullscreen (%.0fx%.0f)", bid, restore.size.width, restore.size.height);
}

- (BOOL)isSuspended
{
	return _suspended;
}

- (void)setSceneSuspended:(BOOL)suspended deepBackground:(BOOL)deepBackground
{
	if (_invalidated) return;
	if (!_scene && !_hostingController) return;
	if (suspended == _suspended && (!suspended || deepBackground == _deepBackgrounded)) {
		return;
	}
	_suspended = suspended;
	_deepBackgrounded = suspended ? deepBackground : NO;
	_applyingSettings = YES;
	@try {
		id targetScene = _scene;
		if (!targetScene && _hostingController) {
			id hcScene = ff_msg0(_hostingController, "scene");
			if (hcScene) targetScene = hcScene;
		}
		if (targetScene) {
			if (!suspended) {
				if (!_keepAliveAssertion && _scene) {
					[self acquireKeepAliveForScene:_scene];
				}
				[self applySceneFrame:_targetLogicalSize restoreMode:NO];
			} else {
				SEL updSel = sel_registerName("updateSettingsWithBlock:");
				if ([targetScene respondsToSelector:updSel]) {
					BOOL wantFg = !deepBackground;
					void (^blk)(id) = ^(id s) {
						SEL fgSel = sel_registerName("setForeground:");
						if ([s respondsToSelector:fgSel]) {
							((void (*)(id, SEL, BOOL))objc_msgSend)(s, fgSel, wantFg);
						}
						SEL occSel = sel_registerName("setOccluded:");
						if ([s respondsToSelector:occSel]) {
							((void (*)(id, SEL, BOOL))objc_msgSend)(s, occSel, YES);
						}
					};
					((void (*)(id, SEL, id))objc_msgSend)(targetScene, updSel, blk);
				}
			}
		} else if (_hostingController) {
			SEL actSel = sel_registerName("setActivationState:");
			if ([_hostingController respondsToSelector:actSel]) {
				/* Best-effort suspend for _UISceneHostingController fallback (0=unhosted/bg, 2=active) */
				NSInteger st = suspended ? 0 : 2;
				((void (*)(id, SEL, NSInteger))objc_msgSend)(_hostingController, actSel, st);
			}
		}
		if (suspended) {
			[self releaseKeyboardFocus];
			if (_presenter && [_presenter respondsToSelector:sel_registerName("deactivate")]) {
				((void (*)(id, SEL))objc_msgSend)(_presenter, sel_registerName("deactivate"));
			}
			if (_keepAliveAssertion && [_keepAliveAssertion respondsToSelector:sel_registerName("invalidate")]) {
				((void (*)(id, SEL))objc_msgSend)(_keepAliveAssertion, sel_registerName("invalidate"));
				_keepAliveAssertion = nil;
			}
			hk_freeform_log(@"scene suspended %@ (deepBg=%d hc=%d)", _bundleID, deepBackground ? 1 : 0, (_scene == nil) ? 1 : 0);
		} else {
			if (_presenter && [_presenter respondsToSelector:sel_registerName("activate")]) {
				((void (*)(id, SEL))objc_msgSend)(_presenter, sel_registerName("activate"));
			}
			hk_freeform_log(@"scene resumed %@", _bundleID);
		}
	} @catch (NSException *ex) {
		hk_freeform_log(@"setSceneSuspended exception for %@: %@", _bundleID, ex.reason);
	}
	_applyingSettings = NO;
}

- (void)ensureLiveAndActive
{
	if (_invalidated || _suspended) return;
	if (_scene) {
		if (!_keepAliveAssertion) {
			[self acquireKeepAliveForScene:_scene];
		}
		[self applySceneFrame:_targetLogicalSize restoreMode:NO];
	} else if (_hostingController) {
		SEL actSel = sel_registerName("setActivationState:");
		if ([_hostingController respondsToSelector:actSel]) {
			((void (*)(id, SEL, NSInteger))objc_msgSend)(_hostingController, actSel, 2);
		}
	}
	if (_presenter && [_presenter respondsToSelector:sel_registerName("activate")]) {
		((void (*)(id, SEL))objc_msgSend)(_presenter, sel_registerName("activate"));
	}
}

- (void)invalidate
{
	[self invalidateBackgrounding:YES];
}

- (void)invalidateBackgrounding:(BOOL)shouldBackground
{
	if (_invalidated) return;
	_invalidated = YES;

	[self detachSceneObserver];
	[self releaseKeyboardFocus];

	/* r95: when closing an existing FBScene (not promoting to fullscreen), put it back in the
	 * background (foreground=NO, occluded=YES) and restore original frame/safeArea so audio/video stops. */
	if (shouldBackground && _scene && !_createdOwnScene) {
		@try {
			CGRect restore = _hadOriginalFrame ? _savedOriginalFrame : UIScreen.mainScreen.bounds;
			SEL updSel = sel_registerName("updateSettingsWithBlock:");
			if ([_scene respondsToSelector:updSel]) {
				void (^blk)(id) = ^(id s) {
					SEL frameSel = sel_registerName("setFrame:");
					if ([s respondsToSelector:frameSel]) {
						((void (*)(id, SEL, CGRect))objc_msgSend)(s, frameSel, restore);
					}
					SEL fgSel = sel_registerName("setForeground:");
					if ([s respondsToSelector:fgSel]) {
						((void (*)(id, SEL, BOOL))objc_msgSend)(s, fgSel, NO);
					}
					SEL occSel = sel_registerName("setOccluded:");
					if ([s respondsToSelector:occSel]) {
						((void (*)(id, SEL, BOOL))objc_msgSend)(s, occSel, YES);
					}
					SEL safeSel = sel_registerName("setSafeAreaInsetsPortrait:");
					if (_hadOriginalSafeArea && [s respondsToSelector:safeSel]) {
						((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(s, safeSel, _savedOriginalSafeArea);
					}
					SEL sbDisSel = sel_registerName("setStatusBarDisabled:");
					if ([s respondsToSelector:sbDisSel]) {
						BOOL origDis = _hadOriginalStatusBarDisabled ? _savedOriginalStatusBarDisabled : NO;
						((void (*)(id, SEL, BOOL))objc_msgSend)(s, sbDisSel, origDis);
					}
					SEL periphSel = sel_registerName("setPeripheryInsets:");
					if (_hadOriginalPeriphery && [s respondsToSelector:periphSel]) {
						((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(s, periphSel, _savedOriginalPeriphery);
					}
					SEL avoidSel = sel_registerName("setStatusBarAvoidanceFrame:");
					if (_hadOriginalAvoidance && [s respondsToSelector:avoidSel]) {
						((void (*)(id, SEL, CGRect))objc_msgSend)(s, avoidSel, _savedOriginalAvoidance);
					}
					SEL enhWinSel = sel_registerName("setEnhancedWindowingEnabled:");
					if ([s respondsToSelector:enhWinSel]) {
						((void (*)(id, SEL, BOOL))objc_msgSend)(s, enhWinSel, NO);
					}
				};
				((void (*)(id, SEL, id))objc_msgSend)(_scene, updSel, blk);
				hk_freeform_log(@"Backgrounded closed FBScene for %@ (restore %.0fx%.0f)",
				    _bundleID, restore.size.width, restore.size.height);
			}
		} @catch (NSException *ex) {
			hk_freeform_log(@"backgroundScene exception for %@: %@", _bundleID, ex.reason);
		}
	}

	if (_presenter) {
		@try {
			SEL deactSel = sel_registerName("deactivate");
			if ([_presenter respondsToSelector:deactSel]) {
				((void (*)(id, SEL))objc_msgSend)(_presenter, deactSel);
			}
			SEL invSel = sel_registerName("invalidate");
			if ([_presenter respondsToSelector:invSel]) {
				((void (*)(id, SEL))objc_msgSend)(_presenter, invSel);
			}
		} @catch (NSException *ex) {
			(void)ex;
		}
		_presenter = nil;
	}

	if (_createdOwnScene && _scene) {
		@try {
			Class mgrCls = objc_getClass("FBSceneManager");
			id mgr = ff_msg0(mgrCls, "sharedInstance");
			NSString *ident = ff_msg0(_scene, "identifier");
			SEL destroySel = sel_registerName("destroyScene:withTransitionContext:");
			if (mgr && ident && [mgr respondsToSelector:destroySel]) {
				((void (*)(id, SEL, id, id))objc_msgSend)(mgr, destroySel, ident, nil);
			}
		} @catch (NSException *ex) {
			(void)ex;
		}
	}

	for (id assertion in @[ _keepAliveAssertion ?: NSNull.null, _launchAssertion ?: NSNull.null ]) {
		if (assertion == NSNull.null) continue;
		@try {
			SEL invSel = sel_registerName("invalidate");
			if ([assertion respondsToSelector:invSel]) {
				((void (*)(id, SEL))objc_msgSend)(assertion, invSel);
			}
		} @catch (NSException *ex) {
			(void)ex;
		}
	}
	_keepAliveAssertion = nil;
	_launchAssertion = nil;

	[_presentationView removeFromSuperview];
	_presentationView = nil;
	if (_hostingController) {
		@try {
			SEL invSel = sel_registerName("invalidate");
			if ([_hostingController respondsToSelector:invSel]) {
				((void (*)(id, SEL))objc_msgSend)(_hostingController, invSel);
			}
		} @catch (NSException *ex) {
			(void)ex;
		}
		_hostingController = nil;
	}
	_scene = nil;
	_isHostingLiveScene = NO;
}
@end
