/* SPDX-License-Identifier: MIT */
/*
 * recordings_vc.h -- Voice Recordings viewer/player inside Settings > Xiaomi > Accessibility.
 */
#pragma once
#import <UIKit/UIKit.h>

@interface HKRecordingsController : UITableViewController
- (instancetype)initWithChinese:(BOOL)zh;
@end
