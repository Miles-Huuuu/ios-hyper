/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_vc.h -- Flyme-style Floating Window settings pane inside Settings > Xiaomi > 小窗.
 */
#pragma once

#import <UIKit/UIKit.h>

@interface HKFreeformPrefsController : UITableViewController
- (instancetype)initWithChinese:(BOOL)zh;
@end
