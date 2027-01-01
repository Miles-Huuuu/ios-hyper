/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_vc.m -- Settings > Xiaomi > 小窗 (Flyme-style Floating Window & Bottom-Corner Fan Dock).
 *
 * Features:
 *   - Native vector illustration card demonstrating bottom-right Fan Dock + floating window
 *   - Full trigger, gesture, window behavior, and haptic controls
 *   - Drag-to-reorder Fan Dock app picker with live app icons
 *   - Live iOS 27 runtime probe runner & monospace log viewer + one-tap defaults reset
 */
#import "freeform_vc.h"
#import "diag_vc.h"
#import "freeform_shared.h"

#import <objc/message.h>
#import <objc/runtime.h>
#include <notify.h>
#include <math.h>
#include <unistd.h>

/* ---------- Vector Illustration Header View ---------- */

@interface HKFreeformHeroView : UIView
- (instancetype)initWithChinese:(BOOL)zh;
@end

@implementation HKFreeformHeroView {
	BOOL _zh;
}

- (instancetype)initWithChinese:(BOOL)zh
{
	self = [super initWithFrame:CGRectMake(0, 0, 320, 140)];
	if (self) {
		_zh = zh;
		self.backgroundColor = UIColor.clearColor;
	}
	return self;
}

- (void)drawRect:(CGRect)rect
{
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	if (!ctx) return;

	/* r90: compact 140 pt hero (was 176) so the master switch, corner toggles and mode bar fit on first screen */
	CGContextSaveGState(ctx);
	CGContextTranslateCTM(ctx, rect.size.width / 2.0, 0.0);
	CGContextScaleCTM(ctx, 0.80, 0.80);
	CGContextTranslateCTM(ctx, -rect.size.width / 2.0, 0.0);

	BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
	UIColor *accent = [UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:1.0];
	UIColor *phoneFill = dark ? [UIColor colorWithWhite:0.14 alpha:1] : [UIColor colorWithWhite:0.96 alpha:1];
	UIColor *phoneStroke = dark ? [UIColor colorWithWhite:0.32 alpha:1] : [UIColor colorWithWhite:0.80 alpha:1];

	/* Centered phone frame */
	CGFloat pw = 86.0, ph = 152.0;
	CGRect phone = CGRectMake(round((rect.size.width - pw) / 2.0), 12.0, pw, ph);
	UIBezierPath *body = [UIBezierPath bezierPathWithRoundedRect:phone cornerRadius:16.0];
	[phoneFill setFill];
	[body fill];
	body.lineWidth = 2.0;
	[phoneStroke setStroke];
	[body stroke];

	/* Dynamic Island dot */
	CGRect di = CGRectMake(CGRectGetMidX(phone) - 11.0, phone.origin.y + 6.0, 22.0, 5.5);
	[(dark ? [UIColor colorWithWhite:0.04 alpha:1] : [UIColor colorWithWhite:0.20 alpha:1]) setFill];
	[[UIBezierPath bezierPathWithRoundedRect:di cornerRadius:2.75] fill];

	/* Floating small window inside phone */
	CGRect win = CGRectMake(phone.origin.x + 12.0, phone.origin.y + 22.0, 50.0, 68.0);
	UIBezierPath *winPath = [UIBezierPath bezierPathWithRoundedRect:win cornerRadius:8.5];
	[(dark ? [UIColor colorWithWhite:0.24 alpha:0.96] : UIColor.whiteColor) setFill];
	[winPath fill];
	[accent setStroke];
	winPath.lineWidth = 1.6;
	[winPath stroke];

	/* Top capsule inside small window */
	CGRect cap = CGRectMake(CGRectGetMidX(win) - 8.0, win.origin.y + 4.5, 16.0, 2.5);
	[[accent colorWithAlphaComponent:0.75] setFill];
	[[UIBezierPath bezierPathWithRoundedRect:cap cornerRadius:1.25] fill];

	/* Mock content lines inside small window */
	[(dark ? [UIColor colorWithWhite:0.42 alpha:0.8] : [UIColor colorWithWhite:0.84 alpha:1]) setFill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(win.origin.x + 6, win.origin.y + 15, 38, 7) cornerRadius:3] fill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(win.origin.x + 6, win.origin.y + 27, 28, 5) cornerRadius:2.5] fill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(win.origin.x + 6, win.origin.y + 37, 34, 5) cornerRadius:2.5] fill];

	/* Bottom-right glowing corner arc + Flyme radial fan dots */
	CGPoint anchor = CGPointMake(CGRectGetMaxX(phone) - 4.0, CGRectGetMaxY(phone) - 4.0);
	UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:anchor radius:34.0
	                                               startAngle:(CGFloat)(M_PI + 0.14)
	                                                 endAngle:(CGFloat)(M_PI * 1.5 - 0.14)
	                                                clockwise:YES];
	arc.lineWidth = 9.0;
	arc.lineCapStyle = kCGLineCapRound;
	[[accent colorWithAlphaComponent:0.22] setStroke];
	[arc stroke];

	for (int i = 0; i < 4; i++) {
		double deg = 18.0 + i * 18.0;
		double rad = deg * (M_PI / 180.0);
		CGFloat dx = anchor.x - 34.0 * (CGFloat)cos(rad);
		CGFloat dy = anchor.y - 34.0 * (CGFloat)sin(rad);
		UIBezierPath *dot = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(dx - 3.6, dy - 3.6, 7.2, 7.2)];
		[[accent colorWithAlphaComponent:(0.55 + 0.14 * i)] setFill];
		[dot fill];
	}

	/* Diagonal swipe arrow from bottom-right bezel inward */
	UIBezierPath *arrow = [UIBezierPath bezierPath];
	[arrow moveToPoint:CGPointMake(CGRectGetMaxX(phone) - 5.0, CGRectGetMaxY(phone) - 5.0)];
	[arrow addLineToPoint:CGPointMake(CGRectGetMaxX(phone) - 18.0, CGRectGetMaxY(phone) - 18.0)];
	arrow.lineWidth = 2.0;
	arrow.lineCapStyle = kCGLineCapRound;
	[accent setStroke];
	[arrow stroke];

	CGContextRestoreGState(ctx);
}
@end

