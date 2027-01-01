/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_window.h -- Flyme-style floating window chrome, drag/resize gestures,
 * edge Mini-Dock collapse/restore, and keyboard avoidance.
 */
#pragma once

#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, HKFFWindowMode) {
	HKFFWindowModeClosed     = 0,
	HKFFWindowModeNormal     = 1, /* Full interactive floating window */
	HKFFWindowModeHanging    = 2, /* Mini hanging watch window (live or snapshot-frozen, draggable) */
	HKFFWindowModeEdgeHidden = 3, /* Hidden inside unified EdgeHidden ear / capsule drawer */
};

/* r102: origin anchor for symmetric "return where it came from" close animation. */
typedef NS_ENUM(NSInteger, HKFFOriginType) {
	HKFFOriginCorner = 0, /* Bottom-left / bottom-right corner */
	HKFFOriginTop    = 1, /* Top notification banner */
	HKFFOriginEdge   = 2, /* Side hanging/edge-hidden ear */
};

@class HKFreeformWindowController;

@protocol HKFreeformWindowHostDelegate <NSObject>
- (UIWindowScene *)freeformActiveWindowScene;
- (void)freeformFireHapticSelection:(BOOL)strong;
- (void)freeformWindowDidDismiss;
@optional
- (void)freeformWindowControllerDidDismiss:(HKFreeformWindowController *)ctrl;
- (void)freeformWindowController:(HKFreeformWindowController *)ctrl didChangeMode:(HKFFWindowMode)newMode fromMode:(HKFFWindowMode)oldMode;
- (void)freeformWindowControllerDidRequestFocus:(HKFreeformWindowController *)ctrl;
- (void)freeformWindowControllerDidRequestCloseAll:(HKFreeformWindowController *)ctrl;
- (void)freeformWindowController:(HKFreeformWindowController *)ctrl didStartInteracting:(BOOL)interacting;
- (void)freeformWindowController:(HKFreeformWindowController *)ctrl didUpdateEdgePosition:(BOOL)right yRatio:(CGFloat)yRatio;
- (CGRect)freeformWindowController:(HKFreeformWindowController *)ctrl suggestedHangingFrameForRight:(BOOL)right yRatio:(CGFloat)yRatio cardSize:(CGSize)sz;
- (BOOL)freeformWindowControllerCanLiveRender:(HKFreeformWindowController *)ctrl;
- (NSUInteger)freeformWindowControllerTotalCount;
@end

@interface HKFreeformWindowController : NSObject
@property (nonatomic, weak) id<HKFreeformWindowHostDelegate> delegate;
@property (nonatomic, copy, readonly) NSString *activeBundleID;
@property (nonatomic, copy, readonly) NSString *displayName;
@property (nonatomic, assign, readonly) BOOL isVisible;
@property (nonatomic, assign, readonly) HKFFWindowMode mode;
@property (nonatomic, assign, readonly) BOOL dockOnRight;
@property (nonatomic, assign, readonly) CGFloat dockYRatio;
@property (nonatomic, assign, readonly) CGFloat hangYRatio;
@property (nonatomic, assign, readonly) CGRect currentCardFrame;
@property (nonatomic, assign, readonly) BOOL isInteracting;
@property (nonatomic, assign, readonly) BOOL isSnapshotFrozen;
@property (nonatomic, assign) CFAbsoluteTime lastFocusedAt;
@property (nonatomic, assign) BOOL managedMultiMode;

- (instancetype)initManaged;
- (void)applyPrefs:(NSDictionary *)prefs;
- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight;
- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight initialFrame:(CGRect)frame;
- (void)openBundleID:(NSString *)bundleID originType:(HKFFOriginType)origin fromRightCorner:(BOOL)fromRight initialFrame:(CGRect)frame;
- (CGRect)defaultCardFrameForScreen:(CGSize)scr;
- (void)setWindowLevel:(CGFloat)level;
- (void)orderWindowFrontWithoutMakingKey;
- (void)setManagedFocused:(BOOL)focused;
- (void)setTemporarilyHidden:(BOOL)hidden;
- (void)setExternalHidden:(BOOL)hidden suspendScene:(BOOL)suspend;
- (void)applyExternalKeyboardTop:(CGFloat)top isFocusedNormal:(BOOL)isFocusedNormal;
- (void)setHangingSnapshotFrozen:(BOOL)frozen;
- (void)enterHangingOnRight:(BOOL)right atYRatio:(CGFloat)yRatio;
- (void)enterEdgeHiddenOnRight:(BOOL)right atYRatio:(CGFloat)yRatio;
- (void)restoreFromHangingToNormal;
- (void)pulseFocusHighlight;
- (UIImage *)capturePreviewThumbnail;
- (void)detachForFullscreenTakeover;
- (void)dismissAnimated:(BOOL)animated;
@end
