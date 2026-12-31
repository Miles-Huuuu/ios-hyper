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
	self = [super initWithFrame:CGRectMake(0, 0, 320, 176)];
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
}
@end

/* ---------- Monospace Log / Probe Report Viewer ---------- */

@interface HKFreeformLogViewer : UIViewController
- (instancetype)initWithChinese:(BOOL)zh;
@end

@implementation HKFreeformLogViewer {
	BOOL _zh;
	UITextView *_tv;
}

- (instancetype)initWithChinese:(BOOL)zh
{
	self = [super init];
	if (self) {
		_zh = zh;
		self.title = zh ? @"小窗探针与运行日志" : @"Freeform Probe & Logs";
	}
	return self;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = UIColor.systemBackgroundColor;

	_tv = [[UITextView alloc] initWithFrame:self.view.bounds];
	_tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_tv.editable = NO;
	_tv.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightRegular];
	_tv.textContainerInset = UIEdgeInsetsMake(12, 12, 24, 12);
	[self.view addSubview:_tv];

	UIBarButtonItem *refresh = [[UIBarButtonItem alloc]
	    initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(reloadText)];
	UIBarButtonItem *copyBtn = [[UIBarButtonItem alloc]
	    initWithTitle:_zh ? @"复制" : @"Copy" style:UIBarButtonItemStylePlain target:self action:@selector(copyText)];
	self.navigationItem.rightBarButtonItems = @[ refresh, copyBtn ];

	[self reloadText];
}

- (void)reloadText
{
	NSMutableString *body = [NSMutableString string];
	NSString *probe = [NSString stringWithContentsOfFile:HK_FREEFORM_PROBE_LOG encoding:NSUTF8StringEncoding error:nil];
	NSString *rtLog = [NSString stringWithContentsOfFile:HK_FREEFORM_RUNTIME_LOG encoding:NSUTF8StringEncoding error:nil];

	if (probe.length > 0) {
		[body appendString:probe];
	} else {
		[body appendString:_zh
		    ? @"尚未生成 iOS 27 运行时探针报告。\n请返回上一页点击「运行 iOS 27 运行时探针」（需 SpringBoard 已加载 libhakios-freeform.dylib）。\n"
		    : @"No iOS 27 runtime probe report yet.\nGo back and tap 'Run iOS 27 Runtime Probe' (requires libhakios-freeform.dylib in SpringBoard).\n"];
	}

	[body appendString:@"\n=== Runtime Log (tail) ===\n"];
	if (rtLog.length > 0) {
		if (rtLog.length > 8192) {
			rtLog = [rtLog substringFromIndex:rtLog.length - 8192];
		}
		[body appendString:rtLog];
	} else {
		[body appendString:_zh ? @"（暂无运行日志）\n" : @"(no runtime logs yet)\n"];
	}
	_tv.text = body;
}

- (void)copyText
{
	UIPasteboard.generalPasteboard.string = _tv.text ?: @"";
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:_zh ? @"已复制到剪贴板" : @"Copied"
	                                                            message:nil
	                                                     preferredStyle:UIAlertControllerStyleAlert];
	[self presentViewController:ac animated:YES completion:^{
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			[ac dismissViewControllerAnimated:YES completion:nil];
		});
	}];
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

/* ---------- Main Settings > Xiaomi > 小窗 Controller ---------- */

typedef NS_ENUM(NSInteger, HKFFSection) {
	HKFFSecMaster   = 0,
	HKFFSecTrigger  = 1,
	HKFFSecWindow   = 2,
	HKFFSecDiag     = 3,
	HKFFSecCount
};

@implementation HKFreeformPrefsController {
	BOOL _zh;
	NSMutableDictionary *_prefs;
}

- (instancetype)initWithChinese:(BOOL)zh
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		_zh = zh;
		self.title = zh ? @"小窗" : @"Floating Window";
		_prefs = hk_freeform_load_prefs();
	}
	return self;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	HKFreeformHeroView *hero = [[HKFreeformHeroView alloc] initWithChinese:_zh];
	self.tableView.tableHeaderView = hero;
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	_prefs = hk_freeform_load_prefs();
	[self.tableView reloadData];
}

- (void)setPref:(NSString *)key value:(id)val
{
	_prefs[key] = val;
	[_prefs writeToFile:HK_FREEFORM_PREFS_PATH atomically:YES];
	notify_post(HK_FREEFORM_NOTIFY_RELOAD);
}

- (NSString *)probeStatusSummary
{
	NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:HK_FREEFORM_PROBE_LOG error:nil];
	NSDate *mtime = attrs[NSFileModificationDate];
	if (!mtime) {
		return _zh ? @"未运行" : @"Not Run";
	}
	NSDateFormatter *df = [NSDateFormatter new];
	df.dateFormat = @"HH:mm";
	return _zh ? [NSString stringWithFormat:@"已生成 · %@", [df stringFromDate:mtime]]
	           : [NSString stringWithFormat:@"Ready · %@", [df stringFromDate:mtime]];
}

