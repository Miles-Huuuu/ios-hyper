/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_probe.m -- Phase 0 read-only iOS 27 FrontBoard/SpringBoard runtime probe.
 *
 * Strictly zero PrivateFrameworks static linkage (NSClassFromString + objc_msgSend only).
 * Safe to invoke inside SpringBoard at any time; writes structured findings to
 * /var/mobile/tmp/hakios-freeform-probe.log for inspection via Settings or SSH.
 */
#import "freeform_probe.h"
#import "freeform_shared.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static void
probe_check_class(NSMutableString *out, const char *clsName, NSArray<NSString *> *classSels, NSArray<NSString *> *instSels)
{
	Class cls = objc_getClass(clsName);
	if (cls == Nil) {
		[out appendFormat:@"[MISS] %s\n", clsName];
		return;
	}
	Class superCls = class_getSuperclass(cls);
	[out appendFormat:@"[ OK ] %s (super: %s)\n", clsName, superCls ? class_getName(superCls) : "nil"];

	for (NSString *selName in classSels) {
		SEL s = sel_registerName(selName.UTF8String);
		BOOL has = [cls respondsToSelector:s];
		[out appendFormat:@"       + %-50s : %s\n", selName.UTF8String, has ? "YES" : "no"];
	}
	for (NSString *selName in instSels) {
		SEL s = sel_registerName(selName.UTF8String);
		BOOL has = [cls instancesRespondToSelector:s];
		[out appendFormat:@"       - %-50s : %s\n", selName.UTF8String, has ? "YES" : "no"];
	}
}

static void
probe_scan_methods(NSMutableString *out, const char *clsName, NSArray<NSString *> *keywords, NSUInteger limit)
{
	Class cls = objc_getClass(clsName);
	if (cls == Nil) {
		return;
	}
	unsigned int count = 0;
	Method *methods = class_copyMethodList(cls, &count);
	if (methods == NULL) {
		return;
	}
	NSMutableArray<NSString *> *hits = [NSMutableArray array];
	for (unsigned int i = 0; i < count; i++) {
		NSString *name = NSStringFromSelector(method_getName(methods[i]));
		NSString *lower = name.lowercaseString;
		for (NSString *kw in keywords) {
			if ([lower containsString:kw]) {
				[hits addObject:name];
				break;
			}
		}
	}
	free(methods);
	/* r115 cross-review: class_copyMethodList() only returns instance methods; the
	 * switcher work needs the "+" factory signatures of SBAppLayout / SBDisplayItem. */
	unsigned int ccount = 0;
	Method *cmethods = class_copyMethodList(object_getClass((id)cls), &ccount);
	NSMutableArray<NSString *> *classHits = [NSMutableArray array];
	if (cmethods != NULL) {
		for (unsigned int i = 0; i < ccount; i++) {
			NSString *name = NSStringFromSelector(method_getName(cmethods[i]));
			NSString *lower = name.lowercaseString;
			for (NSString *kw in keywords) {
				if ([lower containsString:kw]) { [classHits addObject:name]; break; }
			}
		}
		free(cmethods);
	}
	if (classHits.count > 0) {
		[classHits sortUsingSelector:@selector(compare:)];
		[out appendFormat:@"       matched class methods (+) on %s (%lu total):\n", clsName, (unsigned long)classHits.count];
		NSUInteger cshown = 0;
		for (NSString *h in classHits) {
			if (cshown++ >= limit) {
				[out appendFormat:@"         ... (+%lu more)\n", (unsigned long)(classHits.count - limit)];
				break;
			}
			[out appendFormat:@"         + %@\n", h];
		}
	}
	if (hits.count == 0) {
		return;
	}
	[hits sortUsingSelector:@selector(compare:)];
	[out appendFormat:@"       matched methods on %s (%lu total):\n", clsName, (unsigned long)hits.count];
	NSUInteger shown = 0;
	for (NSString *h in hits) {
		if (shown++ >= limit) {
			[out appendFormat:@"         ... (+%lu more)\n", (unsigned long)(hits.count - limit)];
			break;
		}
		[out appendFormat:@"         - %@\n", h];
	}
}

