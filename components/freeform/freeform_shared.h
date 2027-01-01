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
#define HK_FREEFORM_NOTIFY_EDGEZONE    "com.hakios.freeform/edgezone"
#define HK_FREEFORM_NOTIFY_LAST_TOUCH  "com.hakios.freeform/last_touch" /* packed (x<<16)|y */

/* Trigger modes for bottom-corner diagonal swipe */
typedef NS_ENUM(NSInteger, HKFreeformTriggerMode) {
	HKFreeformTriggerFanDock     = 0,  /* Bottom corner swipe opens Flyme Fan Dock */
	HKFreeformTriggerCurrentApp  = 1,  /* Bottom corner swipe floats current foreground app */
	HKFreeformTriggerHybrid      = 2,  /* Fan Dock with quick "Current App" inner action */
};

/* R-corner trigger region shape presets (aligned to Xiaomi 17 Pro Max super-ellipse R-corner, n=2.84). */
typedef NS_ENUM(NSInteger, HKFreeformCornerRegion) {
	HKFreeformCornerRegionTight    = 0,  /* Tightly hugs the physical R-corner curve (default) */
	HKFreeformCornerRegionStandard = 1,  /* Classic 1/4-circle corner pocket */
	HKFreeformCornerRegionExtended = 2,  /* Slightly wider elliptical R-corner pocket (no side strip) */
};

/* r102: simplified 3-tier bottom-corner gesture range presets replacing 5 raw sliders. */
typedef NS_ENUM(NSInteger, HKFreeformCornerPreset) {
	HKFreeformCornerPresetCompact  = 0,  /* 紧凑: rx=72 ry=58 strip=0 pull=16 p=1.30 */
	HKFreeformCornerPresetStandard = 1,  /* 标准: rx=90 ry=73 strip=0 pull=14 p=1.20 (user r101 sweet spot) */
	HKFreeformCornerPresetWide     = 2,  /* 宽松: rx=108 ry=88 strip=0 pull=12 p=1.10 */
};

static inline void
hk_freeform_apply_corner_preset(NSMutableDictionary *d, NSInteger preset)
{
	if (!d) return;
	if (preset == HKFreeformCornerPresetCompact) {
		d[@"cornerPreset"] = @(HKFreeformCornerPresetCompact);
		d[@"cornerWidthPt"] = @72;
		d[@"cornerHeightPt"] = @58;
		d[@"cornerBottomStripPt"] = @0;
		d[@"cornerPullDistPt"] = @16;
		d[@"cornerCurveP10"] = @13; /* 1.30 */
	} else if (preset == HKFreeformCornerPresetWide) {
		d[@"cornerPreset"] = @(HKFreeformCornerPresetWide);
		d[@"cornerWidthPt"] = @108;
		d[@"cornerHeightPt"] = @88;
		d[@"cornerBottomStripPt"] = @0;
		d[@"cornerPullDistPt"] = @12;
		d[@"cornerCurveP10"] = @11; /* 1.10 */
	} else {
		d[@"cornerPreset"] = @(HKFreeformCornerPresetStandard);
		d[@"cornerWidthPt"] = @90;
		d[@"cornerHeightPt"] = @73;
		d[@"cornerBottomStripPt"] = @0;
		d[@"cornerPullDistPt"] = @14;
		d[@"cornerCurveP10"] = @12; /* 1.20 */
	}
}

/* Default floating window scale presets (r100: 70 / 85 / 90 % of the screen width) */
typedef NS_ENUM(NSInteger, HKFreeformScalePreset) {
	HKFreeformScaleCompact  = 0,  /* 70% screen width */
	HKFreeformScaleStandard = 1,  /* 85% screen width (default) */
	HKFreeformScaleLarge    = 2,  /* 90% screen width */
};

/* Floating window content aspect presets (r101: H:W portrait ratios 5:7, 4:6 only) */
typedef NS_ENUM(NSInteger, HKFreeformAspectPreset) {
	HKFreeformAspect5x7 = 0,  /* content height/width = 7/5 = 1.400 */
	HKFreeformAspect4x6 = 1,  /* content height/width = 6/4 = 1.500 (default) */
};