/* ---------- Fan Dock App Picker (With Drag Reorder) ---------- */

@interface HKFreeformAppsController : UITableViewController
- (instancetype)initWithChinese:(BOOL)zh onChange:(void (^)(void))onChange;
@end

@implementation HKFreeformAppsController {
	BOOL _zh;
	void (^_onChange)(void);
	NSMutableArray<NSString *> *_selected;
	NSMutableDictionary<NSString *, NSString *> *_nameByBid;
	NSArray<NSArray<NSString *> *> *_unselectedApps; /* @[ displayName, bundleID ] */
}

- (instancetype)initWithChinese:(BOOL)zh onChange:(void (^)(void))onChange
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		_zh = zh;
		_onChange = [onChange copy];
		self.title = zh ? @"扇形快捷应用" : @"Fan Dock Apps";
	}
	return self;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	NSMutableDictionary *prefs = hk_freeform_load_prefs();
	NSArray *saved = prefs[@"fanApps"];
	_selected = [saved isKindOfClass:[NSArray class]] ? [saved mutableCopy] : [hk_freeform_default_fan_apps() mutableCopy];
	self.navigationItem.rightBarButtonItem = self.editButtonItem;
	[self loadInstalledApps];
}

- (void)loadInstalledApps
{
	_nameByBid = [NSMutableDictionary dictionary];
	Class wsCls = objc_getClass("LSApplicationWorkspace");
	id space = (wsCls && [wsCls respondsToSelector:sel_registerName("defaultWorkspace")])
	    ? ((id (*)(id, SEL))objc_msgSend)(wsCls, sel_registerName("defaultWorkspace")) : nil;

	SEL allSel = sel_registerName("allInstalledApplications");
	SEL ofTypeSel = sel_registerName("applicationsOfType:");
	NSMutableArray *proxies = [NSMutableArray array];
	if (space && [space respondsToSelector:allSel]) {
		NSArray *all = ((id (*)(id, SEL))objc_msgSend)(space, allSel);
		if ([all isKindOfClass:[NSArray class]]) {
			[proxies addObjectsFromArray:all];
		}
	} else if (space && [space respondsToSelector:ofTypeSel]) {
		for (unsigned long t = 0; t <= 1; t++) {
			NSArray *arr = ((id (*)(id, SEL, unsigned long))objc_msgSend)(space, ofTypeSel, t);
			if ([arr isKindOfClass:[NSArray class]]) {
				[proxies addObjectsFromArray:arr];
			}
		}
	}

	for (id app in proxies) {
		NSString *(^strProp)(const char *) = ^NSString *(const char *selName) {
			SEL s = sel_registerName(selName);
			if (![app respondsToSelector:s]) return nil;
			id v = ((id (*)(id, SEL))objc_msgSend)(app, s);
			return [v isKindOfClass:[NSString class]] && [v length] > 0 ? v : nil;
		};
		NSString *bid = strProp("applicationIdentifier") ?: strProp("bundleIdentifier");
		NSString *name = strProp("localizedName") ?: bid;
		if (bid.length == 0 || [bid hasPrefix:@"com.apple.springboard"] || [bid hasPrefix:@"com.apple.internal"]) {
			continue;
		}
		SEL tagsSel = sel_registerName("appTags");
		if ([app respondsToSelector:tagsSel]) {
			NSArray *tags = ((id (*)(id, SEL))objc_msgSend)(app, tagsSel);
			if ([tags isKindOfClass:[NSArray class]] && [tags containsObject:@"hidden"] && ![_selected containsObject:bid]) {
				continue;
			}
		}
		_nameByBid[bid] = name;
	}
	[self rebuildUnselected];
}

