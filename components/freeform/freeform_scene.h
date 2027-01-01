/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_scene.h -- FrontBoard FBScene / UIScenePresenter hosting,
 * headless RBSLaunchRequest startup, FBSceneObserver keep-foreground guard,
 * RunningBoard keep-alive assertion, and keyboard focus deferring engine.
 */
#pragma once

#import <UIKit/UIKit.h>

void hk_freeform_log(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

@interface HKFreeformSceneSession : NSObject
@property (nonatomic, copy, readonly) NSString *bundleID;
@property (nonatomic, copy, readonly) NSString *displayName;
@property (nonatomic, strong, readonly) UIView *presentationView;
@property (nonatomic, strong, readonly) UIViewController *hostedViewController;
@property (nonatomic, assign, readonly) BOOL isSceneHostingFallback;
@property (nonatomic, assign, readonly) BOOL isHostingLiveScene;
@property (nonatomic, assign, readonly) BOOL isSuspended;
@property (nonatomic, assign, readonly) CGSize targetLogicalSize;
@property (nonatomic, copy, readonly) NSString *statusText;
@property (nonatomic, copy) void (^onSceneInvalidated)(void);

- (instancetype)initWithBundleID:(NSString *)bundleID;

/* Attaches to existing, headless-launched, or newly created app FBScene. */
- (void)attachWithLogicalSize:(CGSize)logicalSize completion:(void (^)(BOOL live, NSString *status))completion;

/* Updates FBScene logical frame when user resizes the floating window. */
- (void)updateLogicalSize:(CGSize)logicalSize;

/* Routes HID keyboard focus to/from the hosted FBScene. */
- (BOOL)hasKeyboardFocus;
- (void)acquireKeyboardFocus;
- (void)releaseKeyboardFocus;
- (void)dismissKeyboardForScene;

/* r97: occlusion & suspend control for EdgeHidden zero-heat parking. */
- (void)setSceneSuspended:(BOOL)suspended deepBackground:(BOOL)deepBackground;
- (void)ensureLiveAndActive;

/* Detaches floating window shell cleanly when user opens this app fullscreen. */
- (void)invalidateBackgrounding:(BOOL)shouldBackground;

/* Restores full-screen frame, releases presenter, and brings app to foreground in SpringBoard. */
- (void)promoteToFullscreen;

/* Tears down presenter, observer, assertion, and keyboard deferring rule cleanly. */
- (void)invalidate;
- (void)invalidateBackgrounding:(BOOL)shouldBackground;
- (void)prepareFullscreenHandoff;
@end