/* r100: action when system Home Bar interrupts a Normal floating window */
typedef NS_ENUM(NSInteger, HKFreeformHomeInterruptMode) {
	HKFreeformHomeInterruptHide  = 0,  /* Edge-hide into frosted ear (default) */
	HKFreeformHomeInterruptClose = 1,  /* Close floating window */
	HKFreeformHomeInterruptHang  = 2,  /* Hang into mini corner window (r111) */
};

/* r106: action when tapping outside a Normal floating window */
typedef NS_ENUM(NSInteger, HKFreeformTapOutsideMode) {
	HKFreeformTapOutsideIgnore = 0,  /* Do nothing / keep open */
	HKFreeformTapOutsideClose  = 1,  /* Close floating window (legacy tapOutsideCloses=YES) */
	HKFreeformTapOutsideHang   = 2,  /* Hang into mini corner window */
};

/* Haptic feedback presets */
typedef NS_ENUM(NSInteger, HKFreeformHapticLevel) {
	HKFreeformHapticOff    = 0,
	HKFreeformHapticLight  = 1,
	HKFreeformHapticMedium = 2,
	HKFreeformHapticCrisp  = 3,
};

/* r115: three-ring Fan Dock (4 + 6 + 8 = 18 slots). */
#define HK_FREEFORM_MAX_FAN_APPS    18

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

/* r115: Fan Dock URL-scheme shortcuts.
 * A `fanApps` entry carrying this prefix is a shortcut action instead of a bundle ID.
 * Encoding it as a prefixed NSString keeps the existing `fanApps` plist array a plain
 * string list -- no schema migration, no QuartzCore dependency, old entries untouched.
 * Schemes cross-checked against multiple public references on 2027-01-01. */
#define HK_FREEFORM_SHORTCUT_PREFIX  @"hkff-shortcut:"

static inline NSDictionary<NSString *, NSDictionary *> *
hk_freeform_shortcut_items(void)
{
	return @{
		@"hkff-shortcut:wechat.scan": @{
			@"zh": @"微信扫一扫", @"en": @"WeChat Scan",
			@"url": @"weixin://scanqrcode", @"symbol": @"qrcode.viewfinder",
		},
		@"hkff-shortcut:alipay.scan": @{
			@"zh": @"支付宝扫一扫", @"en": @"Alipay Scan",
			@"url": @"alipayqr://platformapi/startapp?saId=10000007", @"symbol": @"qrcode.viewfinder",
		},
		@"hkff-shortcut:alipay.pay": @{
			@"zh": @"支付宝付款码", @"en": @"Alipay Pay Code",
			@"url": @"alipayqr://platformapi/startapp?saId=20000056", @"symbol": @"barcode",
		},
		@"hkff-shortcut:alipay.collect": @{
			@"zh": @"支付宝收款码", @"en": @"Alipay Collect Code",
			@"url": @"alipayqr://platformapi/startapp?saId=20000123", @"symbol": @"qrcode",
		},
		/* Low confidence: public references disagree between weixin://dl/pay,
		 * weixin://pay/ and weixin://wxpay/paymoney. Keep as a candidate but
		 * mark 待真机验证; replace once popsicle proves which one lands on 收付款. */
		@"hkff-shortcut:wechat.pay": @{
			@"zh": @"微信收付款（待验证）", @"en": @"WeChat Pay (unverified)",
			@"url": @"weixin://dl/pay", @"symbol": @"creditcard",
		},
		/* r116: more no-argument deep links, aggregated from multi-source public
		 * scheme collections (IT之家/腾讯新闻, 爱思助手, 脚本之家, AScript scheme
		 * list, url-scheme-collection repos, 捷径库). Deliberately NOT included:
		 * plain `xxx://` openers (already covered by fanApps bundle IDs) and
		 * links requiring a {query}/ticket parameter (cannot be a static slot). */
		@"hkff-shortcut:alipay.transit": @{
			@"zh": @"支付宝乘车码", @"en": @"Alipay Transit Code",
			@"url": @"alipayqr://platformapi/startapp?saId=200011235", @"symbol": @"tram",
		},
		@"hkff-shortcut:alipay.transfer": @{
			@"zh": @"支付宝转账", @"en": @"Alipay Transfer",
			@"url": @"alipays://platformapi/startapp?appId=20000116", @"symbol": @"arrow.left.arrow.right",
		},
		@"hkff-shortcut:alipay.forest": @{
			@"zh": @"蚂蚁森林", @"en": @"Ant Forest",
			@"url": @"alipays://platformapi/startapp?appId=60000002", @"symbol": @"leaf.fill",
		},
		@"hkff-shortcut:alipay.express": @{
			@"zh": @"支付宝查快递", @"en": @"Alipay Parcel",
			@"url": @"alipays://platformapi/startapp?appId=20000754", @"symbol": @"shippingbox",
		},
		@"hkff-shortcut:wechat.moments": @{
			@"zh": @"微信朋友圈", @"en": @"WeChat Moments",
			@"url": @"weixin://dl/moments", @"symbol": @"circle.grid.2x2",
		},
		@"hkff-shortcut:xhs.scan": @{
			@"zh": @"小红书扫一扫", @"en": @"RedNote Scan",
			@"url": @"xhsdiscover://scan", @"symbol": @"qrcode.viewfinder",
		},
		@"hkff-shortcut:netease.recognize": @{
			@"zh": @"网易云听歌识曲", @"en": @"NetEase Shazam",
			@"url": @"orpheus://recognize", @"symbol": @"waveform",
		},
		@"hkff-shortcut:qqmusic.recognize": @{
			@"zh": @"QQ音乐听歌识曲", @"en": @"QQ Music Shazam",
			@"url": @"qqmusic://qq.com/ui/recognize", @"symbol": @"music.note",
		},
		@"hkff-shortcut:system.wifi": @{
			@"zh": @"Wi-Fi 设置（待验证）", @"en": @"Wi-Fi Settings (unverified)",
			@"url": @"App-Prefs:root=WIFI", @"symbol": @"wifi",
		},
		@"hkff-shortcut:system.location": @{
			@"zh": @"定位服务设置（待验证）", @"en": @"Location Settings (unverified)",
			@"url": @"App-Prefs:root=Privacy&path=LOCATION", @"symbol": @"location",
		},
	};
}

