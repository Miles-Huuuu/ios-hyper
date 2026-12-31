/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_window.h -- Flyme-style floating window chrome, drag/resize gestures,
 * edge Mini-Dock collapse/restore, and keyboard avoidance.
 */
#pragma once

#import <UIKit/UIKit.h>

@protocol HKFreeformWindowHostDelegate <NSObject>
- (UIWindowScene *)freeformActiveWindowScene;
- (void)freeformFireHapticSelection:(BOOL)strong;
- (void)freeformWindowDidDismiss;
@end

@interface HKFreeformWindowController : NSObject
@property (nonatomic, weak) id<HKFreeformWindowHostDelegate> delegate;
@property (nonatomic, copy, readonly) NSString *activeBundleID;
@property (nonatomic, assign, readonly) BOOL isVisible;

- (void)applyPrefs:(NSDictionary *)prefs;
- (void)openBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight;
- (void)setTemporarilyHidden:(BOOL)hidden;
- (void)dismissAnimated:(BOOL)animated;
@end