- (void)rebuildUnselected
{
	NSMutableArray<NSArray<NSString *> *> *list = [NSMutableArray array];
	for (NSString *bid in _nameByBid) {
		if (![_selected containsObject:bid]) {
			[list addObject:@[ _nameByBid[bid], bid ]];
		}
	}
	[list sortUsingComparator:^NSComparisonResult(NSArray<NSString *> *a, NSArray<NSString *> *b) {
		return [a[0] localizedStandardCompare:b[0]];
	}];
	_unselectedApps = list;
	[self.tableView reloadData];
}

- (void)saveSelected
{
	NSMutableDictionary *d = hk_freeform_load_prefs();
	d[@"fanApps"] = [_selected copy];
	[d writeToFile:HK_FREEFORM_PREFS_PATH atomically:YES];
	notify_post(HK_FREEFORM_NOTIFY_RELOAD);
	if (_onChange) {
		_onChange();
	}
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	return (section == 0) ? (NSInteger)_selected.count : (NSInteger)_unselectedApps.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 0) {
		return _zh
		    ? [NSString stringWithFormat:@"已选扇形槽位（%lu / %d，点右上角可拖动排序）",
		        (unsigned long)_selected.count, HK_FREEFORM_MAX_FAN_APPS]
		    : [NSString stringWithFormat:@"Fan Dock Slots (%lu / %d, Tap Edit to Reorder)",
		        (unsigned long)_selected.count, HK_FREEFORM_MAX_FAN_APPS];
	}
	return _zh ? @"可添加的应用" : @"Available Apps";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 0) {
		return _zh
		    ? @"顺序对应扇形弧线从下至上的排列位置；轻点已选行可移出。"
		    : @"Order maps along the radial arc from bottom to top; tap a selected app to remove.";
	}
	return nil;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	return (indexPath.section == 0);
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	return (indexPath.section == 0);
}

- (NSIndexPath *)tableView:(UITableView *)tableView targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)src toProposedIndexPath:(NSIndexPath *)dst
{
	(void)tableView;
	(void)src;
	if (dst.section != 0) {
		return [NSIndexPath indexPathForRow:MAX((NSInteger)_selected.count - 1, 0) inSection:0];
	}
	return dst;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)src toIndexPath:(NSIndexPath *)dst
{
	(void)tableView;
	if (src.section != 0 || dst.section != 0 || src.row == dst.row) return;
	NSString *item = _selected[(NSUInteger)src.row];
	[_selected removeObjectAtIndex:(NSUInteger)src.row];
	[_selected insertObject:item atIndex:(NSUInteger)dst.row];
	[self saveSelected];
	[tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if (style == UITableViewCellEditingStyleDelete && indexPath.section == 0) {
		[_selected removeObjectAtIndex:(NSUInteger)indexPath.row];
		[self saveSelected];
		[self rebuildUnselected];
	}
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ffapp"]
	    ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"ffapp"];
	NSString *bid, *name;
	if (indexPath.section == 0) {
		bid = _selected[(NSUInteger)indexPath.row];
		name = _nameByBid[bid] ?: bid.pathExtension ?: bid;
		cell.detailTextLabel.text = _zh
		    ? [NSString stringWithFormat:@"槽位 #%ld · %@", (long)(indexPath.row + 1), bid]
		    : [NSString stringWithFormat:@"Slot #%ld · %@", (long)(indexPath.row + 1), bid];
		cell.accessoryType = UITableViewCellAccessoryCheckmark;
	} else {
		NSArray<NSString *> *entry = _unselectedApps[(NSUInteger)indexPath.row];
		name = entry[0];
		bid = entry[1];
		cell.detailTextLabel.text = bid;
		cell.accessoryType = UITableViewCellAccessoryNone;
	}
	cell.textLabel.text = name;
	cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
	cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];

	SEL iconSel = sel_registerName("_applicationIconImageForBundleIdentifier:format:scale:");
	cell.imageView.image = [UIImage respondsToSelector:iconSel]
	    ? ((UIImage *(*)(id, SEL, id, int, CGFloat))objc_msgSend)(UIImage.class, iconSel, bid, 0, UIScreen.mainScreen.scale)
	    : nil;
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section == 0) {
		[_selected removeObjectAtIndex:(NSUInteger)indexPath.row];
		[self saveSelected];
		[self rebuildUnselected];
		return;
	}
	if (_selected.count >= HK_FREEFORM_MAX_FAN_APPS) {
		UIAlertController *ac = [UIAlertController
		    alertControllerWithTitle:_zh ? @"已达上限" : @"Limit Reached"
		                     message:_zh ? [NSString stringWithFormat:@"扇形快捷菜单最多添加 %d 个应用，请先移出一个。", HK_FREEFORM_MAX_FAN_APPS]
		                                 : [NSString stringWithFormat:@"Fan Dock supports up to %d apps. Remove one first.", HK_FREEFORM_MAX_FAN_APPS]
		              preferredStyle:UIAlertControllerStyleAlert];
		[ac addAction:[UIAlertAction actionWithTitle:_zh ? @"好的" : @"OK" style:UIAlertActionStyleDefault handler:nil]];
		[self presentViewController:ac animated:YES completion:nil];
		return;
	}
	NSString *bid = _unselectedApps[(NSUInteger)indexPath.row][1];
	[_selected addObject:bid];
	[self saveSelected];
	[self rebuildUnselected];
}
@end

