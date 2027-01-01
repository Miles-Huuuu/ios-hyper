/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_manager.h -- Multi-window coordinator for Hyper-IOS Freeform (r97 Phase 1).
 *
 * Owns:
 *   - _controllers / _byBundleID deduplication & LRU pool (default 5, hard cap 6)
 *   - Single _sharedBackdropWin below all floating windows (fixes multi-window tap swallowing)
 *   - Single keyboard observer / 0.25s poll timer (zero idle timers)
 *   - Single focusedController arbitration for BKSHIDEventDeliveryManager
 *   - Z-band allocator (Backdrop -30 < Normal -24..-20 < Hanging -16..-12 < EdgeDrawer -10)
 *   - Hanging 3-slot vertical layout per side + diagonal dual-Normal stagger
 *   - Unified EdgeHidden ear (1 window) / merged capsule + mini-card drawer (>=2 windows)
 *     occupying strictly ONE EdgeBack exclusion slot
 *   - Thermal & memory-pressure auto-freeze (NSProcessInfoThermalState + MEMORYPRESSURE)
 */
#pragma once

#import <UIKit/UIKit.h>
#import "freeform_window.h"

@protocol HKFreeformManagerDelegate <NSObject>
- (UIWindowScene *)freeformActiveWindowScene;
- (void)freeformFireHapticSelection:(BOOL)strong;
- (NSString *)freeformFrontmostBundleID;
@end

@interface HKFreeformWindowManager : NSObject <HKFreeformWindowHostDelegate>
@property (nonatomic, weak) id<HKFreeformManagerDelegate> delegate;
@property (nonatomic, assign, readonly) NSUInteger windowCount;

- (void)applyPrefs:(NSDictionary *)prefs;
- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight;
- (void)openBundleID:(NSString *)bundleID fromTopBanner:(BOOL)fromBanner;
- (void)setSystemLockedOrBlank:(BOOL)locked;
- (void)setControlCenterHidden:(BOOL)hidden;
- (void)setLandscapeHidden:(BOOL)hidden;
- (void)handleFrontmostAppChanged:(NSString *)frontBid;
- (void)handleHomeBarInterrupt;
- (void)reassertNormalForegroundForBundleID:(NSString *)bundleID;
- (void)dismissAllAnimated:(BOOL)animated;
- (void)teardown;
@end