static inline NSMutableDictionary *
hk_freeform_load_prefs(void)
{
	NSDictionary *raw = [NSDictionary dictionaryWithContentsOfFile:HK_FREEFORM_PREFS_PATH];
	NSMutableDictionary *d = [raw isKindOfClass:[NSDictionary class]]
	    ? [raw mutableCopy] : [NSMutableDictionary dictionary];

	/* r101 migration: 2-way aspect enum (0=5:7, 1=4:6 default). Map/clamp all legacy values cleanly. */
	NSInteger aspectVer = [d[@"aspectEnumVer"] isKindOfClass:[NSNumber class]]
	    ? [d[@"aspectEnumVer"] integerValue] : 0;
	if (aspectVer < 4) {
		NSInteger old = [d[@"contentAspectMode"] isKindOfClass:[NSNumber class]]
		    ? [d[@"contentAspectMode"] integerValue] : HKFreeformAspect4x6;
		/* r100 stored 1=5:7, 2=4:6; map anything else to 4:6 default */
		d[@"contentAspectMode"] = (aspectVer == 3 && old == 1) ? @(HKFreeformAspect5x7) : @(HKFreeformAspect4x6);
		d[@"aspectEnumVer"] = @4;
	} else if (![d[@"contentAspectMode"] isKindOfClass:[NSNumber class]] ||
	           [d[@"contentAspectMode"] integerValue] < 0 ||
	           [d[@"contentAspectMode"] integerValue] > HKFreeformAspect4x6) {
		d[@"contentAspectMode"] = @(HKFreeformAspect4x6);
	}

	if (![d[@"enabled"] isKindOfClass:[NSNumber class]])            d[@"enabled"] = @YES;
	if (![d[@"bottomRightTrigger"] isKindOfClass:[NSNumber class]]) d[@"bottomRightTrigger"] = @YES;
	if (![d[@"bottomLeftTrigger"] isKindOfClass:[NSNumber class]])  d[@"bottomLeftTrigger"] = @YES;
	/* r100: locked to Hybrid mode (Fan Dock + Current App floating window action). */
	d[@"triggerMode"] = @(HKFreeformTriggerHybrid);
	/* r102: migrate 5 raw R-corner sliders into 3 clean presets (default Standard = r101 user sweet spot). */
	NSInteger presetVer = [d[@"cornerPresetVer"] isKindOfClass:[NSNumber class]]
	    ? [d[@"cornerPresetVer"] integerValue] : 0;
	if (presetVer < 1) {
		hk_freeform_apply_corner_preset(d, HKFreeformCornerPresetStandard);
		d[@"cornerPresetVer"] = @1;
	} else {
		NSInteger p = [d[@"cornerPreset"] isKindOfClass:[NSNumber class]]
		    ? [d[@"cornerPreset"] integerValue] : HKFreeformCornerPresetStandard;
		if (p < HKFreeformCornerPresetCompact || p > HKFreeformCornerPresetWide) {
			p = HKFreeformCornerPresetStandard;
		}
		hk_freeform_apply_corner_preset(d, p);
	}
	if (![d[@"fanIconSizePt"] isKindOfClass:[NSNumber class]])      d[@"fanIconSizePt"] = @40;
	if (![d[@"defaultScale"] isKindOfClass:[NSNumber class]])       d[@"defaultScale"] = @(HKFreeformScaleStandard);
	if (![d[@"edgeDockEnabled"] isKindOfClass:[NSNumber class]])    d[@"edgeDockEnabled"] = @YES;
	d[@"dimWhenUnfocused"] = @NO;
	if (![d[@"avoidLandscape"] isKindOfClass:[NSNumber class]])     d[@"avoidLandscape"] = @YES;
	if (![d[@"tapOutsideCloses"] isKindOfClass:[NSNumber class]])   d[@"tapOutsideCloses"] = @YES;
	if (![d[@"tapOutsideMode"] isKindOfClass:[NSNumber class]]) {
		d[@"tapOutsideMode"] = [d[@"tapOutsideCloses"] boolValue]
		    ? @(HKFreeformTapOutsideClose) : @(HKFreeformTapOutsideIgnore);
	} else {
		NSInteger tm = [d[@"tapOutsideMode"] integerValue];
		if (tm < HKFreeformTapOutsideIgnore || tm > HKFreeformTapOutsideHang) {
			tm = [d[@"tapOutsideCloses"] boolValue]
			    ? @(HKFreeformTapOutsideClose).integerValue : @(HKFreeformTapOutsideIgnore).integerValue;
			d[@"tapOutsideMode"] = @(tm);
		}
		d[@"tapOutsideCloses"] = @(tm != HKFreeformTapOutsideIgnore);
	}
	if (![d[@"homeBarInterruptMode"] isKindOfClass:[NSNumber class]]) {
		d[@"homeBarInterruptMode"] = @(HKFreeformHomeInterruptHide);
	} else {
		NSInteger hm = [d[@"homeBarInterruptMode"] integerValue];
		if (hm < HKFreeformHomeInterruptHide || hm > HKFreeformHomeInterruptHang) {
			d[@"homeBarInterruptMode"] = @(HKFreeformHomeInterruptHide);
		}
	}
	if (![d[@"hapticStrength"] isKindOfClass:[NSNumber class]])     d[@"hapticStrength"] = @(HKFreeformHapticMedium);
	if (![d[@"maxNormalWindows"] isKindOfClass:[NSNumber class]])   d[@"maxNormalWindows"] = @1;
	if (![d[@"bannerOpensFreeform"] isKindOfClass:[NSNumber class]]) d[@"bannerOpensFreeform"] = @YES;
	if (![d[@"bannerExcludeApps"] isKindOfClass:[NSArray class]])   d[@"bannerExcludeApps"] = @[];
	if (![d[@"fanApps"] isKindOfClass:[NSArray class]])             d[@"fanApps"] = hk_freeform_default_fan_apps();
	/* r116: hidden setting, always enabled (user asked for it to be on by default).
	 * Unconditional so an old plist with registerInSwitcher=NO cannot silently disable
	 * it after the row was hidden; the guarded runtime path in freeform_main.m stays. */
	d[@"registerInSwitcher"] = @YES;

	return d;
}

static inline CGFloat
hk_freeform_scale_ratio(NSInteger preset)
{
	switch (preset) {
	case HKFreeformScaleCompact:  return 0.70;
	case HKFreeformScaleLarge:    return 0.90;
	case HKFreeformScaleStandard:
	default:                      return 0.85;
	}
}

static inline CGFloat
hk_freeform_content_aspect(NSInteger preset, CGSize scr)
{
	(void)scr;
	switch (preset) {
	case HKFreeformAspect5x7: return 7.0 / 5.0;  /* 1.400 */
	case HKFreeformAspect4x6:
	default:                  return 6.0 / 4.0;  /* 1.500 */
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