NSString *
hk_freeform_run_runtime_probe(void)
{
	NSMutableString *out = [NSMutableString string];
	NSDateFormatter *fmt = [NSDateFormatter new];
	fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
	[out appendFormat:@"=== Hyper-IOS Freeform Phase 0 Runtime Probe ===\n"];
	[out appendFormat:@"Time: %@ | PID: %d | Process: %s\n",
	    [fmt stringFromDate:[NSDate date]], (int)getpid(), getprogname() ?: "?"];
	[out appendFormat:@"iOS: %@ | Screen: %.0fx%.0f @%.0fx\n\n",
	    UIDevice.currentDevice.systemVersion ?: @"?",
	    UIScreen.mainScreen.bounds.size.width,
	    UIScreen.mainScreen.bounds.size.height,
	    UIScreen.mainScreen.scale];

	@try {
		[out appendString:@"--- 1. FrontBoard Scene Core ---\n"];
		probe_check_class(out, "FBSceneManager",
		    @[ @"sharedInstance" ],
		    @[ @"scenes", @"sceneWithIdentifier:", @"sceneWithIdentityToken:",
		       @"createSceneWithDefinition:initialParameters:",
		       @"createSceneWithIdentifier:parameters:clientProvider:transitionContext:",
		       @"destroyScene:withTransitionContext:" ]);
		probe_scan_methods(out, "FBSceneManager", @[ @"createscene", @"scene" ], 18);

		probe_check_class(out, "FBScene",
		    @[],
		    @[ @"identifier", @"identityToken", @"definition", @"settings", @"clientSettings",
		       @"clientProcess", @"uiPresentationManager", @"addObserver:", @"removeObserver:",
		       @"updateSettingsWithBlock:", @"updateSettingsWithTransitionBlock:",
		       @"updateSettings:withTransitionContext:", @"performUpdate:" ]);
		probe_scan_methods(out, "FBScene", @[ @"update", @"present", @"activate", @"invalidate", @"observer" ], 18);

		probe_check_class(out, "FBSMutableSceneDefinition",
		    @[ @"definition" ],
		    @[ @"setIdentity:", @"setClientIdentity:", @"setSpecification:" ]);
		probe_check_class(out, "FBSSceneIdentity",
		    @[ @"identityForIdentifier:", @"identityForIdentifier:workspaceIdentifier:" ],
		    @[]);
		probe_check_class(out, "FBSSceneClientIdentity",
		    @[ @"identityForProcessIdentity:", @"identityForBundleID:", @"localIdentity" ],
		    @[]);
		probe_check_class(out, "FBSSceneParameters",
		    @[ @"parametersForSpecification:" ],
		    @[ @"setSettings:", @"updateSettingsWithBlock:" ]);
		probe_check_class(out, "UIApplicationSceneSpecification",
		    @[ @"specification" ],
		    @[]);
		probe_check_class(out, "UIMutableApplicationSceneSettings",
		    @[],
		    @[ @"setFrame:", @"setForeground:", @"setOccluded:", @"setInterfaceOrientation:",
		       @"setLevel:", @"setDisplayConfiguration:", @"setSafeAreaInsetsPortrait:",
		       @"setStatusBarAvoidanceFrame:", @"setDeviceOrientation:",
		       @"setDeactivationReasons:", @"setInterruptionPolicy:" ]);

		[out appendString:@"\n--- 2. Scene Presentation & Hosting ---\n"];
		probe_check_class(out, "UIScenePresentationManager",
		    @[],
		    @[ @"createPresenterWithIdentifier:", @"createPresenterWithIdentifier:priority:",
		       @"modifyDefaultPresentationContext:" ]);
		probe_check_class(out, "_UIScenePresenter",
		    @[],
		    @[ @"activate", @"deactivate", @"invalidate", @"presentationView",
		       @"modifyPresentationContext:", @"isActive", @"isHosting" ]);
		probe_check_class(out, "UIMutableScenePresentationContext",
		    @[],
		    @[ @"setAppearanceStyle:", @"setClippingDisabled:", @"setPresentedLayerTypes:",
		       @"setHostTransformer:", @"setBackgroundColorWhileHosting:" ]);
		probe_check_class(out, "_UISceneHostingController",
		    @[],
		    @[ @"initWithProcessIdentity:sceneSpecification:", @"sceneViewController", @"activationState" ]);
		probe_scan_methods(out, "_UISceneHostingController", @[ @"init", @"scene", @"activate", @"invalidate" ], 20);
		probe_check_class(out, "SBSceneManagerCoordinator",
		    @[ @"sharedInstance" ],
		    @[ @"mainDisplaySceneManager", @"sceneManagerForDisplayIdentity:" ]);
		probe_scan_methods(out, "SBSceneManagerCoordinator", @[ @"scene", @"manager", @"display" ], 20);
		probe_check_class(out, "SBMainDisplaySceneManager",
		    @[ @"sharedInstance" ],
		    @[ @"fetchOrCreateApplicationSceneHandleForRequest:" ]);

		[out appendString:@"\n--- 3. SpringBoard App, Workspace & Headless Launch ---\n"];
		probe_check_class(out, "SBApplicationController",
		    @[ @"sharedInstance" ],
		    @[ @"allInstalledApplications", @"runningApplications", @"applicationWithBundleIdentifier:" ]);
		probe_check_class(out, "SBApplication",
		    @[],
		    @[ @"bundleIdentifier", @"displayName", @"processState", @"info" ]);
		probe_check_class(out, "SBDeviceApplicationSceneHandle",
		    @[],
		    @[ @"scene", @"sceneIfExists", @"application",
		       @"newSceneViewWithReferenceSize:contentOrientation:containerOrientation:hostRequester:" ]);
		probe_check_class(out, "SBApplicationSceneHandleRequest",
		    @[ @"defaultRequestForApplication:sceneIdentity:displayIdentity:" ],
		    @[]);
		probe_check_class(out, "SBMainWorkspace",
		    @[ @"sharedInstance" ],
		    @[ @"isMedusaEnabled", @"currentTransaction",
		       @"requestTransitionWithOptions:displayConfiguration:builder:validator:" ]);
		probe_check_class(out, "SBUIController",
		    @[ @"sharedInstance", @"sharedInstanceIfExists" ],
		    @[ @"clickedMenuButton", @"handleHomeButtonSinglePressUp" ]);
		probe_check_class(out, "FBProcessManager",
		    @[ @"sharedInstance" ],
		    @[ @"applicationProcessesForBundleIdentifier:", @"processesForBundleIdentifier:",
		       @"processForPID:", @"createApplicationProcessForBundleID:" ]);
		probe_check_class(out, "FBDisplayManager",
		    @[ @"mainConfiguration", @"mainIdentity", @"sharedInstance" ],
		    @[]);
		probe_check_class(out, "RBSLaunchContext",
		    @[ @"contextWithIdentity:" ],
		    @[ @"setExplanation:", @"setAttributes:" ]);
		probe_check_class(out, "RBSLaunchRequest",
		    @[],
		    @[ @"initWithContext:", @"execute:assertion:error:", @"execute:" ]);

		/* r116: evidence for App Switcher (recent app layouts) registration.
		 * The runtime registrar resolves these dynamically; this probe records the
		 * real iOS 27 signatures so the next pass can replace the guarded path
		 * with an exact, verified call instead of a best-effort one. */
		[out appendString:@"\n--- 3b. Switcher Recent App Layouts (r116 registration) ---\n"];
		probe_check_class(out, "SBRecentAppLayouts",
		    @[ @"sharedInstance", @"sharedInstanceIfExists" ],
		    @[ @"recentAppLayouts", @"addAppLayout:", @"removeAppLayout:", @"appLayouts" ]);
		probe_check_class(out, "SBAppLayout",
		    @[ @"appLayoutWithDisplayItem:", @"appLayoutWithBundleIdentifier:" ],
		    @[ @"bundleIdentifier", @"displayItems", @"initWithDisplayItem:" ]);
		probe_check_class(out, "SBDisplayItem",
		    @[ @"displayItemWithBundleIdentifier:uniqueIdentifier:", @"displayItemWithBundleIdentifier:" ],
		    @[]);
		probe_check_class(out, "SBMainSwitcherViewController",
		    @[ @"sharedInstance", @"sharedInstanceIfExists" ],
		    @[ @"recentAppLayouts" ]);
		probe_scan_methods(out, "SBRecentAppLayouts", @[ @"layout", @"add", @"insert", @"remove", @"recent" ], 30);
		probe_scan_methods(out, "SBAppLayout", @[ @"init", @"layout", @"displayitem", @"bundle" ], 30);
		probe_scan_methods(out, "SBMainSwitcherViewController", @[ @"recent", @"layout" ], 20);
		probe_check_class(out, "SBMainSwitcherControllerCoordinator",
		    @[ @"sharedInstance", @"sharedInstanceIfExists" ],
		    @[ @"recentAppLayouts", @"mainSwitcherControllerCoordinator" ]);
		probe_scan_methods(out, "SBMainSwitcherControllerCoordinator", @[ @"recent", @"layout", @"add" ], 25);
		probe_scan_methods(out, "SBDisplayItem", @[ @"displayitem", @"bundle", @"unique" ], 25);

		[out appendString:@"\n--- 4. RunningBoard Keep-Alive & Keyboard Focus ---\n"];
		probe_check_class(out, "RBSProcessIdentity",
		    @[ @"identityForEmbeddedApplicationIdentifier:", @"identityForApplicationJobLabel:" ],
		    @[]);
		probe_check_class(out, "RBSTarget",
		    @[ @"targetWithProcessIdentity:", @"targetWithPid:" ],
		    @[]);
		probe_check_class(out, "RBSDomainAttribute",
		    @[ @"attributeWithDomain:name:" ],
		    @[]);
		probe_check_class(out, "RBSAssertion",
		    @[],
		    @[ @"initWithExplanation:target:attributes:", @"acquireWithError:", @"invalidate" ]);
		probe_check_class(out, "BKSHIDEventDeliveryManager",
		    @[ @"sharedInstance" ],
		    @[ @"deferEventsMatchingPredicate:toTarget:withReason:" ]);
		probe_check_class(out, "BKSHIDEventDeferringPredicate", @[], @[ @"setEnvironment:", @"setDisplay:", @"setToken:" ]);
		probe_check_class(out, "BKSHIDEventDeferringTarget", @[], @[ @"setPid:", @"setToken:" ]);
		probe_check_class(out, "BKSHIDEventDeferringEnvironment", @[ @"keyboardFocusEnvironment" ], @[]);
		probe_check_class(out, "BKSHIDEventDeferringToken", @[ @"tokenForString:" ], @[]);
		probe_check_class(out, "_UIKeyboardArbiterClientInputUIHost", @[], @[]);
		probe_check_class(out, "UIKeyboardArbiterManager", @[ @"sharedArbiterManager" ], @[]);

		[out appendString:@"\n--- 6. Notification Banner & TransitionContext Probe (r97 Phase 2 prep) ---\n"];
		probe_check_class(out, "NCNotificationDispatcher",
		    @[ @"sharedInstance" ],
		    @[ @"postNotificationWithRequest:",
		       @"destination:executeAction:forNotificationRequest:requestAuthentication:withParameters:completion:",
		       @"delegate", @"alertingController" ]);
		probe_check_class(out, "SBNotificationBannerDestination",
		    @[],
		    @[ @"notificationViewController:requestPermissionToExecuteAction:withParameters:completion:",
		       @"executeAction:forNotificationRequest:withParameters:completion:",
		       @"presentNotificationRequest:forCoalescedNotification:",
		       @"_dismissPresentedBannerAnimated:reason:forceIfSticky:",
		       @"dismissNotificationRequest:",
		       @"isPresentingBannerInLongLook" ]);
		probe_check_class(out, "NCNotificationShortLookViewController",
		    @[],
		    @[ @"_executeDefaultAction:", @"notificationRequest", @"delegate" ]);
		probe_check_class(out, "NCNotificationRequest",
		    @[],
		    @[ @"sectionIdentifier", @"topLevelSectionIdentifier", @"defaultAction",
		       @"userNotification", @"bulletin", @"options" ]);
		probe_check_class(out, "NCNotificationAction",
		    @[],
		    @[ @"actionRunner", @"launchURL", @"launchBundleID", @"behavior", @"activationMode" ]);
		probe_check_class(out, "SBWorkspaceApplicationSceneTransitionContext",
		    @[],
		    @[ @"applicationContext", @"applicationSceneEntities" ]);
		probe_check_class(out, "SBDeviceApplicationSceneEntity",
		    @[],
		    @[ @"actions", @"setActions:", @"sceneHandle" ]);
		probe_check_class(out, "FBSSceneTransitionContext",
		    @[],
		    @[ @"actions", @"setActions:" ]);
		probe_check_class(out, "UINotificationResponseAction",
		    @[],
		    @[ @"response", @"actionIdentifier" ]);
		probe_check_class(out, "SBControlCenterController",
		    @[ @"sharedInstance", @"sharedInstanceIfExists" ],
		    @[ @"isVisible", @"isPresented" ]);
		probe_check_class(out, "CSCoverSheetViewController", @[], @[ @"isVisible" ]);
		probe_check_class(out, "SBSystemApertureController",
		    @[ @"sharedInstance", @"sharedInstanceIfExists" ], @[]);

		[out appendString:@"\n--- 5. Live FBScene Snapshot ---\n"];
		Class fbMgrCls = objc_getClass("FBSceneManager");
		id mgr = (fbMgrCls && [fbMgrCls respondsToSelector:sel_registerName("sharedInstance")])
		    ? ((id (*)(id, SEL))objc_msgSend)(fbMgrCls, sel_registerName("sharedInstance")) : nil;
		if (mgr && [mgr respondsToSelector:sel_registerName("scenes")]) {
			NSSet *scenes = ((id (*)(id, SEL))objc_msgSend)(mgr, sel_registerName("scenes"));
			[out appendFormat:@"Active FBScene count: %lu\n", (unsigned long)scenes.count];
			NSUInteger idx = 0;
			for (id sc in scenes) {
				if (idx++ >= 24) {
					[out appendString:@"  ... (truncated at 24 scenes)\n"];
					break;
				}
				NSString *ident = [sc respondsToSelector:sel_registerName("identifier")]
				    ? ((id (*)(id, SEL))objc_msgSend)(sc, sel_registerName("identifier")) : @"?";
				id settings = [sc respondsToSelector:sel_registerName("settings")]
				    ? ((id (*)(id, SEL))objc_msgSend)(sc, sel_registerName("settings")) : nil;
				BOOL fg = (settings && [settings respondsToSelector:sel_registerName("isForeground")])
				    ? ((BOOL (*)(id, SEL))objc_msgSend)(settings, sel_registerName("isForeground")) : NO;
				CGRect fr = (settings && [settings respondsToSelector:sel_registerName("frame")])
				    ? ((CGRect (*)(id, SEL))objc_msgSend)(settings, sel_registerName("frame")) : CGRectZero;
				id pm = [sc respondsToSelector:sel_registerName("uiPresentationManager")]
				    ? ((id (*)(id, SEL))objc_msgSend)(sc, sel_registerName("uiPresentationManager")) : nil;
				[out appendFormat:@"  [%lu] id=%@ fg=%d %.0fx%.0f pm=%s\n",
				    (unsigned long)idx, ident, fg ? 1 : 0, fr.size.width, fr.size.height,
				    pm ? object_getClassName(pm) : "nil"];
			}
		} else {
			[out appendString:@"FBSceneManager.sharedInstance unavailable\n"];
		}

		[out appendString:@"\n--- 6. Window Levels Snapshot ---\n"];
		for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
			if (![sc isKindOfClass:[UIWindowScene class]]) continue;
			UIWindowScene *ws = (UIWindowScene *)sc;
			for (UIWindow *w in ws.windows) {
				NSString *cn = NSStringFromClass(w.class);
				if ([cn containsString:@"ControlCenter"] || [cn containsString:@"CoverSheet"] ||
				    [cn containsString:@"Banner"] || [cn containsString:@"StatusBar"] ||
				    [cn containsString:@"SystemAperture"] || [cn containsString:@"Spotlight"] ||
				    [cn containsString:@"Keyboard"] || [cn containsString:@"HK"]) {
					[out appendFormat:@"  %@ lvl=%.1f z=%.1f hidden=%d alpha=%.2f\n",
					    cn, (double)w.windowLevel, (double)w.layer.zPosition,
					    w.hidden ? 1 : 0, (double)w.alpha];
				}
			}
		}
		Class ccCls = objc_getClass("SBControlCenterController");
		SEL ccShared = sel_registerName("sharedInstanceIfExists");
		if (ccCls && [ccCls respondsToSelector:ccShared]) {
			id cc = ((id (*)(id, SEL))objc_msgSend)(ccCls, ccShared);
			if (cc) {
				[out appendFormat:@"  SBControlCenterController: vis=%d pres=%d\n",
				    ([cc respondsToSelector:sel_registerName("isVisible")] && ((BOOL (*)(id, SEL))objc_msgSend)(cc, sel_registerName("isVisible"))) ? 1 : 0,
				    ([cc respondsToSelector:sel_registerName("isPresented")] && ((BOOL (*)(id, SEL))objc_msgSend)(cc, sel_registerName("isPresented"))) ? 1 : 0];
				if ([cc respondsToSelector:sel_registerName("viewController")]) {
					id vc = ((id (*)(id, SEL))objc_msgSend)(cc, sel_registerName("viewController"));
					if ([vc isKindOfClass:[UIViewController class]]) {
						UIWindow *cw = ((UIViewController *)vc).view.window;
						if (cw) {
							[out appendFormat:@"  CC vc.view.window=%@ lvl=%.1f z=%.1f hidden=%d\n",
							    NSStringFromClass(cw.class), (double)cw.windowLevel, (double)cw.layer.zPosition, cw.hidden ? 1 : 0];
						}
					}
				}
			}
		}
	} @catch (NSException *ex) {
		[out appendFormat:@"\n[EXCEPTION] %@: %@\n", ex.name, ex.reason];
	}

	/* Ensure /var/mobile/tmp exists and write report with mobile-readable permissions. */
	mkdir("/var/mobile/tmp", 0755);
	NSData *data = [out dataUsingEncoding:NSUTF8StringEncoding];
	int fd = open(HK_FREEFORM_PROBE_LOG.UTF8String, O_WRONLY | O_CREAT | O_TRUNC | O_NOCTTY, 0644);
	if (fd >= 0) {
		if (data.length > 0) {
			(void)write(fd, data.bytes, data.length);
		}
		close(fd);
	}
	return out;
}