/* ---------- Inline Preference Segmented Control ---------- */

@interface HKFFPrefSeg : UISegmentedControl
@property (nonatomic, copy) NSString *prefKey;
@property (nonatomic, copy) NSArray<NSNumber *> *prefValues;
@end

@implementation HKFFPrefSeg
@end

@interface HKFFPrefSlider : UISlider
@property (nonatomic, copy) NSString *prefKey;
@property (nonatomic, assign) double displayScale;
@property (nonatomic, copy) NSString *unit;
@property (nonatomic, weak) UILabel *valueLabel;
@end

@implementation HKFFPrefSlider
@end

/* ---------- Main Settings > Xiaomi > 小窗 Controller ---------- */

typedef NS_ENUM(NSInteger, HKFFSection) {
	HKFFSecMaster   = 0,
	HKFFSecTrigger  = 1,
	HKFFSecWindow   = 2,
	HKFFSecDiag     = 3,
	HKFFSecCount
};

/* r102: simplified Trigger section — 1 clean 3-tier preset row replaces 5 raw R-corner sliders. */
typedef NS_ENUM(NSInteger, HKFFTrigRow) {
	HKFFTrigRight = 0,
	HKFFTrigLeft,
	HKFFTrigPreset,
	HKFFTrigFanIconSize,
	HKFFTrigFanApps,
	HKFFTrigCount
};

typedef NS_ENUM(NSInteger, HKFFWinRow) {
	HKFFWinScale = 0,
	HKFFWinAspect,
	HKFFWinHomeBarMode,
	HKFFWinEdgeDock,
	HKFFWinTapOutside,
	HKFFWinAvoidLandscape,
	HKFFWinHaptics,
	HKFFWinMultiMode,
	HKFFWinCount
};

typedef NS_ENUM(NSInteger, HKFFDiagRow) {
	HKFFDiagDemo = 0,
	HKFFDiagProbe,
	HKFFDiagReset,
	HKFFDiagCount
};

@implementation HKFreeformPrefsController {
	BOOL _zh;
	NSMutableDictionary *_prefs;
	int _lastTouchToken;
	NSInteger _lastTouchX;
	NSInteger _lastTouchY;
	BOOL _hasLastTouch;
	CFAbsoluteTime _lastSliderPostAt;
}

- (instancetype)initWithChinese:(BOOL)zh
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		_zh = zh;
		self.title = zh ? @"小窗" : @"Floating Window";
		_prefs = hk_freeform_load_prefs();
		_lastTouchToken = -1;
	}
	return self;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	/* r106: ensure opaque grouped background during SwiftUI interactive swipe-back pops. */
	self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
	self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
	HKFreeformHeroView *hero = [[HKFreeformHeroView alloc] initWithChinese:_zh];
	self.tableView.tableHeaderView = hero;
	NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
	[nc addObserver:self selector:@selector(onAppInactive) name:UIApplicationWillResignActiveNotification object:nil];
	[nc addObserver:self selector:@selector(onAppInactive) name:UIApplicationDidEnterBackgroundNotification object:nil];
	[nc addObserver:self selector:@selector(onAppActive) name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)dealloc
{
	if (_lastTouchToken >= 0) {
		notify_cancel(_lastTouchToken);
		_lastTouchToken = -1;
	}
	[NSNotificationCenter.defaultCenter removeObserver:self];
	notify_post(HK_FREEFORM_NOTIFY_PREVIEW_OFF);
}

