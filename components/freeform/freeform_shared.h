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
#import <CoreGraphics/CoreGraphics.h>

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
#define HK_FREEFORM_NOTIFY_PREVIEW_ON  "com.hakios.freeform/preview_on"
#define HK_FREEFORM_NOTIFY_PREVIEW_OFF "com.hakios.freeform/preview_off"

/* Trigger modes for bottom-corner diagonal swipe */
typedef NS_ENUM(NSInteger, HKFreeformTriggerMode) {
	HKFreeformTriggerFanDock     = 0,  /* Bottom corner swipe opens Flyme Fan Dock */
	HKFreeformTriggerCurrentApp  = 1,  /* Bottom corner swipe floats current foreground app */
	HKFreeformTriggerHybrid      = 2,  /* Fan Dock with quick "Current App" inner action */
};

/* Default floating window scale presets (r91: 60 / 68 / 76 % of the screen width) */
typedef NS_ENUM(NSInteger, HKFreeformScalePreset) {
	HKFreeformScaleCompact  = 0,  /* 60% screen width */
	HKFreeformScaleStandard = 1,  /* 68% screen width (default) */
	HKFreeformScaleLarge    = 2,  /* 76% screen width */
};

/* Floating window content aspect presets (r91, researched against phone floating-window
 * standards: HarmonyOS phone float 3:4.575, Flyme/MIUI compact card ~3:4, video 16:9). */
typedef NS_ENUM(NSInteger, HKFreeformAspectPreset) {
	HKFreeformAspect3x4    = 0,  /* content height/width = 4/3 = 1.333 (compact card) */
	HKFreeformAspectPhone  = 1,  /* 4.575/3 = 1.525 (default: phone floating-window ratio) */
	HKFreeformAspect16x9   = 2,  /* 1.78 */
	HKFreeformAspectScreen = 3,  /* same aspect as the display */
};

/* Haptic feedback presets */
typedef NS_ENUM(NSInteger, HKFreeformHapticLevel) {
	HKFreeformHapticOff    = 0,
	HKFreeformHapticLight  = 1,
	HKFreeformHapticMedium = 2,
	HKFreeformHapticCrisp  = 3,
};

#define HK_FREEFORM_MAX_FAN_APPS    12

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

	/* r91 migration: r90 stored 0=16:9, 1=18:9, 2=screen. Map them to the new 4-way enum before
	 * applying defaults so an already-saved plist keeps the look the user chose. */
	if (![d[@"aspectEnumVer"] isKindOfClass:[NSNumber class]]) {
		NSInteger old = [d[@"contentAspectMode"] isKindOfClass:[NSNumber class]]
		    ? [d[@"contentAspectMode"] integerValue] : HKFreeformAspectPhone;
		NSInteger mapped = HKFreeformAspect16x9;
		if (old == 0) mapped = HKFreeformAspect16x9;        /* r90 16:9 */
		else if (old == 1) mapped = HKFreeformAspectScreen; /* r90 18:9 -> tall screen-like card */
		else if (old == 2) mapped = HKFreeformAspectScreen; /* r90 screen */
		if ([d[@"contentAspectMode"] isKindOfClass:[NSNumber class]]) {
			d[@"contentAspectMode"] = @(mapped);
		}
		d[@"aspectEnumVer"] = @2;
	}

	if (![d[@"enabled"] isKindOfClass:[NSNumber class]])            d[@"enabled"] = @YES;
	if (![d[@"bottomRightTrigger"] isKindOfClass:[NSNumber class]]) d[@"bottomRightTrigger"] = @YES;
	if (![d[@"bottomLeftTrigger"] isKindOfClass:[NSNumber class]])  d[@"bottomLeftTrigger"] = @YES;
	if (![d[@"triggerMode"] isKindOfClass:[NSNumber class]])        d[@"triggerMode"] = @(HKFreeformTriggerHybrid);
	if (![d[@"cornerSizePt"] isKindOfClass:[NSNumber class]])       d[@"cornerSizePt"] = @56;
	if (![d[@"fanIconSizePt"] isKindOfClass:[NSNumber class]])      d[@"fanIconSizePt"] = @40;
	if (![d[@"defaultScale"] isKindOfClass:[NSNumber class]])       d[@"defaultScale"] = @(HKFreeformScaleStandard);
	if (![d[@"contentAspectMode"] isKindOfClass:[NSNumber class]]) d[@"contentAspectMode"] = @(HKFreeformAspectPhone);
	if (![d[@"edgeDockEnabled"] isKindOfClass:[NSNumber class]])    d[@"edgeDockEnabled"] = @YES;
	if (![d[@"dimWhenUnfocused"] isKindOfClass:[NSNumber class]])   d[@"dimWhenUnfocused"] = @NO;
	if (![d[@"avoidLandscape"] isKindOfClass:[NSNumber class]])     d[@"avoidLandscape"] = @YES;
	if (![d[@"tapOutsideCloses"] isKindOfClass:[NSNumber class]])   d[@"tapOutsideCloses"] = @YES;
	if (![d[@"hapticStrength"] isKindOfClass:[NSNumber class]])     d[@"hapticStrength"] = @(HKFreeformHapticMedium);
	if (![d[@"fanApps"] isKindOfClass:[NSArray class]])             d[@"fanApps"] = hk_freeform_default_fan_apps();

	return d;
}

static inline CGFloat
hk_freeform_scale_ratio(NSInteger preset)
{
	switch (preset) {
	case HKFreeformScaleCompact:  return 0.56;
	case HKFreeformScaleLarge:    return 0.72;
	case HKFreeformScaleStandard:
	default:                      return 0.64;
	}
}

static inline CGFloat
hk_freeform_content_aspect(NSInteger preset, CGSize scr)
{
	switch (preset) {
	case HKFreeformAspect3x4:    return 4.0 / 3.0;      /* 1.333 (compact card) */
	case HKFreeformAspect16x9:   return 1.78;           /* 9:16 tall video */
	case HKFreeformAspectScreen: return MAX(scr.height / MAX(scr.width, 1.0), 1.30);
	case HKFreeformAspectPhone:
	default:                     return 1.56;           /* r93: Flyme-style portrait ratio (~3:4.68) */
	}
}

/* r93: cap card corner radius at 26 pt so rounded corners stay crisp and never clip bottom handles. */
static inline CGFloat
hk_freeform_card_corner_radius(CGFloat devRadius, CGFloat cardW, CGFloat scrW)
{
	CGFloat r = devRadius * (cardW / MAX(scrW, 1.0));
	if (r < 14.0) r = 14.0;
	if (r > 26.0) r = 26.0;
	return round(r);
}