- (NSString *)triggerModeText:(NSInteger)mode
{
	switch (mode) {
	case HKFreeformTriggerFanDock:    return _zh ? @"仅扇形菜单" : @"Fan Dock Only";
	case HKFreeformTriggerCurrentApp: return _zh ? @"当前应用直接小窗" : @"Float Current App";
	case HKFreeformTriggerHybrid:
	default:                          return _zh ? @"扇形菜单 + 当前应用" : @"Fan Dock + Current App";
	}
}

- (NSString *)scalePresetText:(NSInteger)preset
{
	switch (preset) {
	case HKFreeformScaleCompact:  return _zh ? @"紧凑 (62%)" : @"Compact (62%)";
	case HKFreeformScaleLarge:    return _zh ? @"偏大 (80%)" : @"Large (80%)";
	case HKFreeformScaleStandard:
	default:                      return _zh ? @"标准 (72%)" : @"Standard (72%)";
	}
}

- (NSString *)hapticText:(NSInteger)level
{
	switch (level) {
	case HKFreeformHapticOff:    return _zh ? @"关闭" : @"Off";
	case HKFreeformHapticLight:  return _zh ? @"轻柔" : @"Light";
	case HKFreeformHapticCrisp:  return _zh ? @"清脆" : @"Crisp";
	case HKFreeformHapticMedium:
	default:                     return _zh ? @"适中" : @"Medium";
	}
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return HKFFSecCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	switch (section) {
	case HKFFSecMaster:  return 1;
	case HKFFSecTrigger: return 5;
	case HKFFSecWindow:  return 5;
	case HKFFSecDiag:    return 5;
	default:             return 0;
	}
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	switch (section) {
	case HKFFSecMaster:  return _zh ? @"魅族风格自由小窗" : @"Flyme-Style Floating Window";
	case HKFFSecTrigger: return _zh ? @"底角呼出手势" : @"Bottom-Corner Trigger";
	case HKFFSecWindow:  return _zh ? @"小窗交互与外观" : @"Window Behavior";
	case HKFFSecDiag:    return _zh ? @"诊断与测试" : @"Diagnostics & Testing";
	default:             return nil;
	}
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	switch (section) {
	case HKFFSecMaster:
		return _zh
		    ? @"复刻魅族 Flyme 小窗与底角内滑扇形呼出。默认关闭；若遇异常可在 /var/jb/.freeform_disabled 放置空文件一键熔断。"
		    : @"Flyme-style floating window and bottom-corner Fan Dock launcher. Off by default; create /var/jb/.freeform_disabled to disable safely.";
	case HKFFSecTrigger:
		return _zh
		    ? @"从屏幕右下角（或左下角）向屏幕中央 45° 斜滑即可拉出扇形应用栏，手指滑向图标松手直接小窗打开；热区为 1/4 椭圆，避开底部横条与侧滑返回区域。"
		    : @"Swipe diagonally inward from the bottom-right (or bottom-left) corner to open the radial Fan Dock; 1/4-ellipse hit zone avoids Home Bar and Edge Back.";
	case HKFFSecWindow:
		return _zh
		    ? @"拖动顶部胶囊移动位置（自动记忆），双击切回全屏，下拖到底部展开全屏，上甩关闭，拖至左右边缘贴边挂起，拖动底角自由等比缩放。"
		    : @"Drag top pill to move (auto-saved), double-tap or drag down for fullscreen, flick up to close, drag to side edge to mini-dock, drag bottom corners to resize.";
	case HKFFSecDiag:
		return _zh
		    ? @"先运行「iOS 27 运行时探针」确认 FrontBoard/UIScenePresenter 接口状态，再点「呼出测试小窗」验证浮窗容器与宿主渲染。"
		    : @"Run the iOS 27 Runtime Probe first to verify FrontBoard/UIScenePresenter selectors, then test floating window presentation.";
	default:
		return nil;
	}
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

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	BOOL isValue1 = (indexPath.section == HKFFSecTrigger && (indexPath.row == 2 || indexPath.row == 3 || indexPath.row == 4))
	    || (indexPath.section == HKFFSecWindow && (indexPath.row == 0 || indexPath.row == 4))
	    || (indexPath.section == HKFFSecDiag && indexPath.row == 1);
	UITableViewCell *cell = [[UITableViewCell alloc]
	    initWithStyle:isValue1 ? UITableViewCellStyleValue1 : UITableViewCellStyleDefault
	  reuseIdentifier:nil];
	cell.selectionStyle = UITableViewCellSelectionStyleNone;
	cell.textLabel.numberOfLines = 0;

	if (indexPath.section == HKFFSecMaster) {
		cell.textLabel.text = _zh ? @"启用小窗模式" : @"Enable Floating Window";
		cell.accessoryView = [self makeSwitchForKey:@"enabled"];
		return cell;
	}

	if (indexPath.section == HKFFSecTrigger) {
		switch (indexPath.row) {
		case 0:
			cell.textLabel.text = _zh ? @"右下角内滑呼出" : @"Bottom-Right Corner Swipe";
			cell.accessoryView = [self makeSwitchForKey:@"bottomRightTrigger"];
			break;
		case 1:
			cell.textLabel.text = _zh ? @"左下角内滑呼出" : @"Bottom-Left Corner Swipe";
			cell.accessoryView = [self makeSwitchForKey:@"bottomLeftTrigger"];
			break;
		case 2:
			cell.textLabel.text = _zh ? @"呼出模式" : @"Trigger Mode";
			cell.detailTextLabel.text = [self triggerModeText:[_prefs[@"triggerMode"] integerValue]];
			cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
			cell.selectionStyle = UITableViewCellSelectionStyleDefault;
			break;
		case 3:
			cell.textLabel.text = _zh ? @"角区热区大小" : @"Corner Hit-Zone Size";
			cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld pt", (long)[_prefs[@"cornerSizePt"] integerValue]];
			cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
			cell.selectionStyle = UITableViewCellSelectionStyleDefault;
			break;
		case 4: {
			NSArray *apps = _prefs[@"fanApps"];
			cell.textLabel.text = _zh ? @"扇形快捷应用" : @"Fan Dock Apps";
			cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu", (unsigned long)apps.count];
			cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
			cell.selectionStyle = UITableViewCellSelectionStyleDefault;
			break;
		}
		}
		return cell;
	}

	if (indexPath.section == HKFFSecWindow) {
		switch (indexPath.row) {
		case 0:
			cell.textLabel.text = _zh ? @"默认小窗尺寸" : @"Default Window Size";
			cell.detailTextLabel.text = [self scalePresetText:[_prefs[@"defaultScale"] integerValue]];
			cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
			cell.selectionStyle = UITableViewCellSelectionStyleDefault;
			break;
		case 1:
			cell.textLabel.text = _zh ? @"允许贴边迷你挂起" : @"Edge Mini-Dock";
			cell.accessoryView = [self makeSwitchForKey:@"edgeDockEnabled"];
			break;
		case 2:
			cell.textLabel.text = _zh ? @"非焦点轻微半透明" : @"Dim When Unfocused";
			cell.accessoryView = [self makeSwitchForKey:@"dimWhenUnfocused"];
			break;
		case 3:
			cell.textLabel.text = _zh ? @"横屏防误触" : @"Suppress In Landscape";
			cell.accessoryView = [self makeSwitchForKey:@"avoidLandscape"];
			break;
		case 4:
			cell.textLabel.text = _zh ? @"触感反馈" : @"Haptic Feedback";
			cell.detailTextLabel.text = [self hapticText:[_prefs[@"hapticStrength"] integerValue]];
			cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
			cell.selectionStyle = UITableViewCellSelectionStyleDefault;
			break;
		}
		return cell;
	}

	/* HKFFSecDiag */
	cell.selectionStyle = UITableViewCellSelectionStyleDefault;
	switch (indexPath.row) {
	case 0:
		cell.textLabel.text = _zh ? @"运行 iOS 27 运行时探针" : @"Run iOS 27 Runtime Probe";
		cell.textLabel.textColor = UIColor.systemBlueColor;
		break;
	case 1:
		cell.textLabel.text = _zh ? @"查看探针与运行日志" : @"View Probe & Runtime Logs";
		cell.detailTextLabel.text = [self probeStatusSummary];
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		break;
	case 2:
		cell.textLabel.text = _zh ? @"呼出测试小窗" : @"Launch Demo Floating Window";
		cell.textLabel.textColor = UIColor.systemBlueColor;
		break;
	case 3:
		cell.textLabel.text = _zh ? @"关闭全部小窗并重置位置" : @"Dismiss Windows & Reset Position";
		cell.textLabel.textColor = UIColor.systemOrangeColor;
		break;
	case 4:
		cell.textLabel.text = _zh ? @"恢复默认小窗设置" : @"Restore Default Settings";
		cell.textLabel.textColor = UIColor.systemRedColor;
		break;
	}
	return cell;
}