- (void)onAppInactive
{
	notify_post(HK_FREEFORM_NOTIFY_PREVIEW_OFF);
}

- (void)onAppActive
{
	if (self.isViewLoaded && self.view.window != nil &&
	    self.navigationController.topViewController == self) {
		notify_post(HK_FREEFORM_NOTIFY_PREVIEW_ON);
	}
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	_prefs = hk_freeform_load_prefs();
	[self.tableView reloadData];
}

- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	notify_post(HK_FREEFORM_NOTIFY_PREVIEW_ON);
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	notify_post(HK_FREEFORM_NOTIFY_PREVIEW_OFF);
}

- (void)viewDidDisappear:(BOOL)animated
{
	[super viewDidDisappear:animated];
	notify_post(HK_FREEFORM_NOTIFY_PREVIEW_OFF);
}

- (void)setPref:(NSString *)key value:(id)val
{
	_prefs[key] = val;
	if ([key isEqualToString:@"tapOutsideMode"]) {
		_prefs[@"tapOutsideCloses"] = @([val integerValue] != HKFreeformTapOutsideIgnore);
	}
	[_prefs writeToFile:HK_FREEFORM_PREFS_PATH atomically:YES];
	/* H2: changing the scale/aspect preset invalidates the saved card geometry so the new formula applies */
	if ([key isEqualToString:@"defaultScale"] || [key isEqualToString:@"contentAspectMode"]) {
		unlink(HK_FREEFORM_STATE_PATH.UTF8String);
	}
	notify_post(HK_FREEFORM_NOTIFY_RELOAD);
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return HKFFSecCount;
}

- (BOOL)isSegRowAtIndexPath:(NSIndexPath *)indexPath
{
	if (indexPath.section == HKFFSecTrigger) {
		return indexPath.row == HKFFTrigPreset || indexPath.row == HKFFTrigFanIconSize;
	}
	if (indexPath.section == HKFFSecWindow) {
		return indexPath.row == HKFFWinScale || indexPath.row == HKFFWinAspect ||
		       indexPath.row == HKFFWinHomeBarMode || indexPath.row == HKFFWinTapOutside ||
		       indexPath.row == HKFFWinHaptics || indexPath.row == HKFFWinMultiMode;
	}
	return NO;
}

- (BOOL)isSliderRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)indexPath;
	return NO;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if ([self isSegRowAtIndexPath:indexPath]) return 76.0;
	if ([self isSliderRowAtIndexPath:indexPath]) return 72.0;
	return 44.0;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	switch (section) {
	case HKFFSecMaster:  return 1;
	case HKFFSecTrigger: return HKFFTrigCount;
	case HKFFSecWindow:  return HKFFWinCount;
	case HKFFSecDiag:    return HKFFDiagCount;
	default:             return 0;
	}
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	switch (section) {
	case HKFFSecMaster:  return _zh ? @"魅族风格自由小窗" : @"Flyme-Style Floating Window";
	case HKFFSecTrigger: return _zh ? @"底角呼出手势" : @"Bottom-Corner Trigger";
	case HKFFSecWindow:  return _zh ? @"小窗尺寸与交互" : @"Window Size & Behavior";
	case HKFFSecDiag:    return _zh ? @"诊断与测试" : @"Diagnostics & Testing";
	default:             return nil;
	}
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	(void)section;
	/* r101: clean minimal settings page — no verbose section footers. */
	return nil;
}

- (UISwitch *)makeSwitchForKey:(NSString *)key
{
	UISwitch *sw = [UISwitch new];
	sw.on = [_prefs[key] boolValue];
	__weak UISwitch *wsw = sw;
	__weak HKFreeformPrefsController *me = self;
	[sw addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		HKFreeformPrefsController *s = me;
		UISwitch *ctl = wsw;
		if (s && ctl) {
			[s setPref:key value:@(ctl.isOn)];
		}
	}] forControlEvents:UIControlEventValueChanged];
	return sw;
}

- (HKFFPrefSeg *)makeSegWithItems:(NSArray<NSString *> *)items
                           values:(NSArray<NSNumber *> *)values
                              key:(NSString *)key
                          current:(NSInteger)cur
{
	HKFFPrefSeg *seg = [[HKFFPrefSeg alloc] initWithItems:items];
	seg.prefKey = key;
	seg.prefValues = values;
	seg.selectedSegmentIndex = 0;
	NSInteger bestDiff = NSIntegerMax;
	/* M2: pick the exact match, or the nearest preset for legacy values such as r89's cornerSizePt=44 */
	for (NSUInteger i = 0; i < values.count; i++) {
		NSInteger diff = labs(values[i].integerValue - cur);
		if (diff < bestDiff) {
			bestDiff = diff;
			seg.selectedSegmentIndex = (NSInteger)i;
		}
	}
	seg.apportionsSegmentWidthsByContent = NO;
	[seg addTarget:self action:@selector(onSegChanged:) forControlEvents:UIControlEventValueChanged];
	return seg;
}

