/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_shared.h -- Shared preferences, notification names, and defaults for
 * Hyper-IOS Flyme-style Floating Window (Settings > Xiaomi > 小窗).
 *
 * Included by both libhakios-freeform.dylib (SpringBoard) and
 * libhakios-tweakprefs.dylib (Preferences).
 */
#pragma once

#import <Foundation/Foundation.h>

#define HK_FREEFORM_PREFS_PATH      @"/var/mobile/Library/Preferences/com.hakios.freeform.plist"
#define HK_FREEFORM_STATE_PATH      @"/var/mobile/Library/Preferences/com.hakios.freeform.state.plist"
#define HK_FREEFORM_PROBE_LOG       @"/var/mobile/tmp/hakios-freeform-probe.log"
#define HK_FREEFORM_RUNTIME_LOG     @"/var/mobile/tmp/hakios-freeform.log"
#define HK_FREEFORM_DISABLE_FLAG    "/var/jb/.freeform_disabled"
#define HK_FREEFORM_TWEAKS_DISABLE  "/var/jb/.tweaks_disabled"

#define HK_FREEFORM_NOTIFY_RELOAD   "com.hakios.freeform/reload"
#define HK_FREEFORM_NOTIFY_PROBE    "com.hakios.freeform/probe"
#define HK_FREEFORM_NOTIFY_DEMO     "com.hakios.freeform/demo"
#define HK_FREEFORM_NOTIFY_RESET    "com.hakios.freeform/reset"

/* Trigger modes for bottom-corner diagonal swipe */
typedef NS_ENUM(NSInteger, HKFreeformTriggerMode) {
	HKFreeformTriggerFanDock     = 0,  /* Bottom corner swipe opens Flyme Fan Dock */
	HKFreeformTriggerCurrentApp  = 1,  /* Bottom corner swipe floats current foreground app */
	HKFreeformTriggerHybrid      = 2,  /* Fan Dock with quick "Current App" inner action */
};

/* Default floating window scale presets */
typedef NS_ENUM(NSInteger, HKFreeformScalePreset) {
	HKFreeformScaleCompact  = 0,  /* ~62% screen width */
	HKFreeformScaleStandard = 1,  /* ~72% screen width */
	HKFreeformScaleLarge    = 2,  /* ~80% screen width */
};

/* Haptic feedback presets */
typedef NS_ENUM(NSInteger, HKFreeformHapticLevel) {
	HKFreeformHapticOff    = 0,
	HKFreeformHapticLight  = 1,
	HKFreeformHapticMedium = 2,
	HKFreeformHapticCrisp  = 3,
};

#define HK_FREEFORM_MAX_FAN_APPS    7

static inline NSArray<NSString *> *
hk_freeform_default_fan_apps(void)
{
	return @[
		@"com.apple.MobileSMS",
		@"com.apple.mobilesafari",
		@"com.apple.mobilenotes",
		@"com.apple.calculator",
		@"com.apple.mobilecal",
		@"com.apple.Preferences",
	];
}

static inline NSMutableDictionary *
hk_freeform_load_prefs(void)
{
	NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:HK_FREEFORM_PREFS_PATH];
	NSMutableDictionary *d = [raw isKindOfClass:[NSDictionary class]]
	    ? [raw mutableCopy] : [NSMutableDictionary dictionary];

	if (![d[@"enabled"] isKindOfClass:[NSNumber class]])            d[@"enabled"] = @NO;
	if (![d[@"bottomRightTrigger"] isKindOfClass:[NSNumber class]]) d[@"bottomRightTrigger"] = @YES;
	if (![d[@"bottomLeftTrigger"] isKindOfClass:[NSNumber class]])  d[@"bottomLeftTrigger"] = @NO;
	if (![d[@"triggerMode"] isKindOfClass:[NSNumber class]])        d[@"triggerMode"] = @(HKFreeformTriggerHybrid);
	if (![d[@"cornerSizePt"] isKindOfClass:[NSNumber class]])       d[@"cornerSizePt"] = @44;
	if (![d[@"defaultScale"] isKindOfClass:[NSNumber class]])       d[@"defaultScale"] = @(HKFreeformScaleStandard);
	if (![d[@"edgeDockEnabled"] isKindOfClass:[NSNumber class]])    d[@"edgeDockEnabled"] = @YES;
	if (![d[@"dimWhenUnfocused"] isKindOfClass:[NSNumber class]])   d[@"dimWhenUnfocused"] = @NO;
	if (![d[@"avoidLandscape"] isKindOfClass:[NSNumber class]])     d[@"avoidLandscape"] = @YES;
	if (![d[@"hapticStrength"] isKindOfClass:[NSNumber class]])     d[@"hapticStrength"] = @(HKFreeformHapticMedium);
	if (![d[@"fanApps"] isKindOfClass:[NSArray class]])             d[@"fanApps"] = hk_freeform_default_fan_apps();

	return d;
}

static inline CGFloat
hk_freeform_scale_ratio(NSInteger preset)
{
	switch (preset) {
	case HKFreeformScaleCompact:  return 0.62;
	case HKFreeformScaleLarge:    return 0.80;
	case HKFreeformScaleStandard:
	default:                      return 0.72;
	}
}