- (void)presentChoice:(NSString *)title options:(NSArray<NSArray *> *)opts current:(NSInteger)cur key:(NSString *)key
{
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleActionSheet];
	__weak HKFreeformPrefsController *me = self;
	for (NSArray *pair in opts) {
		NSString *label = pair[0];
		NSInteger val = [pair[1] integerValue];
		NSString *shown = (val == cur) ? [NSString stringWithFormat:@"✓ %@", label] : label;
		[ac addAction:[UIAlertAction actionWithTitle:shown style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
			(void)a;
			HKFreeformPrefsController *s = me;
			if (s) {
				[s setPref:key value:@(val)];
				[s.tableView reloadData];
			}
		}]];
	}
	[ac addAction:[UIAlertAction actionWithTitle:_zh ? @"取消" : @"Cancel" style:UIAlertActionStyleCancel handler:nil]];
	ac.popoverPresentationController.sourceView = self.tableView;
	ac.popoverPresentationController.sourceRect = CGRectMake(self.tableView.bounds.size.width / 2, self.tableView.bounds.size.height / 2, 1, 1);
	[self presentViewController:ac animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section == HKFFSecTrigger) {
		if (indexPath.row == 2) {
			[self presentChoice:_zh ? @"选择呼出模式" : @"Trigger Mode"
			            options:@[
				            @[ [self triggerModeText:HKFreeformTriggerHybrid], @(HKFreeformTriggerHybrid) ],
				            @[ [self triggerModeText:HKFreeformTriggerFanDock], @(HKFreeformTriggerFanDock) ],
				            @[ [self triggerModeText:HKFreeformTriggerCurrentApp], @(HKFreeformTriggerCurrentApp) ],
			            ]
			            current:[_prefs[@"triggerMode"] integerValue]
			                key:@"triggerMode"];
		} else if (indexPath.row == 3) {
			[self presentChoice:_zh ? @"角区热区大小" : @"Corner Hit-Zone Size"
			            options:@[
				            @[ _zh ? @"36 pt（紧凑）" : @"36 pt (Compact)", @36 ],
				            @[ _zh ? @"44 pt（标准）" : @"44 pt (Standard)", @44 ],
				            @[ _zh ? @"52 pt（宽松）" : @"52 pt (Wide)", @52 ],
			            ]
			            current:[_prefs[@"cornerSizePt"] integerValue]
			                key:@"cornerSizePt"];
		} else if (indexPath.row == 4) {
			__weak HKFreeformPrefsController *me = self;
			HKFreeformAppsController *vc = [[HKFreeformAppsController alloc] initWithChinese:_zh onChange:^{
				HKFreeformPrefsController *s = me;
				if (s) {
					s->_prefs = hk_freeform_load_prefs();
					[s.tableView reloadData];
				}
			}];
			[self.navigationController pushViewController:vc animated:YES];
		}
		return;
	}

	if (indexPath.section == HKFFSecWindow) {
		if (indexPath.row == 0) {
			[self presentChoice:_zh ? @"默认小窗尺寸" : @"Default Window Size"
			            options:@[
				            @[ [self scalePresetText:HKFreeformScaleCompact], @(HKFreeformScaleCompact) ],
				            @[ [self scalePresetText:HKFreeformScaleStandard], @(HKFreeformScaleStandard) ],
				            @[ [self scalePresetText:HKFreeformScaleLarge], @(HKFreeformScaleLarge) ],
			            ]
			            current:[_prefs[@"defaultScale"] integerValue]
			                key:@"defaultScale"];
		} else if (indexPath.row == 4) {
			[self presentChoice:_zh ? @"触感反馈" : @"Haptic Feedback"
			            options:@[
				            @[ [self hapticText:HKFreeformHapticOff], @(HKFreeformHapticOff) ],
				            @[ [self hapticText:HKFreeformHapticLight], @(HKFreeformHapticLight) ],
				            @[ [self hapticText:HKFreeformHapticMedium], @(HKFreeformHapticMedium) ],
				            @[ [self hapticText:HKFreeformHapticCrisp], @(HKFreeformHapticCrisp) ],
			            ]
			            current:[_prefs[@"hapticStrength"] integerValue]
			                key:@"hapticStrength"];
		}
		return;
	}

	if (indexPath.section == HKFFSecDiag) {
		if (indexPath.row == 0) {
			notify_post(HK_FREEFORM_NOTIFY_PROBE);
			__weak HKFreeformPrefsController *me = self;
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
				HKFreeformPrefsController *s = me;
				if (s && s.navigationController) {
					[s.navigationController pushViewController:[[HKFreeformLogViewer alloc] initWithChinese:s->_zh] animated:YES];
				}
			});
		} else if (indexPath.row == 1) {
			[self.navigationController pushViewController:[[HKFreeformLogViewer alloc] initWithChinese:_zh] animated:YES];
		} else if (indexPath.row == 2) {
			notify_post(HK_FREEFORM_NOTIFY_DEMO);
		} else if (indexPath.row == 3) {
			notify_post(HK_FREEFORM_NOTIFY_RESET);
		} else if (indexPath.row == 4) {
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