- (void)onSegChanged:(HKFFPrefSeg *)seg
{
	if (![seg isKindOfClass:[HKFFPrefSeg class]]) {
		return;
	}
	NSInteger idx = seg.selectedSegmentIndex;
	if (idx < 0 || (NSUInteger)idx >= seg.prefValues.count) {
		return;
	}
	NSInteger val = seg.prefValues[(NSUInteger)idx].integerValue;
	_prefs[seg.prefKey] = @(val);
	if ([seg.prefKey isEqualToString:@"cornerPreset"]) {
		hk_freeform_apply_corner_preset(_prefs, val);
		_prefs[@"cornerPresetVer"] = @1;
		[_prefs writeToFile:HK_FREEFORM_PREFS_PATH atomically:YES];
		notify_post(HK_FREEFORM_NOTIFY_RELOAD);
		return;
	}
	[self setPref:seg.prefKey value:@(val)];
}

- (UITableViewCell *)sliderCellWithTitle:(NSString *)title key:(NSString *)key min:(float)minV max:(float)maxV scale:(double)scale unit:(NSString *)unit
{
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
	cell.selectionStyle = UITableViewCellSelectionStyleNone;

	NSInteger cur = [_prefs[key] integerValue];
	UILabel *lbl = [UILabel new];
	lbl.text = title;
	lbl.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];

	UILabel *valLbl = [UILabel new];
	valLbl.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
	valLbl.textColor = UIColor.systemBlueColor;
	valLbl.textAlignment = NSTextAlignmentRight;
	valLbl.text = (scale < 1.0)
	    ? [NSString stringWithFormat:@"%.1f%@", cur * scale, unit]
	    : [NSString stringWithFormat:@"%ld%@", (long)cur, unit];

	UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[ lbl, valLbl ]];
	topRow.axis = UILayoutConstraintAxisHorizontal;
	topRow.distribution = UIStackViewDistributionEqualSpacing;

	HKFFPrefSlider *sl = [HKFFPrefSlider new];
	sl.minimumValue = minV;
	sl.maximumValue = maxV;
	sl.value = (float)MIN(MAX(cur, (NSInteger)minV), (NSInteger)maxV);
	sl.prefKey = key;
	sl.displayScale = scale;
	sl.unit = unit;
	sl.valueLabel = valLbl;
	[sl addTarget:self action:@selector(onSliderChanged:) forControlEvents:UIControlEventValueChanged];
	[sl addTarget:self action:@selector(onSliderFinished:) forControlEvents:(UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel)];

	UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ topRow, sl ]];
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 4;
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	[cell.contentView addSubview:stack];
	[NSLayoutConstraint activateConstraints:@[
		[stack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
		[stack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
		[stack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],
		[stack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8],
	]];
	return cell;
}

- (void)onSliderChanged:(HKFFPrefSlider *)sl
{
	NSInteger v = (NSInteger)llroundf(sl.value);
	_prefs[sl.prefKey] = @(v);
	sl.valueLabel.text = (sl.displayScale < 1.0)
	    ? [NSString stringWithFormat:@"%.1f%@", v * sl.displayScale, sl.unit]
	    : [NSString stringWithFormat:@"%ld%@", (long)v, sl.unit];
	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - _lastSliderPostAt >= 0.065) {
		_lastSliderPostAt = now;
		[_prefs writeToFile:HK_FREEFORM_PREFS_PATH atomically:YES];
		notify_post(HK_FREEFORM_NOTIFY_RELOAD);
	}
}

- (void)onSliderFinished:(HKFFPrefSlider *)sl
{
	NSInteger v = (NSInteger)llroundf(sl.value);
	sl.value = (float)v;
	_prefs[sl.prefKey] = @(v);
	[_prefs writeToFile:HK_FREEFORM_PREFS_PATH atomically:YES];
	notify_post(HK_FREEFORM_NOTIFY_RELOAD);
}

