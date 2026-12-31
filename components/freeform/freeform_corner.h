/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_corner.h -- Flyme-style bottom-corner 1/4-ellipse diagonal swipe trigger
 * and radial Fan Dock launcher (SpringBoard overlay).
 */
#pragma once

#import <UIKit/UIKit.h>

@protocol HKFreeformCornerDelegate <NSObject>
- (UIWindowScene *)freeformActiveWindowScene;
- (void)freeformCornerDidSelectBundleID:(NSString *)bundleID fromRightCorner:(BOOL)fromRight;
- (void)freeformCornerDidRequestFloatCurrentAppFromRightCorner:(BOOL)fromRight;
- (void)freeformFireHapticSelection:(BOOL)strong;
@end

@interface HKFreeformCornerManager : NSObject
@property (nonatomic, weak) id<HKFreeformCornerDelegate> delegate;

- (void)applyPrefs:(NSDictionary *)prefs hidden:(BOOL)hidden;
- (void)dismissFanDockAnimated:(BOOL)animated;
- (void)teardown;
@end