- (UITableViewCell *)segCellWithTitle:(NSString *)title seg:(UISegmentedControl *)seg
{
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
	cell.selectionStyle = UITableViewCellSelectionStyleNone;

	UILabel *lbl = [UILabel new];
	lbl.text = title;
	lbl.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
	lbl.numberOfLines = 0;

	UIStackView *stack = [UIStackView new];
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 6;
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	[stack addArrangedSubview:lbl];
	[stack addArrangedSubview:seg];
	[cell.contentView addSubview:stack];
	[NSLayoutConstraint activateConstraints:@[
		[stack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
		[stack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
		[stack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],
		[stack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8],
		[seg.heightAnchor constraintEqualToConstant:32],
	]];
	return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if ([self isSegRowAtIndexPath:indexPath]) {
		if (indexPath.section == HKFFSecTrigger && indexPath.row == HKFFTrigPreset) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"小" : @"Small", _zh ? @"中" : @"Medium", _zh ? @"大" : @"Large" ]
			                                   values:@[ @(HKFreeformCornerPresetCompact), @(HKFreeformCornerPresetStandard), @(HKFreeformCornerPresetWide) ]
			                                      key:@"cornerPreset"
			                                  current:[_prefs[@"cornerPreset"] integerValue]];
			return [self segCellWithTitle:_zh ? @"底部呼出范围" : @"Bottom-Corner Range" seg:seg];
		}
		if (indexPath.section == HKFFSecTrigger && indexPath.row == HKFFTrigFanIconSize) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"小" : @"Small", _zh ? @"中" : @"Medium", _zh ? @"大" : @"Large" ]
			                                   values:@[ @34, @40, @46 ]
			                                      key:@"fanIconSizePt"
			                                  current:[_prefs[@"fanIconSizePt"] integerValue]];
			return [self segCellWithTitle:_zh ? @"扇形图标大小" : @"Fan Icon Size" seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinScale) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"小" : @"Small", _zh ? @"中" : @"Medium", _zh ? @"大" : @"Large" ]
			                                   values:@[ @(HKFreeformScaleCompact), @(HKFreeformScaleStandard), @(HKFreeformScaleLarge) ]
			                                      key:@"defaultScale"
			                                  current:[_prefs[@"defaultScale"] integerValue]];
			return [self segCellWithTitle:_zh ? @"默认小窗尺寸（宽度）" : @"Default Window Width" seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinAspect) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[ @"5:7", @"4:6" ]
			                                   values:@[ @(HKFreeformAspect5x7), @(HKFreeformAspect4x6) ]
			                                      key:@"contentAspectMode"
			                                  current:[_prefs[@"contentAspectMode"] integerValue]];
			return [self segCellWithTitle:_zh ? @"小窗内容比例（高:宽）" : @"Content Aspect (H:W)" seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinHomeBarMode) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"贴边隐藏" : @"Edge Hide", _zh ? @"直接关闭" : @"Close" ]
			                                   values:@[ @(HKFreeformHomeInterruptHide), @(HKFreeformHomeInterruptClose) ]
			                                      key:@"homeBarInterruptMode"
			                                  current:[_prefs[@"homeBarInterruptMode"] integerValue]];
			return [self segCellWithTitle:_zh ? @"系统小白条上滑打断小窗" : @"Home Bar Interrupts Window" seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinTapOutside) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"关闭" : @"Close", _zh ? @"挂起" : @"Hang", _zh ? @"无操作" : @"None" ]
			                                   values:@[ @(HKFreeformTapOutsideClose), @(HKFreeformTapOutsideHang), @(HKFreeformTapOutsideIgnore) ]
			                                      key:@"tapOutsideMode"
			                                  current:[_prefs[@"tapOutsideMode"] integerValue]];
			return [self segCellWithTitle:_zh ? @"点击小窗外空白处" : @"Tap Outside Window" seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinHaptics) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"关闭" : @"Off", _zh ? @"轻柔" : @"Light", _zh ? @"适中" : @"Medium", _zh ? @"清脆" : @"Crisp" ]
			                                   values:@[ @(HKFreeformHapticOff), @(HKFreeformHapticLight), @(HKFreeformHapticMedium), @(HKFreeformHapticCrisp) ]
			                                      key:@"hapticStrength"
			                                  current:[_prefs[@"hapticStrength"] integerValue]];
			return [self segCellWithTitle:_zh ? @"触感反馈" : @"Haptic Feedback" seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinMultiMode) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"单活+多挂" : @"1 Active", _zh ? @"双窗并行" : @"2 Active" ]
			                                   values:@[ @1, @2 ]
			                                      key:@"maxNormalWindows"
			                                  current:[_prefs[@"maxNormalWindows"] integerValue]];
			return [self segCellWithTitle:_zh ? @"多小窗并发模式（默认单活省电）" : @"Multi-Window Mode" seg:seg];
		}
	}

	BOOL isDisclosure = (indexPath.section == HKFFSecTrigger && indexPath.row == HKFFTrigFanApps)
	    || (indexPath.section == HKFFSecDiag && indexPath.row == HKFFDiagProbe);
	UITableViewCell *cell = [[UITableViewCell alloc]
	    initWithStyle:isDisclosure ? UITableViewCellStyleValue1 : UITableViewCellStyleDefault
	  reuseIdentifier:nil];
	cell.selectionStyle = UITableViewCellSelectionStyleNone;
	cell.textLabel.numberOfLines = 0;

	if (indexPath.section == HKFFSecMaster) {
		cell.textLabel.text = _zh ? @"启用小窗模式" : @"Enable Floating Window";
		cell.accessoryView = [self makeSwitchForKey:@"enabled"];
		return cell;
	}

	if (indexPath.section == HKFFSecTrigger) {
		switch ((HKFFTrigRow)indexPath.row) {
		case HKFFTrigRight:
			cell.textLabel.text = _zh ? @"右下角内滑呼出" : @"Bottom-Right Corner Swipe";
			cell.accessoryView = [self makeSwitchForKey:@"bottomRightTrigger"];
			break;
		case HKFFTrigLeft:
			cell.textLabel.text = _zh ? @"左下角内滑呼出" : @"Bottom-Left Corner Swipe";
			cell.accessoryView = [self makeSwitchForKey:@"bottomLeftTrigger"];
			break;
		case HKFFTrigFanApps: {
			NSArray *apps = _prefs[@"fanApps"];
			cell.textLabel.text = _zh ? @"扇形快捷应用" : @"Fan Dock Apps";
			cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu / %d", (unsigned long)apps.count, HK_FREEFORM_MAX_FAN_APPS];
			cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
			cell.selectionStyle = UITableViewCellSelectionStyleDefault;
			break;
		}
		default:
			break;
		}
		return cell;
	}

	if (indexPath.section == HKFFSecWindow) {
		switch ((HKFFWinRow)indexPath.row) {
		case HKFFWinEdgeDock:
			cell.textLabel.text = _zh ? @"允许贴边迷你挂起" : @"Edge Mini-Dock";
			cell.accessoryView = [self makeSwitchForKey:@"edgeDockEnabled"];
			break;
		case HKFFWinAvoidLandscape:
			cell.textLabel.text = _zh ? @"横屏防误触" : @"Suppress In Landscape";
			cell.accessoryView = [self makeSwitchForKey:@"avoidLandscape"];
			break;
		default:
			break;
		}
		return cell;
	}

	/* HKFFSecDiag */
	cell.selectionStyle = UITableViewCellSelectionStyleDefault;
	switch ((HKFFDiagRow)indexPath.row) {
	case HKFFDiagDemo:
		cell.textLabel.text = _zh ? @"测试小窗（呼出示例浮窗）" : @"Test Floating Window";
		cell.textLabel.textColor = UIColor.systemBlueColor;
		break;
	case HKFFDiagProbe:
		cell.textLabel.text = _zh ? @"小窗探针与日志" : @"Freeform Probe & Logs";
		cell.detailTextLabel.text = @"";
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		break;
	case HKFFDiagReset:
		cell.textLabel.text = _zh ? @"恢复默认设置并重置位置" : @"Restore Defaults & Reset Position";
		cell.textLabel.textColor = UIColor.systemRedColor;
		break;
	default:
		break;
	}
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section == HKFFSecTrigger && indexPath.row == HKFFTrigFanApps) {
		__weak HKFreeformPrefsController *me = self;
		HKFreeformAppsController *vc = [[HKFreeformAppsController alloc] initWithChinese:_zh onChange:^{
			HKFreeformPrefsController *s = me;
			if (s) {
				s->_prefs = hk_freeform_load_prefs();
				[s.tableView reloadData];
			}
		}];
		[self.navigationController pushViewController:vc animated:YES];
		return;
	}

	if (indexPath.section == HKFFSecDiag) {
		if (indexPath.row == HKFFDiagDemo) {
			notify_post(HK_FREEFORM_NOTIFY_DEMO);
		} else if (indexPath.row == HKFFDiagProbe) {
			HKDiagController *diag = [[HKDiagController alloc] initWithChinese:_zh initialCategory:@"freeform"];
			[self.navigationController pushViewController:diag animated:YES];
		} else if (indexPath.row == HKFFDiagReset) {
			unlink(HK_FREEFORM_PREFS_PATH.UTF8String);
			unlink(HK_FREEFORM_STATE_PATH.UTF8String);
			_prefs = hk_freeform_load_prefs();
			notify_post(HK_FREEFORM_NOTIFY_RESET);
			notify_post(HK_FREEFORM_NOTIFY_RELOAD);
			[self.tableView reloadData];
		}
	}
}
@end
